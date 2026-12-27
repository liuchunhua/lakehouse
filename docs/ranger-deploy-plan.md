# Ranger 2.9.0 部署方案（复用现有 PostgreSQL、不使用 Solr）

> 状态：已执行并通过验收（2026-12-26，修订版；含 Kyuubi 接入阶段的默认策略收紧；2026-12-27 增加 analyst email 列脱敏，随后将 mask 类型改为 `MASK_SHOW_FIRST_4`）｜ 日期：2026-12-26（列脱敏/掩码类型更新 2026-12-27）
>
> **2026-12-27 补充**：(1) 第 14 节及各处引用的 `/tmp/...` 证据已随当日主机关机**全部丢失**，证据根目录现为 `/mnt/STORE/lakehouse-evidence/`；当日复跑 `ranger/up.sh` rc=0，策略仍 11 条 / `lh-*` 5 条 / 无 public allow / `lh-analyst-mask-email` 到位 / 旧 deny 已退役。(2) **`MASK_HASH` 是无盐 `md5(原值)`**——analyst 看到的值与本地 `md5sum` 逐一吻合，`JOIN ... ON email = md5('候选值')` 可确认猜测；脱敏实现本身健壮（17 个绕过探测无一泄漏原值），但对可枚举的 email 几乎不保密，是否改为 `MASK_NULL`/`MASK_REDACTED` 待用户决定。(3) Spark 引擎已改为 GROUP 级单引擎，Ranger 授权仍按每条语句的 `kyuubi.session.user` 判定，策略无需变动（见 keycloak-kyuubi-rest-plan.md 第 10.5 节）。
>
> 执行结果摘要、偏差与证据见第 14 节。
>
> **后续变更（2026-12-26，Kyuubi 1.13 接入阶段）**：发现 Admin 自动默认策略中的 `groups=["public"]` 允许项会使 Ranger `_any`（Kyuubi 的 `SHOW`/`USE`）对所有用户放行，造成 namespace 可见性泄漏与 `USE` 越权。`ranger-setup.py` 已增加自动收紧：将三条默认策略的 public allow 项改为 `admin`（不删策略、不改资源）；策略总数仍为 11。详见 6.4、14.4、14.5 与 [Kyuubi 接入方案](./kyuubi-spark-deploy-plan.md)。
>
> **后续变更（2026-12-27，列脱敏）**：`analyst` 的 `analytics.customers.email` 不再使用显式 deny，而由 Masking 策略 `lh-analyst-mask-email`（`policyType=1`）脱敏；旧 `lh-analyst-deny-email` 已退役（Ranger 的显式 deny 优先于数据脱敏）。`ranger-setup.py` 已同步为幂等替换，策略总数仍为 11（5 条 `lh-*`）。详见 6.4、9.2、14.6。
>
> **后续变更（2026-12-27，`MASK_HASH` → `MASK_SHOW_FIRST_4`）**：按用户要求，`lh-analyst-mask-email` 的 `dataMaskType` 已由 `MASK_HASH` 改为 `MASK_SHOW_FIRST_4`：保留前 4 个字符，其余按 Ranger/Kyuubi 掩码表达式替换为 `x`/`X`/`n`/`U`。analyst 的 `SELECT * FROM analytics.customers` 现返回 `alicxUxxxxxxxUxxx`、`bob@xxxxxxxUxxx`、`caroxUxxxxxxxUxxx`，不再返回 MD5；策略 11 条 / `lh-*` 5 条 / 无 public allow 不变。详见 14.7（本次改动尚未提交 Git）。
>
> 范围：Ranger Admin 2.9.0 + Ranger PDP 2.9.0 + 复用现有 PostgreSQL 18.4 + Kyuubi Spark AuthZ 的 Ranger 服务与初始策略；**不部署 Solr，也不部署独立的 ranger-db 容器**。
>
> 前置条件：基础层已按 [MinIO + Polaris 部署方案](./minio-polaris-deploy-plan.md) 启动（`bash kyuubi/up.sh`）。执行前现有 PostgreSQL 实例中只有 `POLARIS` 库（无 `ranger` 库、无 `rangeradmin` 角色）；执行后已新增独立 `ranger` 库与 `rangeradmin` 角色，详见第 14 节。
>
> 本阶段**不部署** Kyuubi Server / Spark 引擎，也不做 beeline 端到端；接入约定见第 6.5 节，留待下一阶段。
>
> **认证边界注记（2026-12-26，Keycloak + REST-only 改造后）**：Kyuubi 前端现为 REST-only + Keycloak Bearer 认证（历史 Thrift 10009/beeline 已退役）；但 **Ranger 侧未变**——PDP 仍使用 header 认证（`X-Forwarded-User: spark` + delegation）、策略按用户名授予、审计保持关闭，本文档的策略/验证结论仍然有效。Keycloak 用户/组不会自动映射到 Ranger；会话用户现来自 token 的 `preferred_username`。详见 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md)。
>
> **重要取舍**：不使用 Solr 后，本方案**关闭 Ranger 授权审计**（用户已确认）。Ranger 2.9 的 PDP 只随镜像提供 Solr / HDFS 审计目的地，没有 PostgreSQL 审计目的地；Admin 的 `audit_store=none` 只是不启用审计，不会产生授权审计记录。若后续需要审计，需另行引入受支持的审计目的地（不在本方案范围）。

## 1. 目标与边界

### 1.1 本阶段交付

1. 复用现有 `lakehouse_kyuubi_postgres_1`（PostgreSQL 18.4）：
   - Ranger 在现有实例中创建独立数据库 `ranger`（owner `rangeradmin`）和角色 `rangeradmin`。
   - 不把 Ranger 表写入 `POLARIS` 库，不新建数据库容器、不新增数据卷。
2. 部署 Ranger 2.9.0：
   - `ranger-admin`（Admin UI/REST，127.0.0.1:6080），使用自定义 `install.properties` 连接现有 `postgres`。
   - `ranger-pdp`（本地 `localhost/ranger-pdp:2.9.0`，127.0.0.1:6500）：PDP 远程判定模式、header 认证、无 Solr 审计。
3. 在 Admin 中创建 Hive 类型服务 `lakehouse_spark` 与 5 条初始策略（管理员全量、analyst 只读 `analytics`、`email` 列以 `MASK_HASH` 脱敏；2026-12-27 前的显式拒绝已退役）。
4. 提供可重复执行的启动、初始化和验证脚本，接入现有 Compose 项目与网络。
5. 验收：
   - Admin/DB/PDP 正常；`ranger` 库/角色建立；`POLARIS` 库保持可用。
   - PDP 决策符合 allow / deny / 列级脱敏（含 `maskType` 校验）；未认证和越权代理被拒绝。
   - 不依赖 Solr：Admin 与 PDP 启动日志无 Solr 连接；Admin 审计接口可访问但为空。
   - `up.sh` 可幂等重跑；容器重启/重建 Admin 后服务与策略不丢。
   - 共享数据库变更前准备备份属推荐做法；本次按用户确认**跳过备份**（未执行 `pg_dumpall`）。
6. 更新文档：本方案状态与执行证据；旧总览方案加注。

### 1.2 不在本阶段范围

- **审计**：不部署 Solr；不启用 PDP 审计；不交付 Ranger 授权审计记录。Admin 的 `audit_store=none` 仅表示关闭审计。
- 独立 `ranger-db` 容器、独立 `ranger-solr` 容器及相应数据卷。
- Kyuubi Server、Spark 3.5.10 引擎、Kyuubi 配置、beeline 查询与真实 SQL 授权验证。
- Iceberg/Polaris 表上的行过滤实际生效；列脱敏已在 2026-12-27 单独验证（仅 `analyst` 对 `analytics.customers.email` 的 `MASK_HASH`，见 14.6）；Ranger UserSync、TagSync、组策略、AD/LDAP、Kerberos/JWT、TLS、HA。
- 生产凭据管理、生产网络暴露、镜像性能调优。
- 旧根目录 Compose、旧原型文件与旧数据卷的清理；Git 提交。

> 本阶段的“授权通过”指 PDP REST 决策正确、管理员可配置、数据库隔离符合要求；Kyuubi 会话用户 → Spark AuthZ 插件 → PDP 的全链路验收在下一阶段完成。

## 2. 关键决策

| # | 决策点 | 采用方案 | 理由 |
|---|--------|----------|------|
| D1 | Ranger 数据库 | **复用现有 `postgres` 容器 / PostgreSQL 18.4**；Ranger 使用独立数据库 `ranger` 和角色 `rangeradmin`；不复用 `POLARIS` 库本身 | 按用户要求不新增数据库容器。Admin 官方镜像的 setup 会自动创建角色/库并初始化 Ranger schema；隔离探针验证 PG18.4 可用。现有 `POLARIS` 库不受影响。 |
| D2 | 审计 | **不使用 Solr**：Admin `audit_store=none`；PDP `ranger.authz.audit.is.enabled=false`；Ranger 授权审计关闭 | 满足“不使用 Solr”。Ranger 2.9 PDP 无 PostgreSQL 审计目的地；在没有 Solr/HDFS 等目的地的情况下，PDP 无法写审计。用户已确认接受此取舍（见第 13 节）。 |
| D3 | Admin 服务类型 | 在 Admin 创建 **`type=hive`**（Hadoop SQL）的服务 `lakehouse_spark`，不是 `type=spark`；displayName 使用 `Lakehouse Spark SQL` | Kyuubi 1.13 插件的 `SERVICE_TYPE="spark"` 只决定 `ranger-spark-*.xml` 配置前缀；远程模式下 `serviceType` 留空，由 PDP 通过 `ranger.authz.service.lakehouse_spark.servicetype=hive` 解析。Admin 对 displayName 校验只允许字母数字、下划线、连字符和空格（括号/点非法），因此最终取 `Lakehouse Spark SQL`。 |
| D4 | PDP 对接方式 | 自建 `localhost/ranger-pdp:2.9.0`，使用自定义 YAML；启用 header 认证；调用方 `spark` | Kyuubi 1.13 默认 `RangerRemoteAuthorizer`。PDP 拒绝未认证请求；插件以 `X-Forwarded-User: spark` 认证，并为会话用户（admin/analyst）请求决策。 |
| D5 | 编排位置 | 在现有 `kyuubi/docker-compose.yml` 中增加 `ranger-admin`、`ranger-pdp` 与一次性 `ranger-setup`、`ranger-verify`；新增 `ranger/up.sh` | 复用现有项目 `lakehouse_kyuubi`、网络与 PostgreSQL；`up.sh` 分阶段启动，不修改基础层 `up.sh` 的既有行为。不新增数据卷。 |
| D6 | 端口暴露 | Admin `127.0.0.1:6080`；PDP `127.0.0.1:6500`；不监听 8983；5432 仍为现有 PostgreSQL | 本机浏览器与验收脚本可访问；DB 仅内部使用；PDP 只应被可信容器/本机访问。 |
| D7 | 策略模型 | 用户级静态策略；默认拒绝；admin 全量、analyst 只读；analyst 的 `email` 列在 2026-12-27 前为显式拒绝，之后改为 `MASK_HASH` 脱敏（见 14.6） | 初始阶段先建立最小可验证闭环，不启用 UserSync/组解析与行过滤；2026-12-27 按用户要求新增单列脱敏，并移除会被 mask 覆盖的显式 deny。 |
| D8 | 凭据 | 本地开发默认值：现有 PG 超级用户 `postgres/postgres123`；Ranger DB 用户 `rangeradmin/rangerR0cks!`；Admin `admin/rangerR0cks!` | Admin 镜像的 setup 使用 PG 超级用户创建库/角色；`rangerR0cks!` 与镜像内置 demo 服务脚本一致。仅本机开发使用，不用于生产、不提交公共仓库。 |
| D9 | 资源 | 仅新增 Admin 与 PDP 两个常驻容器；Admin 上限 2g、PDP 上限 1g；不新增卷 | 无 ranger-db / Solr 容器，新增资源明显低于上一版；Ranger schema 存放在现有 `lakehouse_kyuubi_postgres-data` 卷。 |
| D10 | 本阶段验收边界 | 以 Admin API、现有 PG 中 `ranger` 库/角色、PDP REST 决策、无 Solr/审计关闭、幂等与重启作为验收 | Kyuubi/Spark 尚未部署；真实 SQL 授权在下一阶段验证。 |

