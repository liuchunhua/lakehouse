# Keycloak + Kyuubi REST-only 认证接入方案（2026-12-26）

> 状态：**已实现并通过验收**（实现子代理 + lead 独立复核，2026-12-26）。本文档是当前运行态的设计记录与运行手册补充；历史 NONE/Thrift 阶段的验收结果保留在 [kyuubi-spark-deploy-plan.md](./kyuubi-spark-deploy-plan.md) 第 12 节，属历史记录。
>
> **2026-12-27 更新**：(1) Spark 引擎由 USER 级（每用户一个）改为 **GROUP 级共享**（所有用户 → 组 `spark` → 单引擎），起因是第 4 个 principal 必 OOM 的实证，设计与验证见第 10.5 节；(2) 证据目录由 `/tmp` 迁至 `/mnt/STORE/lakehouse-evidence/`，本文第 10.1–10.4 节引用的 `/tmp` 路径是**历史记录**，文件已在主机重启后丢失（见第 12 节）；(3) `keycloak/up.sh` 冷启动 JWKS 检查已修复；(4) 按用户要求，column mask 类型由 `MASK_HASH` 改为 `MASK_SHOW_FIRST_4`（见 10.6），同一轮重新验收仍为 **verify 50 / lead 91**。
>
> 范围：为现有 `lakehouse_kyuubi` 栈新增 **Keycloak 26.8.4 认证层**（复用现有 PostgreSQL），并把 Kyuubi 从 `authentication=NONE` + Thrift(10009)/REST(10099) 双前端，改为 **REST-only（仅 10099）+ Keycloak Bearer（`authentication=CUSTOM`）** 模式。不改动 MinIO/PostgreSQL/Polaris/Ranger 的运行配置、策略与数据。
>
> **本地开发边界（仍然成立）**：Keycloak 与 Kyuubi REST 均为 **loopback HTTP**（`127.0.0.1:8080` / `127.0.0.1:10099`），无 TLS；realm `sslRequired=none`；本地 CLI 使用 Direct Access Grants。这些只在“单主机、端口不出网”的前提下可接受，**不是生产部署**。生产化要求见第 11 节。

## 1. 目标与变化摘要

| 维度 | 旧状态（NONE/Thrift 阶段，历史） | 当前状态（本方案） |
|------|----------------------------------|--------------------|
| Kyuubi 前端 | Thrift `10009` + REST `10099`，beeline 可用 | **REST-only `10099`**；Thrift 10009 已从 Compose 移除，主机无监听（verify K1c） |
| 认证 | `authentication=NONE`，客户端自报用户名 | `authentication=CUSTOM` + Bearer-only provider（Keycloak JWT 验签）；无 token/坏 token/Basic 一律拒绝 |
| 身份来源 | 无 | Keycloak 26.8.4，realm `lakehouse`，用户 `admin`/`analyst`/`hive` |
| 管理端点 | 无区分 | `kyuubi.server.administrators=admin`；非管理员访问 `/admin/sessions` 得 403 |
| PostgreSQL | 库 `POLARIS`、`ranger` | 追加独立库/角色 `keycloak`（不动其余两库；无新数据卷） |
| 客户端工具 | beeline / `podman exec` | `kyuubi-server/rest_sql.py`（stdlib REST 客户端）、`kyuubi-query` skill 2.0.0（Bearer 版） |
| 授权（Ranger） | 5 条 `lh-*` + 6 条默认（public 已收紧） | **不变**；本轮验证 analyst/admin/hive 权限与旧策略完全一致 |

目标：

1. 引入本机 Keycloak 作为唯一身份源，Kyuubi 只接受该 realm 签发的、面向 `kyuubi` audience 的 Bearer access token。
2. 消除“任意声明用户名”的 NONE 认证面与 Thrift 二进制前端，缩小攻击面（仅 loopback REST）。
3. 保持 Ranger 授权链路、数据、策略与基础层完全不动；所有变更可幂等重放。
4. 提供幂等的启动/配置/token helper 脚本与自动化验收（verify.sh KA/K 系列 + lead 独立检查）。

不在范围：TLS 反向代理、Keycloak 数据库备份、Keycloak 控制台加固、生产级浏览器/设备流端到端实测、token 即时撤销（introspection）、Keycloak 组/角色到 Ranger 的映射（见第 11 节）。

## 2. 架构

```
本机客户端
  │  bash keycloak/get-token.sh <user>          （Direct Access Grants，仅本地开发）
  ▼
Keycloak 26.8.4  ◄── lakehouse_kyuubi_keycloak_1（docker.1ms.run/keycloak/keycloak:26.8.4, 1g）
  │  realm lakehouse；issuer http://127.0.0.1:8080/realms/lakehouse
  │  JWKS   http://keycloak:8080/realms/lakehouse/protocol/openid-connect/certs（容器网内）
  │  数据库 postgres:5432/keycloak（复用现有 PostgreSQL，独立库/角色）
  │
  │  Authorization: Bearer <JWT>
  ▼
Kyuubi Server 1.13.0（REST-only :10099，仅 127.0.0.1）
  │  authentication=CUSTOM
  │  kyuubi.authentication.custom.bearer.class=com.lakehouse.kyuubi.auth.KeycloakBearerProvider
  │    → RS256 验签（JWKS）、iss/aud/azp/typ/exp/nbf 校验 → Principal = preferred_username
  │    → primary group = KeycloakEngineGroupMapping(static) → 一律 `spark`
  ├── 单个共享 Spark Engine（GROUP 级，组 spark；admin/analyst/hive/服务账号全部复用）
  │       └── Iceberg 1.12 + Kyuubi AuthZ 1.13 → Ranger PDP :6500（策略不变）
  └── Polaris REST :8181 → PostgreSQL/MinIO（不变）
```

要点：

