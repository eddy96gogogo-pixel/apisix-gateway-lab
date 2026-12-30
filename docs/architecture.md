# 整体架构与操作验证指南

> APISIX Gateway Lab —— 一个独立、开源的 Apache APISIX 二开学习项目（Apache-2.0）。
> 本文档描述：整体架构、网关层功能、当前已实现的能力（P0–P2），以及**每一步操作 + 验证命令 + 期望输出**。

![整体架构图](./architecture.svg)

---

## 1. 整体架构

系统分**控制面**与**数据面**两条链路：

### 1.1 控制面（配置写入）

| 角色 | 说明 |
|---|---|
| 操作者（`scripts/setup.sh` / `curl` / 后续的配置项目） | 通过 Admin API 写入路由、Consumer、Credential、Upstream、plugin_metadata 等配置 |
| APISIX Admin API（`:9180`） | 管理面接口，需要 `X-API-KEY: lab-admin-key`（见 `deploy/apisix/config.yaml`） |
| etcd（`:2379`） | 所有网关配置的存储中心；Admin API 写这里，APISIX 实例 watch 变更并**热加载到内存**（无需重启） |

### 1.2 数据面（业务请求）

```
客户端（curl / 浏览器 / WS 客户端，带 X-API-KEY）
  │  HTTP :9080（普通 HTTP · 流式 HTTP · WebSocket 握手）
  ▼
APISIX 网关（数据面）
  ① 路由匹配：uri / methods / upstream_id，识别 Upgrade: websocket
  ② 插件链（priority 从高到低，任一插件可短路）：
      cors(4000) → gw-auth-log(3000) → key-auth(2500) → consumer-restriction(2400)
        → proxy-rewrite(1008) → gw-session-affinity(1005) → gw-quota(1002)
        → limit-req(1001) → gw-limit-req(1001, consumer 级) → prometheus
  ③ 转发到 upstream（mock-upstream:8080 / mock-upstream-b:8080）
  ④ 返回响应（含 CORS 响应头）；WS 升级后进入长连接透传
  ⑤ log 阶段：gw-auth-log 输出 401/403 脱敏 JSON；gw-quota 释放 HTTP/WS 槽位（timer）；prometheus 记录指标
```

### 1.3 依赖组件

| 组件 | 作用 |
|---|---|
| Redis `:6379`（db=2） | 运行时状态共享：限流计数（limit-req / gw-limit-req）、会话映射（gw-session-affinity）、统一配额槽位/令牌桶（gw-quota）。**不存配置、不存鉴权数据** |
| Prometheus `:9090` | 每 15s 抓取 `apisix:9091/apisix/prometheus/metrics`，支持 PromQL 查询 |
| APISIX 指标口 `:9091` | APISIX 暴露 Prometheus 格式指标 |
| mock-upstream `:8080` | 回显 method / path / headers / body；支持 `?sleep=` 慢响应与最小 WebSocket echo |
| mock-upstream-b `:8080`（宿主 8081） | 第二台回显上游（node=mock-b），用于会话亲和多节点验证 |

---

## 2. 服务容器与端口

| 容器名 | 镜像 | 端口 | 作用 |
|---|---|---|---|
| `gateway-lab_etcd_1` | `quay.io/coreos/etcd:v3.5.15` | 2379 | 配置存储 |
| `gateway-lab_apisix_1` | `apache/apisix:3.16.0-debian` | 9080 数据面 / 9180 Admin API / 9091 指标 | 网关本体 |
| `gateway-lab_redis_1` | `redis:7-alpine` | 6379 | 运行时共享状态 |
| `gateway-lab_mock-upstream_1` | 本地构建（`python:3.12-slim`） | 8080 | 回显上游 mock-a（HTTP echo + `?sleep=` + WS echo） |
| `gateway-lab_mock-upstream-b_1` | 本地构建（同上） | 8080（宿主 8081） | 回显上游 mock-b（多节点验证） |
| `gateway-lab_prometheus_1` | `prom/prometheus:v2.55.1` | 9090 | 指标采集与查询 |

启动顺序：`apisix` 依赖 `etcd` 健康（`depends_on: condition: service_healthy`）；其余服务同处 `gateway-lab` 桥接网络，通过容器名互相访问。

