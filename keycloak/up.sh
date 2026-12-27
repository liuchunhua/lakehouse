#!/usr/bin/env bash
#
# Keycloak 26.8.4 layer for the local Lakehouse stack (REST + OIDC Bearer).
#
# Flow: preflight (base PostgreSQL running) -> generate/load local secrets ->
# ensure PostgreSQL role/database `keycloak` (idempotent; never touches
# POLARIS/ranger) -> start ONLY the keycloak container -> wait for readiness ->
# run idempotent realm/client/user setup -> verify JWKS from the Kyuubi
# container. Does NOT start/restart Kyuubi, Ranger, or the base layer; never
# runs project-level `podman-compose down`; does not add a data volume.
#
# Local development only. HTTP on 127.0.0.1:8080; Direct Access Grants are used
# by the local CLI helper (kyuubi-local-cli) and are not production-safe.
# Keycloak image is pulled from the approved 1ms.run mirror:
#   podman pull docker.1ms.run/keycloak/keycloak:26.8.4
#
set -euo pipefail

PROJECT="lakehouse_kyuubi"
ROOT="/mnt/STORE/lakehouse"
COMPOSE_FILE="kyuubi/docker-compose.yml"
PC="/usr/bin/podman-compose -p ${PROJECT} -f ${COMPOSE_FILE}"
KC_CONTAINER="${PROJECT}_keycloak_1"
KYUUBI_CONTAINER="${PROJECT}_kyuubi_1"
PG_CONTAINER="${PROJECT}_postgres_1"
KC_IMAGE="docker.1ms.run/keycloak/keycloak:26.8.4"
REALM="lakehouse"
# Evidence lives OUTSIDE /tmp (a host reboot wipes /tmp); override with EVID_DIR.
EVID="${EVID_DIR:-/mnt/STORE/lakehouse-evidence/keycloak-deploy}"
SECRETS="${ROOT}/keycloak/.secrets.env"
KC_ENV="${ROOT}/keycloak/.keycloak.env"

cd "${ROOT}"
umask 077
mkdir -p "${EVID}"
log() { echo "[keycloak-up.sh] $*"; }

# ---------------------------------------------------------------- secrets
gen_hex() { openssl rand -hex 24; }

if [ ! -f "${SECRETS}" ]; then
    log "generating ${SECRETS} (0600, untracked; values are not printed)"
    {
        echo "# Local development secrets for Keycloak + Kyuubi REST (generated $(date -Is))."
        echo "# Never commit this file. Production must use a secret manager and TLS."
        echo "KEYCLOAK_DB_PASSWORD=$(gen_hex)"
        echo "KEYCLOAK_ADMIN_USERNAME=keycloak-admin"
        echo "KEYCLOAK_ADMIN_PASSWORD=$(gen_hex)"
        echo "KYUUBI_ADMIN_PASSWORD=$(gen_hex)"
        echo "KYUUBI_ANALYST_PASSWORD=$(gen_hex)"
        echo "KYUUBI_HIVE_PASSWORD=$(gen_hex)"
        echo "KYUUBI_LOCAL_CLI_CLIENT_SECRET=$(gen_hex)"
        echo "KYUUBI_AUTOMATION_CLIENT_SECRET=$(gen_hex)"
    } > "${SECRETS}"
    chmod 600 "${SECRETS}"
else
    chmod 600 "${SECRETS}" 2>/dev/null || true
fi

set -a
# shellcheck disable=SC1090
. "${SECRETS}"
set +a
for v in KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_USERNAME KEYCLOAK_ADMIN_PASSWORD \
         KYUUBI_ADMIN_PASSWORD KYUUBI_ANALYST_PASSWORD KYUUBI_HIVE_PASSWORD \
         KYUUBI_LOCAL_CLI_CLIENT_SECRET KYUUBI_AUTOMATION_CLIENT_SECRET; do
    if [ -z "${!v:-}" ]; then
        log "ERROR: ${SECRETS} is missing ${v}; fix it (do not print values)"
        exit 1
    fi
done

# Compose env_file for the Keycloak container only (native KC_* names).
{
    echo "# Generated from keycloak/.secrets.env by keycloak/up.sh; 0600, untracked."
    echo "KC_DB_PASSWORD=${KEYCLOAK_DB_PASSWORD}"
    echo "KC_BOOTSTRAP_ADMIN_USERNAME=${KEYCLOAK_ADMIN_USERNAME}"
    echo "KC_BOOTSTRAP_ADMIN_PASSWORD=${KEYCLOAK_ADMIN_PASSWORD}"
} > "${KC_ENV}"
chmod 600 "${KC_ENV}"

# ---------------------------------------------------------------- preflight
log "preflight: base PostgreSQL + network must already be running (not started here)"
if ! podman network exists "${PROJECT}_default" >/dev/null 2>&1; then
    log "ERROR: network ${PROJECT}_default not found. Start the base layer first: bash kyuubi/up.sh"
    exit 1
