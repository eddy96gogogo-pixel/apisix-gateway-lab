# gw-quota

统一租户配额插件：同一个项目（Consumer）的 **普通 HTTP 请求、流式 HTTP（同 Request-Id 多 chunk）、WebSocket 长连接** 共用同一个额度池。

## 解决什么问题

1. 只按请求 QPS 限流管不住 WebSocket：握手只算 1 次请求，长连接挂机、消息量都不可见；
2. 流式 HTTP 同一个 Request-Id 的 N 个 chunk 会被算 N 次，而业务上它是一次会话；
3. 业务希望「不管 HTTP 还是 WS，这个租户最多同时用 10 个额度」。

本插件把三种请求统一成「**并发槽位（A）+ 可选速率（B）**」：

- **A 并发槽位（quota）**：同一租户任意时刻最多 N 个在途单元；HTTP 请求、流式会话、WS 连接共享同一池；
- **B 速率（rate，可选）**：同租户共享令牌桶；WS 握手算 1 次，流式会话按 Request-Id 去重只算 1 次。

## 请求分类与生命周期

| 类型 | 判定 | slot member | 占用 | 续租 | 释放 |
|---|---|---|---|---|---|
| WebSocket | 头含 Upgrade: websocket | ws:{nginx_request_id} | 握手 access 占 1 槽（满了握手直接 429） | 定时器（lease/3）续租 | log 阶段（连接关闭）释放；worker 崩溃靠租约过期 |
| 流式 HTTP | 有 Request-Id 且 Sequence-Id != skip_seq | sess:{Request-Id} | 首 chunk 占 1 槽 | 后续每个 chunk 只续租，不占新槽、不重复扣 rate | **不在 log 释放**，靠 session_idle_ttl_ms 空闲过期 |
| 普通 HTTP | 其余（含 Sequence-Id=-1） | req:{nginx_request_id} | access 占 1 槽 | — | log 阶段立即释放 |

## 配置（挂在 Consumer 上，该租户所有路由共享）

| 字段 | 默认 | 说明 |
|---|---|---|
| quota | 0 | 并发槽位总数（0=不启用） |
| session_idle_ttl_ms | 30000 | 流式会话租约（空闲多久自动回收） |
| ws_lease_ttl_ms | 30000 | WS 租约；心跳间隔 = lease/3 |
| http_lease_ttl_ms | 15000 | 普通 HTTP 兜底租约（log 未释放时兜底过期） |
| rate / rate_burst | 0 / 0 | 可选：同租户共享令牌桶（逻辑请求/秒），0=不启用 |
| dedupe_header / sequence_header / skip_seq | Request-Id / Sequence-Id / -1 | 流式会话识别与去重 |
| scope | consumer | consumer（租户全局共享，默认）或 service（项目×服务） |
| policy | redis | 当前仅支持 redis（多实例精确） |
| degrade_policy | fail_open | Redis 异常时 fail_open（放行+warn）/ fail_closed（503） |
| rejected_code / rejected_msg | 429 / quota exceeded | 超限响应 |
| redis_host / redis_port / redis_database / redis_timeout / redis_keepalive_timeout / redis_keepalive_pool 等 | — | 复用 APISIX 公共 redis schema |

> 注意：要在 Consumer 上挂本插件，HTTP 路由与 WS 路由需已完成认证（key-auth）与白名单（consumer-restriction）放行。

## Redis 数据结构

所有 key 带 {scope_id} hash tag（Redis Cluster 同一 slot，单次 EVAL 原子操作）：

    gw:quota:{consumer}:slot       ZSET   member=如上，score=租约到期时间(ms)
    gw:quota:{consumer}:rate       HASH   tokens / ts（可选令牌桶）
    gw:quota:{consumer}:dd:{rid}   STRING 流式会话去重标记（PX=会话租约）

## 三个原子 EVAL（每个 1 次 RTT）

1. ACQUIRE：清理过期租约（ZREMRANGEBYSCORE）→ 查配额（ZCARD）→ 可选令牌桶（含 SETNX 去重）→ ZADD 占槽；
2. RENEW：仅当 member 仍存在时续租（ZADD 新 score），并给去重 key 续期；
3. RELEASE：ZREM（普通 HTTP 的 log 阶段 / WS 关闭时）。

为什么用 ZSET 租约而不是 INCR/DECR：网关 worker 崩溃 / 连接异常关闭时租约自动过期回收，不会泄漏计数。

## 示例（consumer 插件配置）

    "gw-quota": {
      "quota": 10,
      "session_idle_ttl_ms": 30000,
      "ws_lease_ttl_ms": 30000,
      "http_lease_ttl_ms": 15000,
      "rate": 0,
      "scope": "consumer",
      "policy": "redis",
      "redis_host": "redis", "redis_port": 6379, "redis_database": 2,
      "redis_timeout": 500, "redis_keepalive_timeout": 10000, "redis_keepalive_pool": 100,
      "degrade_policy": "fail_open"
    }

## 限制

- policy 目前只实现 redis（多实例共享目标下以 redis 为准，local shared dict 模式后续可扩展）；
- 未实现按类型预留（ws_max / http_min）：WS 占满槽位时 HTTP 会被饿死，建议生产给 WS 配最长寿命/空闲超时；
- 未实现 WS 最长寿命强制重连（重连重新鉴权）。

## 实现备注

OpenResty 的 log_by_lua 阶段禁用 cosocket（不能直连 Redis），因此普通 HTTP / WS 关闭时的槽位释放通过 ngx.timer.at(0, ...) 投递到定时器上下文异步执行（Redis 失败时仅告警，租约到期兜底回收）。
