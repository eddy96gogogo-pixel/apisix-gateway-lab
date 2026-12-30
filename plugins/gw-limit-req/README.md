# gw-limit-req

按「项目 × 服务」差异化限流插件：挂在 **Consumer（项目）** 上，用一张 `rates: {route_id: qps}` 映射表为同一项目的不同服务配置不同 QPS 阈值。

## 解决什么问题

内置 `limit-req` 的 `rate` 是单值：

- 挂在 route 上 → 所有项目共享一个阈值（服务总闸）
- 挂在 consumer 上 → 一个项目只能配一个 `rate`，无法表达「项目 A 对服务 X 限 5 QPS、对服务 Y 限 1 QPS」

`gw-limit-req` 把单值换成 **route_id → qps 映射表**，运行时按当前请求命中的 `route_id` 查表取阈值；不在表里的 route 直接放行。

## 配置字段

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `rates` | object | 必填 | `{ "route_id": qps }` 映射表，qps 为 > 0 的数 |
| `burst` | number | 0 | 额外突发量；桶容量 = rate + burst |
| `bucket_shards` | integer | 1 | 分桶数（>1 时按随机子桶、每桶 rate/N，用于打散热点 key） |
| `key_prefix` | string | `gw:limit` | Redis/local key 前缀 |
| `policy` | enum | `local` | `local`（shared dict）或 `redis`（跨实例共享，推荐生产） |
| `rejected_code` | integer | 429 | 超限返回码 |
| `rejected_msg` | string | `Too many requests` | 超限返回消息 |
| `key_ttl_ms` | integer | 60000 | 桶状态在 Redis/local 的 TTL |
| `allow_degradation` | boolean | false | 后端（Redis）异常时是否放行（true=放行，false=503） |
| `local_precheck` | boolean | false | policy=redis 时先用本地桶做预检，挡掉极端单机突刺再访问 Redis |
| `redis_host` / `redis_port` / `redis_database` / `redis_password` / `redis_timeout` / `redis_keepalive_timeout` / `redis_keepalive_pool` | — | — | policy=redis 时的连接参数（复用 APISIX 公共字段定义） |

## 算法（令牌桶，原子执行）

- 桶容量 `capacity = rate + burst`，每秒按 `rate` 补充令牌，初始满桶；
- 每请求消耗 1 个令牌；无令牌则拒绝（返回 `rejected_code`）；
- `policy=redis`：一次 **EVAL** 原子完成「读 tokens/ts → 计算补充 → 扣减 → 写回 + 设 TTL」，**单请求仅 1 次 Redis 往返**；
- `policy=local`：使用 APISIX 预置 shared dict `plugin-limit-req` + `lrucache-lock` 互斥，零网络开销。

## Key 设计

```
gw:limit:<consumer_name>:<route_id>            # bucket_shards = 1
gw:limit:<consumer_name>:<route_id>:<i>/<N>    # bucket_shards = N
gw:limit:<consumer_name>:<route_id>:pre        # local_precheck 预检桶
```

不同项目 / 不同服务天然分桶；`bucket_shards > 1` 时把同一个热点桶打散到 N 个子桶（每个子桶阈值 rate/N），在 Redis Cluster 下可分布到不同分片，突破单分片单线程上限。

## 示例（consumer 插件配置）

```json
"gw-limit-req": {
  "rates": { "demo-echo": 5, "demo-rewrite": 1 },
  "burst": 0,
  "policy": "redis",
  "redis_host": "redis",
  "redis_port": 6379,
  "redis_database": 2,
  "redis_timeout": 500,
  "redis_keepalive_timeout": 10000,
  "redis_keepalive_pool": 100,
  "allow_degradation": true
}
```

## 10 万 QPS 的设计要点

1. **每请求 1 次 Redis 往返**：EVAL 原子脚本替代「GET + 计算 + SET」多次调用；
2. **连接池复用**：`apisix.utils.redis` + `set_keepalive(timeout, pool_size)`；`redis_timeout` 建议 200~500ms 而非 3000ms；
3. **分桶打散热点**：单热点 key 受 Redis 单分片单线程限制，`bucket_shards`（如 8/16）配合 Redis Cluster 横向扩展；配合 `burst`/容量按 N 等比缩小以保证总量近似；
4. **两级限流**：`local_precheck: true` 本地 shared dict 先挡极端突刺，或更高层做本地近似限流；
5. **降级策略**：`allow_degradation` 按业务取舍（保可用 vs 保限额）；
6. 容量换算：Redis 分片数 ≈ ceil(业务 QPS × 每请求操作数 ÷ 单分片实测 ops/s × 冗余)。

## 多实例说明

跨实例时 `rates` 与计数 key（`$consumer_name $route_id`）均按租户/服务分桶并写入 Redis，多台 APISIX 共享同一份令牌桶，总量精确；相关 HA 验证见 tests/ha_test.py（HA-4）。