- **会话用户即 token 主体**：Kyuubi 的 session user 来自 Keycloak JWT 的 `preferred_username`，不再是客户端自报字符串；Ranger 授权继续按该用户评估。GROUP 共享下这一点不变：引擎内每条语句由线程级 `kyuubi.session.user` 决定授权身份（第 10.5 节）。
- **Bearer-only**：未设置 `kyuubi.authentication.custom.class`（Basic 类），REST 前端只注册 Bearer handler；HTTP Basic 请求返回 401（verify KA3）。
- **issuer/JWKS 分裂**：token 验签的 `iss` 固定为宿主地址 `http://127.0.0.1:8080/realms/lakehouse`（canonical issuer），而 Kyuubi 取 JWKS 走容器网名 `http://keycloak:8080/...`。通过 `KC_HOSTNAME=http://127.0.0.1:8080` + `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true` 实现；Kyuubi 容器内拉取 JWKS 已实测成功（2 keys，2026-12-27 复测）。
- Ranger Admin 服务定义里的 `jdbc.url=jdbc:hive2://kyuubi:10009/default` 仅是展示元数据，PDP 从不连接它；10009 移除不影响授权链路（已在 lead 复核中确认）。

## 3. 关键设计决策

| # | 决策 | 采用 | 理由 |
|---|------|------|------|
| A1 | 身份源 | Keycloak 26.8.4（`docker.1ms.run/keycloak/keycloak:26.8.4`） | OIDC 标准实现、支持 PostgreSQL 18.x；镜像经批准的 1ms.run 镜像站拉取（quay.io 直连与 Docker Hub 路径先后受限，见证据 `01/03/04/05-*-pull.log`；1ms 曾出现上游限流 `toomanyrequests`，重试后成功） |
| A2 | 前端协议 | **REST-only**，删除 Thrift 10009 | Kyuubi 1.13 REST 支持自定义 Bearer 认证且便于 stdlib 客户端/负向测试；去掉二进制前端直接消除 NONE 时代的最大攻击面。代价：Kyuubi 1.13 REST 官方标记 experimental（第 11 节） |
| A3 | 认证方式 | `authentication=CUSTOM` + `custom.bearer.class`，不设 Basic 类 | Kyuubi 1.13 无原生 OIDC/JWT 认证器；CUSTOM Bearer 是唯一能纯 Bearer 化的官方挂点。不配 Basic 类 ⇒ REST 只注册 Bearer handler |
| A4 | Provider 形态 | 仓库内插件模块 `kyuubi-auth-keycloak/`（零额外运行时依赖） | 用 JDK17 + Kyuubi 自带 Jackson 编译；不引入 Nimbus/jose 等新 JAR，避免与发行包冲突；JAR 挂载 `/opt/kyuubi/jars/`（`bin/kyuubi` 自动 glob 上 classpath） |
| A5 | PG 复用 | 现有 postgres 容器新建独立 `keycloak` 库 + `keycloak` 角色 | 与 `ranger` 同样模式：不新增容器/卷；`up.sh` 幂等 CREATE IF NOT EXISTS 语义，绝不 DROP；`POLARIS`/`ranger` 未触碰（`/tmp/keycloak-deploy/databases-after.txt`） |
| A6 | 客户端拓扑 | `kyuubi-rest`（public，PKCE+Device 属性）、`kyuubi-local-cli`（confidential，Direct Grant，仅开发）、`kyuubi-automation`（confidential，client-credentials） | 交互式应用应走授权码/PKCE；本地脚本无法起浏览器才用 Direct Grant，并显式限定 client；自动化用 CC grant。provider 同时校验 `azp ∈ {三个 client}` 与 `aud ∋ kyuubi` |
| A7 | 口令管理 | `keycloak/up.sh` 首跑生成 `keycloak/.secrets.env`（0600，Git 忽略）；`setup.py` 每次把本地用户口令同步为该文件值 | 无硬编码口令入 Git；重复执行幂等（用户口令以 `.secrets.env` 为准重置，token helper 恒可用）；文档与日志均不打印值 |
| A8 | session user sign | **已启用**（2026-12-27 晚；`kyuubi.session.user.sign.enabled=true` + 4 个 init SQL 键钉空 + ignore list 10 个 `.*` 通配项） | 此前开启后引擎启动失败 `Invalid user identifier [null]`：引擎默认启动 SQL（`kyuubi.engine.initialize.sql=SHOW DATABASES`）在创建 SparkSession 时执行、不在任何语句上下文里，AuthZ 直接拒绝。纯配置 workaround 已实测生效（10.7），verify K12c 守护。边界：签名不是引擎认证，直连引擎并自带密钥对的客户端可通过（第 11 节第 2 条） |
| A9 | 管理端点 | `kyuubi.server.administrators=admin` | CUSTOM 模式下 admins 判定基于认证后的用户名；只有 admin token 可调 `/admin/sessions`（KA6a=200、KA6b analyst=403、automation service-account=403） |

## 4. Keycloak 配置（realm `lakehouse`）

由 `keycloak/setup.py` 幂等确保（Admin REST API，bootstrap admin 凭据来自 `.keycloak.env`，值不入文档）：

- **Realm**：`lakehouse`；`registrationAllowed=false`（禁自助注册）；`sslRequired=none` —— 仅因服务绑定 `127.0.0.1` 且走 HTTP，这是**本地开发例外**，生产必须恢复 `external/all` + HTTPS。
- **用户**：`admin`、`analyst`、`hive`（与 Ranger 身份同名）；口令由 `up.sh` 生成于 `.secrets.env`，`setup.py` 每次 reset-password 同步。
- **Clients**：

| client | 类型 | 启用的 grant | 用途 |
|--------|------|--------------|------|
| `kyuubi-rest` | public | Authorization Code + PKCE（`pkce.code.challenge.method=S256`，redirect `http://127.0.0.1:8765/callback`）；Device Code 属性已置 `true` | 真实交互式客户端。**注意：PKCE/Device 流程未在浏览器/设备上端到端实测**（见第 11 节） |
| `kyuubi-local-cli` | confidential | **Direct Access Grants（仅本机开发/测试）** | `get-token.sh <user>` 使用；生产必须禁用 |
| `kyuubi-automation` | confidential | Client Credentials（service account） | CI/自动化；主体为 `service-account-kyuubi-automation` |

