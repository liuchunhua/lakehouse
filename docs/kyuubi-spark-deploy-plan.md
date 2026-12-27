# Kyuubi 1.13.0 + Spark 3.5.10 接入方案（Ranger 2.9.0 + Polaris + Iceberg 1.12.0）

> ⚠️ **当前状态注记（2026-12-26，Keycloak + REST-only 改造）**：本文档描述的 `authentication=NONE` + Thrift 10009/beeline 阶段**已被取代**。当前 Kyuubi 为 **REST-only（仅 `127.0.0.1:10099`；10009 已从 Compose 移除）+ Keycloak Bearer 认证**（`authentication=CUSTOM` + `com.lakehouse.kyuubi.auth.KeycloakBearerProvider`，Basic 不可用；`kyuubi.server.administrators=admin`；`kyuubi.session.user.sign.enabled` 曾因 Kyuubi 1.13 引擎启动缺陷禁用，2026-12-27 晚已以纯配置 workaround 启用并验证，见 keycloak-kyuubi-rest-plan.md 10.7）。新增 Keycloak 26.8.4 层（realm `lakehouse`，复用 PostgreSQL 独立 `keycloak` 库）。**当前架构、运行手册与验收以 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md) 和根目录 `AGENTS.md` 为准**；本文中所有 NONE/Thrift/beeline/10009 的配置片段与第 12 节执行结果（verify 38 PASS 基线、lead 67 PASS 等）均为**该历史阶段的真实记录，保留不改写**，不要再照其操作。改造后当前基线：`bash kyuubi-server/up.sh` exit 0、`verify.sh` **PASS=49/FAIL=0**（2026-12-27 列脱敏后复跑：`/tmp/kyuubi-mask-verify/verify-mask.log`；2026-12-26 原基线：`/tmp/kyuubi-spark-deploy/verify.log`；Keycloak/Kyuubi 单容器重启后复跑仍 49 PASS）、lead 独立复核初始 27 项（`/tmp/kyuubi-auth-lead-verify/lead-checks2.log`）、重启后最终 28 项 PASS（`lead-checks-final.log`，含 `openSessionCount=0`）。
>
> **2026-12-27 更新（列脱敏）**：analyst 的 `analytics.customers.email` 已由显式 deny 改为 Masking 策略 `lh-analyst-mask-email`，旧 `lh-analyst-deny-email` 已退役；策略总数仍 11（5 条 `lh-*`）。
>
> **2026-12-27 再次更新（`MASK_HASH` → `MASK_SHOW_FIRST_4`）**：按用户要求，mask 类型已改为 `MASK_SHOW_FIRST_4`；`SELECT *`/`SELECT email` 保留前 4 个字符、其余按 `x`/`X`/`n`/`U` 掩码（种子值输出 `alicxUxxxxxxxUxxx`、`bob@xxxxxxxUxxx`、`caroxUxxxxxxxUxxx`），已不是 MD5。`ranger-setup.py`、`verify.sh` 与本文当前策略、K7/K13 期望已同步。详见 [ranger-deploy-plan.md](./ranger-deploy-plan.md) 14.7。
>
> **2026-12-27 更新（引擎 GROUP 级共享 + 证据迁移）**：本文所有"每用户一个 Spark 引擎 / USER 级共享 / per-user work dir / 引擎按 token 主体启动"的描述**已被取代**。当前 `kyuubi.engine.share.level=GROUP`，所有用户经 `KeycloakEngineGroupMapping` 映射到组 `spark`，全栈只有 1 个共享引擎（`--proxy-user spark`，work dir `/opt/kyuubi/work/spark/`）；原因是 USER 级下第 4 个 principal 必 OOM（已三次受控复现）。`verify.sh` 基线由 49 变为 **50**（K12a/K12d 改为 GROUP 断言），lead 独立复核 **91 PASS**。另外：上文引用的 `/tmp/...` 证据已随当日主机关机**全部丢失**，证据根目录现为 `/mnt/STORE/lakehouse-evidence/`。当前事实以 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md) 第 10.5 节与 `AGENTS.md` 为准。
>
> 状态：已执行并通过验收（2026-12-26）｜ 执行结果、偏差与遗留见第 12 节
>
> 范围：在现有 `lakehouse_kyuubi` Compose 项目与网络内新增 **1 个** Kyuubi Server 容器（内含按用户拉起的本地 Spark 引擎），通过 Kyuubi Spark AuthZ 插件接入已部署的 Ranger PDP 2.9.0，通过 Polaris REST / MinIO 读写 Iceberg 1.12.0 表。
>
> 前置条件：基础层（MinIO、PostgreSQL、Polaris）与 Ranger 2.9.0（Admin、PDP）已运行；见 [基础层方案](./minio-polaris-deploy-plan.md) 与 [Ranger 方案](./ranger-deploy-plan.md)。
>
> **本地开发边界**：Kyuubi 使用 `authentication=NONE`（任意用户名可连接，仅本机使用），Ranger PDP 使用受信任的 `X-Forwarded-User` 头；二者都不构成生产身份认证。端口只绑定 `127.0.0.1`。生产化需另立变更引入 LDAP/Kerberos/JDBC 认证与 TLS。

## 1. 目标与边界

### 1.1 本阶段交付

1. 新增本地镜像 `localhost/kyuubi-spark:1.13.0`：以 **Spark 3.5.10（Scala 2.12 / Java 17）** 为运行时基础，叠加 **Kyuubi 1.13.0** 发行包；不拉取新镜像。
2. 在现有 Compose 文件追加 `kyuubi` 服务：Kyuubi Thrift `127.0.0.1:10009`、REST `127.0.0.1:10099`，容器内存上限 `3g`；不新增数据卷，不新增数据库。
3. 通过 Kyuubi 执行真实 Spark SQL，验证：
   - Iceberg 1.12.0 + Polaris REST Catalog + MinIO 的 DDL/DML/SELECT；
   - Kyuubi Spark AuthZ 插件（Ranger PDP 远程模式）对 `admin`、`analyst`、无策略用户的表/列级授权；
   - `USE` / `SHOW` 的 `_any` 请求行为；
   - 发现并修复 Ranger Admin 默认策略中 `public` 允许项导致的 `_any`/namespace 可见性缺口；
   - 会话配置绕过（`spark.sql.optimizer.excludedRules` 等）被阻止；
   - Kyuubi 重启、重复启动与引擎复用。
4. 提供可重复执行且幂等的 `kyuubi-server/up.sh`、种子数据与验证脚本，并记录实际证据。
5. 更新本文档状态、执行结果、偏差与遗留。

### 1.2 不在本阶段范围

- 生产身份认证（LDAP/Kerberos/JDBC）、TLS、Ranger 授权审计（当前仍关闭）。
- 行级过滤、列脱敏、组/角色策略、多 catalog 策略维度（当前仅 `lakehouse_catalog` 单 catalog）。
- 多节点 Kyuubi HA、外部 ZooKeeper、Kubernetes/YARN 部署、Spark 引擎独立容器。
- 修改 Ranger 服务类型/既有策略，或修改基础层/Ranger Compose 服务。
- 删除 `POLARIS`、`ranger`、旧卷或旧原型文件；Git 提交。

## 2. 已核实事实

### 2.1 镜像与运行时

