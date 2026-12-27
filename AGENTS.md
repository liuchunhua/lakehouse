# AGENTS.md — Lakehouse 工作指南

> 本文件供在本仓库工作的 AI/自动化代理与开发者使用。最后核对：2026-12-27 晚（当日：引擎 GROUP 级共享集成 + 证据目录迁出 `/tmp` + 冷启动修复 → 已提交入库；随后 `MASK_SHOW_FIRST_4` 脱敏与**会话用户签名启用**两项改动尚未提交，HEAD 用 `git log -1` 查看）。
> 工作目录：`/mnt/STORE/lakehouse`。**先读本文件与对应 `docs/` 方案，再执行操作。**

## 0. 必守摘要（TL;DR）

- 当前环境是 **Podman + podman-compose**，不是 Docker；不要执行 `docker` / `docker compose`。
- 当前有效栈是 **MinIO + PostgreSQL 18.4 + Polaris 1.10.0 + Iceberg 1.12.0 + Ranger 2.9.0 + Keycloak 26.8.4 + Kyuubi 1.13.0（REST-only + Keycloak Bearer）+ Spark 3.5.10（Java 17）**。
- **不要按根目录 `README.md` 操作**：它描述旧的 Docker/Curvine/Spark 4.1 原型，不是当前运行栈。
- 当前唯一 Compose 文件是 `kyuubi/docker-compose.yml`，项目名 `lakehouse_kyuubi`；`kyuubi/up.sh` 只启动基础层，`keycloak/up.sh` 添加 Keycloak，`ranger/up.sh` 添加 Ranger，`kyuubi-server/up.sh` 添加 Kyuubi。
- 不要执行项目级 `podman-compose down`；不要删除/重建数据卷；不要动旧根 Compose、旧模块与旧卷；除非用户明确要求，否则不要提交 Git；未经明确授权不要拉取镜像。
- Kyuubi 当前为 **REST-only（仅 `127.0.0.1:10099`）+ Keycloak Bearer 认证**（`authentication=CUSTOM`，Bearer-only provider）；Thrift 10009/beeline 已移除，无 token 的请求一律 401/403。**整栈仍是本机开发形态：HTTP 无 TLS、Keycloak `sslRequired=none`、本地 CLI 走 Direct Access Grants——禁止暴露到网络或用于生产。**
- Keycloak secret 在 `keycloak/.secrets.env` / `.keycloak.env`（0600、Git 忽略）：**任何命令、日志、文档不得打印其值**；取 token 用 `bash keycloak/get-token.sh <admin|analyst|hive>`。
- Ranger 授权审计按用户决定保持关闭；不引入 Solr，不部署 `ranger-db`/`ranger-solr`。
- **Spark 引擎为 GROUP 级共享**（2026-12-27 起）：`kyuubi.engine.share.level=GROUP` + `hadoop.security.group.mapping=KeycloakEngineGroupMapping` 把**所有**认证用户映射到组 `spark`，全栈只有 **1 个**共享引擎；用户间数据隔离完全依靠 Ranger AuthZ 按每条语句的 `kyuubi.session.user` 判定。不要改回 USER 级：Kyuubi 1.13 在 `POST /sessions` 时就立刻拉起引擎，第 4 个 principal（哪怕只是服务账号开个会话、不跑 SQL）会把容器顶到 3g 上限并让内核 OOM 杀掉随机用户的引擎（已三次复现）。
- **证据目录是 `/mnt/STORE/lakehouse-evidence/`（仓库外、持久）**，`up.sh`/`verify.sh`/`test.sh` 的默认值已指向此处；不要再往 `/tmp` 写证据——2026-12-27 主机重启已把此前 `/tmp` 下的全部验收证据清空。
- 共享 PostgreSQL 只做增量变更：Ranger 使用独立 `ranger` 库，Keycloak 使用独立 `keycloak` 库/角色；**绝不修改/删除 `POLARIS` 库或旧卷**。本仓库阶段约定不自动做 `pg_dumpall` 备份；如需备份先询问。
- **已知高危缺口（2026-12-27 实测，尚未修复）**：Kyuubi AuthZ 默认跳过内置函数（`SYSTEM`）与临时函数（`TEMP`）的权限检查，任何已认证用户（实测用 `analyst`）都能用 `reflect(...)`/`java_method(...)`，或 `CREATE TEMPORARY FUNCTION ... AS 'org.apache.hadoop.hive.ql.udf.generic.GenericUDFReflect'` 后调用，在**共享引擎**内调用任意 Java 静态方法——已实测读出 `/opt/kyuubi/conf/kyuubi-defaults.conf` 中的 MinIO/Polaris root 凭据。修复前不要把 Kyuubi REST 开放给不受信任的用户，不要把它当作已具备企业级权限边界；详见第 4、6、8 节。现有 verify.sh 与 lead 脚本都**不覆盖**这一面，基线全绿不代表它安全。
- **会话用户签名已启用**（2026-12-27 晚，`kyuubi.session.user.sign.enabled=true`）：此前引擎启动报 `Invalid user identifier [null]` 的根因是引擎默认启动 SQL（`SHOW DATABASES`）在语句上下文之外触发 AuthZ；现用纯配置 workaround 解决——4 个 init SQL 键钉空 + `kyuubi.session.conf.ignore.list` 加 10 个 `.*` 前缀通配项保护签名开关与 init 键。**不要往这些键里放回 SQL、不要删通配项**（verify K12c 守护）。它给 Server→引擎链路加了完整性校验，但**不是引擎认证**：直连引擎并自带密钥对的客户端仍能通过（设计限制，见第 4/8 节），引擎 Thrift 端口必须继续对不可信方不可达（当前仅 podman 网络内，宿主机不可达）。
- **另外两个既有缺口（2026-12-27 晚实测，尚未修复）**：① Kyuubi AuthZ 对**不引用任何列**的查询不做表权限检查——任何已认证用户可对任意无权限表执行 `SELECT count(*)`/`SELECT 1 ... LIMIT n` 取得行数，还能带 `WHERE` 谓词统计行数（盲推断通道），并以报错差异探测表是否存在；② `kyuubi.session.conf.restrict.list` 的精确匹配条目可被**尾随空格别名**绕过（`SessionManager.validateKey` 比较 trim 之前的键），拉起引擎的会话可借此改写受保护配置。详见第 4/6/8 节；verify 与 lead 基线**都不覆盖**这两项。
- 修改后必须用实际运行验证（`up.sh`/`verify.sh`），不要只做静态推断；不要夸大已验证内容。

## 1. 文档可信度与当前事实

按优先级阅读：

1. [docs/keycloak-kyuubi-rest-plan.md](./docs/keycloak-kyuubi-rest-plan.md)：**当前认证架构与运行手册**（Keycloak 26.8.4、REST-only、provider、token helper、验收证据、已知限制）。
2. [docs/kyuubi-spark-deploy-plan.md](./docs/kyuubi-spark-deploy-plan.md)：Kyuubi + Spark + AuthZ 架构、K1–K15 验收与执行结果；顶部有当前状态注记——其中 NONE/Thrift 相关描述与第 12 节属**历史记录**，操作以本文件与新方案为准。
3. [docs/ranger-deploy-plan.md](./docs/ranger-deploy-plan.md)：Ranger Admin/PDP、策略、默认策略 public 项收紧、验证与遗留。
4. [docs/minio-polaris-deploy-plan.md](./docs/minio-polaris-deploy-plan.md)：MinIO/PostgreSQL/Polaris 基础层及 Spark/Iceberg 接入配置。
5. [docs/lakehouse-kyuubi-ranger-plan.md](./docs/lakehouse-kyuubi-ranger-plan.md)：历史总览，**已过时**，顶部有更新说明，只能作背景参考。
6. 根 `README.md`：旧原型说明（Docker、Curvine、Spark 4.1、Lance 等），**不是当前运行手册**；属于旧原型文档，不要擅自覆盖。

外部源码参考（均 detached HEAD，仅用于核对，不是本仓库构建产物）：`/mnt/STORE/spark`（v3.5.10）、`/mnt/STORE/kyuubi`（v1.13.0）、`/mnt/STORE/ranger`（release-ranger-2.9.0）、`/mnt/STORE/polaris`、`/mnt/STORE/iceberg`。不要切分支/reset 这些目录，除非任务明确涉及源码更改。

## 2. 当前运行栈

