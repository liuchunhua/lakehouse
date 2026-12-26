# DuckDB Lakehouse

DuckDB 分析引擎，原生支持 Iceberg 和 Lance 格式。

## 📦 功能特性

| 组件 | 用途 |
|------|------|
| **duckdb** (Python) | DuckDB Python API |
| **iceberg 扩展** | Iceberg 表扫描 + REST Catalog |
| **httpfs + aws 扩展** | S3/MinIO 存储访问 |
| **lance 扩展** | Lance 数据格式 + 向量/全文搜索 |

## 🚀 快速开始

### 构建镜像

```bash
cd duckdb
docker build -t lakehouse-duckdb .
```

### 启动

```bash
# 使用 docker compose（依赖 polaris + minio）
docker compose run --rm duckdb

# 或直接运行
docker run -it --rm lakehouse-duckdb
```

## 🧊 Iceberg 使用

DuckDB 支持两种 Iceberg 使用模式：

### 模式一：直接扫描表文件（只读）

适用于直接访问 Iceberg 表文件，无需连接 Catalog。

```sql
-- 加载扩展
LOAD iceberg;
LOAD httpfs;
LOAD aws;

-- 配置 MinIO/S3 存储
CREATE SECRET minio_secret (
  TYPE S3,
  KEY_ID 'minio_root',
  SECRET 'minio123',
  REGION 'us-west-2',
  ENDPOINT 'minio:9000',
  USE_SSL false,
  URL_STYLE 'path'
);

-- 扫描本地 Iceberg 表
SELECT * FROM iceberg_scan('/data/warehouse/table');

-- 扫描 S3 Iceberg 表
SELECT * FROM iceberg_scan('s3://lakehouse-bucket/path/table');

-- 时间旅行（按时间戳）
SELECT * FROM iceberg_scan('/data/table', 
  snapshot_from_timestamp => TIMESTAMP '2026-06-12 12:00:00');

-- 时间旅行（按快照 ID）
SELECT * FROM iceberg_scan('/data/table', 
  snapshot_from_id => 3776207205136740581);

-- 查看 Iceberg 元数据
SELECT * FROM iceberg_metadata('/data/table');

-- 查看快照历史
SELECT * FROM iceberg_snapshots('/data/table');
```

**常用参数：**

| 参数 | 类型 | 说明 |
|------|------|------|
| `allow_moved_paths` | BOOLEAN | 允许扫描已移动的表 |
| `snapshot_from_id` | UBIGINT | 按快照 ID 访问 |
| `snapshot_from_timestamp` | TIMESTAMP | 按时间戳访问 |
| `version` | VARCHAR | 指定版本或 '?' 启用版本猜测 |
| `metadata_compression_codec` | VARCHAR | 元数据压缩格式（如 'gzip'） |

### 模式二：REST Catalog（完整功能）

连接 Polaris REST Catalog，支持完整的 CRUD 操作。

```sql
-- 加载扩展
LOAD iceberg;
LOAD httpfs;
LOAD aws;

-- 配置 S3 存储
CREATE SECRET minio_secret (
  TYPE S3,
  KEY_ID 'minio_root',
  SECRET 'minio123',
  REGION 'us-west-2',
  ENDPOINT 'minio:9000',
  USE_SSL false,
  URL_STYLE 'path'
);

-- 配置 Polaris 认证
CREATE SECRET polaris_secret (
  TYPE iceberg,
  CLIENT_ID 'root',
  CLIENT_SECRET 's3cr3t'
);

-- ATTACH Polaris Catalog
ATTACH 'lakehouse_catalog' AS lakehouse_catalog (
  TYPE iceberg,
  ENDPOINT 'http://polaris:8181',
  SECRET polaris_secret
);

-- 查看所有表
SHOW ALL TABLES;

-- 查询表
SELECT * FROM lakehouse_catalog.my_schema.my_table;

-- 创建 Schema
CREATE SCHEMA lakehouse_catalog.my_schema;

-- 创建表
CREATE TABLE lakehouse_catalog.my_schema.users (
  id INTEGER,
  name VARCHAR,
  email VARCHAR,
  created_at TIMESTAMP
);

-- 插入数据
INSERT INTO lakehouse_catalog.my_schema.users VALUES 
  (1, 'Alice', 'alice@example.com', CURRENT_TIMESTAMP),
  (2, 'Bob', 'bob@example.com', CURRENT_TIMESTAMP);

-- 更新数据
UPDATE lakehouse_catalog.my_schema.users 
SET email = 'new@example.com' WHERE id = 1;

-- 删除数据
DELETE FROM lakehouse_catalog.my_schema.users WHERE id = 2;

-- 时间旅行
SELECT * FROM lakehouse_catalog.my_schema.users 
  AT (TIMESTAMP => TIMESTAMP '2026-06-12 12:00:00');

-- 查看表属性
SELECT * FROM iceberg_table_properties(lakehouse_catalog.my_schema.users);

-- 设置表属性
CALL set_iceberg_table_properties(
  lakehouse_catalog.my_schema.users,
  {'write.update.mode': 'merge-on-read'}
);
```

**ATTACH 参数：**

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `ENDPOINT` | - | REST Catalog URL |
| `SECRET` | - | 认证 Secret 名称 |
| `DEFAULT_REGION` | - | 存储层默认区域 |
| `ACCESS_DELEGATION_MODE` | vended_credentials | 访问委托模式 |
| `SUPPORT_NESTED_NAMESPACES` | true | 支持嵌套命名空间 |

**限制：**
- 不支持 `MERGE INTO`
- 不支持 `ALTER TABLE`
- UPDATE/DELETE 仅支持非分区、非排序表
- 仅支持 merge-on-read 模式

## 🗡️ Lance 使用

