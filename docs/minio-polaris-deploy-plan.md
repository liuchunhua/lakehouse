# MinIO + Polaris 基础层部署方案

> 状态：已执行并通过验收（2026-12-26）｜ 范围：新栈基础层（MinIO、PostgreSQL、Polaris 1.10.0）
>
> **2026-12-27 补充**：主机重启后基础层按 `bash kyuubi/up.sh` 幂等恢复，rc=0（MinIO bucket、`polaris_schema`、realm `POLARIS`、catalog `lakehouse_catalog` 与 `analytics/`、`finance/` 数据均完好）。本文引用的 `/tmp/...` 证据已随主机关机丢失，证据根目录现为 `/mnt/STORE/lakehouse-evidence/`。另记：所有 Spark 引擎共用 Polaris `root` principal 与 MinIO root 静态凭据访问数据，Polaris 在本栈中**只做元数据目录、不做权限判定**，权限完全由 Spark 内的 Ranger AuthZ 执行——生产化需改为 per-user principal 或 vended credentials。
>
> 本方案只部署并验证对象存储与元数据目录服务；Kyuubi、Spark、Ranger 仍留待后续阶段。旧的根目录 `docker-compose.yml`、`minio/`、`polaris/`、`postgres/` 等原型文件与数据卷保持不动。

## 1. 目标

在新栈独立编排目录 `/mnt/STORE/lakehouse/kyuubi/` 下，建立可独立起停的基础层：

- MinIO：S3 对象存储与 Console，创建 bucket `lakehouse-bucket`。
- PostgreSQL 18.4：Polaris 元数据数据库 `POLARIS`，并预留后续 Ranger 共用。
- Polaris 1.10.0：realm `POLARIS`，REST Catalog 端口 8181、健康检查端口 8182；创建 catalog `lakehouse_catalog`，使用 MinIO S3 存储。

验收以“服务健康 + 重启/重复执行不报错 + MinIO 可读写 + Polaris REST/Management API 鉴权可用 + catalog 可创建/列举 namespace”为准。本阶段不启动常驻的 Kyuubi/Spark/Ranger；另外用一次性 Spark 3.5.10 + Iceberg 1.12.0 容器验证了经 Polaris REST 读写 MinIO 表（结果见第 8 节）。

## 2. 编排与命名

- 新 Compose 文件：`/mnt/STORE/lakehouse/kyuubi/docker-compose.yml`
- 项目名（`podman-compose -p`）：`lakehouse_kyuubi`
- 网络：项目默认网络，服务别名固定为 `minio`、`postgres`、`polaris`（后续 Kyuubi/Spark 直接按别名访问）
- 端口只绑定 `127.0.0.1`，避免暴露到局域网：

| 服务 | 镜像（本机已有，不拉取） | 宿主端口 | 持久化 |
|---|---|---|---|
| `minio` | `docker.1ms.run/pgsty/minio:RELEASE.2026-08-04T00-00-00Z` | `127.0.0.1:9000`（S3 API）、`127.0.0.1:9001`（Console） | `minio-data:/data` |
| `minio-setup` | `docker.1ms.run/pgsty/mc:RELEASE.2026-12-26T00-00-00Z` | 无 | 一次性：创建 `lakehouse-bucket`（`mb --ignore-existing`） |
| `postgres` | `docker.io/library/postgres:18.4` | `127.0.0.1:5432` | `postgres-data:/var/lib/postgresql` |
| `postgres-init` | `docker.io/library/postgres:18.4` | 无 | 一次性：`CREATE SCHEMA IF NOT EXISTS polaris_schema AUTHORIZATION postgres;` |
| `polaris-bootstrap` | `docker.1ms.run/apache/polaris-admin-tool:1.10.0` | 无 | 一次性：初始化 schema 表并创建 root 凭据 |
| `polaris` | `docker.1ms.run/apache/polaris:1.10.0` | `127.0.0.1:8181`（REST/Management）、`127.0.0.1:8182`（health/metrics） | 元数据在 PostgreSQL |
| `polaris-setup` | `docker.1ms.run/alpine/curl:8.19.0` | 无 | 一次性：取得 token、创建 catalog、授予 `CATALOG_MANAGE_CONTENT`、验证 Iceberg REST |

启动命令（实际实现）：

```bash
cd /mnt/STORE/lakehouse
bash kyuubi/up.sh
```

> 实际未用 `podman-compose up -d` 直接拉起全栈，原因：本机 Podman 不会自动执行 healthcheck；且 podman-compose 会把 `depends_on` 转成 Podman `--requires`，依赖的一次性容器退出后再启动下游会报 `container state improper`。因此 Compose 只定义服务（无跨服务 `depends_on`，保留 healthcheck 定义），由 `up.sh` 顺序启动常驻服务、用 `run -T --rm --no-deps` 执行一次性任务并轮询真实就绪端点，最后手工触发一次 `podman healthcheck run` 刷新状态。

