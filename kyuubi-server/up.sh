#!/usr/bin/env bash
#
# Kyuubi 1.13.0 + Spark 3.5.10 layer orchestration
# (docs/kyuubi-spark-deploy-plan.md section 8.2).
#
# Flow: preflight (base layer + Ranger must already be running) -> build derived
# image (podman build --pull=never, no new pulls) -> compose up -d kyuubi ->
# wait for Thrift 10009 + `SELECT 1` -> idempotent seed via beeline (admin) ->
# verify.sh -> manual healthcheck refresh (this host does not auto-run
# healthchecks).
#
# Idempotent: safe to re-run. Does NOT restart/touch the base layer or Ranger.
# Local development only (kyuubi.authentication=NONE, 127.0.0.1 ports only).
#
set -euo pipefail

PROJECT="lakehouse_kyuubi"
ROOT="/mnt/STORE/lakehouse"
COMPOSE_FILE="kyuubi/docker-compose.yml"
PC="/usr/bin/podman-compose -p ${PROJECT} -f ${COMPOSE_FILE}"
C="${PROJECT}_kyuubi_1"
NETWORK="${PROJECT}_default"
EVID="${EVID_DIR:-/tmp/kyuubi-spark-deploy}"
BASELINE_HEAD="$(git -C "${ROOT}" rev-parse HEAD 2>/dev/null || echo unknown)"

cd "${ROOT}"
mkdir -p "${EVID}"

log() { echo "[kyuubi-up.sh] $*"; }

t_build=0; t_start=0; t_seed=0; t_verify=0

# ---------------------------------------------------------------- preflight
log "preflight: base layer + Ranger must already be running (not started by this script)"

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
log "preflight OK (network + 5 dependency containers + postgres reachable)"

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

# ---------------------------------------------------------------- step 3: wait for 10009
log "step 3: wait for Thrift 10009 inside ${C}"
i=0
tcp_ok=0
while [ "${i}" -lt 90 ]; do
    if podman exec "${C}" bash -c 'exec 3<>/dev/tcp/127.0.0.1/10009' >/dev/null 2>&1; then
        tcp_ok=1
        log "10009 listening after $((i*2))s"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${tcp_ok}" != "1" ]; then
    log "ERROR: 10009 not listening after 180s; last 100 Kyuubi log lines:"
    podman logs --tail 100 "${C}" 2>&1 | tee "${EVID}/kyuubi-logs-tail.log" || true
    exit 1
fi

# ---------------------------------------------------------------- step 4: SELECT 1
log "step 4: wait for 'SELECT 1' (first call also starts the admin Spark engine)"
i=0
sql_ok=0
while [ "${i}" -lt 90 ]; do
    if podman exec "${C}" /opt/kyuubi/bin/kyuubi-beeline \
            -u jdbc:kyuubi://127.0.0.1:10009/ -n admin \
            --silent=true -e "SELECT 1" \
            >"${EVID}/select1.out" 2>"${EVID}/select1.err"; then
        sql_ok=1
        log "SELECT 1 OK after $((i*2))s: $(cat "${EVID}/select1.out")"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${sql_ok}" != "1" ]; then
    log "ERROR: SELECT 1 did not succeed after 180s; stderr tail:"
    tail -30 "${EVID}/select1.err" || true
    log "last 100 Kyuubi log lines:"
    podman logs --tail 100 "${C}" 2>&1 | tee "${EVID}/kyuubi-logs-tail.log" || true
    exit 1
fi

# ---------------------------------------------------------------- step 5: seed
log "step 5: run seed.sql as admin via kyuubi-beeline (idempotent)"
t0=${SECONDS}
if ! podman exec -i "${C}" /opt/kyuubi/bin/kyuubi-beeline \
        -u jdbc:kyuubi://127.0.0.1:10009/ -n admin \
        --silent=true -f /opt/kyuubi/seed.sql \
        >"${EVID}/seed.log" 2>&1; then
    log "ERROR: seed.sql failed; last 40 lines:"
    tail -40 "${EVID}/seed.log"
    exit 1
fi
t_seed=$((SECONDS - t0))
log "seed OK in ${t_seed}s (log: ${EVID}/seed.log)"

# ---------------------------------------------------------------- step 6: verify
log "step 6: run verify.sh (read-only acceptance checks K1-K15)"
t0=${SECONDS}
if ! bash kyuubi-server/verify.sh >"${EVID}/verify.log" 2>&1; then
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
log "baseline git HEAD at start: ${BASELINE_HEAD} (no commits are made by this script)"
log "DONE"