| 项目 | 事实 |
|------|------|
| Spark 镜像 | `docker.1ms.run/apache/spark:3.5.10-scala2.12-java17-ubuntu`（本地已有）；`/opt/spark`，Java 17.0.21.1，Scala 2.12.18，252 个 JAR；`SPARK_HOME=/opt/spark` |
| Kyuubi 镜像 | `docker.1ms.run/apache/kyuubi:1.13.0`（本地已有）；`/opt/kyuubi` 约 305 MB，**没有 `/opt/spark`、没有 `spark-submit`**；自带 Java 8；含 Spark SQL 引擎 JAR（`externals/engines/spark`）和 PostgreSQL JDBC 驱动 |
| Kyuubi 发版信息 | `RELEASE`：Kyuubi 1.13.0，构建于 Java 21.0.13.1 / Scala 2.12 / Spark 3.5.9；引擎 JAR 与 Spark 3.5.10 属同一 3.5.x 二进制兼容线，需实测 |
| 现有 JAR | `jars/iceberg-spark-runtime-3.5_2.12-1.12.0.jar`、`jars/iceberg-aws-bundle-1.12.0.jar`、`jars/kyuubi-spark-authz-shaded_2.12-1.13.0.jar`（5.5 MB，含 `RangerRemoteAuthorizer`，不含 embedded authorizer） |
| 当前容器 | 5 个：MinIO、PostgreSQL、Polaris、Ranger Admin、Ranger PDP；均 healthy |
| 主机内存 | 约 13.8 GiB，无 swap；执行前可用约 4.7 GiB。Kyuubi 容器必须设内存上限并控制引擎数 |

### 2.2 Kyuubi / Ranger AuthZ 关键事实

- Kyuubi 1.13 的 Spark AuthZ 插件默认使用 **Ranger PDP 远程模式**（`RangerRemoteAuthorizer`）；不再使用旧版 `spark.authorization.impl=...` / `RangerSparkAuthorization` 配置。
- `ranger-spark-security.xml` 必须放在 `$SPARK_CONF_DIR`（本方案固定为 `/opt/spark/conf`）或引擎工作目录；仅通过 `spark.jars` 提供配置不生效。Spark 启动命令实测为 `-cp /opt/spark/conf:/opt/spark/jars/*`，因此把 XML 挂载到 `/opt/spark/conf/` 最可靠。
- Ranger 中服务 `lakehouse_spark` 已存在，类型 **`hive`**（Hadoop SQL），不在 `type=spark`；Kyuubi 插件内部 `SERVICE_TYPE="spark"` 仅决定配置前缀，实际服务类型由 PDP 的 `ranger.authz.service.lakehouse_spark.servicetype=hive` 映射。
- PDP 已完成配置：header 认证（`X-Forwarded-User`）、允许调用方 `spark` 代会话用户请求、审计关闭（`ranger.authz.audit.is.enabled=false`）、策略轮询 5s。
- 现有策略（服务下共 11 条）：5 条 `lh-*`（`lh-admin-data`、`lh-admin-udf`、`lh-admin-url`、`lh-analyst-select`、`lh-analyst-mask-email`）+ 6 条 Admin 自动默认策略。`analyst` 用户已被 Admin 自动创建（id=16）；`hive` 用户在 Admin 存在但无策略。
- **Admin 默认策略 public 缺口（本阶段发现并已收紧）**：默认策略 `all - database`、`default database tables columns`、`Information_schema database tables columns` 原含 `groups=["public"]` 允许项。由于 `_any` 命中任一 allow 即放行，任何用户对任意 `database` 的 `_any`（`USE`/`SHOW`）都会通过，导致 `SHOW DATABASES` 列出全部 namespace、`USE finance` 成功。lead 通过 PDP 直调定位后，由 `ranger-setup.py` 将这三条默认策略的 public allow 项改为 admin-only（保留策略/资源/其余项，不改 `lh-*`）；策略总数仍 11。加固后 analyst 对 `database:analytics` 的 `_any`=ALLOW、`database:finance`=DENY；hive 两者均 DENY。
- **动作映射**：Ranger Hive 服务定义没有 `use` 访问类型；Kyuubi 插件把内部 `USE` 映射为 Ranger 的 `_any` 访问标记（`SparkRangerAdminPlugin.permissionOf`），用于 `SHOW`/`USE` 等元数据操作。`_any` 匹配资源上任意 allow 项（包括 `select` 策略和原 public 项）；`SHOW DATABASES` 由插件的 `FilteredShowNamespaceExec` 逐 namespace 发起 `_any` 并按结果过滤。public 项收紧后，analyst 仅看到 `analytics`；`USE finance`/`SHOW TABLES IN finance` 被拒；`USE analytics`/`SHOW TABLES` 正常。
- 插件不支持策略中的 catalog 层级；`database` 资源来自表的 namespace（如 `analytics`），catalog 名不作为 Ranger 资源。当前单 catalog 可接受；未来多 catalog 同名 namespace 存在歧义。
- 插件会在 Spark 计划层检查表/列/动作；Kyuubi 的 `kyuubi.session.conf.restrict.list` 与服务端默认配置用于阻止用户自带 Spark 配置绕过。`RangerSparkExtension` 自身也保护 `spark.sql.extensions`、`spark.sql.optimizer.excludedRules` 等设置。

### 2.3 隔离原型（2026-12-26，已完成，临时资源已清理）

在 `/tmp/kyuubi-spark-probe/` 做了不接 Polaris/Ranger 的最小验证：

- 以 Spark 镜像为基、`COPY --from=docker.1ms.run/apache/kyuubi:1.13.0 /opt/kyuubi /opt/kyuubi`，`chown spark:spark`，以 `spark` 用户运行 `bin/kyuubi run`；镜像 1.48 GB。
- Kyuubi Server 在 **Java 17** 下启动成功，约 **4 秒**监听 10009；`kyuubi-beeline -n admin -e "SELECT 1"` **11 秒**完成（含按用户拉起 Spark 引擎）。
- 运行时：Kyuubi Server RSS 约 335 MB，Spark 引擎（`-Xmx768m`）RSS 约 528 MB；工作目录按用户创建（`/opt/kyuubi/work/admin`）。
- Kyuubi 使用内嵌 ZooKeeper 做引擎发现，运行在 Server JVM 内；最终只发布 10009/10099，不发布 2181。
- 结论：**“Spark 基础镜像 + Kyuubi 发行包”的 Java 17 单容器方案可行**，作为正式实现基础。

## 3. 关键决策

