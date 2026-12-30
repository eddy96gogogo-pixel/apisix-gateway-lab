# APISIX Gateway Lab

一个独立、开源的 Apache APISIX 二开学习项目（Apache-2.0）：从零搭建带高可用的 API 网关，并从零实现若干通用网关插件。

> 本项目为个人学习项目，独立编写，与任何公司无关，不包含任何第三方专有代码或配置。

## 自研插件（统一 `gw-` 前缀）

- `gw-auth-log`：鉴权失败（401/403）脱敏 JSON 日志
- `gw-limit-req`：项目×服务差异化 QPS（rates 查表 + EVAL 令牌桶 + 分桶）
- `gw-session-affinity`：Request-Id 会话粘滞 + draining 优雅下线 + Redis 降级
- `gw-quota`：租户统一配额（HTTP / 流式会话 / WS 连接共享并发槽位 + 可选令牌桶）

说明：gw-ws-conn 统计已合并入 gw-quota 槽位 ZSET；gw-header-override 无业务需求不实现。

## 快速开始

~~~
cd deploy && docker compose up -d --build
bash scripts/setup.sh
bash tests/smoke_test.sh
~~~

## 文档

- 架构与操作验证（单一事实源）：`docs/architecture.md`
- 架构图 / 流程图：`docs/architecture.svg`、`docs/flow-overall.svg`、`docs/flow-gw-quota.svg`、`docs/flow-gw-limit-req.svg`
- 插件详细说明：`plugins/<name>/README.md`
- 测试脚本：`tests/`（公共 helper 在 `tests/lib.sh`）
- 压测基线报告：`docs/loadtest-report.md`（复现：`bash scripts/loadtest.sh`）
- 配套配置项目：`gateway-config`（https://github.com/eddy96gogogo-pixel/gateway-config）

## 路线图

P0–P2 已完成；P3 高可用、P4 独立配置项目、P5 压测收尾见 `docs/architecture.md` §8。

## 许可证

[Apache-2.0](./LICENSE)