fi
if ! podman ps --filter "name=${PG_CONTAINER}" --format '{{.Names}}' | grep -q .; then
    log "ERROR: container ${PG_CONTAINER} is not running. Start the base layer first: bash kyuubi/up.sh"
    exit 1
fi
if ! podman image exists "${KC_IMAGE}"; then
    log "ERROR: Keycloak image ${KC_IMAGE} is not present locally."
    log "       Pull it from the approved 1ms.run mirror, then re-run this script:"
    log "         podman pull ${KC_IMAGE}"
    exit 1
fi
if ! podman image exists "localhost/kyuubi-spark:1.13.0"; then
    log "ERROR: local Kyuubi image localhost/kyuubi-spark:1.13.0 is missing; build it first."
    exit 1
fi

pg_ok=0
i=0
while [ "${i}" -lt 30 ]; do
    if podman exec "${PG_CONTAINER}" pg_isready -U postgres -d postgres >/dev/null 2>&1; then
        pg_ok=1
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${pg_ok}" != "1" ]; then
    log "ERROR: PostgreSQL did not become ready within 60s"
    exit 1
fi

# ---------------------------------------------------------------- database/role
log "ensure PostgreSQL role/database keycloak (idempotent; other databases untouched)"
if ! podman exec "${PG_CONTAINER}" psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DO \$\$
            BEGIN
              IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'keycloak') THEN
                CREATE ROLE keycloak LOGIN;
              END IF;
            END
            \$\$;" \
        -c "ALTER ROLE keycloak WITH LOGIN PASSWORD '${KEYCLOAK_DB_PASSWORD}';" \
        >"${EVID}/pg-role.log" 2>&1; then
    log "ERROR: could not ensure PostgreSQL role keycloak; log tail:"
    tail -20 "${EVID}/pg-role.log"
    exit 1
fi
db_exists="$(podman exec "${PG_CONTAINER}" psql -X -U postgres -d postgres -Atq \
    -c "SELECT 1 FROM pg_database WHERE datname = 'keycloak';" 2>/dev/null || true)"
if [ "${db_exists}" != "1" ]; then
    if ! podman exec "${PG_CONTAINER}" psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 -q \
            -c "CREATE DATABASE keycloak OWNER keycloak;" \
            >"${EVID}/pg-db.log" 2>&1; then
        log "ERROR: could not create database keycloak; log tail:"
        tail -20 "${EVID}/pg-db.log"
        exit 1
    fi
    log "created database keycloak (owner keycloak)"
else
    log "database keycloak already exists; reusing it"
fi
podman exec "${PG_CONTAINER}" psql -X -U postgres -d postgres -Atq \
    -c "SELECT datname FROM pg_database WHERE datname IN ('POLARIS','ranger','keycloak') ORDER BY 1;" \
    >"${EVID}/databases-after.txt" 2>&1 || true

# ---------------------------------------------------------------- compose config / start
log "validate Compose config (with generated env_file; output discarded)"
if ! ${PC} config >/dev/null 2>"${EVID}/compose-config.err"; then
    log "ERROR: podman-compose config failed; error tail:"
    tail -20 "${EVID}/compose-config.err"
    exit 1
fi

kyuubi_before="$(podman inspect -f '{{.State.StartedAt}}' "${KYUUBI_CONTAINER}" 2>/dev/null || echo absent)"
echo "kyuubi StartedAt before: ${kyuubi_before}" > "${EVID}/kyuubi-untouched.txt"

log "start ONLY the keycloak service (kyuubi/ranger/base are not touched)"
t0=${SECONDS}
if ! ${PC} up -d keycloak >"${EVID}/compose-up-keycloak.log" 2>&1; then
    log "ERROR: compose up -d keycloak failed; log tail:"
    tail -30 "${EVID}/compose-up-keycloak.log"
    exit 1
fi

# ---------------------------------------------------------------- readiness
log "wait for Keycloak realm endpoint on 127.0.0.1:8080"
i=0
kc_ready=0
while [ "${i}" -lt 120 ]; do
    if curl --noproxy '*' -fsS -m 5 \
        "http://127.0.0.1:8080/realms/master/.well-known/openid-configuration" \
        >"${EVID}/keycloak-discovery.json" 2>/dev/null; then
        kc_ready=1
        log "Keycloak ready after $((i*2))s"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${kc_ready}" != "1" ]; then
    log "ERROR: Keycloak not ready within 240s; last 100 log lines:"
    podman logs --tail 100 "${KC_CONTAINER}" 2>&1 | tee "${EVID}/keycloak-logs-tail.log" || true
    exit 1
fi

# ---------------------------------------------------------------- setup
log "configure realm/clients/users (idempotent; no secrets or tokens printed)"
t0=${SECONDS}
if ! python3 -B "${ROOT}/keycloak/setup.py" --secrets-file "${SECRETS}" \
        >"${EVID}/setup.log" 2>"${EVID}/setup.err"; then
    log "ERROR: keycloak/setup.py failed; stdout/stderr tail:"
    tail -30 "${EVID}/setup.log" || true
    tail -30 "${EVID}/setup.err" || true
    exit 1