---

## 3. 网关层功能详解

### 3.1 一次请求的生命周期

1. **路由匹配**：按 `uri`（及 `methods`）选 route；未命中返回 404。
2. **插件链**：按插件优先级**从高到低**依次执行（数值大的先执行）；任一插件可短路返回（如 401/403/429）。
3. **转发上游**：连接 `upstream` 中的节点；流式路由可由 `gw-session-affinity` 覆盖到选中的单节点。
4. **响应返回**：header_filter / log 阶段插件（CORS 响应头、指标记录、槽位释放、失败日志）。

### 3.2 插件优先级与职责

| 优先级 | 插件 | 挂载/类型 | 作用 | 当前状态 |
|---|---|---|---|---|
| 4000 | `cors` | route / 内置 | 识别 `OPTIONS` 预检直接 200；正式请求补 `Access-Control-*` 响应头 | 已实现并验证 |
| 3000 | `gw-auth-log` | route / **P2 自研** | rewrite 阶段脱敏快照，log 阶段仅 401/403 输出单行 JSON（Key 只留 len+md5 指纹） | 已实现并验证 |
| 2500 | `key-auth` | route / 内置 | `X-API-KEY` → Credential → Consumer；`hide_credentials`；无/错 Key 返回 401 | 已实现并验证 |
| 2400 | `consumer-restriction` | route / 内置 | 白名单：项目是否开通该服务；未开通 → 403 | 已实现并验证 |
| 1008 | `proxy-rewrite` | route / 内置 | 身份头注入 `User-Id` / `Application-Id`，删除内部头；`uri` 固定重写 / `regex_uri` 正则重写 | 已实现并验证 |
| 1005 | `gw-session-affinity` | route / **P2 自研** | 按 `Request-Id` 粘滞上游节点（Redis 映射，滑动 TTL）；`plugin_metadata.draining_nodes` 优雅下线；Redis 故障降级本地 | 已实现并验证 |
| 1002 | `gw-quota` | **consumer** / **P2 自研** | 租户统一配额：普通 HTTP / 流式 HTTP（同 Request-Id 只占 1 槽）/ WS 连接共享并发槽位；可选令牌桶速率 | 已实现并验证 |
| 1001 | `limit-req` | route / 内置 | 服务级 QPS 总闸（`key=server_addr`，Redis 共享计数），超限 429 | 已实现并验证 |
| 1001 | `gw-limit-req` | **consumer** / **P2 自研** | 项目×服务差异化 QPS（`rates: {route_id: qps}` 查表，EVAL 令牌桶，`bucket_shards` 分桶） | 已实现并验证 |
| — | `prometheus` | route / 内置 | 记录 `apisix_http_status` 等指标，经 `:9091` 暴露 | 已实现并验证 |

> 注：已跳过 `gw-header-override`（无业务需求）；原计划的 `gw-ws-conn` 统计能力已合并进 `gw-quota` 的槽位 ZSET（可直接查看活跃连接/会话）。

### 3.3 示例路由一览（`scripts/setup.sh` 创建）

| route id | 入口 uri | 插件配置 | 用途 |
|---|---|---|---|
| `demo-echo` | `/echo` | key-auth + consumer-restriction(白名单 demo-project, demo-project-b, quota-demo) + proxy-rewrite(身份头) + gw-auth-log + prometheus + cors | 主示例：鉴权/白名单/身份头/CORS/失败日志 |
| `demo-rewrite` | `/rewrite/uri` (GET) | key-auth + 白名单 + proxy-rewrite `uri: /inner/echo` + prometheus | 路径重写：固定 uri |
| `demo-license` | `/wakeup/license/*` (POST) | key-auth + 白名单 + proxy-rewrite `regex_uri: ^/wakeup/license/(.*) → /license/$1` + prometheus | 路径重写：正则剥前缀 |
| `demo-limited` | `/limited` (GET) | key-auth + 白名单 + limit-req(`rate=2`, `burst=0`, `nodelay`, redis policy db=2, 429) + prometheus | 服务级限流演示 |
| `demo-stream` | `/stream` (POST) | key-auth + 白名单 + gw-session-affinity(两节点 + Redis 映射 + draining) + prometheus | 流式会话亲和 / 优雅下线 |
| `demo-ws` | `/ws` (GET, WebSocket) | key-auth + 白名单 + prometheus（`enable_websocket: true`） | WebSocket 升级与统一配额 |