| 服务 | 容器 | 镜像 | 主机端口 | 说明 |
|------|------|------|----------|------|
| MinIO | `lakehouse_kyuubi_minio_1` | `docker.1ms.run/pgsty/minio:RELEASE.2026-08-04T00-00-00Z` | 9000/9001 | bucket `lakehouse-bucket` |
| PostgreSQL | `lakehouse_kyuubi_postgres_1` | `docker.io/library/postgres:18.4` | 5432 | 库 `POLARIS`、`ranger`、`keycloak`（同实例，独立库） |
| Polaris | `lakehouse_kyuubi_polaris_1` | `docker.1ms.run/apache/polaris:1.10.0` | 8181/8182 | realm `POLARIS`，catalog `lakehouse_catalog` |
| Ranger Admin | `lakehouse_kyuubi_ranger-admin_1` | `docker.1ms.run/apache/ranger:2.9.0` | 6080 | 服务 `lakehouse_spark`（`type=hive`） |
| Ranger PDP | `lakehouse_kyuubi_ranger-pdp_1` | `localhost/ranger-pdp:2.9.0` | 6500 | 远程 PDP；Kyuubi/Spark AuthZ 调用 |
| Keycloak | `lakehouse_kyuubi_keycloak_1` | `docker.1ms.run/keycloak/keycloak:26.8.4` | 8080 | realm `lakehouse`；Kyuubi REST 身份源；DB 复用 postgres `keycloak` 库 |
| Kyuubi | `lakehouse_kyuubi_kyuubi_1` | `localhost/kyuubi-spark:1.13.0` | 10099（仅 REST） | Server + **单个共享**本地 Spark 引擎（GROUP 级，组 `spark`，同容器）；Keycloak Bearer；10009 已移除 |

补充：

- 网络：`lakehouse_kyuubi_default`；容器内服务名即 `minio`、`postgres`、`polaris`、`ranger-admin`、`ranger-pdp`、`keycloak`、`kyuubi`。不要用 `localhost` 作为容器间地址。
- **不存在** `ranger-db`、`ranger-solr` 容器；8983 未监听；没有 Spark 4040 主机监听；Kyuubi 内嵌 ZooKeeper 仅运行在 Kyuubi 容器内，2181 不发布。
- **主机端口无 10009**（Thrift 前端已从 Compose 移除，verify K1c 断言）；Keycloak 管理端口 9000 仅容器内（主机 9000 归 MinIO），8443 未发布。
- `localhost/ranger-pdp:2.9.0` 由上游 `apache/ranger-tools` 的 `release/Dockerfile.ranger-pdp` 预先构建，本仓库没有它的 Dockerfile；不要删除它。
- `localhost/kyuubi-spark:1.13.0` 由 `kyuubi-server/Dockerfile` 构建：Spark 3.5.10 Java 17 基础镜像 + Kyuubi 1.13 发行包。**官方 `apache/kyuubi:1.13.0` 只是 JDK 8 网关，没有 Spark/`spark-submit`，不能直接拿来当本方案引擎。**
- Keycloak 镜像 `docker.1ms.run/keycloak/keycloak:26.8.4` 经批准的 1ms.run 镜像站拉取（拉取需用户授权；quay.io/Docker Hub 直连受限，1ms 曾上游限流后重试成功；当时的拉取日志在 `/tmp`，已随 2026-12-27 主机重启丢失）。
- 所有服务都定义在同一个 `kyuubi/docker-compose.yml` 中；`kyuubi/up.sh` 只启动其中的基础层服务，`keycloak/up.sh` 启动 Keycloak 层，`ranger/up.sh` 启动 Ranger 层，`kyuubi-server/up.sh` 启动 Kyuubi 层。
- 认证插件 JAR `jars/kyuubi-auth-keycloak-1.0.0.jar` 由 `bash kyuubi-auth-keycloak/build.sh` 用本地 Kyuubi 镜像内 JDK17 构建（宿主机无 Java；不拉镜像、零额外运行时依赖），只读挂载进 `/opt/kyuubi/jars/`。缺该 JAR 时 `kyuubi-server/up.sh` preflight 直接失败。
- 组映射插件 JAR `jars/keycloak-engine-group-mapping-1.0.0.jar` 由 `bash keycloak-engine-group-mapping/build.sh` 同样方式构建，**同一文件挂两处**：`/opt/kyuubi/jars/`（Server classpath，`bin/kyuubi` 只 glob 这里；Server 用它解析 primary group 决定路由）与 `/opt/spark/jars/`（Engine classpath，spark-submit 只认这里；引擎的 Ranger `AccessRequest` 每条语句都会调 `UGI.getGroupNames`）。只挂一处会让引擎每条 SQL 抛 `ClassNotFoundException`。插件的配置经 Compose 环境变量 `KEYCLOAK_ENGINE_GROUP_MODE/STATIC_MAP/DEFAULT` 注入（Server 与 Engine 同容器共享环境变量；写进 `kyuubi-defaults.conf` 的 `keycloak.engine.group.*` 键到不了引擎）。`share.level=GROUP` 时缺该 JAR，`kyuubi-server/up.sh` preflight 直接失败。

### 2.1 本机开发凭据（仅本机，不得用于生产/公共仓库）

| 目标 | 凭据 |
|------|------|
| MinIO | `minio_root / minio123`（S3 与 Console） |
| PostgreSQL | `postgres / postgres123`；Ranger DB 用户 `rangeradmin / rangerR0cks!` |
| Polaris | `root / s3cr3t`；realm `POLARIS`；catalog `lakehouse_catalog`，S3 静态凭据 `minio_root / minio123` |
| Ranger Admin | `admin / rangerR0cks!` |
| Keycloak / Kyuubi | 用户 `admin`、`analyst`、`hive`（后者为无策略测试用户）与 bootstrap admin、client secret 均在 `keycloak/.secrets.env`（0600、Git 忽略——**不要把值写进文档/日志/命令回显**）。取 token：`bash keycloak/get-token.sh <admin\|analyst\|hive>` 或 `--client-credentials kyuubi-automation`。issuer `http://127.0.0.1:8080/realms/lakehouse`。历史备注：Kyuubi 曾为 `authentication=NONE` 无密码，已被 Bearer 取代 |

Polaris catalog 使用 S3 endpoint `http://minio:9000`、path-style、region `us-west-2`、`stsUnavailable=true`；**不使用 vended credentials**，客户端必须显式配置静态 S3 凭据、endpoint、path-style、region。

## 3. 启动、验证、停止

### 3.1 启动顺序（前置层必须先运行）

```bash
cd /mnt/STORE/lakehouse
bash kyuubi/up.sh            # 基础层：MinIO/PostgreSQL/Polaris
bash keycloak/up.sh          # Keycloak 层：PG keycloak 库、realm/clients/users、token 冒烟
bash ranger/up.sh            # Ranger Admin/PDP + 策略 setup/verify
bash kyuubi-server/up.sh     # 构建/启动 Kyuubi（REST-only + Bearer），Bearer 种子数据，运行 verify.sh
```

- 每个 `up.sh` 都是幂等的；后一层不会自动启动前一层。缺前置层时会给出提示并失败。
- `keycloak/up.sh` 要求 Keycloak 镜像已在本地（不自动 pull）且基础 PostgreSQL 运行；只启动 `keycloak` 服务，绝不重启 Kyuubi/Ranger/基础层（脚本断言 Kyuubi StartedAt 不变）。改过 `assets/kyuubi/` 认证配置后需重跑 `kyuubi-server/up.sh` 重建容器才生效。末尾的 JWKS 可达性检查：Kyuubi 容器在运行则 `podman exec` 进去取；**冷启动（Kyuubi 容器尚不存在，即上面顺序中的正常情况）改用同一 Compose 网络内的一次性 `alpine/curl` 容器**（`--pull=never`，用完即删），不再 exit 1。
- `kyuubi-server/up.sh` preflight 现在还检查 Keycloak 容器、`keycloak/get-token.sh`、auth JAR，以及（`share.level=GROUP` 时）组映射 JAR；缺任一即失败并提示对应 `up.sh`/`build.sh`。
- Kyuubi 镜像构建使用 `podman build --pull=never`，只用本地 Spark/Kyuubi 基础镜像；不要改成联网拉取。
- 宿主机 Podman **不会自动执行 healthcheck**，脚本末尾会 `podman healthcheck run`；容器显示 `starting` 时先手工刷新再判断，不能仅凭容器状态断言失败。
- 本机 `podman-compose` 会把 `depends_on` 转成 Podman `--requires`，一次性容器退出后会导致下游启动失败，因此当前 Compose **刻意不写跨服务 `depends_on`**，由 `up.sh` 顺序编排并轮询真实端点。不要新增 `depends_on`。
- `podman-compose run` 需加 `-T`（禁用 TTY）；`podman exec` 不识别大写 `-T`；psql 建议 `-X -P pager=off`。
- 本机不自动跑 healthcheck；可手工：`podman healthcheck run lakehouse_kyuubi_kyuubi_1`。

