#!/usr/bin/env bash
# Apply demo configuration to the gateway through the Admin API.
# JSON bodies are assembled with jq so shared fragments (redis params,
# whitelists, plugin configs) are defined once and reused.
set -euo pipefail

ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"

PROJECT_ID="${PROJECT_ID:-demo-project}"
APP_ID="${APP_ID:-demo-app}"
API_KEY="${API_KEY:-demo-key-123456}"

PROJECT_B_ID="${PROJECT_B_ID:-demo-project-b}"
APP_B_ID="${APP_B_ID:-demo-app-b}"
API_KEY_B="${API_KEY_B:-demo-key-b-222}"

OUTSIDER_ID="${OUTSIDER_ID:-outsider}"
OUTSIDER_APP_ID="${OUTSIDER_APP_ID:-outsider-app}"
OUTSIDER_API_KEY="${OUTSIDER_API_KEY:-outsider-key-999}"

QUOTA_ID="${QUOTA_ID:-quota-demo}"
QUOTA_APP_ID="${QUOTA_APP_ID:-quota-app}"
QUOTA_API_KEY="${QUOTA_API_KEY:-quota-key-333}"

TARGET_HOST="${TARGET_HOST:-mock-upstream}"
TARGET_PORT="${TARGET_PORT:-8080}"
MOCK_B_TARGET="${MOCK_B_TARGET:-mock-upstream-b:8080}"

LIMIT_RATE="${LIMIT_RATE:-2}"
REDIS_HOST="${REDIS_HOST:-redis}"
REDIS_PORT="${REDIS_PORT:-6379}"
REDIS_DATABASE="${REDIS_DATABASE:-2}"
REDIS_TIMEOUT="${REDIS_TIMEOUT:-3000}"

GW_RATE_ECHO="${GW_RATE_ECHO:-5}"
GW_RATE_REWRITE="${GW_RATE_REWRITE:-1}"

put() {
  local path="$1" body="$2" code
  code=$(curl -sS -o /tmp/gw-admin-resp.json -w '%{http_code}' -X PUT "${ADMIN_URL}${path}" \
    -H "X-API-KEY: ${ADMIN_KEY}" -H "Content-Type: application/json" -d "${body}")
  if [[ "$code" != "200" && "$code" != "201" ]]; then
    echo "PUT ${path} failed: HTTP ${code}" >&2
    cat /tmp/gw-admin-resp.json >&2
    exit 1
  fi
}

# ---- shared JSON fragments (built once, reused everywhere) -----------------
REDIS_CONF=$(jq -nc --arg host "$REDIS_HOST" --argjson port "$REDIS_PORT" --argjson db "$REDIS_DATABASE" '
  {redis_host:$host, redis_port:$port, redis_database:$db, redis_timeout:500,
   redis_keepalive_timeout:10000, redis_keepalive_pool:100}')

WL_ALL=$(jq -nc --arg a "$PROJECT_ID" --arg b "$PROJECT_B_ID" --arg c "$QUOTA_ID" '[$a,$b,$c]')
WL_PROJECT=$(jq -nc --arg a "$PROJECT_ID" '[$a]')

KEY_AUTH=$(jq -nc '{header:"X-API-KEY", hide_credentials:true}')
PROXY_IDENTITY=$(jq -nc '{headers:{set:{"User-Id":"$http_x_consumer_username","Application-Id":"$http_x_credential_identifier"},
  remove:["X-Consumer-Username","X-Credential-Identifier"]}}')
AUTH_LOG=$(jq -nc '{auth_header:"x-api-key", status_codes:[401,403]}')
CORS_CFG=$(jq -nc '{allow_origins:"*", allow_methods:"GET,POST,PUT,DELETE,OPTIONS",
  allow_headers:"*", expose_headers:"*", max_age:3600, allow_credential:false}')

# ---- consumers -------------------------------------------------------------
put_consumer() {
  local username="$1" app_id="$2" api_key="$3" plugins="${4:-}"
  if [ -z "$plugins" ]; then plugins='{}'; fi
  put "/consumers/${username}" "$(jq -nc --arg u "$username" --argjson p "$plugins" '{username:$u, plugins:$p}')"
  put "/consumers/${username}/credentials/${app_id}" \
    "$(jq -nc --arg k "$api_key" '{plugins:{"key-auth":{key:$k}}}')"
}

