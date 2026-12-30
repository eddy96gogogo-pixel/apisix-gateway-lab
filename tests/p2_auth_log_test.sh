#!/usr/bin/env bash
# P2 test: gw-auth-log (structured, redacted logs for failed authentication).
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
CONTAINERS="${CONTAINERS:-gateway-lab_apisix-1_1 gateway-lab_apisix-2_1 gateway-lab_apisix-3_1}"

source "$(dirname "$0")/lib.sh"

auth_log_count() {
  local c n total=0
  for c in $CONTAINERS; do
    n=$(docker logs "$c" 2>&1 | grep -c 'gw-auth-log: ' || true)
    total=$((total + n))
  done
  echo "$total"
}

marker() { echo "m-$$-$RANDOM$RANDOM"; }

# Find the gw-auth-log JSON line carrying the unique request marker across all instances.
find_log() {
  local m="$1" c line
  for _ in $(seq 1 25); do
    for c in $CONTAINERS; do
      line=$(docker logs "$c" 2>&1 | grep 'gw-auth-log: ' | grep "$m" | tail -1 || true)
      if [ -n "$line" ]; then
        echo "$line" | sed 's/^.*gw-auth-log: //' | sed 's/ while logging request.*$//'
        return 0
      fi
    done
    sleep 0.15
  done
  return 1
}

# 1) no key -> 401 + log with auth_header_present=false
m=$(marker)
code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-Log-Marker: $m" "$GATEWAY_URL/echo")
[[ "$code" == "401" ]] || fail "no key expected 401, got $code"
find_log "$m" | python3 -c '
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
m=$(marker)
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-API-KEY: wrong-key-12345' -H "X-Log-Marker: $m" "$GATEWAY_URL/echo")
[[ "$code" == "401" ]] || fail "wrong key expected 401, got $code"
find_log "$m" | python3 -c '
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
sleep 0.4
after=$(auth_log_count)
[[ "$after" == "$before" ]] || fail "valid request should not emit gw-auth-log entry (before=$before after=$after)"
pass "valid key -> 200, no auth-log entry"

# 4) whitelist rejection -> 403 log with consumer=outsider
m=$(marker)
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-API-KEY: outsider-key-999' -H "X-Log-Marker: $m" "$GATEWAY_URL/echo")
[[ "$code" == "403" ]] || fail "outsider expected 403, got $code"
find_log "$m" | python3 -c '
import json, sys
e = json.load(sys.stdin)
assert e["status"] == 403, e
assert e.get("consumer") == "outsider", e
assert e.get("credential") == "outsider-app", e
assert e["auth_header_present"] is True, e
' || fail "403 log assertion failed"
pass "whitelist 403 -> log with consumer=outsider"

echo "gw-auth-log tests passed"
