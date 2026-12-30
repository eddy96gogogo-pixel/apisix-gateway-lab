-- gw-auth-log: structured, redacted diagnostics for failed authentication.
--
-- Runs in rewrite phase (priority 3000 > key-auth 2500) to snapshot the request
-- before credentials are stripped, then emits ONE single-line JSON log entry in
-- the log phase when the final status code matches conf.status_codes.
-- It never modifies the request or the response.
local core    = require("apisix.core")
local ngx     = ngx
local md5     = ngx.md5
local type    = type
local pairs   = pairs
local ipairs  = ipairs
local string  = string
local table   = table

local plugin_name = "gw-auth-log"

local schema = {
    type = "object",
    properties = {
        auth_header = {
            type = "string",
            minLength = 1,
            default = "x-api-key",
        },
        status_codes = {
            type = "array",
            minItems = 1,
            items = { type = "integer", minimum = 100, maximum = 599 },
            default = { 401, 403 },
        },
        redact_headers = {
            type = "array",
            items = { type = "string", minLength = 1 },
            default = { "x-api-key", "authorization", "cookie" },
        },
        max_header_value_len = {
            type = "integer",
            minimum = 16,
            maximum = 4096,
            default = 120,
        },
        log_level = {
            type = "string",
            enum = { "info", "warn", "error" },
            default = "warn",
        },
    },
    additionalProperties = false,
}

local _M = {
    version  = 0.1,
    priority = 3000,
    name     = plugin_name,
    schema   = schema,
}


function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end


local function mask_sensitive(value)
    local len = #value
    local digest = md5(value or "")
    return "**** (len=" .. len .. " md5=" .. string.sub(digest, 1, 12) .. ")"
end


local function clean_headers(headers, redact_set, max_len)
    local out = {}
    for k, v in pairs(headers) do
        local lk = string.lower(k)
        if type(v) == "table" then
            v = table.concat(v, ",")
        end
        if redact_set[lk] then
            out[lk] = mask_sensitive(v)
        else
            if #v > max_len then
                v = string.sub(v, 1, max_len) .. "...(truncated)"
            end
            out[lk] = v
        end
    end
    return out
end


function _M.rewrite(conf, ctx)
    local headers = ngx.req.get_headers(0)
    if type(headers) ~= "table" then
        headers = {}
    end

    local redact = {}
    for _, name in ipairs(conf.redact_headers or {}) do
        redact[string.lower(name)] = true
    end

    local clean = clean_headers(headers, redact, conf.max_header_value_len)
    local auth_header = string.lower(conf.auth_header)
    local raw_auth = headers[conf.auth_header] or headers[auth_header]

    ctx.gw_auth_log = {
        request_id          = ngx.var.request_id,
        remote_addr         = ngx.var.remote_addr,
        host                = ngx.var.host,
        method              = ngx.req.get_method(),
        uri                 = ngx.var.uri,
        args                = ngx.var.args or "",
        route_id            = ctx.var.route_id or ctx.route_id,
        auth_header_present = raw_auth ~= nil and raw_auth ~= "",
        headers             = clean,
        request_length      = tonumber(ngx.var.request_length) or 0,
    }
end


function _M.log(conf, ctx)
    local snap = ctx.gw_auth_log
    if not snap then
        return
    end

    local status = ngx.status
    local matched = false
    for _, code in ipairs(conf.status_codes or {}) do
        if status == code then
            matched = true
            break
        end
    end
    if not matched then
        return
    end

    local started = ngx.req.start_time()
    local entry = {
        status              = status,
        request_id          = snap.request_id,
        remote_addr         = snap.remote_addr,
        host                = snap.host,
        method              = snap.method,
        uri                 = snap.uri,
        args                = snap.args,
        route_id            = snap.route_id or ctx.var.route_id or ctx.route_id,
        consumer            = ctx.consumer_name,
        credential          = ctx.consumer and ctx.consumer.credential_id or nil,
        auth_header_present = snap.auth_header_present,
        request_length      = snap.request_length,
        request_time        = started and (ngx.now() - started) or 0,
        headers             = snap.headers,
    }

    local msg = "gw-auth-log: " .. core.json.encode(entry)
    local level = conf.log_level or "warn"
    if level == "info" then
        core.log.info(msg)
    elseif level == "error" then
        core.log.error(msg)
    else
        core.log.warn(msg)
    end
end


return _M
