#!/bin/sh
#
# Idempotent Polaris setup for the new lakehouse stack (local development).
# POSIX sh + curl only (the alpine/curl image has no jq).
#
# Does:
#   1. Obtain an OAuth token for the root principal (token is never printed).
#   2. Ensure catalog "lakehouse_catalog" exists (S3 storage on MinIO,
#      stsUnavailable=true, default-base-location s3://lakehouse-bucket).
#   3. Ensure catalog role "catalog_admin" exists.
#   4. Ensure "catalog_admin" holds the CATALOG_MANAGE_CONTENT grant.
#   5. Verify Iceberg REST: GET namespaces -> 200; create+delete a probe
#      namespace to prove content-management permission; verify no residue.
#
# Re-runnable: every step is existence-checked first; already-present
# entities are skipped. Any hard failure exits non-zero.

set -eu

POLARIS_URL="${POLARIS_URL:-http://polaris:8181}"
REALM="${POLARIS_REALM:-POLARIS}"
CATALOG_NAME="${POLARIS_CATALOG_NAME:-lakehouse_catalog}"
CLIENT_ID="${POLARIS_CLIENT_ID:-root}"
CLIENT_SECRET="${POLARIS_CLIENT_SECRET:-s3cr3t}"
ROLE_NAME="${POLARIS_CATALOG_ADMIN_ROLE:-catalog_admin}"
STORAGE_TYPE="${POLARIS_STORAGE_TYPE:-S3}"
BASE_LOCATION="${POLARIS_BASE_LOCATION:-s3://lakehouse-bucket}"
ENDPOINT="${POLARIS_ENDPOINT:-http://minio:9000}"
REGION="${POLARIS_REGION:-us-west-2}"
PROBE_NAMESPACE="${POLARIS_PROBE_NAMESPACE:-probe_setup_ok}"

fail() {
    echo "[init-polaris] ERROR: $*" >&2
    exit 1
}

# This host's Podman does not auto-run healthchecks, so wait for real readiness
# here instead of relying on compose service_healthy.
echo "[init-polaris] waiting for Polaris readiness at ${POLARIS_URL%/8181}/8182/q/health"
i=0
while [ "$i" -lt 90 ]; do
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
        --noproxy '*' "http://polaris:8182/q/health" 2>/dev/null) || CODE="000"
    [ "$CODE" = "200" ] && break
    i=$((i+1))
    sleep 2
done
[ "$CODE" = "200" ] || fail "Polaris /q/health did not return 200 (last code ${CODE}) after $((i*2))s"
echo "[init-polaris] Polaris is ready"

http() {
    # http METHOD PATH [JSON_BODY]  -> sets CODE and BODY
    METHOD="$1"
    PATH_="$2"
    BODY="${3:-}"
    if [ -n "$BODY" ]; then
        RESP=$(curl -s --noproxy '*' -o /tmp/polaris-resp.$$ -w '%{http_code}' \
            -X "$METHOD" \
            -H "Authorization: Bearer ${TOKEN}" \
            -H 'Accept: application/json' \
            -H 'Content-Type: application/json' \
            -H "Polaris-Realm: ${REALM}" \
            --data "$BODY" \
            "${POLARIS_URL}${PATH_}" 2>/dev/null) || RESP="000"
    else
        RESP=$(curl -s --noproxy '*' -o /tmp/polaris-resp.$$ -w '%{http_code}' \
            -X "$METHOD" \
            -H "Authorization: Bearer ${TOKEN}" \
            -H 'Accept: application/json' \
            -H "Polaris-Realm: ${REALM}" \
            "${POLARIS_URL}${PATH_}" 2>/dev/null) || RESP="000"
    fi
    CODE="${RESP}"
    BODY=$(cat /tmp/polaris-resp.$$ 2>/dev/null || true)
    rm -f /tmp/polaris-resp.$$
}

echo "[init-polaris] step 1: obtain OAuth token for principal '${CLIENT_ID}' in realm '${REALM}'"

