# KeycloakEngineGroupMapping

Hadoop `GroupMappingServiceProvider` 插件：把登录用户映射为 **Engine 组**，用于 Kyuubi
`kyuubi.engine.share.level=GROUP` 场景（Kyuubi 通过 Hadoop `Groups` 解析用户组决定 Engine
共享/启动身份）。可选从 **Keycloak Admin REST API** 读取用户的组归属并翻译为 Engine 组。

- 类：`com.lakehouse.kyuubi.group.KeycloakEngineGroupMapping`
  （实现 `org.apache.hadoop.security.GroupMappingServiceProvider` + `org.apache.hadoop.conf.Configurable`）
- 产物：`jars/keycloak-engine-group-mapping-1.0.0.jar`（约 17 KB，仅 4 个 class；**零第三方运行时依赖**，
  只用 JDK 17 `java.net.http` 与 Kyuubi 发行版自带的 `hadoop-client-api`）
- 构建：`bash keycloak-engine-group-mapping/build.sh`（容器内 JDK17，`podman run --pull=never`，不拉镜像）
- 自测：`bash keycloak-engine-group-mapping/test.sh`（容器内离线，假 Keycloak = JDK HttpServer；
  日志 tee 到 `/mnt/STORE/lakehouse-evidence/keycloak-engine-group-mapping.log`，可用 `LOG_FILE=` 覆盖；基线 79 PASS）
- **状态：已于 2026-12-27 集成进运行栈并在活环境验证**（static 模式，所有用户 → `spark`，单个共享引擎）；
  集成细节与验证结果见下文"与 Kyuubi GROUP 共享级别集成"。

## 架构与解析顺序

```
getGroups(user)
  ├─ 用户名严格校验（非法字符/空/../路径穿越 → IOException 拒绝）
  ├─ 1. 静态映射命中 (keycloak.engine.group.static.map)      → 配置的 Engine 组列表
  ├─ 2. mode=keycloak（或 hybrid 且 Keycloak 配置齐全）：
  │     client_credentials 取 token → GET /admin/realms/{realm}/users?username=X&exact=true
  │     → GET /admin/realms/{realm}/users/{id}/groups → 按 keycloak.map 翻译为 Engine 组
  │     · 命中映射            → 映射组（去重、按 Keycloak 返回顺序、主组可置前）
  │     · 有组但无映射/无组    → default（未配置则 [user]）
  │     · 用户不存在           → fallback（未配置则 [user]，脱敏 warning）
  │     · API/网络失败         → [user]（fail-closed，绝不放宽共享；脱敏 warning）
  └─ 3. 其余情况               → default（未配置则 [user]）
```

模式选择（`keycloak.engine.group.mode`，默认 `hybrid`）：

| mode | 行为 |
|------|------|
| `static` | 只查静态映射；未命中用 `default`，否则 `[user]`。**完全不访问网络** |
| `keycloak` | 静态映射仍优先；其余走 Keycloak Admin API。缺任一 Keycloak 连接配置 → 整配置判为无效，安全退化为 `[user]` |
| `hybrid` | 同 keycloak，但 Keycloak 配置不全时自动退化为纯静态+default（记 warning），便于渐进启用 |

当前环境落地：realm `lakehouse` 没有任何 Keycloak group，容器 OS 只有 `spark` 账户/组，所以采用 `static` 模式把
`admin/analyst/hive` 全部映射到 `spark`，并把 `default` 也设为 `spark`（任何其它已认证用户——如 `kyuubi-automation`
服务账号、未来新用户——同样落入这一个引擎，由 Ranger 默认拒绝）。这正是要的效果：Kyuubi 1.13 在 `POST /sessions`
时就立刻拉起引擎，USER 级共享下第 4 个 principal 会把 3g 容器顶爆并让内核 OOM 杀掉随机用户的引擎（已三次复现），
GROUP 级单引擎后同一探测 `oom_kill` 保持 0。

## 配置键

所有键均可写在 Hadoop `Configuration`（core-site.xml / kyuubi-defaults.conf 的 hadoop 前缀注入）
中；未设置时回退到同名环境变量。任何 secret 都不硬编码、不打印。