## 3. 现状与已核实事实

### 3.1 基础层、PostgreSQL 与主机

- 运行中容器（方案撰写时）：`lakehouse_kyuubi_minio_1`、`lakehouse_kyuubi_postgres_1`、`lakehouse_kyuubi_polaris_1`，均 healthy；项目网络 `lakehouse_kyuubi_default`，Pod `pod_lakehouse_kyuubi`。
- 现有 PostgreSQL：**18.4**；数据库仅 `POLARIS`、`postgres`、`template0/1`；角色仅 `postgres` 及内置角色（无 `rangeradmin`）。因此本方案创建的 `ranger` 库/`rangeradmin` 角色目前不存在，不会与既有对象冲突。
- 现有端口：`127.0.0.1:9000/9001`（MinIO）、`127.0.0.1:5432`（PostgreSQL）、`127.0.0.1:8181/8182`（Polaris）。`6080`、`6500` 当前空闲；本方案**不占用 8983**。
- 主机：16 CPU、约 13.8 GiB 内存，可用约 6.4 GiB（隔离探针运行前）；无 swap。基础层常驻容器实际占用约 0.55 GiB。
- 本机 Podman **不会自动执行 healthcheck**，且 `podman-compose` 会把 `depends_on` 转成 Podman `--requires`，一次性容器退出后会导致下游启动失败。本方案沿用基础层模式：Compose 只声明服务，`ranger/up.sh` 负责顺序与真实就绪轮询，健康检查仅在末尾手工刷新。

### 3.2 本机可用镜像

| 镜像 | 用途 | 备注 |
|------|------|------|
| `docker.1ms.run/apache/ranger:2.9.0` | Ranger Admin | 约 1.43 GB；entrypoint `/home/ranger/scripts/ranger.sh`；内含 PostgreSQL JDBC 驱动 |
| `localhost/ranger-pdp:2.9.0` | PDP | 由 apache/ranger-tools `release/Dockerfile.ranger-pdp` 构建，621 MB；监听 6500；镜像内 HEALTHCHECK 在 Podman OCI 下不生效，需 Compose 显式声明 |
| `docker.1ms.run/apache/kyuubi:1.13.0` | 下一阶段 Kyuubi | 纯网关，无 `/opt/spark`、无 `spark-submit`；JDK8 |
| `docker.1ms.run/pgsty/minio:...`、`apache/polaris:1.10.0`、`postgres:18.4` | 已有基础层 | 本方案不改动 |

> 本机虽然也有 `apache/ranger-db:2.9.0` 与 `apache/ranger-solr:2.9.0` 镜像，但本方案**不使用**；不要启动这两个服务。

### 3.3 Ranger Admin 镜像行为（已从镜像内脚本与隔离探针核实）

- entrypoint `/home/ranger/scripts/ranger.sh` 首次启动时：
  1. 将 `/home/ranger/scripts/ranger-admin-install.properties` 复制到 `/opt/ranger/admin/install.properties`；
  2. 追加 `db_root_password=${POSTGRES_PASSWORD}`、`db_user=${RANGER_DB_USER}`、`db_password=${RANGER_DB_PASSWORD}`、`rangerAdmin_password=${RANGER_DB_PASSWORD}` 等；
  3. 运行 `./setup.sh`：调用 `dba_script.py -q` 创建/复用角色与数据库、导入 Ranger schema；
  4. 启动 Admin；首次 setup 后还会运行 `create-ranger-services.py` 创建 demo 服务。
- 镜像内置属性：`db_host=ranger-db`、`db_name=ranger`、`db_user=rangeradmin`、`db_root_user=postgres`、`audit_store=solr`、`audit_solr_urls=http://ranger-solr:8983/solr/ranger_audits`、`policymgr_external_url=http://ranger-admin:6080`。
- 上述属性通过**挂载自定义完整 `ranger-admin-install.properties` 到 `/home/ranger/scripts/ranger-admin-install.properties`** 覆盖（隔离探针已验证该做法可行）：
  - `db_host=postgres`（复用现有基础层 Postgres 服务）
  - `db_name=ranger`、`db_user=rangeradmin`、`db_root_user=postgres`（保持）
  - `audit_store=none`
  - `audit_solr_urls=`（清空）
- Admin 登录：`admin / rangerR0cks!`（来自 `RANGER_DB_PASSWORD`）。仅本地开发。
- 首次 setup 会自动创建 `rangeradmin` 角色与 `ranger` 库（若不存在），无需单独的 DB init 容器；已有则复用。
- 首次 setup 后创建的 demo 服务（`dev_hdfs/dev_hive/dev_kafka/dev_knox/dev_yarn/dev_hbase/dev_kms/dev_trino/dev_ozone`）与本方案无关；**不要删除，也不要把“服务恰好 1 个”作为验收条件**。
- setup 标记 `/opt/ranger/.setupDone` 位于容器可写层，不在数据卷中；删除/重建 Admin 容器会重新执行 setup。隔离探针已验证：**对已存在的 `ranger` 库重新 setup 可以成功**（约 20 秒恢复 API）。
- setup 失败时镜像脚本不一定非零退出，因此以 Admin REST/API 就绪和数据库状态作为判据。
- `audit_store=none` 的探针结果：Admin 正常启动；`ranger.audit.source.type=none`；`/service/xaudit/access_audit` 返回 200 与空列表；没有任何 Solr 连接。`xa_access_audit` 表仍由 schema 创建，但无业务记录。
- 隔离探针中 Admin 内置 JDBC 驱动可正常连接 **PostgreSQL 18.4**，完成建库/建表/启动；说明两者在本场景**基本兼容**（官方 Quickstart 镜像参数仍指向 PG13.16，兼容性风险见第 11 节）。

### 3.4 Kyuubi 1.13 AuthZ 相关事实（决定 Ranger 侧配置）

- Kyuubi 1.13 的 Spark AuthZ 插件默认使用 `org.apache.ranger.authz.remote.RangerRemoteAuthorizer`（PDP 模式）；不再使用旧版 `spark.authorization.impl` / `RangerSparkAuthorization` 配置。
- 插件从 `$SPARK_CONF_DIR` 读取 `ranger-spark-security.xml` 等文件；**不会读取 `spark.jars` 中的配置文件**。
- 必填配置：`ranger.plugin.spark.service.name`（本方案 `lakehouse_spark`）、`ranger.authz.remote.pdp.url`（`http://ranger-pdp:6500`）、认证方式与调用方头。
- 远程模式下插件发送的 `serviceType` 为空，由 PDP 通过 `ranger.authz.service.<service>.servicetype` 解析；Admin 中必须是 Hive 类型服务。
- 调用方（`spark`）必须出现在 PDP 的 delegation users 中，否则返回 `403`。
- 插件发送的资源名为 RRN 形式：`database:<db>`、`table:<db>/<table>`、`column:<db>/<table>/<col>`、`udf:<db>/<udf>`、`url:<path>`；**本版本没有 catalog 层级**，策略按 namespace/table 生效，不能区分不同 catalog 中同名 namespace/table。当前只有一个 Polaris catalog `lakehouse_catalog`，可接受。
- 权限名使用小写：`select`、`update`（INSERT/UPDATE）、`create`、`drop`、`alter`；`USE` 请求发送 `_any`。Hive 服务定义支持 `select/update/create/drop/alter/index/lock/read/write/all/repladmin/serviceadmin/tempudfadmin/refresh`。
- Kyuubi AuthZ 插件不在 `apache/kyuubi:1.13.0` 镜像中；下一阶段需将 `kyuubi-spark-authz-shaded_2.12-1.13.0.jar` 放入 Spark 引擎 classpath。已核实 Maven Central 可下载：5,680,192 字节，sha256 `f34a7f2e160cc367637e93c279fb36cc75b1ef921de901099c98519d2bc517c8`；JAR 内含 `RangerRemoteAuthorizer`、`RangerSparkExtension`、`SparkRangerAdminPlugin`，不含 embedded authorizer（remote 模式满足）。
- Kyuubi 镜像为纯网关：无 Spark、无 `spark-submit`，JDK8；下一阶段需外接 Spark 3.5.10 发行版（Java 17），不在本阶段验证。
- **审计**：PDP 模式下访问审计由 PDP 记录；本方案关闭 PDP 审计。Kyuubi Server 自身审计与 Spark AuthZ 的 Ranger 审计是两套机制，均不在本阶段交付。

### 3.5 对旧方案的纠正

| 旧说法 | 本修订结论 |
|--------|------------|
| 上一版 Ranger 方案：独立 `ranger-db` + Solr 审计 | 按用户要求改为**复用现有 PostgreSQL**、**不使用 Solr**；不再部署 `ranger-db`/`ranger-solr`，PDP 审计关闭。 |
| 旧总览：在 Ranger 建 `spark` type 服务 | 建 **`hive`（Hadoop SQL）** 类型服务 `lakehouse_spark`；PDP 映射为 `hive`。 |
| 旧总览：`audit_store=none` 不被支持 | 之前未实测；本次在 PG18.4 隔离环境实测 **`audit_store=none` 可完成 setup 且 Admin 正常运行**（审计接口返回空）。该值不在镜像注释列出的审计存储中，后续升级需回归。 |
| 旧总览：复用 PG18 存 Ranger 库 | 本修订保留复用，但**使用独立 `ranger` 库与 `rangeradmin` 角色**，不写入 `POLARIS` 库；Admin setup 自动创建。 |
| 旧总览：Kyuubi 1.13 内置 Spark/Java 21 | 镜像为纯网关（无 Spark、JDK8），需外接 Spark 3.5.10（Java 17）。 |
| 旧总览：`spark.authorization.impl=...RangerSparkAuthorization` | 1.13 已迁至 Ranger 2.9 API，使用 `ranger-spark-security.xml` + `RangerRemoteAuthorizer`（默认）与 `RangerSparkExtension`。 |
| 旧总览：Kyuubi 镜像内含 AuthZ 插件 | 镜像不带 authz JAR；需外部提供 `kyuubi-spark-authz-shaded_2.12-1.13.0.jar`。 |

> 旧文档 [lakehouse-kyuubi-ranger-plan.md](./lakehouse-kyuubi-ranger-plan.md) 仅保留为早期总体架构记录；Ranger 与 Kyuubi AuthZ 实施细节以本方案和后续 Kyuubi 方案为准。

### 3.6 方案阶段的隔离验证（不代表已部署）

为验证本修订的两个关键变化（复用 PG18、去掉 Solr），做了不影响现有栈的隔离探针：

1. **临时 PostgreSQL 18.4 + 临时网络 + Admin 镜像**，使用与第 6.2 节一致的自定义 `install.properties`（`db_host=postgres`、`audit_store=none`、清空 Solr URL），Admin 环境变量 `POSTGRES_PASSWORD`、`RANGER_DB_USER`、`RANGER_DB_PASSWORD` 按本方案设置：
   - Admin setup 成功；约 25 秒后 `GET /service/public/v2/api/servicedef` 返回 200。
   - 自动创建了 `rangeradmin` 角色与 `ranger` 库；`ranger` 库 public schema 有 78 张表（含 `x_service`、`x_policy`、`x_service_def`、`x_portal_user`、`xa_access_audit`）。
   - `ranger.audit.source.type` 渲染为 `none`；`/service/xaudit/access_audit` 返回 200 与空列表；无 Solr 连接或 Solr 错误。
   - 内置 Hive 服务定义存在（`/service/public/v2/api/servicedef/name/hive` 返回 200）；demo 服务按镜像逻辑创建。
   - 删除并重建 Admin 容器后，setup 在已有 `ranger` 库上重跑成功，约 20 秒后 API 恢复 200。