TOKEN_RESP=$(curl -s --noproxy '*' -o /tmp/polaris-token.$$ -w '%{http_code}' \
    -X POST \
    -u "${CLIENT_ID}:${CLIENT_SECRET}" \
    -H "Polaris-Realm: ${REALM}" \
    --data 'grant_type=client_credentials' \
    --data 'scope=PRINCIPAL_ROLE:ALL' \
    "${POLARIS_URL}/api/catalog/v1/oauth/tokens" 2>/dev/null) || TOKEN_RESP="000"
TOKEN=$(sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' /tmp/polaris-token.$$ | head -n 1)
rm -f /tmp/polaris-token.$$

[ "${TOKEN_RESP}" = "200" ] || fail "OAuth token request failed with HTTP ${TOKEN_RESP}"
[ -n "${TOKEN}" ] || fail "OAuth token response did not contain access_token (HTTP ${TOKEN_RESP})"
echo "[init-polaris] token obtained (not printed)"

echo "[init-polaris] step 2: ensure catalog '${CATALOG_NAME}' exists"
http GET "/api/management/v1/catalogs"
if [ "${CODE}" != "200" ]; then
    fail "list catalogs failed with HTTP ${CODE}: ${BODY}"
fi
if echo "${BODY}" | grep -q "\"${CATALOG_NAME}\""; then
    echo "[init-polaris] catalog '${CATALOG_NAME}' already exists, skipping creation"
else
    echo "[init-polaris] catalog '${CATALOG_NAME}' not found, creating it"
    http POST "/api/management/v1/catalogs" "{
  \"catalog\": {
    \"name\": \"${CATALOG_NAME}\",
    \"type\": \"INTERNAL\",
    \"readOnly\": false,
    \"properties\": {
      \"default-base-location\": \"${BASE_LOCATION}\"
    },
    \"storageConfigInfo\": {
      \"storageType\": \"${STORAGE_TYPE}\",
      \"allowedLocations\": [\"${BASE_LOCATION}\"],
      \"endpoint\": \"${ENDPOINT}\",
      \"endpointInternal\": \"${ENDPOINT}\",
      \"pathStyleAccess\": true,
      \"region\": \"${REGION}\",
      \"stsUnavailable\": true
    }
  }
}"
    if [ "${CODE}" = "409" ] || [ "${CODE}" = "412" ]; then
        echo "[init-polaris] create catalog returned ${CODE} (created concurrently?), re-checking"
        http GET "/api/management/v1/catalogs"
        [ "${CODE}" = "200" ] || fail "re-check catalogs after conflict failed with HTTP ${CODE}"
        echo "${BODY}" | grep -q "\"${CATALOG_NAME}\"" || fail "catalog '${CATALOG_NAME}' still missing after create attempt"
    elif [ "${CODE}" != "201" ]; then
        fail "create catalog failed with HTTP ${CODE}: ${BODY}"
    fi
    echo "[init-polaris] catalog '${CATALOG_NAME}' created"
fi

echo "[init-polaris] step 3: ensure catalog role '${ROLE_NAME}' exists"
http GET "/api/management/v1/catalogs/${CATALOG_NAME}/catalog-roles"
if [ "${CODE}" != "200" ]; then
    fail "list catalog roles failed with HTTP ${CODE}: ${BODY}"
fi
if echo "${BODY}" | grep -q "\"${ROLE_NAME}\""; then
    echo "[init-polaris] role '${ROLE_NAME}' already exists, skipping creation"
else
    echo "[init-polaris] role '${ROLE_NAME}' not found, creating it"
    http POST "/api/management/v1/catalogs/${CATALOG_NAME}/catalog-roles" "{
  \"catalogRole\": {
    \"name\": \"${ROLE_NAME}\"
  }
}"
    if [ "${CODE}" = "409" ]; then
        echo "[init-polaris] create role returned 409 (already exists), continuing"
    elif [ "${CODE}" != "201" ]; then
        fail "create catalog role failed with HTTP ${CODE}: ${BODY}"
    fi
fi

