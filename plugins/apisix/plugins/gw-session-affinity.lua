-- gw-session-affinity: sticky routing by session id across upstream nodes,
-- with graceful draining via plugin_metadata and Redis/local fallback.
--
--   Sequence-Id = start_seq (1)  : pick a non-draining node by hash(Request-Id), store mapping
--   Sequence-Id > start_seq      : lookup mapping (redis -> local fallback), reuse node
--   Sequence-Id = skip_seq (-1)  : skip session management (normal upstream roundrobin)
--   draining_nodes (metadata)    : excluded for new sessions, kept for existing ones
local core         = require("apisix.core")
local plugin_mod   = require("apisix.plugin")
local redis_util   = require("apisix.utils.redis")
local redis_schema = require("apisix.utils.redis-schema")
local upstream     = require("apisix.upstream")
local resolver     = core.resolver

local ngx      = ngx
local md5      = ngx.md5
local math     = math
local string   = string
local tonumber = tonumber
local pairs    = pairs
local ipairs   = ipairs
local type     = type

local plugin_name = "gw-session-affinity"
local SHARED_DICT = "plugin-limit-req"   -- reuse a predefined shared dict

local redis_props = redis_schema.schema.redis.properties

local metadata_schema = {
    type = "object",
    properties = {
        id = { type = "string" },
        draining_nodes = {
            type = "array",
            items = { type = "string", minLength = 3 },
            default = {},
        },
    },
    additionalProperties = false,
}

local schema = {
    type = "object",
    properties = {
        nodes = {
            type = "array",
            minItems = 1,
            items = { type = "string", minLength = 3 },
        },
        hash_header = { type = "string", minLength = 1, default = "Request-Id" },
        sequence_header = { type = "string", minLength = 1, default = "Sequence-Id" },
        start_seq = { type = "integer", default = 1 },
        skip_seq = { type = "integer", default = -1 },
        session_ttl_ms = { type = "integer", minimum = 1000, maximum = 86400000, default = 60000 },
        key_prefix = { type = "string", minLength = 1, default = "gw:sess" },
        policy = { type = "string", enum = { "local", "redis" }, default = "local" },
        degrade_to_local = { type = "boolean", default = true },
    },
    required = { "nodes" },
    additionalProperties = false,
}
for k, v in pairs(redis_props) do
    schema.properties[k] = v
end

local _M = {
    version         = 0.1,
    priority        = 1005,
    name            = plugin_name,
    schema          = schema,
    metadata_schema = metadata_schema,
}


function _M.check_schema(conf, schema_type)
    if schema_type == core.schema.TYPE_METADATA then
        return core.schema.check(metadata_schema, conf)
    end
    local ok, err = core.schema.check(schema, conf)
    if not ok then
        return false, err
    end
    if conf.policy == "redis" and not conf.redis_host then
        return false, "redis_host is required when policy is redis"
    end
    return true
end


local STORE_SCRIPT = [==[
redis.call("SET", KEYS[1], ARGV[1], "PX", tonumber(ARGV[2]))
return 1
]==]

