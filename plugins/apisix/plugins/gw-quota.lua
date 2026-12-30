-- gw-quota: unified tenant quota across HTTP, streaming HTTP and WebSocket.
--
-- Semantics (configured on consumer, shared by all routes of that consumer):
--   quota: max concurrent "slots" per tenant. Three kinds of request share one pool:
--     * normal HTTP        -> slot member req:{nginx_request_id}, released in log phase
--     * streaming HTTP     -> slot member sess:{Request-Id}; first chunk occupies 1 slot,
--                             later chunks only renew the lease (idle TTL expiry)
--     * WebSocket          -> slot member ws:{nginx_request_id}, kept alive by a heartbeat
--                             timer (ws_lease_ttl_ms / 3) and released on close
--   rate: optional logical-request token bucket (same tenant bucket for HTTP and WS).
--     streaming chunks are deduped by Request-Id (SETNX) so N chunks count once.
--
-- State lives in Redis (ZSET lease + optional token bucket), all keys carry a
-- {scope_id} hash tag so they share one slot in Redis Cluster and one EVAL can
-- update them atomically.
local core         = require("apisix.core")
local redis_util   = require("apisix.utils.redis")
local redis_schema = require("apisix.utils.redis-schema")

local ngx      = ngx
local math     = math
local string   = string
local tonumber = tonumber
local pairs    = pairs
local type     = type

local plugin_name = "gw-quota"

local redis_props = redis_schema.schema.redis.properties

local schema = {
    type = "object",
    properties = {
        quota = { type = "integer", minimum = 0, default = 0 },
        session_idle_ttl_ms = { type = "integer", minimum = 1000, maximum = 3600000, default = 30000 },
        ws_lease_ttl_ms = { type = "integer", minimum = 1000, maximum = 3600000, default = 30000 },
        http_lease_ttl_ms = { type = "integer", minimum = 1000, maximum = 3600000, default = 15000 },
        rate = { type = "number", minimum = 0, default = 0 },
        rate_burst = { type = "number", minimum = 0, default = 0 },
        dedupe_header = { type = "string", minLength = 1, default = "Request-Id" },
        sequence_header = { type = "string", minLength = 1, default = "Sequence-Id" },
        skip_seq = { type = "integer", default = -1 },
        scope = { type = "string", enum = { "consumer", "service" }, default = "consumer" },
        key_prefix = { type = "string", minLength = 1, default = "gw:quota" },
        policy = { type = "string", enum = { "redis" }, default = "redis" },
        degrade_policy = { type = "string", enum = { "fail_open", "fail_closed" }, default = "fail_open" },
        rejected_code = { type = "integer", minimum = 200, maximum = 599, default = 429 },
        rejected_msg = { type = "string", default = "quota exceeded" },
    },
    additionalProperties = false,
}
for k, v in pairs(redis_props) do
    schema.properties[k] = v
end