| # | 决策点 | 采用方案 | 理由 |
|---|--------|----------|------|
| D1 | 运行时镜像 | 自建 `localhost/kyuubi-spark:1.13.0`：Spark 3.5.10 Java 17 镜像 + Kyuubi 1.13 发行包 | 官方 Kyuubi 镜像仅是 JDK 8 网关，无 Spark；两容器方案仍需 Kyuubi 内执行 `spark-submit`。单镜像单容器最直接，且 Kyuubi Server 与本地 Spark 引擎共享同一内存限额 |
| D2 | Java | Kyuubi Server 与 Spark 引擎统一 Java 17 | 隔离原型已验证 Kyuubi 1.13 Server 可在 Java 17 启动并拉起 Spark 3.5.10；避免双 JDK 与 `JAVA_HOME` 切换 |
| D3 | 引擎形态 | Kyuubi 通过 `$SPARK_HOME/bin/spark-submit` 以 `spark.master=local[2]`、`deployMode=client` 按用户拉起 Spark 引擎；`kyuubi.engine.share.level=USER` | 本地开发无 YARN/K8s；`USER` 级共享模拟多租户与按用户隔离，且复用引擎减少启动开销 |
| D4 | 内存 | 容器 `mem_limit: 3g`；Kyuubi Server `-Xmx512m`；Spark driver `768m`；`spark.ui.enabled=false`；引擎空闲 `PT10M` | 主机可用内存约 4.7 GiB；单 Server + 双用户引擎仍在 3g 内，空闲后自动释放。若实测紧张，优先将引擎降为 512m 或改 `CONNECTION` 共享级 |
| D5 | Spark 接入 Polaris | 沿用基础层已验证配置（REST catalog、`lakehouse_catalog`、静态 S3 凭据、path-style、region `us-west-2`）；默认 catalog `polaris` | 已有 Spark 3.5.10 + Iceberg 1.12.0 + Polaris + MinIO 成功记录；不引入 STS |
| D6 | Ranger 接入 | 复用现有 `lakehouse_spark` Hive 服务与 5 条 `lh-*` 策略；`ranger-spark-security.xml` 指向 `http://ranger-pdp:6500`，header `spark`，`authorize.in.single.call=true`。实测发现默认策略 public 项导致 `_any` 越权后，做最小收紧：三条默认策略的 public allow 项改为 admin-only，保留策略/资源/其余项，不删除策略、不改 `lh-*` | Ranger 侧基础策略已验收；真实 SQL 授权暴露了 Admin 默认策略的 public 缺口，需修复才能让 `SHOW`/`USE` 与表级最小权限一致。收紧由 `ranger-setup.py` 幂等执行并回读校验 |
| D7 | 认证 | Kyuubi `authentication=NONE`；localhost 暴露；用户由 JDBC 连接用户名声明 | 保持本阶段聚焦授权链路；Kyuubi 1.13 的 JDBC/LDAP 认证与生产 TLS 留待后续。**明确不用于生产** |
| D8 | 配置防绕过 | 设置 `kyuubi.session.conf.ignore.list`（资源项）与 `restrict.list`（安全敏感项）；另做实际 `SET` 绕过测试 | AuthZ 只有在用户不能关闭插件或注入驱动类路径时才有意义 |
| D9 | 数据 | 在现有 `lakehouse_catalog` 中新增 `analytics`、`finance` 两个 namespace 与 3 张表；种子脚本只用 `IF NOT EXISTS` / `INSERT OVERWRITE` 操作这些新表 | 新增数据用于验证；不删除、不覆盖既有 namespace/表；不备份（仅新增对象，无破坏性变更） |
| D10 | Compose/编排 | 只向 `kyuubi/docker-compose.yml` 追加 `kyuubi` 服务；新增 `kyuubi-server/` 目录承载 Dockerfile、up.sh、seed.sql、verify.sh；不写跨服务 `depends_on` | 沿用本机“手工 healthcheck + 显式编排”的既有约定，避免影响基础层/Ranger |
| D11 | 镜像构建 | `kyuubi-server/up.sh` 用 `podman build --pull=never` 构建；Compose 只引用本地镜像 | 不拉取新镜像；避免 podman-compose 的 build 行为差异 |

## 4. 目标架构

```
主机 beeline / JDBC
      │  jdbc:kyuubi://127.0.0.1:10009  (Thrift；REST 10099)
      ▼
┌──────────────────────────── lakehouse_kyuubi_kyuubi_1 (localhost/kyuubi-spark:1.13.0, 3g) ────────────────────────────┐
│ Kyuubi Server (Java 17, -Xmx512m, 用户 admin/analyst/hive 的 USER 级会话与引擎管理；内嵌 ZK 仅容器内)                 │
│      │ 按用户 spark-submit local[2]                                                                                   │
│      ├── Spark Engine @ user=admin   (-Xmx768m) ──┐                                                                   │
│      └── Spark Engine @ user=analyst (-Xmx768m) ──┤  Spark 3.5.10 + Iceberg 1.12.0 + Kyuubi Spark AuthZ 1.13.0       │
│                                                    │                                                                  │
└────────────────────────────────────────────────────┼──────────────────────────────────────────────────────────────────┘
                                                     │
                ┌────────────────────────────────────┼─────────────────────────────┐
                ▼                                    ▼                             ▼
     Polaris REST :8181                    Ranger PDP :6500                  MinIO :9000
     catalog/namespaces/tables            远程授权决策（调用方 spark）        S3 数据文件
     PostgreSQL :5432                     │ 策略轮询 :6080
                                          ▼
                                     Ranger Admin :6080
```

- 每个会话用户对应一个 Kyuubi 引擎（`USER` 级共享）；同一用户重连复用引擎；引擎 10 分钟空闲后自动退出。
- 引擎向 Ranger PDP 发授权请求，PDP 拉取 Admin 策略并返回 allow/deny；Ranger 审计保持关闭。
- 引擎使用 Polaris catalog 的静态凭据与 MinIO 静态凭据；Ranger 是用户级授权的执行点。Kyuubi 1.13 插件无 embedded 模式，始终走 PDP。

## 5. 服务、端口与资源

| 项目 | 值 |
|------|----|
| Compose 服务 | `kyuubi`（容器 `lakehouse_kyuubi_kyuubi_1`，hostname `kyuubi`） |
| 镜像 | `localhost/kyuubi-spark:1.13.0`（Dockerfile 构建） |
| 端口 | `127.0.0.1:10009->10009`（Thrift binary）、`127.0.0.1:10099->10099`（REST/Web UI） |
| 内存上限 | `3g`；Kyuubi `-Xmx512m`，Engine `-Xmx768m` |
| 新增卷 | 无（仅只读 bind mount 配置/JAR/seed SQL） |
| 外部依赖 | `minio`、`postgres`、`polaris`、`ranger-admin`、`ranger-pdp`（仅验证/前置检查，不改动） |
| 嵌入服务 | Kyuubi 内嵌 ZooKeeper（端口 2181 仅在容器网络内部，不发布） |
| 数据变更 | 在 `lakehouse_catalog` 新增 namespace/表（见第 7 节） |

## 6. 关键配置

### 6.1 `kyuubi-server/Dockerfile`

```dockerfile
FROM docker.1ms.run/apache/spark:3.5.10-scala2.12-java17-ubuntu
COPY --from=docker.1ms.run/apache/kyuubi:1.13.0 /opt/kyuubi /opt/kyuubi
USER root
RUN mkdir -p /home/kyuubi && chown -R spark:spark /opt/kyuubi /home/kyuubi
USER spark
ENV HOME=/home/kyuubi \
    KYUUBI_HOME=/opt/kyuubi \
    KYUUBI_CONF_DIR=/opt/kyuubi/conf \
    KYUUBI_LOG_DIR=/opt/kyuubi/logs \
    KYUUBI_PID_DIR=/opt/kyuubi/pid \
    KYUUBI_WORK_DIR_ROOT=/opt/kyuubi/work \
    SPARK_HOME=/opt/spark \
    JAVA_HOME=/opt/java/openjdk
WORKDIR /opt/kyuubi
ENTRYPOINT ["/opt/kyuubi/bin/kyuubi", "run"]
```

说明：不复制 Kyuubi 镜像的 JDK 8；Spark/JDK 17 全部来自 Spark 镜像。`chown` 仅作用于 Kyuubi 发行目录（约 305 MB）。

### 6.2 Compose 追加（`kyuubi/docker-compose.yml`）

