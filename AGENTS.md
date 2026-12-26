# AGENTS.md — Lakehouse 工作指南

> 本文件供在本仓库工作的 AI/自动化代理与开发者使用。最后核对：2026-12-26（当前栈与文档已纳入 Git；HEAD 见 `git log -1`）。
> 工作目录：`/mnt/STORE/lakehouse`。**先读本文件与对应 `docs/` 方案，再执行操作。**

## 0. 必守摘要（TL;DR）

- 当前环境是 **Podman + podman-compose**，不是 Docker；不要执行 `docker` / `docker compose`。
- 当前有效栈是 **MinIO + PostgreSQL 18.4 + Polaris 1.10.0 + Iceberg 1.12.0 + Ranger 2.9.0 + Kyuubi 1.13.0 + Spark 3.5.10（Java 17）**。
- **不要按根目录 `README.md` 操作**：它描述旧的 Docker/Curvine/Spark 4.1 原型，不是当前运行栈。
- 当前唯一 Compose 文件是 `kyuubi/docker-compose.yml`，项目名 `lakehouse_kyuubi`；`kyuubi/up.sh` 只启动基础层，`ranger/up.sh` 添加 Ranger，`kyuubi-server/up.sh` 添加 Kyuubi。
- 不要执行项目级 `podman-compose down`；不要删除/重建数据卷；不要动旧根 Compose、旧模块与旧卷；除非用户明确要求，否则不要提交 Git；未经明确授权不要拉取镜像。
- Kyuubi 当前 `authentication=NONE`，任何本机客户端可声明任意用户名；端口只绑定 `127.0.0.1`。**仅本机开发，禁止暴露到网络或用于生产。**
- Ranger 授权审计按用户决定保持关闭；不引入 Solr，不部署 `ranger-db`/`ranger-solr`。
- 共享 PostgreSQL 只做增量变更：Ranger 使用独立 `ranger` 库；**绝不修改/删除 `POLARIS` 库或旧卷**。本仓库阶段约定不自动做 `pg_dumpall` 备份；如需备份先询问。
- 修改后必须用实际运行验证（`up.sh`/`verify.sh`），不要只做静态推断；不要夸大已验证内容。

## 1. 文档可信度与当前事实

按优先级阅读：

1. [docs/kyuubi-spark-deploy-plan.md](./docs/kyuubi-spark-deploy-plan.md)：当前 Kyuubi + Spark + AuthZ 架构、配置、K1–K15 验收、执行结果与遗留（最新，含 2026-12-26 执行结果）。
2. [docs/ranger-deploy-plan.md](./docs/ranger-deploy-plan.md)：Ranger Admin/PDP、策略、默认策略 public 项收紧、验证与遗留。
3. [docs/minio-polaris-deploy-plan.md](./docs/minio-polaris-deploy-plan.md)：MinIO/PostgreSQL/Polaris 基础层及 Spark/Iceberg 接入配置。
4. [docs/lakehouse-kyuubi-ranger-plan.md](./docs/lakehouse-kyuubi-ranger-plan.md)：历史总览，**已过时**，顶部有更新说明，只能作背景参考。
5. 根 `README.md`：旧原型说明（Docker、Curvine、Spark 4.1、Lance 等），**不是当前运行手册**；属于旧原型文档，不要擅自覆盖。

外部源码参考（均 detached HEAD，仅用于核对，不是本仓库构建产物）：`/mnt/STORE/spark`（v3.5.10）、`/mnt/STORE/kyuubi`（v1.13.0）、`/mnt/STORE/ranger`（release-ranger-2.9.0）、`/mnt/STORE/polaris`、`/mnt/STORE/iceberg`。不要切分支/reset 这些目录，除非任务明确涉及源码更改。

## 2. 当前运行栈