- **Audience mapper**：三个 client 均有 `kyuubi-audience`（`oidc-audience-mapper`，`included.custom.audience=kyuubi`），access token 的 `aud` 含 `kyuubi`（实测 admin token：`aud=['kyuubi','account'] azp=kyuubi-local-cli typ=Bearer`，`/tmp/keycloak-deploy/setup.log`）。
- **主机名/issuer**：`KC_HOSTNAME=http://127.0.0.1:8080`、`KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true`；`start-dev --http-port 8080`（dev profile，DB schema 自动迁移）。管理端口 9000 仅容器内（主机 9000 归 MinIO），8443 未发布。
- **内存**：Compose `mem_limit: 1g`；healthcheck TCP 探 8080。

## 5. PostgreSQL 复用与数据边界

- 新角色 `keycloak`（LOGIN）与新库 `keycloak`（OWNER keycloak），由 `keycloak/up.sh` 通过 `podman exec ... psql` 增量创建，幂等且从不 DROP。
- 证据：`/tmp/keycloak-deploy/pg-role.log`、`pg-db.log`、`databases-after.txt`（`POLARIS` / `keycloak` / `ranger` 三库并存）；`02-pg-before.txt` 为变更前快照。
- 无新数据卷：Compose `volumes:` 仍只有 `minio-data`、`postgres-data`（verify K15e）。Keycloak 数据落在现有 postgres 卷内。
- `POLARIS`、`ranger` 库与其角色全程未修改；基础层/Ranger/Kyuubi 容器未被 Keycloak 层重启（`/tmp/keycloak-deploy/kyuubi-untouched.txt`：Kyuubi StartedAt 前后一致）。

## 6. Kyuubi REST-only 配置

### 6.1 Compose（`kyuubi/docker-compose.yml`）

- `kyuubi` 服务端口仅剩 `127.0.0.1:10099->10099`（10009 已删除；主机无 10009 监听，verify K1c/K1d）。
- 注入 provider 环境变量：`KEYCLOAK_ISSUER`、`KEYCLOAK_JWKS_URI`、`KEYCLOAK_AUDIENCE=kyuubi`、`KEYCLOAK_ALLOWED_AZP=kyuubi-rest,kyuubi-local-cli,kyuubi-automation`。
- 新增只读挂载 `../jars/kyuubi-auth-keycloak-1.0.0.jar:/opt/kyuubi/jars/...:ro`；healthcheck 改为 TCP 探 10099。
- 新增 `keycloak` 服务（第 2/4 节所述）。仍**无跨服务 depends_on**、无新卷。

### 6.2 `assets/kyuubi/kyuubi-defaults.conf`（关键项）

```properties
kyuubi.frontend.protocols=REST
kyuubi.frontend.rest.bind.port=10099        # Thrift 段整体移除
kyuubi.authentication=CUSTOM
kyuubi.authentication.custom.bearer.class=com.lakehouse.kyuubi.auth.KeycloakBearerProvider
kyuubi.server.administrators=admin
# kyuubi.authentication.custom.class（Basic）刻意不设置 → Bearer-only
# 会话用户签名（2026-12-27 晚启用）——必须与下面 4 个空 init SQL 键一起存在，见 A8 / 10.7
kyuubi.session.user.sign.enabled=true
kyuubi.engine.initialize.sql=
kyuubi.engine.spark.initialize.sql=
kyuubi.engine.session.initialize.sql=
kyuubi.session.engine.spark.initialize.sql=
kyuubi.engine.share.level=GROUP                                    # 2026-12-27 起（原 USER）
hadoop.security.group.mapping=com.lakehouse.kyuubi.group.KeycloakEngineGroupMapping
```

其余（`PT10M` 空闲 TTL、Spark/Iceberg/AuthZ/Polaris 参数）与旧方案一致，未变；`kyuubi.session.conf.ignore.list` 在原 6 个资源键之后追加了保护签名开关与 init SQL 键的 10 个 `.*` 前缀通配项（10.7），`kyuubi.session.conf.restrict.list` 未变。组映射插件自身的配置（`KEYCLOAK_ENGINE_GROUP_MODE=static`、`STATIC_MAP`、`DEFAULT=spark`）写在 Compose 环境变量里——Server 与 Engine 同容器，只有环境变量能同时到达二者（详见 AGENTS.md 第 2 节）。

## 7. 认证 provider（`kyuubi-auth-keycloak/`）

`com.lakehouse.kyuubi.auth.KeycloakBearerProvider` 实现 Kyuubi `TokenAuthenticationProvider`：

- **校验链**（全部失败即拒绝，fail-closed；缺任一必需环境变量亦拒绝）：RS256 签名（realm JWKS）→ `iss` 精确匹配 → `aud ∋ kyuubi`（数组/字符串两种形态）→ `azp ∈ KEYCLOAK_ALLOWED_AZP` → `typ=Bearer`（拒 ID token/refresh token/缺 typ）→ `exp`/`nbf`（默认 60s skew）→ 用户名 claim（默认 `preferred_username`，拒绝缺失/含空白/路径穿越样式）。
- **JWKS 缓存**：Kyuubi 每请求新建 provider 实例，故按 URI 静态缓存密钥集（默认 300s）；未知 `kid` 触发限速刷新，支持 Keycloak 密钥轮换。
- **卫生**：token、口令、client secret 绝不进日志或错误消息；错误只带类别（如 `Invalid token signature`）。
- **构建/测试**：宿主机无 Java；`build.sh` 用本地 `localhost/kyuubi-spark:1.13.0` 镜像内 JDK17 `javac --release 17 -Xlint:all -Werror` 编译，产物 `jars/kyuubi-auth-keycloak-1.0.0.jar`（Git 忽略）。`test.sh` 在容器内起自签 JWKS 假端点做 20 项离线自测（好 token×2、service-account、坏签名、畸形、`alg=none`、`alg=HS256`、过期、未到 nbf、错 iss、错 aud、错 azp、缺 typ、ID typ、refresh typ、缺用户名、穿越用户名、缺 exp、未知 kid、篡改 payload）——**SELFTEST_RESULT=PASS passed=20 failed=0**（`/tmp/auth-selftest.log`）。端到端真实 Keycloak token 验证由 `keycloak/up.sh` + `kyuubi-server/verify.sh` KA 系列完成。
- **限制**：仅 RS256（ES256/PS256 拒绝）；本地验签无 introspection/即时撤销——被禁用用户的短时效 token 到期前仍有效。

## 8. 客户端与脚本

