# APISIX Gateway Lab

一个独立、开源的 Apache APISIX 二开学习项目：从零搭建带高可用的 API 网关，并从零实现若干通用网关插件。

> 本项目为个人学习项目，独立编写，与任何公司无关，不包含任何第三方专有代码或配置。

## 目标

- 用 Apache APISIX + etcd + Redis + Prometheus 搭建可本地运行的网关环境
- 覆盖常见网关能力：认证、白名单、身份头注入、路径重写、CORS、两级限流、可观测性
- 从零实现通用插件（统一 `gw-` 前缀）：
  - `gw-quota`：租户统一配额（HTTP / 流式会话 / WS 连接共享并发槽位 + 可选令牌桶）
  - `gw-limit-req`：按路由查表的差异化限流（项目 × 服务 QPS）
  - `gw-auth-log`：鉴权失败明细日志（脱敏快照）
  - `gw-session-affinity`：会话亲和路由、Redis/shared dict 降级、优雅下线
- 说明：gw-ws-conn 统计已合并入 gw-quota 槽位 ZSET；gw-header-override 无业务需求不实现
- 支持多实例部署与高可用测试（负载均衡、故障切换、配置一致性、跨实例限流）

## 目录结构

```
├── deploy/                  # docker compose、APISIX 配置、Prometheus 配置
│   ├── docker-compose.yml
│   ├── apisix/config.yaml
│   └── prometheus/prometheus.yml
├── plugins/                 # 自研 Lua 插件（P2 阶段实现）
├── mock-upstream/           # 回显上游服务，用于验证路由/头/路径重写
├── scripts/                 # 初始化、优雅下线、泄露审计等脚本
├── tests/                   # 集成测试脚本
├── docs/                    # 架构、插件设计、HA 与测试报告
└── .github/workflows/       # CI（泄露审计 + 配置校验）
```

## 快速开始

```bash
# 1. 启动环境（APISIX + etcd + Redis + Prometheus + mock-upstream）
cd deploy && docker compose up -d

# 2. 初始化网关配置（Consumer / Credential / Route）
bash ../scripts/setup.sh

# 3. 冒烟测试
bash ../tests/smoke_test.sh
```

## 分阶段路线

| 阶段 | 内容 |
|---|---|
| P0 | 仓库骨架、开源协议、泄露审计、最小可运行环境 |
| P1 | 网关核心功能：key-auth、白名单、proxy-rewrite、CORS、限流、Prometheus |
| P2 | 自研插件：gw-auth-log / gw-limit-req / gw-session-affinity / gw-quota（已完成） |
| P3 | 高可用部署（多 APISIX 实例 + LB + etcd 集群）与 HA 测试 |
| P4 | 配套的独立网关配置项目（见 `gateway-config` 仓库） |
| P5 | 文档、压测与收尾 |

## 许可证

[Apache-2.0](./LICENSE)