2. **PDP 无 Solr 配置探针**：按第 6.3 节 YAML（`ranger.authz.audit.is.enabled=false`）渲染并启动临时 PDP：
   - 日志显示 `authentication handlers: header`、监听 6500，初始化为 `lakehouse_spark` 建立 PolicyRefresher；
   - 日志显示 `AuditProviderFactory: Audit not enabled`，无 Solr 警告；
   - 无 Admin 时按预期重试连接。
3. **Compose 校验**：将第 6.1 节 4 个服务合并进现有 `kyuubi/docker-compose.yml` 后执行 `podman-compose config` 通过；解析结果中无 `ranger-db`、`ranger-solr`，卷仍只有基础层的 `minio-data`、`postgres-data`。
4. **基础层未受影响**：探针使用独立临时 PG 容器、网络和卷，未连接现有 `lakehouse_kyuubi_postgres_1`；探针容器/网络/卷已清理。现有 `POLARIS` 库仍仅包含 `POLARIS`，无 `ranger` 库/角色（撰写时）。

以上验证不包含真实外部 Admin 的策略下载/决策、现有 PostgreSQL 实例上的真实验证、以及 Kyuubi E2E；这些在第 8/9 节实施与验收中完成。

## 4. 目标架构

```
                 本阶段部署范围（实线）；下一阶段接入（虚线）
 ┌────────────────────────────── lakehouse_kyuubi 项目 / 网络 ──────────────────────────────┐
 │                                                                                           │
 │  [下一阶段] Kyuubi Server ──► Spark Engine 3.5.10 (Kyuubi AuthZ JAR)                       │
 │                                   │  ranger-spark-security.xml                            │
 │                                   │  Header: X-Forwarded-User: spark                      │
 │                                   ▼                                                       │
 │                              ranger-pdp:6500 ───── 下载策略 ─────┐                         │
 │                              (127.0.0.1:6500)                    │                         │
 │                              [无 Solr；审计关闭]                   ▼                         │
 │                                                           ranger-admin:6080               │
 │                                                           (127.0.0.1)                    │
 │                                                                │ JDBC                      │
 │                                                                ▼                           │
 │  现有 lakehouse_kyuubi_postgres_1 :5432（PostgreSQL 18.4）                                  │
 │     ├─ POLARIS 库（现有；不改）                                                            │
 │     └─ ranger 库 + rangeradmin 角色（本方案新建，放现有 postgres-data 卷）                    │
 │                                                                                           │
 │  现有 MinIO / Polaris 不变                                                                  │
 └───────────────────────────────────────────────────────────────────────────────────────────┘
```

- 本阶段只新增两个常驻容器（Admin、PDP）及两个一次性任务（setup、verify）。
- 不新增 Solr 容器、不新增 DB 容器、不新增数据卷。
- 下一阶段的 Spark 引擎与 Kyuubi 容器加入同一网络后，直接使用 `ranger-pdp`、`polaris`、`minio`、`postgres` 服务名。

## 5. 服务、端口与资源预算

| 服务 | 镜像 | 宿主端口 | 持久化 | 关键配置 | 内存上限（建议） |
|------|------|----------|--------|----------|------------------|
| `ranger-admin` | `docker.1ms.run/apache/ranger:2.9.0` | `127.0.0.1:6080` | 无（数据在现有 `postgres-data` 卷的 `ranger` 库；setup 标记不持久） | 挂载自定义 `ranger-admin-install.properties`；env：`POSTGRES_PASSWORD=postgres123`、`RANGER_DB_USER=rangeradmin`、`RANGER_DB_PASSWORD=rangerR0cks!` | 2g（镜像固定 `-Xms1g -Xmx1g`） |
| `ranger-pdp` | `localhost/ranger-pdp:2.9.0` | `127.0.0.1:6500` | 无（策略缓存可重建） | 自定义 YAML；`RANGER_ADMIN_URL`、`RANGER_ADMIN_USER`、`RANGER_ADMIN_PASSWORD`、`RANGER_PDP_MAX_HEAP_SIZE=512m`；审计关闭 | 1g |
| `ranger-setup` | `localhost/ranger-pdp:2.9.0` | 无 | 无（一次性） | 运行 `ranger-setup.py setup`；仅调用 Admin API | — |
| `ranger-verify` | `localhost/ranger-pdp:2.9.0` | 无 | 无（一次性） | 运行 `ranger-setup.py verify`；调用 Admin/PDP，不含 Solr | — |
| 现有 `postgres`（基础层） | `docker.io/library/postgres:18.4` | `127.0.0.1:5432` | 现有 `postgres-data` 卷 | 本方案只新增 `ranger` 库/`rangeradmin` 角色；不改 `POLARIS` | 现有 |

- **不新增数据卷**。Ranger 的元数据（服务、策略、用户等）存放在现有 `lakehouse_kyuubi_postgres-data` 卷中，物理上与 Polaris 共享一个 PostgreSQL 实例、不同数据库。
- 新增内存上限合计 3 GiB（Admin 2g + PDP 1g）；按探针与镜像堆配置估算，实际新增约 1.2～2 GiB。现有主机可用约 6.4 GiB（无 Solr/DB 容器），本阶段余量充足。
- 不监听 8983；不新增 5433 等数据库端口。
- `mem_limit` 是本机 `podman-compose` 1.6.0 支持的字段；实施时以 `podman-compose config` 验证。

## 6. 关键配置

### 6.1 Compose 新增服务（追加到 `/mnt/STORE/lakehouse/kyuubi/docker-compose.yml`）

> 不在任何服务上写跨服务 `depends_on`（原因见 3.1）；一次性任务通过 `ranger/up.sh` 的 `run -T --rm --no-deps` 执行。不新增 `volumes:` 条目。以下为配置要点，最终缩进以实际补丁为准。

```yaml
  ranger-admin:
    image: docker.1ms.run/apache/ranger:2.9.0
    hostname: ranger-admin
    ports:
      - "127.0.0.1:6080:6080"
    environment:
      # 现有基础层 PostgreSQL 的超级用户密码（postgres 用户）
      POSTGRES_PASSWORD: postgres123
      # 在现有 PostgreSQL 中新建的 Ranger 库用户与密码
      RANGER_DB_USER: rangeradmin
      RANGER_DB_PASSWORD: rangerR0cks!
    volumes:
      # 覆盖镜像内置 install.properties：db_host=postgres, audit_store=none
      - ../assets/ranger/ranger-admin-install.properties:/home/ranger/scripts/ranger-admin-install.properties:ro
    mem_limit: 2g
    healthcheck:
      test: ["CMD-SHELL", "curl -sf -u admin:rangerR0cks! http://localhost:6080/service/public/v2/api/servicedef >/dev/null"]
      interval: 15s
      timeout: 10s
      retries: 20
      start_period: 180s

  ranger-pdp:
    image: localhost/ranger-pdp:2.9.0
    hostname: ranger-pdp
    ports:
      - "127.0.0.1:6500:6500"
    environment:
      RANGER_PDP_SITE_YAML: /etc/ranger/pdp/ranger-pdp-site.yaml
      RANGER_ADMIN_URL: http://ranger-admin:6080
      RANGER_ADMIN_USER: admin
      RANGER_ADMIN_PASSWORD: rangerR0cks!
      RANGER_PDP_MAX_HEAP_SIZE: 512m
    volumes:
      - ../assets/ranger/ranger-pdp-site.yaml:/etc/ranger/pdp/ranger-pdp-site.yaml:ro
    mem_limit: 1g
    healthcheck:
      test: ["CMD-SHELL", "curl -sf http://localhost:6500/health/ready >/dev/null"]
      interval: 10s
      timeout: 5s
      retries: 12
      start_period: 30s

  ranger-setup:
    image: localhost/ranger-pdp:2.9.0
    entrypoint: ["/opt/venv/bin/python3", "/setup/ranger-setup.py", "setup"]
    environment:
      RANGER_ADMIN_URL: http://ranger-admin:6080
      RANGER_ADMIN_USER: admin
      RANGER_ADMIN_PASSWORD: rangerR0cks!
      RANGER_SERVICE_NAME: lakehouse_spark
    volumes:
      - ../assets/ranger/ranger-setup.py:/setup/ranger-setup.py:ro
    restart: "no"

  ranger-verify:
    image: localhost/ranger-pdp:2.9.0
    entrypoint: ["/opt/venv/bin/python3", "/setup/ranger-setup.py", "verify"]
    environment:
      RANGER_ADMIN_URL: http://ranger-admin:6080
      RANGER_ADMIN_USER: admin
      RANGER_ADMIN_PASSWORD: rangerR0cks!
      RANGER_PDP_URL: http://ranger-pdp:6500
      RANGER_PDP_CALLER: spark
      RANGER_SERVICE_NAME: lakehouse_spark
    volumes:
      - ../assets/ranger/ranger-setup.py:/setup/ranger-setup.py:ro
    restart: "no"
```

说明：

- **不添加** `ranger-db`、`ranger-solr`，也不添加 `volumes:` 条目；Ranger 复用现有 `postgres` 服务。
- 常驻服务不设置 `restart`（与基础层一致），由 `ranger/up.sh` 统一拉起；一次性任务必须 `restart: "no"`。
- 一次性任务使用 `localhost/ranger-pdp:2.9.0` 的 Python 3 环境（`/opt/venv/bin/python3`），只依赖标准库。
- `ranger-admin` 的内置入口脚本会从 `/home/ranger/scripts/ranger-admin-install.properties` 读取配置；挂载只读自定义文件是经过探针验证的做法。

### 6.2 Admin 自定义安装属性（`assets/ranger/ranger-admin-install.properties`）

- 来源：从本机 Admin 镜像提取完整文件：
  ```bash
  podman run --rm --entrypoint /bin/cat docker.1ms.run/apache/ranger:2.9.0 \
    /home/ranger/scripts/ranger-admin-install.properties \
    > assets/ranger/ranger-admin-install.properties
  ```
- 在文件顶部加注释，记录提取日期、镜像 tag 与修改项；仅修改以下三行（其余保持镜像原样）：
  ```properties
  db_host=postgres
  audit_store=none
  audit_solr_urls=
  ```
  （原值分别为 `db_host=ranger-db`、`audit_store=solr`、`audit_solr_urls=http://ranger-solr:8983/solr/ranger_audits`。）
- 保持：
  - `db_name=ranger`
  - `db_user=rangeradmin`
  - `db_root_user=postgres`
  - `policymgr_external_url=http://ranger-admin:6080`
  - 其余数据库文件、日志、堆大小等配置。
- 密码不写入该文件，由 `ranger.sh` 从容器环境变量追加：
  - `POSTGRES_PASSWORD` → `db_root_password`（现有 PostgreSQL `postgres` 用户密码）；
  - `RANGER_DB_USER` / `RANGER_DB_PASSWORD` → `db_user` / `db_password`（新建 Ranger 库用户 `rangeradmin`）。
- Admin 登录账号为 `admin`，密码等于 `RANGER_DB_PASSWORD`（`rangerR0cks!`）；仅本地开发。
- 版本升级时需重新核对/提取该文件，避免与镜像内新增配置项脱节。
- 不创建单独 init 容器：Admin 首次 setup 会在现有 PostgreSQL 中自动创建 `rangeradmin` 角色与 `ranger` 库（若不存在）；探针已验证。

