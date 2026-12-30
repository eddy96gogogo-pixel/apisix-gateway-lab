#!/usr/bin/env bash
# End-to-end smoke test for the demo route.
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"
API_KEY="${API_KEY:-demo-key-123456}"
ROUTE_URI="${ROUTE_URI:-/echo}"

fail() { echo "FAIL: $*" >&2; exit 1; }

code=$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}${ROUTE_URI}")
[[ "$code" == "401" ]] || fail "expected 401 without key, got $code"

code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-API-KEY: wrong-key" "${GATEWAY_URL}${ROUTE_URI}")
[[ "$code" == "401" ]] || fail "expected 401 with wrong key, got $code"

# Retry briefly while the mock upstream container is still starting.
body=""
for _ in $(seq 1 20); do
  body=$(curl -sS -m 5 -H "X-API-KEY: ${API_KEY}" "${GATEWAY_URL}${ROUTE_URI}" || true)
  if echo "$body" | grep -q '"node"'; then break; fi
  sleep 1
done
echo "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert data["method"] == "GET", data
headers = data["headers"]
assert headers.get("user-id") == "demo-project", headers
assert headers.get("application-id") == "demo-app", headers
assert "x-api-key" not in headers, headers
assert "x-consumer-username" not in headers, headers
print("smoke ok: node=%s path=%s user-id=%s application-id=%s" % (
    data["node"], data["path"], headers.get("user-id"), headers.get("application-id")))
'

curl -sS -H "X-API-KEY: ${ADMIN_KEY}" "${ADMIN_URL}/routes" >/dev/null
echo "admin api ok"
