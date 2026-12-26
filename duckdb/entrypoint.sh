#!/bin/bash
set -e

# ── 生成 DuckDB 初始化 SQL ────────────────────────────────────────
cat > /tmp/lakehouse_init.sql <<EOF
-- 加载扩展
LOAD iceberg;
LOAD httpfs;
LOAD aws;

-- MinIO/S3 存储层配置（path-style，HTTP）
CREATE OR REPLACE SECRET minio_secret (
  TYPE S3,
  KEY_ID '${MINIO_ACCESS_KEY}',
  SECRET '${MINIO_SECRET_KEY}',
  REGION '${MINIO_REGION}',
  ENDPOINT '${MINIO_ENDPOINT#http://}',
  USE_SSL false,
  URL_STYLE 'path'
);

-- Polaris REST Catalog 认证
CREATE OR REPLACE SECRET polaris_secret (
  TYPE iceberg,
  CLIENT_ID '${POLARIS_CLIENT_ID}',
  CLIENT_SECRET '${POLARIS_CLIENT_SECRET}'
);

-- Lance S3 存储配置（用于 s3:// 路径访问）
CREATE OR REPLACE SECRET lance_s3_secret (
  TYPE lance,
  PROVIDER credential_chain,
  SCOPE 's3://${MINIO_BUCKET:-lakehouse-bucket}/'
);

-- ATTACH Polaris 作为 Iceberg catalog
ATTACH '${POLARIS_CATALOG}' AS ${POLARIS_CATALOG} (
  TYPE iceberg,
  ENDPOINT '${POLARIS_URI}',
  SECRET polaris_secret
);

-- ATTACH 本地 Lance 目录（可选）
-- ATTACH '/data/lance' AS lance_ns (TYPE lance);

-- 验证
SHOW ALL TABLES;
EOF

echo "[entrypoint] ✅ DuckDB init SQL 已生成"

# ── 执行命令 ─────────────────────────────────────────────────────
echo "[entrypoint] 启动: $*"
exec "$@"