### 6.3 PDP 配置（`assets/ranger/ranger-pdp-site.yaml`）

完整替换镜像默认 YAML（必须包含所有必要项）：

```yaml
# Ranger PDP site configuration (rendered to ranger-pdp-site.xml at container start).
# Local development only: header authn trusts the caller; do not expose outside trusted network.

ranger.pdp.port: "6500"
ranger.pdp.log.dir: "/var/log/ranger/pdp"
ranger.pdp.http2.enabled: "true"

# Inbound authentication: Kyuubi/Spark plugin sends X-Forwarded-User: spark
ranger.pdp.authn.types: "header"
ranger.pdp.authn.header.enabled: true
ranger.pdp.authn.header.username: "X-Forwarded-User"
ranger.pdp.authn.jwt.enabled: false
ranger.pdp.authn.kerberos.enabled: false

# TLS disabled for local dev
ranger.pdp.ssl.enabled: false

# Policy source: Ranger Admin
ranger.authz.app.type: ranger-pdp
ranger.authz.init.services: "lakehouse_spark"
ranger.authz.default.policy.rest.url: "${RANGER_ADMIN_URL}"
ranger.authz.default.policy.rest.client.username: "${RANGER_ADMIN_USER}"
ranger.authz.default.policy.rest.client.password: "${RANGER_ADMIN_PASSWORD}"
ranger.authz.default.policy.pollIntervalMs: "5000"
ranger.authz.default.policy.cache.dir: "/var/ranger/cache/pdp"

# Service type mapping (Kyuubi remote mode sends serviceType=null; PDP resolves it here)
ranger.authz.service.lakehouse_spark.servicetype: hive

# The engine caller may request decisions on behalf of session users
ranger.pdp.service.lakehouse_spark.delegation.users: spark

# No Solr in this stack; Ranger 2.9 PDP has no PostgreSQL audit destination.
ranger.authz.audit.is.enabled: false

# User-based policies only for now; group resolution from Ranger UserStore is deferred
ranger.authz.default.use.rangerGroups: false
```

要点：

- `ranger.authz.service.lakehouse_spark.servicetype: hive` **不可省略**；否则 PDP 无法为 `lakehouse_spark` 加载服务定义。
- `ranger.pdp.service.lakehouse_spark.delegation.users: spark` 必须包含插件调用方；否则为 admin/analyst 请求决策会返回 403。
- 必须显式设置 header 用户名；否则镜像的认证处理器校验会因无可用处理器而拒绝启动。
- `ranger.authz.audit.is.enabled: false`：PDP 不初始化审计目的地（探针日志显示 `Audit not enabled`，无 Solr 警告）。
- 修改 YAML 后需重启 `ranger-pdp` 容器（Compose 无法感知 bind 挂载内容变化）；修改策略无需重启 PDP（轮询周期 5s）。
- 若未来需要审计，不能只在 Admin 侧启用 DB；PDP 2.9 没有 DB 审计目的地，需要引入受支持的目的地（如 Solr/HDFS 等）并重新验证，属于后续变更。

### 6.4 Ranger 服务与初始策略

**服务**（Admin REST 创建）：

- name：`lakehouse_spark`
- type：`hive`（Hadoop SQL）
- displayName：`Lakehouse Spark SQL`（Admin 错误码 3050：displayName 只允许字母数字、下划线、连字符和空格；不能用括号、点）
- configs：按 Hive 服务的最小元数据填写（`username=spark`、`password=spark`、`jdbc.driverClassName=org.apache.hive.jdbc.HiveDriver`、`jdbc.url=jdbc:hive2://kyuubi:10009/default`、`hadoop.security.authorization=true`）。这些配置只用于 Ranger 服务定义与界面展示；PDP 不连接 JDBC，当前 `kyuubi` 主机尚不存在也不影响策略决策。
- 若同名服务已存在且类型为 `hive`：复用；若类型不是 `hive`：脚本报错退出，不自动改类型。
- **Admin 自动生成的默认策略**：创建 Hive 服务时，Ranger Admin 会自动生成 9 条默认策略（名称如 `all - global`、`all - database, table, column`、`all - database, udf`、`all - url` 等，通常用户为 `spark` / `{OWNER}`；demo 服务同样如此）。其中 3 条与 `lh-admin-data`/`lh-admin-udf`/`lh-admin-url` 的资源签名完全相同，会触发错误 3010（同服务不允许重复资源签名）。`ranger-setup.py` 仅在遇到 3010 时自动删除**资源签名相同且可识别为 Admin 自动默认策略**（名称以 `all - ` 开头、用户仅 `spark`/`{OWNER}`）的条目，然后重试一次；其余 6 条非冲突默认策略保留；无法识别的冲突报错退出。因此首次创建后服务下通常共有 **11 条策略：5 条 `lh-*` + 6 条 Admin 默认策略**。
  - **public 授权缺口（Kyuubi 接入阶段发现并修复）**：三条剩余默认策略含 `groups=["public"]` 允许项——`all - database`（`create`）、`default database tables columns`（`create`）、`Information_schema database tables columns`（`select`）。Ranger 的 `_any` 访问标记（Kyuubi 用于 `USE`/`SHOW`）只要命中任一 allow 项即放行，因此所有用户对任意 `database` 的 `_any` 请求都通过，导致 `SHOW DATABASES` 列出全部 namespace、`USE finance` 等成功。`ranger-setup.py` 现在将已知 Admin 默认策略中的 public allow 项改写为 `admin`（保留策略、资源和其余项；不改 `lh-*`），并回读确认没有 public 项；verify 增加 `no-public-default-access` 检查。策略总数仍为 11。
- **策略用户自动创建**：Ranger Admin 默认要求策略里引用的用户已存在（否则报 400）。`ranger-setup.py` 在策略 POST/PUT URL 上追加 `?createPrincipalsIfAbsent=true`，由 Admin 自动创建缺失用户（本环境已自动创建 `analyst`，id=16）；`admin` 为内置用户。

**初始策略**（名称统一 `lh-` 前缀；4 条 Access 策略 `policyType=0` + 1 条 Masking 策略 `policyType=1`；`isEnabled=true`，`isAuditEnabled=true`，`isDenyAllElse=false`）：

| 策略名 | 资源 | 用户 | 权限 | 说明 |
|--------|------|------|------|------|
| `lh-admin-data` | `database=*`, `table=*`, `column=*` | `admin` | `select, update, create, drop, alter, index, lock, all, read, write` | 管理员数据面全量；`delegateAdmin=true` |
| `lh-admin-udf` | `database=*`, `udf=*` | `admin` | 同上 | 覆盖 UDF/临时函数类操作 |
| `lh-admin-url` | `url=*`（`isRecursive=true`） | `admin` | 同上 | 覆盖 URI 类操作 |
| `lh-analyst-select` | `database=analytics`, `table=*`, `column=*` | `analyst` | `select` | analyst 只读 `analytics` 命名空间；其他命名空间默认拒绝 |
| `lh-analyst-mask-email` | `database=analytics`, `table=customers`, `column=email` | `analyst` | `select`（**Masking**，`MASK_SHOW_FIRST_4`） | 查询 `email` 时保留前 4 字符（如 `alic`、`bob@`、`caro`），其余按 `x`/`X`/`n`/`U` 掩码；2026-12-27 由 `MASK_HASH` 改为当前类型，取代旧的 `lh-analyst-deny-email` |

说明：

- 策略结构参照 Kyuubi 1.13 测试用策略（数据库/表/列、UDF、URL 分开），避免表级、UDF、URL 请求因缺少对应资源类型被误拒。
- `lh-analyst-mask-email` 是唯一的 Masking 策略（`policyType=1`，`dataMaskPolicyItems` 中 `dataMaskType=MASK_SHOW_FIRST_4`；2026-12-27 由 `MASK_HASH` 改为当前类型）。Ranger 的显式 deny 优先于数据脱敏，因此旧 `lh-analyst-deny-email` 已退役；`ranger-setup.py` 在发现该旧策略时会删除它，避免重新引入 deny 覆盖 mask。
- 策略中的 `groups`、`roles` 留空；`delegateAdmin` 对 admin 为 true、对 analyst 为 false。
- `isAuditEnabled=true` 是 Ranger 策略元数据，不改变本方案关闭 PDP 审计的结果。
- `ranger-setup.py` 对策略按名称 upsert（不存在则 POST，存在则用当前 id PUT）；按上述规则删除与 `lh-admin-*` 冲突的可识别自动默认策略，并把已知默认策略的 public allow 项收紧为 `admin`-only；不改 demo 服务，也不改其他非 `lh-*` 用户策略；重跑不会产生重复策略，并会修正受管策略的漂移及 public 项回归。
- 服务存在且类型正确时默认不再更新配置；如需改服务配置，后续通过 Admin UI 或脚本显式更新。

**`ranger-setup.py` 行为约定**：

1. 确认 Admin API 可用；使用 Basic Auth。
2. 确认 Hive 服务定义存在（`GET /service/public/v2/api/servicedef/name/hive`）。
3. GET 服务（`/service/public/v2/api/service/name/lakehouse_spark`）；不存在则 POST 创建；存在则校验 `type == hive`。
4. 逐个 upsert 5 条策略：按名称 GET（`/service/public/v2/api/service/lakehouse_spark/policy/<name>`），不存在 POST `/service/public/v2/api/policy?createPrincipalsIfAbsent=true`，存在 PUT `/service/public/v2/api/policy/<id>?createPrincipalsIfAbsent=true`。若 POST 返回 3010，按 6.4 节规则仅删除可识别的同签名自动默认策略后重试一次；否则报错退出。
5. 检查已退役策略（当前为 `lh-analyst-deny-email`）；若仍存在则按 id 删除，确保不会覆盖新的 Masking 策略。
6. 对服务下已知 Admin 默认策略（`AUTO_DEFAULT_POLICY_NAMES`）检查 public allow 项；若存在则改为 `admin`-only 并 PUT。回读确认无 public allow 项；失败则 setup 返回非零。
7. 输出摘要（服务名、策略 create/update/retire 结果、public 项收紧数量、总条数），不打印密码/token；任一步失败返回非零。

**`ranger-setup.py verify` 行为约定**：

1. 只读检查：Admin API 可达；服务 `lakehouse_spark` 存在且类型为 hive；5 条策略均存在；已知 Admin 默认策略中无 public allow 项；PDP `/health/ready` 为 200。
2. 发送与 Kyuubi 插件一致的决策请求：`context` 只带 `serviceName`（不带 `serviceType`），调用方头 `X-Forwarded-User: spark`；断言响应中的 `decision`。
3. 覆盖未认证（无头 → 401）、未授权代理（`X-Forwarded-User: analyst` 为用户 admin 请求 → 403）等边界。
4. 逐项打印 PASS/FAIL，任一失败退出非零；不修改服务/策略。**不检查 Solr/审计**（本方案无审计）。

### 6.5 下一阶段 Kyuubi 1.13 + Spark 3.5.10 接入约定（本阶段不执行）

**Ranger 侧已就绪条件**：PDP 在 `ranger-pdp:6500`；调用方 `spark` 已加入 delegation；服务 `lakehouse_spark` 映射为 hive；已有 admin/analyst 策略。注意本方案关闭了 PDP 审计，因此下一阶段若需要 Ranger 访问审计，需先另立变更启用受支持的审计目的地。

**Spark 引擎侧需要准备**：

1. `kyuubi-spark-authz-shaded_2.12-1.13.0.jar`（sha256 `f34a7f2e...`）放入 Spark 引擎 classpath（`$SPARK_HOME/jars` 或 `spark.jars`）。
2. 在 `$SPARK_CONF_DIR`（如 `/opt/spark/conf`）放 `ranger-spark-security.xml`：

