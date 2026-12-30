# 整体架构与操作验证指南

> APISIX Gateway Lab —— 一个独立、开源的 Apache APISIX 二开学习项目（Apache-2.0）。
> 本文档描述：整体架构、网关层功能、当前已实现的能力，以及**每一步操作 + 验证命令 + 期望输出**。

![整体架构图](./architecture.svg)

---

## 1. 整体架构

系统分**控制面**与**数据面**两条链路：

### 1.1 控制面（配置写入）

| 角色 | 说明 |
|---|---|
| 操作者（`scripts/setup.sh` / `curl` / 后续的配置项目） | 通过 Admin API 写入路由、Consumer、Credential、Upstream 等配置 |
| APISIX Admin API（`:9180`） | 管理面接口，需要 `X-API-KEY: lab-admin-key`（见 `deploy/apisix/config.yaml`） |
| etcd（`:2379`） | 所有网关配置的存储中心；Admin API 写这里，APISIX 实例 watch 变更并**热加载到内存**（无需重启） |

### 1.2 数据面（业务请求）

```
客户端（curl / 浏览器，带 X-API-KEY）
  │  HTTP :9080
  ▼
APISIX 网关（数据面）
  ① 路由匹配：uri / methods / upstream_id
  ② 插件链（priority 从高到低）：
      cors(4000) → key-auth(2500) → consumer-restriction(2400)
                 → proxy-rewrite(1008) → limit-req(1001) → prometheus
  ③ 转发到 upstream（mock-upstream:8080）
  ④ 返回响应（含 CORS 响应头）
```

### 1.3 依赖组件

| 组件 | 作用 |
|---|---|
| Redis `:6379` | 运行时状态共享（限流计数；后续用于会话亲和映射、WS 并发统计），**不存配置、不存鉴权数据** |
| Prometheus `:9090` | 每 15s 抓取 `apisix:9091/apisix/prometheus/metrics`，支持 PromQL 查询 |
| APISIX 指标口 `:9091` | APISIX 暴露 Prometheus 格式指标 |
| mock-upstream `:8080` | 回显 method / path / headers / body，用于验证身份头注入与路径重写 |

---

## 2. 服务容器与端口

| 容器名 | 镜像 | 端口 | 作用 |
|---|---|---|---|
| `gateway-lab_etcd_1` | `quay.io/coreos/etcd:v3.5.15` | 2379 | 配置存储 |
| `gateway-lab_apisix_1` | `apache/apisix:3.16.0-debian` | 9080 数据面 / 9180 Admin API / 9091 指标 | 网关本体 |
| `gateway-lab_redis_1` | `redis:7-alpine` | 6379 | 运行时状态（限流计数等） |
| `gateway-lab_mock-upstream_1` | 本地构建（`python:3.12-slim`） | 8080 | 回显上游 |
| `gateway-lab_prometheus_1` | `prom/prometheus:v2.55.1` | 9090 | 指标采集与查询 |

启动顺序：`apisix` 依赖 `etcd` 健康（`depends_on: condition: service_healthy`）；其余服务同处 `gateway-lab` 桥接网络，通过容器名互相访问。

---

## 3. 网关层功能详解

### 3.1 一次请求的生命周期

1. **路由匹配**：按 `uri`（及 `methods`）选 route；未命中返回 404。
2. **插件链**：按插件优先级**从高到低**依次执行（数值大的先执行）；任一插件可短路返回（如 401/403/429）。
3. **转发上游**：连接 `upstream` 中的节点（当前为 `mock-upstream:8080`）。
4. **响应返回**：执行 header_filter / log 阶段插件（如 CORS 响应头、指标记录）。

### 3.2 插件优先级与职责