Lance 是面向 ML/AI 工作负载的高性能列式格式。

### 基本操作

```sql
-- 加载扩展
LOAD lance;

-- 查询本地 Lance 数据集
SELECT * FROM '/data/dataset.lance' LIMIT 10;

-- 查询 S3 Lance 数据集
SELECT * FROM 's3://lakehouse-bucket/path/dataset.lance' LIMIT 10;

-- 写入 Lance 数据集（覆盖）
COPY (
  SELECT 1::BIGINT AS id, 'Alice' AS name
  UNION ALL
  SELECT 2::BIGINT AS id, 'Bob' AS name
) TO '/data/output.lance' (
  FORMAT lance,
  MODE 'overwrite'
);

-- 追加数据
COPY (
  SELECT 3::BIGINT AS id, 'Charlie' AS name
) TO '/data/output.lance' (
  FORMAT lance,
  MODE 'append'
);

-- 创建空数据集（仅 Schema）
COPY (
  SELECT 1::BIGINT AS id, 'x'::VARCHAR AS name
  WITH NO DATA
) TO '/data/empty.lance' (
  FORMAT lance,
  MODE 'overwrite',
  WRITE_EMPTY_FILE true
);
```

### 命名空间模式

```sql
-- ATTACH Lance 目录作为命名空间
ATTACH '/data/lance' AS lance_ns (TYPE lance);

-- 使用 CREATE TABLE 创建数据集
CREATE TABLE lance_ns.main.my_table (id BIGINT, name VARCHAR);

-- 使用 CTAS 创建并填充
CREATE TABLE lance_ns.main.users AS
  SELECT 1::BIGINT AS id, 'Alice' AS name
  UNION ALL
  SELECT 2::BIGINT AS id, 'Bob' AS name;
```

### 向量搜索

```sql
-- 向量搜索
SELECT id, label, _distance
FROM lance_vector_search(
  '/data/vectors.lance', 
  'embedding',
  [0.1, 0.2, 0.3, 0.4]::FLOAT[4],
  k = 10,
  prefilter = true
)
ORDER BY _distance ASC;
```

### 全文搜索

```sql
-- 全文搜索
SELECT id, text, _score
FROM lance_fts(
  '/data/docs.lance',
  'content',
  'search keyword',
  k = 10,
  prefilter = true
)
ORDER BY _score DESC;
```

### 混合搜索

```sql
-- 混合搜索（向量 + 全文）
SELECT id, _hybrid_score, _distance, _score
FROM lance_hybrid_search(
  '/data/dataset.lance',
  'embedding', [0.1, 0.2, 0.3]::FLOAT[3],
  'text', 'keyword',
  k = 10,
  prefilter = false,
  alpha = 0.5,
  oversample_factor = 4
)
ORDER BY _hybrid_score DESC;
```

### Lance Secret 配置

```sql
-- 用于 S3 路径访问
CREATE SECRET lance_s3_secret (
  TYPE lance,
  PROVIDER credential_chain,
  SCOPE 's3://lakehouse-bucket/'
);
```

**支持平台：** linux_amd64, linux_arm64, osx_arm64, windows_amd64

## 🐍 Python API

```python
import duckdb

# 创建连接
con = duckdb.connect()

# 加载扩展
con.execute("LOAD iceberg")
con.execute("LOAD httpfs")
con.execute("LOAD aws")
con.execute("LOAD lance")

# 配置存储
con.execute("""
  CREATE SECRET minio_secret (
    TYPE S3,
    KEY_ID 'minio_root',
    SECRET 'minio123',
    ENDPOINT 'minio:9000',
    USE_SSL false,
    URL_STYLE 'path'
  )
""")

# 连接 Polaris
con.execute("""
  CREATE SECRET polaris_secret (
    TYPE iceberg,
    CLIENT_ID 'root',
    CLIENT_SECRET 's3cr3t'
  )
""")

con.execute("""
  ATTACH 'lakehouse_catalog' AS lakehouse_catalog (
    TYPE iceberg,
    ENDPOINT 'http://polaris:8181',
    SECRET polaris_secret
  )
""")

# 查询
df = con.execute("SELECT * FROM lakehouse_catalog.my_schema.my_table").fetchdf()
print(df)

# 写入 Lance
con.execute("""
  COPY (SELECT 1 AS id, 'test' AS name)
  TO '/data/output.lance' (FORMAT lance, MODE 'overwrite')
""")
```

## 🔧 环境变量

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `POLARIS_URI` | `http://polaris:8181` | Polaris REST API |
| `POLARIS_REALM` | `POLARIS` | Polaris Realm |
| `POLARIS_CLIENT_ID` | `root` | OAuth Client ID |
| `POLARIS_CLIENT_SECRET` | `s3cr3t` | OAuth Client Secret |
| `POLARIS_CATALOG` | `lakehouse_catalog` | Catalog 名称 |
| `MINIO_ENDPOINT` | `http://minio:9000` | MinIO 端点 |
| `MINIO_ACCESS_KEY` | `minio_root` | S3 访问密钥 |
| `MINIO_SECRET_KEY` | `minio123` | S3 密钥 |
| `MINIO_REGION` | `us-west-2` | S3 区域 |
| `MINIO_BUCKET` | `lakehouse-bucket` | 默认桶 |

## 📚 参考文档

- [DuckDB Iceberg 扩展](https://duckdb.org/docs/lts/core_extensions/iceberg/overview)
- [DuckDB Iceberg REST Catalogs](https://duckdb.org/docs/lts/core_extensions/iceberg/iceberg_rest_catalogs)
- [DuckDB Lance 扩展](https://duckdb.org/docs/lts/core_extensions/lance)
- [Apache Iceberg](https://iceberg.apache.org/)
- [Lance 格式](https://lancedb.github.io/lance/)