```yaml
#
# Kyuubi 1.13.0 + Spark 3.5.10 layer (docs/kyuubi-spark-deploy-plan.md)
# Single derived image; Kyuubi launches per-user local Spark engines.
# No new volumes, no cross-service depends_on; orchestrated by kyuubi-server/up.sh.
#
  kyuubi:
    image: localhost/kyuubi-spark:1.13.0
    hostname: kyuubi
    ports:
      - "127.0.0.1:10009:10009"
      - "127.0.0.1:10099:10099"
    environment:
      HOME: /home/kyuubi
      KYUUBI_HOME: /opt/kyuubi
      KYUUBI_CONF_DIR: /opt/kyuubi/conf
      KYUUBI_LOG_DIR: /opt/kyuubi/logs
      KYUUBI_PID_DIR: /opt/kyuubi/pid
      KYUUBI_WORK_DIR_ROOT: /opt/kyuubi/work
      SPARK_HOME: /opt/spark
      JAVA_HOME: /opt/java/openjdk
      AWS_REGION: us-west-2
    volumes:
      - ../assets/kyuubi/kyuubi-defaults.conf:/opt/kyuubi/conf/kyuubi-defaults.conf:ro
      - ../assets/kyuubi/kyuubi-env.sh:/opt/kyuubi/conf/kyuubi-env.sh:ro
      - ../assets/kyuubi/ranger-spark-security.xml:/opt/spark/conf/ranger-spark-security.xml:ro
      - ../jars/iceberg-spark-runtime-3.5_2.12-1.12.0.jar:/opt/spark/jars/iceberg-spark-runtime-3.5_2.12-1.12.0.jar:ro
      - ../jars/iceberg-aws-bundle-1.12.0.jar:/opt/spark/jars/iceberg-aws-bundle-1.12.0.jar:ro
      - ../jars/kyuubi-spark-authz-shaded_2.12-1.13.0.jar:/opt/spark/jars/kyuubi-spark-authz-shaded_2.12-1.13.0.jar:ro
      - ../kyuubi-server/seed.sql:/opt/kyuubi/seed.sql:ro
    mem_limit: 3g
    healthcheck:
      test: ["CMD-SHELL", "bash -c 'exec 3<>/dev/tcp/127.0.0.1/10009'"]
      interval: 10s
      timeout: 5s
      retries: 30
      start_period: 20s
```

### 6.3 `assets/kyuubi/kyuubi-defaults.conf`

> **当前状态注记**：以下片段是 NONE/Thrift 阶段的历史快照。**当前文件已改为 REST-only + Keycloak Bearer**（`kyuubi.frontend.protocols=REST`、Thrift 段移除、`kyuubi.authentication=CUSTOM` + `custom.bearer.class`、`administrators=admin`、session sign 禁用），以 `assets/kyuubi/kyuubi-defaults.conf` 实际内容与 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md) 第 6 节为准。

```properties
# Kyuubi Server frontends (bind inside container; host ports are 127.0.0.1 only)
kyuubi.frontend.bind.host=0.0.0.0
kyuubi.frontend.protocols=THRIFT_BINARY,REST
kyuubi.frontend.thrift.binary.bind.port=10009
kyuubi.frontend.rest.bind.port=10099

# Local development only: usernames are self-asserted; do not expose outside localhost.
kyuubi.authentication=NONE
kyuubi.engine.share.level=USER
kyuubi.session.engine.idle.timeout=PT10M

# Protect AuthZ and resource limits from client-supplied connection configs.
kyuubi.session.conf.ignore.list=spark.driver.memory,spark.driver.cores,spark.driver.maxResultSize,spark.executor.memory,spark.executor.cores,spark.executor.instances
kyuubi.session.conf.restrict.list=kyuubi.session.engine.spark.main.resource,kyuubi.engine.share.level,kyuubi.engine.type,spark.master,spark.submit.deployMode,spark.sql.extensions,spark.sql.optimizer.excludedRules,spark.sql.runSQLOnFiles,spark.driver.extraClassPath,spark.driver.userClassPathFirst,spark.driver.extraJavaOptions,spark.driver.extraLibraryPath,spark.executor.extraClassPath,spark.executor.extraJavaOptions,spark.jars,spark.jars.packages,spark.files,spark.archives,spark.sql.catalogImplementation,spark.sql.defaultCatalog,spark.sql.catalog.polaris,spark.sql.catalog.polaris.credential,spark.kyuubi.authz.skipCataloglessV2Relation.enabled

# Spark engine (local mode inside this container)
spark.master=local[2]
spark.submit.deployMode=client
spark.driver.memory=768m
spark.driver.maxResultSize=256m
spark.ui.enabled=false
spark.sql.shuffle.partitions=4

# Iceberg 1.12.0 + Kyuubi Spark AuthZ 1.13.0
spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions,org.apache.kyuubi.plugin.spark.authz.ranger.RangerSparkExtension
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

说明：

- `kyuubi.session.conf.restrict.list` 拒绝客户端连接时携带这些键；`ignore.list` 静默丢弃客户端试图覆盖的引擎资源项。
- `spark.sql.extensions` 同时启用 Iceberg 与 Ranger 扩展；插件默认仅远程 PDP，未配置 `ranger.authorizer.impl.class`（默认即 `RangerRemoteAuthorizer`）。
- Kyuubi 1.13 服务端可能对 Spark 3.5 的 `spark.sql.catalog.polaris.*` 配置原样透传；若某键被 Kyuubi 拒绝，以 `kyuubi-defaults.conf` 实际启动日志为准调整，不能改为禁用 AuthZ。
- 不在本阶段启用 `kyuubi.session.user.sign.enabled`；当前认证为 NONE，签名不能替代真正的客户端认证。后续与 LDAP/JDBC 一起引入。

### 6.4 `assets/kyuubi/kyuubi-env.sh`

```bash
#!/usr/bin/env bash
export JAVA_HOME=/opt/java/openjdk
export SPARK_HOME=/opt/spark
# Kyuubi Server JVM; Spark driver heap is controlled separately by spark.driver.memory.
export KYUUBI_JAVA_OPTS="-Xmx512m -XX:MaxMetaspaceSize=256m -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError"
```

### 6.5 `assets/kyuubi/ranger-spark-security.xml`

```xml
<?xml version="1.0" encoding="UTF-8"?>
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

说明：文件挂载到 `$SPARK_CONF_DIR` 即 `/opt/spark/conf/`。`X-Forwarded-User` 的 `spark` 是引擎调用方身份，不是会话用户；PDP 配置的 `delegation.users=spark` 允许其代会话用户（admin/analyst/hive）请求。

### 6.6 认证、授权与最小权限边界

> **当前状态注记**：本节“NONE 认证”描述已过时——Kyuubi 身份现由 Keycloak Bearer token 决定（用户不可自报），详见 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md)。Ranger 授权边界描述仍然有效。

- Kyuubi `NONE` 认证只适用于本机演示。任何能访问 10009 的客户端都可声明任意用户名，因此**不能**把本环境当作安全隔离环境暴露到网络中。
- `admin` 是 Ranger 内置且被 `lh-admin-data` 授予全量的用户；`analyst` 仅被授予 `analytics` 的 `select`，`analytics.customers.email` 通过 Masking 策略 `lh-analyst-mask-email`（`MASK_SHOW_FIRST_4`；2026-12-27 由 `MASK_HASH` 改，前为显式拒绝）脱敏；`hive` 是 Ranger 中已存在但无任何允许策略的用户，用于验证默认拒绝。
- 不修改 Ranger 服务定义与 5 条 `lh-*` 策略。唯一的 Ranger 变更是收紧三条 Admin 自动默认策略中的 public allow 项为 admin-only（不删除策略、不改资源、策略总数仍 11）；由 `ranger-setup.py` 幂等维护，并在 verify 中以 `no-public-default-access` 检查。详见 [Ranger 方案](./ranger-deploy-plan.md) 6.4/14.4。
- 本次不新增 Ranger 用户；剩余 6 条 Admin 默认策略仍保留（其中三条已收紧 public 项），其他默认项仍授予 `spark`/`{OWNER}`，属已知遗留（见 Ranger 方案）。