| 服务 | 容器 | 镜像 | 主机端口 | 说明 |
|------|------|------|----------|------|
| MinIO | `lakehouse_kyuubi_minio_1` | `docker.1ms.run/pgsty/minio:RELEASE.2026-08-04T00-00-00Z` | 9000/9001 | bucket `lakehouse-bucket` |
| PostgreSQL | `lakehouse_kyuubi_postgres_1` | `docker.io/library/postgres:18.4` | 5432 | 库 `POLARIS`、`ranger`（同实例，独立库） |
| Polaris | `lakehouse_kyuubi_polaris_1` | `docker.1ms.run/apache/polaris:1.10.0` | 8181/8182 | realm `POLARIS`，catalog `lakehouse_catalog` |
| Ranger Admin | `lakehouse_kyuubi_ranger-admin_1` | `docker.1ms.run/apache/ranger:2.9.0` | 6080 | 服务 `lakehouse_spark`（`type=hive`） |
| Ranger PDP | `lakehouse_kyuubi_ranger-pdp_1` | `localhost/ranger-pdp:2.9.0` | 6500 | 远程 PDP；Kyuubi/Spark AuthZ 调用 |
| Kyuubi | `lakehouse_kyuubi_kyuubi_1` | `localhost/kyuubi-spark:1.13.0` | 10009/10099 | Server + 按用户本地 Spark 引擎（同容器） |

补充：

- 网络：`lakehouse_kyuubi_default`；容器内服务名即 `minio`、`postgres`、`polaris`、`ranger-admin`、`ranger-pdp`、`kyuubi`。不要用 `localhost` 作为容器间地址。
- **不存在** `ranger-db`、`ranger-solr` 容器；8983 未监听；没有 Spark 4040 主机监听；Kyuubi 内嵌 ZooKeeper 仅运行在 Kyuubi 容器内，2181 不发布。
- `localhost/ranger-pdp:2.9.0` 由上游 `apache/ranger-tools` 的 `release/Dockerfile.ranger-pdp` 预先构建，本仓库没有它的 Dockerfile；不要删除它。
- `localhost/kyuubi-spark:1.13.0` 由 `kyuubi-server/Dockerfile` 构建：Spark 3.5.10 Java 17 基础镜像 + Kyuubi 1.13 发行包。**官方 `apache/kyuubi:1.13.0` 只是 JDK 8 网关，没有 Spark/`spark-submit`，不能直接拿来当本方案引擎。**
- 三个 Ranger/Kyuubi 层的所有服务都定义在同一个 `kyuubi/docker-compose.yml` 中；`kyuubi/up.sh` 只启动其中的基础层服务，`ranger/up.sh` 启动 Ranger 层，`kyuubi-server/up.sh` 启动 Kyuubi 层。

### 2.1 本机开发凭据（仅本机，不得用于生产/公共仓库）

| 目标 | 凭据 |
|------|------|
| MinIO | `minio_root / minio123`（S3 与 Console） |
| PostgreSQL | `postgres / postgres123`；Ranger DB 用户 `rangeradmin / rangerR0cks!` |
| Polaris | `root / s3cr3t`；realm `POLARIS`；catalog `lakehouse_catalog`，S3 静态凭据 `minio_root / minio123` |
| Ranger Admin | `admin / rangerR0cks!` |
| Kyuubi | 无密码（`authentication=NONE`）；用户 `admin`、`analyst`，无策略测试用户 `hive` |

Polaris catalog 使用 S3 endpoint `http://minio:9000`、path-style、region `us-west-2`、`stsUnavailable=true`；**不使用 vended credentials**，客户端必须显式配置静态 S3 凭据、endpoint、path-style、region。

## 3. 启动、验证、停止

### 3.1 启动顺序（前置层必须先运行）

```bash
cd /mnt/STORE/lakehouse
bash kyuubi/up.sh            # 基础层：MinIO/PostgreSQL/Polaris
bash ranger/up.sh            # Ranger Admin/PDP + 策略 setup/verify
bash kyuubi-server/up.sh     # 构建/启动 Kyuubi，种子数据，运行 verify.sh
```