### 3.4 对象模型

| 业务对象 | 网关对象 | 说明 |
|---|---|---|
| 项目（Project） | Consumer | `demo-project`、`demo-project-b`（gw-limit-req 配额演示）、`outsider`（未开通 403）、`quota-demo`（gw-quota 统一配额演示，quota=10） |
| API Key | Credential（挂在 Consumer 下） | `demo-app`/`demo-key-123456`、`demo-app-b`/`demo-key-b-222`、`outsider-app`/`outsider-key-999`、`quota-app`/`quota-key-333` |
| API 服务 | Route + Upstream | 6 条示例 route，共用 `echo-upstream`；`demo-stream` 由 `gw-session-affinity` 在两个 mock 节点间选择 |

---

## 4. 现有功能清单

### 已实现并验证（P0–P2）

- [x] `docker compose` 一键启动 6 个容器（etcd / redis / apisix / mock-upstream / mock-upstream-b / prometheus）
- [x] `scripts/setup.sh` 一键写入 Consumer / Credential / Upstream / 6 条 Route（幂等 PUT）
- [x] 路由转发、API Key 鉴权（401）、白名单（403）、身份头注入、路径重写（uri / regex_uri）、CORS 预检 200
- [x] 服务级限流 `limit-req`（Redis policy → 429）
- [x] Prometheus 指标采集与查询（`apisix_http_status`、`apisix_http_requests_total`）
- [x] **P2 自研插件 4 个**：
  - `gw-auth-log`：鉴权失败脱敏 JSON 日志（401/403）
  - `gw-limit-req`：项目×服务差异化 QPS（`rates` 查表 + EVAL 令牌桶 + bucket_shards 分桶）
  - `gw-session-affinity`：Request-Id 会话粘滞 + draining 优雅下线 + Redis 降级 + 租户隔离 key + DNS 解析缓存
  - `gw-quota`：租户统一配额（HTTP / 流式会话 / WS 连接共享并发槽位 + 可选令牌桶速率；ZSET 租约；fail_open）
- [x] mock-upstream 支持 `?sleep=` 慢响应与最小 WebSocket echo（并发/WS 场景验证）
- [x] 测试脚本：`smoke_test.sh`、`p1_test.sh`、`p2_auth_log_test.sh`、`p2_limit_req_test.sh`、`p2_session_affinity_test.sh`、`p2_quota_test.py`
- [x] 泄露审计脚本 + GitHub Actions CI（audit + compose 校验）
- [x] Apache-2.0 LICENSE / NOTICE / README / 架构图 / 流程图 / 本文档

### 待实现（路线图）

- P3：高可用（多 APISIX 实例 + LB + etcd 集群 + HA 测试、跨实例限流/亲和/配额）
- P4：独立配置项目（另一仓库 `gateway-config`）
- P5：文档完善、压测与收尾

---

## 5. 操作与验证

### 5.1 启动环境

```bash
podman machine start              # macOS Podman 虚拟机（Docker 用户跳过）
cd deploy
docker compose up -d --build
docker ps
```

**验证**：6 个容器均为 `Up`，etcd / redis 显示 `(healthy)`。

> 提示：修改 `mock-upstream/app.py` 后若容器仍是旧代码，先执行 `docker rmi localhost/gateway-lab_mock-upstream localhost/gateway-lab_mock-upstream-b` 再 `docker compose up -d --build --force-recreate`。

### 5.2 初始化网关配置

```bash
bash scripts/setup.sh
# 期望输出：gateway demo config applied
```

### 5.3 冒烟测试

```bash
bash tests/smoke_test.sh
# 期望：smoke ok: node=mock-a path=/echo user-id=demo-project application-id=demo-app
#       admin api ok
```

### 5.4 一键 P1 测试

```bash
bash tests/p1_test.sh
```

期望输出包含 9 项 PASS 及 `P1 tests passed`（401/403/200/uri 重写/regex_uri 重写/CORS 预检/12 并发 429/Admin API）。