local LOOKUP_SCRIPT = [==[
local v = redis.call("GET", KEYS[1])
if v then
    redis.call("PEXPIRE", KEYS[1], tonumber(ARGV[1]))
end
return v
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


local function get_draining_set()
    local set = {}
    local md = plugin_mod.plugin_metadata(plugin_name)
    if md and md.value and type(md.value.draining_nodes) == "table" then
        for _, n in ipairs(md.value.draining_nodes) do
            set[n] = true
        end
    end
    return set
end


local function parse_node(node)
    if not node then
        return nil
    end
    local host, port = node:match("^(.+):(%d+)$")
    if not host then
        return nil
    end
    return host, tonumber(port)
end


local function local_lookup(conf, key)
    local dict = ngx.shared[SHARED_DICT]
    if not dict then
        return nil
    end
    local v = dict:get(key)
    if v and dict.touch then
        dict:touch(key, math.ceil((conf.session_ttl_ms or 60000) / 1000))
    end
    return v
end


local function local_store(conf, key, value)
    local dict = ngx.shared[SHARED_DICT]
    if not dict then
        return nil, "shared dict not found"
    end
    dict:set(key, value, math.ceil((conf.session_ttl_ms or 60000) / 1000))
    return true
end


local function redis_keepalive(red, conf)
    local ok, err = red:set_keepalive(conf.redis_keepalive_timeout or 10000,
                                      conf.redis_keepalive_pool or 100)
    if not ok then
        core.log.warn("gw-session-affinity: set_keepalive failed: ", err)
    end
end


local function redis_lookup(conf, key)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end
    local res, eval_err = red:eval(LOOKUP_SCRIPT, 1, key, conf.session_ttl_ms or 60000)
    redis_keepalive(red, conf)
    if eval_err then
        return nil, eval_err
    end
    if res == ngx.null or res == false or res == nil then
        return nil, nil
    end
    return res, nil
end


local function redis_store(conf, key, value)
    local red, err = redis_util.new(conf)
    if not red then
        return nil, err or "failed to connect redis"
    end
    local res, eval_err = red:eval(STORE_SCRIPT, 1, key, value, conf.session_ttl_ms or 60000)
    redis_keepalive(red, conf)
    if eval_err then
        return nil, eval_err
    end
    return res, nil
end


local function pick_node(conf, rid)
    local draining = get_draining_set()
    local eligible = {}
    for _, n in ipairs(conf.nodes) do
        if not draining[n] then
            eligible[#eligible + 1] = n
        end
    end
    if #eligible == 0 then
        core.log.warn("gw-session-affinity: all nodes draining, falling back to all nodes")
        eligible = conf.nodes
    end
    local h = tonumber(string.sub(md5(rid), 1, 8), 16) % #eligible
    return eligible[h + 1]
end


local function is_ip(host)
    return host:match("^%d+%.%d+%.%d+%.%d+$") ~= nil
end

local ip_cache = {}
local IP_CACHE_TTL = 30

local function resolve_host(host)
    if is_ip(host) then
        return host
    end
    local now = ngx.now()
    local cached = ip_cache[host]
    if cached and cached.expire_at > now then
        return cached.ip
    end
    local ip, err = resolver.parse_domain(host)
    if not ip then
        if cached then
            return cached.ip
        end
        return nil, err
    end
    ip_cache[host] = { ip = ip, expire_at = now + IP_CACHE_TTL }
    return ip
end

local function force_upstream(ctx, node)
    local host, port = parse_node(node)
    if not host then
        core.log.warn("gw-session-affinity: invalid node ", node)
        return
    end
    local ip, rerr = resolve_host(host)
    if not ip then
        core.log.error("gw-session-affinity: resolve host failed: ", host, " err: ", rerr)
        return
    end
    host = ip
    local route_id = "na"
    if ctx.matched_route and ctx.matched_route.value then
        route_id = ctx.matched_route.value.id or ctx.matched_route.value.name or "na"
    end
    local up_conf = {
        type = "roundrobin",
        scheme = "http",
        nodes = { { host = host, port = port, weight = 1 } },
    }
    upstream.set(ctx,
        "roundrobin#route_" .. route_id .. "#" .. host .. ":" .. port,
        ctx.conf_version or 0, up_conf)
end


function _M.access(conf, ctx)
    local rid = get_header(conf.hash_header)
    if not rid or rid == "" then
        return
    end
    local seq = tonumber(get_header(conf.sequence_header))
    if not seq then
        return
    end
    if conf.skip_seq ~= nil and seq == conf.skip_seq then
        return
    end

    local consumer = ctx.consumer_name or "anonymous"
    local key = string.format("%s:%s:%s", conf.key_prefix or "gw:sess", consumer, rid)
    local node
    local lookup_err

    if seq ~= (conf.start_seq or 1) then
        if conf.policy == "redis" then
            node, lookup_err = redis_lookup(conf, key)
            if lookup_err then
                core.log.warn("gw-session-affinity: redis lookup error: ", lookup_err)
            end
            if not node and conf.degrade_to_local then
                node = local_lookup(conf, key)
            end
        else
            node = local_lookup(conf, key)
        end
    end

    if not node then
        node = pick_node(conf, rid)
        if conf.policy == "redis" then
            local _, store_err = redis_store(conf, key, node)
            if store_err then
                core.log.warn("gw-session-affinity: redis store error: ", store_err)
            end
            if conf.degrade_to_local then
                -- also mirror to local cache so a later redis outage keeps stickiness
                local_store(conf, key, node)
            end
        else
            local_store(conf, key, node)
        end
    end

    force_upstream(ctx, node)
end


return _M