### 3.2 验证

```bash
# Kyuubi 层次只读验收（KA 认证矩阵 + K1–K15；需要 Keycloak 与 Kyuubi 容器运行）
bash kyuubi-server/verify.sh

# 以 admin 身份跑一条 SQL（REST + Bearer；token 只进 0600 临时文件，勿回显）
TOK=$(mktemp); chmod 600 "$TOK"
bash keycloak/get-token.sh admin > "$TOK"
python3 -B kyuubi-server/rest_sql.py --token-file "$TOK" "SELECT 1"
rm -f "$TOK"
```

- **beeline/Thrift 10009 已退役**（Keycloak REST-only 改造）：不要再写 `kyuubi-beeline`、`jdbc:kyuubi://...:10009` 或 `podman exec ... beeline` 的操作步骤；客户端一律走 `http://127.0.0.1:10099/api/v1` + `Authorization: Bearer`（`kyuubi-server/rest_sql.py`，或 `kyuubi-query` skill 2.0.0：`python3 ~/.agents/skills/kyuubi-query/scripts/submit_sql.py --token-file <token文件> "<SQL>"`，或设 `KYUUBI_TOKEN_FILE`）。
- Kyuubi `verify.sh` 当前为 **50** 项（PASS=50 基线，2026-12-27 起；含 KA0–KA6 认证矩阵、K1c“主机无 10009”、K12a/K12d“GROUP 级单引擎 + `--proxy-user spark`”、K12c“session user sign 已开启 + 启动 SQL workaround 完整（静态配置、引擎启动参数、走私键被忽略）”）；Ranger 层由 `ranger/up.sh` 内的 `ranger-verify` 检查（含 `no-public-default-access`）。
- lead 独立复核脚本：`/mnt/STORE/lakehouse-evidence/kyuubi-auth-lead-verify/lead-checks.sh`（仓库外，刻意不复用 verify.sh 的断言；基线 **91 PASS / 0 FAIL**）。它比 verify.sh 多覆盖：脱敏绕过（函数包装/别名/子查询/CTE/临时视图/聚合/大小写/全限定）、`WHERE`/`ORDER BY`/`GROUP BY`/JOIN 推断、automation 服务账号“认证通过但无授权”、Ranger 策略独立审计、PDP 直连决策、端口/配置断言，以及 **GROUP 模式专属的跨用户探测**（`CACHE TABLE` 双向、`global_temp` 视图、会话 temp view、会话 SQL conf、3 客户端并发 54 条语句）。`LEAD_PROBE_4TH_ENGINE=1` 时末尾再开第 4 个 principal 的会话，断言 `oom_kill` 不变且引擎仍为 1 个。
- 预期路由：所有用户共用 1 个 Spark 引擎（组 `spark`），**首个**查询冷启动约 7–11 秒，之后所有用户复用；Kyuubi REST 端口约 4 秒就绪。
- 负向用例必须同时满足“实际失败（rc≠0）+ 拒绝语义 + 未返回敏感数据”，不能只看“没有输出”。
- 当前不存在 `SHOW DATABASES` 的 namespace 泄漏：analyst 只应看到 `analytics`；`USE finance` 必须被拒。若回归，优先检查 Ranger 默认策略是否重新出现 `groups=["public"]`（见第 6 节），不要去放宽 `lh-*` 策略。

### 3.3 停止/重建（严格限制）

```bash
# 只停/删 Kyuubi 容器（保留数据、基础层、Ranger、Keycloak）
podman rm -f lakehouse_kyuubi_kyuubi_1
# 重新构建/启动 Kyuubi 层
bash kyuubi-server/up.sh
```

- **禁止**执行 `podman-compose -p lakehouse_kyuubi down` 或 `down -v`：会停掉/清理基础层与旧数据卷。
- 需要重启服务时只针对具体容器，例如 `podman restart lakehouse_kyuubi_kyuubi_1`；之后运行 `bash kyuubi-server/up.sh` 等待就绪并验证。
- Keycloak 容器同样可单独删重建：`podman rm -f lakehouse_kyuubi_keycloak_1 && bash keycloak/up.sh`（realm/用户数据在 PG `keycloak` 库中，不丢）。Keycloak 不可用时 Kyuubi REST 新会话全部认证失败——这是设计行为，**不要退回 NONE**。
- 种子数据在现有 Polaris/MinIO 中：`analytics.customers`（3 行）、`analytics.write_probe`（2 行）、`finance.accounts`（2 行）。不要删除/覆盖既有对象；授权写拒绝测试只能针对专用 `write_probe`/新建失败探针，不能 UPDATE/DROP `customers` 或 `finance.accounts`。
- 证据日志放 **`/mnt/STORE/lakehouse-evidence/`**（仓库外、Git 忽略范围之外、持久；`kyuubi-server/up.sh`→`kyuubi-spark-deploy/`、`verify.sh`→`kyuubi-auth-verify/`、`keycloak/up.sh`→`keycloak-deploy/`、`keycloak-engine-group-mapping/test.sh`→`keycloak-engine-group-mapping.log`，均可用 `EVID_DIR=`/`LOG_FILE=` 覆盖）。**不要放 `/tmp`**：该目录在主机重启时被清空，2026-12-27 已因此丢失此前全部验收证据。
- **回滚 GROUP → USER 级共享**（仅在明确需要每用户独立引擎时；会重新引入第 4 principal OOM 问题）：① `assets/kyuubi/kyuubi-defaults.conf` 把 `kyuubi.engine.share.level` 改回 `USER` 并删掉 `hadoop.security.group.mapping` 行；② `kyuubi/docker-compose.yml` 删掉 `keycloak-engine-group-mapping` 的两处挂载与三个 `KEYCLOAK_ENGINE_GROUP_*` 环境变量；③ `podman rm -f lakehouse_kyuubi_kyuubi_1 && bash kyuubi-server/up.sh`；④ `verify.sh` 的 K12a/K12d 与 lead-checks 的 J12 断言是按 GROUP 写的，需同步改回。改动前的四个文件快照在 `/mnt/STORE/lakehouse-evidence/group-mapping-integration/rollback/`。

## 4. 架构与授权要点

```
get-token.sh ──► Keycloak 26.8.4 :8080（realm lakehouse；issuer http://127.0.0.1:8080/realms/lakehouse）
                   │ Bearer JWT（RS256；aud∋kyuubi；azp∈kyuubi-rest,kyuubi-local-cli,kyuubi-automation）
                   ▼
REST 客户端 ──10099──► Kyuubi Server（Java 17, -Xmx512m；authentication=CUSTOM，
                        │  Bearer-only provider com.lakehouse.kyuubi.auth.KeycloakBearerProvider；
                        │  administrators=admin；Thrift 10009 已移除）
                        │ 会话用户 = preferred_username
                        │ primary group = KeycloakEngineGroupMapping(static) → 一律 `spark`
                        │   ⇒ 引擎空间 /kyuubi_1.13.0_GROUP_SPARK_SQL/spark，--proxy-user spark
                        ▼
                   单个共享 Spark Engine（local[2], -Xmx768m；admin/analyst/hive/服务账号 全部复用）
                     ├─ 每条语句：SparkOperation 设线程级 kyuubi.session.user → AuthZUtils.getAuthzUgi 按此授权
                     ├─ 每个 Kyuubi 会话独立 SparkSession（temp view / SQL conf / 当前库 隔离）
                     └─ SparkContext 级共享：CACHE TABLE、global_temp（已做跨用户探测，见第 8 节）
                                 │
                    Iceberg 1.12 + Kyuubi AuthZ 1.13（RangerRemoteAuthorizer）
                                 ├── Polaris REST :8181 ──► PostgreSQL/MinIO
                                 └── Ranger PDP :6500（header X-Forwarded-User: spark）
                                        └── 策略来自 Ranger Admin :6080
```