- 每个 `up.sh` 都是幂等的；后一层不会自动启动前一层。缺前置层时会给出提示并失败。
- Kyuubi 镜像构建使用 `podman build --pull=never`，只用本地 Spark/Kyuubi 基础镜像；不要改成联网拉取。
- 宿主机 Podman **不会自动执行 healthcheck**，脚本末尾会 `podman healthcheck run`；容器显示 `starting` 时先手工刷新再判断，不能仅凭容器状态断言失败。
- 本机 `podman-compose` 会把 `depends_on` 转成 Podman `--requires`，一次性容器退出后会导致下游启动失败，因此当前 Compose **刻意不写跨服务 `depends_on`**，由 `up.sh` 顺序编排并轮询真实端点。不要新增 `depends_on`。
- `podman-compose run` 需加 `-T`（禁用 TTY）；`podman exec` 不识别大写 `-T`；psql 建议 `-X -P pager=off`。
- 本机不自动跑 healthcheck；可手工：`podman healthcheck run lakehouse_kyuubi_kyuubi_1`。

### 3.2 验证

```bash
# Kyuubi 层次只读验收（K1–K15；需要 Kyuubi 容器运行）
bash kyuubi-server/verify.sh

# 直接用 beeline（admin）
podman exec -it lakehouse_kyuubi_kyuubi_1 \
  /opt/kyuubi/bin/kyuubi-beeline \
  -u 'jdbc:kyuubi://127.0.0.1:10009/' -n admin
```

- Kyuubi `verify.sh` 当前为 **38** 项（PASS=38 基线）；Ranger 层由 `ranger/up.sh` 内的 `ranger-verify` 检查（含 `no-public-default-access`）。
- 预期路由：`SELECT`/`DDL` 的 Spark 引擎按会话用户启动，首次查询需约 7–11 秒；Kyuubi 端口约 4 秒就绪。
- 负向用例必须同时满足“实际失败（rc≠0）+ 拒绝语义 + 未返回敏感数据”，不能只看“没有输出”。
- 当前不存在 `SHOW DATABASES` 的 namespace 泄漏：analyst 只应看到 `analytics`；`USE finance` 必须被拒。若回归，优先检查 Ranger 默认策略是否重新出现 `groups=["public"]`（见第 6 节），不要去放宽 `lh-*` 策略。

### 3.3 停止/重建（严格限制）

```bash
# 只停/删 Kyuubi 容器（保留数据、基础层、Ranger）
podman rm -f lakehouse_kyuubi_kyuubi_1
# 重新构建/启动 Kyuubi 层
bash kyuubi-server/up.sh
```

- **禁止**执行 `podman-compose -p lakehouse_kyuubi down` 或 `down -v`：会停掉/清理基础层与旧数据卷。
- 需要重启服务时只针对具体容器，例如 `podman restart lakehouse_kyuubi_kyuubi_1`；之后运行 `bash kyuubi-server/up.sh` 等待就绪并验证。
- 种子数据在现有 Polaris/MinIO 中：`analytics.customers`（3 行）、`analytics.write_probe`（2 行）、`finance.accounts`（2 行）。不要删除/覆盖既有对象；授权写拒绝测试只能针对专用 `write_probe`/新建失败探针，不能 UPDATE/DROP `customers` 或 `finance.accounts`。
- 证据日志放 `/tmp`（如 `/tmp/kyuubi-spark-deploy/`、`/tmp/kyuubi-spark-lead-verify*`），不是仓库产物；重启后可能丢失。

## 4. 架构与授权要点

```
beeline/JDBC ──10009──► Kyuubi Server（Java 17, -Xmx512m）
                          │ 按用户 spark-submit local[2]
                          ├── Spark Engine @ admin   (-Xmx768m)
                          ├── Spark Engine @ analyst (-Xmx768m)
                          └── Spark Engine @ hive    (-Xmx768m)
                                 │
                    Iceberg 1.12 + Kyuubi AuthZ 1.13（RangerRemoteAuthorizer）
                                 ├── Polaris REST :8181 ──► PostgreSQL/MinIO
                                 └── Ranger PDP :6500（header X-Forwarded-User: spark）
                                        └── 策略来自 Ranger Admin :6080
```

