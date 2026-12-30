-- gw_common: shared helpers for the self-developed gw-* plugins.
--
-- Keeps repeated boilerplate in one place:
--   * Redis schema properties / policy validation
--   * request header + WebSocket + streaming protocol parsing
--   * Redis EVAL wrapper with keepalive connection pooling
local core         = require("apisix.core")
local redis_util   = require("apisix.utils.redis")
local redis_schema = require("apisix.utils.redis-schema")

local ngx      = ngx
local type     = type
local string   = string
local tonumber = tonumber
local pairs    = pairs
local ipairs   = ipairs
local unpack   = unpack or table.unpack

local _M = {}


function _M.add_redis_properties(schema)
    for k, v in pairs(redis_schema.schema.redis.properties) do
        schema.properties[k] = v
    end
end


function _M.check_redis_policy(conf)
    if conf.policy == "redis" and not conf.redis_host then
        return false, "redis_host is required when policy is redis"
    end
    return true
end


function _M.get_header(name)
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


function _M.is_websocket_upgrade()
    local upgrade = _M.get_header("Upgrade")
    return upgrade ~= nil and string.lower(upgrade):find("websocket", 1, true) ~= nil
end


-- Parse streaming protocol headers.
-- Returns rid, seq, is_stream (rid present, seq numeric and != skip_seq).
function _M.parse_stream(conf, rid_header, seq_header, skip_seq)
    local rid = _M.get_header(rid_header)
    local seq = tonumber(_M.get_header(seq_header))
    local is_stream = rid ~= nil and rid ~= "" and seq ~= nil
        and seq ~= (skip_seq or -1)
    return rid, seq, is_stream
end


function _M.redis_keepalive(red, conf, log_tag)
    local ok, err = red:set_keepalive(conf.redis_keepalive_timeout or 10000,
                                      conf.redis_keepalive_pool or 100)
    if not ok then
        core.log.warn(log_tag or "gw", ": set_keepalive failed: ", err)
    end
end


-- Run EVAL through apisix.utils.redis and return the parsed result.
-- keys / args are arrays; returns res, err (res is nil on error).
function _M.redis_eval(conf, script, keys, args, log_tag)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end
    local eval_args = {}
    for i, k in ipairs(keys) do
        eval_args[i] = k
    end
    for i, a in ipairs(args) do
        eval_args[#keys + i] = a
    end
    local res, eval_err = red:eval(script, #keys, unpack(eval_args))
    _M.redis_keepalive(red, conf, log_tag)
    if eval_err then
        return nil, eval_err
    end
    return res, nil
end


return _M