- `spark.sql.extensions` 同时包含 `IcebergSparkSessionExtensions` 与 `RangerSparkExtension`；AuthZ 是 **Ranger PDP 远程模式**，不是旧版 `spark.authorization.impl` / `RangerSparkAuthorization`，不要写旧配置。
- `ranger-spark-security.xml` 必须位于 `$SPARK_CONF_DIR`（本栈 `/opt/spark/conf`）；只放 `spark.jars` 不会生效。
- Ranger 服务 `lakehouse_spark` 的类型是 **`hive`**（Hadoop SQL），不是 `type=spark`；PDP 配置做 `lakehouse_spark -> hive` 映射。displayName 为 `Lakehouse Spark SQL`。
- Ranger 服务定义里的 `jdbc.url=jdbc:hive2://kyuubi:10009/default` 只是展示元数据，PDP 从不连接它；10009 移除不影响授权链路（lead 复核确认）。
- Kyuubi 插件把内部 `USE` 映射为 Ranger 的 `_any`，用于 `USE`/`SHOW` 等；`_any` 命中资源上的任意 allow 项就会放行，**因此 public 允许项尤其危险**。
- 当前策略：5 条 `lh-*`（`lh-admin-data`/`lh-admin-udf`/`lh-admin-url`/`lh-analyst-select`/`lh-analyst-mask-email`）+ 6 条 Admin 默认策略，共 11 条。`analyst` 只有 `analytics` 的 `select`；`analytics.customers.email` 由 `lh-analyst-mask-email`（Masking policy，`policyType=1`，`MASK_SHOW_FIRST_4`，2026-12-27 由 `MASK_HASH` 改为此）脱敏，`SELECT *` 可执行，email 保留前 4 个字符、其余替换为 `x`/`X`/`n`/`U`（种子值分别为 `alicxUxxxxxxxUxxx`、`bob@xxxxxxxUxxx`、`caroxUxxxxxxxUxxx`），不返回完整原始 email；admin 全量仍见原始 email；`hive` 无允许策略。2026-12-27 通过 Ranger REST API 删除旧 `lh-analyst-deny-email` 并新建上述 Masking 策略，`ranger-setup.py` 幂等维护并自动退役旧 deny。
- **`MASK_SHOW_FIRST_4` 的保密边界（2026-12-27 实测）**：保留前 4 个字符（本数据为 `alic`/`bob@`/`caro`），其余按字符类别替换为 `x`/`X`/`n`/`U`，不再是无盐 MD5（历史 `MASK_HASH` 的无盐 MD5 反查风险已随本次替换消失）。lead 复核的 D1–D17 函数包装/子查询/CTE/临时视图/聚合/别名/大小写/全限定探测均只得到掩码值，未见完整原值；直接 `WHERE email = 'alice@example.com'`、`LIKE 'alice%'`、`substr(email,1,5)='alice'` 与已知 MD5 的 JOIN 均返回 0 行。但前 4 个字符必然可见（`bob@...` 还会暴露 `@`），仍不是强保密；若需完全不显示可改用 `MASK_NULL`/`MASK_REDACTED`（**由用户决定**）。
- **默认策略 public 缺口已修复**：`ranger-setup.py` 将 `all - database`（id 62）、`default database tables columns`（id 66）、`Information_schema database tables columns`（id 67）的 `groups=["public"]` allow 项改为 `admin`；不删策略、不改资源、不改 `lh-*`。当前无 public allow 项，服务下仍 11 条策略。不要回退该收紧，也不要重新引入 public 权限。
- 策略写请求需要 `?createPrincipalsIfAbsent=true` 自动创建缺失用户；当前 `analyst` id=16。
- 认证现状：Kyuubi REST = `authentication=CUSTOM` + Keycloak Bearer（provider fail-closed：RS256 验签/iss/aud/azp/typ/exp/nbf/用户名合法性；Basic 类刻意未配置故不可用）；会话用户 = token 的 `preferred_username`；`kyuubi.server.administrators=admin` 管控 `/admin/sessions`。
- `kyuubi.session.user.sign.enabled` **已启用**（2026-12-27 晚，纯配置 workaround）。此前开启后引擎启动报 `Invalid user identifier [null]`，根因不是“AuthZ 早于 local property”这么笼统，而是：引擎**默认启动 SQL**（`kyuubi.engine.initialize.sql=SHOW DATABASES`，即 `kyuubi.engine.spark.initialize.sql` 的回退值）在 `SparkSQLEngine.createSpark` 创建 SparkSession 时执行，不在任何语句上下文里、线程级 `kyuubi.session.user` 尚未设置，`RuleAuthorization` 对每个计划节点调 `AuthZUtils.getAuthzUgi` 就直接拒绝，引擎起不来；任何非空的启动/会话初始化 SQL 都同样失败（上游 master 仍未修）。workaround：`kyuubi-defaults.conf` 把 4 个 init SQL 键（`kyuubi.engine.initialize.sql`、`kyuubi.engine.spark.initialize.sql`、`kyuubi.engine.session.initialize.sql`、`kyuubi.session.engine.spark.initialize.sql`）全部钉为空，并把签名开关与这 8 个 init 键的 `kyuubi.*`/`spark.kyuubi.*` 两种写法（共 10 项）以 `.*` **前缀通配**加进 `kyuubi.session.conf.ignore.list`。**必须放 ignore 不能放 restrict**：Server 每次引擎 OpenSession 都会下发 `kyuubi.session.user.sign.enabled=true`，list 会原样转发给引擎，restrict 会让引擎拒绝所有会话。链路：Server 用进程级 ECDSA（secp521r1）密钥对会话用户签名，随每次会话下发 `kyuubi.session.sign.publickey` + `kyuubi.session.user.sign`，引擎在每条语句里设为线程级属性（`SparkOperation.withLocalProperties`），AuthZ 授权前校验（`AuthZUtils.verifyKyuubiSessionUser`）。已验证（2026-12-27 晚）：引擎启动参数只有 `spark.kyuubi.session.user.sign.enabled=true`、4 个 init 键为空；引擎日志无 `[null]`；verify 50 PASS、lead 91 PASS；带全部走私键（精确 + 尾随空格别名，共 16 个）的会话拉起引擎时受保护的 14 个全被忽略；运行时 `SET spark.kyuubi.session.user.sign.enabled=false` 不影响校验；引擎直连无签名字段/签名与用户名不符/垃圾公钥一律被拒且无数据。**边界**：校验用的公钥来自会话配置本身，引擎不钉住 Server 公钥，直连引擎并自带密钥对的客户端可以通过（见第 8 节）。
- 认证边界（仍是本机开发形态）：Keycloak/Kyuubi 均 loopback HTTP 无 TLS（Kyuubi 1.13 REST 无原生 TLS，生产需 HTTPS 反代）；realm `sslRequired=none`、`start-dev` profile；`kyuubi-local-cli` Direct Access Grants 仅开发；本地验签无 introspection/即时撤销；Keycloak 组/角色不映射 Ranger。Ranger PDP header 信任边界未变。详见 docs/keycloak-kyuubi-rest-plan.md 第 11 节。
- 当前已配置单列脱敏（analyst 的 `analytics.customers.email` → `MASK_SHOW_FIRST_4`，见第 4 节）；未配置行过滤、其他列/表脱敏、组/角色/多 catalog 策略；Ranger 授权审计按用户决定关闭（PDP 2.9 无 PostgreSQL 审计目的地）。
- **数据面是单一信任域**：所有用户的引擎用同一组 Polaris principal（`root`，`PRINCIPAL_ROLE:ALL`）与 MinIO root 静态凭据访问数据（`spark.sql.catalog.polaris.credential` 在 restrict list 内，客户端按原样键名无法覆盖；但 restrict list 是精确匹配，尾随空格别名可绕过——见第 6 节第 23 条，该键本身未被实测绕过）。Polaris 在这条链路里只是元数据目录，**不做任何权限判定**——`analyst` 看不到 `finance`、email 被脱敏，全部由 Spark 内的 `RangerSparkExtension` + PDP 实现。任何绕过 Spark 直连 Polaris(8181)/MinIO(9000) 的路径都拥有全部数据；当前只靠 `127.0.0.1` 绑定与单机单用户兜底，生产化必须改为 per-user principal 或 vended credentials。
- **GROUP 共享的信任模型（2026-12-27 已在活环境逐项验证）**：共享引擎里授权身份来自**线程级** `kyuubi.session.user`（`SparkOperation.withLocalProperties` 每条语句前设置、结束后清空；`AuthZUtils.getAuthzUgi` 读它），3 个并发客户端 54 条交替语句身份与脱敏均未串。跨用户**真正共享**的只有 SparkContext 级状态，已验证：admin `CACHE TABLE` 原表后 analyst 仍读掩码值、反向 analyst 缓存后 admin 仍读原值；admin 建的 `global_temp` 视图 analyst 只能读出脱敏值、hive 被拒；analyst 无权建 `global_temp` 视图；会话 temp view 与 `SET` 的 SQL conf 不跨用户。`kyuubi-automation` 服务账号同样路由到该引擎，SQL 被 Ranger 拒绝（认证通过 ≠ 有授权）。
- **引擎内代码执行面未封闭（2026-12-27 实测，高危）**：`RangerSparkExtension` 的授权只覆盖表/列/url/持久函数等资源；其规则文件 `scan_command_spec.json`、`function_command_spec.json` 对 `SYSTEM`（内置）与 `TEMP`（临时）函数标了 `skipTypes`，**不做 Ranger 检查**，而 Spark 3.5.10 没有禁用内置函数的配置（已核对源码）。结果：analyst 执行 `SELECT reflect('org.apache.spark.util.Utils','getPropertiesFromFile','/opt/kyuubi/conf/kyuubi-defaults.conf')` 成功并返回了 MinIO/Polaris root 凭据；`reflect('java.lang.System','getenv',...)` 可读引擎环境变量（当前容器 env 里没有凭据类变量）；`CREATE TEMPORARY FUNCTION hr AS 'org.apache.hadoop.hive.ql.udf.generic.GenericUDFReflect'` + `hr(...)` 同样成功（Hive 2.3.9 的 15 个 jar 在引擎 classpath 上）——只封内置 `reflect` 不够。同一机制下 `java.lang.System.exit` 推断可杀掉共享引擎（**未实测**，属破坏性操作）。
  - **已验证被拦住的面**：`TRANSFORM ... USING '<命令>'`（AuthZ 硬性禁止，admin 也被拒）；`ADD JAR`/`ADD FILE`（Ranger url 资源）；持久 `CREATE FUNCTION`（catalog 不支持）；`SET` 读取 `spark.sql.catalog.polaris.*` 凭据键（返回空结果）；`text.\`file://...\`` 本地文件直读（Ranger url 资源）；`information_schema`、`SHOW CREATE TABLE`、`DESCRIBE` 对无权限表。
  - **元数据泄漏**：`EXPLAIN` 对无权限表可用并返回列名（AuthZ 源码 `PrivilegesBuilder` 对 `ExplainCommand` 有意跳过子计划检查；不返回数据行）。
  - **注意 `parquet.\`s3://...\`` 直读失败的真实原因是容器内 `No FileSystem for scheme "s3"`**（环境碰巧挡住，不是策略）。真正的控制点是 Ranger 的 url 资源默认拒绝：**不要给非 admin 用户授予 url 资源权限**；可设 `spark.sql.runSQLOnFiles=false`（Spark 默认 `true`，该键已在 restrict list）整体关闭按路径直读。

