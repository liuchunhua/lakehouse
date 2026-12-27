#!/usr/bin/env bash
# Build keycloak-engine-group-mapping-1.0.0.jar without host Java/Maven.
#
# Uses javac/jar from the existing local image localhost/kyuubi-spark:1.13.0
# (JDK 17 + /opt/kyuubi/jars on the compile classpath). Never pulls an image.
# The plugin has ZERO extra runtime dependencies: it compiles against
# hadoop-client-api (GroupMappingServiceProvider, Configuration) which the
# Kyuubi distribution already ships in /opt/kyuubi/jars.
#
# Repeatable: safe to run any number of times; output goes to ../jars/.
set -euo pipefail

IMAGE="${KYUUBI_IMAGE:-localhost/kyuubi-spark:1.13.0}"
MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${MODULE_DIR}/../jars"
JAR_NAME="keycloak-engine-group-mapping-1.0.0.jar"

mkdir -p "${OUT_DIR}"

podman run --rm --pull=never -i --user "$(id -u):$(id -g)" \
  --entrypoint bash \
  --userns=keep-id \
  -v "${MODULE_DIR}:/work:ro" \
  -v "${OUT_DIR}:/out" \
  -e "JAR_NAME=${JAR_NAME}" \
  "${IMAGE}" -eu <<'BUILD_EOF'
cd /work
rm -rf /tmp/classes
mkdir -p /tmp/classes

# Compile classpath: Kyuubi distribution jars (hadoop-client-api provides
# org.apache.hadoop.security.GroupMappingServiceProvider, conf.Configuration,
# conf.Configurable). Provided at runtime by the Kyuubi server too — the
# plugin bundles ZERO extra runtime dependencies.
javac --release 17 -Xlint:all -Werror \
  -cp "/opt/kyuubi/jars/*" \
  -d /tmp/classes \
  $(find src/main/java -name '*.java')

jar --create --file "/tmp/${JAR_NAME}" -C /tmp/classes .

cp "/tmp/${JAR_NAME}" "/out/${JAR_NAME}"
echo "== built /out/${JAR_NAME} =="
ls -l "/out/${JAR_NAME}"
jar --list --file "/out/${JAR_NAME}"
BUILD_EOF

echo "OK: ${OUT_DIR}/${JAR_NAME}"
sha256sum "${OUT_DIR}/${JAR_NAME}"