```xml
<configuration>
  <property>
    <name>ranger.plugin.spark.service.name</name>
    <value>lakehouse_spark</value>
  </property>
  <property>
    <name>ranger.authz.remote.pdp.url</name>
    <value>http://ranger-pdp:6500</value>
  </property>
  <property>
    <name>ranger.authz.remote.authn.type</name>
    <value>header</value>
  </property>
  <property>
    <name>ranger.authz.remote.authn.header.X-Forwarded-User</name>
    <value>spark</value>
  </property>
  <property>
    <name>ranger.plugin.spark.authorize.in.single.call</name>
    <value>true</value>
  </property>
</configuration>
```

3. Spark 配置中启用 AuthZ 扩展（与已有 Iceberg 扩展并列）：

```properties
spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions,org.apache.kyuubi.plugin.spark.authz.ranger.RangerSparkExtension
```

4. Kyuubi 1.13 为纯网关镜像，需要外接 Spark 3.5.10 发行版并正确设置引擎的 `SPARK_HOME`/`kyuubi.engineEnv.SPARK_HOME`；Kyuubi Server（JDK8）与 Spark 引擎（Java17）分属不同 JVM，不要假设镜像已内置 Spark。具体引擎启动与镜像方案在下一阶段验证。
5. 安全加固建议：在 Kyuubi 侧限制可能绕过 AuthZ 的 Spark 会话配置（如 `spark.driver.extraClassPath`、`spark.driver.userClassPathFirst`、`spark.files` 等，使用 `kyuubi.session.conf.restrict.list`），并限制对 PDP/Admin 端口的网络访问；header 模式只适用于受信任内网。
6. 本阶段不承诺：Kyuubi `SELECT`/`INSERT`/DDL 的 Ranger 策略全部命中；`SHOW`/`USE` 的 `_any` 请求、列脱敏、行过滤和组策略需在下一阶段按实际 Spark 计划补充验证与策略。

## 7. 文件与编排变更

| 文件 | 操作 | 内容/责任 |
|------|------|-----------|
| `kyuubi/docker-compose.yml` | 修改 | 追加第 6.1 节 4 个服务；**不**追加 Ranger DB/Solr 服务与卷；保留基础层服务；不添加 `depends_on` |
| `assets/ranger/ranger-admin-install.properties` | 新增（644） | 从 Admin 镜像提取的完整安装属性；仅修改 `db_host`、`audit_store`、`audit_solr_urls`（见 6.2） |
| `assets/ranger/ranger-pdp-site.yaml` | 新增（644） | 第 6.3 节 PDP 完整配置（审计关闭、无 Solr） |
| `assets/ranger/ranger-setup.py` | 新增（644） | `setup` 与 `verify` 子命令；仅标准库；不打印敏感信息 |
| `ranger/up.sh` | 新增（755） | Ranger 分阶段启动、就绪轮询、setup/verify、手工 healthcheck 刷新 |
| `docs/ranger-deploy-plan.md` | 修改 | 本方案（执行完成后更新状态与证据摘要） |
| `docs/lakehouse-kyuubi-ranger-plan.md` | 修改（仅加注） | 顶部提示以本方案为准；不删除历史内容 |

- 不修改 `kyuubi/up.sh` 的既有行为；`ranger/up.sh` 是 Ranger 的独立入口。
- 不修改 README.md（已有未提交改动）、旧根 Compose、旧模块与旧卷。
- 不提交 Git；新文件与改动留在工作区，由用户决定是否提交。
- 不新增数据卷；现有 `postgres-data` 卷承载新 `ranger` 库。
- 下一阶段才会向 `jars/` 增加 authz JAR 与 `ranger-spark-security.xml` 模板，不纳入本阶段必需交付。

### 7.1 `ranger/up.sh` 流程

```text
前置检查：基础层网络/Postgres 容器运行中（若无，提示先运行 bash kyuubi/up.sh；不自动启动基础层）
step 1  start ranger-admin
        首次启动由 Admin 镜像 setup 自动在现有 PostgreSQL 中创建角色 rangeradmin 与库 ranger
        轮询 Admin 认证 API（admin:rangerR0cks!）HTTP 200；首次 setup 可能需数分钟；失败时输出日志尾部
step 2  run -T --rm --no-deps ranger-setup
        服务与 5 条策略幂等创建/更新；自动处理 Admin 自动默认策略冲突、自动创建缺失用户；exit code 非零则中止
step 3  start ranger-pdp
        轮询 http://127.0.0.1:6500/health/ready HTTP 200
step 4  run -T --rm --no-deps ranger-verify
        PDP 决策 + 边界检查；exit code 非零则中止；无 Solr/审计检查
step 5  podman healthcheck run ranger-admin/ranger-pdp（本机需手工刷新）
        打印项目容器状态
```

- 脚本沿用基础层的 `set -euo pipefail`、`wait_for` 思路与 `--noproxy '*'`；`podman-compose run` 一律加 `-T`，避免 TTY/分页问题。
- 不再等待 `ranger-db` 或 `ranger-solr`；不再启动它们。
- Admin 就绪以 `curl -u admin:rangerR0cks! http://127.0.0.1:6080/service/public/v2/api/servicedef` 返回 200 为准，不以 `login.jsp` 或容器状态为准。隔离探针约 25 秒就绪，本次实际首次 setup 约 30 秒；脚本轮询上限为 240 × 2s（8 分钟）。
- 如果 Admin 启动失败：查看 `podman logs --tail 100 lakehouse_kyuubi_ranger-admin_1`，重点检查：
  - 现有 PostgreSQL 是否可达、根用户密码是否正确（`POSTGRES_PASSWORD=postgres123`）；
  - `ranger` 库/`rangeradmin` 角色是否已存在但密码与 `RANGER_DB_PASSWORD` 不一致；
  - 自定义 install properties 是否挂载成功、`audit_store=none` 是否生效。
- `ranger/up.sh` 可重复执行：Admin 已运行时 `up -d` 收敛；setup 幂等；verify 只读；PDP 策略在轮询周期内刷新。修改 PDP YAML 后需额外重启 `ranger-pdp`。

## 8. 实施与启动步骤

1. **备份现有 PostgreSQL（方案推荐步骤；本次按用户确认跳过，未执行）**：
   ```bash
   mkdir -p /tmp/ranger-predeploy-backup
   podman exec lakehouse_kyuubi_postgres_1 pg_dumpall -U postgres \
     > /tmp/ranger-predeploy-backup/pg_dumpall.sql
   ls -l /tmp/ranger-predeploy-backup/pg_dumpall.sql
   ```
   同时记录现有库/角色基线：
   ```bash
   podman exec lakehouse_kyuubi_postgres_1 psql -U postgres -d postgres -X -A -t \
     -c "select datname from pg_database order by 1;"
   podman exec lakehouse_kyuubi_postgres_1 psql -U postgres -d postgres -X -A -t \
     -c "select rolname from pg_roles where rolname='rangeradmin';"
   ```
   备份包含现有 `POLARIS` 数据与角色定义；放到 `/tmp`（非仓库），不要提交。若备份量大，确保 `/tmp` 空间足够。**本次用户明确要求不备份，因此实际执行未运行上述命令；该段仅保留为后续共享数据库变更的建议。**
2. **实现文件**：按第 7 节修改 Compose，新增 Admin 属性、PDP YAML、setup/verify 脚本与 `ranger/up.sh`；`bash -n ranger/up.sh`、`python3 -m py_compile assets/ranger/ranger-setup.py`、`podman-compose -p lakehouse_kyuubi -f kyuubi/docker-compose.yml config` 通过；确认没有 `ranger-db`/`ranger-solr` 服务。
3. **确认基础层**：`bash kyuubi/up.sh` 退出码 0，MinIO/Polaris/Postgres 健康；`podman network inspect lakehouse_kyuubi_default` 存在。
4. **启动 Ranger**：
   ```bash
   cd /mnt/STORE/lakehouse
   bash ranger/up.sh
   ```
5. **独立复核**（lead 执行）：按第 9 节逐项检查；子代理证据保存到 `/tmp/ranger-deploy/`，lead 独立验证保存到 `/tmp/ranger-lead-verify/` 与 `/tmp/ranger-lead-verify-*.log`（非仓库产物）。
6. **更新文档**：本方案状态改为“已执行并通过验收”，补充实际耗时/证据摘要；旧总览方案加注。
7. **幂等与重启复核**：
   - 再执行一次 `bash ranger/up.sh`，应退出 0，无重复角色/库/服务/策略；
   - `podman restart` Admin/PDP 后重新验证读取；
   - 删除并重建 Admin 容器（保留 `ranger` 库），确认 setup 重跑成功（隔离探针和实际环境均已验证，见第 14 节）。

## 9. 验收矩阵

### 9.1 基础检查

| # | 检查项 | 命令/操作 | 期望 |
|---|--------|-----------|------|
| A1 | 容器状态 | `podman ps -a --format '{{.Names}}\t{{.Status}}'` | Ranger 常驻容器仅 `ranger-admin`、`ranger-pdp`，均 Up（手工 healthcheck 后 healthy）；无 `ranger-db`/`ranger-solr`；基础层 3 容器仍 healthy；一次性容器无残留 |
| A2 | 端口 | `ss -ltn` 查 6080/6500/8983/5432 | 6080、6500 仅绑定 `127.0.0.1`；8983 未监听；5432 仍为现有 PostgreSQL |
| A3 | Admin API | `curl -s -o /dev/null -w '%{http_code}' -u admin:rangerR0cks! http://127.0.0.1:6080/service/public/v2/api/servicedef` | 200 |
| A4 | 服务类型 | `curl -s -u admin:rangerR0cks! http://127.0.0.1:6080/service/public/v2/api/service/name/lakehouse_spark` | JSON 中 `"type":"hive"`、`"name":"lakehouse_spark"` |
| A5 | 策略存在 | `curl -s -u admin:rangerR0cks! http://127.0.0.1:6080/service/public/v2/api/service/lakehouse_spark/policy` | 返回 5 条 `lh-*` 策略，名称与第 6.4 节一致；另有 6 条保留的 Admin 自动默认策略（共 11 条），其中三条原 public 允许项已收紧为 admin-only，无 `groups=["public"]` 允许项 |
| A6 | 现有 PostgreSQL 隔离 | `podman exec lakehouse_kyuubi_postgres_1 psql -U postgres -d postgres -X -A -t -c "select datname from pg_database where datname in ('POLARIS','ranger') order by 1;"`；查 `rangeradmin` 角色、`ranger` 库属主、`x_service`/`x_policy` | 返回 `POLARIS`、`ranger`；角色存在；`ranger` owner 为 `rangeradmin`；`x_service` 中 `lakehouse_spark` 数量为 1；`x_policy` 中 `lh-*` 数量为 5；`POLARIS` 库与 Polaris 健康检查仍正常 |
| A7 | 无 Solr 配置 | Admin：`grep -A1 'ranger.audit.source.type' /opt/ranger/admin/ews/webapp/WEB-INF/classes/conf/ranger-admin-site.xml`；PDP：`grep 'audit.is.enabled' /opt/ranger/pdp/conf/ranger-pdp-site.xml`；日志扫描 `grep -i solr` | Admin 为 `none`；PDP 为 `false`；无 Solr 容器/监听/连接错误 |
| A8 | Admin 审计关闭 | `curl -s -o /dev/null -w '%{http_code}' -u admin:rangerR0cks! 'http://127.0.0.1:6080/service/xaudit/access_audit'`（可在容器内执行） | 200；返回空列表（或 0 条）；**不要求有审计记录** |
| A9 | PDP 健康 | `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:6500/health/ready`；`curl -s http://127.0.0.1:6500/health/live` | 200；live 正常 |
| A10 | PDP 渲染配置 | `podman exec lakehouse_kyuubi_ranger-pdp_1 grep -E 'servicetype|delegation.users|audit.is.enabled' /opt/ranger/pdp/conf/ranger-pdp-site.xml` | 含 `lakehouse_spark`→`hive`、`spark`、`false` |
| A11 | 旧环境未动 | `podman volume ls`、`git status --short`、旧根 Compose 的 mtime/`git diff`；现有 PG 的 `POLARIS` 健康 | 旧卷/旧文件存在且未改；基础层正常；仅新增本方案文件/改动；无 Git commit；无 Ranger 新卷 |