| 入口 | 说明 |
|------|------|
| `keycloak/up.sh` | 幂等：生成/加载 secrets → 确保 PG 库/角色 → 只启动 `keycloak` 服务 → 等就绪 → `setup.py` → 验 JWKS（Kyuubi 在运行则 exec 进容器取；**冷启动时用同 Compose 网络的一次性 curl 容器**，2026-12-27 修复）→ token helper 冒烟 → 断言 Kyuubi 未被重启。不启动/重启其它层，从不 `podman-compose down`，不拉镜像（需先手工 pull，见其报错提示） |
| `keycloak/setup.py` | 仅标准库；realm/clients/users/audience mapper 幂等 ensure；口令同步自 `.secrets.env`；结束时实际取 admin/analyst/hive/automation token 并解码校验 claims（不打印 token 值） |
| `keycloak/get-token.sh` + `get_token.py` | `bash keycloak/get-token.sh <admin\|analyst\|hive>`（Direct Grant via `kyuubi-local-cli`）或 `--client-credentials kyuubi-automation`；token 只出 stdout，口令/secret 永不打印 |
| `kyuubi-server/rest_sql.py` | 仓库内 stdlib-only REST SQL 客户端：`POST /sessions → statement → event 轮询 → rowset → close`；多语句按顶层分号拆分、单 session 顺序执行（seed 即此方式）；token 来源优先级 `--token-file > $KYUUBI_TOKEN_FILE > $KYUUBI_TOKEN > --token-stdin`；`--allow-anon` 仅供负向认证测试；退出码 0/1/2/3 = 成功/服务端拒绝/本地用法错误/不可达；输出与错误中 token 一律 redact |
| `kyuubi-server/up.sh` | preflight 增加 Keycloak 容器与 auth JAR 检查 → build（`--pull=never`）→ up → 等 10099 → **admin token 过 REST 跑 `SELECT 1`** → REST seed → verify → healthcheck。token 经 0600 临时文件传递，不落日志 |
| `kyuubi-server/verify.sh` | REST + Bearer 验收（KA + K1–K15，50 项；K12a/K12d 断言 GROUP 级单引擎），无任何 beeline/10009 |
| `kyuubi-query` skill（2.0.0，`~/.agents/skills/kyuubi-query`） | 已改造为 Keycloak Bearer + REST-only；token 经 `KYUUBI_TOKEN`/`KYUUBI_TOKEN_FILE`/`token=`；旧版备份 `/tmp/kyuubi-query-skill-backup-keycloak-20261226T221637` |

典型用法（不含任何口令值）：

```bash
cd /mnt/STORE/lakehouse
bash keycloak/up.sh                                   # 幂等
TOK=$(mktemp); chmod 600 "$TOK"
bash keycloak/get-token.sh analyst > "$TOK"           # token 只进文件
python3 -B kyuubi-server/rest_sql.py --token-file "$TOK" \
  "SELECT id, name FROM analytics.customers LIMIT 5"
rm -f "$TOK"
```

## 9. 启动顺序与运行手册

```bash
cd /mnt/STORE/lakehouse
bash kyuubi/up.sh            # 基础层：MinIO/PostgreSQL/Polaris
bash keycloak/up.sh          # Keycloak 层（PG 库/角色、realm、token 冒烟）
bash ranger/up.sh            # Ranger Admin/PDP + 策略 setup/verify
bash kyuubi-server/up.sh     # 构建/启动 Kyuubi（REST-only），Bearer 种子与 verify
```

- 前置：Keycloak 镜像需已存在（一次性 `podman pull docker.1ms.run/keycloak/keycloak:26.8.4`，属批准镜像站，需用户授权拉取）。
- `keycloak/up.sh` 不重启 Kyuubi：若 Kyuubi 已在跑旧配置，改配置后须 `bash kyuubi-server/up.sh`（compose up 会重建该容器）使其生效。
- Secret 文件：`keycloak/.secrets.env`、`keycloak/.keycloak.env`（均 0600、Git 忽略；后者由前者再生）。**任何命令/日志/文档不得打印其值。**
- 停止/重启仍只针对具体容器；禁止项目级 `podman-compose down`。Keycloak 容器可单独 `podman rm -f lakehouse_kyuubi_keycloak_1` 后 `bash keycloak/up.sh` 恢复（数据在 PG `keycloak` 库中）。

## 10. 验收结果与证据（2026-12-26）

### 10.1 实现侧

- `bash kyuubi-auth-keycloak/test.sh`：20/20 PASS（`/tmp/auth-selftest.log`）。
- `bash keycloak/up.sh`（二次运行，幂等）：exit 0；realm/clients/users updated（非 created）、三类 token claims 校验通过、Kyuubi 容器 JWKS OK（2 keys）、Kyuubi StartedAt 前后一致（`/tmp/keycloak-up-lead2.log`、`/tmp/keycloak-deploy/`）。
- `bash kyuubi-server/up.sh` 端到端：exit 0（build 2s / seed 1s / verify 7s；`/tmp/kyuubi-auth-lead-verify/up-final.log`）。
- `bash kyuubi-server/verify.sh`：**PASS=49 FAIL=0 WARN=0**（`/tmp/kyuubi-spark-deploy/verify.log`，2026-12-26T22:44；2026-12-27 列脱敏后复跑见 10.4）。要点：
  - KA1 无 Authorization → HTTP 401；KA2 垃圾 Bearer → 403；KA3 Basic → 401（Bearer-only）；KA4 篡改签名 → 403。
  - KA5 admin/analyst token 的 `current_user()` 等于 token 主体；KA6a admin `/admin/sessions` 200、KA6b analyst 403。
  - K1c 主机无 10009 监听；K1d 10099 仅 127.0.0.1；K1b2 Keycloak 容器 healthy。
  - K3 数据仍 3/2/2 行；K6–K11 analyst/hive 授权行为与旧策略一致（当时为列 deny、finance 拒绝、写拒绝、`_any` USE/SHOW 过滤、hive 默认拒绝；2026-12-27 起 email 改为 `MASK_HASH`，见 10.4）；K13 配置绕过尝试后脱敏/拒绝仍生效（K13-2 的 `SET` 被接受但 email 仍为 `MASK_HASH`；K13-3 的 `SET` 被拒）；K12c 断言 session sign 保持禁用；K15 边界（11 条策略/5 条 lh-*、无 Solr、卷不变、git 无 staged）。

