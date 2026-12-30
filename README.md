<div align="center">
  <img src="docs/assets/banner.svg" alt="APISIX Gateway Lab" width="100%">

  # APISIX Gateway Lab

  **基于 Apache APISIX 的高可用 API 网关学习项目 · 4 个自研 Lua 插件 · 全链路验证**

  <p>
    一个独立、开源（Apache-2.0）的网关学习项目：用 <strong>3×APISIX + Nginx LB + 3 节点 etcd + Redis + Prometheus</strong>
    搭建可本地运行的高可用网关环境，并从零实现 <strong>gw-auth-log / gw-limit-req / gw-session-affinity / gw-quota</strong>
    四个通用插件，配套 P1 / P2 / HA / 压测全套自动化测试与流程图文档。
  </p>

  [![License](https://img.shields.io/badge/License-Apache--2.0-4f46e5.svg?style=for-the-badge)](LICENSE)
  [![APISIX](https://img.shields.io/badge/Apache_APISIX-3.16-0284c7.svg?style=for-the-badge)](deploy/docker-compose.yml)
  [![OpenResty](https://img.shields.io/badge/OpenResty-Lua-00a86b.svg?style=for-the-badge)](plugins/apisix/plugins)
  [![Nginx](https://img.shields.io/badge/Nginx-LB-009639.svg?style=for-the-badge)](deploy/lb)
  [![etcd](https://img.shields.io/badge/etcd-3--node-419eda.svg?style=for-the-badge)](deploy/docker-compose.yml)
  [![Redis](https://img.shields.io/badge/Redis-shared_state-dc382d.svg?style=for-the-badge&logo=redis&logoColor=white)](deploy/docker-compose.yml)
  [![Prometheus](https://img.shields.io/badge/Prometheus-metrics-e6522c.svg?style=for-the-badge&logo=prometheus&logoColor=white)](deploy/prometheus/prometheus.yml)

  <sub>个人自学项目 · 与任何公司无关 · 不含任何公司代码 / 服务 / 数据</sub>
</div>

---

## 📖 目录

- [项目简介](#-项目简介)
- [核心能力](#-核心能力)
- [网关插件链](#-网关插件链)
- [界面预览](#-界面预览)
- [系统架构](#-系统架构)
- [高可用部署](#-高可用部署)
- [项目结构](#-项目结构)
- [快速开始](#-快速开始)
- [测试与压测](#-测试与压测)
- [路线图](#-路线图)
- [配套项目](#-配套项目)
- [许可证与声明](#-许可证与声明)

---

## 🧭 项目简介

想真正理解 API 网关，光会调 APISIX 配置是不够的：鉴权怎么和身份头配合、限流怎么在多实例下仍然精确、
流式接口怎么保持会话、WebSocket 怎么纳入统一配额、节点挂了怎么不中断——这些都要自己搭一套并压测验证。

| 想解决的问题 | 本项目做的事 |
| --- | --- |
| 网关鉴权、白名单、身份透传怎么串起来 | key-auth → consumer-restriction → proxy-rewrite（注入 User-Id / Application-Id） |
| 流式接口的路径/会话怎么处理 | 路径重写（固定 uri / regex_uri）、gw-session-affinity 按 Request-Id 粘滞上游 + draining 优雅下线 |
| 多实例下限流/配额怎么精确 | 限流与配额状态全部落 Redis（EVAL 原子）：服务级 limit-req、项目×服务 gw-limit-req、租户统一配额 gw-quota |
| HTTP / 流式 / WebSocket 怎么统一额度 | gw-quota：普通 HTTP、流式会话（同 Request-Id 只占 1 槽）、WS 长连接共享并发槽位 + 可选令牌桶 |
| 鉴权失败如何排查又不泄露 Key | gw-auth-log：401/403 输出脱敏单行 JSON（Key 只留 len+md5 指纹） |
| 上线前怎么确认高可用 | 3 台 APISIX + LB + 3 节点 etcd，HA-1~HA-9 自动化测试（故障切换 / 配置一致 / 跨实例精确 / etcd 单点故障） |

> 本项目是个人自学的实验项目，本地优先，不依赖任何公司的代码、服务、域名或数据。

---

## ✨ 核心能力

- **高可用网关环境**：Nginx LB + 3×APISIX（无状态，共享 config.yaml/plugins）+ 3 节点 etcd（quorum 2/3）+ Redis + Prometheus + 2 个 mock 上游，共 11 个容器一键拉起
- **P1 核心链路**：key-auth（401）、consumer-restriction 白名单（403）、proxy-rewrite 身份头 + 路径重写、CORS 预检 200、服务级 limit-req（429）、Prometheus 指标
- **P2 自研插件（统一 gw- 前缀，Lua 从零实现）**：
  - **gw-auth-log**：鉴权失败脱敏日志
  - **gw-limit-req**：项目×服务差异化 QPS（rates 查表 + EVAL 令牌桶 + bucket_shards 分桶 + local 策略）
  - **gw-session-affinity**：Request-Id 会话粘滞 / 滑动 TTL / plugin_metadata 优雅下线 / Redis 降级 / 租户隔离 key
  - **gw-quota**：租户统一配额（HTTP+流式+WS 共享 ZSET 槽位 + WS 心跳续租 + 空闲回收 + 可选速率令牌桶 + fail_open）
- **可观测**：Prometheus 抓取 3 个 APISIX 实例（apisix_http_status 等指标）；响应头 X-Apisix-Addr 标识实例
- **测试体系**：smoke / P1 / 4 个 P2 插件测试 / HA-1~HA-9，共 7 个测试脚本；tests/run_all.sh 一键全量回归
- **压测基线**：scripts/loadtest.sh 经 LB 压测（无鉴权 + 鉴权链路），报告见 docs/loadtest-report.md
- **完整文档**：架构图、请求完整流程、插件详细流程图、高可用拓扑图、插件 README

---

## 🧩 网关插件链

一次请求按 priority 从高到低执行，任一插件可短路返回（401/403/429/200 预检），log 阶段仍执行：

| 优先级 | 插件 | 类型 | 作用 |
| --- | --- | --- | --- |
| 4000 | cors | 内置 | OPTIONS 预检直接 200；补 Access-Control-* 响应头 |
| 3000 | **gw-auth-log** | 自研 | rewrite 脱敏快照；log 阶段仅 401/403 输出 JSON |
| 2500 | key-auth | 内置 | X-API-KEY → Credential → Consumer（401） |
| 2400 | consumer-restriction | 内置 | 白名单：项目是否开通该服务（403） |
| 1008 | proxy-rewrite | 内置 | 注入 User-Id / Application-Id；uri / regex_uri 重写 |
| 1005 | **gw-session-affinity** | 自研 | Request-Id 粘滞上游 + draining + Redis 降级 |
| 1002 | **gw-quota** | 自研（Consumer） | 租户统一配额：HTTP / 流式 / WS 共享槽位 + 可选速率 |
| 1001 | limit-req | 内置（Route） | 服务级 QPS 总闸（key=host，Redis 共享桶） |
| 1001 | **gw-limit-req** | 自研（Consumer） | 项目×服务差异化 QPS（rates 查表） |
| — | prometheus | 内置 | route 指标 → :9091 |

每个插件的详细字段与实现要点见 plugins/<name>/README.md。

---

## 🖼️ 界面预览

| 整体架构 | 高可用部署与故障切换 |
| --- | --- |
| ![整体架构](docs/assets/architecture.png) | ![高可用部署](docs/assets/ha-deployment.png) |
| **gw-quota 统一配额流程** | **Prometheus 抓取 3 个实例（3/3 up）** |
| ![gw-quota 流程图](docs/assets/flow-gw-quota.png) | ![Prometheus Targets](docs/assets/screenshot-prometheus.png) |

其他图示：请求处理完整流程 docs/assets/flow-overall.png；原始 SVG 见 docs/。

---

## 🏗️ 系统架构

~~~mermaid
flowchart LR
    C["客户端 curl / 浏览器 / WS"] --> LB["Nginx LB :9080<br/>round-robin / 故障重试"]
    LB --> A1["apisix-1 :9080<br/>admin 9180 / metrics 9091"]
    LB --> A2["apisix-2 :9080<br/>admin 9181 / metrics 9092"]
    LB --> A3["apisix-3 :9080<br/>admin 9182 / metrics 9093"]
    A1 --> E[("etcd 集群 :2379 ×3<br/>quorum 2/3")]
    A2 --> E
    A3 --> E
    A1 --> R[("Redis :6379<br/>限流计数 / 会话映射 / 配额槽位")]
    A2 --> R
    A3 --> R
    A1 --> U["mock-upstream :8080 (mock-a)<br/>mock-upstream-b :8081 (mock-b)"]
    A2 --> U
    A3 --> U
    P["Prometheus :9090"] -.-> A1
    P -.-> A2
    P -.-> A3
    CP["控制面：scripts/setup.sh · gateway-config"] --> ADM["APISIX Admin API"]
    ADM --> E
~~~

**数据流**：客户端 → LB → APISIX（路由匹配 → 插件链 → 转发）→ 上游；配置写 etcd 后所有实例 watch 热加载；限流/会话/配额等运行时状态落 Redis 由 3 个实例共享；Prometheus 抓 3 个实例的 :9091。

---

## 🛡️ 高可用部署

本地即按高可用形态部署（3×APISIX + LB + 3 节点 etcd），tests/ha_test.py 覆盖 9 项：

| 编号 | 场景 | 验证内容 |
| --- | --- | --- |
| HA-1 | LB 分发 | 30 次请求覆盖 ≥2 台 APISIX（X-Apisix-Addr） |
| HA-2 | 实例故障切换 / 恢复 | 停 apisix-2 后 20/20 请求 200；重启后重新纳入 |
| HA-3 | 配置一致性 | Admin 写/删 route → 3 个 Admin 都可见，LB 立即生效 |
| HA-4 | 跨实例限流精确 | 12 并发 /limited 跨 3 实例 → 约 2×200 + 10×429 |
| HA-5 | 跨实例会话亲和 | 同 Request-Id 9 个 chunk 命中 3 实例仍落同一 mock 节点 |
| HA-6 | 跨实例统一配额 | 10 条 WS 跨 3 实例通过，第 11 条握手 429 |
| HA-7 | Redis 故障降级 | pause Redis 期间请求 200（fail_open）；恢复立即可用 |
| HA-8 | draining 经 LB | 新会话避开 draining 节点，已有会话继续 |
| HA-9 | etcd 节点故障 | 停 etcd-1（quorum 2/3）：数据面 200，Admin 写入重试成功并传播 |

---

## 🗂️ 项目结构

~~~text
apisix_gateway/
├── deploy/                        高可用环境编排
│   ├── docker-compose.yml         3 etcd + 3 apisix + lb + redis + 2 mock + prometheus
│   ├── apisix/config.yaml         插件列表 / etcd 3 节点 / dns_resolver_valid / X-Apisix-Addr
│   ├── lb/                        nginx.conf.template + 40-resolver.sh（动态 DNS resolve）
│   └── prometheus/prometheus.yml  抓取 apisix-1/2/3:9091
├── plugins/
│   ├── apisix/plugins/            自研 Lua 插件源码
│   │   ├── gw-auth-log.lua
│   │   ├── gw-limit-req.lua
│   │   ├── gw-session-affinity.lua
│   │   ├── gw-quota.lua
│   │   └── gw_common.lua          公共模块（header / stream / redis_eval / keepalive）
│   └── gw-*/README.md             各插件说明
├── mock-upstream/                 回显上游（HTTP echo + ?sleep= + WebSocket echo）
├── scripts/
│   ├── setup.sh                   一键初始化 Consumer / Key / Upstream / 6 条 Route（jq 生成）
│   ├── loadtest.sh                经 LB 压测基线
│   └── audit_leaks.sh             泄露审计
├── tests/                         smoke / p1 / p2_* / ha / run_all / lib
├── docs/                          架构图、流程图、压测报告、本项目的详细文档
└── .github/workflows/ci.yml       泄露审计 + compose 校验
~~~

详细文档：[docs/architecture.md](docs/architecture.md)（架构 / 操作验证 / 排障备注）、[docs/loadtest-report.md](docs/loadtest-report.md)。

---

## 🚀 快速开始

环境要求：Docker 或 Podman（macOS 用 Podman 虚拟机）、curl、jq、ab（压测可选）。

~~~bash
# 1) 启动 11 个容器（3 etcd + 3 APISIX + LB + Redis + 2 mock + Prometheus）
podman machine start              # macOS Podman 用户；Docker 用户跳过
cd deploy && docker compose up -d --build

# 2) 初始化网关配置（Consumer / Key / Upstream / 6 条路由）
bash scripts/setup.sh

# 3) 冒烟测试
bash tests/smoke_test.sh
~~~

关键入口：

| 组件 | 地址 / 端口 |
| --- | --- |
| 网关统一入口（LB） | http://127.0.0.1:9080 |
| Admin API（3 个实例） | 9180 / 9181 / 9182（X-API-KEY: lab-admin-key） |
| Prometheus | http://127.0.0.1:9090 |
| 指标端口 | 9091 / 9092 / 9093 |
| etcd（etcd-1） | 2379 |

> 从旧单实例环境升级：先 docker compose down -v 清理旧 etcd 卷；实例重启后若 LB 暂时 502/504，等待几秒或执行 docker exec gateway-lab_lb_1 nginx -s reload。

---

## 🧪 测试与压测

~~~bash
# 全量回归：smoke + P1 + 4 个 P2 插件测试 + HA-1~HA-9
bash tests/run_all.sh        # 期望结尾：ALL TESTS PASSED
~~~

| 脚本 | 覆盖内容 |
| --- | --- |
| tests/smoke_test.sh | 401 / 200 / 身份头注入 / Admin API |
| tests/p1_test.sh | 401/403/200、uri/regex_uri 重写、CORS、429、Admin API |
| tests/p2_auth_log_test.sh | 401/403 脱敏 JSON 日志（跨 3 实例聚合） |
| tests/p2_limit_req_test.sh | 项目×服务差异 QPS、分桶、local 策略、隔离 |
| tests/p2_session_affinity_test.sh | 粘滞、draining、租户隔离、Redis 降级 |
| tests/p2_quota_test.py | HTTP / 流式 / WS 共享槽位 10、空闲过期、Redis 故障 |
| tests/ha_test.py | HA-1 ~ HA-9 高可用专项 |
| scripts/loadtest.sh | 经 LB 压测 /load/noauth、/load/auth（临时路由自动清理） |

本地共享 VM 压测基线（ab，n=3000，3 实例 + LB + Python mock 上游）：

| 场景 | 并发 | RPS | P99 | Failed |
| --- | --- | --- | --- | --- |
| /load/noauth | c=50 | 2788.78 | 30 ms | 0 |
| /load/auth | c=50 | 2789.49 | 21 ms | 0 |
| /load/noauth | c=100 | 2755.59 | 50 ms | 0 |
| /load/auth | c=100 | 2567.97 | 45 ms | 0 |

详细环境、Redis 基准（单分片 EVAL ≈ 20.6 万 ops/s）与瓶颈分析见 docs/loadtest-report.md。

---

## 🗺️ 路线图

| 阶段 | 内容 | 状态 |
| --- | --- | --- |
| P0 | 仓库骨架、Apache-2.0、泄露审计、最小可运行环境 | ✅ 已完成 |
| P1 | key-auth / 白名单 / proxy-rewrite / CORS / limit-req / Prometheus | ✅ 已完成 |
| P2 | 4 个自研插件（gw-auth-log / gw-limit-req / gw-session-affinity / gw-quota）+ 测试 + 流程图 | ✅ 已完成 |
| P3 | 3×APISIX + Nginx LB + 3 节点 etcd + HA-1~HA-9 | ✅ 已完成 |
| P4 | 独立配置项目 gateway-config（FastAPI + SQLite） | ✅ 已完成 |
| P5 | 压测基线报告、文档与泄露审计收尾 | ✅ 已完成 |

---

## 🔗 配套项目

- **gateway-config**：独立的网关配置管理项目（FastAPI + SQLite + Web 页面 / JSON API / CLI，支持多 Admin 地址同步与 prune 对账）：https://github.com/eddy96gogogo-pixel/gateway-config

---

## 📄 许可证与声明

- 许可证：[Apache-2.0](./LICENSE)
- 本项目为个人自学项目，独立编写，与任何公司无关，不包含任何公司代码、配置或数据。
- 基于 Apache APISIX（Apache-2.0）公开文档与开源生态实现。