| Hadoop Configuration 键 | 环境变量 | 默认 | 说明 |
|---|---|---|---|
| `keycloak.engine.group.mode` | `KEYCLOAK_ENGINE_GROUP_MODE` | `hybrid` | `static` \| `keycloak` \| `hybrid` |
| `keycloak.engine.group.default` | `KEYCLOAK_ENGINE_GROUP_DEFAULT` | （无） | 兜底 Engine 组；只取第一个组。当前栈应设 `spark` |
| `keycloak.engine.group.static.map` | `KEYCLOAK_ENGINE_GROUP_STATIC_MAP` | （无） | `user=g[,g...];user2=g...`，分号分隔条目、逗号分隔多组（首个为主组）；用户名大小写不敏感 |
| `keycloak.engine.group.keycloak.map` | `KEYCLOAK_ENGINE_GROUP_KEYCLOAK_MAP` | （无） | `keycloak组名=engine组[,组...];...`（小写比较） |
| `keycloak.engine.group.fallback` | `KEYCLOAK_ENGINE_GROUP_FALLBACK` | （无，即 `[user]`） | mode=keycloak 下“用户不存在/无映射”时的兜底组。**谨慎设置**：会扩大共享 |
| `keycloak.engine.group.url` | `KEYCLOAK_ENGINE_GROUP_URL` | （无） | Keycloak base URL（仅 http/https；http 仅限受信 loopback/容器网） |
| `keycloak.engine.group.realm` | `KEYCLOAK_ENGINE_GROUP_REALM` | （无） | realm 名，如 `lakehouse` |
| `keycloak.engine.group.client.id` | `KEYCLOAK_ENGINE_GROUP_CLIENT_ID` | （无） | confidential client（client credentials） |
| `keycloak.engine.group.client.secret` | `KEYCLOAK_ENGINE_GROUP_CLIENT_SECRET` | （无） | client secret。**不得出现在命令行/日志**；建议经环境变量注入 |
| `keycloak.engine.group.cache.seconds` | `KEYCLOAK_ENGINE_GROUP_CACHE_SECONDS` | `300` | token 缓存上限（实际=min(此值,服务端 expires_in)-安全余量） |
| `keycloak.engine.group.user.cache.seconds` | `KEYCLOAK_ENGINE_GROUP_USER_CACHE_SECONDS` | `60` | 每用户组缓存 TTL；`0` 表示禁用用户组缓存（token 缓存仍生效） |
| `keycloak.engine.group.http.timeout.seconds` | `KEYCLOAK_ENGINE_GROUP_HTTP_TIMEOUT_SECONDS` | `5` | connect+request 超时 |
| `keycloak.engine.group.token.safety.margin.seconds` | `KEYCLOAK_ENGINE_GROUP_TOKEN_SAFETY_MARGIN_SECONDS` | `30` | token 提前过期余量 |