- `spark.sql.extensions` 同时包含 `IcebergSparkSessionExtensions` 与 `RangerSparkExtension`；AuthZ 是 **Ranger PDP 远程模式**，不是旧版 `spark.authorization.impl` / `RangerSparkAuthorization`，不要写旧配置。
- `ranger-spark-security.xml` 必须位于 `$SPARK_CONF_DIR`（本栈 `/opt/spark/conf`）；只放 `spark.jars` 不会生效。
- Ranger 服务 `lakehouse_spark` 的类型是 **`hive`**（Hadoop SQL），不是 `type=spark`；PDP 配置做 `lakehouse_spark -> hive` 映射。displayName 为 `Lakehouse Spark SQL`。
- Kyuubi 插件把内部 `USE` 映射为 Ranger 的 `_any`，用于 `USE`/`SHOW` 等；`_any` 命中资源上的任意 allow 项就会放行，**因此 public 允许项尤其危险**。
- 当前策略：5 条 `lh-*`（`lh-admin-data`/`lh-admin-udf`/`lh-admin-url`/`lh-analyst-select`/`lh-analyst-deny-email`）+ 6 条 Admin 默认策略，共 11 条。`analyst` 只有 `analytics` 的 `select`，`email` 列显式 deny；admin 全量；`hive` 无允许策略。
- **默认策略 public 缺口已修复**：`ranger-setup.py` 将 `all - database`（id 62）、`default database tables columns`（id 66）、`Information_schema database tables columns`（id 67）的 `groups=["public"]` allow 项改为 `admin`；不删策略、不改资源、不改 `lh-*`。当前无 public allow 项，服务下仍 11 条策略。不要回退该收紧，也不要重新引入 public 权限。
- 策略写请求需要 `?createPrincipalsIfAbsent=true` 自动创建缺失用户；当前 `analyst` id=16。
- 认证边界：Kyuubi `authentication=NONE` + Ranger PDP header 信任都只适合本机开发；不能当作生产隔离。生产化需替换为 JDBC/LDAP/Kerberos 认证 + TLS，并同步调整 PDP 认证方式。
- 当前未配置行过滤、列脱敏、组/角色/多 catalog 策略；Ranger 授权审计按用户决定关闭（PDP 2.9 无 PostgreSQL 审计目的地）。

## 5. 关键配置/代码入口

| 路径 | 作用 |
|------|------|
| `kyuubi/docker-compose.yml` | 当前唯一 Compose（基础层 + Ranger + Kyuubi）；所有服务追加在此 |
| `kyuubi/up.sh` | 基础层顺序启动/健康轮询（不是 Kyuubi Server 层） |
| `ranger/up.sh` | Ranger 层启动、setup、verify；不启动基础层 |
| `assets/ranger/ranger-setup.py` | 仅标准库；幂等 setup 5 条 `lh-*` + 默认策略 public 收紧 + 只读 verify |
| `assets/ranger/ranger-pdp-site.yaml` | PDP 配置（6500、header 认证、delegation、audit 关闭） |
| `assets/ranger/ranger-admin-install.properties` | 从 Ranger 镜像提取，仅改 `db_host=postgres`/`audit_store=none`/清空 Solr URL |
| `kyuubi-server/Dockerfile` | Spark 3.5.10 Java 17 + Kyuubi 1.13 发行包衍生镜像 |
| `kyuubi-server/up.sh` | 构建、启动 Kyuubi、种子、verify、手工 healthcheck；不启动基础层/Ranger |
| `kyuubi-server/seed.sql` | 幂等种子（仅新建 analytics/finance 表） |
| `kyuubi-server/verify.sh` | 只读验收 K1–K15；使用 `podman exec` + beeline |
| `assets/kyuubi/kyuubi-defaults.conf` | Kyuubi/Spark 配置（端口、认证、Polaris、AuthZ、资源与会话限制） |
| `assets/kyuubi/kyuubi-env.sh` | Kyuubi Server JVM 环境 |
| `assets/kyuubi/ranger-spark-security.xml` | Ranger PDP 客户端配置（挂到 `/opt/spark/conf/`） |
| `assets/polaris/init-polaris.sh` | Polaris catalog/角色初始化与验证 |
| `jars/` | 共享 JAR；`.gitignore` 忽略 `jars/*`，不要提交 JAR |