## 5. 关键配置/代码入口

| 路径 | 作用 |
|------|------|
| `kyuubi/docker-compose.yml` | 当前唯一 Compose（基础层 + Ranger + Keycloak + Kyuubi）；所有服务追加在此 |
| `kyuubi/up.sh` | 基础层顺序启动/健康轮询（不是 Kyuubi Server 层） |
| `keycloak/up.sh` | Keycloak 层：secrets → PG `keycloak` 库/角色 → 只起 keycloak 服务 → setup → JWKS（Kyuubi 在运行则 exec 进去取，否则用同网络一次性 curl 容器）/token 冒烟 → StartedAt 断言；幂等，冷启动与热路径均 exit 0，不动其它层 |
| `keycloak/setup.py` | 仅标准库；幂等 ensure realm `lakehouse`、3 clients、audience mapper、users；每次把用户口令同步为 `.secrets.env` 值 |
| `keycloak/get-token.sh` + `get_token.py` | 本机 token helper：`get-token.sh <admin\|analyst\|hive>`（Direct Grant via `kyuubi-local-cli`，仅开发）或 `--client-credentials kyuubi-automation`；token 只出 stdout |
| `keycloak/.secrets.env` / `.keycloak.env` | 0600、Git 忽略的本机 secret 文件；**不打印/不提交其值** |
| `kyuubi-auth-keycloak/` | KeycloakBearerProvider 源码 + `build.sh`（容器内 JDK17 编译）+ `test.sh`（20 项离线自测）+ README |
| `keycloak-engine-group-mapping/` | Hadoop `GroupMappingServiceProvider` 插件 `KeycloakEngineGroupMapping`（static/keycloak/hybrid 三模式，fail-closed）+ `build.sh` + `test.sh`（79 项离线自测，日志到 `/mnt/STORE/lakehouse-evidence/keycloak-engine-group-mapping.log`）+ README。**已集成进运行栈**（static 模式，所有用户 → `spark`）；keycloak 模式需要给专用服务账号授 `realm-management` 的 `view-users`/`query-groups`，尚未启用 |
| `ranger/up.sh` | Ranger 层启动、setup、verify；不启动基础层 |
| `assets/ranger/ranger-setup.py` | 仅标准库；幂等 setup 5 条 `lh-*` + 默认策略 public 收紧 + 只读 verify |
| `assets/ranger/ranger-pdp-site.yaml` | PDP 配置（6500、header 认证、delegation、audit 关闭） |
| `assets/ranger/ranger-admin-install.properties` | 从 Ranger 镜像提取，仅改 `db_host=postgres`/`audit_store=none`/清空 Solr URL |
| `kyuubi-server/Dockerfile` | Spark 3.5.10 Java 17 + Kyuubi 1.13 发行包衍生镜像 |
| `kyuubi-server/up.sh` | 构建、启动 Kyuubi、Bearer 种子、verify、手工 healthcheck；不启动基础层/Ranger/Keycloak |
| `kyuubi-server/rest_sql.py` | stdlib-only Kyuubi REST 客户端（session→statement→event→rowset→close；多语句单 session；token redact；退出码 0/1/2/3；`--allow-anon` 仅负向测试） |
| `kyuubi-server/test_rest_sql.py` | rest_sql.py 单测（语句切分/token 解析/错误清洗/redaction/HTTP 桩） |
| `kyuubi-server/seed.sql` | 幂等种子（仅新建 analytics/finance 表；经 REST 执行） |
| `kyuubi-server/verify.sh` | 只读验收 KA 认证矩阵 + K1–K15（50 项）；REST + Bearer（无 beeline/10009）；K12a/K12d 断言 GROUP 级单引擎 |
| `assets/kyuubi/kyuubi-defaults.conf` | Kyuubi/Spark 配置（REST-only、CUSTOM Bearer、administrators、`share.level=GROUP` + `hadoop.security.group.mapping`、Polaris、AuthZ、资源与会话限制；session user sign 已启用 + 4 个 init SQL 键钉空 + ignore list 通配保护） |
| `assets/kyuubi/kyuubi-env.sh` | Kyuubi Server JVM 环境 |
| `assets/kyuubi/ranger-spark-security.xml` | Ranger PDP 客户端配置（挂到 `/opt/spark/conf/`） |
| `assets/polaris/init-polaris.sh` | Polaris catalog/角色初始化与验证 |
| `jars/` | 共享 JAR（含 `kyuubi-auth-keycloak-1.0.0.jar`、`keycloak-engine-group-mapping-1.0.0.jar`）；`.gitignore` 忽略 `jars/*`，不要提交 JAR |
| `/mnt/STORE/lakehouse-evidence/kyuubi-auth-lead-verify/lead-checks.sh` | lead 独立复核脚本（仓库外；91 项基线，含 GROUP 跨用户探测；见第 3.2 节） |

**JAR 版本陷阱**：Spark 3.5/Scala 2.12 使用 `jars/iceberg-spark-runtime-3.5_2.12-1.12.0.jar`、`jars/iceberg-aws-bundle-1.12.0.jar`、`jars/kyuubi-spark-authz-shaded_2.12-1.13.0.jar`、`jars/kyuubi-auth-keycloak-1.0.0.jar`、`jars/keycloak-engine-group-mapping-1.0.0.jar`。`jars/` 中还有旧的 Spark 4.1/Scala 2.13 原型 JAR（含 `-SNAPSHOT`）与 Lance/Curvine/AWS SDK 原型 JAR，不要混用进当前 Kyuubi/Spark 栈。

**仓库内未登记的其它文件**：`chatgpt.md`（一份外部架构评审意见，untracked，关注点为认证、授权链路、引擎生命周期、对象存储权限与多用户隔离——与本文件第 4/8 节高度重合，属参考资料，不是运行手册，去留由用户决定）。

## 6. 常见坑与排查

