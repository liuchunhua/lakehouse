#!/bin/bash
#
# Sequential orchestration for the Ranger 2.9.0 layer of the lakehouse_kyuubi
# project (docs/ranger-deploy-plan.md section 7.1).
#
# Why a script instead of compose depends_on:
#   * This host's Podman does not run container healthchecks automatically.
#   * podman-compose maps depends_on to Podman --requires, which requires the
#     dependency container to be running; one-shot containers exit(0) and then
#     break dependent startup ("container state improper").
# So: compose only declares services; this script orders them and polls for
# REAL readiness (Ranger Admin authenticated API, PDP /health/ready).
#
# This script does NOT start or wait for ranger-db / ranger-solr (they are not
# part of this stack) and does NOT touch the base layer beyond reading its
# readiness: if the base layer is not running, it asks you to run
# `bash kyuubi/up.sh` first.
#
# Idempotent: safe to re-run. Admin setup/verify are idempotent/read-only;
# one-shot tasks are --rm. No database backup is performed here.
#
set -euo pipefail

PROJECT="lakehouse_kyuubi"
ROOT="/mnt/STORE/lakehouse"
COMPOSE_FILE="kyuubi/docker-compose.yml"
PC="/usr/bin/podman-compose -p ${PROJECT} -f ${COMPOSE_FILE}"

ADMIN_CONTAINER="${PROJECT}_ranger-admin_1"
PDP_CONTAINER="${PROJECT}_ranger-pdp_1"
POSTGRES_CONTAINER="${PROJECT}_postgres_1"
NETWORK="${PROJECT}_default"

# Local development credentials only (docs/ranger-deploy-plan.md D8).
ADMIN_USER="admin"
ADMIN_PASSWORD="rangerR0cks!"

cd "${ROOT}"

log() { echo "[ranger-up.sh] $*"; }

wait_for() {
    # wait_for NAME URL MAX_TRIES SLEEP_S [CURL_AUTH_ARGS...]
    NAME="$1"; SPEC="$2"; MAX="$3"; SLEEP_S="${4:-2}"
    shift 4
    AUTH_ARGS=("$@")
    i=0
    CODE=""
    while [ "${i}" -lt "${MAX}" ]; do
        CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 5 --noproxy '*' \
            "${AUTH_ARGS[@]}" "${SPEC}" 2>/dev/null || true)
        if [ "${CODE}" = "200" ]; then
            log "${NAME} ready after $((i*SLEEP_S))s"
            return 0
        fi
        i=$((i+1))
        sleep "${SLEEP_S}"
    done
    log "ERROR: ${NAME} not ready after $((MAX*SLEEP_S))s (last code '${CODE}')"
    return 1
}

# ---------------------------------------------------------------- preflight
log "preflight: base layer (network + postgres) must already be running"

if ! podman network exists "${NETWORK}" >/dev/null 2>&1; then
    log "ERROR: network ${NETWORK} not found."
    log "       Start the base layer first:  bash kyuubi/up.sh"
    exit 1
fi

if ! podman ps --filter "name=${POSTGRES_CONTAINER}" --format '{{.Names}}' | grep -q .; then
    log "ERROR: container ${POSTGRES_CONTAINER} is not running."
    log "       Start the base layer first:  bash kyuubi/up.sh"
    exit 1
fi

pg_ok=0
i=0
while [ "${i}" -lt 30 ]; do
    if podman exec "${POSTGRES_CONTAINER}" pg_isready -U postgres -d POLARIS >/dev/null 2>&1; then
        pg_ok=1
        log "postgres reachable (pg_isready) after $((i*2))s"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${pg_ok}" != "1" ]; then
    log "ERROR: postgres pg_isready did not succeed after $((30*2))s"
    exit 1
fi

# ---------------------------------------------------------------- step 1
log "step 1: start ranger-admin (first run also sets up the ranger DB/role in the existing postgres)"
${PC} up -d ranger-admin

# Admin readiness = authenticated API returns 200 (not login.jsp / container state).
# First-time setup may take a few minutes; allow up to 240 x 2s = 8 minutes.
if ! wait_for "Ranger Admin API (authenticated)" \
        "http://127.0.0.1:6080/service/public/v2/api/servicedef" \
        240 2 -u "${ADMIN_USER}:${ADMIN_PASSWORD}"; then
    log "ERROR: Ranger Admin did not become ready; last 100 log lines of ${ADMIN_CONTAINER}:"
    podman logs --tail 100 "${ADMIN_CONTAINER}" 2>&1 || true
    exit 1
fi

# ---------------------------------------------------------------- step 2
log "step 2: create/update service lakehouse_spark + lh-* policies (ranger-setup, idempotent)"
${PC} run -T --rm --no-deps ranger-setup

# ---------------------------------------------------------------- step 3
log "step 3: start ranger-pdp"
${PC} up -d ranger-pdp

if ! wait_for "Ranger PDP /health/ready" \
        "http://127.0.0.1:6500/health/ready" \
        90 2; then
    log "ERROR: Ranger PDP did not become ready; last 100 log lines of ${PDP_CONTAINER}:"
    podman logs --tail 100 "${PDP_CONTAINER}" 2>&1 || true
    exit 1
fi

# ---------------------------------------------------------------- step 4
log "step 4: verify Admin/service/policies/PDP health + PDP decisions (ranger-verify, read-only)"
${PC} run -T --rm --no-deps ranger-verify

# ---------------------------------------------------------------- step 5
log "step 5: manual healthcheck refresh (this host does not auto-run healthchecks) + status"
for svc in ranger-admin ranger-pdp; do
    c="${PROJECT}_${svc}_1"
    if podman ps -aq --filter "name=${c}" | grep -q .; then
        podman healthcheck run "${c}" >/dev/null 2>&1 || log "WARN: healthcheck ${c} non-zero"
    fi
done

log "final status:"
podman ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | grep "${PROJECT}" || true
log "DONE"
