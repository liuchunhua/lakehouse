#!/usr/bin/env bash
# In-container self-tests for the Keycloak Bearer provider (no Keycloak needed).
# Uses the existing local Kyuubi/Spark image for JDK 17; never pulls images.
set -euo pipefail

IMAGE="${KYUUBI_IMAGE:-localhost/kyuubi-spark:1.13.0}"
MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

podman run --rm --pull=never -i --user "$(id -u):$(id -g)" --userns=keep-id \
  --entrypoint bash \
  -v "${MODULE_DIR}:/work:ro" \
  -e KEYCLOAK_ISSUER=http://issuer.test/realms/lakehouse \
  -e KEYCLOAK_JWKS_URI=http://127.0.0.1:18087/jwks \
  -e KEYCLOAK_AUDIENCE=kyuubi \
  -e KEYCLOAK_ALLOWED_AZP=kyuubi-rest,kyuubi-local-cli,kyuubi-automation \
  "${IMAGE}" -eu <<'TEST_EOF'
cd /work
rm -rf /tmp/test-classes
mkdir -p /tmp/test-classes
javac --release 17 --add-modules jdk.httpserver \
  -cp "/opt/kyuubi/jars/*" \
  -d /tmp/test-classes \
  $(find src/main/java src/test/java -name '*.java')
java --add-modules jdk.httpserver \
  -cp "/tmp/test-classes:/opt/kyuubi/jars/*" \
  com.lakehouse.kyuubi.auth.KeycloakBearerProviderSelfTest
TEST_EOF