| 优先级 | 插件 | 作用 | 当前状态 |
|---|---|---|---|
| 4000 | `cors` | 识别 `OPTIONS` 跨域预检并直接 200 应答；正式请求补 `Access-Control-*` 响应头 | 已实现并验证 |
| 2500 | `key-auth` | 读 `X-API-KEY`，在 Credential 中查 key → 得到 Consumer；`hide_credentials: true` 转发前删除 Key；无/错 Key 返回 401 | 已实现并验证 |
| 2400 | `consumer-restriction` | 校验 Consumer（项目）是否在 route 白名单（即是否开通该服务）；未开通 → 403 | 已实现并验证 |
| 1008 | `proxy-rewrite` | 头改写：注入 `User-Id` / `Application-Id`，删除内部头；路径改写：`uri`（固定）/ `regex_uri`（正则） | 已实现并验证 |
| 1001 | `limit-req` | 服务级 QPS 总闸（`policy: redis` 共享计数，`key=server_addr`），超阈值返回 429 | 已实现并验证 |
| — | `prometheus` | 在 route 上启用后记录 `apisix_http_status` 等指标，经 `:9091` 暴露 | 已实现并验证 |

### 3.3 示例路由一览（`scripts/setup.sh` 创建）

| route id | 入口 uri | 插件配置 | 用途 |
|---|---|---|---|
| `demo-echo` | `/echo` | key-auth + consumer-restriction(白名单 demo-project) + proxy-rewrite(身份头) + prometheus + cors | 主示例：鉴权、白名单、身份头、CORS |
| `demo-rewrite` | `/rewrite/uri` (GET) | key-auth + 白名单 + proxy-rewrite `uri: /inner/echo` + prometheus | 路径重写：固定 uri |
| `demo-license` | `/wakeup/license/*` (POST) | key-auth + 白名单 + proxy-rewrite `regex_uri: ^/wakeup/license/(.*) → /license/$1` + prometheus | 路径重写：正则剥前缀 |
| `demo-limited` | `/limited` (GET) | key-auth + 白名单 + limit-req(`rate=2`, `burst=0`, `nodelay`, redis policy db=2, 429) + prometheus | 服务级限流演示 |

### 3.4 对象模型

| 业务对象 | 网关对象 | 说明 |
|---|---|---|
| 项目（Project） | Consumer | `demo-project`（已开通）、`outsider`（未开通，用于 403 演示） |
| API Key | Credential（挂在 Consumer 下） | `demo-app` → `demo-key-123456`；`outsider-app` → `outsider-key-999` |
| API 服务 | Route + Upstream | 4 条示例 route，共用 `echo-upstream` |

---

## 4. 现有功能清单

### 已实现并验证（P1）

- [x] `docker compose` 一键启动 5 个容器（etcd / redis / apisix / mock-upstream / prometheus）
- [x] `scripts/setup.sh` 一键写入 Consumer / Credential / Upstream / 4 条 Route（幂等 PUT）
- [x] 路由转发（`/echo` → `echo-upstream` → `mock-upstream`）
- [x] API Key 鉴权（`key-auth`：无 Key 401 / 错 Key 401 / 正确 Key 200）
- [x] 白名单（`consumer-restriction`：未开通项目 outsider → 403）
- [x] 身份头注入与内部头清理（`proxy-rewrite.headers`）
- [x] 路径重写（`proxy-rewrite.uri` 固定改写 + `regex_uri` 正则改写）
- [x] 服务级限流（`limit-req` + Redis policy：12 并发 → 2×200 + 10×429）
- [x] CORS（预检 `OPTIONS` 直接 200，不带 Key；正式请求带 `Access-Control-*`）
- [x] Prometheus 指标采集与查询（`apisix_http_status`、`apisix_http_requests_total`）
- [x] 测试脚本：`tests/smoke_test.sh`、`tests/p1_test.sh`
- [x] 泄露审计脚本 + GitHub Actions CI（audit + compose 校验）
- [x] Apache-2.0 LICENSE / NOTICE / README / 架构图 / 本文档

### 待实现（路线图）

