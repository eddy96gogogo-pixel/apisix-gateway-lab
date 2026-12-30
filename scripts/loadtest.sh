#!/usr/bin/env bash
# Baseline load test through the Nginx LB (creates two temporary routes, removes them after).
set -euo pipefail

ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"
GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
API_KEY="${API_KEY:-demo-key-123456}"

put_route() {
  local code
  code=$(curl -sS -o /dev/null -w '%{http_code}' -X PUT "${ADMIN_URL}$1" \
    -H "X-API-KEY: ${ADMIN_KEY}" -H 'Content-Type: application/json' -d "$2")
  echo "PUT $1 -> HTTP ${code}"
}
del_route() { curl -s -o /dev/null -X DELETE "${ADMIN_URL}$1" -H "X-API-KEY: ${ADMIN_KEY}" || true; }
cleanup() { del_route /routes/load-noauth; del_route /routes/load-auth; }
trap cleanup EXIT

put_route /routes/load-noauth '{"name":"load-noauth","uri":"/load/noauth","methods":["GET"],"upstream_id":"echo-upstream","plugins":{"prometheus":{}}}'
put_route /routes/load-auth '{"name":"load-auth","uri":"/load/auth","methods":["GET"],"upstream_id":"echo-upstream","plugins":{"key-auth":{"header":"X-API-KEY","hide_credentials":true},"consumer-restriction":{"whitelist":["demo-project"]},"proxy-rewrite":{"headers":{"set":{"User-Id":"$http_x_consumer_username","Application-Id":"$http_x_credential_identifier"},"remove":["X-Consumer-Username","X-Credential-Identifier"]}},"prometheus":{}}}'
sleep 0.5

run_ab() {
  local label="$1"; shift
  echo "===== ${label} ====="
  ab "$@" 2>&1 | grep -E 'Complete requests|Failed requests|Requests per second|Time per request|50%|95%|99%' | head -12
  echo
}

run_ab "no-auth  /load/noauth  n=3000 c=50"  -n 3000 -c 50 "${GATEWAY_URL}/load/noauth"
run_ab "auth     /load/auth    n=3000 c=50"  -n 3000 -c 50 -H "X-API-KEY: ${API_KEY}" "${GATEWAY_URL}/load/auth"
run_ab "no-auth  /load/noauth  n=3000 c=100" -n 3000 -c 100 "${GATEWAY_URL}/load/noauth"
run_ab "auth     /load/auth    n=3000 c=100" -n 3000 -c 100 -H "X-API-KEY: ${API_KEY}" "${GATEWAY_URL}/load/auth"
