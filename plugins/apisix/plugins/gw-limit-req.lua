-- gw-limit-req: per project x service rate limiting, configured on consumers.
--
-- Design goals:
--   * one Redis round trip per request (atomic token bucket via EVAL)
--   * optional bucket sharding (bucket_shards) to spread hot keys
--   * local policy (shared dict) for single-node / pre-check use
--   * supports redis single node via apisix.utils.redis (keepalive pool)
local core         = require("apisix.core")
local redis_util   = require("apisix.utils.redis")
local redis_schema = require("apisix.utils.redis-schema")
local resty_lock   = require("resty.lock")

local ngx      = ngx
local math     = math
local string   = string
local tonumber = tonumber
local pairs    = pairs
local type     = type

local plugin_name = "gw-limit-req"
local SHARED_DICT = "plugin-limit-req"
local LOCK_DICT   = "lrucache-lock"

local redis_props = redis_schema.schema.redis.properties

local schema = {
    type = "object",
    properties = {
        rates = {
            type = "object",
            minProperties = 1,
            additionalProperties = { type = "number", exclusiveMinimum = 0 },
        },
        burst = { type = "number", minimum = 0, default = 0 },
        bucket_shards = { type = "integer", minimum = 1, maximum = 1024, default = 1 },
        key_prefix = { type = "string", minLength = 1, default = "gw:limit" },
        policy = { type = "string", enum = { "local", "redis" }, default = "local" },
        rejected_code = { type = "integer", minimum = 200, maximum = 599, default = 429 },
        rejected_msg = { type = "string", default = "Too many requests" },
        key_ttl_ms = { type = "integer", minimum = 1000, maximum = 86400000, default = 60000 },
        allow_degradation = { type = "boolean", default = false },
        local_precheck = { type = "boolean", default = false },
    },
    required = { "rates" },
    additionalProperties = false,
}
for k, v in pairs(redis_props) do
    schema.properties[k] = v
end

local _M = {
    version  = 0.1,
    priority = 1001,
    name     = plugin_name,
    schema   = schema,
}


function _M.check_schema(conf)
    local ok, err = core.schema.check(schema, conf)
    if not ok then
        return false, err
    end
    if conf.policy == "redis" and not conf.redis_host then
        return false, "redis_host is required when policy is redis"
    end
    return true
end


-- Atomic token bucket in Redis: one EVAL round trip per request.
-- KEYS[1] bucket key (hash fields: tokens, ts)
-- ARGV[1] rate (requests/second, per bucket shard)
-- ARGV[2] capacity (tokens = rate + burst, per bucket shard)
-- ARGV[3] now in milliseconds
-- ARGV[4] key ttl in milliseconds
local TOKEN_BUCKET_SCRIPT = [==[
local key      = KEYS[1]
local rate     = tonumber(ARGV[1])
local capacity = tonumber(ARGV[2])
local now      = tonumber(ARGV[3])
local ttl      = tonumber(ARGV[4])

local state  = redis.call("HMGET", key, "tokens", "ts")
local tokens = tonumber(state[1])
local ts     = tonumber(state[2])
if not tokens or not ts then
    tokens = capacity
    ts = now
end

local elapsed = (now - ts) / 1000
if elapsed < 0 then
    elapsed = 0
end

tokens = tokens + elapsed * rate
if tokens > capacity then
    tokens = capacity
end

local allowed = 0
if tokens >= 1 then
    tokens = tokens - 1
    allowed = 1
end

redis.call("HSET", key, "tokens", string.format("%.4f", tokens), "ts", tostring(now))
if ttl > 0 then
    redis.call("PEXPIRE", key, ttl)
end
return allowed
]==]


local function do_reject(conf)
    return conf.rejected_code or 429, { message = conf.rejected_msg or "Too many requests" }
end


local function local_allow(conf, key, rate, capacity)
    local dict = ngx.shared[SHARED_DICT]
    if not dict then
        return nil, "shared dict " .. SHARED_DICT .. " not found"
    end

    local lock = resty_lock:new(LOCK_DICT)
    local _, lerr = lock:lock(key)
    if lerr then
        return nil, "lock error: " .. (lerr or "unknown")
    end

    local now_ms = ngx.now() * 1000
    local tokens, ts
    local raw = dict:get(key)
    if raw then
        local t, s = raw:match("^([^|]+)|([^|]+)$")
        tokens, ts = tonumber(t), tonumber(s)
    end
    if not tokens or not ts then
        tokens, ts = capacity, now_ms
    end

    local elapsed_s = (now_ms - ts) / 1000
    if elapsed_s < 0 then
        elapsed_s = 0
    end
    tokens = tokens + elapsed_s * rate
    if tokens > capacity then
        tokens = capacity
    end

    local allowed = 0
    if tokens >= 1 then
        tokens = tokens - 1
        allowed = 1
    end

    local ttl_sec = math.ceil((conf.key_ttl_ms or 60000) / 1000)
    dict:set(key, string.format("%.4f|%d", tokens, math.floor(now_ms)), ttl_sec)
    lock:unlock()

    return allowed == 1, nil
end


local function redis_allow(conf, key, rate, capacity)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end

    local now_ms = string.format("%d", ngx.now() * 1000)
    local res, eval_err = red:eval(
        TOKEN_BUCKET_SCRIPT, 1, key,
        string.format("%.6f", rate),
        string.format("%.6f", capacity),
        now_ms,
        conf.key_ttl_ms or 60000
    )

    local ok, ka_err = red:set_keepalive(
        conf.redis_keepalive_timeout or 10000,
        conf.redis_keepalive_pool or 100
    )
    if not ok then
        core.log.warn("gw-limit-req: set_keepalive failed: ", ka_err)
    end

    if eval_err then
        return nil, eval_err
    end
    return tonumber(res) == 1, nil
end


function _M.access(conf, ctx)
    local route_id = ctx.var.route_id
    if not route_id then
        return
    end

    local base_rate = conf.rates[route_id]
    if not base_rate then
        -- This consumer has no quota configured for this route: pass through.
        return
    end

    local consumer = ctx.consumer_name or "anonymous"
    local base_capacity = base_rate + (conf.burst or 0)

    local shards = conf.bucket_shards or 1
    local shard = 0
    local suffix = ""
    if shards > 1 then
        shard = math.random(0, shards - 1)
        suffix = string.format(":%d/%d", shard, shards)
        base_rate = base_rate / shards
        base_capacity = base_capacity / shards
    end

    local key = string.format("%s:%s:%s%s",
        conf.key_prefix or "gw:limit", consumer, route_id, suffix)

    if conf.policy == "redis" and conf.local_precheck then
        local pre_ok, pre_err = local_allow(conf, key .. ":pre",
            conf.rates[route_id], conf.rates[route_id] + (conf.burst or 0))
        if pre_err then
            core.log.warn("gw-limit-req: local precheck error: ", pre_err)
        elseif not pre_ok then
            return do_reject(conf)
        end
    end

    local allowed, err
    if conf.policy == "local" then
        allowed, err = local_allow(conf, key, base_rate, base_capacity)
    else
        allowed, err = redis_allow(conf, key, base_rate, base_capacity)
    end

    if err then
        if conf.allow_degradation then
            core.log.warn("gw-limit-req: backend error, degraded to allow: ", err)
            return
        end
        core.log.error("gw-limit-req: backend error: ", err)
        return 503, { message = "rate limit backend unavailable" }
    end

    if not allowed then
        return do_reject(conf)
    end
end


return _M