1. **容器名**：Kyuubi 容器完整名是 `lakehouse_kyuubi_kyuubi_1`（项目名 + 服务名，两个 `kyuubi`）；`lakehouse_kyuubi_ranger-pdp_1` 等同理。
2. **healthcheck 不自动跑**：`podman ps` 显示 `starting` 不一定代表服务不可用；用 `podman healthcheck run <容器>`，并优先以真实端点为准（Kyuubi REST 带 Bearer 的 `SELECT 1`——注意 `/ping` 也在认证 filter 后，匿名 401 属正常态；Keycloak realm discovery `/.well-known/openid-configuration`；Polaris `/q/health`；PDP `/health/ready`；Admin 认证 API 200）。
3. **Kyuubi 引擎**：进程类是 `org.apache.kyuubi.engine.spark.SparkSQLEngine`（不是 `SparkHiveEngine`）。GROUP 级共享下全栈只有 **1 个**引擎，work dir 为 `/opt/kyuubi/work/spark/`（组名，不是用户名），进程参数 `--proxy-user spark`；首个查询触发启动，所有用户复用，空闲 `PT10M` 后退出。重启/重建 Kyuubi 容器会杀掉其内引擎，但数据在 Polaris/MinIO 中。统计引擎进程时 grep 要用 `[S]parkSQLEngine` 这种写法，否则 `podman exec ... bash -c` 自身的命令行也会被匹配进去。
4. **认证排障**：401 = 缺 Authorization / 用了 Basic；403 = token 无效（签名/iss/aud/azp/typ/exp 不符）或管理员不足。先确认 Keycloak 在跑、token 未过期（重跑 `get-token.sh`）、用的是 access token（非 ID/refresh token、非 master realm token——master token 因 iss/azp 会被拒）。provider 错误消息不含 token 值。
5. **不要在 Keycloak UI 改本地用户口令**：`setup.py` 每次运行会把 admin/analyst/hive 口令 reset 为 `.secrets.env` 当前值；要换口令改 `.secrets.env` 再 `bash keycloak/up.sh`。
6. **session user sign 已开启，不要破坏它的 workaround**：4 个 init SQL 键必须保持为空（任何非空启动/会话 SQL 都会让引擎在语句上下文之外触发 AuthZ，报 `Invalid user identifier [null]` 起不来）；`kyuubi.session.conf.ignore.list` 里的 10 个 `.*` 通配项不能删，也不要挪到 restrict list（会让引擎拒绝所有会话）。`.*` 是 `SessionManager.validateKey` 的**前缀匹配**，用来对付尾随空格别名：它比较的是 trim 之前的键，而键随后会被 trim 并覆盖服务端值——2026-12-27 实测，未受保护的 `spark.sql.shuffle.partitions =8`（尾随空格）在拉起引擎的会话里让引擎启动参数变成了 `=8`（服务端配置是 4）。verify K12c 守护整条 workaround。重启 Kyuubi 容器后用 `bash kyuubi-server/up.sh` 验证；`podman restart` 后**不要只用 TCP 端口判就绪**（podman 端口转发先于后端就绪，会得到 `Connection reset by peer`），要等 `GET http://127.0.0.1:10099/api/v1/ping` 返回 401/200。
22. **`count(*)`/常量投影绕过表权限（既有缺口，2026-12-27 晚实测，未修复）**：analyst（只有 analytics 的 select）执行 `SELECT count(*) FROM finance.accounts` 返回 `2`，`SELECT 1 FROM finance.accounts LIMIT 3` 返回两行 `1`，`SELECT count(*) FROM finance.accounts WHERE owner = 'x'` 返回 0——而 `SELECT *`、`SELECT max(id)` 被正确拒绝；无任何策略的 `hive` 同样能 `count(*)` 出 `analytics.customers` 的行数；`count(*) FROM finance.no_such_table` 报 `TABLE_OR_VIEW_NOT_FOUND`，可据此探测无权限命名空间里的表是否存在。机制（源码）：Spark 优化器的 `ColumnPruning` 在不引用任何列的查询里于表扫描上方插入空 `Project`，Kyuubi AuthZ 的 `PrivilegesBuilder.buildQuery` 遇到“输出与输入无关的 Project”**直接不下探子树**（注释 “If plan is project and output don't have relation to input, can ignore”），这张表及其下的 `Filter` 都不产生权限对象，于是不进 Ranger。影响是元数据/盲推断（可对任意列做谓词计数），不返回原始值。已在签名关闭的旧配置下复现，与签名改动无关。修复前不要把“`SELECT *` 被拒”当作“表不可见”。
23. **restrict list 可被尾随空格别名绕过（既有缺口，2026-12-27 晚实测，未修复）**：与第 6 条同一机制，但现有 `kyuubi.session.conf.restrict.list` 全是精确匹配、没有 `.*`。实测拉起引擎的会话带 `spark.sql.runSQLOnFiles =true`（restrict list 里的键，`true` 是 Spark 默认值、未改变行为）后，该键出现在引擎启动参数上。按同样方式，`spark.sql.extensions `、`spark.driver.extraJavaOptions ` 等理论上都能被改写（未实测，会让共享引擎失去 AuthZ）。修复方向：给 restrict list 的安全相关条目补 `.*` 通配（并补 `spark.kyuubi.*` 写法），**由用户决定是否实施**。
24. **引擎 Thrift 端口不是认证面**：会话用户签名用的公钥随会话下发，引擎直连客户端自带一对密钥即可通过校验（2026-12-27 实测，见第 8 节）。不要把引擎端口发布出去，也不要把它当作已认证的入口；它当前只在 podman 网络内可达（宿主机不可达）。
7. **`SHOW DATABASES`/`USE` 异常**：先调用 PDP 验证 `database:<ns>` 的 `_any`；检查默认策略 62/66/67 是否有 public allow 项；当前 `ranger-setup.py` 会自动收紧并失败报错，不要用放宽 `lh-analyst-select` 来掩盖问题。
8. **Ranger 默认策略**：Admin 创建 Hive 服务会自动生成 9 条默认策略；3 条与 `lh-admin-*` 签名冲突（错误 3010），setup 只删除可识别的同签名自动默认策略并重试；其余 6 条保留并做 public 收紧。不要删除未知非 `lh-*` 策略。
9. **策略用户**：策略引用不存在用户会报 400；`createPrincipalsIfAbsent=true` 会由 Admin 自动创建。不要手工预建/删除用户。
10. **beeline 告警（历史）**：`[WARN] Failed to create directory: /nonexistent/.beeline` 属旧 Thrift/beeline 阶段的无害提示；该前端已随 REST-only 改造退役，仅作历史排障参考。
11. **内存**：容器限制 Kyuubi `3g`、Admin `2g`、PDP `1g`、Keycloak `1g`。GROUP 共享后 Kyuubi 容器单引擎约 **1.5–1.9 GB（48%–58%）**；旧的 USER 级三引擎同热时实测 2.9/3.2 GB（**90.6%**，比早期记录的 87% 更紧）。主机 `free` 可用内存 2026-12-27 实测约 4.4 GiB（早期记录为 2.4–2.6 GiB，随同机其它负载波动），不要随意再加重型服务；如需扩容，先评估 `spark.driver.memory`、TTL、Compose 限额并重新验证。
16. **引擎是 eager 启动的，且在 USER 级下第 4 个 principal 必 OOM（已三次受控复现）**：Kyuubi 1.13 的 `POST /sessions` 在 ~30ms 内就 `spark-submit`，随后 DELETE 会话也不会取消它。USER 级共享时 Server 512m + 4×768m 堆 > 3g，cgroup `memory.events` 的 `oom_kill` 立刻 +1，被杀的是随机一个引擎（见过 admin、analyst），其日志在 "Finished closing SessionHandle" 处戛然而止、无 Shutdown 记录；受害者正在执行的语句会报 `LaunchEngine ... Connection reset`。任何持 token 的 principal（含 `kyuubi-automation` 服务账号）都能触发。**这正是改为 GROUP 级的原因**；GROUP 下同一探测 `oom_kill` 保持 0、引擎仍为 1 个（lead F5）。排查时看 `podman exec lakehouse_kyuubi_kyuubi_1 cat /sys/fs/cgroup/memory.events`。
17. **`MASK_SHOW_FIRST_4` 会保留前 4 个字符**：见第 4 节；当前输出为 `alicxUxxxxxxxUxxx`/`bob@xxxxxxxUxxx`/`caroxUxxxxxxxUxxx`，不要写成“email 已完全保密”。历史 `MASK_HASH`（无盐 MD5）已于 2026-12-27 由用户要求替换。
18. **证据不要放 `/tmp`**：主机重启会清空（2026-12-27 已丢失一次全部历史证据）；各脚本默认已指向 `/mnt/STORE/lakehouse-evidence/`。容器内 `build.sh`/`test.sh` 里的 `/tmp/classes` 等是容器临时目录，与此无关、无需改。
19. **组映射 JAR 必须双挂载**：`/opt/kyuubi/jars/` 给 Server、`/opt/spark/jars/` 给 Engine（见第 2 节）；只挂 Server 那一份，引擎每条 SQL 都会在 Ranger `AccessRequest` 的 `UGI.getGroupNames` 处抛 `ClassNotFoundException`。插件的 `keycloak.engine.group.*` 配置只能经环境变量到达引擎。
20. **`keycloak/up.sh` 在冷启动下曾必败（已修）**：旧版末尾直接 `podman exec` 进 Kyuubi 容器验 JWKS，而文档顺序里 Kyuubi 层在它之后才启动。现已改为 Kyuubi 不在运行时用同网络一次性 curl 容器；若再看到 "can only create exec sessions on running containers"，说明跑的是旧脚本。
21. **`reflect`/`java_method`/临时函数不受 Ranger 管控**：见第 4 节“引擎内代码执行面”。评估或排查权限边界时，只测表/列/脱敏是不够的，必须把 `reflect`、`java_method`、`CREATE TEMPORARY FUNCTION`、`TRANSFORM`、`ADD JAR`、`` `datasource`.`path` `` 直读、`EXPLAIN` 一起测。当前 `verify.sh`（50 项）与 lead 脚本（91 项）**都没有覆盖**这几项；2026-12-27 的只读探测脚本输出在 `/mnt/STORE/lakehouse-evidence/enterprise-readiness-probe/`，探测本身未写成可复跑脚本。
12. **镜像/网络**：需要外网时代理 `http://127.0.0.1:7890`；镜像站 `docker.1ms.run`。本机 `curl` 访问本地服务要加 `--noproxy '*'`。**未经用户明确同意不要拉取新镜像/启动新服务**；当前镜像均已本地存在。
13. **共享 PostgreSQL**：只新增独立 `ranger` 库/`rangeradmin` 角色与 `keycloak` 库/角色；**不要触碰 `POLARIS` 库**。需要备份/清理/回滚数据库对象时先明确确认，不自动执行。
14. **旧原型**：根 `docker-compose.yml`、`minio/`、`postgres/`、`polaris/`、`spark/`、`curvine/`、`duckdb/`、`assets/spark/`、旧 Root 卷均保持不动；不要运行、覆盖、删除或把它们混入当前栈。
15. **token 卫生**：token 只经 0600 临时文件或环境变量传递（`rest_sql.py` 优先级 `--token-file > $KYUUBI_TOKEN_FILE > $KYUUBI_TOKEN > --token-stdin`）；不进命令行参数、日志与证据文件；`rest_sql.py`/`up.sh`/`verify.sh` 对输出做 token redact。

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
- 修改 shell/Python 后至少做 `bash -n` / `python3` 语法检查（不要在仓库内留下 `__pycache__`）；实际启动并运行 `bash kyuubi-server/up.sh` 与 `bash kyuubi-server/verify.sh`（基线 PASS=50）。涉及 provider 改动先 `bash kyuubi-auth-keycloak/build.sh` + `bash kyuubi-auth-keycloak/test.sh`（20 项基线）；涉及组映射插件先 `bash keycloak-engine-group-mapping/build.sh` + `bash keycloak-engine-group-mapping/test.sh`（79 项基线）；再重跑 Kyuubi 层。
- 涉及引擎共享/身份/脱敏的改动，除 verify.sh 外必须再跑 lead 脚本：`LEAD_PROBE_4TH_ENGINE=1 bash /mnt/STORE/lakehouse-evidence/kyuubi-auth-lead-verify/lead-checks.sh <标签>`（基线 91 PASS / 0 FAIL；K 段覆盖 GROUP 下的跨用户共享状态）。涉及 session user sign / ignore list / init SQL 的改动，还要重跑仓库外的 `/mnt/STORE/lakehouse-evidence/session-user-sign/cold-launch-probe.sh`（先 `podman restart` Kyuubi 容器让引擎冷启动；它用一个带全部走私键的会话拉起引擎并检查引擎启动参数）；`engine-direct-neg.sh`（同目录）是引擎侧签名校验的直连负向测试，仅在改动签名链路时按需运行。
- 涉及 Ranger 时再运行 `bash ranger/up.sh`，确认 `no-public-default-access` 且 `lh-*` 仍 5 条、总数仍 11；不要只改数据库不更新 `ranger-setup.py`。
- 涉及 Keycloak 时确认：`bash keycloak/up.sh` 重复运行幂等且 exit 0、Kyuubi 容器未被重启（StartedAt 断言）、`get-token.sh` 三用户 + automation client 均可取 token 且 claims（iss/aud/azp/typ）正确。已复跑（2026-12-27）：冷启动路径 exit 0 ×2、热路径 exit 0，Kyuubi StartedAt 前后一致。
- 涉及 Kyuubi 时确认：`up.sh` 退出 0、verify 通过；重复 `up.sh`、重启、删除重建 Kyuubi 容器（仅该容器）后数据/策略/授权仍正确；`SHOW`/`USE`/写拒绝/配置绕过均复测；认证负向（无 token/坏 token/Basic/篡改 token）均复测。已复跑（2026-12-27，GROUP 模式）：删除重建、幂等重跑、单容器重启后 verify 均 50 PASS；lead 91 PASS；`/admin/sessions` 会话列表为空。
- 任何否定用例（拒绝/禁止）必须验证真实失败与无敏感数据泄漏；不要把“没有输出”当通过。
- 结束时报告：改动文件、实际命令与退出码、通过/失败项、偏差、证据路径、未验证/遗留。不要报告未执行过的验证。

