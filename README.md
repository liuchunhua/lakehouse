# Lakehouse 数据湖仓平台

基于 Apache Polaris Catalog、MinIO、PostgreSQL 和 Apache Spark 构建的现代化数据湖仓平台。

## 📋 项目简介

本项目提供了一个完整的数据湖仓解决方案，集成了以下核心组件：

- **Apache Polaris** - 开源元数据管理服务，支持多 Catalog 和细粒度访问控制
- **MinIO** - 高性能对象存储，用于数据湖的底层存储
- **PostgreSQL** - 关系型数据库，用于 Polaris 的元数据持久化
- **Apache Spark** - 分布式计算引擎，支持 SQL 查询和数据处理
- **Apache Iceberg** - 开放表格式，提供 ACID 事务和时间旅行能力
- **Lance** - 高性能列式数据格式，适用于 AI/ML 工作负载
- **Curvine** - AI-Native & Cloud-Native 高性能分布式缓存文件系统，为对象存储提供 POSIX 语义和多层缓存加速

## 💡 透明缓存架构

Curvine 通过 `S3aProxyFileSystem` 提供对 Spark 的透明缓存加速：

```
Spark 读取 Iceberg/Lance 数据文件
        ↓
S3aProxyFileSystem.open()
        ↓
   [Hit] → Curvine 缓存返回 (内存/SSD)
   [Miss] → 从 MinIO S3 拉取 → 写入缓存 → 返回
```

- **零代码修改**: Spark 仍然使用 `s3a://` 协议读取 Iceberg 表，无需更改 SQL 或存储路径
- **自动回退**: 缓存读取失败时自动回退到直接读取 MinIO
- **Polaris**: 作为 Catalog 元数据服务，不产生数据文件 I/O，无需缓存
- **Spark**: 所有通过 Iceberg Catalog 读取的 Parquet/Lance 数据文件自动缓存

## 🏗️ 架构组件

### 服务概览

| 服务 | 端口 | 说明 |
|------|------|------|
| MinIO | 9000 (API), 9001 (Console) | 对象存储服务 |
| PostgreSQL | 5432 | 元数据持久化存储 |
| Polaris | 8181 (API), 8182 (Management), 5005 (Debug) | 元数据管理服务 |
| Spark SQL | 4040-4045 | SQL 查询引擎 |
| Curvine Master | 8995 (RPC), 8996 (Raft), 9002 (Web) | 元数据管理 + Raft 协调 |
| Curvine Worker | 8997 (RPC), 9003 (Web) | 数据存储 + 多层缓存 |

### 目录结构

```
lakehouse/
├── docker-compose.yml          # 主编排文件（包含所有服务）
├── minio/
│   └── docker-compose.yml      # MinIO 独立编排
├── postgres/
│   ├── docker-compose-postgres.yml  # PostgreSQL 独立编排
│   └── postgresql.conf         # PostgreSQL 配置
├── polaris/
│   └── docker-compose.yml      # Polaris 独立编排
├── spark/
│   └── docker-compose.yml      # Spark 独立编排
├── jars/                       # Spark 扩展 JAR 包
│   ├── iceberg-spark-runtime-4.1_2.13-1.12.0-SNAPSHOT.jar
│   ├── iceberg-aws-bundle-1.12.0-SNAPSHOT.jar
│   ├── lance-spark-bundle-4.1_2.13-0.5.0.jar
│   └── lance-namespace-polaris-0.3.0-bundle.jar
└── assets/
    ├── polaris/                # Polaris 初始化脚本
    │   ├── obtain-token.sh
    │   ├── create-catalog.sh
    │   └── simple-setup-config.yaml
    └── spark/
        └── entrypoint-token.sh # Spark 启动脚本
└── curvine/                    # Curvine 分布式缓存模块
    ├── docker-compose.yml      # Curvine 独立编排
    └── conf/
        └── curvine-cluster.toml  # Curvine 集群配置
```

## 🚀 快速开始

### 前置要求

- Docker 20.10+ 和 Docker Compose 2.0+
- 至少 8GB 可用内存
- 至少 10GB 可用磁盘空间

### 启动完整环境