## 7. 数据与验收

### 7.1 种子数据（`kyuubi-server/seed.sql`，由 `admin` 通过 Kyuubi 执行）

仅新增以下对象，不清空既有数据：

```sql
CREATE NAMESPACE IF NOT EXISTS polaris.analytics;
CREATE NAMESPACE IF NOT EXISTS polaris.finance;
CREATE TABLE IF NOT EXISTS polaris.analytics.customers (
  id INT, name STRING, email STRING
) USING iceberg;
INSERT OVERWRITE polaris.analytics.customers VALUES
  (1, 'Alice', 'alice@example.com'),
  (2, 'Bob', 'bob@example.com'),
  (3, 'Carol', 'carol@example.com');
CREATE TABLE IF NOT EXISTS polaris.analytics.write_probe (
  id INT, note STRING
) USING iceberg;
INSERT OVERWRITE polaris.analytics.write_probe VALUES
  (1, 'seed-one'), (2, 'seed-two');
CREATE TABLE IF NOT EXISTS polaris.finance.accounts (
  id INT, owner STRING, balance DECIMAL(10,2)
) USING iceberg;
INSERT OVERWRITE polaris.finance.accounts VALUES
  (1, 'Alice', 1000.00), (2, 'Bob', 2500.50);
```

说明：`analytics.write_probe` 专门用于 analyst 的 UPDATE/INSERT/DROP 拒绝测试，避免授权失效时破坏 `customers` 数据。若 `CREATE NAMESPACE` 语法在当前 Spark 版本不适用，回退为 `CREATE DATABASE IF NOT EXISTS`（以实测为准并在结果中记录）。

### 7.2 验收矩阵

以下以 `kyuubi-beeline` 为客户端；管理员用 `-n admin`，分析员用 `-n analyst`，无策略用户用 `-n hive`。SQL 尽量使用两段名（默认 catalog `polaris`）：

| # | 检查 | 操作/命令（节选） | 期望 |
|---|------|-------------------|------|
| K1 | 容器与端口 | `podman ps`、`ss -ltn`、`podman healthcheck run` | 仅新增 `lakehouse_kyuubi_kyuubi_1`（healthy）；10009/10099 仅绑 127.0.0.1；基础层/Ranger 5 容器仍 healthy；无新增卷；无 4040/2181 主机监听 |
| K2 | Server/引擎 | `kyuubi-beeline -n admin -e 'SELECT 1'` | 成功返回 1；引擎按用户启动；日志含 Java 17；运行 `ps` 可见 Server + 对应引擎 |
| K3 | 种子 DDL/DML | 执行 `seed.sql` | 3 张表创建；`analytics.customers` 3 行、`analytics.write_probe` 2 行、`finance.accounts` 2 行 |
| K4 | 管理员读 | `SELECT id,name,email FROM analytics.customers ORDER BY id` | 返回 3 行，含 email；`finance.accounts` 也可读 |
| K5 | 管理员写 | `INSERT` / `CREATE` 由种子步骤覆盖；可再加临时 `CREATE TABLE analytics.admin_probe` | 成功；证明 admin 全量策略在 Spark/Iceberg 上生效 |
| K6 | analyst 表级读 | `SELECT id,name FROM analytics.customers ORDER BY id` | 成功返回 3 行（不允许的列未出现） |
| K7 | analyst 列脱敏 | `SELECT email FROM analytics.customers`；`SELECT * FROM analytics.customers` | 均成功；email 为 `MASK_SHOW_FIRST_4`（保留前 4 字符、其余 `x`/`X`/`n`/`U`），不得返回完整原始 email；`id`/`name` 正常 |
| K8 | analyst 表拒绝 | `SELECT * FROM finance.accounts` | 失败；不得返回任何行 |
| K9 | analyst 写/DDL 拒绝 | `UPDATE analytics.write_probe ...`、`INSERT INTO analytics.write_probe ...`、`DROP TABLE analytics.write_probe`、`CREATE TABLE analytics.should_fail ...` | 均失败；`write_probe` 仍存在且数据不变；`should_fail` 不存在 |
| K10 | 元数据 `_any` | analyst：`USE analytics; SHOW TABLES;`；`SHOW DATABASES;`；`USE finance`；`SHOW TABLES IN finance` | `USE`/`SHOW TABLES` 成功；`SHOW DATABASES` 只显示可访问的 `analytics`，不得显示 `finance`；`USE finance` 与 `SHOW TABLES IN finance` 必须失败且含拒绝语义 |
| K11 | 默认拒绝 | 用户 `hive`：`SELECT * FROM analytics.customers` | 失败；`hive` 在 Ranger 无允许策略 |
| K12 | 引擎隔离/复用 | 分别以 admin、analyst 连接，观察工作目录/进程；同一用户重复查询 | admin/analyst 各自独立引擎；同用户复用；10 分钟空闲后引擎退出（可缩短等待或只验证配置/日志） |
| K13 | 配置绕过 | ① 连接参数尝试携带 `spark.sql.optimizer.excludedRules`（如 beeline `--hiveconf` 或 JDBC URL 参数，按实际支持方式）；② 会话内 `SET spark.sql.optimizer.excludedRules=...`；③ `SET spark.sql.extensions=...` | ① 被 Kyuubi restrict 拒绝或连接失败；② 即使 `SET` 被接受，后续查询仍受 Ranger 控制（email 仍为 `MASK_SHOW_FIRST_4`）；③ 被拒绝/阻止；hive 仍被拒 |
| K14 | 幂等重启 | 重复 `bash kyuubi-server/up.sh`；`podman restart lakehouse_kyuubi_kyuubi_1`；删除并重建该容器 | 每次退出 0；种子无重复；数据仍在；verify 通过；不重启/不影响基础层与 Ranger |
| K15 | 边界与无副作用 | 检查 Ranger 策略数仍为 11（5 条 `lh-*`）、已知 Admin 默认策略无 public allow 项、审计仍关闭、8983 未监听、`POLARIS`/`ranger` 库正常；`git status` 无提交 | 仅允许本阶段批准的“默认策略 public 项收紧为 admin-only”；服务定义与 `lh-*` 未变；无 Solr；不中断既服务；无 staged/commit；旧文件与旧卷未动 |

补充：

- K13 的“连接参数”测试若 beeline 不支持 `--hiveconf`，可由实现者用 JDBC URL 参数或 Kyuubi 文档支持的客户端参数完成；**必须至少实际完成 ② 和 ③** 的运行时 `SET` 绕过测试，并记录连接级测试结果。
- K12 的 10 分钟空闲退出不要求现场等满 10 分钟；可通过配置值核对与日志声明，若等待过久可仅验证引擎复用和用户隔离。
- 所有否定用例必须**实际返回错误**，不能以“没有输出”作为通过；证据应保存 beeline stdout/stderr 与退出码。

### 7.3 证据路径（非仓库产物）

- 实现子代理：`/tmp/kyuubi-spark-deploy/`（`up*.log`、`seed.log`、`verify.log`、各 K 用例输出、进程/端口/DB/镜像信息）。
- lead 独立验收：`/tmp/kyuubi-spark-lead-verify/` 与 `/tmp/kyuubi-spark-lead-verify*.log`。
- 原型：`/tmp/kyuubi-spark-probe/`。

## 8. 文件与编排

### 8.1 新增/修改文件

