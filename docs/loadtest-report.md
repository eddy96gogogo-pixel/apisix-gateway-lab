# 压测基线报告（P5）

本文记录 gateway-lab（3×APISIX + Nginx LB + 3 节点 etcd）的本地压测基线、Redis 计数基准与瓶颈观察。数据仅代表本机 Podman 共享虚拟机上的**相对基线**，不代表生产 SLA。

## 1. 测试环境

- 宿主：macOS（Apple Silicon）+ Podman 虚拟机 **4 CPU / 8 GiB**
- 部署（11 容器，全部 arm64）：3×APISIX 3.16（:9080，Admin 9180/9181/9182）+ Nginx LB 1.27-alpine（:9080）+ 3×etcd 3.5（quorum 2/3）+ Redis 7（:6379）+ 2×mock-upstream（Python 3.12）+ Prometheus（:9090）
- 压测工具：ApacheBench（`ab`），每场景 3000 请求；ab 默认每个请求新建 TCP 连接（不启用 keep-alive）
- 被测路径：客户端 → LB :9080 → 3×APISIX（round-robin）→ mock-upstream:8080（HTTP echo，回显 JSON）
- 临时路由（`scripts/loadtest.sh` 创建，结束后 trap 清理）：
  - `/load/noauth`：无鉴权，仅 `prometheus` 插件（测纯转发 + 指标）
  - `/load/auth`：`key-auth` + `consumer-restriction` 白名单 + `proxy-rewrite`（身份头注入）+ `prometheus`（测典型鉴权链路）

## 2. 压测结果（最终基线）

| 场景 | 并发 | 完成请求 | Failed | RPS | 平均每请求耗时 | P50 | P95 | P99 |
|---|---|---|---|---|---|---|---|---|
| /load/noauth | c=50 | 3000 | 0 | **2788.78** | 17.93 ms | 17 ms | 21 ms | 30 ms |
| /load/auth | c=50 | 3000 | 0 | **2789.49** | 17.92 ms | 18 ms | 20 ms | 21 ms |
| /load/noauth | c=100 | 3000 | 0 | **2755.59** | 36.29 ms | 35 ms | 44 ms | 50 ms |
| /load/auth | c=100 | 3000 | 0 | **2567.97** | 38.94 ms | 38 ms | 43 ms | 45 ms |

观察：

- 0 Failed、P99 ≤ 50 ms（c=100 时仍稳定）；
- 带鉴权（key-auth + 白名单 + proxy-rewrite）与无鉴权吞吐基本一致（c=50 几乎相同），说明内存型插件链开销很小；
- c=50 → c=100 吞吐基本持平（约 2.6~2.8k rps），当前已接近瓶颈（见第 4 节）。

## 3. Redis 基准（P2 实测）

| 操作 | 结果（单 Redis 单分片，-c 50） |
|---|---|
| 我们的令牌桶 Lua EVAL（gw-limit-req / gw-quota 同类脚本） | **约 205,761 ops/s**（p50 0.2 ms） |
| 裸 GET 对照 | 约 306,748 ops/s（p50 0.087 ms） |

按 10 万 QPS 估算（每请求 1~2 次限流相关 Redis 操作，如 limit-req + gw-quota 的 EVAL 及异步释放）：

- 约需 10~20 万 ops/s → **2~3 个 Redis 主分片**（留余量）；
- 单热点 key 受单分片单线程限制：用 gw-limit-req 的 `bucket_shards` 打散、或本地预检，避免单热点；
- 我们的 EVAL 只比裸 GET 慢约 1/3，单请求 1 次 RTT 的设计对 10 万 QPS 目标足够。

## 4. 瓶颈与实验发现（重要）

1. **mock 上游 backlog 限制**：mock-upstream 用 Python `ThreadingHTTPServer`，默认 `request_queue_size=5`。c=100 时出现大量超时（RPS 49、P99 53~61 s、Failed 24~41）。将 backlog 调到 **128**（`EchoServer.request_queue_size`）后，c=100 稳定 **0 Failed**（见第 2 节）。→ 压测里首先打满的是上游 mock，而不是网关。
2. **镜像架构影响巨大**：LB（nginx）与 mock（python）最初是 amd64 镜像在 arm64 虚拟机里模拟运行，同脚本只有 **约 465 rps**（P99 2.4 s）；换成 arm64 镜像后提升到 **约 2.7k rps**（≈6 倍）。本地压测一定要用与宿主同架构的镜像。
3. **共享 VM 上限**：本机 4 CPU / 8 GiB 同时跑 11 个容器 + Prometheus 抓取，属于过载共享环境；单实例直连此前测得约 5.8k rps（同 VM），3 实例经 LB 仍约 2.7k rps，说明当前瓶颈在共享 VM / mock 上游，而不是 APISIX 无法水平扩展。
4. **生产容量估算（经验值，需按压测校准）**：单台 APISIX 4~8C 带插件链约 1~2 万 rps → 10 万 QPS 需 10~12 台 APISIX + LB（N+2 冗余）；Redis 按第 3 节规划 2~3 个主分片；上游 TTS 容量往往是真正瓶颈，需要单独评估。
5. **本机测试口径**：ab 未启用 keep-alive、未测 TLS/大响应体/流式 chunk；真实流式 TTS 场景需按 chunk 数与响应体大小重新压测。

## 5. 复现方式

~~~bash
# 前置：gateway-lab 环境已启动（docker compose up -d）并执行过 scripts/setup.sh
# 可用性检查：curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9080/echo  应返回 401
bash scripts/loadtest.sh
~~~

脚本会临时创建 /load/noauth 与 /load/auth 两条路由并压测，退出时自动删除。

## 6. 结论

- 3 实例 + LB 在本机共享环境下稳定达到 **约 2.6~2.8k rps、P99 ≤ 50 ms、0 失败请求**（受共享 VM 与 Python 上游限制）；
- 鉴权插件链开销可忽略；跨实例限流/会话/配额的正确性由 HA-4/5/6 单独验证；
- 提升测试可信度的下一步：换高性能上游（Go/Rust echo 或真实 TTS）、使用 wrk/k6 保持长连接、在生产同规格机器上重测单机容量；按第 3 节与第 4 节公式换算实例数/Redis 分片。