### 10.2 lead 独立复核

- `/tmp/kyuubi-auth-lead-verify/lead-checks2.log`：**LEAD_CHECKS_RESULT=PASS passed=27 failed=0**（不复用实现方断言）。覆盖匿名 401、无效/篡改 token 403、Basic 401、**master realm token 因 iss/azp 被拒（403）**、admin/analyst/hive/automation 各身份的管理端点与 SQL 权限矩阵、analyst email 列拒绝（当时行为；2026-12-27 已改为 `MASK_HASH`，见 10.4）、`USE finance` 拒绝、测试后数据完好（customers/write_probe 行数不变）。
- skill live 验证：admin/analyst/missing-token/manage_sessions 场景通过（`/tmp/kyuubi-auth-lead-verify/skill-*.out/.err`）。
- 端口/边界：10099、8080 仅 loopback；无 10009。

### 10.3 最终复跑（lead，幂等与单容器重启）

- `bash keycloak/up.sh` 再次运行：exit 0；Keycloak 与 Kyuubi 容器 `StartedAt` 前后均不变；三类用户 token、JWKS、healthcheck 通过（`/tmp/keycloak-up-final.log`）。
- 分别执行 `podman restart lakehouse_kyuubi_keycloak_1` 与 `podman restart lakehouse_kyuubi_kyuubi_1`（只重启单容器，未执行项目级 down）：恢复后重新取 admin token、`/ping` 返回 200、`SELECT 1` rc=0；重启后 `verify.sh` **PASS=49 / FAIL=0**（2026-12-26T22:50:31），独立复核 `lead-checks-final.log` **28 PASS / 0 FAIL**（含最终 `openSessionCount=0`），7 个容器全部 healthy（`/tmp/kyuubi-auth-lead-verify/final-restart.log`、`verify-final.log`、`lead-checks-final.log`）。
- 单测复核：`python3 -B kyuubi-server/test_rest_sql.py` 29 项 OK；`bash kyuubi-auth-keycloak/test.sh` 20/20 PASS；无 `__pycache__` 残留。
- 数据/边界复核：customers=3、write_probe=2、finance.accounts=2；`lakehouse_spark` 策略 11 条（`lh-*` 5 条、public allow 0）；Keycloak `keycloak` 库 101 张 public 表、库 owner 为 `keycloak`；10099/8080 仅 `127.0.0.1`；Compose config rc=0，无跨服务 `depends_on`，Compose 命名卷仍仅 `minio-data`/`postgres-data`，Keycloak 容器无卷挂载。

### 10.4 Column Masking 变更（2026-12-27）

- 背景：analyst 的 `SELECT * FROM analytics.customers` 原先因 `lh-analyst-deny-email` 被 Ranger 拒绝；按用户要求通过 Ranger REST API 改为列脱敏。
- 变更：删除旧 `lh-analyst-deny-email`（id=74），新建 `lh-analyst-mask-email`（id=77，`policyType=1`，`MASK_HASH`，资源 `analytics/customers/email`，用户 `analyst`，access `select`）；策略仍 11 条（`lh-*` 5 条），无 public allow。Ranger `lakehouse_spark` 服务定义已提供 `dataMaskDef`，Kyuubi 1.13 `RangerSparkExtension` 与远程 PDP 支持 Data Masking。
- 验证：`bash ranger/up.sh` rc=0、`created=0 updated=5 retired=0`，PDP 子资源返回 `ALLOW + MASK_HASH`；`bash kyuubi-server/verify.sh` **PASS=49 / FAIL=0 / WARN=0**（2026-12-27T00:33:27+08:00；K7/K13 已改脱敏断言）。analyst `SELECT *` 返回 3 行，`email` 为 MD5（无原值），admin 仍见原始 email，hive 仍拒绝；`openSessionCount=0`。
- 证据：`/tmp/ranger-mask-up.log`、`/tmp/kyuubi-mask-verify/verify-mask.log`、`/tmp/ranger-policies-after-masking-20261227.json`、`/tmp/kyuubi-mask-verify/`；详见 [ranger-deploy-plan.md](./ranger-deploy-plan.md) 14.6。
- 边界：仅该单列 + `MASK_HASH`；其他脱敏/行过滤未做；未重启 Keycloak/Kyuubi（仅策略热更新）。

### 10.5 GROUP 级引擎共享 + 证据迁移 + 冷启动修复（2026-12-27）

> 本节的证据文件**仍然存在**（在 `/mnt/STORE/lakehouse-evidence/`，见第 12 节）；10.1–10.4 引用的 `/tmp` 证据已随当日 00:47 的主机关机丢失。

**起因**：主机重启后恢复栈，lead 独立复验时用 `kyuubi-automation` 服务账号多开了一个会话，admin 的 Spark 引擎随即消失（引擎日志在 "Finished closing SessionHandle" 处戛然而止，无 Shutdown）。容器 cgroup `memory.events` 显示 `oom_kill 1`、`max 563215`。

**根因（三点合一，均有实证）**：
1. Kyuubi 1.13 的 `POST /sessions` 在 ~30ms 内就 `spark-submit` 拉起引擎（Server 日志 `ProcBuilder: Logging to .../service-account-kyuubi-automation/...`），随后 DELETE 会话只取消了 LaunchEngine 操作，**引擎照样启动完成**——不需要执行任何 SQL。
2. USER 级共享下 Server 512m + 每用户引擎 `-Xmx768m`（实测 RSS 0.55–0.9 GB）；4 个引擎 > 3g 容器限额。三引擎同热时已到 2.9/3.2 GB（90.6%）。
3. 内核 OOM 杀的是随机引擎：三次受控复现受害者分别为 admin、analyst、analyst；受害会话的语句报 `LaunchEngine ... Connection reset`。干净的三用户基线 `oom_kill` 保持 0。