- P2：自研插件（`gw-limit-req`、`gw-auth-log`、`gw-ws-conn`、`gw-session-affinity`、`gw-header-override`）
- P3：高可用（多 APISIX 实例 + LB + etcd 集群 + HA 测试）
- P4：独立配置项目（另一仓库 `gateway-config`）
- P5：文档完善、压测与收尾

---

## 5. 操作与验证

### 5.1 启动环境

```bash
# macOS Podman 虚拟机（Docker 用户可跳过）
podman machine start

cd deploy
docker compose up -d --build
docker ps
```

**验证**：`docker ps` 应看到 5 个容器（etcd / redis / apisix / mock-upstream / prometheus）均为 `Up`；etcd 与 redis 显示 `(healthy)`。

### 5.2 初始化网关配置

```bash
bash scripts/setup.sh
# 期望输出：gateway demo config applied
```

**验证**：脚本内每次 PUT 返回 HTTP 200/201；否则脚本会打印失败响应并以非 0 退出。

### 5.3 冒烟测试

```bash
bash tests/smoke_test.sh
```

**期望输出**：

```
smoke ok: node=mock-a path=/echo user-id=demo-project application-id=demo-app
admin api ok
```

### 5.4 一键 P1 测试

```bash
bash tests/p1_test.sh
```

**期望输出**（节选）：

```
PASS: key-auth: no key -> 401
PASS: key-auth: wrong key -> 401
PASS: consumer-restriction: outsider -> 403
PASS: demo-project -> 200 with User-Id / Application-Id injected
PASS: proxy-rewrite uri: /rewrite/uri -> /inner/echo
PASS: proxy-rewrite regex_uri: /wakeup/license/get_public_key -> /license/get_public_key
PASS: cors: OPTIONS preflight -> 200 without API key
PASS: limit-req: 12 parallel requests -> 2x200, 10x429
PASS: admin api reachable
P1 tests passed
```

### 5.5 手动验证 API Key 鉴权

```bash
# ① 不带 Key → 401
curl -i http://127.0.0.1:9080/echo
# 期望：HTTP/1.1 401，body {"message":"Missing API key in request"}

# ② 错误 Key → 401
curl -i -H 'X-API-KEY: wrong-key' http://127.0.0.1:9080/echo
# 期望：HTTP/1.1 401，body {"message":"Invalid API key in request"}

# ③ 正确 Key → 200，且身份头已注入
curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/echo | jq
# 期望：headers 中包含 "user-id": "demo-project"、"application-id": "demo-app"
# 且不包含 "x-api-key"、"x-consumer-username"
```

### 5.6 手动验证白名单（consumer-restriction）

```bash
# outsider 是未开通该服务的项目，不在 /echo 的白名单里
curl -i -H 'X-API-KEY: outsider-key-999' http://127.0.0.1:9080/echo
# 期望：HTTP/1.1 403，body {"message":"The consumer_name is forbidden."}

# 已开通项目 demo-project 仍然 200
curl -s -o /dev/null -w '%{http_code}\n' -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/echo
# 期望：200
```

> 空白名单说明：APISIX 校验要求 `whitelist` 至少 1 个元素（空数组会报 `expect array to have at least 1 items`）。若服务当前无人开通，需要放一个占位 consumer（如 `__none__`，语义为无人可访问），待有项目开通时再替换为真实 project_id。

### 5.7 手动验证路径重写

```bash
# ① uri 固定重写：入口 /rewrite/uri → 上游 /inner/echo
curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/rewrite/uri | jq -c '{method, path}'
# 期望：{"method":"GET","path":"/inner/echo"}

# ② regex_uri 正则重写：入口 /wakeup/license/get_public_key → 上游 /license/get_public_key
curl -sS -X POST -H 'X-API-KEY: demo-key-123456' \
  http://127.0.0.1:9080/wakeup/license/get_public_key | jq -c '{method, path}'
# 期望：{"method":"POST","path":"/license/get_public_key"}
```