# Project x service QPS quotas (gw-limit-req on consumer)
QPS_PLUGIN=$(jq -nc --argjson rc "$REDIS_CONF" --argjson echo_rate "$GW_RATE_ECHO" --argjson rewrite_rate "$GW_RATE_REWRITE" '
  {rates:{"demo-echo":$echo_rate,"demo-rewrite":$rewrite_rate}, burst:0, policy:"redis",
   allow_degradation:true} + $rc')
GW_LIMIT_PLUGINS=$(jq -nc --argjson q "$QPS_PLUGIN" '{"gw-limit-req":$q}')
put_consumer "$PROJECT_ID" "$APP_ID" "$API_KEY" "$GW_LIMIT_PLUGINS"
put_consumer "$PROJECT_B_ID" "$APP_B_ID" "$API_KEY_B" "$GW_LIMIT_PLUGINS"

# Unsubscribed project (403 whitelist demo)
put_consumer "$OUTSIDER_ID" "$OUTSIDER_APP_ID" "$OUTSIDER_API_KEY"

# Tenant unified quota demo (gw-quota: HTTP / streaming / WebSocket shared slots)
GW_QUOTA_PLUGIN=$(jq -nc --argjson rc "$REDIS_CONF" '
  {quota:10, session_idle_ttl_ms:4000, ws_lease_ttl_ms:6000, http_lease_ttl_ms:8000,
   rate:0, scope:"consumer", policy:"redis", degrade_policy:"fail_open"} + $rc')
GW_QUOTA_PLUGINS=$(jq -nc --argjson q "$GW_QUOTA_PLUGIN" '{"gw-quota":$q}')
put_consumer "$QUOTA_ID" "$QUOTA_APP_ID" "$QUOTA_API_KEY" "$GW_QUOTA_PLUGINS"

# ---- upstream --------------------------------------------------------------
put "/upstreams/echo-upstream" "$(jq -nc --arg host "$TARGET_HOST" --argjson port "$TARGET_PORT" '
  {type:"roundrobin", scheme:"http", nodes:{($host + ":" + ($port|tostring)): 1}}')"

# ---- routes ----------------------------------------------------------------
put "/routes/demo-echo" "$(jq -nc --argjson wl "$WL_ALL" --argjson ka "$KEY_AUTH" --argjson pr "$PROXY_IDENTITY" \
  --argjson gal "$AUTH_LOG" --argjson cors "$CORS_CFG" '
  {name:"demo-echo", uri:"/echo", methods:["GET","POST","PUT","DELETE","OPTIONS"],
   upstream_id:"echo-upstream",
   plugins:{"key-auth":$ka, "consumer-restriction":{whitelist:$wl}, "proxy-rewrite":$pr,
            "gw-auth-log":$gal, "cors":$cors, "prometheus":{}}}')"

put "/routes/demo-rewrite" "$(jq -nc --argjson wl "$WL_PROJECT" --argjson ka "$KEY_AUTH" '
  {name:"demo-rewrite", uri:"/rewrite/uri", methods:["GET"], upstream_id:"echo-upstream",
   plugins:{"key-auth":$ka, "consumer-restriction":{whitelist:$wl},
            "proxy-rewrite":{uri:"/inner/echo"}, "prometheus":{}}}')"

put "/routes/demo-license" "$(jq -nc --argjson wl "$WL_PROJECT" --argjson ka "$KEY_AUTH" '
  {name:"demo-license", uri:"/wakeup/license/*", methods:["POST"], upstream_id:"echo-upstream",
   plugins:{"key-auth":$ka, "consumer-restriction":{whitelist:$wl},
            "proxy-rewrite":{regex_uri:["^/wakeup/license/(.*)","/license/$1"]}, "prometheus":{}}}')"

LIMIT_REQ=$(jq -nc --arg host "$REDIS_HOST" --argjson port "$REDIS_PORT" --argjson db "$REDIS_DATABASE" \
  --argjson timeout "$REDIS_TIMEOUT" --argjson rate "$LIMIT_RATE" '
  {rate:$rate, burst:0, key_type:"var", key:"server_addr", nodelay:true, rejected_code:429,
   policy:"redis", redis_host:$host, redis_port:$port, redis_database:$db, redis_timeout:$timeout}')
put "/routes/demo-limited" "$(jq -nc --argjson wl "$WL_PROJECT" --argjson ka "$KEY_AUTH" --argjson lr "$LIMIT_REQ" '
  {name:"demo-limited", uri:"/limited", methods:["GET"], upstream_id:"echo-upstream",
   plugins:{"key-auth":$ka, "consumer-restriction":{whitelist:$wl}, "limit-req":$lr, "prometheus":{}}}')"

STREAM_NODES=$(jq -nc --arg a "$TARGET_HOST:$TARGET_PORT" --arg b "$MOCK_B_TARGET" '[$a,$b]')
AFFINITY=$(jq -nc --argjson nodes "$STREAM_NODES" --argjson rc "$REDIS_CONF" '
  {nodes:$nodes, hash_header:"Request-Id", sequence_header:"Sequence-Id",
   start_seq:1, skip_seq:-1, session_ttl_ms:60000, policy:"redis", degrade_to_local:true} + $rc')
put "/routes/demo-stream" "$(jq -nc --argjson wl "$WL_ALL" --argjson ka "$KEY_AUTH" --argjson aff "$AFFINITY" '
  {name:"demo-stream", uri:"/stream", methods:["POST"], upstream_id:"echo-upstream",
   plugins:{"key-auth":$ka, "consumer-restriction":{whitelist:$wl},
            "gw-session-affinity":$aff, "prometheus":{}}}')"

put "/routes/demo-ws" "$(jq -nc --argjson wl "$WL_ALL" --argjson ka "$KEY_AUTH" '
  {name:"demo-ws", uri:"/ws", methods:["GET"], enable_websocket:true, upstream_id:"echo-upstream",
   plugins:{"key-auth":$ka, "consumer-restriction":{whitelist:$wl}, "prometheus":{}}}')"

echo "gateway demo config applied"
