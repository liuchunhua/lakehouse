#!/usr/bin/env bash
#
# Kyuubi 1.13.0 (REST-only + Keycloak Bearer) layer orchestration.
#
# Flow: preflight (base layer + Ranger + Keycloak must already be running; this
# script never starts or restarts them) -> build derived image
# (podman build --pull=never, no new pulls) -> compose up -d kyuubi -> wait for
# REST 10099 -> fetch an admin access token via keycloak/get-token.sh ->
# `SELECT 1` over REST -> idempotent seed.sql over REST (kyuubi-server/
# rest_sql.py, multi-statement, one session) -> verify.sh -> manual
# healthcheck refresh (this host does not auto-run healthchecks).
#
# No beeline / Thrift 10009 anywhere: REST 10099 is the only client surface.
# The token is passed via a 0600 temp file and never printed or logged.
#
# Idempotent: safe to re-run. Does NOT restart/touch the base layer, Ranger or
# Keycloak, never runs project-level `podman-compose down`, and never pulls
# images. Local development only; all ports are published on 127.0.0.1.
#
set -euo pipefail

PROJECT="lakehouse_kyuubi"
ROOT="/mnt/STORE/lakehouse"
COMPOSE_FILE="kyuubi/docker-compose.yml"
PC="/usr/bin/podman-compose -p ${PROJECT} -f ${COMPOSE_FILE}"
C="${PROJECT}_kyuubi_1"
KC="${PROJECT}_keycloak_1"
NETWORK="${PROJECT}_default"
# Evidence lives OUTSIDE /tmp (a host reboot wipes /tmp); override with EVID_DIR.
EVID="${EVID_DIR:-/mnt/STORE/lakehouse-evidence/kyuubi-spark-deploy}"
# git HEAD alone does not identify the running code when the worktree is dirty;
# also fingerprint the worktree (staged+unstaged+untracked).
BASELINE_HEAD="$(git -C "${ROOT}" rev-parse HEAD 2>/dev/null || echo unknown)"
BASELINE_TREE="$(git -C "${ROOT}" status --porcelain=v1 2>/dev/null | sort | sha256sum | cut -c1-12)"
REST_BASE="${KYUUBI_REST_BASE:-http://127.0.0.1:10099/api/v1}"
GET_TOKEN="${ROOT}/keycloak/get-token.sh"
REST_PY="${ROOT}/kyuubi-server/rest_sql.py"
AUTH_JAR="${ROOT}/jars/kyuubi-auth-keycloak-1.0.0.jar"
GROUP_JAR="${ROOT}/jars/keycloak-engine-group-mapping-1.0.0.jar"

cd "${ROOT}"
mkdir -p "${EVID}"

log() { echo "[kyuubi-up.sh] $*"; }

# Token file: 0600 under /tmp, removed on exit. Never echo/cat its contents.
TOKEN_FILE="$(mktemp /tmp/kyuubi-admin-token.XXXXXX)"
chmod 600 "${TOKEN_FILE}"
trap 'rm -f "${TOKEN_FILE}"' EXIT

# fetch_token USERNAME DEST -- writes the access token into DEST without
# echoing it; failures print only the get-token.sh exit code.
fetch_token() {
    local user="$1" dest="$2" rc=0
    bash "${GET_TOKEN}" "${user}" > "${dest}" 2>"${EVID}/get-token-${user}.err" || rc=$?
    if [ "${rc}" != "0" ] || [ ! -s "${dest}" ]; then
        log "ERROR: keycloak/get-token.sh ${user} failed (rc=${rc}); message tail:"
        tail -5 "${EVID}/get-token-${user}.err" 2>/dev/null || true
        return 1
    fi
    chmod 600 "${dest}"
    # Redaction guard: strip any stray whitespace-only file issues without printing.
    if [ "$(wc -c < "${dest}")" -lt 20 ]; then
        log "ERROR: keycloak/get-token.sh ${user} returned an implausibly short token"
        return 1
    fi
    return 0
}