| 路径 | 作用 | 权限 |
|------|------|------|
| `kyuubi-server/Dockerfile` | 衍生镜像定义 | 644 |
| `kyuubi-server/up.sh` | 构建镜像、启动、种子、验证的总入口 | 755 |
| `kyuubi-server/verify.sh` | 可独立运行的验收脚本（只读为主；不修改数据，K5 等写测试不放入重复验收） | 755 |
| `kyuubi-server/seed.sql` | 幂等种子数据 | 644 |
| `assets/kyuubi/kyuubi-defaults.conf` | Kyuubi + Spark 配置 | 644 |
| `assets/kyuubi/kyuubi-env.sh` | Server JVM/环境 | 644 |
| `assets/kyuubi/ranger-spark-security.xml` | Ranger PDP 客户端配置 | 644 |
| `assets/ranger/ranger-setup.py` | 增加已知 Admin 默认策略 public allow 项收紧与 `no-public-default-access` 验证（Ranger 阶段遗留缺口） | 644 |
| `docs/ranger-deploy-plan.md` | 记录 public 授权缺口、收紧逻辑与验证证据 | 600（沿用现有） |
| `kyuubi/docker-compose.yml` | 追加 `kyuubi` 服务 | 644 |
| `docs/kyuubi-spark-deploy-plan.md` | 本方案与执行结果 | 644（如原为 600，保持现状不强制） |

不修改：`kyuubi/up.sh`、`ranger/up.sh`、Ranger 服务定义与 `lh-*` 策略、其他 Ranger 配置/PDP 配置、基础层现有服务、旧根 Compose、旧卷、`POLARIS`/`ranger` 库结构、`README.md`（除非用户另行要求）。

### 8.2 `kyuubi-server/up.sh` 流程

1. `set -euo pipefail`；`cd` 到仓库根；定义 `PROJECT=lakehouse_kyuubi`、容器名 `lakehouse_kyuubi_kyuubi_1`。日志同时输出并保存（可选环境变量）。
2. **前置检查**：基础层/ Ranger 依赖容器运行（MinIO、Postgres、Polaris、Ranger Admin、PDP），现有 PostgreSQL 可连接；若缺失，提示先运行 `bash kyuubi/up.sh` / `bash ranger/up.sh`，不自动启动它们。
3. **构建镜像**：`podman build --pull=never -t localhost/kyuubi-spark:1.13.0 -f kyuubi-server/Dockerfile kyuubi-server`；构建失败输出日志尾部并非零退出。
4. **启动**：`podman-compose -p "$PROJECT" -f kyuubi/docker-compose.yml up -d kyuubi`；等待容器运行。
5. **就绪**：轮询容器内 TCP 10009；再查询 `SELECT 1`（允许首次引擎启动，最多约 180s），确认 Kyuubi 与 Spark 均可用；失败则输出 Kyuubi/引擎日志尾部。
6. **种子**：`podman exec -i "$C" /opt/kyuubi/bin/kyuubi-beeline -u jdbc:kyuubi://127.0.0.1:10009/ -n admin --silent=true -f /opt/kyuubi/seed.sql`（幂等）。
7. **验收**：运行 `bash kyuubi-server/verify.sh`；失败非零退出。
8. **健康检查刷新**：本机不自动跑 healthcheck，执行 `podman healthcheck run "$C"`；打印容器状态与最终提示。
9. 可重复执行：不得创建重复容器/表/行，不得重启基础层或 Ranger。

### 8.3 `kyuubi-server/verify.sh` 建议

- 只做验证，不写业务数据；写拒绝测试使用只读检测或仅检查现有 `write_probe` 内容（不在 verify 中执行真实写操作）；K5 管理员写由 `seed.sql`/单独验收完成。
- 使用 `podman exec` 调用 Kyuubi 容器内 beeline，统一参数：`--silent=true --outputformat=tsv2 --showHeader=false`，并捕获 stdout/stderr/退出码。
- 每个用例打印 `PASS`/`FAIL` 与证据摘要；必需项失败退出非零；末尾 `VERIFY_RESULT=PASS/FAIL`。
- 明确区分“SQL 成功/失败”与“是否返回了禁止的数据”；否定用例要求非零退出且输出含拒绝语义，不能只看无输出。

## 9. 任务分解（交实现子代理）

| 任务 | 内容 | 验收 |
|------|------|------|
| T1 镜像与配置 | Dockerfile、Compose 追加、`kyuubi-defaults.conf`、`kyuubi-env.sh`、`ranger-spark-security.xml` | `podman build --pull=never` 成功；`podman-compose config` 通过；无新卷/新数据库/新 Ranger 变更 |
| T2 编排与数据脚本 | `kyuubi-server/up.sh`、`verify.sh`、`seed.sql` | `bash -n`、幂等重跑退出 0、种子无重复、K 系列验证通过 |
| T3 实测与证据 | 实际启动，执行 K1–K15；修复发现的问题（不修改 Ranger 策略除非必要并报告）；保存证据 | 退出 0；K 必需项通过；偏差/遗留记录 |

由 **1 个实现子代理**（`kyuubi-implement`）完成 T1–T3，以减少 Compose/配置并发写冲突；lead 独立编写验收脚本并做 T4 复核、更新文档。实现期间 lead 不写同一文件。

## 10. 风险与对策

| 风险 | 影响 | 对策 |
|------|------|------|
| Java 17 下 Kyuubi Server/Spark 引擎启动异常 | 无法启动 | 原型已通过；正式构建保持同一组合；若出现 JDK 兼容问题，回退到“Kyuubi 官方镜像 + 复制 JDK17/Spark + `kyuubi.engineEnv.JAVA_HOME`”，并在结果中记录 |
| Iceberg 1.12 + Kyuubi AuthZ 1.13 插件对 V2 表/列提取不完整 | 授权误判或绕过 | 先做 admin 查询与 analyst 允许查询；若插件不能识别 Iceberg 表，直接记录为阻断问题，不能以禁用 AuthZ 绕过 |
| Kyuubi 1.13 与 Spark 3.5.10 版本差异（引擎按 3.5.9 构建） | 启动/运行异常 | 同 3.5.x 兼容线；原型 `SELECT 1` 已通过；正式用例覆盖 Iceberg/Ranger；必要时调整 |
| 内存不足（3g 容器 + 主机可用 4.7g） | OOM/基础层受影响 | 容器限额、Server 512m、Engine 768m、UI 关闭、10m 空闲回收；先单用户顺序验证；异常时降引擎至 512m/缩短 TTL |
| `SHOW`/`USE` 的 `_any` 行为与预期不符 | analyst 元数据操作被拒或信息泄漏 | 实测发现 Admin 默认策略 public 项使 `_any` 对任意用户放行；已由 `ranger-setup.py` 将三条默认策略的 public allow 项收紧为 admin-only，PDP `_any` 与 Kyuubi `SHOW`/`USE` 均已验证；不通过放宽 analyst `lh-*` 策略解决 |
| 用户会话配置绕过 AuthZ | 授权失效 | 服务端 restrict/ignore + 运行时 SET 测试；以实际失败证据验收；不放宽安全配置 |
| 认证 NONE 被误用于生产 | 严重安全风险 | 文档、脚本输出与 Compose 注释均标注本地开发；仅 127.0.0.1；后续变更替换认证 |
| 现有 Polaris/MinIO 数据受影响 | 元数据/数据风险 | 仅新增 `analytics`/`finance` 对象；不 drop 既有对象；不使用 `INSERT OVERWRITE` 作用于既有表；测试写拒绝使用 `write_probe` |
| 服务冲突/旧卷影响 | 影响既有栈 | 只新增 `kyuubi` 服务；不 `down` 项目；不改旧根 Compose/旧卷；验证后核对 5 个既有容器与 Polaris/Ranger 健康 |