**JAR 版本陷阱**：Spark 3.5/Scala 2.12 使用 `jars/iceberg-spark-runtime-3.5_2.12-1.12.0.jar`、`jars/iceberg-aws-bundle-1.12.0.jar`、`jars/kyuubi-spark-authz-shaded_2.12-1.13.0.jar`。`jars/` 中还有旧的 Spark 4.1/Scala 2.13 原型 JAR（含 `-SNAPSHOT`），不要混用进当前 Kyuubi/Spark 栈。

## 6. 常见坑与排查

1. **容器名**：Kyuubi 容器完整名是 `lakehouse_kyuubi_kyuubi_1`（项目名 + 服务名，两个 `kyuubi`）；`lakehouse_kyuubi_ranger-pdp_1` 等同理。
2. **healthcheck 不自动跑**：`podman ps` 显示 `starting` 不一定代表服务不可用；用 `podman healthcheck run <容器>`，并优先以真实端点为准（Kyuubi 10009 `SELECT 1`；Polaris `/q/health`；PDP `/health/ready`；Admin 认证 API 200）。
3. **Kyuubi 引擎**：进程类是 `org.apache.kyuubi.engine.spark.SparkSQLEngine`（不是 `SparkHiveEngine`）。首次查询会触发引擎启动；同一用户复用；空闲 `PT10M` 后退出。重启 Kyuubi 容器会杀掉其内引擎，但数据在 Polaris/MinIO 中。
4. **`SHOW DATABASES`/`USE` 异常**：先调用 PDP 验证 `database:<ns>` 的 `_any`；检查默认策略 62/66/67 是否有 public allow 项；当前 `ranger-setup.py` 会自动收紧并失败报错，不要用放宽 `lh-analyst-select` 来掩盖问题。
5. **Ranger 默认策略**：Admin 创建 Hive 服务会自动生成 9 条默认策略；3 条与 `lh-admin-*` 签名冲突（错误 3010），setup 只删除可识别的同签名自动默认策略并重试；其余 6 条保留并做 public 收紧。不要删除未知非 `lh-*` 策略。
6. **策略用户**：策略引用不存在用户会报 400；`createPrincipalsIfAbsent=true` 会由 Admin 自动创建。不要手工预建/删除用户。
7. **beeline 告警**：`[WARN] Failed to create directory: /nonexistent/.beeline` 是无害历史目录提示，不影响结果。
8. **内存**：容器限制 Kyuubi `3g`、Admin `2g`、PDP `1g`。3 个用户引擎同时热时 Kyuubi 容器约 2.8/3.2 GB（约 87%），主机可用内存约 2.4–2.6 GiB；4 个并发引擎有 OOM 风险。不要随意加并发/再加重型服务；如需扩容，先评估 `spark.driver.memory`、TTL、Compose 限额并重新验证。
9. **镜像/网络**：需要外网时代理 `http://127.0.0.1:7890`；镜像站 `docker.1ms.run`。本机 `curl` 访问本地服务要加 `--noproxy '*'`。**未经用户明确同意不要拉取新镜像/启动新服务**；当前镜像均已本地存在。
10. **共享 PostgreSQL**：只新增独立 `ranger` 库与 `rangeradmin` 角色；**不要触碰 `POLARIS` 库**。需要备份/清理/回滚数据库对象时先明确确认，不自动执行。
11. **旧原型**：根 `docker-compose.yml`、`minio/`、`postgres/`、`polaris/`、`spark/`、`curvine/`、`duckdb/`、`assets/spark/`、旧 Root 卷均保持不动；不要运行、覆盖、删除或把它们混入当前栈。

## 7. 修改与验收约定