# rest_admin SQL... -- run SQL over REST as admin via the token file.
rest_run() {
    python3 -B "${REST_PY}" --token-file "${TOKEN_FILE}" --base "${REST_BASE}" "$@"
}

t_build=0; t_start=0; t_seed=0; t_verify=0

# ---------------------------------------------------------------- preflight
log "preflight: base layer + Ranger + Keycloak must already be running (not started here)"

if ! podman network exists "${NETWORK}" >/dev/null 2>&1; then
    log "ERROR: network ${NETWORK} not found. Start the base layer first: bash kyuubi/up.sh"
    exit 1
fi

for svc in minio postgres polaris ranger-admin ranger-pdp; do
    c="${PROJECT}_${svc}_1"
    if ! podman ps --filter "name=${c}" --format '{{.Names}}' | grep -q .; then
        log "ERROR: container ${c} is not running."
        if [ "${svc}" = "minio" ] || [ "${svc}" = "postgres" ] || [ "${svc}" = "polaris" ]; then
            log "       Start the base layer first:  bash kyuubi/up.sh"
        else
            log "       Start Ranger first:          bash ranger/up.sh"
        fi
        exit 1
    fi
done

if ! podman ps --filter "name=${KC}" --format '{{.Names}}' | grep -q .; then
    log "ERROR: Keycloak container ${KC} is not running."
    log "       Start the Keycloak layer first:    bash keycloak/up.sh"
    exit 1
fi

if [ ! -x "${GET_TOKEN}" ] && [ ! -f "${GET_TOKEN}" ]; then
    log "ERROR: ${GET_TOKEN} not found. The keycloak layer must provide it."
    exit 1
fi

if [ ! -f "${AUTH_JAR}" ]; then
    log "ERROR: ${AUTH_JAR} not found. Build it first (auth-provider line); the"
    log "       Kyuubi server cannot start CUSTOM Bearer auth without it."
    exit 1
fi

# GROUP-level sharing routes every session through the Hadoop group mapping
# plugin: without its JAR the Server cannot resolve a primary group (session
# open fails) and the Engine's Ranger AccessRequest cannot resolve groups on
# any statement. Only required when share.level=GROUP.
if grep -qE '^kyuubi\.engine\.share\.level\s*=\s*GROUP' assets/kyuubi/kyuubi-defaults.conf 2>/dev/null \
        && [ ! -f "${GROUP_JAR}" ]; then
    log "ERROR: ${GROUP_JAR} not found (share.level=GROUP needs it on BOTH the"
    log "       Server classpath /opt/kyuubi/jars and the Engine classpath /opt/spark/jars)."
    log "       Build it first:  bash keycloak-engine-group-mapping/build.sh"
    exit 1
fi

pg_ok=0
i=0
while [ "${i}" -lt 30 ]; do
    if podman exec "${PROJECT}_postgres_1" pg_isready -U postgres -d POLARIS >/dev/null 2>&1; then
        pg_ok=1
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${pg_ok}" != "1" ]; then
    log "ERROR: postgres pg_isready did not succeed after 60s"
    exit 1
fi
log "preflight OK (network + 5 dependency containers + Keycloak + get-token.sh + auth JAR + postgres reachable)"

# ------------------------------------------------------- preflight: admin token
log "preflight: obtaining admin access token from Keycloak (token not printed)"
fetch_token admin "${TOKEN_FILE}" || exit 1
log "admin token OK ($(wc -c < "${TOKEN_FILE}") bytes, hidden)"

# ---------------------------------------------------------------- step 1: build
log "step 1: build derived image localhost/kyuubi-spark:1.13.0 (podman build --pull=never)"
t0=${SECONDS}
if ! podman build --pull=never -t localhost/kyuubi-spark:1.13.0 \
        -f kyuubi-server/Dockerfile kyuubi-server \
        >"${EVID}/build.log" 2>&1; then
    log "ERROR: image build failed; last 30 log lines:"
    tail -30 "${EVID}/build.log"
    exit 1
