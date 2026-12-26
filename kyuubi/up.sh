#!/bin/bash
#
# Sequential orchestration for the lakehouse_kyuubi base layer.
#
# Why a script instead of compose depends_on:
#   * This host's Podman does not run container healthchecks automatically.
#   * podman-compose maps depends_on to Podman --requires, which requires the
#     dependency container to be running; one-shot containers exit(0) and
#     then break dependent startup ("container state improper").
# So: compose only declares services; this script orders them and polls for
# REAL readiness (MinIO /minio/health/live, pg_isready, Polaris /q/health).
#
# Idempotent: safe to re-run; volumes persist; one-shot tasks are --rm.
#
set -euo pipefail

PROJECT="lakehouse_kyuubi"
ROOT="/mnt/STORE/lakehouse"
COMPOSE_FILE="kyuubi/docker-compose.yml"
PC="/usr/bin/podman-compose -p ${PROJECT} -f ${COMPOSE_FILE}"

cd "${ROOT}"

log() { echo "[up.sh] $*"; }

wait_for() {
    # wait_for NAME URL_or_CMD MAX_TRIES SLEEPs
    NAME="$1"; SPEC="$2"; MAX="$3"; SLEEP_S="${4:-2}"
    i=0
    while [ "${i}" -lt "${MAX}" ]; do
        CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 5 --noproxy '*' "${SPEC}" 2>/dev/null || true)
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

# ---------------------------------------------------------------- step 1
log "step 1: start minio + postgres"
${PC} up -d minio postgres

wait_for "MinIO /minio/health/live" "http://127.0.0.1:9000/minio/health/live" 60 2

# PostgreSQL initdb can be slower than MinIO's startup; retry pg_isready
# to avoid a race where MinIO is ready before postgres accepts connections.
log "waiting for postgres readiness (pg_isready)"
pg_ok=0
i=0
while [ "${i}" -lt 60 ]; do
    if ${PC} exec postgres pg_isready -U postgres -d POLARIS >/dev/null 2>&1; then
        pg_ok=1
        log "postgres ready after $((i*2))s"
        break
    fi
    i=$((i+1))
    sleep 2
done
if [ "${pg_ok}" != "1" ]; then
    log "ERROR: postgres pg_isready did not succeed after $((60*2))s"
    exit 1
fi

# ---------------------------------------------------------------- step 2
log "step 2: create polaris_schema (postgres-init)"
${PC} run -T --rm --no-deps postgres-init

# ---------------------------------------------------------------- step 3
log "step 3: bootstrap Polaris realm/credentials (polaris-bootstrap)"
${PC} run -T --rm --no-deps polaris-bootstrap

# ---------------------------------------------------------------- step 4
log "step 4: start polaris"
${PC} up -d polaris
wait_for "Polaris /q/health" "http://127.0.0.1:8182/q/health" 90 2

# ---------------------------------------------------------------- step 5
log "step 5: create MinIO bucket (minio-setup)"
${PC} run -T --rm --no-deps minio-setup

# ---------------------------------------------------------------- step 6
log "step 6: configure Polaris catalog + grants + REST probe (polaris-setup)"
${PC} run -T --rm --no-deps polaris-setup

# ---------------------------------------------------------------- step 7
log "step 7: manual healthcheck refresh (this host does not auto-run healthchecks) + status"
for svc in minio postgres polaris; do
    c="${PROJECT}_${svc}_1"
    if podman ps -aq --filter "name=${c}" | grep -q .; then
        podman healthcheck run "${c}" >/dev/null 2>&1 || log "WARN: healthcheck ${c} non-zero"
    fi
done

log "final status:"
podman ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | grep "${PROJECT}" || true
log "DONE"
