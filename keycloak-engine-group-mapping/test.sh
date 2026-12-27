#!/usr/bin/env bash
# In-container offline self-tests for KeycloakEngineGroupMapping.
# Uses the existing local Kyuubi/Spark image for JDK 17; never pulls images.
# A fake Keycloak runs inside the test JVM on 127.0.0.1 (JDK HttpServer) —
# no real Keycloak/Kyuubi containers are touched.
#
# Output: PASS/FAIL per check + summary; full log tee'd to
#   /mnt/STORE/lakehouse-evidence/keycloak-engine-group-mapping.log
#   (outside /tmp, which a host reboot wipes; override with LOG_FILE=...).
set -euo pipefail

IMAGE="${KYUUBI_IMAGE:-localhost/kyuubi-spark:1.13.0}"
MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${LOG_FILE:-/mnt/STORE/lakehouse-evidence/keycloak-engine-group-mapping.log}"

mkdir -p "$(dirname "${LOG_FILE}")"

podman run --rm --pull=never -i --user "$(id -u):$(id -g)" --userns=keep-id \
  --entrypoint bash \
  -v "${MODULE_DIR}:/work:ro" \
  "${IMAGE}" -eu <<'TEST_EOF' 2>&1 | tee "${LOG_FILE}"
cd /work
rm -rf /tmp/test-classes
mkdir -p /tmp/test-classes
javac --release 17 --add-modules jdk.httpserver \
  -cp "/opt/kyuubi/jars/*" \
  -d /tmp/test-classes \
  $(find src/main/java src/test/java -name '*.java')
java --add-modules jdk.httpserver \
  -Djava.util.logging.ConsoleHandler.level=ALL \
  -cp "/tmp/test-classes:/opt/kyuubi/jars/*" \
  com.lakehouse.kyuubi.group.KeycloakEngineGroupMappingSelfTest
TEST_EOF

echo "log: ${LOG_FILE}"
