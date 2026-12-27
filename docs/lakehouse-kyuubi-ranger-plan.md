# Lakehouse 平台实施方案：MinIO + Polaris + Spark SQL + Kyuubi + Ranger

> 状态：历史草案（部分内容已过时，见下方说明） | 日期：2026-12-26
>
> ⚠️ **2026-12-26 更新（修订版）**：Ranger 2.9.0 的实际部署以 [ranger-deploy-plan.md](./ranger-deploy-plan.md) 为准：**复用现有 PostgreSQL（新建 `ranger` 库与 `rangeradmin` 角色）**，**不部署 `ranger-db` / Solr**，PDP 授权审计关闭；Ranger 中创建 **Hive（Hadoop SQL）类型**服务 `lakehouse_spark` 与初始策略。Kyuubi 1.13 + Spark 3.5.10 的实际接入以 [kyuubi-spark-deploy-plan.md](./kyuubi-spark-deploy-plan.md) 为准（Spark 3.5.10 Java 17 基础镜像 + Kyuubi 1.13 发行包、Ranger PDP 远程授权；Kyuubi 接入阶段还收紧了 Admin 默认策略的 public `_any` 项）。**后续改造（2026-12-26，Keycloak + REST-only）**：Kyuubi 已改为 REST-only（10099）+ Keycloak Bearer，Thrift 10009/beeline 退役，原 `authentication=NONE` 仅本机开发的描述成为历史；当前认证与运行方式以 [keycloak-kyuubi-rest-plan.md](./keycloak-kyuubi-rest-plan.md) 和 `AGENTS.md` 为准。本文中“Kyuubi 1.13 内置 Spark / Java 21”“Ranger 服务类型为 spark”“`audit_store=none` 不被支持”“独立 ranger-db/Solr”等说法已过时，请勿照此实施。

## 1. 现状基线

| 组件 | 版本/镜像 | 端口 | 说明 |
|------|-----------|------|------|
| MinIO | pgsty/minio:latest | 9000/9001 | 对象存储，桶 `lakehouse-bucket` |
| PostgreSQL | postgres:18 | 5432 | Polaris 元数据（库 POLARIS） |
| Polaris | apache/polaris:latest (1.10.0) | 8181/8182 | Iceberg REST Catalog，catalog=`lakehouse_catalog` |
| Spark SQL | localhost/spark:4.1.3-21 | 4040+ | 交互式 spark-sql，Scala 2.13，直连 Polaris |
| Curvine | localhost/curvine:latest | 8995-8997 | S3A 透明缓存（可选，内存紧张时不启用） |

**问题**：凭据漂移（minio123 vs m1n1opwd）、README 与实际脱节、duckdb 模块未纳管。本方案统一采用 `minio123`。

## 2. 目标架构与选型结论

```
JDBC/beeline/DBeaver ──► Kyuubi Server :10009(Thrift) / :10099(REST)
                            │  按用户拉起 Spark 引擎(USER share level)
                            ▼
                     Spark Engine 3.5.10 (scala2.12/java17)
                       ├─ Iceberg runtime 1.12.0（iceberg-spark-runtime-3.5_2.12-1.12.0.jar + iceberg-aws-bundle-1.12.0.jar）
                       ├─ kyuubi-spark-authz-shaded_2.12-1.13.0.jar ──► Ranger Admin :6080 (PDP)
                       └─ Polaris REST :8181 (warehouse=lakehouse_catalog)
PostgreSQL 18 ──► 承载 POLARIS 库 + rangeradmin 库
```

| 决策点 | 结论 | 理由 |
|--------|------|------|
| Spark | **3.5.10**（apache/spark:3.5.10-scala2.12-java17-ubuntu） | 用户指定；Kyuubi 1.13.0 官方支持 3.5~4.3；Scala 2.12 生态最全 |
| Kyuubi | **1.13.0**（apache/kyuubi:1.13.0） | 内置 Spark 3.5.9，AuthZ 插件已迁 Ranger PDP（Ranger 2.9.0），Java 21 运行时 |
| Ranger | **2.9.0**（apache/ranger:2.9.0） | 官方镜像自带 PG schema 初始化脚本（DB_FLAVOR=POSTGRES），与现有 PG 复用 |
| AuthZ 模式 | **Ranger PDP**（策略判定在 Ranger Admin） | 与 Kyuubi 1.13 默认演进方向一致 |
| 权限分层 | Polaris RBAC = catalog/schema/table 写权限与服务账号；Ranger = 按用户的表/列级读查询管控 + 审计 | Polaris 无行级/列级脱敏能力；Kyuubi AuthZ 提供 Spark 计划级拦截 |
| 网络 | 新 compose 文件独立成栈 `lakehouse_kyuubi`，服务别名沿用 `polaris`/`minio`/`postgres` | 避免与既有 lakehouse_default 冲突，可单独起停 |
| Curvine | 暂不接入 Kyuubi 栈 | 13GB 内存跑不动全栈；后续按需加回 |

## 3. 资源预算（13GB 主机）

| 服务 | Heap/内存 | 说明 |
|------|-----------|------|
| MinIO | ~0.5G | |
| PostgreSQL | ~0.5G | 两库共用 |
| Polaris | 1.0G | QUARKUS 限制 |
| Ranger Admin | 1.0G | `ranger_admin_max_heap_size=1g` |
| Kyuubi Server | 1.0G | |
| Spark 引擎（每用户） | 1.5G | driver+executor 各 1g，USER 级共享 |
| 合计峰值 | ~5.5G | 留余量给系统 |