### 5.8 手动验证限流（limit-req → 429）

```bash
# rate=2/s、burst=0、nodelay、policy=redis；并发打 12 次
for i in $(seq 1 12); do
  curl -s -o /dev/null -w '%{http_code}\n' \
    -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/limited &
done | sort | uniq -c
wait
# 期望（约）：2 个 200，10 个 429
```

**验证 Redis 里的限流计数 key**（db=2）：

```bash
docker exec gateway-lab_redis_1 redis-cli -n 2 --scan --pattern 'limit_req*' | head
# 期望看到类似：
# limit_req:/apisix/routes/demo-limited:<key>:<ip>last
# limit_req:/apisix/routes/demo-limited:<key>:<ip>excess
```

### 5.9 手动验证 CORS

```bash
# 浏览器预检：即使不带 Key 也返回 200（cors 优先级 4000 > key-auth 2500）
curl -i -X OPTIONS http://127.0.0.1:9080/echo \
  -H 'Origin: http://example.com' \
  -H 'Access-Control-Request-Method: POST' \
  -H 'Access-Control-Request-Headers: X-API-KEY,Content-Type'
# 期望：HTTP/1.1 200，响应头包含
#   Access-Control-Allow-Origin: *
#   Access-Control-Allow-Methods: GET,POST,PUT,DELETE,OPTIONS
#   Access-Control-Allow-Headers: *
#   Access-Control-Max-Age: 3600
```

### 5.10 查看 Admin API 中的真实配置

```bash
# 查看 Route（示例：demo-echo / demo-rewrite / demo-license / demo-limited）
curl -sS -H 'X-API-KEY: lab-admin-key' \
  http://127.0.0.1:9180/apisix/admin/routes/demo-echo | jq '.value | {uri, methods, upstream_id, plugins}'

# 查看 Credential
curl -sS -H 'X-API-KEY: lab-admin-key' \
  http://127.0.0.1:9180/apisix/admin/consumers/demo-project/credentials | jq
```

**验证**：`demo-echo` 的 `plugins` 包含 `key-auth`、`consumer-restriction`、`proxy-rewrite`、`prometheus`、`cors`；credential 的 `id=demo-app` 且 `key-auth.key=demo-key-123456`。

### 5.11 验证 Prometheus 指标

```bash
# ① 直接看 APISIX 原始指标
curl -s http://127.0.0.1:9091/apisix/prometheus/metrics | grep '^apisix_'

# ② 看 Prometheus 抓取目标是否 up
curl -s 'http://127.0.0.1:9090/api/v1/targets' | \
  jq -r '.data.activeTargets[] | [.labels.job, .scrapeUrl, .health] | @tsv'
# 期望：apisix  http://apisix:9091/apisix/prometheus/metrics  up

# ③ PromQL 查询（先发几次请求产生数据，等待 ≤15s 抓取周期）
curl -s -o /dev/null http://127.0.0.1:9080/echo
curl -s --data-urlencode 'query=sum(apisix_http_status) by (code)' \
  'http://127.0.0.1:9090/api/v1/query' | jq '.data.result'
# 期望：出现 code=200 / 401 / 403 / 429 等不同状态码的计数
```

### 5.12 停止与清理

```bash
cd deploy
docker compose down        # 停止容器（保留 etcd 数据卷）
docker compose down -v     # 停止并清空数据卷
```

### 5.13 操作步骤速查表