## 8. 已知限制与后续方向

- （历史）Kyuubi 曾为 `authentication=NONE` + Thrift/beeline（PASS=38 基线）；2026-12-26 被 Keycloak + REST-only（PASS=49 基线）取代；2026-12-27 引擎改为 GROUP 级共享（PASS=50 基线）。旧阶段验收记录保留于 docs/kyuubi-spark-deploy-plan.md 第 12 节，仅作历史。
- 认证已是 Keycloak Bearer，但整栈无 TLS（loopback HTTP only）；Keycloak 为 `start-dev` profile、`sslRequired=none`、bootstrap admin/控制台未额外加固、`keycloak` 库备份未做；local-cli Direct Grant 仅开发。生产需 HTTPS 反代 + 生产 profile + 移除 local-cli + 备份与控制台隔离。
- `kyuubi.session.user.sign` 已启用（2026-12-27 晚，见第 4 节）：引擎在每条语句的 AuthZ 中校验 Server 对会话用户的 ECDSA 签名。**它的边界**（引擎直连实测，容器内用原生 Thrift 客户端绕过 Server）：无签名字段、签名与用户名不符、只有公钥无签名、垃圾公钥都被拒（首条语句失败、无数据行）；但校验用的公钥随会话下发、引擎侧不钉住 Server 公钥，**能直连引擎 Thrift 端口并自带密钥对的客户端可以通过校验**并以任意用户身份执行 SQL（实测以 `admin` 身份读到原始 email、以 `analyst` 身份仍只得到脱敏值——Ranger 对“被声明的用户”照常生效）。所以签名不是引擎认证；引擎 Thrift 端口必须继续对不可信方不可达——当前仅 podman 网络内（宿主机不可达、未发布），可达方只有同容器进程与同一网络内的基础设施容器。上游设计目标是防止用户在引擎内跑 Scala/Python 脚本时篡改 `kyuubi.session.user`（KYUUBI #3839），在本栈里它是针对引擎内代码执行面（第 4 节 `reflect` 缺口）的纵深防御。密钥对是 Server 进程级的，Server 重启即换；公钥随会话下发，引擎不绑定某个 Server 进程。
- **`count(*)`/常量投影元数据泄漏、restrict list 尾随空格绕过**：两个既有缺口，见第 6 节第 22/23 条，均未修复、未进入 verify/lead 基线。
- Kyuubi 1.13 REST 官方标记 experimental；provider 仅 RS256；本地验签无 introspection/即时撤销（Keycloak 禁用用户至 token 过期仍有效）；`kyuubi-rest` 的 PKCE/Device flow 已配置但未端到端实测。
- Keycloak 组/角色不映射 Ranger 权限（策略仍按用户名授予）；Ranger PDP header 信任边界未变。`KeycloakEngineGroupMapping` 只影响引擎分组，**不**把 Keycloak 组翻译成 Ranger 权限。
- GROUP 共享下跨用户共享面只验证了 `CACHE TABLE`、`global_temp` 视图、会话 temp view、SQL conf 与并发身份；accumulator/broadcast、大结果集、长稳 soak 未验证。未现场等满 10 分钟验证引擎空闲退出。
- 6 条 Admin 默认策略仍保留（三条 public 项已收紧）；完整最小权限清理未做。
- 行过滤、其他列/表脱敏、组/角色策略、多 catalog 策略未配置/未验证；当前仅 analyst 的 `analytics.customers.email` 为 `MASK_SHOW_FIRST_4`（保留前 4 字符、其余掩码；2026-12-27 由 `MASK_HASH` 改），前 4 字符仍可见，不是强保密；是否再换 `MASK_NULL`/`MASK_REDACTED` 待用户决定；Ranger 审计关闭。
- 数据面单一信任域：所有用户共用 Polaris `root` principal 与 MinIO root 凭据，Ranger AuthZ 是唯一权限执行点（见第 4 节）；生产化必须改为 per-user principal 或 vended credentials。
- 未在全新空 PostgreSQL/新 Ranger 服务上从零重跑；3010 与默认策略 public 收紧已在活环境验证且幂等。
- Kyuubi Server 1.13 实际运行在 Java 17；其引擎包按 Spark 3.5.9 构建、运行于 Spark 3.5.10，当前全部用例通过，但未做长期 soak。
- 当前栈的全部改动（Keycloak、REST-only、Masking、GROUP 共享、证据迁移、冷启动修复）已于 2026-12-27 **提交入库**：单个提交，在分支 `feat/keycloak-rest-group-sharing` 上（从 `314520d` 分出；`314520d` 及更早是 NONE+Thrift 阶段）；仓库没有 remote，未 push。是否已并入 `master` 以 `git branch --merged master` 为准。**仍不在 Git 里的**：`chatgpt.md`（untracked，`git clean -fd` 会删）与被忽略的 `jars/*.jar`、`keycloak/.secrets.env`、`keycloak/.keycloak.env`（`git clean -fdx` 会删：JAR 需重新 `build.sh`；两个 secret 文件删掉后 `keycloak/up.sh` 会生成新口令，旧 token 与旧口令全部失效）——清理工作区前先确认。`up.sh` 日志同时记录 HEAD 与工作区指纹，二者对应同一干净状态时 HEAD 才代表运行代码。
- **引擎内代码执行面（高危，未修复）**：见第 0/4 节。待实施的修复方向（**均未实施、未验证**）：① 自写一个小 Spark extension（容器内 JDK17 构建，挂进 `/opt/spark/jars`），用 check rule 拒绝 `reflect`/`java_method`/`CallMethodViaReflection` 与任何 `CreateFunctionCommand`；② 或把去掉 `TEMP`/`SYSTEM` skip 的 `scan_command_spec.json`/`function_command_spec.json` 放到 classpath 前面，交给 Ranger 策略管控；③ `spark.sql.runSQLOnFiles=false`。任一方案落地后都要重建 Kyuubi 容器，并把上述探测并入 verify/lead 基线。本条及第 0/4/6 节的缺口记录晚于提交 `9921cf6`，尚未提交。2026-12-27 的 `MASK_HASH` → `MASK_SHOW_FIRST_4` 策略、脚本与文档改动，以及同日晚的会话用户签名启用（`assets/kyuubi/kyuubi-defaults.conf`、`kyuubi-server/verify.sh` K12c、仓库外 lead 脚本 J7、文档）同样尚未提交。
- **面向“企业级 agent 经 Kyuubi 做数据分析”的其它差距（2026-12-27 评估，均为现状描述）**：agent 必须以**最终用户的身份**提交 SQL（用户 token 透传/委派），不能用服务账号代跑——`kyuubi-automation` 被 Ranger 默认拒绝是正确行为，不要给它授权；`kyuubi-rest` 的 Authorization Code + PKCE 已配置但未端到端验证。Ranger 策略按用户名逐一授予，Keycloak 组/角色不进 Ranger（`KeycloakEngineGroupMapping` 支持返回多组、首个为主组，理论上可返回 `spark` + 真实组，**未实测**）。行级过滤（AuthZ 1.13 源码有 `RuleApplyRowFilter`）未配置未验证。全链路无 TLS、Ranger 审计关闭、本地验签无撤销、`keycloak` 库无备份、Kyuubi 1.13 REST 为 experimental。资源上所有用户共用 `local[2]`/768m 的单引擎，没有按用户的 CPU/内存配额，也没有语句超时与结果行数上限配置——一个用户的失控查询会影响全部用户；Ranger 管不到 agent 自身的缓存/对话记忆/日志，那部分必须在 agent 层按用户隔离。
- 后续可做：**封堵 `reflect`/临时函数（见上条）**、TLS 反代与 Keycloak 生产化（备份/控制台/短 TTL/introspection）、浏览器与设备流端到端演练、**修复 `count(*)`/常量投影绕过表权限**（可用自写 Spark extension 的 check rule 在被 ColumnPruning 挖空的扫描上强制做表级 select 检查，或升级 AuthZ 前先核对上游是否已修）、**给 restrict list 补 `.*` 通配并补 `spark.kyuubi.*` 写法**（第 6 节第 23 条）、按需清理默认策略、行过滤与更多列脱敏、评估 `MASK_SHOW_FIRST_4` 前 4 字符的可见性并在需要时改用 `MASK_NULL`/`MASK_REDACTED`、按组/角色授权、per-user Polaris principal、引擎池或按租户资源隔离、如确需审计再引入受支持目的地。