### 9.2 PDP 决策用例

请求统一使用 `POST http://127.0.0.1:6500/authz/v1/authorize`，`Content-Type: application/json`；除无头用例外，均带 `X-Forwarded-User: spark`。请求体 `context` 仅带 `serviceName: "lakehouse_spark"`（不手工发送 `serviceType`，模拟 Kyuubi 1.13 插件）。

| # | 用户 | 资源（RRN） | 权限 | 期望 decision / HTTP | 目的 |
|---|------|-------------|------|----------------------|------|
| P1 | `admin` | `table:analytics/customers` | `select` | ALLOW / 200 | 管理员全量策略生效 |
| P2 | `admin` | `database:analytics` | `create` | ALLOW / 200 | 覆盖 DDL 服务权限（可选，若实现验证） |
| P3 | `analyst` | `table:analytics/customers` | `select` | ALLOW / 200 | 表级只读允许 |
| P4 | `analyst` | `column:analytics/customers/id` | `select` | ALLOW / 200 | 列级允许 |
| P5 | `analyst` | `column:analytics/customers/email` | `select` | ALLOW / 200（`dataMask=MASK_SHOW_FIRST_4`） | 列脱敏取代显式拒绝；返回 mask 元数据 |
| P6 | `analyst` | `table:finance/accounts` | `select` | DENY / 200 | 无对应 allow，默认拒绝 |
| P7 | `analyst` | `table:analytics/customers` | `update` | DENY / 200 | analyst 无写权限 |
| P8 | 不传用户头，body 用户 `analyst` | `column:analytics/customers/id` | `select` | HTTP 401 | PDP 拒绝未认证调用 |
| P9 | 调用方 `analyst`，body 用户 `admin` | `table:analytics/customers` | `select` | HTTP 403 | 非 delegation 用户不能代理他人 |

示例请求体（P5）：

```json
{
  "requestId": "verify-email-mask",
  "user": {"name": "analyst", "groups": []},
  "access": {
    "resource": {"name": "column:analytics/customers/email"},
    "permissions": ["select"]
  },
  "context": {"serviceName": "lakehouse_spark"}
}
```

> P2 属于 DDL 权限覆盖检查，可作为附加项；如当前资源模型/策略匹配出现差异，以实际 Kyuubi 下一阶段请求为准调整，不影响 P1/P3–P9 的核心验收。
>
> 除 P5 顶层列决策外，`ranger-setup.py verify` 还执行 `masking-analyst-email` 检查，采用 Kyuubi 1.13 相同的子资源请求形态：`{"name":"table:analytics/customers","subResources":["column:email"]}`；期望顶层 `decision=ALLOW`、`subResources.column:email.access.decision=ALLOW` 且 `dataMask.maskType=MASK_SHOW_FIRST_4`。

### 9.3 审计与无 Solr 说明

本方案**不交付授权审计**，因此没有“审计记录存在”的验收项。验收只需确认：

- 不启动 Solr；监听/容器/日志均无 Solr；
- Admin `ranger.audit.source.type=none`；Admin 审计接口返回空；
- PDP `ranger.authz.audit.is.enabled=false`，日志为 `Audit not enabled`。

若后续要求恢复审计，需引入受支持的审计目的地（例如重新考虑 Solr/HDFS 等），并重新设计方案与验收；**不能仅靠复用 PostgreSQL 实现 PDP 授权审计**。

### 9.4 幂等、重启与配置生效

| # | 检查项 | 操作 | 期望 |
|---|--------|------|------|
| R1 | 幂等重跑 | 再次 `bash ranger/up.sh`（本次实测通过） | 退出码 0；`ranger` 库/角色不重复；`x_service` 中 `lakehouse_spark` 仍 1 条、`x_policy` 中 `lh-*` 仍 5 条；verify 通过 |
| R2 | 容器重启 | `podman restart ranger-admin ranger-pdp`，等待就绪（本次实测通过） | Admin/PDP 恢复；服务与策略仍在；verify 通过；重启后 up.sh 再次退出 0 |
| R3 | Admin 重建 | 删除并重建 `ranger-admin` 容器（保留现有 PG 中的 `ranger` 库），观察 setup 重跑（隔离探针与实际环境均已通过） | setup 成功、API 恢复 200（本次实际约 14 秒）；服务/策略仍在；verify 通过 |
| R4 | 策略热更新（可选） | 临时新增/禁用一条测试策略（如允许 analyst 读 finance），等待 > pollInterval（约 5s）后验证决策翻转，再恢复并确认无残留 | 决策按预期变化并恢复；不留下测试策略 |
| R5 | PDP 配置变更生效 | 修改 YAML（如日志级别）后 `podman restart ranger-pdp` | 渲染后的 XML 更新；verify 通过 |

本次实际完成 R1、R2、R3；R4（临时新增/恢复测试策略）与 R5（修改 YAML）未单独执行。子代理在验证 3010 自动化时删除并重建过冲突策略，观察到了 PDP 策略刷新所需的重试窗口；不将其等同于 R4 的完整用例。

## 10. 任务分解（若交给子代理执行）

| 任务 | 写入范围 | 工作内容 | 完成判据 |
|------|----------|----------|----------|
| T1 Compose 与 Admin 属性 | `kyuubi/docker-compose.yml`、`assets/ranger/ranger-admin-install.properties` | 提取 Admin 镜像属性并按 6.2 修改；追加 6.1 节 4 个服务（不含 DB/Solr、不加卷）；保持基础层服务不变 | `podman-compose config` 通过；与镜像属性 diff 仅 3 处修改；无 `ranger-db`/`ranger-solr`/新卷 |
| T2 PDP 配置与初始化脚本 | `assets/ranger/`（`ranger-pdp-site.yaml`、`ranger-setup.py`） | 编写第 6.3 节 YAML 与 setup/verify 脚本（无 Solr 逻辑） | 语法检查通过；脚本不打印密码；幂等逻辑经检查；PDP YAML 可被镜像渲染 |
| T3 编排脚本 | `ranger/up.sh` | 按 7.1 实现预检、Admin 启动/就绪、setup、PDP 启动/就绪、verify、healthcheck 刷新与错误日志 | `bash -n` 通过；在基础层运行时退出 0 |
| T4 执行与证据 | 运行与 `/tmp/ranger-deploy/`、`/tmp/ranger-lead-verify/` 日志（本次按用户确认**不做备份**） | 运行 `bash ranger/up.sh`；执行第 9 节验收、幂等与重启；记录命令与输出 | 明确报告通过/失败项、耗时、未验证项与风险；`POLARIS` 未受影响 |
| T5 文档 | `docs/ranger-deploy-plan.md`、`docs/lakehouse-kyuubi-ranger-plan.md` | 更新方案状态、执行结果、偏差与证据路径；旧文档加注 | 文档与实际文件/结果一致；无未说明偏差 |

本次实际由 **1 个实现子代理**（`ranger-implement`）完成 T1–T3，由 **lead 独立完成 T4 复核**并更新 T5；按用户确认**跳过备份**。任务板上 T1–T3 已标记 completed；T4/T5 由 lead 直接执行并记录在第 14 节。

## 11. 风险与对策

| 风险 | 影响 | 对策 |
|------|------|------|
| **PostgreSQL 18.4 与 Ranger 2.9 的官方支持差异** | 官方 Quickstart 固定 PG13.16；Ranger 2.9 发布早于 PG18，可能存在未覆盖的 SQL/补丁/驱动问题 | 隔离探针与实际环境均已验证 Admin setup、建库建表、启动、重启与容器重建；本次按用户确认未备份；验收覆盖启动、API、策略与重建；长期/升级场景仍需回归；若出现兼容问题，考虑升级/替换 JDBC 驱动或回退（不擅自切换独立 ranger-db，除非用户同意） |
| **共享 PostgreSQL 的变更风险** | 现有 `POLARIS` 与 Ranger 同实例；错误操作可能影响 Polaris | 只新增独立 `ranger` 库与 `rangeradmin` 角色；未改 `POLARIS`；验收比对 Polaris 健康/库存在；**本次按用户确认未做 `pg_dumpall` 备份**，回滚以对象级清理为主；后续对共享库的变更建议先备份 |
| **Admin 使用现有 PG 超级用户凭据** | Admin 容器持有 `postgres` 超级用户密码，权限范围超过 Ranger 自身 | 仅本机开发；不暴露到公网；后续可改为预创建角色/受限 setup 用户；凭据不入库/不提交公共仓库 |
| **无授权审计** | 无法追溯用户访问/拒绝记录；安全与合规能力缺失 | 已在方案中明确接受该取舍；如需要审计，需引入受支持的目的地（Solr/HDFS 等）并重新验证；不能仅依赖 PG 实现 PDP 审计 |
| **`audit_store=none` 非镜像注释列出的取值** | 后续升级可能不兼容/行为变化 | 隔离探针已验证 setup、Admin 启动与审计接口；升级时回归；如未来不支持，改用受支持的审计目的地或重新评估 |
| **Admin 容器重建触发 setup 重跑** | 可能重复初始化或失败 | 隔离探针（约 20s）与实际环境（约 14s）均已验证对已有 `ranger` 库重新 setup 成功；服务/策略仍在、verify 通过；若未来镜像升级后失败，查看日志并按回滚/重试处理 |
| **Admin 自动默认策略与策略用户校验** | 创建 Hive 服务自动生成 9 条默认策略，其中 3 条与 `lh-admin-*` 签名冲突（3010）；部分默认策略含 `groups=["public"]` 允许项（使 `_any` 对所有用户放行）；策略引用不存在的用户会报 400；displayName 含括号/点会报 3050 | 已处理并验证：displayName 使用 `Lakehouse Spark SQL`；策略写请求带 `createPrincipalsIfAbsent=true` 自动创建 `analyst`（id=16）；setup 遇到 3010 仅删除可识别的同签名自动默认策略并重试，保留其余 6 条默认策略；无法识别则拒绝删除并报错。Kyuubi 接入阶段已将 3 条默认策略的 public allow 项收紧为 admin-only（不删策略/不改资源）；其余默认项仍授予 `spark`/`{OWNER}`，后续如需完全最小权限可评估清理（本次未做） |
| **未在全新数据库上做端到端重跑** | 干净环境首次部署可能遇到未覆盖的初始化差异 | 当前实例已从无 `ranger` 库/角色完成首次部署；3010 处理逻辑在活环境以删除/重建冲突策略的等价场景验证；如需全新环境部署，建议在独立 PG 实例/新库上再回归一次 |
| **Admin 内置 demo 服务创建** | 服务数量多于预期或日志报错 | 不依赖 demo 服务；验收只检查 `lakehouse_spark` 与 `lh-*`；demo 服务创建失败不影响本方案 |
| **现有 PG 中恰好已有同名 ranger 库/角色且密码不同** | Admin 连接失败或 setup 复用旧密码 | 当前基线已确认不存在；如未来存在，先核对/重置密码或清理旧对象（需用户同意）；预检/验收包含角色与库属主 |
| **PDP 服务类型映射或 delegation 配置不生效** | 请求报错/403/DENY | 启动后检查渲染 XML 与日志；确认 `ranger-setup` 先于 PDP；策略轮询/重启后再验证 |
| **Header 认证被伪造** | 本地绕过身份 | 仅绑定 127.0.0.1 与可信项目网络；禁止公网暴露；生产改用 JWT/Kerberos + TLS；Kyuubi 侧限制可绕过 AuthZ 的 Spark 配置 |
| **内存不足（下一阶段加 Spark）** | OOM / 容器被杀 | 当前无 Solr/DB 容器，本阶段新增约 1.2～2 GiB；设置 Admin 2g/PDP 1g 上限；当前无 swap；下一阶段复测内存 |
| **自定义 Admin 属性与镜像版本漂移** | 升级镜像后缺失新配置项 | 属性文件头记录来源/日期/修改；镜像升级时重新提取并 diff；验收确认 setup/API 正常 |
| **自定义 PDP 镜像不可复现** | `/tmp/ranger-tools` 被清理后无法重建 | 当前镜像已在本地且本阶段不重建；构建源为 ranger-tools commit `18d200c2907401cc666e8dd5e22d4c87b815285c`（tag `20260918-1`；镜像的 `revision` 标签继承自 ranger-base，不代表 ranger-tools 提交）；后续可归档构建上下文（需用户确认） |
| **本机 Podman 不自动健康检查 / depends_on 限制** | 容器显示 starting 或启动顺序失败 | 沿用基础层：脚本真实就绪轮询 + 末尾手工 `podman healthcheck run`；不写跨服务 depends_on；文档如实说明 |
| **端口冲突（6080/6500）** | 启动失败 | 启动前 `ss -ltn` 检查；如冲突修改宿主端口并同步配置/验收命令 |
| **Kyuubi 接入阶段的新问题** | 策略覆盖不足、配置不匹配 | 本阶段不承诺 Kyuubi E2E；6.5 提供接入清单；下一阶段独立验证并调整策略（如 `_any`、URL、脱敏/行过滤） |