| 步骤 | 命令 | 期望结果 |
|---|---|---|
| 启动 | `cd deploy && docker compose up -d --build` | 5 个容器 Up |
| 初始化 | `bash scripts/setup.sh` | `gateway demo config applied` |
| 冒烟 | `bash tests/smoke_test.sh` | `smoke ok: ...` + `admin api ok` |
| P1 测试 | `bash tests/p1_test.sh` | 9 项 PASS + `P1 tests passed` |
| 鉴权失败 | `curl -i http://127.0.0.1:9080/echo` | 401 `Missing API key` |
| 错误 Key | `curl -i -H 'X-API-KEY: wrong-key' http://127.0.0.1:9080/echo` | 401 `Invalid API key` |
| 正确请求 | `curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/echo | jq` | 200 + 注入的身份头 |
| 白名单拦截 | `curl -i -H 'X-API-KEY: outsider-key-999' http://127.0.0.1:9080/echo` | 403 `The consumer_name is forbidden.` |
| 固定重写 | `curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/rewrite/uri | jq -c '{path}'` | `{"path":"/inner/echo"}` |
| 正则重写 | `curl -sS -X POST -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/wakeup/license/get_public_key | jq -c '{path}'` | `{"path":"/license/get_public_key"}` |
| 限流 | 12 并发请求 `/limited` | 约 2×200 + 10×429 |
| CORS 预检 | `curl -i -X OPTIONS ... -H 'Origin: ...'` | 200 + `Access-Control-*` |
| 查配置 | `curl -H 'X-API-KEY: lab-admin-key' .../routes/demo-echo | jq` | 返回 route 的 plugins |
| 查指标 | `curl 'http://127.0.0.1:9090/api/v1/query?query=...'` | 返回 PromQL 查询结果 |

---

## 6. 目录结构

```
apisix_gateway/
├── LICENSE / NOTICE / README.md
├── deploy/
│   ├── docker-compose.yml        # 5 个容器编排
│   ├── apisix/config.yaml        # APISIX 配置（插件启用、etcd、admin key、指标口）
│   └── prometheus/prometheus.yml # 抓取 apisix:9091/apisix/prometheus/metrics
├── docs/
│   ├── architecture.md           # 本文档
│   └── architecture.svg          # 整体架构图
├── mock-upstream/                # 回显上游（Dockerfile + app.py）
├── plugins/                      # 自研 Lua 插件（P2 阶段实现）
├── scripts/
│   ├── setup.sh                  # Admin API 初始化配置（Consumer / Credential / Upstream / 4 条 Route）
│   └── audit_leaks.sh            # 泄露审计脚本
├── tests/
│   ├── smoke_test.sh             # 端到端冒烟测试
│   └── p1_test.sh                # P1 功能测试（401/403/200/rewrite/cors/429）
└── .github/workflows/ci.yml      # CI：审计 + compose 校验
```

---

## 7. 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| P0 | 仓库骨架、Apache-2.0、泄露审计、最小可运行环境 | 已完成 |
| P1 | 核心功能：key-auth、consumer-restriction 白名单 403、proxy-rewrite（头注入 + uri/regex_uri 路径重写）、CORS、limit-req 429、Prometheus | 已完成 |
| P2 | 自研插件从零实现与测试（gw-limit-req / gw-auth-log / gw-ws-conn / gw-session-affinity / gw-header-override） | 未开始 |
| P3 | 高可用：多 APISIX 实例 + LB + etcd 集群 + HA 测试 | 未开始 |
| P4 | 独立「网关配置」项目（`gateway-config` 仓库） | 未开始 |
| P5 | 文档、压测与收尾 | 未开始 |

---

## 8. 本地环境注意事项

- 当前环境 Docker Hub 拉取不可用，因此使用了本机已有镜像：APISIX `3.16.0-debian`、etcd `quay.io/coreos/etcd:v3.5.15`、redis `7-alpine`、`python:3.12-slim`（mock-upstream 构建用）。
- Prometheus 需要 **arm64** 镜像：amd64 镜像在本机 x86 模拟下 Go runtime 会崩溃（`lfstack.push fatal error`）。本地已把 arm64 镜像打 tag 为 `docker.io/prom/prometheus:v2.55.1`；compose 中仍写标准镜像名，正常网络环境下直接拉取即可。
- 若本机 Podman 虚拟机由命令行临时启动，可能随会话结束被回收；请先 `podman machine start` 或确认它常驻。