fi
t_build=$((SECONDS - t0))
log "image build OK in ${t_build}s (full log: ${EVID}/build.log)"

# ---------------------------------------------------------------- step 2: start
log "step 2: compose up -d kyuubi"
t0=${SECONDS}
${PC} up -d kyuubi 2>&1 | tee "${EVID}/up-compose.log"
t_start=$((SECONDS - t0))
log "compose up returned in ${t_start}s"

# ---------------------------------------------------------------- step 3: wait for REST 10099
log "step 3: wait for REST 10099 on the host"
i=0
tcp_ok=0
while [ "${i}" -lt 90 ]; do
    if bash -c "exec 3<>/dev/tcp/127.0.0.1/10099" >/dev/null 2>&1; then
        tcp_ok=1
        log "10099 listening after $((i*2))s"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${tcp_ok}" != "1" ]; then
    log "ERROR: 10099 not listening after 180s; last 100 Kyuubi log lines:"
    podman logs --tail 100 "${C}" 2>&1 | tee "${EVID}/kyuubi-logs-tail.log" || true
    exit 1
fi

# ---------------------------------------------------------------- step 4: SELECT 1 over REST
log "step 4: REST 'SELECT 1' as admin (starts the admin Spark engine; cold start ~7-11s)"
i=0
sql_ok=0
while [ "${i}" -lt 120 ]; do
    rc=0
    rest_run --timeout 60 --quiet "SELECT 1" \
            >"${EVID}/select1.out" 2>"${EVID}/select1.err" || rc=$?
    if [ "${rc}" = "0" ]; then
        sql_ok=1
        log "SELECT 1 OK after $((i*2))s: $(cat "${EVID}/select1.out")"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${sql_ok}" != "1" ]; then
    # rc is the last attempt's code: 1 = server error, 2 = usage, 3 = unreachable.
    log "ERROR: REST SELECT 1 did not succeed (last rc=${rc}) after 240s; error tail (token-free):"
    tail -30 "${EVID}/select1.err" || true
    log "last 100 Kyuubi log lines:"
    podman logs --tail 100 "${C}" 2>&1 | tee "${EVID}/kyuubi-logs-tail.log" || true
    exit 1
fi

# ---------------------------------------------------------------- step 5: seed over REST
log "step 5: run seed.sql as admin over REST (idempotent, multi-statement, one session)"
t0=${SECONDS}
if ! rest_run -f kyuubi-server/seed.sql --timeout 300 \
        >"${EVID}/seed.log" 2>&1; then
    log "ERROR: seed.sql failed; last 40 lines (tokens are redacted by rest_sql.py):"
    tail -40 "${EVID}/seed.log"
    exit 1
fi
t_seed=$((SECONDS - t0))
log "seed OK in ${t_seed}s (log: ${EVID}/seed.log)"

# ---------------------------------------------------------------- step 6: verify
log "step 6: run verify.sh (REST + Bearer acceptance checks K1-K15)"
t0=${SECONDS}
if ! EVID_DIR="${EVID}" bash kyuubi-server/verify.sh >"${EVID}/verify.log" 2>&1; then
    log "ERROR: verify.sh failed; last 60 lines:"
    tail -60 "${EVID}/verify.log"
    exit 1
fi
t_verify=$((SECONDS - t0))
log "verify OK in ${t_verify}s"
tail -3 "${EVID}/verify.log"

# ---------------------------------------------------------------- step 7: healthcheck
log "step 7: manual healthcheck refresh (this host does not auto-run healthchecks)"
if podman healthcheck run "${C}" >/dev/null 2>&1; then
    log "healthcheck ${C}: OK"
else
    log "WARN: healthcheck ${C} returned non-zero"
fi

log "final status:"
podman ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | grep "${PROJECT}" || true

log "timings: build=${t_build}s compose-up=${t_start}s seed=${t_seed}s verify=${t_verify}s"
log "baseline git HEAD at start: ${BASELINE_HEAD} (worktree status fingerprint: ${BASELINE_TREE}; no commits are made by this script)"
log "DONE"
