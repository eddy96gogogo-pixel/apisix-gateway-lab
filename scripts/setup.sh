#!/usr/bin/env bash
# Apply demo configuration to the gateway through the Admin API.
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

TARGET_HOST="${TARGET_HOST:-mock-upstream}"
TARGET_PORT="${TARGET_PORT:-8080}"
MOCK_B_TARGET="${MOCK_B_TARGET:-mock-upstream-b:8080}"
QUOTA_ID="${QUOTA_ID:-quota-demo}"
QUOTA_APP_ID="${QUOTA_APP_ID:-quota-app}"
QUOTA_API_KEY="${QUOTA_API_KEY:-quota-key-333}"

LIMIT_RATE="${LIMIT_RATE:-2}"
REDIS_HOST="${REDIS_HOST:-redis}"
REDIS_PORT="${REDIS_PORT:-6379}"
REDIS_DATABASE="${REDIS_DATABASE:-2}"
REDIS_TIMEOUT="${REDIS_TIMEOUT:-3000}"

# Project-level per-route quotas (gw-limit-req on consumer)
GW_RATE_ECHO="${GW_RATE_ECHO:-5}"
GW_RATE_REWRITE="${GW_RATE_REWRITE:-1}"

put() {
  local path="$1" body="$2"
  local code
  code=$(curl -sS -o /tmp/gw-admin-resp.json -w '%{http_code}' -X PUT "${ADMIN_URL}${path}" \
    -H "X-API-KEY: ${ADMIN_KEY}" -H "Content-Type: application/json" -d "${body}")
  if [[ "$code" != "200" && "$code" != "201" ]]; then
    echo "PUT ${path} failed: HTTP ${code}" >&2
    cat /tmp/gw-admin-resp.json >&2
    exit 1
  fi
}

# --- Consumers / Credentials ---------------------------------------------
# demo-project: with project-level quota map (gw-limit-req, redis policy)
put "/consumers/${PROJECT_ID}" "{
  \"username\":\"${PROJECT_ID}\",
  \"plugins\":{
    \"gw-limit-req\":{
      \"rates\":{\"demo-echo\":${GW_RATE_ECHO},\"demo-rewrite\":${GW_RATE_REWRITE}},
      \"burst\":0,
      \"policy\":\"redis\",
      \"redis_host\":\"${REDIS_HOST}\",
      \"redis_port\":${REDIS_PORT},
      \"redis_database\":${REDIS_DATABASE},
      \"redis_timeout\":500,
      \"redis_keepalive_timeout\":10000,
      \"redis_keepalive_pool\":100,
      \"allow_degradation\":true
    }
  }
}"
put "/consumers/${PROJECT_ID}/credentials/${APP_ID}" \
  "{\"plugins\":{\"key-auth\":{\"key\":\"${API_KEY}\"}}}"

# demo-project-b: second tenant for bucket isolation demo
put "/consumers/${PROJECT_B_ID}" "{
  \"username\":\"${PROJECT_B_ID}\",
  \"plugins\":{
    \"gw-limit-req\":{
      \"rates\":{\"demo-echo\":${GW_RATE_ECHO},\"demo-rewrite\":${GW_RATE_REWRITE}},
      \"burst\":0,
      \"policy\":\"redis\",
      \"redis_host\":\"${REDIS_HOST}\",
      \"redis_port\":${REDIS_PORT},
      \"redis_database\":${REDIS_DATABASE},
      \"redis_timeout\":500,
      \"redis_keepalive_timeout\":10000,
      \"redis_keepalive_pool\":100,
      \"allow_degradation\":true
    }
  }
}"
put "/consumers/${PROJECT_B_ID}/credentials/${APP_B_ID}" \
  "{\"plugins\":{\"key-auth\":{\"key\":\"${API_KEY_B}\"}}}"

# A consumer without any service subscription, used to demo the 403 whitelist.
put "/consumers/${OUTSIDER_ID}" "{\"username\":\"${OUTSIDER_ID}\"}"
put "/consumers/${OUTSIDER_ID}/credentials/${OUTSIDER_APP_ID}" \
  "{\"plugins\":{\"key-auth\":{\"key\":\"${OUTSIDER_API_KEY}\"}}}"




# quota-demo: unified tenant quota across HTTP / streaming / WebSocket (gw-quota)
put "/consumers/${QUOTA_ID}" "{
  \"username\": \"${QUOTA_ID}\",
  \"plugins\": {
    \"gw-quota\": {
      \"quota\": 10,
      \"session_idle_ttl_ms\": 4000,
      \"ws_lease_ttl_ms\": 6000,
      \"http_lease_ttl_ms\": 8000,
      \"rate\": 0,
      \"scope\": \"consumer\",
      \"policy\": \"redis\",
      \"redis_host\": \"${REDIS_HOST}\",
      \"redis_port\": ${REDIS_PORT},
      \"redis_database\": ${REDIS_DATABASE},
      \"redis_timeout\": 500,
      \"redis_keepalive_timeout\": 10000,
      \"redis_keepalive_pool\": 100,
      \"degrade_policy\": \"fail_open\"
    }
  }
}"
put "/consumers/${QUOTA_ID}/credentials/${QUOTA_APP_ID}" \
  "{\"plugins\":{\"key-auth\":{\"key\":\"${QUOTA_API_KEY}\"}}}"
# --- Upstream -------------------------------------------------------------
put "/upstreams/echo-upstream" "{
  \"type\":\"roundrobin\",
  \"scheme\":\"http\",
  \"nodes\":{\"${TARGET_HOST}:${TARGET_PORT}\":1}
}"