## 3. 关键配置（本机开发凭据，不用于生产）

| 项目 | 值 |
|---|---|
| MinIO root | `minio_root` / `minio123` |
| PostgreSQL | `postgres` / `postgres123`，库 `POLARIS`，schema `polaris_schema` |
| Polaris realm / root | `POLARIS` / `root:s3cr3t` |
| Catalog | `lakehouse_catalog`（`INTERNAL`，可写） |
| Bucket / 基础位置 | `lakehouse-bucket` / `s3://lakehouse-bucket` |
| S3（Polaris 视角） | endpoint 与 endpointInternal 均为 `http://minio:9000`，`pathStyleAccess=true`，`region=us-west-2` |

要点：

1. **Polaris 1.10 不会自动创建数据库 schema**，必须先执行 `CREATE SCHEMA polaris_schema`；`polaris-admin-tool` 与 Polaris Server 的 JDBC URL 使用 `jdbc:postgresql://postgres:5432/POLARIS?currentSchema=polaris_schema`。
2. **MinIO 不使用 STS 凭据下发**：创建 catalog 时 `storageConfigInfo` 设置 `"stsUnavailable": true`，后续 Spark 客户端使用静态 S3 凭据（见第 6 节），不要发送 `X-Iceberg-Access-Delegation: vended-credentials`。
3. S3 endpoint 使用 Compose 内服务名 `http://minio:9000`；因此 Spark/Kyuubi 客户端应运行在同一 Compose 网络内，或自行处理主机到服务名的映射。
4. 本阶段使用 `stsUnavailable` 与静态凭据属于本地开发取舍；生产环境应改用支持 STS 的对象存储与凭据下发。
5. 初始化脚本与一次性任务必须幂等：重复执行 `bash kyuubi/up.sh` 不应因 catalog/role/grant 已存在而失败；失败时退出码非零。

## 4. 实施步骤

1. 新建 `kyuubi/docker-compose.yml` 与 `assets/polaris/init-polaris.sh`；不改动旧原型文件。
2. 启动 `minio` 与 `postgres`，等待 MinIO 健康与 `pg_isready` → `postgres-init` 创建 `polaris_schema` → `polaris-bootstrap` 初始化表与 root。
3. 启动 `polaris`（连接 PostgreSQL，静态 S3 凭据），等待 `/q/health` 健康。
4. 运行 `minio-setup` 创建 bucket；运行 `polaris-setup`：OAuth token → catalog 存在性检查/创建 → 给 `catalog_admin` 授予 `CATALOG_MANAGE_CONTENT` → 用 Iceberg REST 接口校验 namespace 访问。
5. 进行幂等复跑、服务日志检查与端到端 REST 验收；如有失败，修复后重跑并记录证据。
6. 将验证证据与最终服务状态汇总报告；不提交 Git commit。

## 5. 验收清单

- [x] `podman-compose -p lakehouse_kyuubi -f kyuubi/docker-compose.yml config` 通过。
- [x] `podman ps`：`lakehouse_kyuubi_minio_1`、`lakehouse_kyuubi_postgres_1`、`lakehouse_kyuubi_polaris_1` 运行且 healthy（本机自动 healthcheck 不触发，由 `up.sh` 末尾手工刷新）；`minio-setup`、`postgres-init`、`polaris-bootstrap`、`polaris-setup` 均以退出码 0 完成。
- [x] `127.0.0.1:9000` 健康检查 200；`lakehouse-bucket` 存在，可用 mc 写入/读回一个探针对象并删除。
- [x] PostgreSQL `POLARIS` 库存在 `polaris_schema` 及 Polaris 表（8 张表），`version` 表记录 `version=6`。
- [x] `127.0.0.1:8182/q/health` 为 UP；root 可通过 OAuth 取得 token。
- [x] Management API 可见 `lakehouse_catalog`，其 `storageConfigInfo` 为 S3、endpoint 指向 MinIO、`stsUnavailable=true`；`catalog_admin` 具有 `CATALOG_MANAGE_CONTENT`。
- [x] Iceberg REST 接口 `GET /api/catalog/v1/lakehouse_catalog/namespaces` 返回 200；可创建并删除一个临时 namespace 证明写权限。
- [x] 重复运行 `bash kyuubi/up.sh` 不产生重复实体/错误；`polaris` 日志无数据库 schema、S3 或权限类致命错误。
- [x] 旧的根目录 Compose 与旧模块文件未被改动；旧数据卷未被删除。
- [x] 额外：Spark 3.5.10 + Iceberg 1.12.0 经 Polaris REST 向 MinIO 建表、写入 3 行、读取并清理成功。

## 6. 对后续 Kyuubi/Spark 阶段的配置影响