echo "[init-polaris] step 4: ensure '${ROLE_NAME}' holds CATALOG_MANAGE_CONTENT"
http GET "/api/management/v1/catalogs/${CATALOG_NAME}/catalog-roles/${ROLE_NAME}/grants"
if [ "${CODE}" = "404" ]; then
    fail "catalog role '${ROLE_NAME}' not found (expected created in step 3)"
fi
[ "${CODE}" = "200" ] || fail "list grants for '${ROLE_NAME}' failed with HTTP ${CODE}: ${BODY}"
if echo "${BODY}" | grep -q "CATALOG_MANAGE_CONTENT"; then
    echo "[init-polaris] grant CATALOG_MANAGE_CONTENT on '${ROLE_NAME}' already present, skipping"
else
    echo "[init-polaris] granting CATALOG_MANAGE_CONTENT to '${ROLE_NAME}'"
    http PUT "/api/management/v1/catalogs/${CATALOG_NAME}/catalog-roles/${ROLE_NAME}/grants" "{
  \"grant\": {
    \"type\": \"catalog\",
    \"privilege\": \"CATALOG_MANAGE_CONTENT\"
  }
}"
    if [ "${CODE}" = "409" ]; then
        echo "[init-polaris] grant returned 409 (already granted?), re-checking"
        http GET "/api/management/v1/catalogs/${CATALOG_NAME}/catalog-roles/${ROLE_NAME}/grants"
        [ "${CODE}" = "200" ] || fail "re-check grants failed with HTTP ${CODE}"
        echo "${BODY}" | grep -q "CATALOG_MANAGE_CONTENT" || fail "CATALOG_MANAGE_CONTENT still missing after grant attempt"
    elif [ "${CODE}" != "200" ] && [ "${CODE}" != "201" ]; then
        fail "grant CATALOG_MANAGE_CONTENT failed with HTTP ${CODE}: ${BODY}"
    fi
    echo "[init-polaris] grant CATALOG_MANAGE_CONTENT applied to '${ROLE_NAME}'"
fi

echo "[init-polaris] step 5: verify Iceberg REST access to '${CATALOG_NAME}'"
http GET "/api/catalog/v1/${CATALOG_NAME}/namespaces"
[ "${CODE}" = "200" ] || fail "Iceberg REST GET namespaces failed with HTTP ${CODE}: ${BODY}"
echo "[init-polaris] Iceberg REST GET namespaces returned 200"

echo "[init-polaris] step 6: create+delete probe namespace '${PROBE_NAMESPACE}' (content permission probe)"
http POST "/api/catalog/v1/${CATALOG_NAME}/namespaces" "{
  \"namespace\": [\"${PROBE_NAMESPACE}\"]
}"
if [ "${CODE}" != "200" ] && [ "${CODE}" != "201" ] && [ "${CODE}" != "204" ]; then
    fail "create probe namespace failed with HTTP ${CODE}: ${BODY}"
fi
echo "[init-polaris] probe namespace '${PROBE_NAMESPACE}' created"

http DELETE "/api/catalog/v1/${CATALOG_NAME}/namespaces/${PROBE_NAMESPACE}"
if [ "${CODE}" != "204" ] && [ "${CODE}" != "200" ]; then
    fail "delete probe namespace failed with HTTP ${CODE}: ${BODY}"
fi
echo "[init-polaris] probe namespace '${PROBE_NAMESPACE}' deleted"

http GET "/api/catalog/v1/${CATALOG_NAME}/namespaces"
[ "${CODE}" = "200" ] || fail "final GET namespaces failed with HTTP ${CODE}: ${BODY}"
if echo "${BODY}" | grep -q "\"${PROBE_NAMESPACE}\""; then
    fail "probe namespace '${PROBE_NAMESPACE}' still present after deletion"
fi
echo "[init-polaris] probe namespace residue check passed"

echo "[init-polaris] DONE: catalog '${CATALOG_NAME}' ready (S3/MinIO storage, stsUnavailable=true), role '${ROLE_NAME}' has CATALOG_MANAGE_CONTENT, Iceberg REST verified"