## 4. 实施步骤（写入阶段任务分解）

| # | 任务 | 产出 | 验收 |
|---|------|------|------|
| T1 | 下载补齐 jar：iceberg-spark-runtime-3.5_2.12 **1.12.0**、iceberg-aws-bundle **1.12.0**（lance-spark bundle scala2.12 如有） | `jars/` | jar 存在且校验和/内容检查通过 |
| T2 | 编写 `kyuubi/docker-compose.yml`：zk、kyuubi-server、ranger-admin、ranger-db-init | 编排文件 | `podman-compose config` 通过 |
| T3 | 编写 `assets/kyuubi/entrypoint-kyuubi.sh`：Polaris token + Iceberg/Polaris/Ranger 配置注入 | 启动脚本 | 语法检查通过 |
| T4 | 编写 `assets/ranger/init-ranger-policies.sh`：创建 spark/hive service + 初始策略 | 初始化脚本 | REST API 返回 2xx |
| T5 | 启动基础栈（minio/postgres/polaris/setup_bucket/polaris-setup） | 容器 healthy | curl 8181 健康 |
| T6 | 启动 Ranger 栈并等待 setup 完成 | ranger-admin healthy | :6080 登录 admin/rangerR0cks! |
| T7 | 启动 Kyuubi，beeline 连接执行 DDL/DML/SELECT | 表 lakehouse_catalog.test_ns.kb_test 有数据 | SELECT 返回 |
| T8 | 权限验证：Ranger 建 deny 策略 → 受限用户查询被拒 | 拒绝报错含 Ranger 上下文 | 正反用例各一 |
| T9 | 更新 README 与 .gitignore，提交 git | 文档 | — |

## 5. 关键配置摘要

### Kyuubi (`kyuubi-defaults.conf`)
```properties
kyuubi.frontend.bind.host=0.0.0.0
kyuubi.frontend.protocols=THRIFT_BINARY,REST
kyuubi.authentication=NONE            # 内网演示；用户名走 session 传入
kyuubi.session.engine.share.level=USER
kyuubi.session.engine.spark.main.resource=<无，使用镜像内置 spark>
kyuubi.engine.submit.args.*           # 透传 iceberg/authz jars
spark.sql.catalog.polaris=org.apache.iceberg.spark.SparkCatalog
spark.sql.catalog.polaris.type=rest
spark.sql.catalog.polaris.uri=http://polaris:8181/api/catalog
spark.sql.catalog.polaris.warehouse=lakehouse_catalog
spark.sql.catalog.polaris.credential=root:s3cr3t
spark.sql.catalog.polaris.scope=PRINCIPAL_ROLE:ALL
spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions,\
  org.apache.kyuubi.plugin.spark.authz.ranger.RangerSparkExtension
spark.sql.authorization.enabled=true
spark.authorization.defaultPolicy=DENY
spark.authorization.impl=org.apache.kyuubi.plugin.spark.authz.ranger.RangerSparkAuthorization
spark.kyuubi.authz.syncSecretToHadoopConf=true
```

### Ranger install.properties 覆盖项
```properties
DB_FLAVOR=POSTGRES, db_host=postgres, db_name=rangeradmin
audit_store=none（关闭 Solr，避免额外容器）
policymgr_external_url=http://ranger-admin:6080
RANGER_ADMIN_ROOT=/opt/ranger/admin
```

### Ranger Service 建模（spark type，service name=`lakehouse_spark`）
- 资源层级：`database → table → column`
- 策略示例：用户 `analyst` 仅 SELECT `test_ns.*`；`admin` 全权。

## 6. 风险与对策

| 风险 | 影响 | 对策 |
|------|------|------|
| Ranger 镜像内置 create-ranger-services.py 创建 demo 服务失败 | 容器继续运行但日志报错 | 忽略；用自定义 init 脚本经 REST API 建 service |
| Ranger setup 首次需数分钟 | 启动慢 | healthcheck 宽松 start_period |
| authz 开启后默认 DENY 阻断所有操作 | 无法查询 | 先建 ALLOW 全局策略再收紧 |
| Iceberg 升级到 1.12.0 的兼容性 | 与 Spark 3.5.10、Kyuubi 1.13 AuthZ、Polaris REST 的端到端组合仍需验证 | 已取官方 `iceberg-spark-runtime-3.5_2.12:1.12.0` 与 `iceberg-aws-bundle:1.12.0`；Spark 3.5.10 冒烟测试由升级验证任务执行，Kyuubi AuthZ/Polaris 后续验证 |
| 内存不足 OOM | 服务崩溃 | USER share level + 限制并发；Curvine 不入栈 |
| Kyuubi 镜像 Java21 与 Spark hive-exec 兼容 | 引擎启动失败 | 已验证 spark 镜像 java17；kyuubi server 用自带 jre 仅跑网关 |

## 7. 验收清单（最终交付）

- [ ] beeline -u "jdbc:kyuubi://localhost:10009/" 连接成功
- [ ] 通过 Kyuubi 在 polaris catalog 建 Iceberg 表并 INSERT/SELECT
- [ ] Ranger UI (http://localhost:6080) 可见 spark service 与策略
- [ ] 受限用户在 Ranger 无策略时被 DENY，授权后可查
- [ ] `podman-compose ps` 全栈 healthy；重启后自恢复
- [ ] README 更新，git commit