**变更**（文件见 AGENTS.md 第 5 节）：
- `assets/kyuubi/kyuubi-defaults.conf`：`kyuubi.engine.share.level=GROUP` + `hadoop.security.group.mapping=com.lakehouse.kyuubi.group.KeycloakEngineGroupMapping`。
- `kyuubi/docker-compose.yml`：组映射 JAR **双挂载**（`/opt/kyuubi/jars/` 给 Server、`/opt/spark/jars/` 给 Engine）+ 环境变量 `KEYCLOAK_ENGINE_GROUP_MODE=static`、`STATIC_MAP=admin=spark;analyst=spark;hive=spark`、`DEFAULT=spark`。
- `kyuubi-server/verify.sh`：K12a 改为断言组目录 `spark` 且无 per-user 目录；新增 K12d（恰 1 个引擎、`--proxy-user spark`）。基线 49 → **50**。
- `kyuubi-server/up.sh`：`share.level=GROUP` 时 preflight 检查组映射 JAR；基线日志附工作区指纹。
- `keycloak/up.sh`：JWKS 检查冷启动回退（见第 8 节）。
- 三个脚本与 `keycloak-engine-group-mapping/test.sh` 的证据默认路径迁至 `/mnt/STORE/lakehouse-evidence/`。

**为什么必须双挂载（README 原方案没写）**：Server classpath 是 `/opt/kyuubi/jars/*`（`bin/kyuubi`），Engine classpath 是 `/opt/spark/jars/*`（spark-submit），二者不相交；而 `SparkProcessBuilder.convertConfigKey` 会把 `hadoop.security.group.mapping` 下发到引擎，且 AuthZ 的 `AccessRequest.apply` 每条语句都调 `user.getGroupNames`。只挂 Server 那一份，引擎每条 SQL 都会 `ClassNotFoundException`。

**身份链路核对（Kyuubi v1.13.0 源码）**：`EngineRef.routingUser` 在 GROUP 下 = `groupProvider.primaryGroup(sessionUser)`（默认 `HadoopGroupProvider` → `UGI.createRemoteUser(user).getGroupNames()` → 本插件）；引擎侧 `SparkOperation.withLocalProperties` 每条语句前 `setLocalProperty(kyuubi.session.user, session.user)`、结束后清空，`AuthZUtils.getAuthzUgi` 读该线程级属性；`kyuubi.engine.user.isolated.spark.session` 默认 `true`，每个 Kyuubi 会话仍是独立 SparkSession（temp view / SQL conf / 当前库隔离），跨用户共享的只有 SparkContext 级状态。

**验证（lead，`/mnt/STORE/lakehouse-evidence/kyuubi-auth-lead-verify/`）**：
- `verify.sh` **PASS=50 / FAIL=0**：删除重建、幂等重跑、单容器重启后均如此（`group-mapping-integration/up-group-first.log`、`regress-up-*.log`）。
- `lead-checks-group-mode-final.log`：**91 PASS / 0 FAIL**，全程 `oom_kill 0`。其中 GROUP 专属跨用户探测全部通过：
  - `CACHE TABLE` 双向：admin 缓存原表后 analyst 仍读 `MASK_HASH`；analyst 缓存后 admin 仍读原值。
  - `global_temp` 视图：admin 建的视图 analyst 只能读出脱敏值、`WHERE email LIKE 'alice%'` 无命中；analyst 无权创建；analyst 视图对 hive 拒绝。
  - 会话 temp view 与 `SET spark.sql.ansi.enabled` 不跨用户。
  - 3 个并发客户端 54 条交替语句：admin 18 次原值、analyst 18 次哈希、身份查询 6 次正确，零泄漏。
  - 第 4 个 principal（automation）开会话 + `SELECT 1`：`oom_kill` 0→0，引擎仍 1 个。
- 资源：单引擎容器内存 1.5–1.9 GB（48%–58%），原三引擎 90.6%；verify 耗时由 34–62s 降到 13s。
- 回归：`ranger/up.sh` rc=0，策略仍 11 条 / `lh-*` 5 条 / 无 public / Masking 到位；`keycloak/up.sh` 热路径 rc=0 且 Kyuubi StartedAt 不变；7 容器 healthy。
- 插件自测 `keycloak-engine-group-mapping/test.sh` 79 PASS。

**同日发现的其它事实**：
- `MASK_HASH` 是无盐 `md5(原值)`（三个值与本地 `md5sum` 逐一吻合，`JOIN ... ON email = md5('候选值')` 可确认猜测）。脱敏在投影/谓词/排序/分组/聚合/子查询/CTE/临时视图/函数包装上一致生效（17 个绕过探测无一泄漏原值），但对可枚举值不保密。**该策略已于 2026-12-27 改为 `MASK_SHOW_FIRST_4`，当前事实见 10.6。**
- 数据面是单一信任域：所有用户共用 Polaris `root` principal 与 MinIO root 凭据，Ranger AuthZ 是唯一权限执行点。
- restrict key 走 REST session-open 被 Kyuubi 以 **HTTP 500**（非 400）拒绝，功能正确。

### 10.6 MASK_HASH → MASK_SHOW_FIRST_4（2026-12-27）

- 需求：按用户要求，将 analyst 的 `analytics.customers.email` 的脱敏类型从 `MASK_HASH` 改为 `MASK_SHOW_FIRST_4`。
- 变更：`lh-analyst-mask-email`（id=77）的 `dataMaskType` 改为 `MASK_SHOW_FIRST_4`，资源/用户/access 不变；`ranger-setup.py` 同步；策略仍 11 条（`lh-*` 5 条）、无 public allow；未重启 Kyuubi/Keycloak（仅 PDP 策略热更新）。
- 结果：analyst `SELECT * FROM analytics.customers` 返回 3 行，email 为 `alicxUxxxxxxxUxxx`、`bob@xxxxxxxUxxx`、`caroxUxxxxxxxUxxx`（保留前 4 字符，其余掩码），不再返回 MD5；admin 仍见原始 email；hive 仍被拒绝。
- 验证：`bash ranger/up.sh` rc=0（`created=0 updated=5 retired=0`，PDP `masking-analyst-email` = `ALLOW/ALLOW + MASK_SHOW_FIRST_4`）；`verify.sh` **50 PASS / 0 FAIL**；lead 复核 **91 PASS / 0 FAIL**（D1–D17、I1–I7、H6/I8、K 段跨用户探测均通过，`oom_kill` 0→0、引擎 1 个）。证据：`/mnt/STORE/lakehouse-evidence/ranger-mask-show-first4/`，详见 [ranger-deploy-plan.md](./ranger-deploy-plan.md) 14.7。
- 边界：前 4 个字符仍可见（`bob@...` 暴露 `@`），不是强保密；其他 mask 类型/列/表/行过滤未验证；本次改动尚未提交 Git。

