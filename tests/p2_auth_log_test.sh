#!/usr/bin/env bash
# P2 test: gw-auth-log (structured, redacted logs for failed authentication).
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
CONTAINER="${CONTAINER:-gateway-lab_apisix_1}"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

auth_log_count() {
  docker logs "$CONTAINER" 2>&1 | grep -c 'gw-auth-log: ' || true
}

latest_auth_log() {
  docker logs "$CONTAINER" 2>&1 | grep 'gw-auth-log: ' | tail -1 | sed 's/^.*gw-auth-log: //' | sed 's/ while logging request.*$//'
}

# 1) no key -> 401 + log with auth_header_present=false
before=$(auth_log_count)
code=$(curl -s -o /dev/null -w '%{http_code}' "$GATEWAY_URL/echo")
[[ "$code" == "401" ]] || fail "no key expected 401, got $code"
sleep 0.3
after=$(auth_log_count)
[[ "$after" -gt "$before" ]] || fail "no gw-auth-log entry emitted for 401 (missing key)"
latest_auth_log | python3 -c '
import json, sys
e = json.load(sys.stdin)
assert e["status"] == 401, e
assert e["auth_header_present"] is False, e
assert e.get("consumer") is None, e
assert e["route_id"] == "demo-echo", e
assert e["method"] == "GET" and e["uri"] == "/echo", e
' || fail "missing-key log assertion failed"
pass "no key -> 401 log with auth_header_present=false"

# 2) wrong key -> 401 + masked fingerprint, raw key must not appear
before=$(auth_log_count)
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-API-KEY: wrong-key-12345' "$GATEWAY_URL/echo")
[[ "$code" == "401" ]] || fail "wrong key expected 401, got $code"
sleep 0.3
after=$(auth_log_count)
[[ "$after" -gt "$before" ]] || fail "no gw-auth-log entry emitted for 401 (invalid key)"
latest_auth_log | python3 -c '
import json, sys
e = json.load(sys.stdin)
assert e["status"] == 401, e
assert e["auth_header_present"] is True, e
assert e.get("consumer") is None, e
masked = e["headers"]["x-api-key"]
assert masked.startswith("****"), masked
assert "md5=" in masked and "len=15" in masked, masked
assert "wrong-key-12345" not in json.dumps(e), e
' || fail "wrong-key log assertion failed"
pass "wrong key -> 401 log with masked x-api-key fingerprint"

# 3) valid key -> 200 and NO auth-log entry
before=$(auth_log_count)
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-API-KEY: demo-key-123456' "$GATEWAY_URL/echo")
[[ "$code" == "200" ]] || fail "valid key expected 200, got $code"
sleep 0.3
after=$(auth_log_count)
[[ "$after" == "$before" ]] || fail "valid request should not emit gw-auth-log entry"
pass "valid key -> 200, no auth-log entry"

# 4) whitelist rejection -> 403 log with consumer=outsider
before=$(auth_log_count)
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-API-KEY: outsider-key-999' "$GATEWAY_URL/echo")
[[ "$code" == "403" ]] || fail "outsider expected 403, got $code"
sleep 0.3
after=$(auth_log_count)
[[ "$after" -gt "$before" ]] || fail "no gw-auth-log entry emitted for 403"
latest_auth_log | python3 -c '
import json, sys
e = json.load(sys.stdin)
assert e["status"] == 403, e
assert e.get("consumer") == "outsider", e
assert e.get("credential") == "outsider-app", e
assert e["auth_header_present"] is True, e
' || fail "403 log assertion failed"
pass "whitelist 403 -> log with consumer=outsider"

echo "gw-auth-log tests passed"