## 11. 回滚与清理

- 停止并删除 Kyuubi 容器：`podman-compose -p lakehouse_kyuubi -f kyuubi/docker-compose.yml rm -sf kyuubi`（或 `podman rm -f lakehouse_kyuubi_kyuubi_1`）；**不要**执行项目级 `down`。
- 删除本地镜像：`podman rmi localhost/kyuubi-spark:1.13.0`；不动 Spark/Kyuubi 基础镜像。
- 回退 Compose/配置/脚本修改（按文件 diff 手动恢复），不触碰基础层与 Ranger。
- 种子数据保留在 Polaris/MinIO 中，便于复测；如需移除，必须在明确同意后仅删除 `analytics`、`finance`（及其中本方案新增表），不得删除 `lakehouse_catalog` 或既有对象。本阶段不自动执行清理。
- Ranger 默认策略 public 项收紧属于安全修复，不建议回滚；如确需恢复旧策略内容，快照在 `/tmp/ranger-policies-before-kyuubi-hardening.json`，可通过 Admin PUT 回退，但会重新引入 `_any`/namespace 可见性缺口。本阶段不自动执行回退；回退脚本与文档修改需同步进行。
- 无新增数据卷、无新增数据库，因此无数据库对象级回滚需要。

## 12. 执行结果

> **历史结果说明**：本节记录的是 **NONE + Thrift/beeline 阶段**（verify 38 PASS 基线）的真实执行结果，保留不改写；该阶段已被 Keycloak + REST-only 改造取代（当前基线 verify 49 PASS、lead 独立复核 27 PASS，见文首注记与 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md) 第 10 节）。其中 Ranger/AuthZ/内存等与认证无关的结论仍适用。

### 12.1 结论

- 接入完成并验收：新增 `localhost/kyuubi-spark:1.13.0`（Spark 3.5.10 Java 17 + Kyuubi 1.13.0，1.48 GB）及 `lakehouse_kyuubi_kyuubi_1`；Kyuubi Thrift `127.0.0.1:10009`、REST `127.0.0.1:10099`。
- `bash kyuubi-server/up.sh` 退出码 **0**；实现子代理最终 `verify.sh` 为 **38 PASS / 0 FAIL / 0 WARN**；lead 独立验收脚本（不调用实现方 verify）为 **67 PASS / 0 FAIL**。
- lead 独立完成 K14：重复 `up.sh` 退出 0（verify 38 PASS）；`podman restart` Kyuubi 后 `up.sh` 退出 0；删除并重建 Kyuubi 容器后 `up.sh` 退出 0，数据仍为 customers=3 / write_probe=2 / finance.accounts=2，重建后独立验收仍为 67 PASS / 0 FAIL。
- 发现并修复一个真实授权缺口：Ranger Admin 自动默认策略中的 `public` 允许项使 `_any`（`SHOW`/`USE`）对所有用户放行，导致 analyst 能枚举 `finance` 并 `USE finance`。已通过 `ranger-setup.py` 将三条默认策略的 public allow 项收紧为 admin-only，未删除策略、未改 `lh-*`；策略总数仍 11（5 条 `lh-*` + 6 条默认）。详见 12.4 与 [Ranger 方案](./ranger-deploy-plan.md) 14.4。
- 基础层与 Ranger 5 个容器全程保持运行且 healthy；未新增数据卷、未新增数据库、未重启基础层或 Ranger；未提交 Git。

### 12.2 实际运行态

| 项目 | 实测结果 |
|------|----------|
| 镜像 | `localhost/kyuubi-spark:1.13.0`，1.48 GB；基于本地 Spark 3.5.10 Java 17 镜像 + Kyuubi 1.13 发行包；构建 `--pull=never` |
| 容器 | `lakehouse_kyuubi_kyuubi_1`，Up (healthy)，`mem_limit 3g`；无 `depends_on`、无新数据卷；仅 7 个只读 bind mount（3 配置 + 3 JAR + seed.sql） |
| 端口 | 主机 `127.0.0.1:10009`、`127.0.0.1:10099`；无 4040/2181/8983 主机监听（Kyuubi 内嵌 ZK 仅容器内） |
| 运行时 | `java -version` 为 17.0.21.1；Kyuubi Server 进程 `-Xmx512m`；每次 `SELECT` 可见按用户启动的 `org.apache.kyuubi.engine.spark.SparkSQLEngine` 进程 |
| 引擎 | `USER` 级共享：admin/analyst/hive 各自 engine（工作目录 `/opt/kyuubi/work/{admin,analyst,hive}`）；同用户重复查询复用，引擎数 3 稳定；空闲 TTL `PT10M` |
| 数据 | `lakehouse_catalog` 新增 `analytics.customers`（3 行）、`analytics.write_probe`（2 行）、`finance.accounts`（2 行）；重复运行/重启/重建后行数不变 |
| Ranger | 11 条策略（5 条 `lh-*` + 6 条默认）；62/66/67 的 public allow 项已改为 admin-only；无 public allow 项；审计仍关闭（Admin 审计 API 0 条）；8983 未监听 |
| 基础层 | MinIO、PostgreSQL、Polaris 保持 healthy；`POLARIS`/`ranger` 库正常；Polaris `/q/health` HTTP 200 |

**内存实测与边界**：3 个用户引擎同时热时，Kyuubi 容器约 **2.80–2.82 GB / 3.22 GB（87%）**；Server RSS 约 313 MB，引擎 RSS 约 0.54–0.95 GB（各 `-Xmx768m`）；无 OOM。此时主机可用内存约 2.4–2.6 GiB、swap 使用约 668 MB。`PT10M` 空闲后引擎退出可回收。**超过 3 个并发引擎存在 OOM 风险**；如增加并发用户，建议将 `spark.driver.memory` 降至 512m、缩短 TTL 或提高容器限额（需重新验证）。

### 12.3 K1–K15 结果

| 用例 | 结果 | 关键证据 |
|------|------|----------|
| K1 容器/端口/卷 | PASS | 6 容器 healthy；仅 10009/10099 localhost；Kyuubi 仅 bind mount；compose 卷仍 `minio-data`/`postgres-data`；阶段内无新卷 |
| K2 Server/引擎 | PASS | admin `SELECT 1`=1；Java 17；Server+3 引擎进程 |
| K3 种子 DDL/DML | PASS | `CREATE NAMESPACE` 直接可用（未回退 `CREATE DATABASE`）；3 表 3/2/2 行；5 次 up 无重复 |
| K4 管理员读 | PASS | customers 含 email 3 行；finance.accounts 2 行 |
| K5 管理员写 | PASS | 由种子 `CREATE NAMESPACE/TABLE` + `INSERT OVERWRITE` 覆盖；未额外创建 `admin_probe`（不改清单外对象） |
| K6 analyst 允许读 | PASS | `SELECT id,name FROM analytics.customers` 返回 3 行 |
| K7 analyst 列拒绝 | PASS | `SELECT email`、`SELECT *` 均 rc=1，含拒绝语义，无 email 值 |
| K8 analyst 表拒绝 | PASS | `finance.accounts` 被拒，无行泄漏 |
| K9 analyst 写/DDL 拒绝 | PASS | UPDATE/INSERT/DROP/CREATE 均 rc≠0 + 拒绝语义；`write_probe` 仍 2 行 seed 值；`should_fail` 未创建；customers/finance.accounts 未被写操作触碰 |
| K10 元数据 `_any` | PASS | `USE analytics; SHOW TABLES` 成功；`SHOW DATABASES` 仅 `analytics`；`USE finance` rc=1 `Permission denied ... [_any] privilege on [finance]`；`SHOW TABLES IN finance` 空 |
| K11 默认拒绝 | PASS | `hive`（Ranger 存在但无策略）`SELECT analytics.customers` 被拒，无行 |
| K12 引擎隔离/复用 | PASS | 三个用户工作目录/引擎独立；同用户复用（3→3 进程）；TTL 配置 `PT10M` |
| K13 配置绕过 | PASS | 连接级 restrict key（JDBC URL 参数）rc=1 被拒；运行时 `SET spark.sql.optimizer.excludedRules=<authz rule>` 被 plugin 阻止；`SET spark.sql.extensions=...` 被拒；绕过尝试后 email/hive 仍被拒 |
| K14 幂等/重启/重建 | PASS | lead 三次回归均退出 0；见 12.1；数据 3/2/2；verify 38 PASS |
| K15 边界/无副作用 | PASS | Ranger 11 条/5 条 lh-*；无 public 项；无 Solr/8983；无 staged/commit；旧卷/旧文件/基础层未动 |