### 10.7 会话用户签名启用（2026-12-27 晚）

- 需求：按“方案 A（纯配置）”开启 `kyuubi.session.user.sign.enabled` 并验证。
- 根因修正：`Invalid user identifier [null]` 的触发点是引擎**默认启动 SQL**（`kyuubi.engine.initialize.sql=SHOW DATABASES`，即 `kyuubi.engine.spark.initialize.sql` 的回退值）在 `SparkSQLEngine.createSpark` 创建 SparkSession 时执行——不在任何语句上下文里，线程级 `kyuubi.session.user` 尚未设置，`RuleAuthorization` → `AuthZUtils.getAuthzUgi` 直接拒绝。任何非空启动/会话初始化 SQL 都同样失败；上游 master 仍未修。
- 变更：`assets/kyuubi/kyuubi-defaults.conf`——`kyuubi.session.user.sign.enabled=true`；`kyuubi.engine.initialize.sql`、`kyuubi.engine.spark.initialize.sql`、`kyuubi.engine.session.initialize.sql`、`kyuubi.session.engine.spark.initialize.sql` 四键钉空；`kyuubi.session.conf.ignore.list` 追加 10 个 `.*` 前缀通配项（签名开关与 8 个 init 键的 `kyuubi.*`/`spark.kyuubi.*` 两种写法）。相对方案 A 的三点修正：① 通配项是必要的——`SessionManager.validateKey` 比较 trim 之前的键，尾随空格别名随后被 trim 并覆盖服务端值（实测对照键 `spark.sql.shuffle.partitions =8` 让引擎启动参数变成了 8，服务端配置是 4）；② 这些键**只能放 ignore list**——Server 每次引擎 OpenSession 都下发 `kyuubi.session.user.sign.enabled=true`，list 会转发给引擎，restrict 会让引擎拒绝所有会话（此前评审里“restrict 也可”的说法有误）；③ `kyuubi.engine.session.initialize.sql` 不在原方案清单里（`createSpark` 是两段 `++`，会话段还会回退到它），已补。`kyuubi-server/verify.sh` K12c 改为复合检查（静态配置 + 引擎启动参数 + 走私键被忽略，保持 50 项）；仓库外 lead 脚本 J7 同步翻转（保持 91 项）。
- 验证（证据 `/mnt/STORE/lakehouse-evidence/session-user-sign/`）：`bash kyuubi-server/up.sh` exit 0，冷启动 `SELECT 1` 4 秒内成功，verify **50 PASS / 0 FAIL**；lead **91 PASS / 0 FAIL**（`LEAD_PROBE_4TH_ENGINE=1`，最终容器状态上跑了两次，`oom_kill` 0，其它层容器 StartedAt 未变）；引擎启动参数仅 `spark.kyuubi.session.user.sign.enabled=true` + 4 个空 init 键，引擎日志无 `[null]`；冷启动探针：带 16 个走私键（9 个尾随空格别名）的 admin 会话拉起引擎，受保护的 14 个全部被 Server 记为 ignored，会话内 SQL 正常，analyst 仍脱敏、finance 被拒；运行时 `SET spark.kyuubi.session.user.sign.enabled=false` 不影响校验（analyst 仍脱敏）；引擎直连负向测试见第 11 节第 2 条。
- 排障备注：`podman restart` 后不要只用 TCP 端口判就绪（podman 端口转发先于后端就绪，会得到 `Connection reset by peer`），要等 `GET /api/v1/ping` 返回 401/200。
- 同场发现的既有缺口（与本次改动无关，均未修复）：`count(*)`/常量投影绕过表权限（第 11 节第 16 条）、restrict list 尾随空格绕过（第 11 节第 17 条）。本次改动尚未提交 Git。

## 11. 已知限制与生产边界（如实记录）