fi
t_setup=$((SECONDS - t0))
log "realm setup OK in ${t_setup}s"
tail -12 "${EVID}/setup.log"

# ---------------------------------------------------------------- JWKS from the Compose network
# Preferred: fetch from inside the running Kyuubi container. On a cold start
# (documented order is kyuubi/up.sh -> keycloak/up.sh -> ... -> kyuubi-server/
# up.sh) the Kyuubi container does not exist yet, so fall back to a one-shot
# curl container on the same Compose network -- same reachability semantics,
# no pull (image is already local for polaris-setup), nothing left running.
JWKS_URL="http://keycloak:8080/realms/${REALM}/protocol/openid-connect/certs"
JWKS_PROBE="kyuubi-container"
if podman ps --filter "name=${KYUUBI_CONTAINER}" --format '{{.Names}}' | grep -q .; then
    log "verify Keycloak JWKS reachable from the Kyuubi container (keycloak:8080)"
    if ! podman exec "${KYUUBI_CONTAINER}" bash -lc \
            "curl --noproxy '*' -fsS -m 10 ${JWKS_URL}" \
            >"${EVID}/jwks-from-kyuubi.json" 2>"${EVID}/jwks-from-kyuubi.err"; then
        log "ERROR: Kyuubi container cannot fetch Keycloak JWKS; stderr:"
        tail -10 "${EVID}/jwks-from-kyuubi.err" || true
        exit 1
    fi
else
    JWKS_PROBE="one-shot-curl-container"
    log "Kyuubi container not running (cold start); verify Keycloak JWKS from a one-shot container on ${PROJECT}_default"
    if ! podman run --rm --pull=never --network "${PROJECT}_default" \
            docker.1ms.run/alpine/curl:8.19.0 \
            -s -f -S -m 10 "${JWKS_URL}" \
            >"${EVID}/jwks-from-kyuubi.json" 2>"${EVID}/jwks-from-kyuubi.err"; then
        log "ERROR: cannot fetch Keycloak JWKS from the Compose network; stderr:"
        tail -10 "${EVID}/jwks-from-kyuubi.err" || true
        exit 1
    fi
fi
key_count="$(python3 - "${EVID}/jwks-from-kyuubi.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
print(len(data.get("keys", [])))
PY
)"
if [ "${key_count}" -lt 1 ]; then
    log "ERROR: JWKS returned no keys"
    exit 1
fi
log "JWKS OK via ${JWKS_PROBE} (${key_count} key(s))"

# ---------------------------------------------------------------- token helper smoke test
log "verify token helper (admin/analyst/hive; token values not printed)"
for user in admin analyst hive; do
    if ! bash "${ROOT}/keycloak/get-token.sh" "${user}" >"${EVID}/token-${user}.tmp" 2>"${EVID}/get-token-${user}.err"; then
        log "ERROR: keycloak/get-token.sh ${user} failed; error tail:"
        tail -10 "${EVID}/get-token-${user}.err" || true
        rm -f "${EVID}/token-${user}.tmp"
        exit 1
    fi
    claims="$(python3 -B - "${EVID}/token-${user}.tmp" <<'PY'
import base64, json, sys
tok = open(sys.argv[1], encoding="utf-8").read().strip()
parts = tok.split(".")
if len(parts) != 3:
    print("malformed")
    sys.exit(1)
payload = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
aud = payload.get("aud")
if not isinstance(aud, list):
    aud = [aud]
print("preferred_username=%s azp=%s aud=%s iss=%s" % (
    payload.get("preferred_username"), payload.get("azp"), ",".join(str(a) for a in aud),
    payload.get("iss")))
PY
)"
    log "${user}: ${claims}"
    rm -f "${EVID}/token-${user}.tmp"
done

kyuubi_after="$(podman inspect -f '{{.State.StartedAt}}' "${KYUUBI_CONTAINER}" 2>/dev/null || echo absent)"
echo "kyuubi StartedAt after: ${kyuubi_after}" >> "${EVID}/kyuubi-untouched.txt"
if [ "${kyuubi_before}" != "${kyuubi_after}" ]; then
    log "ERROR: Kyuubi container was restarted/recreated by the Keycloak layer; investigate"
    exit 1
fi

# ---------------------------------------------------------------- healthcheck / summary
if podman healthcheck run "${KC_CONTAINER}" >/dev/null 2>&1; then
    log "healthcheck ${KC_CONTAINER}: OK"
else
    log "WARN: healthcheck ${KC_CONTAINER} returned non-zero (readiness endpoints already verified)"
fi
log "Keycloak containers:"
podman ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' \
    | grep -E "${PROJECT}_(keycloak|kyuubi|postgres)_1" || true
log "Keycloak DB present; POLARIS/ranger untouched:"
cat "${EVID}/databases-after.txt" 2>/dev/null || true
log "secret files: ${SECRETS} and ${KC_ENV} (0600, untracked; values not printed)"
log "token helper: keycloak/get-token.sh <admin|analyst|hive> | --client-credentials kyuubi-automation"
log "DONE"