使用主编排文件启动所有服务：

```bash
docker compose up -d
```

服务启动顺序：
1. MinIO 和 PostgreSQL 首先启动
2. Polaris 等待数据库就绪后启动
3. Spark SQL 在所有服务完成后启动
4. Curvine Master 等待 MinIO 就绪后启动
5. Curvine Worker 等待 Master 就绪后启动
6. Curvine Init 自动挂载 MinIO S3 桶为 UFS

### 分步启动（可选）

如果需要分步启动各个组件：

```bash
# 1. 启动 MinIO
cd minio && docker compose up -d

# 2. 启动 PostgreSQL
cd ../postgres && docker compose -f docker-compose-postgres.yml up -d

# 3. 启动 Polaris
cd ../polaris && docker compose up -d

# 4. 启动 Spark
cd ../spark && docker compose up -d

# 5. 启动 Curvine
cd ../curvine && docker compose up -d
```

## 🔧 配置说明

### 默认凭据

| 服务 | 用户名 | 密码 |
|------|--------|------|
| MinIO | `minio_root` | `minio123` |
| PostgreSQL | `postgres` | `postgres123` |
| Polaris | `root` | `s3cr3t` |
| Curvine | N/A (RPC) | N/A |

### MinIO 配置

- API 端点：`http://localhost:9000`
- 控制台：`http://localhost:9001`
- 默认桶：`lakehouse-bucket`

### Curvine 配置

- Master RPC：`http://localhost:8995`
- Master Web UI：`http://localhost:9002`
- Worker RPC：`http://localhost:8997`
- Worker Web UI：`http://localhost:9003`
- UFS 挂载：MinIO S3 `s3://lakehouse-bucket/` → Curvine `/`
- 缓存策略：内存 / SSD 多层缓存（可通过 `curvine-cluster.toml` 调整）

### Polaris 配置

- REST API：`http://localhost:8181`
- Management API：`http://localhost:8182`
- Realm：`POLARIS`
- 默认 Catalog：`lakehouse_catalog`
- 存储位置：`s3://lakehouse-bucket`

### Spark 配置

Spark SQL 已预配置以下扩展：
- Iceberg Spark Extensions
- Polaris REST Catalog 集成
- S3/MinIO 存储支持
- Lance 数据格式支持

## 💡 使用示例

### 访问 MinIO 控制台

打开浏览器访问：`http://localhost:9001`

使用凭据登录：
- Username: `minio_root`
- Password: `minio123`

### 使用 Curvine CLI

进入 Curvine Master 容器操作分布式文件系统：

```bash
# 查看挂载表
podman exec curvine-master cv mount --check

# 查看文件系统根目录
podman exec curvine-master cv fs ls /

# 创建目录
podman exec curvine-master cv fs mkdir /mydata

# 查看集群状态
podman exec curvine-master cv report

# 查看完整帮助
podman exec curvine-master cv --help
```

Curvine 通过 OpenDAL 连接 MinIO S3 作为底层存储（UFS），提供:
- 对 MinIO 对象存储的 POSIX 语义访问
- 内存 + SSD 多层缓存加速
- 与 Spark/Iceberg 的无缝集成

### 透明缓存加速

Spark 通过 `S3aProxyFileSystem` 实现对 Iceberg/Lance 数据读取的透明缓存：

```sql
-- 零代码修改，SQL 完全透明
SELECT * FROM polaris.test_ns.my_table;
-- ↑ 读取 s3a:// 数据文件时自动走 Curvine 缓存
--   Cache Hit:  Worker 本地内存/SSD 返回
--   Cache Miss: 从 MinIO 拉取 → 缓存 → 返回
```

关键配置（已在 `entrypoint-token.sh` 中预配置）：
- `spark.hadoop.fs.s3a.impl=io.curvine.S3aProxyFileSystem` — 代理 S3A 读取
- `spark.hadoop.fs.cv.default.master_addrs=curvine-master:8995` — 连接 Curvine
- `spark.hadoop.fs.cv.enable_fallback_read_ufs=true` — 缓存读取失败自动回退到 MinIO
- `spark.hadoop.fs.cv.storage_type=MEM` — 内存优先缓存

