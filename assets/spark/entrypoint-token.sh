#!/bin/sh
# 启动时获取 Polaris JWT token，然后启动 spark-sql
set -e

echo "Waiting for Polaris..."
until curl -s http://polaris:8181/api/management/v1/ > /dev/null 2>&1; do
  echo "api"
  sleep 2
done

echo "Obtaining Polaris JWT token..."
RESPONSE=$(curl -s -X POST http://polaris:8181/api/catalog/v1/oauth/tokens \
  --user "root:s3cr3t" \
  -H "Polaris-Realm: POLARIS" \
  -d grant_type=client_credentials \
  -d scope=PRINCIPAL_ROLE:ALL)

# 用 sed 从 JSON 中提取 access_token（不依赖 python3/jq）
TOKEN=$(echo "$RESPONSE" | sed -n 's/.*"access_token"\s*:\s*"\([^"]*\)".*/\1/p')

if [ -z "$TOKEN" ]; then
  echo "ERROR: Failed to obtain Polaris access token" >&2
  echo "Response: $RESPONSE" >&2
  exit 1
fi
echo "Token obtained: ${TOKEN:0:30}..."

# 启动 spark-sql，将动态 token 注入 lance.auth_token
exec /opt/spark/bin/spark-sql \
  --conf "spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions,org.lance.spark.extensions.LanceSparkSessionExtensions" \
  --conf "spark.sql.catalog.polaris=org.apache.iceberg.spark.SparkCatalog" \
  --conf "spark.sql.catalog.polaris.type=rest" \
  --conf "spark.sql.catalog.polaris.warehouse=lakehouse_catalog" \
  --conf "spark.sql.catalog.polaris.uri=http://polaris:8181/api/catalog" \
  --conf "spark.sql.catalog.polaris.credential=root:s3cr3t" \
  --conf "spark.sql.catalog.polaris.scope=PRINCIPAL_ROLE:ALL" \
  --conf "spark.sql.catalog.polaris.header.X-Iceberg-Access-Delegation=vended-credentials" \
  --conf "spark.sql.catalog.polaris.s3.endpoint=http://minio:9000" \
  --conf "spark.sql.catalog.polaris.s3.endpoint-override=http://minio:9000" \
  --conf "spark.sql.catalog.polaris.s3.path-style-access=true" \
  --conf "spark.sql.defaultCatalog=polaris" \
  --conf "spark.sql.catalogImplementation=in-memory" \
  --conf "spark.sql.catalog.lance=org.lance.spark.LanceNamespaceSparkCatalog" \
  --conf "spark.sql.catalog.lance.impl=polaris" \
  --conf "spark.sql.catalog.lance.endpoint=http://polaris:8181" \
  --conf "spark.sql.catalog.lance.auth_token=${TOKEN}" \
  --conf "spark.sql.catalog.lance.storage.endpoint=http://minio:9000" \
  --conf "spark.sql.catalog.lance.storage.aws_allow_http=true" \
  --conf "spark.sql.catalog.lance.storage.access_key_id=minio_root" \
  --conf "spark.sql.catalog.lance.storage.secret_access_key=minio123" \
  --conf "spark.driver.extraJavaOptions=-Divy.cache.dir=/tmp -Divy.home=/tmp" \
  "$@"