MinIO 不启用 STS，因此后续 Spark/Kyuubi 侧需在 catalog 配置中直接提供静态 S3 凭据与 S3 连接参数，并且不要发送 vended-credentials 头。2026-12-26 已用 Spark 3.5.10 + Iceberg 1.12.0 实测通过的配置如下：

```properties
spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions
spark.sql.defaultCatalog=polaris
spark.sql.catalog.polaris=org.apache.iceberg.spark.SparkCatalog
spark.sql.catalog.polaris.type=rest
spark.sql.catalog.polaris.uri=http://polaris:8181/api/catalog
spark.sql.catalog.polaris.warehouse=lakehouse_catalog
spark.sql.catalog.polaris.credential=root:s3cr3t
spark.sql.catalog.polaris.scope=PRINCIPAL_ROLE:ALL
spark.sql.catalog.polaris.s3.access-key-id=minio_root
spark.sql.catalog.polaris.s3.secret-access-key=minio123
spark.sql.catalog.polaris.s3.endpoint=http://minio:9000
spark.sql.catalog.polaris.s3.path-style-access=true
spark.sql.catalog.polaris.s3.region=us-west-2
spark.sql.catalog.polaris.client.region=us-west-2
```

验证时 Spark 容器运行在 `lakehouse_kyuubi_default` 网络内，使用服务名 `polaris`、`minio`，并设置环境变量 `AWS_REGION=us-west-2`。Polaris REST `/v1/config` 的 defaults 为空，因此客户端必须显式带上 `s3.endpoint`、`s3.path-style-access` 和 region。`spark.sql.catalogImplementation=in-memory` 仅用于一次性 spark-sql 测试，不是 Kyuubi 引擎配置。Kyuubi 1.13 正式接入时仍需与 AuthZ/网关组合复测；Iceberg 提示的 `rest.auth.type=oauth2` 与 `oauth2-server-uri` 可后续显式配置以消除 fallback 警告。

## 7. 主要风险与对策

| 风险 | 对策 |
|---|---|
| Polaris 1.10 默认 schema `POLARIS_SCHEMA` 不存在导致 bootstrap/启动失败 | 先由 `postgres-init` 创建 `polaris_schema`，bootstrap 与 server 使用相同 `currentSchema` |
| 本机 Podman 不自动执行 healthcheck；podman-compose 的 `depends_on` 会转为 `--requires`，一次性容器退出后下游启动报 `container state improper` | 实测后改为 Compose 不写跨服务 `depends_on` + `kyuubi/up.sh` 顺序编排；脚本轮询真实就绪端点；healthcheck 保留并手工刷新 |
| 一次性 setup 重跑与已有 catalog/grant 冲突 | 脚本按“存在即跳过/已授权即跳过”实现幂等，并实测复跑 |
| MinIO 不支持 STS 导致凭据下发失败 | catalog 设置 `stsUnavailable=true`，客户端改用静态 S3 凭据；不在本阶段发送 vended-credentials |
| 端口或容器名与旧栈冲突 | 独立项目名/卷；启动前确认 5432/8181/8182/9000/9001 空闲；不删除旧卷 |
| 本地开发凭据写入 Compose | 明确仅本机开发使用；不提交到公共仓库、不用于生产，后续可改为 `.env`/secret |

## 8. 执行结果摘要（2026-12-26）

- 服务：`lakehouse_kyuubi_minio_1`、`lakehouse_kyuubi_postgres_1`、`lakehouse_kyuubi_polaris_1` 均运行，端口仅绑定 `127.0.0.1`（9000/9001/5432/8181/8182）。
- MinIO：`lakehouse-bucket` 已创建；探针对象写入/读回/删除成功；端到端测试后 bucket 已清空。
- PostgreSQL：`polaris_schema` 存在，8 张 Polaris 表，`version=6`（由 1.10.0 admin-tool bootstrap 写入）。
- Polaris：catalog 恰好 1 个（`lakehouse_catalog`），`catalog_admin` 有 `CATALOG_MANAGE_ACCESS/METADATA/CONTENT`；Iceberg REST namespace 创建/删除/残留检查通过。
- 幂等：`bash kyuubi/up.sh` 完整重跑退出码 0，实体无重复。
- 端到端：Spark 3.5.10 + Iceberg 1.12.0 经 Polaris REST 写入 `s3://lakehouse-bucket/lead_e2e/t` 3 行（Parquet + metadata/snapshot 落盘），读取返回 `1/alpha, 2/beta, 3/gamma`，快照操作 `append`；测试表/namespace/对象均已清理。
- 未改动旧根 Compose/旧模块文件与旧数据卷；未执行 Git 提交。初始化/幂等/REST 验收证据见 `/tmp/minio-polaris-deploy/`；Spark 端到端测试日志为临时输出，验证与清理完成后已删除。