### 5.5 手动验证 API Key 鉴权 / 白名单 / 路径重写 / CORS / 服务级限流

```bash
# 鉴权
curl -i http://127.0.0.1:9080/echo
curl -i -H 'X-API-KEY: wrong-key' http://127.0.0.1:9080/echo
curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/echo | jq

# 白名单 403
curl -i -H 'X-API-KEY: outsider-key-999' http://127.0.0.1:9080/echo

# 路径重写
curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/rewrite/uri | jq -c '{path}'
curl -sS -X POST -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/wakeup/license/get_public_key | jq -c '{path}'

# CORS 预检（不带 Key 也 200）
curl -i -X OPTIONS http://127.0.0.1:9080/echo -H 'Origin: http://example.com' -H 'Access-Control-Request-Method: POST'

# 服务级限流（12 并发 → 约 2x200 + 10x429）
for i in $(seq 1 12); do curl -s -o /dev/null -w '%{http_code} ' -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/limited & done; wait; echo
```

### 5.6 P2 插件一键测试

```bash
bash tests/p2_auth_log_test.sh          # gw-auth-log：401/403 脱敏 JSON 日志
bash tests/p2_limit_req_test.sh         # gw-limit-req：项目×服务差异 QPS / 分桶 / 隔离
bash tests/p2_session_affinity_test.sh  # gw-session-affinity：粘滞 / draining / 租户隔离 / Redis 降级
python3 tests/p2_quota_test.py          # gw-quota：HTTP / 流式 / WS 共享槽位 10
```

### 5.7 gw-quota 统一配额验证（quota-demo，quota=10）

**自动化**：`python3 tests/p2_quota_test.py` 覆盖 11 项断言：

1. 10 个并发慢 HTTP 全 200，第 11 个 429，完成后槽位释放
2. 同一 Request-Id 的 5 个 chunk 只占 1 个槽
3. 流式会话空闲 4s（`session_idle_ttl_ms`）后槽位自动过期
4. 10 条 WS 连接成功，第 11 条握手 429
5. 关闭 1 条 WS 释放 1 槽，可建立新连接
6. 共享池：7 条 WS + 3 个在途 HTTP = 10 槽；额外 HTTP / 新流式会话 → 429
7. 慢 HTTP 完成后释放槽位；流式会话占 1 槽（7 WS + 1 会话 = 8）
8. 关闭全部 WS 后只剩 1 个流式会话槽；空闲后过期归 0
9. `Sequence-Id=-1` 按普通 HTTP 处理（响应结束即释放）
10. Redis 停机时 fail_open 放行（warn 日志），恢复后正常
11. 全部历史测试回归通过

**手动感受**：

```bash
# 查看租户配额槽位（ZSET：member=槽位、score=过期时间毫秒；普通 HTTP 用 req:、会话用 sess:、WS 用 ws:）
docker exec gateway-lab_redis_1 redis-cli -n 2 ZRANGE 'gw:quota:{quota-demo}:slot' 0 -1

# 观察 10 并发慢 HTTP（mock-upstream 支持 sleep 参数）
for i in $(seq 1 10); do curl -s -o /dev/null -w '%{http_code} ' -H 'X-API-KEY: quota-key-333' 'http://127.0.0.1:9080/echo?sleep=1.5' & done
sleep 0.4
docker exec gateway-lab_redis_1 redis-cli -n 2 ZCARD 'gw:quota:{quota-demo}:slot'   # 期望：10
curl -s -o /dev/null -w '11th=%{http_code}\n' -H 'X-API-KEY: quota-key-333' http://127.0.0.1:9080/echo  # 429
wait

# 同一 Request-Id 的多个 chunk 只占 1 槽（/stream）
curl -s -o /dev/null -w 'seq1=%{http_code} ' -X POST -H 'X-API-KEY: quota-key-333' -H 'Request-Id: demo-rid-1' -H 'Sequence-Id: 1' http://127.0.0.1:9080/stream
curl -s -o /dev/null -w 'seq2=%{http_code} ' -X POST -H 'X-API-KEY: quota-key-333' -H 'Request-Id: demo-rid-1' -H 'Sequence-Id: 2' http://127.0.0.1:9080/stream
docker exec gateway-lab_redis_1 redis-cli -n 2 ZRANGE 'gw:quota:{quota-demo}:slot' 0 -1   # 仅 1 个 sess:demo-rid-1
```