1. **无 TLS**：Keycloak 与 Kyuubi REST 都是明文 HTTP，仅靠 `127.0.0.1` 绑定隔离。Kyuubi 1.13 REST 前端无原生 TLS 配置，生产必须加 HTTPS 反向代理（同时为 Keycloak 配真实证书与 `sslRequired`）。
2. **`session.user.sign` 的边界（2026-12-27 晚已启用）**：启用与验证见 10.7。要如实理解的边界：引擎校验签名所用的公钥随会话下发（`kyuubi.session.sign.publickey`），引擎侧不钉住 Server 公钥——容器内用原生 Thrift 客户端直连引擎实测，无签名字段、签名与用户名不符、只有公钥无签名、垃圾公钥都被拒（首条语句失败、无数据行），但**自带一对密钥的直连客户端可以通过校验**并以任意用户身份执行 SQL（以 `admin` 身份读到原始 email；以 `analyst` 身份仍只得到脱敏值，Ranger 对被声明的用户照常生效）。因此签名只是 Server→引擎链路的完整性校验，不是引擎认证；引擎 Thrift 端口必须继续对不可信方不可达（当前仅 podman 网络内，宿主机不可达、未发布）。密钥对是 Server 进程级的，重启即换。上游设计目标（KYUUBI #3839）是防止用户在引擎内跑 Scala/Python 脚本时篡改 `kyuubi.session.user`。
16. **`count(*)`/常量投影绕过表权限（2026-12-27 晚实测，未修复）**：任何已认证用户可对任意无权限表 `SELECT count(*)`/`SELECT 1 ... LIMIT n` 取得行数，并可带 `WHERE` 谓词统计行数（盲推断）、以报错差异探测表是否存在；`SELECT *`/引用列的聚合仍被正确拒绝。机制在 Kyuubi AuthZ 的权限提取（`PrivilegesBuilder.buildQuery` 对输出与输入无关的 `Project` 不下探），与签名改动无关（旧配置下已复现）。详见 AGENTS.md 第 6 节第 22 条。
17. **restrict list 尾随空格绕过（2026-12-27 晚实测，未修复）**：`kyuubi.session.conf.restrict.list` 为精确匹配，带尾随空格的别名可绕过并到达引擎启动参数（实测 `spark.sql.runSQLOnFiles =true`，无害值）。详见 AGENTS.md 第 6 节第 23 条；是否补 `.*` 通配由用户决定。
3. **Direct Access Grants 仅限开发**：`kyuubi-local-cli` + `sslRequired=none` 是本地脚本便利手段；生产应删除该 client，交互走 `kyuubi-rest` 授权码/PKCE，自动化走 `kyuubi-automation`。
4. **PKCE/Device flow 未端到端实测**：`kyuubi-rest` 已配置 PKCE(S256)+Device Code 属性，但本轮没有真实浏览器/设备流程验证；只验证了 token 会被 provider 接受同一 `azp` 白名单。
5. **Kyuubi 1.13 REST 标记 experimental**：接口/行为可能随版本变化；`rest_sql.py` 与 skill 按其当前契约实现。
6. **本地验签、无即时撤销**：不做 introspection；Keycloak 侧禁用用户/注销会话对已签发短时效 token 无效至过期（建议生产缩短 access token lifetime）。
7. **Keycloak 运维缺口**：数据库备份未做（`keycloak` 库随 postgres 卷，未按本仓库约定做过 `pg_dump`）；bootstrap admin 与 Admin Console 未额外加固；`start-dev` profile 非生产运行模式。
8. **新增外部依赖**：Keycloak 镜像与组件进入栈（约 +1g 内存预算内的容器）；主机内存本就紧张（见 AGENTS.md 内存条目），并发扩容前先评估。
9. **Keycloak 组/角色 ≠ Ranger 权限**：realm 目前只用扁平用户；Ranger 策略仍按用户名授予，Keycloak 侧加组/角色不会自动映射到 Ranger。
10. **RS256-only**：realm 换签名算法（ES256/PS256）会使 provider 全部拒绝；密钥轮换依赖 JWKS 缓存刷新窗口。
11. **口令同步语义**：`setup.py` 每次运行会把三个本地用户口令 reset 为 `.secrets.env` 当前值——手工在 Keycloak UI 改密会被覆盖回去。
12. **`MASK_SHOW_FIRST_4` 的可见性（2026-12-27 更新）**：当前保留前 4 个字符（本数据 `alic`/`bob@`/`caro`），其余按 `x`/`X`/`n`/`U` 掩码；历史 `MASK_HASH`（无盐 MD5）已于同日替换。前 4 字符仍可见，且 `bob@...` 会暴露 `@`，不是强保密；如再换 `MASK_NULL`/`MASK_REDACTED` 待用户决定。
13. **GROUP 共享的信任边界（2026-12-27）**：所有认证用户（含无策略的 `hive`、`kyuubi-automation` 服务账号、未来任何新用户）共用**一个** Spark 引擎，`KEYCLOAK_ENGINE_GROUP_DEFAULT=spark` 使未知用户也落入该引擎；隔离完全依靠 Ranger AuthZ 按线程级 `kyuubi.session.user` 判定。跨用户共享面已验证 `CACHE TABLE`/`global_temp`/会话 temp view/SQL conf/并发身份；accumulator/broadcast、大结果集、长稳 soak 未验证。`session.user.sign` 仍禁用，引擎身份完全由 Server 传入。
14. **数据面单一信任域**：所有用户共用 Polaris `root` principal 与 MinIO root 凭据（无 vended credentials、无 STS）；Polaris 只做元数据目录，不做权限判定；Ranger AuthZ 是唯一权限执行点。生产化必须改为 per-user principal 或 vended credentials。
15. **证据持久化**：`/tmp` 随主机重启清空，2026-12-27 已丢失一次全部历史证据；各脚本默认已改到 `/mnt/STORE/lakehouse-evidence/`。

## 12. 证据路径（非仓库产物）

**当前根目录：`/mnt/STORE/lakehouse-evidence/`**（2026-12-27 起，仓库外、持久）。子目录与关键文件见 AGENTS.md 第 9 节：`kyuubi-spark-deploy/`、`keycloak-deploy/`、`kyuubi-auth-lead-verify/`（含 `lead-checks.sh`）、`group-mapping-integration/`、`keycloak-engine-group-mapping.log`。

历史备注：2026-12-26 至 2026-12-27 00:47 期间的证据（Keycloak 镜像拉取、PG 增量、provider/rest_sql 单测、49 PASS 与 27/28 项 lead 复核、Masking 变更、策略快照、skill 备份等）原本在 `/tmp/keycloak-deploy/`、`/tmp/kyuubi-spark-deploy/`、`/tmp/kyuubi-auth-lead-verify/`、`/tmp/auth-selftest*.log` 等处，已随主机关机**全部丢失**，本文 10.1–10.4 与其它文档中对这些路径的引用仅表示"当时记录在此"，无法再复核。

## 13. 后续建议（生产化清单）

1. HTTPS 反代（Keycloak + Kyuubi REST 同域名），realm `sslRequired` 恢复；移除 `kyuubi-local-cli`。
2. Keycloak 生产 profile（非 `start-dev`）、DB 备份策略、Admin Console 网络隔离/SSO。
3. 短 access token TTL + 需要时接 introspection/撤销。
4. ~~升级 Kyuubi 后复测 `session.user.sign`~~ 已于 2026-12-27 晚以纯配置 workaround 启用并验证（10.7）。改为：**修复 `count(*)`/常量投影绕过表权限**（第 11 节第 16 条）与 **restrict list 尾随空格绕过**（第 11 节第 17 条），均待用户决定。
5. 真实浏览器 PKCE 与 Device Code 端到端演练（`kyuubi-rest` client）。
6. 如需审计/合规：Ranger 审计目的地、Keycloak 事件日志出口。
7. 评估 `MASK_SHOW_FIRST_4` 前 4 字符的可见性，并视需要在 `MASK_NULL`/`MASK_REDACTED` 等更强脱敏之间选择，由用户决定（第 11 节第 12 条）。
8. 数据面去单一信任域：per-user Polaris principal 或 vended credentials，让 Polaris/MinIO 也成为权限执行点（第 11 节第 14 条）。
9. GROUP 共享的长稳 soak、大结果集与 accumulator/broadcast 跨用户行为尚未验证。