## 12. 回滚与清理

- **仅停止 Ranger**（保留现有 PG 中的 `ranger` 库与角色，便于再次启动）：
  ```bash
  cd /mnt/STORE/lakehouse
  /usr/bin/podman-compose -p lakehouse_kyuubi -f kyuubi/docker-compose.yml stop ranger-pdp ranger-admin
  ```
  或按容器名 `podman stop`；本方案没有新增卷。
- **彻底移除 Ranger 的数据库对象**（仅在明确同意后执行）：
  - 先停 Admin/PDP，确认无连接；
  - 在现有 PostgreSQL 中只删除 `ranger` 数据库和 `rangeradmin` 角色（注意终止残留连接），**绝对不要触碰 `POLARIS` 库**；
  - 具体 SQL 由实施时根据实际属主/连接生成并复核后执行；**本次未做备份**，执行前必须自行确认或另做备份。
- **恢复**：本次按用户确认未执行第 8 节的 `pg_dumpall` 备份，因此不能依赖该后备恢复；如出现误删/损坏，需要外部备份或重建。日常回滚优先只删除本方案新增对象，避免影响 `POLARIS`。
- **清理文件**：从 Compose 删除 Ranger 服务；删除 `assets/ranger/` 与 `ranger/` 新增文件；旧基础层文件、旧卷与 README 保持不动。
- 实现失败时保留日志与当前文件，记录失败原因；不自动清理任何数据库对象，等待用户决定。

## 13. 已确认事项（2026-12-26）

1. **审计取舍**：用户确认**关闭 Ranger 授权审计**（不使用 Solr，PDP 审计关闭，Admin 审计为空）。如后续必须保留审计，由于 Ranger 2.9 PDP 不能写 PostgreSQL，需要另行引入受支持的审计目的地（如 Solr/HDFS 等），方案与资源预算都会变化。
2. **数据库隔离**：用户确认复用现有 PostgreSQL 实例，新建独立 `ranger` 库与 `rangeradmin` 角色（不写入 `POLARIS` 库）；Admin setup 使用现有 `postgres` 超级用户凭据创建这些对象，仅本机开发使用。
3. **执行前备份**：用户确认**不备份**；实际执行未运行 `pg_dumpall`。
4. **执行授权**：用户确认执行；T1–T3 由 `ranger-implement` 子代理完成，lead 独立复核 T4/T5。

## 14. 执行结果（2026-12-26）

### 14.1 结论

- 按确认后的方案完成部署并验收：`bash ranger/up.sh` 退出码 0；实现子代理自测 `acceptance.log` 为 37 PASS / 0 FAIL；lead 独立验收 `LEAD_VERIFY_RESULT=PASS`（33 PASS / 0 FAIL）。
- 只新增 `ranger-admin`、`ranger-pdp` 两个常驻容器；无 `ranger-db`、无 `ranger-solr`、8983 未监听、无新增数据卷；基础层 3 个容器保持 healthy。
- 现有 PostgreSQL 中新增独立 `ranger` 库（owner `rangeradmin`，public schema 78 张表）与 `rangeradmin` 角色；`POLARIS` 库与 Polaris 服务仍正常。
- 用户确认关闭 Ranger 授权审计；实际无审计记录，不部署 Solr。
- 用户确认不做备份；实际未执行 `pg_dumpall`。

### 14.2 实际运行态

| 项目 | 实测结果 |
|------|----------|
| 容器 | `lakehouse_kyuubi_ranger-admin_1`、`lakehouse_kyuubi_ranger-pdp_1` 均 Up (healthy)；基础层 3 容器仍 healthy；无 ranger-db/solr 容器 |
| 端口 | Admin `127.0.0.1:6080`、PDP `127.0.0.1:6500`；8983 未监听；PostgreSQL `127.0.0.1:5432` 仍为现有实例 |
| Admin/service | Admin API 200；`lakehouse_spark` 存在，`type=hive`，`displayName=Lakehouse Spark SQL` |
| 策略 | 5 条 `lh-*` 全部存在（含 `lh-analyst-mask-email`；旧 `lh-analyst-deny-email` 已退役）；另有 6 条 Admin 自动生成的非冲突默认策略保留，服务下总计 11 条；`x_policy` 中 `lh-*` = 5。Kyuubi 接入阶段已将三条默认策略的 public allow 项收紧为 admin-only，无 public 允许项（详见 14.4 第 6 项、14.6） |
| 策略用户 | Admin 自动创建 `analyst`（id=16）；`admin` 为内置用户 |
| 审计 | Admin `ranger.audit.source.type=none`；`/service/xaudit/access_audit` 200 且 0 条；PDP `audit.is.enabled=false`；Admin/PDP 日志 Solr 提及数 0 |
| PDP | `/health/ready`、`/health/live` 均 200；渲染配置 `lakehouse_spark→hive`、delegation `spark`、audit false |
| 决策 | P1/P3/P4/P5 ALLOW；P6/P7 DENY；P8 401；P9 403；可选 P2 也 ALLOW；`masking-analyst-email` 子资源检查为 ALLOW + `MASK_SHOW_FIRST_4`（2026-12-27 更新；实现子代理与 lead 独立验证通过） |
| 列脱敏 | 2026-12-27：analyst 的 `SELECT *` / `SELECT email` 返回 3 行，`email` 为 `MASK_SHOW_FIRST_4` 输出（保留前 4 字符，如 `alicxUxxxxxxxUxxx`），不返回完整 `example.com` 原值；admin 仍返回原始 email；hive 仍被拒绝。详见 14.7 |
| PostgreSQL | `ranger` 库 owner `rangeradmin`；`rangeradmin` 角色存在；`x_service` 中 `lakehouse_spark` = 1；`POLARIS`、`polaris_schema` 仍在；Polaris `/q/health` 200、MinIO health 200 |
| 幂等 | 2026-12-27 复跑 `bash ranger/up.sh` 退出 0，`created=0 updated=5 retired=0`；`x_service`=1、`lh-*`=5 不重复 |
| 重启 | lead 执行 `podman restart ranger-admin ranger-pdp` 后再跑 `up.sh` 退出 0，Admin API 约 4 秒就绪，verify 通过 |
| Admin 重建 | lead 删除并重建 `ranger-admin` 容器（保留 `ranger` 库）：setup 重跑成功，API 约 14 秒恢复，11 条策略（5 条 `lh-*`）仍在，verify 通过 |
| 首次/恢复耗时 | 实际首次 Admin setup 约 30 秒（attempt1 日志）；隔离探针约 25 秒；重建约 14 秒 |

### 14.3 实际执行与证据

- 实现文件：
  - `kyuubi/docker-compose.yml`（追加 4 个 Ranger 服务；无 depends_on、无新卷）
  - `assets/ranger/ranger-admin-install.properties`（镜像提取；仅 `db_host=postgres`、`audit_store=none`、`audit_solr_urls=` 与注释头变化）
  - `assets/ranger/ranger-pdp-site.yaml`
  - `assets/ranger/ranger-setup.py`
  - `ranger/up.sh`
- 子代理证据（`/tmp/ranger-deploy/`）：`up.log`（最终成功幂等运行）、`up-success-run1.log`、`up-idempotent-rerun.log`、`up-3010-automation-test.log`、`verify.log`、`acceptance.log`、`acceptance.sh`，以及失败尝试 `up-attempt1..4-*.log`（displayName、3010 冲突、analyst 用户等问题均已定位并修复）。
- lead 证据：`/tmp/ranger-lead-verify-result.log`、`/tmp/ranger-lead-verify-final.log`、`/tmp/ranger-lead-http-verify.py`、`/tmp/ranger-lead-verify.sh`、`/tmp/ranger-lead-verify/`，以及 `/tmp/ranger-lead-up-idempotent.log`、`/tmp/ranger-lead-up-restart.log`、`/tmp/ranger-lead-up-admin-recreate.log`。
- 以上 `/tmp` 日志为临时证据，不属于仓库产物，重启后可能丢失。
- 未提交 Git；`git status` 中新增未跟踪项为 `assets/ranger/`、`ranger/`，`docs/` 也仍为未跟踪；`README.md` 的既有未提交修改未动。

### 14.4 实施偏差与处理（均已回写本方案）

1. **displayName**：方案原值 `Lakehouse Spark SQL (Kyuubi 1.13)` 被 Admin 以 3050 拒绝（括号和点非法）；实际改为 `Lakehouse Spark SQL`，并通过 REST 更新了已创建服务。
2. **Admin 自动默认策略冲突（3010）**：创建 Hive 服务时 Admin 自动生成 9 条默认策略（用户 `spark`/`{OWNER}`），其中 `all - database, table, column`、`all - database, udf`、`all - url` 与 `lh-admin-*` 签名相同。首次成功运行前这 3 条（id 60/64/65）由人工删除；随后将该处理写入 `ranger-setup.py`：仅在 POST 返回 3010 时删除同服务下签名相同且可识别为自动默认策略的条目并重试一次；其余 6 条非冲突默认策略保留；无法识别的冲突拒绝删除并报错。自动化通过删除/重建冲突策略的等价场景验证。
3. **策略用户不存在**：Admin 要求策略引用的用户已存在；`ranger-setup.py` 的 POST/PUT 增加 `?createPrincipalsIfAbsent=true`，由 Admin 自动创建 `analyst`；未手工预建用户。
4. **verify 重试**：决策校验加入 `12 × 5s` 重试窗口，以覆盖 PDP 策略同步；实测重建冲突策略后需要一次重试。
5. **未备份**：按用户确认跳过 `pg_dumpall`；方案第 8/11/12 节已标注该事实与回滚限制。
6. **默认策略 public 授权收紧（2026-12-26，Kyuubi 接入阶段）**：Kyuubi 实测 `SHOW DATABASES` 对 analyst 返回 `analytics` + `finance`，`USE finance` 成功。lead 直接调用 PDP 证明：analyst 对 `database:finance` 的 `_any` 为 ALLOW（`select`/`use` 为 DENY）；根因是 Admin 自动默认策略 `all - database`（id 62）、`default database tables columns`（id 66）、`Information_schema database tables columns`（id 67）含 `groups=["public"]` 允许项，Ranger `_any` 命中任一 allow 即放行。已通过 `ranger-setup.py` 将这三条策略的 public allow 项改为 admin-only（保留策略/资源/其余项，不删策略，不改 `lh-*`）；策略总数仍 11、`lh-*` 仍 5。加固后 PDP：analyst `database:analytics _any`=ALLOW、`database:finance _any`=DENY；hive 对两者 `_any` 均 DENY；admin 均 ALLOW。Kyuubi `SHOW DATABASES` 现仅返回 `analytics`，`USE finance` 返回 `Permission denied: user [analyst] does not have [_any] privilege on [finance]`。证据：`/tmp/ranger-policies-before-kyuubi-hardening.json`、`/tmp/kyuubi-spark-policies-after-hardening.json`、`/tmp/kyuubi-spark-lead-ranger-harden.log`；`ranger-setup.py` verify 新增 `no-public-default-access` 检查。