**WS 验证**：用 `python3 tests/p2_quota_test.py` 中的 `WSConn`（或任意 WS 客户端连接 `ws://127.0.0.1:9080/ws`，请求头 `X-API-KEY: quota-key-333`），连续建立 10 条连接，第 11 条握手返回 429。

### 5.8 会话亲和（demo-stream）验证

```bash
# 同一 Request-Id 的 seq 1..4 始终落到同一 node
for s in 1 2 3 4; do curl -sS -X POST -H 'X-API-KEY: demo-key-123456' -H 'Request-Id: rid-x' -H "Sequence-Id: $s" http://127.0.0.1:9080/stream | jq -r .node; done

# 优雅下线：把 mock-b 标记为 draining（只影响新会话，已有会话继续）
curl -s -o /dev/null -X PUT http://127.0.0.1:9180/apisix/admin/plugin_metadata/gw-session-affinity -H 'X-API-KEY: lab-admin-key' -H 'Content-Type: application/json' -d '{"draining_nodes":["mock-upstream-b:8080"]}'

# 恢复
curl -s -o /dev/null -X PUT http://127.0.0.1:9180/apisix/admin/plugin_metadata/gw-session-affinity -H 'X-API-KEY: lab-admin-key' -H 'Content-Type: application/json' -d '{"draining_nodes":[]}'
```

### 5.9 查看 Admin API 配置 / Prometheus 指标

```bash
curl -sS -H 'X-API-KEY: lab-admin-key' http://127.0.0.1:9180/apisix/admin/routes/demo-echo | jq '.value | {uri, plugins}'
curl -sS -H 'X-API-KEY: lab-admin-key' http://127.0.0.1:9180/apisix/admin/consumers/quota-demo | jq '.value.plugins'
curl -s http://127.0.0.1:9091/apisix/prometheus/metrics | grep '^apisix_'
curl -s 'http://127.0.0.1:9090/api/v1/targets' | jq -r '.data.activeTargets[] | [.labels.job, .scrapeUrl, .health] | @tsv'
curl -s --data-urlencode 'query=sum(apisix_http_status) by (code)' 'http://127.0.0.1:9090/api/v1/query' | jq '.data.result'
```

### 5.10 停止与清理

```bash
cd deploy
docker compose down        # 停止容器（保留 etcd 数据卷）
docker compose down -v     # 停止并清空数据卷
```

### 5.11 操作步骤速查表

| 步骤 | 命令 | 期望结果 |
|---|---|---|
| 启动 | `cd deploy && docker compose up -d --build` | 6 个容器 Up |
| 初始化 | `bash scripts/setup.sh` | `gateway demo config applied` |
| 冒烟 | `bash tests/smoke_test.sh` | `smoke ok: ...` + `admin api ok` |
| P1 测试 | `bash tests/p1_test.sh` | 9 项 PASS |
| 鉴权失败 | `curl -i http://127.0.0.1:9080/echo` | 401 `Missing API key` |
| 白名单拦截 | `curl -i -H 'X-API-KEY: outsider-key-999' http://127.0.0.1:9080/echo` | 403 `The consumer_name is forbidden.` |
| 固定重写 | `curl -sS -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/rewrite/uri` | path=/inner/echo |
| 正则重写 | `curl -sS -X POST -H 'X-API-KEY: demo-key-123456' http://127.0.0.1:9080/wakeup/license/get_public_key` | path=/license/get_public_key |
| 服务限流 | 12 并发 `/limited` | 约 2×200 + 10×429 |
| 统一配额 | `python3 tests/p2_quota_test.py` | 11 项 PASS |
| 会话亲和 | `bash tests/p2_session_affinity_test.sh` | 8 项 PASS |
| 项目 QPS | `bash tests/p2_limit_req_test.sh` | 7 项 PASS |
| 失败日志 | `bash tests/p2_auth_log_test.sh` | 4 项 PASS |
| 查指标 | `curl 'http://127.0.0.1:9090/api/v1/query?query=...'` | 返回 PromQL 结果 |

---

