# gw-auth-log

鉴权失败明细日志插件：在鉴权插件之前对请求做**脱敏快照**，当响应状态码命中配置（默认 401/403）时，在日志阶段输出一条单行 JSON 日志到 APISIX error.log。

- 只观测，不修改请求/响应，不读取请求体
- 默认脱敏头：`x-api-key`、`authorization`、`cookie`（只输出 `len` 与 `md5` 前 12 位）
- 优先级 3000（必须高于 `key-auth` 的 2500，才能在任何鉴权改写前拿到原始头）

## 配置

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `auth_header` | string | `x-api-key` | 记录“是否携带鉴权头”时检查的请求头名 |
| `status_codes` | array[int] | `[401, 403]` | 仅当最终状态码在此列表时才输出日志 |
| `redact_headers` | array[string] | `["x-api-key","authorization","cookie"]` | 需要脱敏的请求头（小写比较） |
| `max_header_value_len` | integer | `120` | 非敏感头值的最大长度，超出截断 |
| `log_level` | string | `warn` | 输出级别：`info` / `warn` / `error` |

## 示例（route 插件配置）

```json
"gw-auth-log": {
  "auth_header": "x-api-key",
  "status_codes": [401, 403],
  "redact_headers": ["x-api-key", "authorization", "cookie"]
}
```

## 日志格式

```
gw-auth-log: {"status":401,"request_id":"...","remote_addr":"...","host":"...","method":"GET","uri":"/echo","args":"","route_id":"demo-echo","consumer":null,"credential":null,"auth_header_present":false,"request_length":78,"request_time":0.0001,"headers":{...}}
```

排查要点：
- `auth_header_present=false`：客户端没带约定头（注意头名与 route 配置一致）
- `auth_header_present=true` 且 `consumer=null`：Key 未命中任何 Credential（写错 / 已轮换）
- `headers["x-api-key"]` 只含 `**** (len=N md5=...)` 指纹，可直接与库中 Key 的指纹比对，不泄露明文