### 14.5 未验证/遗留

- 未在**全新空数据库**上从零重跑完整部署流程（当前实例完成首次建库；3010 自动化在活环境等价场景验证）；建议后续新环境部署时复核。
- 未单独执行 R4（完整临时新增/恢复测试策略）与 R5（修改 YAML 后重启）；PDP 策略热刷新仅通过冲突策略重建场景间接观察到。
- Kyuubi 1.13 + Spark 3.5.10 全链路、`SHOW`/`USE` 的 `_any` 请求已在后续 [Kyuubi 接入方案](./kyuubi-spark-deploy-plan.md) 阶段验证（含本次默认策略 public 项收紧）；行过滤、组策略仍未验证；列脱敏已于 2026-12-27 对 analyst 的 `analytics.customers.email` 验证（当前 `MASK_SHOW_FIRST_4`，见 14.7；先前 `MASK_HASH` 为历史，见 14.6），其他列/表与 mask 类型未验证。
- 审计恢复未做；Ranger 2.9 PDP 无 PostgreSQL 审计目的地，后续如需要必须另行引入受支持目的地。
- 剩余 6 条 Admin 自动默认策略仍保留（未整条删除）；其中 `all - database`、`default database tables columns`、`Information_schema database tables columns` 的 public 允许项已收紧为 admin-only，其余仍授予 `spark`/`{OWNER}`。后续如需彻底移除默认策略，可另做最小权限评估。

### 14.6 Column Masking 变更（2026-12-27，REST API）

**需求与结论**：analyst 的 `SELECT * FROM analytics.customers` 原先因 `lh-analyst-deny-email`（显式 deny）失败；按用户指定的“方式二”改为使用 Ranger REST API 配置列脱敏。Ranger 显式 deny 优先于数据脱敏，因此必须先退役旧 deny，再新增 Masking 策略。

**执行步骤**（未重启 Kyuubi/Keycloak；PDP 5s 热刷新）：

1. 备份当前 11 条策略到 `/tmp/ranger-policies-before-masking-20261227.json`（0600）。
2. 通过 Ranger REST API 创建 `lh-analyst-mask-email`（id=77，`policyType=1`，`dataMaskPolicyItems`：`analyst` 对 `database=analytics` / `table=customers` / `column=email` 的 `select` → `MASK_HASH`）。实际创建端点为 `POST /service/public/v2/api/policy?createPrincipalsIfAbsent=true`；`/service/public/v2/api/service/lakehouse_spark/policy` 是查询端点，不是创建端点。
3. 在 PDP 响应中确认 `column:email` 子资源已出现 `dataMask.maskType=MASK_HASH`（policy id=77）后，再删除旧 `lh-analyst-deny-email`（id=74，`DELETE /service/public/v2/api/policy/74`），避免产生未脱敏窗口。
4. 删除后 PDP 约 3 次轮询（约 6s）收敛：`table:analytics/customers` + `subResources=["column:email"]` 返回顶层 `ALLOW`、子资源 `ALLOW`、`dataMask.maskType=MASK_HASH`。

**Kyuubi 端到端实测**：

- analyst `SELECT * FROM analytics.customers ORDER BY id`：3 行，`id`/`name` 正常，`email` 为 32 位 MD5（`c160f8cc69a4f0bf2b0362752353d060`、`4b9bb80620f03eb3719e0a061c14283d`、`d4766e3f21c67b7c786f012d910fa54f`），与原始 email 的 `md5()` 一致；无 `example.com` 原值。
- analyst `SELECT email FROM analytics.customers`：3 个 MD5；admin 同一 `SELECT *` 仍返回 `alice@example.com` 等原始值；hive 仍被 Ranger 拒绝。
- `bash ranger/up.sh`：rc=0；`created=0 updated=5 retired=0`；`ranger-verify` 全 PASS（新增 `policy-retired-lh-analyst-deny-email` 与 `masking-analyst-email` 检查；P5 由 DENY 改为 ALLOW）。
- `bash kyuubi-server/verify.sh`：**PASS=49 FAIL=0 WARN=0**（K7a/K7b 改为 MASK_HASH 断言；K13-2/K13-3 改为“绕过尝试后仍为 MASK_HASH”；K13-2 的 `SET` 被接受但脱敏仍生效）。证据：`/tmp/kyuubi-mask-verify/verify-mask.log`、`/tmp/kyuubi-mask-verify/verify/rest-k7_email.out`、`/tmp/kyuubi-mask-verify/verify/rest-k7_star.out`。
- 数据/边界：customers=3、write_probe=2、finance.accounts=2；策略 11 条、`lh-*` 5 条、public allow 0；`openSessionCount=0`。

**代码/文档同步**：`assets/ranger/ranger-setup.py`（`_mask_item`、`policy_body` 支持 `policyType` 与 `dataMaskPolicyItems`、删除退役 deny、PDP mask 检查）、`kyuubi-server/verify.sh`（K7/K13）、`AGENTS.md`、本文件、`docs/kyuubi-spark-deploy-plan.md`、`docs/keycloak-kyuubi-rest-plan.md`。

**证据**：`/tmp/ranger-policies-before-masking-20261227.json`、`/tmp/ranger-policies-after-masking-20261227.json`、`/tmp/ranger-mask-after-deny-pdp.json`、`/tmp/ranger-mask-up.log`、`/tmp/kyuubi-mask-verify/`（含 `verify-mask.log`、独立 `final_analyst_star.out`/`final_admin_star.out` 与 `verify/` 目录）。

**已知边界/未验证**：仅 `analyst` + `analytics.customers.email` + `MASK_HASH`。`MASK_HASH` 是确定性 MD5，邮箱空间小，生产可被枚举反查；如需更强隐私可改用 `MASK_NULL` 或 `CUSTOM`。未验证其他 mask 类型、其他列/表或行过滤；未重启 Kyuubi/Keycloak（仅策略热更新）；本次未重新执行 ranger-admin/admin 重建等 R2/R3 回归（属于既有基线，非本次策略变更范围）。

### 14.7 MASK_HASH → MASK_SHOW_FIRST_4（2026-12-27）

**需求与结论**：按用户要求，将 `lh-analyst-mask-email` 的 `dataMaskType` 从 `MASK_HASH` 改为 `MASK_SHOW_FIRST_4`。Kyuubi 1.13 AuthZ 的 `MASK_SHOW_FIRST_4` 从第 5 个字符起执行 `regexp_replace`（A-Z→`X`、a-z→`x`、0-9→`n`、其他→`U`），即保留前 4 个字符、其余掩码；不再是无盐 MD5。

**执行**：`bash ranger/up.sh` rc=0；`ranger-setup.py` 更新受管策略（`lh-analyst-mask-email` id=77），`created=0 updated=5 retired=0`；`ranger-verify` 确认 `masking-analyst-email` 子资源为 `ALLOW/ALLOW + MASK_SHOW_FIRST_4`；策略仍 11 条（`lh-*` 5 条）、无 public allow；未重启 Kyuubi/Keycloak（仅 PDP 热刷新）。

**Kyuubi 实测（analyst）**：`SELECT * FROM analytics.customers` 返回 3 行：`1 Alice alicxUxxxxxxxUxxx`、`2 Bob bob@xxxxxxxUxxx`、`3 Carol caroxUxxxxxxxUxxx`（保留前 4 字符，`bob@` 的 `@` 可见；无 `example.com`）。admin 仍见原始 email；hive 仍被拒。

**验收**：
- `bash kyuubi-server/verify.sh`：**PASS=50 FAIL=0 WARN=0**（K7a/K7b、K13-2/K13-3 已改为新掩码断言）。
- `LEAD_PROBE_4TH_ENGINE=1 bash /mnt/STORE/lakehouse-evidence/kyuubi-auth-lead-verify/lead-checks.sh mask-show-first4`：**PASS=91 FAIL=0**（D1–D17 绕过探测、I1–I7 推断探测、H6/I8 策略与 PDP 审计、K 段跨用户/缓存/global_temp 均通过；`oom_kill` 0→0、引擎 1 个）。

**证据**：`/mnt/STORE/lakehouse-evidence/ranger-mask-show-first4/`（`ranger-up.log`、`verify.log`、`lead-checks.log`、`analyst-select-star.json`）。

**边界**：`MASK_SHOW_FIRST_4` 保留前 4 个字符（本数据 `alic`/`bob@`/`caro`），仍不是强保密；lead 直接 `WHERE email = 'alice@example.com'`、`LIKE 'alice%'`、`substr(email,1,5)='alice'` 与已知 MD5 的 JOIN 均返回 0 行。其他 mask 类型/列/表/行过滤未验证；本次改动尚未提交 Git。

## 附：主要依据

- 镜像内脚本：`ranger-admin` 的 `/home/ranger/scripts/ranger.sh`、`ranger-admin-install.properties`、`create-ranger-services.py`、`/opt/ranger/admin/setup.sh`、`dba_script.py`；`ranger-pdp` 的 `/home/ranger/scripts/ranger-pdp.sh`、`ranger-pdp-site-defaults.yaml`。
- Ranger 源码：`security-admin/scripts/setup.sh`、`dba_script.py`、`db_setup.py`、`security-admin/src/main/java/org/apache/ranger/biz/XAuditMgr.java`、`security-admin/src/main/java/org/apache/ranger/common/PropertiesUtil.java`、`pdp/src/main/resources/ranger-pdp-default.xml`、`authz-embedded/src/main/java/org/apache/ranger/authz/embedded/RangerAuthzConfig.java`。
- Kyuubi 源码/文档：`/mnt/STORE/kyuubi/docs/security/authorization/spark/install.md`、`extensions/spark/kyuubi-spark-authz/src/main/scala/org/apache/kyuubi/plugin/spark/authz/ranger/SparkRangerAdminPlugin.scala`、`AccessResource.scala`、`AccessType.scala`、测试资源 `sparkSql_hive_jenkins.json`。
- Maven Central：`org.apache.kyuubi:kyuubi-spark-authz-shaded_2.12:1.13.0`（已核对下载与 JAR 内容）。
- 隔离验证证据：`/tmp/ranger-replan-probe/`（临时 PG/Admin 属性、探针日志；探针容器、卷、网络已清理）。
- 现有基础层：`docs/minio-polaris-deploy-plan.md`、`docs/lakehouse-kyuubi-ranger-plan.md`、`kyuubi/docker-compose.yml`、`kyuubi/up.sh`。