local _M = {
    version  = 0.1,
    priority = 1002,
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


-- KEYS[1]=slot_key KEYS[2]=rate_key KEYS[3]=dd_key
-- ARGV: now_ms, lease_ms, member, quota, rate, capacity, dd_ttl_ms, dedupe(0/1)
-- returns 1=ok, 0=slot full, -1=rate limited
local ACQUIRE_SCRIPT = [==[
local slot_key = KEYS[1]
local rate_key = KEYS[2]
local dd_key   = KEYS[3]
local now      = tonumber(ARGV[1])
local lease    = tonumber(ARGV[2])
local member   = ARGV[3]
local quota    = tonumber(ARGV[4])
local rate     = tonumber(ARGV[5])
local capacity = tonumber(ARGV[6])
local dd_ttl   = tonumber(ARGV[7])
local dedupe   = tonumber(ARGV[8])

if quota > 0 then
    redis.call("ZREMRANGEBYSCORE", slot_key, "-inf", now)
    if not redis.call("ZSCORE", slot_key, member) then
        if redis.call("ZCARD", slot_key) >= quota then
            return 0
        end
    end
end

if rate > 0 then
    local take = 1
    if dedupe == 1 and dd_key ~= "" and redis.call("EXISTS", dd_key) == 1 then
        take = 0
    end
    if take == 1 then
        local state  = redis.call("HMGET", rate_key, "tokens", "ts")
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
        if tokens < 1 then
            return -1
        end
        tokens = tokens - 1
        redis.call("HSET", rate_key, "tokens", string.format("%.4f", tokens), "ts", tostring(now))
        redis.call("PEXPIRE", rate_key, math.max(dd_ttl, 60000))
        if dedupe == 1 and dd_key ~= "" then
            redis.call("SET", dd_key, "1", "PX", dd_ttl)
        end
    end
end

if quota > 0 then
    redis.call("ZADD", slot_key, now + lease, member)
end
return 1
]==]

-- KEYS[1]=slot_key KEYS[2]=dd_key
-- ARGV: now_ms, lease_ms, member, dd_ttl_ms
-- returns 1=renewed, 0=member not present
local RENEW_SCRIPT = [==[
if not redis.call("ZSCORE", KEYS[1], ARGV[3]) then
    return 0
end
redis.call("ZADD", KEYS[1], tonumber(ARGV[1]) + tonumber(ARGV[2]), ARGV[3])
if tonumber(ARGV[4]) > 0 and redis.call("EXISTS", KEYS[2]) == 1 then
    redis.call("PEXPIRE", KEYS[2], tonumber(ARGV[4]))
end
return 1
]==]

local RELEASE_SCRIPT = [==[
return redis.call("ZREM", KEYS[1], ARGV[1])
]==]


local function get_header(name)
    local headers = ngx.req.get_headers(0)
    if type(headers) ~= "table" then
        return nil
    end
    local v = headers[name] or headers[string.lower(name)]
    if type(v) == "table" then
        v = v[1]
    end
    return v
end


local function redis_keepalive(red, conf)
    local ok, err = red:set_keepalive(conf.redis_keepalive_timeout or 10000,
                                      conf.redis_keepalive_pool or 100)
    if not ok then
        core.log.warn("gw-quota: set_keepalive failed: ", err)
    end
end


local function redis_acquire(conf, slot_key, rate_key, dd_key, now_ms, lease_ms, member, dd_ttl_ms, dedupe)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end
    local res, eval_err = red:eval(ACQUIRE_SCRIPT, 3,
        slot_key, rate_key, dd_key,
        now_ms, lease_ms, member,
        conf.quota or 0,
        string.format("%.6f", conf.rate or 0),
        string.format("%.6f", (conf.rate or 0) + (conf.rate_burst or 0)),
        dd_ttl_ms, dedupe)
    redis_keepalive(red, conf)
    if eval_err then
        return nil, eval_err
    end
    return tonumber(res), nil
end


local function redis_renew(conf, slot_key, dd_key, now_ms, lease_ms, member, dd_ttl_ms)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end
    local res, eval_err = red:eval(RENEW_SCRIPT, 2, slot_key, dd_key,
        now_ms, lease_ms, member, dd_ttl_ms)
    redis_keepalive(red, conf)
    if eval_err then
        return nil, eval_err
    end
    return tonumber(res), nil
end


local function redis_release(conf, slot_key, member)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end
    local res, eval_err = red:eval(RELEASE_SCRIPT, 1, slot_key, member)
    redis_keepalive(red, conf)
    if eval_err then
        return nil, eval_err
    end
    return tonumber(res), nil
end


local function reject(conf)
    return conf.rejected_code or 429, { message = conf.rejected_msg or "quota exceeded" }
end


local function handle_backend_error(conf, err)
    if conf.degrade_policy == "fail_closed" then
        core.log.error("gw-quota: backend error (fail_closed): ", err)
        return 503, { message = "quota backend unavailable" }
    end
    core.log.warn("gw-quota: backend error (fail_open): ", err)
    return nil
end


local function ws_heartbeat_tick(premature, conf, st, interval_ms)
    if premature or not st.state or not st.state.alive then
        return
    end
    local now_ms = math.floor(ngx.now() * 1000)
    local ok, err = redis_renew(conf, st.slot_key, st.slot_key, now_ms, st.lease, st.member, 0)
    if err then
        core.log.warn("gw-quota: ws heartbeat error: ", err)
    elseif ok == 0 then
        st.state.alive = false
        return
    end
    if st.state.alive then
        local _, terr = ngx.timer.at(interval_ms / 1000, ws_heartbeat_tick, conf, st, interval_ms)
        if terr then
            core.log.warn("gw-quota: ws heartbeat reschedule failed: ", terr)
        end
    end
end


local function start_ws_heartbeat(conf, st)
    st.state = { alive = true }
    local interval_ms = math.max(1000, math.floor((st.lease or 30000) / 3))
    local _, err = ngx.timer.at(interval_ms / 1000, ws_heartbeat_tick, conf, st, interval_ms)
    if err then
        core.log.warn("gw-quota: failed to start ws heartbeat: ", err)
    end
end


local function release_timer(premature, conf, slot_key, member)
    if premature then
        return
    end
    local _, err = redis_release(conf, slot_key, member)
    if err then
        core.log.warn("gw-quota: release failed: ", err)
    end
end


local function schedule_release(conf, slot_key, member)
    -- cosocket is not available in the log phase, release asynchronously in a timer
    local ok, err = ngx.timer.at(0, release_timer, conf, slot_key, member)
    if not ok then
        core.log.warn("gw-quota: schedule release failed: ", err)
    end
end


function _M.access(conf, ctx)
    local upgrade = get_header("Upgrade")
    local is_ws = upgrade and string.lower(upgrade):find("websocket", 1, true) ~= nil

    local rid = get_header(conf.dedupe_header)
    local seq = tonumber(get_header(conf.sequence_header))
    local is_stream = (not is_ws) and rid and rid ~= "" and seq ~= nil
        and seq ~= (conf.skip_seq or -1)

    local consumer = ctx.consumer_name or "anonymous"
    local route_id = ctx.var.route_id or "na"
    local scope_id = consumer
    if conf.scope == "service" then
        scope_id = consumer .. ":" .. route_id
    end
    local base = string.format("%s:{%s}", conf.key_prefix or "gw:quota", scope_id)
    local slot_key = base .. ":slot"
    local rate_key = base .. ":rate"
    local dd_key = base .. ":dd:" .. (rid or ngx.var.request_id or "na")
    local now_ms = math.floor(ngx.now() * 1000)

    if is_ws then
        local member = "ws:" .. (ngx.var.request_id or tostring(now_ms))
        local lease = conf.ws_lease_ttl_ms or 30000
        local res, err = redis_acquire(conf, slot_key, rate_key, dd_key, now_ms, lease, member, lease, 0)
        if err then
            return handle_backend_error(conf, err)
        end
        if res ~= 1 then
            return reject(conf)
        end
        local st = { kind = "ws", member = member, slot_key = slot_key, lease = lease }
        ctx.gw_quota = st
        start_ws_heartbeat(conf, st)
        return
    end

    if is_stream then
        local member = "sess:" .. rid
        local lease = conf.session_idle_ttl_ms or 30000
        local renewed, rerr = redis_renew(conf, slot_key, dd_key, now_ms, lease, member, lease)
        if rerr then
            return handle_backend_error(conf, rerr)
        end
        if renewed == 1 then
            -- subsequent chunk of an existing session: only renewed the lease
            ctx.gw_quota = { kind = "streaming", owner = false }
            return
        end
        local res, err = redis_acquire(conf, slot_key, rate_key, dd_key, now_ms, lease, member, lease, 1)
        if err then
            return handle_backend_error(conf, err)
        end
        if res ~= 1 then
            return reject(conf)
        end
        ctx.gw_quota = { kind = "streaming", owner = true }
        return
    end

    local member = "req:" .. (ngx.var.request_id or tostring(now_ms))
    local lease = conf.http_lease_ttl_ms or 15000
    local res, err = redis_acquire(conf, slot_key, rate_key, dd_key, now_ms, lease, member, lease, 0)
    if err then
        return handle_backend_error(conf, err)
    end
    if res ~= 1 then
        return reject(conf)
    end
    ctx.gw_quota = { kind = "http", owner = true, member = member, slot_key = slot_key }
end


function _M.log(conf, ctx)
    local st = ctx.gw_quota
    if not st then
        return
    end
    if st.kind == "ws" then
        if st.state then
            st.state.alive = false
        end
        if st.slot_key and st.member then
            schedule_release(conf, st.slot_key, st.member)
        end
    elseif st.kind == "http" and st.owner then
        schedule_release(conf, st.slot_key, st.member)
    end
    -- streaming sessions are NOT released here: the lease expires after session_idle_ttl_ms
end


return _M
