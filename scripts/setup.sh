#!/usr/bin/env bash
# Apply demo configuration to the gateway through the Admin API.
set -euo pipefail

ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"
PROJECT_ID="${PROJECT_ID:-demo-project}"
APP_ID="${APP_ID:-demo-app}"
API_KEY="${API_KEY:-demo-key-123456}"
SERVICE_ID="${SERVICE_ID:-demo-echo}"
TARGET_HOST="${TARGET_HOST:-mock-upstream}"
TARGET_PORT="${TARGET_PORT:-8080}"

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

put "/consumers/${PROJECT_ID}" "{\"username\":\"${PROJECT_ID}\"}"

put "/consumers/${PROJECT_ID}/credentials/${APP_ID}" \
  "{\"plugins\":{\"key-auth\":{\"key\":\"${API_KEY}\"}}}"

put "/upstreams/echo-upstream" "{
  \"type\":\"roundrobin\",
  \"scheme\":\"http\",
  \"nodes\":{\"${TARGET_HOST}:${TARGET_PORT}\":1}
}"

put "/routes/${SERVICE_ID}" "{
  \"name\":\"${SERVICE_ID}\",
  \"uri\":\"/echo\",
  \"methods\":[\"GET\",\"POST\",\"PUT\",\"DELETE\",\"OPTIONS\"],
  \"upstream_id\":\"echo-upstream\",
  \"plugins\":{
    \"key-auth\":{\"header\":\"X-API-KEY\",\"hide_credentials\":true},
    \"proxy-rewrite\":{
      \"headers\":{
        \"set\":{
          \"User-Id\":\"\$http_x_consumer_username\",
          \"Application-Id\":\"\$http_x_credential_identifier\"
        },
        \"remove\":[\"X-Consumer-Username\",\"X-Credential-Identifier\"]
      }
    },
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

echo "gateway demo config applied"