# --- Route 1: demo-echo (auth + whitelist + identity headers + cors) ------
put "/routes/demo-echo" "{
  \"name\":\"demo-echo\",
  \"uri\":\"/echo\",
  \"methods\":[\"GET\",\"POST\",\"PUT\",\"DELETE\",\"OPTIONS\"],
  \"upstream_id\":\"echo-upstream\",
  \"plugins\":{
    \"key-auth\":{\"header\":\"X-API-KEY\",\"hide_credentials\":true},
    \"consumer-restriction\":{\"whitelist\":[\"${PROJECT_ID}\",\"${PROJECT_B_ID}\",\"${QUOTA_ID}\"]},
    \"proxy-rewrite\":{
      \"headers\":{
        \"set\":{
          \"User-Id\":\"\$http_x_consumer_username\",
          \"Application-Id\":\"\$http_x_credential_identifier\"
        },
        \"remove\":[\"X-Consumer-Username\",\"X-Credential-Identifier\"]
      }
    },
    \"gw-auth-log\":{\"auth_header\":\"x-api-key\",\"status_codes\":[401,403]},
    \"prometheus\":{},
    \"cors\":{
      \"allow_origins\":\"*\",
      \"allow_methods\":\"GET,POST,PUT,DELETE,OPTIONS\",
      \"allow_headers\":\"*\",
      \"expose_headers\":\"*\",
      \"max_age\":3600,
      \"allow_credential\":false
    }
  }
}"

# --- Route 2: fixed uri rewrite ------------------------------------------
put "/routes/demo-rewrite" "{
  \"name\":\"demo-rewrite\",
  \"uri\":\"/rewrite/uri\",
  \"methods\":[\"GET\"],
  \"upstream_id\":\"echo-upstream\",
  \"plugins\":{
    \"key-auth\":{\"header\":\"X-API-KEY\",\"hide_credentials\":true},
    \"consumer-restriction\":{\"whitelist\":[\"${PROJECT_ID}\"]},
    \"proxy-rewrite\":{\"uri\":\"/inner/echo\"},
    \"prometheus\":{}
  }
}"

# --- Route 3: regex_uri rewrite (strip service prefix) --------------------
put "/routes/demo-license" "{
  \"name\":\"demo-license\",
  \"uri\":\"/wakeup/license/*\",
  \"methods\":[\"POST\"],
  \"upstream_id\":\"echo-upstream\",
  \"plugins\":{
    \"key-auth\":{\"header\":\"X-API-KEY\",\"hide_credentials\":true},
    \"consumer-restriction\":{\"whitelist\":[\"${PROJECT_ID}\"]},
    \"proxy-rewrite\":{
      \"regex_uri\":[\"^/wakeup/license/(.*)\",\"/license/\$1\"]
    },
    \"prometheus\":{}
  }
}"

# --- Route 4: service-level rate limit (redis policy) ---------------------
put "/routes/demo-limited" "{
  \"name\":\"demo-limited\",
  \"uri\":\"/limited\",
  \"methods\":[\"GET\"],
  \"upstream_id\":\"echo-upstream\",
  \"plugins\":{
    \"key-auth\":{\"header\":\"X-API-KEY\",\"hide_credentials\":true},
    \"consumer-restriction\":{\"whitelist\":[\"${PROJECT_ID}\"]},
    \"limit-req\":{
      \"rate\":${LIMIT_RATE},
      \"burst\":0,
      \"key_type\":\"var\",
      \"key\":\"server_addr\",
      \"nodelay\":true,
      \"rejected_code\":429,
      \"policy\":\"redis\",
      \"redis_host\":\"${REDIS_HOST}\",
      \"redis_port\":${REDIS_PORT},
      \"redis_database\":${REDIS_DATABASE},
      \"redis_timeout\":${REDIS_TIMEOUT}
    },
    \"prometheus\":{}
  }
}"


# --- Route 5: session affinity (sticky by Request-Id + draining) -----------
put "/routes/demo-stream" "{
  \"name\":\"demo-stream\",
  \"uri\":\"/stream\",
  \"methods\":[\"POST\"],
  \"upstream_id\":\"echo-upstream\",
  \"plugins\":{
    \"key-auth\":{\"header\":\"X-API-KEY\",\"hide_credentials\":true},
    \"consumer-restriction\":{\"whitelist\":[\"${PROJECT_ID}\",\"${PROJECT_B_ID}\",\"${QUOTA_ID}\"]},
    \"gw-session-affinity\":{
      \"nodes\":[\"${TARGET_HOST}:${TARGET_PORT}\",\"${MOCK_B_TARGET}\"],
      \"hash_header\":\"Request-Id\",
      \"sequence_header\":\"Sequence-Id\",
      \"start_seq\":1,
      \"skip_seq\":-1,
      \"session_ttl_ms\":60000,
      \"policy\":\"redis\",
      \"redis_host\":\"${REDIS_HOST}\",
      \"redis_port\":${REDIS_PORT},
      \"redis_database\":${REDIS_DATABASE},
      \"redis_timeout\":500,
      \"redis_keepalive_timeout\":10000,
      \"redis_keepalive_pool\":100,
      \"degrade_to_local\":true
    },
    \"prometheus\":{}
  }
}"




# --- Route 6: WebSocket (gw-quota shared pool demo) ---
put "/routes/demo-ws" "{
  \"name\": \"demo-ws\",
  \"uri\": \"/ws\",
  \"methods\": [\"GET\"],
  \"enable_websocket\": true,
  \"upstream_id\": \"echo-upstream\",
  \"plugins\": {
    \"key-auth\": {\"header\": \"X-API-KEY\", \"hide_credentials\": true},
    \"consumer-restriction\": {\"whitelist\": [\"${PROJECT_ID}\", \"${PROJECT_B_ID}\", \"${QUOTA_ID}\"]},
    \"prometheus\": {}
  }
}"

echo "gateway demo config applied"