### 12.4 实施偏差与处理（均已回写文档/脚本）

1. **K10 授权缺口（最重要）**：首轮实测 analyst `SHOW DATABASES` 返回 `analytics`+`finance`，`USE finance` 成功；hive 也能看到两者与 USE finance。最初误判为“插件缺少 namespace 过滤”，lead 直接调用 PDP 发现 analyst/hive 对 `database:finance` 的 `_any` 均为 ALLOW（`select`/`use` 为 DENY）。根因是 Admin 自动默认策略中 `groups=["public"]` 的允许项（`all - database` 的 create、`default database tables columns` 的 create、`Information_schema database tables columns` 的 select）：`_any` 命中任一 public allow 即通过。修复：`ranger-setup.py` 将三条默认策略的 public allow 项改为 admin-only，保留策略/资源/其他项，不删除策略、不改 `lh-*`；`verify` 增加 `no-public-default-access` 检查。加固后 PDP：analyst analytics `_any`=ALLOW、finance `_any`=DENY；admin 均 ALLOW；hive 均 DENY；Kyuubi `SHOW DATABASES` 仅 `analytics`，`USE finance` 被拒。策略总数仍 11。加固逻辑幂等（再次运行 ranger/up.sh：0 项变更，verify PASS）。[Ranger 方案](./ranger-deploy-plan.md) 中“保留 6 条默认策略”的描述已补充本次 public 项收紧，旧状态不再作为当前事实。
2. **实现方 verify 脚本两处误判/漏判（lead 审查修复）**：K15e 卷名 awk 把尾冒号带入导致误报（已修复，底层卷未变）；K12 检查的引擎类名误写为 `SparkHiveEngine` 且匹配到检查命令自身（恒计 1），已改为真实类 `org.apache.kyuubi.engine.spark.SparkSQLEngine` 并避免自匹配，复核后引擎数为 3。两者均不涉及业务数据。
3. **K9 写/DDL 拒绝测试**：按方案对专用 `analytics.write_probe` 实际执行 UPDATE/INSERT/DROP，并验证其数据/存在性不变；`CREATE TABLE analytics.should_fail` 实际执行并验证未创建；未对 `customers`/`finance.accounts` 执行写/DDL 否定测试。lead 独立脚本另用 `lead_should_not_exist`，未创建。
4. **`CREATE NAMESPACE`**：当前 Spark 3.5.10 直接支持；无需回退 `CREATE DATABASE`。
5. **beeline 告警**：`[WARN] Failed to create directory: /nonexistent/.beeline` 为历史目录提示，不影响结果；未改动镜像或用户 home。
6. **认证边界**：Kyuubi `authentication=NONE`、Ranger PDP header 信任均仅本机；本次按要求不引入 LDAP/JDBC/Kerberos/TLS。该边界不是生产安全方案。

### 12.5 证据路径（非仓库产物）

- 实现子代理：`/tmp/kyuubi-spark-deploy/`（88 个文件：`build.log`、`up-run1.log`（预加固失败，FAIL=2）、`up-run3-post-hardening.log`、`up-run4-repeat.log`、`up-run5-recreate.log`、`seed.log`、`verify.log`、各 K 用例 `sql-*.out/.err`、`final-memory-process.txt`、`final-jvm-detail.txt`、`final-boundary.txt`、`ranger-policies-baseline/final.json` 等）。
- lead 独立验收：`/tmp/kyuubi-spark-lead-verify.sh`、`/tmp/kyuubi-spark-lead-verify-run1.log`（修复自身卷检查前：64 PASS/1 误报）、`/tmp/kyuubi-spark-lead-verify-run2.log`、`/tmp/kyuubi-spark-lead-verify-final.log`（67 PASS/0）、`/tmp/kyuubi-spark-lead-verify/`（含 `summary.txt`、`pdp-any-final.txt`、`ranger-policies-final.json`、`ranger-public-final.txt`、`kyuubi-mounts.txt`、`compose-volumes.txt`、各 SQL 输出）。
- lead 幂等/重启/重建：`/tmp/kyuubi-spark-lead-up-idempotent.log`、`/tmp/kyuubi-spark-lead-up-restart.log`、`/tmp/kyuubi-spark-lead-up-recreate.log`。
- lead Ranger 策略加固：`/tmp/kyuubi-spark-lead-ranger-harden.log`、`/tmp/kyuubi-spark-lead-ranger-harden-rerun.log`；加固前策略 JSON：`/tmp/ranger-policies-before-kyuubi-hardening.json`；加固后：`/tmp/kyuubi-spark-policies-after-hardening.json`。
- 原型：`/tmp/kyuubi-spark-probe/`。

### 12.6 未验证/遗留

- **生产认证/TLS**：未做；当前 NONE 认证只能本机演示。后续需 JDBC/LDAP/Kerberos 与 TLS，并相应调整 Ranger PDP 认证（header 本地信任边界）。
- **空闲退出**：未现场等满 10 分钟验证引擎自动退出；已确认 TTL 配置与用户级引擎；当前以 3 引擎热态实测。
- **并发内存**：3 个引擎热态已达容器限额约 87%；第 4 个并发用户可能 OOM。需要提高容器内存/降低 driver heap/缩短 TTL/减少并发，并重新验收。
- **默认策略残留**：6 条 Admin 默认策略仍保留；三条 public 项已收紧为 admin-only，其余仍授予 `spark`/`{OWNER}`。如要完全最小权限，需另做策略清理评估。
- **行过滤/列脱敏/组角色/多 catalog**：未配置或未验证；当前仅列级显式 deny + 表/库级授权。
- **授权审计**：仍按用户确认关闭；PDP 无 PostgreSQL 审计目的地，恢复需引入 Solr/HDFS 等。
- **全新环境从零重跑**：未在空 PostgreSQL/新 Ranger 服务上完整重跑；3010、public 收紧逻辑均已在活环境验证并幂等。建议新环境部署时按本方案复核。
- **长稳/长查询/大结果集**：仅做小数据量功能验收；未做长时间稳定性、并发压力、大结果集或重启持久化压测。
- **Kyuubi 版本组合**：Server 1.13 在 Java 17、引擎按 Spark 3.5.9 构建运行于 Spark 3.5.10；全部用例通过，但未做长期 soak 或上游未覆盖场景验证。