- 用户协作模式：lead 制定方案；实现可由子代理完成；**lead 必须独立复核**（不复用实现方 verify 的断言）。所有结论需有实际命令/输出/日志证据。
- 不提交 Git（除非用户明确要求）；`README.md` 属于旧原型说明，不能擅自回滚；当前栈文件已纳入 Git。
- 修改前先读对应文档；修改后同步文档中的状态/偏差/命令/验收结果，避免文档与文件/运行态不一致。
- 共享文件单写者：Compose、`ranger-setup.py`、`up.sh`、文档不要并发写；写入前告知/协调。
- 修改 Compose 后跑：
  ```bash
  /usr/bin/podman-compose -p lakehouse_kyuubi -f kyuubi/docker-compose.yml config
  ```
  并确认无新增卷、无 `depends_on`、端口仍仅 `127.0.0.1`、基础层/Ranger 服务定义未被破坏。
- 修改 shell/Python 后至少做 `bash -n` / `python3` 语法检查（不要在仓库内留下 `__pycache__`）；实际启动并运行 `bash kyuubi-server/up.sh` 与 `bash kyuubi-server/verify.sh`。
- 涉及 Ranger 时再运行 `bash ranger/up.sh`，确认 `no-public-default-access` 且 `lh-*` 仍 5 条、总数仍 11；不要只改数据库不更新 `ranger-setup.py`。
- 涉及 Kyuubi 时确认：`up.sh` 退出 0、verify 通过；重复 `up.sh`、重启、删除重建 Kyuubi 容器（仅该容器）后数据/策略/授权仍正确；`SHOW`/`USE`/写拒绝/配置绕过均复测。
- 任何否定用例（拒绝/禁止）必须验证真实失败与无敏感数据泄漏；不要把“没有输出”当通过。
- 结束时报告：改动文件、实际命令与退出码、通过/失败项、偏差、证据路径、未验证/遗留。不要报告未执行过的验证。

## 8. 已知限制与后续方向

- Kyuubi 认证为 `NONE`，Ranger PDP 为 header 信任；无生产级认证/TLS。
- 未现场等满 10 分钟验证引擎空闲退出；三次热引擎压到约 87% 容器限额，长稳/并发/大结果集未验证。
- 6 条 Admin 默认策略仍保留（三条 public 项已收紧）；完整最小权限清理未做。
- 行过滤、列脱敏、组/角色策略、多 catalog 策略未配置/未验证；Ranger 审计关闭。
- 未在全新空 PostgreSQL/新 Ranger 服务上从零重跑；3010 与默认策略 public 收紧已在活环境验证且幂等。
- Kyuubi Server 1.13 实际运行在 Java 17；其引擎包按 Spark 3.5.9 构建、运行于 Spark 3.5.10，当前全部用例通过，但未做长期 soak。
- 后续可做：JDBC/LDAP/Kerberos + TLS、降低并发内存风险、按需清理默认策略、行过滤/脱敏、如确需审计再引入受支持目的地。

## 9. 当前相关证据位置（非仓库）

- `/tmp/kyuubi-spark-probe/`：衍生镜像与 Java 17 Spark 引擎原型探针。
- `/tmp/kyuubi-spark-deploy/`：实现子代理构建、up/verify、K1–K15、失败尝试与最终回归证据。
- `/tmp/kyuubi-spark-lead-verify/`、`/tmp/kyuubi-spark-lead-verify*.log`：lead 独立验收（67 PASS / 0 FAIL）与 PDP/Ranger/挂载证据。
- `/tmp/kyuubi-spark-lead-up-{idempotent,restart,recreate}.log`：lead 幂等/重启/重建回归。
- `/tmp/ranger-policies-before-kyuubi-hardening.json`、`/tmp/kyuubi-spark-policies-after-hardening.json`：Ranger 策略加固前后快照。

> 维护本文件时：只写当前已验证事实；发现与文档/运行态不一致先核实再更新。不要把本文件的本地开发凭据、示例或旧原型说明用于生产。