## 6. 目录结构

```
apisix_gateway/
├── LICENSE / NOTICE / README.md
├── deploy/
│   ├── docker-compose.yml        # 6 个容器编排（含 mock-upstream-b）
│   ├── apisix/config.yaml        # APISIX 配置（插件列表、etcd、admin key、指标口）
│   └── prometheus/prometheus.yml # 抓取 apisix:9091/apisix/prometheus/metrics
├── docs/
│   ├── architecture.md           # 本文档
│   ├── architecture.svg          # 整体架构图
│   ├── flow-overall.svg          # 请求处理完整流程图
│   ├── flow-gw-limit-req.svg     # gw-limit-req 详细流程图
│   └── flow-gw-quota.svg         # gw-quota 详细流程图
├── mock-upstream/                # 回显上游（HTTP echo + sleep 参数 + WS echo）
├── plugins/
│   ├── apisix/plugins/           # 自研 Lua 插件源码（APISIX 模块路径）
│   │   ├── gw-auth-log.lua
│   │   ├── gw-limit-req.lua
│   │   ├── gw-session-affinity.lua
│   │   └── gw-quota.lua
│   ├── gw-auth-log/README.md
│   ├── gw-limit-req/README.md
│   ├── gw-session-affinity/README.md
│   └── gw-quota/README.md
├── scripts/
│   ├── setup.sh                  # 初始化 Consumer / Credential / Upstream / 6 条 Route
│   └── audit_leaks.sh            # 泄露审计
├── tests/
│   ├── smoke_test.sh
│   ├── p1_test.sh
│   ├── p2_auth_log_test.sh
│   ├── p2_limit_req_test.sh
│   ├── p2_session_affinity_test.sh
│   └── p2_quota_test.py
└── .github/workflows/ci.yml      # CI：审计 + compose 校验
```

---

## 7. 流程图

| 图 | 说明 | 文件 |
|---|---|---|
| 整体架构 | 分层架构（调用方 / 网关 / 服务层 / 控制面 / 基础设施） | `docs/architecture.svg` |
| 请求处理完整流程 | 10 个插件按 priority 的完整链路、短路分支与 log 阶段 | `docs/flow-overall.svg` |
| gw-quota 详细流程 | 统一配额：请求分类 → 三个 EVAL → 租约/心跳/释放/降级 | `docs/flow-gw-quota.svg` |
| gw-limit-req 详细流程 | 项目×服务差异限流：token bucket EVAL / local / 预检 / 降级 | `docs/flow-gw-limit-req.svg` |

![请求处理完整流程](./flow-overall.svg)

![gw-quota 流程图](./flow-gw-quota.svg)

---

## 8. 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| P0 | 仓库骨架、Apache-2.0、泄露审计、最小可运行环境 | 已完成 |
| P1 | 核心功能：key-auth、consumer-restriction 白名单 403、proxy-rewrite（头注入 + uri/regex_uri）、CORS、limit-req 429、Prometheus | 已完成 |
| P2 | 自研插件：`gw-auth-log`、`gw-limit-req`、`gw-session-affinity`、`gw-quota`（统一配额，合并 WS 统计）＋ 测试与流程图 | 已完成 |
| P3 | 高可用：多 APISIX 实例 + LB + etcd 集群 + HA 测试（跨实例限流/会话/配额） | 未开始 |
| P4 | 独立「网关配置」项目（`gateway-config` 仓库） | 未开始 |
| P5 | 文档、压测与收尾 | 未开始 |

---

## 9. 本地环境注意事项

- 当前环境 Docker Hub 拉取不可用，因此使用本机已有镜像：APISIX `3.16.0-debian`、etcd `quay.io/coreos/etcd:v3.5.15`、redis `7-alpine`、`python:3.12-slim`。
- Prometheus 需要 **arm64** 镜像（amd64 镜像在本机 x86 模拟下 Go runtime 崩溃）；本地已把 arm64 镜像打 tag 为 `docker.io/prom/prometheus:v2.55.1`。
- Podman 虚拟机可能随会话结束被回收；执行前先 `podman machine start`。
- `mock-upstream` 代码变更后需重建镜像（必要时先 `docker rmi` 本地镜像），否则容器仍跑旧代码。
