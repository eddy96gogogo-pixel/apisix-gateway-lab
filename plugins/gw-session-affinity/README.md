# gw-session-affinity

会话亲和（sticky routing）插件：同一 `Request-Id` 的多个流式 chunk 请求始终路由到同一台上游节点；支持跨实例共享（Redis）、本地降级（shared dict）与优雅下线（draining）。

## 解决什么问题

流式接口（如 TTS 逐段返回）用 HTTP 短连接轮询：同一 `Request-Id` 的 `Sequence-Id=1,2,3...` 多次请求，**会话状态保存在某台上游节点内存中**。上游多节点轮询或网关多实例时，chunk 被分发到别的节点就会丢会话。

## 行为规则

| Sequence-Id | 映射存在？ | 行为 |
|---|---|---|
| `skip_seq`（默认 -1，非流式） | — | 跳过，按 route 正常 upstream 负载均衡 |
| `start_seq`（默认 1，新会话） | — | 在非 draining 节点中按 `hash(Request-Id)` 选节点 → 写映射（TTL）→ 覆盖 upstream 路由过去 |
| > start_seq（后续 chunk） | 是 | 查映射直接路由（**即使该节点在 draining 中也继续路由**，保证不中断） |
| > start_seq | 否 | 重新哈希选择并写回（打 warn） |

draining 通过 `plugin_metadata` 热更新（存 etcd，无需改路由/重启）：

```bash
PUT /apisix/admin/plugin_metadata/gw-session-affinity
{"draining_nodes": ["mock-upstream-b:8080"]}
```

- 新会话（seq=1）：只从非 draining 节点中选；
- 已有会话（seq>1 且映射指向 draining 节点）：继续路由到原节点；
- 若所有节点都在 draining：warn 并退回全部节点中选（保可用）。

## 配置字段

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `nodes` | array[string] | 必填 | 候选上游节点，格式 `"host:port"` |
| `hash_header` | string | `Request-Id` | 会话标识头 |
| `sequence_header` | string | `Sequence-Id` | 序号头 |
| `start_seq` | integer | `1` | 新会话序号 |
| `skip_seq` | integer | `-1` | 跳过会话管理的序号（非流式） |
| `session_ttl_ms` | integer | `60000` | 会话映射 TTL（每次查询滑动续期） |
| `key_prefix` | string | `gw:sess` | 映射 key 前缀（`gw:sess:{consumer}:{Request-Id}`） |
| `policy` | enum | `local` | `local`（shared dict）或 `redis`（跨实例共享） |
| `degrade_to_local` | boolean | `true` | policy=redis 时 Redis 异常降级到本地 shared dict |
| `redis_host` / `redis_port` / `redis_database` / `redis_timeout` / `redis_keepalive_timeout` / `redis_keepalive_pool` 等 | — | — | 复用 APISIX 公共 redis schema 字段 |

## 实现要点

- **覆盖上游节点**：调用公共 API `apisix.upstream.set(ctx, key, ver, {type="roundrobin", nodes={{host, port, weight=1}}})`，把本次请求的上游强制为选中的单节点；
- **Redis 操作 1 次往返**：
  - 查：`EVAL` 原子执行 `GET + PEXPIRE`（滑动续期）；
  - 写：`EVAL` 原子执行 `SET key node PX ttl`；
  - 连接复用 `apisix.utils.redis` + `set_keepalive` 连接池；
- **降级**：Redis 连接/执行出错 → 读/写本地 `ngx.shared`（APISIX 预置 dict `plugin-limit-req`，key 以 `gw:sess:` 前缀隔离），保证单实例内仍粘滞；新会话写入时**同时镜像到本地**，便于后续 Redis 故障时读本地；
- **哈希**：`md5(Request-Id)` 取前 8 位十六进制转数字 `% #eligible`，确定性、分散均匀、O(1)；
- **热更新**：`plugin_metadata`（`plugin.plugin_metadata(name)`，watch etcd 实时生效）；
- **优先级 1005**：在 `proxy-rewrite`(1008) 之后、`limit-req`/`gw-limit-req`(1001) 之前执行。

## 示例（route 插件配置）

```json
"gw-session-affinity": {
  "nodes": ["mock-upstream:8080", "mock-upstream-b:8080"],
  "hash_header": "Request-Id",
  "sequence_header": "Sequence-Id",
  "policy": "redis",
  "redis_host": "redis", "redis_port": 6379, "redis_database": 2,
  "redis_timeout": 500, "redis_keepalive_pool": 100,
  "degrade_to_local": true
}
```

## 节点域名解析

upstream.set 直接设置上游时 APISIX 不会自行做 DNS 解析，因此插件对配置的节点 host 用 core.resolver.parse_domain 解析为 IP（worker 级缓存 30s TTL，解析失败回退旧缓存），再构造单节点 upstream 交给 upstream.set。

## 租户隔离

会话映射 key 包含 consumer 维度：gw:sess:{{consumer_name}}:{{Request-Id}}，不同项目即使使用相同 Request-Id 也不会互相覆盖或串线。