缓存加速范围：
- ✅ Iceberg Parquet 数据文件读取
- ✅ Lance 数据文件读取
- ❌ 写入操作仍直接写入 MinIO（缓存只读加速）

Polaris 是纯元数据 Catalog 服务，不产生数据文件 I/O，不需要缓存加速。

### 使用 Spark SQL

进入 Spark SQL 交互模式：

```bash
podman-compose -f spark/docker-compose.yml run --rm spark-sql
```

示例查询：

```sql
-- 创建数据库
CREATE DATABASE IF NOT EXISTS mydb;

-- 创建 Iceberg 表
CREATE TABLE mydb.my_table (
    id INT,
    name STRING,
    value DOUBLE
) USING iceberg;

-- 插入数据
INSERT INTO mydb.my_table VALUES (1, 'test', 100.0);

-- 查询数据
SELECT * FROM mydb.my_table;


CREATE TABLE lakehouse_catalog.test_ns.my_table (
    id INT,
    name STRING,
    value DOUBLE
);

INSERT INTO lakehouse_catalog.test_ns.my_table VALUES (1, 'test', 100.0);

select * from lakehouse_catalog.test_ns.my_table;
```

### 使用 Polaris API

获取访问令牌：

```bash
curl -X POST http://localhost:8181/api/catalog/v1/oauth/tokens \
  -d "grant_type=client_credentials&client_id=root&client_secret=s3cr3t&scope=PRINCIPAL_ROLE:ALL"
```

列出 Catalogs：

```bash
curl -H "Authorization: Bearer <TOKEN>" \
  http://localhost:8181/api/management/v1/catalogs
```

## 🔌 扩展功能

### Iceberg 表格式

项目集成了 Apache Iceberg，提供以下能力：
- ACID 事务支持
- 时间旅行查询
- 模式演化
- 隐藏分区

### Lance 数据格式

支持 Lance 高性能列式格式，适用于：
- 向量数据存储
- 机器学习特征工程
- 大规模数据分析

### 多存储后端支持

Polaris 支持多种存储类型：
- 本地文件系统
- Amazon S3 / MinIO
- Google Cloud Storage
- Azure Blob Storage

## 🛠️ 开发调试

### 查看服务日志

```bash
# 查看所有服务日志
docker compose logs -f

# 查看特定服务日志
docker compose logs -f polaris
docker compose logs -f spark-sql
```

### 调试模式

Polaris 已启用 Java 调试模式：
- 调试端口：`5005`
- 可在 IDE 中配置远程调试

### Spark UI

Spark Web UI 可通过以下端口访问：
- `http://localhost:4040` - Spark Application UI

## 🧹 清理环境

停止并移除所有容器：

```bash
docker compose down
```

删除数据卷（⚠️ 会清除所有数据）：

```bash
docker compose down -v
```

## 📝 环境变量

可通过环境变量自定义配置：

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `MINIO_ROOT_USER` | `minio_root` | MinIO 用户名 |
| `MINIO_ROOT_PASSWORD` | `minio123` | MinIO 密码 |
| `POSTGRES_PASSWORD` | `postgres123` | PostgreSQL 密码 |
| `POLARIS_PERSISTENCE_TYPE` | `relational-jdbc` | Polaris 持久化类型 |
| `AWS_ACCESS_KEY_ID` | `minio_root` | S3 访问密钥 ID |
| `AWS_SECRET_ACCESS_KEY` | `minio123` | S3 访问密钥 |

## 📄 许可证

本项目遵循 Apache License 2.0。详见 [LICENSE](LICENSE) 文件。

## 🤝 贡献

欢迎提交 Issue 和 Pull Request！

## 📚 参考资料

- [Apache Polaris 文档](https://polaris.apache.org/)
- [Apache Iceberg 文档](https://iceberg.apache.org/)
- [Apache Spark 文档](https://spark.apache.org/)
- [MinIO 文档](https://min.io/docs/)
- [Lance 文档](https://lancedb.github.io/lance/)
- [Curvine 文档](https://curvineio.github.io/docs/Overview/instroduction)
