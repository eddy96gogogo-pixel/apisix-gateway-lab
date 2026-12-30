#!/usr/bin/env bash
# P1 feature tests: whitelist 403, path rewrite (uri / regex_uri), limit-req 429, CORS preflight.
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"
DEMO_KEY="${DEMO_KEY:-demo-key-123456}"
OUTSIDER_KEY="${OUTSIDER_KEY:-outsider-key-999}"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# 1) no key -> 401
code=$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/echo")
[[ "$code" == "401" ]] || fail "no key expected 401, got $code"
pass "key-auth: no key -> 401"

# 2) unknown key -> 401
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-API-KEY: wrong-key' "${GATEWAY_URL}/echo")
[[ "$code" == "401" ]] || fail "wrong key expected 401, got $code"
pass "key-auth: wrong key -> 401"

# 3) consumer-restriction: outsider not in whitelist -> 403
code=$(curl -s -o /tmp/p1-body.json -w '%{http_code}' -H "X-API-KEY: ${OUTSIDER_KEY}" "${GATEWAY_URL}/echo")
[[ "$code" == "403" ]] || fail "outsider expected 403, got $code ($(cat /tmp/p1-body.json))"
pass "consumer-restriction: outsider -> 403"

# 4) allowed project -> 200 with injected identity headers
sleep 0.3
body=$(curl -sS -H "X-API-KEY: ${DEMO_KEY}" "${GATEWAY_URL}/echo")
echo "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
headers = data["headers"]
assert headers.get("user-id") == "demo-project", headers
assert headers.get("application-id") == "demo-app", headers
assert "x-api-key" not in headers, headers
assert "x-consumer-username" not in headers, headers
' || fail "identity header assertion failed"
pass "demo-project -> 200 with User-Id / Application-Id injected"

# 5) proxy-rewrite uri: /rewrite/uri -> upstream /inner/echo
path=$(curl -sS -H "X-API-KEY: ${DEMO_KEY}" "${GATEWAY_URL}/rewrite/uri" | python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])')
[[ "$path" == "/inner/echo" ]] || fail "uri rewrite expected /inner/echo, got $path"
pass "proxy-rewrite uri: /rewrite/uri -> /inner/echo"

# 6) proxy-rewrite regex_uri: /wakeup/license/x -> upstream /license/x
path=$(curl -sS -X POST -H "X-API-KEY: ${DEMO_KEY}" "${GATEWAY_URL}/wakeup/license/get_public_key" | python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])')
[[ "$path" == "/license/get_public_key" ]] || fail "regex_uri rewrite expected /license/get_public_key, got $path"
pass "proxy-rewrite regex_uri: /wakeup/license/get_public_key -> /license/get_public_key"

# 7) CORS preflight without key -> 200 with Access-Control headers
resp=$(curl -sS -o /dev/null -D - -X OPTIONS "${GATEWAY_URL}/echo" \
  -H 'Origin: http://example.com' \
  -H 'Access-Control-Request-Method: POST' \
  -H 'Access-Control-Request-Headers: X-API-KEY,Content-Type')
echo "$resp" | grep -qi '^HTTP/1.1 200' || fail "CORS preflight expected 200"
echo "$resp" | grep -qi '^Access-Control-Allow-Origin: \*' || fail "missing Access-Control-Allow-Origin"
pass "cors: OPTIONS preflight -> 200 without API key"

# 8) limit-req (rate=2/s, burst=0, nodelay, redis policy): 12 parallel -> some 200, some 429
sleep 1.2
tmp=$(mktemp)
for _ in $(seq 1 12); do
  curl -s -o /dev/null -w '%{http_code}\n' -H "X-API-KEY: ${DEMO_KEY}" "${GATEWAY_URL}/limited" >> "$tmp" &
done
wait
n200=$(grep -c '^200$' "$tmp" || true)
n429=$(grep -c '^429$' "$tmp" || true)
rm -f "$tmp"
[[ "$n200" -ge 1 ]] || fail "limit-req: expected at least one 200, got n200=$n200 n429=$n429"
[[ "$n429" -ge 1 ]] || fail "limit-req: expected at least one 429, got n200=$n200 n429=$n429"
pass "limit-req: 12 parallel requests -> ${n200}x200, ${n429}x429"

# 9) admin API reachable
curl -sS -H "X-API-KEY: ${ADMIN_KEY}" "${ADMIN_URL}/routes" >/dev/null
pass "admin api reachable"

echo "P1 tests passed"