校验规则：Engine 组名必须匹配 `[A-Za-z][A-Za-z0-9._-]{0,63}`（Linux 组名 + Kyuubi 用户名习惯的交集）；
用户名必须匹配 `[A-Za-z0-9._@$][A-Za-z0-9._@$-]{0,63}` 且非 `.`/`..`——空格、`/`、`\`、`;`、`|`、`$()`、
非 ASCII、超长、以 `-` 开头等一律抛 `IOException` 拒绝。URL 参数全部 `URLEncoder` 编码，用户查询带
`exact=true` 并在客户端再按 `username` 字段精确比对。

## 与 Kyuubi GROUP 共享级别集成（已于 2026-12-27 完成并验证）

实际落地方式（与早期"建议步骤"的差别已标注）：

1. **JAR 必须挂两处，不能只挂 `/opt/kyuubi/jars/`**。Server 的 classpath 是 `/opt/kyuubi/jars/*`（`bin/kyuubi`
   只 glob 这里），而引擎是 `spark-submit`，classpath 是 `/opt/spark/jars/*` + 引擎主 JAR，二者不相交。
   Server 用本插件解析 primary group 决定路由；**引擎侧也会用到它**——Kyuubi AuthZ 的
   `AccessRequest.apply` 每条语句都调 `user.getGroupNames`，而 `SparkProcessBuilder.convertConfigKey` 会把
   `hadoop.security.group.mapping` 原样下发到引擎。只挂 Server 那一份，引擎每条 SQL 都会
   `ClassNotFoundException`。当前 `kyuubi/docker-compose.yml` 的 `kyuubi` 服务：
   ```yaml
   - ../jars/keycloak-engine-group-mapping-1.0.0.jar:/opt/kyuubi/jars/keycloak-engine-group-mapping-1.0.0.jar:ro
   - ../jars/keycloak-engine-group-mapping-1.0.0.jar:/opt/spark/jars/keycloak-engine-group-mapping-1.0.0.jar:ro
   ```
   `kyuubi-server/up.sh` 在 `share.level=GROUP` 时 preflight 检查该 JAR 是否存在。
2. `assets/kyuubi/kyuubi-defaults.conf` 只放两行（Server 侧 Hadoop Configuration 来源）：
   ```properties
   kyuubi.engine.share.level=GROUP
   hadoop.security.group.mapping=com.lakehouse.kyuubi.group.KeycloakEngineGroupMapping
   ```
3. 插件自身的三个配置经 Compose **环境变量**注入（不是 `kyuubi-defaults.conf`）：
   ```yaml
   KEYCLOAK_ENGINE_GROUP_MODE: "static"
   KEYCLOAK_ENGINE_GROUP_STATIC_MAP: "admin=spark;analyst=spark;hive=spark"
   KEYCLOAK_ENGINE_GROUP_DEFAULT: "spark"
   ```
   原因：环境变量对同容器的 Server 与 Engine 同时可见；而 `keycloak.engine.group.*` 键若写在 `kyuubi-defaults.conf`，
   到引擎时会变成 `spark.keycloak.engine.group.*`，到不了引擎的 Hadoop Configuration（下文"Engine 侧"要点）。
   插件解析顺序是 Hadoop conf 键优先、为空回退同名环境变量，所以两侧都走环境变量、行为一致。
   要点：
   - 认证配置（`kyuubi.authentication=CUSTOM` + Keycloak Bearer provider）保持现状不动。
   - **Kyuubi 1.13 GROUP 语义**（已核对 `/mnt/STORE/kyuubi` v1.13.0 源码）：
     `EngineRef.routingUser = groupProvider.primaryGroup(sessionUser, conf)`，默认
     `kyuubi.session.group.provider=hadoop` → `HadoopGroupProvider` 经
     `UserGroupInformation.createRemoteUser(user).getGroupNames()` 调用本插件；该组名成为
     Engine 的 **Spark proxy user**（`--proxy-user <routingUser>`，实测 `--proxy-user spark`），
     引擎空间按 primary group 命名（实测 `/opt/kyuubi/work/spark/`）。**不是 Linux setgid**。
   - 映射目标为 `spark`：与现有引擎运行身份一致（当前容器只有 `spark` OS 账户）。注意：
     Ranger PDP 的 `X-Forwarded-User: spark` 是 Kyuubi/Spark 调 PDP 的**入站服务认证头**，不是
     Ranger 授权用户；Ranger 授权用户由 Kyuubi AuthZ 从当前 SQL session 的
     `kyuubi.session.user`（线程级 local property，每条语句前设置、结束后清空）取得，仍是 Keycloak 用户。
     因此把组映射到 `spark` **不会改变 Ranger 按用户授予的策略**。
   - `kyuubi.engine.user.isolated.spark.session` 默认 `true`：GROUP 下每个 Kyuubi 会话仍是独立 SparkSession，
     temp view / SQL conf / 当前库按会话隔离；跨用户共享的只有 SparkContext 级状态（`CACHE TABLE`、`global_temp`）。
   - **Server 侧生效链路**（已核对 Kyuubi 1.13 源码）：`KyuubiServer` 启动时执行
     `KyuubiHadoopUtils.newHadoopConf(conf)`，把 `kyuubi-defaults.conf` 中所有键写入 Hadoop Configuration，
     并调用 `UserGroupInformation.setConfiguration`；`EngineRef` 随后用 `HadoopGroupProvider`（UGI）解析 primary group。
   - **Engine 侧**：`SparkProcessBuilder` 把 `hadoop.*` 键转成 `spark.hadoop.hadoop.*` 下发，
     其它非 `spark.`/`hadoop.` 前缀键会变成 `spark.<key>`；因此 `keycloak.engine.group.*` 不会
     以原名自动进入 Engine 的 Hadoop Configuration——这正是改用环境变量的原因。
4. **活环境验证（2026-12-27，lead 独立复核，证据 `/mnt/STORE/lakehouse-evidence/`）**：
   - `kyuubi-server/verify.sh` PASS=50（K12a 组目录 `spark`、K12d 恰 1 个引擎且 `--proxy-user spark`）；
     删除重建 / 幂等重跑 / 单容器重启后均如此。
   - lead 脚本 91 PASS / 0 FAIL，`oom_kill` 全程 0：跨用户 `CACHE TABLE` 双向、`global_temp` 视图、
     会话 temp view、SQL conf、3 客户端 54 条并发语句身份与脱敏均未串；第 4 个 principal 开会话不再触发 OOM。
   - 容器内存由三引擎 90.6% 降到单引擎 48%–58%。
5. 调试 CLI（不进生产路径）：
   ```bash
   java -cp "jars/keycloak-engine-group-mapping-1.0.0.jar:/opt/kyuubi/jars/*" \
     com.lakehouse.kyuubi.group.KeycloakEngineGroupMapping admin analyst
   ```
   输出 `user -> g1,g2`；非法用户名报错退出。

## Keycloak Admin API 权限要求（按本机 Keycloak 26.8.4 角色清单核对）

mode=keycloak 需要 client credentials 对应的服务账号在 realm `lakehouse` 的
`realm-management` 客户端上具备：

- `view-users`（查询/枚举用户，覆盖 `GET /users?username=&exact=true`）
- `query-groups`（查询组/组成员关系，覆盖 `GET /users/{id}/groups`）

说明：本机 `realm-management` 客户端的实际角色清单中**没有 `view-groups`**，与组查询相关的是
`query-groups`；`GET /users?username=...` 与 `GET /users/{id}/groups` 的组合仍建议在授权后用活环境
回归确认。当前 `kyuubi-automation` 服务账号的 realm roles 只有
`default-roles-lakehouse`（复合角色展开可能含 `offline_access`/`uma_authorization`），**没有**
`realm-management:view-users`/`query-groups`，直接调 Admin API 返回 401。因此启用 Keycloak 模式前
需由管理员把这两个角色授予专用服务账号
（建议新建 `engine-group-mapper` client 而非复用 automation client），例如：

```bash
# 伪代码：Admin REST 授权（需要 bootstrap admin token，本文档不含任何 secret）
POST /admin/realms/lakehouse/users/{svc-id}/role-mappings/clients/{realm-management-id}
[{"id":"<realm-management role view-users>"},{"id":"<... query-groups>"}]
```

不要使用 master realm 管理员凭据；不要给该 client 任何管理类角色（manage-users 等）。

## 测试

`bash test.sh` 在 `localhost/kyuubi-spark:1.13.0` 容器内离线编译并运行
`KeycloakEngineGroupMappingSelfTest`（JDK HttpServer 假 Keycloak，127.0.0.1:18099），
**基线 PASS=79 / FAIL=0**，覆盖：

- 接口契约：`GroupMappingServiceProvider`/`Configurable` instanceof、`getConf`、`refresh`、
  `cacheGroupsRefresh`（清缓存强制重取）、`cacheGroupsAdd`（按接口语义 no-op）
- 静态模式：单组/多组顺序/大小写不敏感/未知用户回退
- hybrid：静态命中优先且不发起 HTTP；非静态用户走 Keycloak
- 默认组优先级；Keycloak 模式映射、多组顺序去重、未映射组→默认组、零组→默认组
- 未知用户→`[user]`（含近似名不误配）；users API 500→`[user]` 并可恢复；token endpoint 500→`[user]` 并可恢复
- 缓存命中不重复调用、token 复用、TTL 过期重取
- 非法用户名（穿越/空格/管道/命令替换/非 ASCII/`..`/超长/前导 `-`/空/null）全部拒绝
- URL 编码（`svc$a@bc` → `username=svc%24a%40bc`）与 `exact=true`
- 秘密不泄漏：错误消息 redact `client_secret=`/Bearer token；日志路径不含 secret
- 坏配置（非法 mode/缺 URL/畸形 map/非法组名/非数字 TTL）→ 安全退化不崩溃
- 并发 8 线程 × 50 次结果一致、无异常

另有容器内 JAR 冒烟（main() 入口、env 回退、core-site.xml 加载、不可达 Keycloak fail-closed），
记录于本报告。

## 已知限制

- **Keycloak 组 ≠ Ranger 权限**。本模块只影响 Engine 共享分组；Ranger 策略仍按用户名授予，
  不会因组映射而变化。
- session user 仍来自 Keycloak Bearer token 的 `preferred_username`，与本映射无关；
  `kyuubi.session.user.sign.enabled` 曾因 Kyuubi 1.13 的引擎启动缺陷（AuthZ `Invalid user identifier [null]`）
  被关闭，该问题已于 2026-12-27 以纯配置 workaround（init SQL 钉空 + ignore list 通配）在 `kyuubi-defaults.conf`
  中解决并启用，同样与本模块无关（见 AGENTS.md 第 4 节）。
- Keycloak 模式假设 Admin REST 可达且服务账号已授 `view-users`/`query-groups`；当前 realm 无组、
  `kyuubi-automation` 无该角色，故当前只能跑 static 模式（这是设计内状态）。
- token 失效（服务端撤销）后最长一个 TTL 窗口内可能收到 401→按失败回退 `[user]`；已做 401/403
  主动清 token 缓存缓解。
- 组缓存无逐用户后台刷新；依赖 Hadoop `Groups` 外层缓存 + 本模块 TTL。
- HTTP 明文仅限本机 loopback/容器网；生产必须 https（本模块不校验证书之外的通道安全）。
- 已在活 Kyuubi 容器上端到端切到 GROUP 级共享并验证（2026-12-27，见上文集成段第 4 点）；回滚到 USER 级的步骤见
  AGENTS.md 第 3.3 节（回滚会重新引入第 4 principal OOM 问题）。