## 9. 当前相关证据位置（非仓库）

证据根目录：**`/mnt/STORE/lakehouse-evidence/`**（2026-12-27 起）。此前在 `/tmp` 下的全部证据（Keycloak 改造 49 PASS、Masking 变更、lead 27/28 项复核、provider/rest_sql 单测、skill 备份、策略快照等）已随当日 00:47 的主机关机**全部丢失**，下文不再列出；相关结论仅保留在 docs 各文件的历史记录中，无法再复核。

- `kyuubi-spark-deploy/`：`kyuubi-server/up.sh` 的 build/up/seed/verify 日志（`verify.log` 当前 PASS=50）、`recreate-after-evid-move.log`。
- `keycloak-deploy/`：`keycloak/up.sh` 的 PG/setup/JWKS/token 证据；`cold-start-run1.log`、`cold-start-run2.log`（Kyuubi 不存在时 exit 0）、`hot-rerun.log`（StartedAt 不变）。
- `kyuubi-auth-lead-verify/`：lead 脚本 `lead-checks.sh` 与各次运行目录（`<时间戳>-<标签>/` 保存每条探测的 REST 输出/错误、PDP 响应、Ranger 审计、监听端口、引擎 proxy-user）。关键日志：`lead-checks-baseline-3engine.log`（USER 级 3 引擎 **71 PASS**，`oom_kill=0`）、`lead-checks-oom-probe.log`（USER 级第 4 principal，`oom_kill` 0→1 的受控复现）、`lead-checks-group-mode-final.log`（GROUP 级 **91 PASS**，含跨用户探测，`oom_kill` 0→0）。
- `group-mapping-integration/`：`rollback/`（改动前 Compose、defaults.conf、up.sh、verify.sh 快照）、`compose-config.yaml`、`selftest-console.log`（插件 79 PASS）、`up-group-first.log`（首个 GROUP 启动 PASS=50）、`regress-*.log`（幂等/重启/Keycloak 热路径/Ranger 回归）。
- `keycloak-engine-group-mapping.log`：`keycloak-engine-group-mapping/test.sh` 的完整自测日志。
- `enterprise-readiness-probe/`：2026-12-27 架构评估的只读探测输出（`probe-2026*.log`，共 5 轮）：直接路径读取、`reflect`/`java_method`、临时函数、`TRANSFORM`、`ADD JAR`/`ADD FILE`、`EXPLAIN`、`SET` 回显。含凭据的输出只记录“值是否存在”的标记，不含凭据值。
- `session-user-sign/`（2026-12-27 晚）：会话用户签名启用的证据与工具。`rollback/`（改动前的 `kyuubi-defaults.conf`、`verify.sh`、lead 脚本快照 + SHA256SUMS）；`up-sign-enabled.log`（首次部署，verify 50 PASS）；`cold-launch-probe.sh` + `cold-launch-probe.log` + `cold-launch/`（带 16 个走私键的会话冷启动拉起引擎：受保护的 14 个全被忽略、引擎启动参数只含 `sign.enabled=true` 与空 init 键；同一次运行里的两个机制对照键证实了尾随空格覆盖机制与 restrict list 绕过）；`engine-direct-neg.sh` + `DirectSignProbe.java` + `engine-direct/engine-direct.log`（容器内原生 Thrift 客户端直连引擎：无签名/签名不符/垃圾公钥被拒；自带密钥对可通过——设计限制）；`count-star-probe/`（`count(*)` 泄漏的刻画输出与 README，含旧配置复现记录）；`final-restart-up*.log`、`lead-checks-sign-enabled*.log`（最终态 verify 50 / lead 91）；`cold-launch-probe-attempt1-notready.log`（首次探针因 TCP 误判就绪而未执行，保留备查）。

> 维护本文件时：只写当前已验证事实；发现与文档/运行态不一致先核实再更新。不要把本文件的本地开发凭据、示例或旧原型说明用于生产。
