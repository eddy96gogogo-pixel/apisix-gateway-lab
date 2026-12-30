#!/usr/bin/env bash
# P2 test: gw-limit-req (per project x route rate limiting).
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"
DEMO_KEY="${DEMO_KEY:-demo-key-123456}"
DEMO_B_KEY="${DEMO_B_KEY:-demo-key-b-222}"
REDIS_CONTAINER="${REDIS_CONTAINER:-gateway-lab_redis_1}"
REDIS_DB="${REDIS_DB:-2}"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

admin_put() {
  curl -sS -o /tmp/p2-lr-resp.json -w '%{http_code}' -X PUT "${ADMIN_URL}$1" \
    -H "X-API-KEY: ${ADMIN_KEY}" -H 'Content-Type: application/json' -d "$2"
}
admin_del() {
  curl -sS -o /dev/null -X DELETE "${ADMIN_URL}$1" -H "X-API-KEY: ${ADMIN_KEY}" || true
}
redis_del_pattern() {
  local pattern="$1" k
  for k in $(docker exec "$REDIS_CONTAINER" redis-cli -n "$REDIS_DB" --scan --pattern "$pattern" 2>/dev/null); do
    docker exec "$REDIS_CONTAINER" redis-cli -n "$REDIS_DB" del "$k" >/dev/null 2>&1 || true
  done
}
burst_codes() {
  local url="$1" key="$2" total="$3" tmp
  tmp=$(mktemp)
  for _ in $(seq 1 "$total"); do
    curl -s -o /dev/null -w '%{http_code}\n' -H "X-API-KEY: ${key}" "$url" >> "$tmp" &
  done
  wait
  sort "$tmp" | uniq -c | tr -s ' '
  rm -f "$tmp"
}
count_code() { echo "$1" | awk -v c="$2" '$2 == c {print $1}' | head -1; }

# ---------- 1. per-route thresholds (demo-echo=5, demo-rewrite=1) ----------
redis_del_pattern 'gw:limit:*'
sleep 1.2
out=$(burst_codes "${GATEWAY_URL}/echo" "$DEMO_KEY" 14)
n200=$(count_code "$out" 200); n429=$(count_code "$out" 429)
n200=${n200:-0}; n429=${n429:-0}
echo "demo-echo 14 parallel: $out"
[[ "$n200" -ge 2 && "$n200" -le 8 ]] || fail "demo-echo expected ~5 allowed, got n200=$n200 n429=$n429"
[[ "$n429" -ge 5 ]] || fail "demo-echo expected >=5 rejected, got n200=$n200 n429=$n429"
pass "gw-limit-req: demo-echo(rate=5) -> ${n200}x200, ${n429}x429"

sleep 1.2
out=$(burst_codes "${GATEWAY_URL}/rewrite/uri" "$DEMO_KEY" 8)
n200=$(count_code "$out" 200); n429=$(count_code "$out" 429)
n200=${n200:-0}; n429=${n429:-0}
echo "demo-rewrite 8 parallel: $out"
[[ "$n200" -ge 1 && "$n200" -le 3 ]] || fail "demo-rewrite expected ~1 allowed, got n200=$n200 n429=$n429"
[[ "$n429" -ge 4 ]] || fail "demo-rewrite expected >=4 rejected, got n200=$n200 n429=$n429"
pass "gw-limit-req: demo-rewrite(rate=1) -> ${n200}x200, ${n429}x429"

# ---------- 2. route without rates entry is untouched ----------
sleep 0.3
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-API-KEY: ${DEMO_KEY}" "${GATEWAY_URL}/wakeup/license/get_public_key")
[[ "$code" == "200" ]] || fail "unlisted route expected 200, got $code"
pass "gw-limit-req: route without rates entry passes through"

# ---------- 3. per-consumer isolation ----------
redis_del_pattern 'gw:limit:*'
sleep 1.2
out=$(burst_codes "${GATEWAY_URL}/echo" "$DEMO_KEY" 14)
n429=$(count_code "$out" 429); n429=${n429:-0}
[[ "$n429" -ge 5 ]] || fail "isolation setup: expected demo-project to be limited, got $out"
code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-API-KEY: ${DEMO_B_KEY}" "${GATEWAY_URL}/echo")
[[ "$code" == "200" ]] || fail "demo-project-b should have its own bucket, got $code"
pass "gw-limit-req: buckets are isolated per consumer"

# ---------- 4. redis keys exist with expected prefix ----------
keys=$(docker exec "$REDIS_CONTAINER" redis-cli -n "$REDIS_DB" --scan --pattern 'gw:limit:demo-project:demo-echo*' | head -3 | tr '\n' ' ')
[[ -n "$keys" ]] || fail "expected redis keys gw:limit:demo-project:demo-echo*"
pass "gw-limit-req: redis keys present (${keys})"

# ---------- 5/6 temp resources are cleaned up on exit ----------
cleanup() {
  admin_del /routes/p2-local-route
  admin_del /consumers/p2-local-consumer
  admin_del /routes/p2-shard-route
  admin_del /consumers/p2-shard-consumer
}
trap cleanup EXIT

# ---------- 5. local policy (shared dict) on a temp route/consumer ----------
admin_put /routes/p2-local-route '{
  "name":"p2-local-route","uri":"/p2-local","methods":["GET"],
  "upstream_id":"echo-upstream",
  "plugins":{"key-auth":{"header":"X-API-KEY","hide_credentials":true}}
}' >/dev/null
admin_put /consumers/p2-local-consumer '{
  "username":"p2-local-consumer",
  "plugins":{"gw-limit-req":{"rates":{"p2-local-route":2},"burst":0,"policy":"local"}}
}' >/dev/null
admin_put /consumers/p2-local-consumer/credentials/p2-local-app '{"plugins":{"key-auth":{"key":"p2-local-key"}}}' >/dev/null

out=$(burst_codes "${GATEWAY_URL}/p2-local" "p2-local-key" 10)
n200=$(count_code "$out" 200); n429=$(count_code "$out" 429)
n200=${n200:-0}; n429=${n429:-0}
echo "p2-local 10 parallel: $out"
[[ "$n200" -ge 1 && "$n429" -ge 3 ]] || fail "local policy expected limited results, got n200=$n200 n429=$n429"
pass "gw-limit-req: policy=local -> ${n200}x200, ${n429}x429"

# ---------- 6. bucket_shards spreads keys ----------
admin_put /routes/p2-shard-route '{
  "name":"p2-shard-route","uri":"/p2-shard","methods":["GET"],
  "upstream_id":"echo-upstream",
  "plugins":{"key-auth":{"header":"X-API-KEY","hide_credentials":true}}
}' >/dev/null
admin_put /consumers/p2-shard-consumer '{
  "username":"p2-shard-consumer",
  "plugins":{"gw-limit-req":{"rates":{"p2-shard-route":8},"burst":0,"bucket_shards":4,
    "policy":"redis","redis_host":"redis","redis_port":6379,"redis_database":2,
    "redis_timeout":500,"allow_degradation":true}}
}' >/dev/null
admin_put /consumers/p2-shard-consumer/credentials/p2-shard-app '{"plugins":{"key-auth":{"key":"p2-shard-key"}}}' >/dev/null

redis_del_pattern 'gw:limit:p2-shard-consumer:p2-shard-route*'
burst_codes "${GATEWAY_URL}/p2-shard" "p2-shard-key" 24 >/dev/null
shards=$(docker exec "$REDIS_CONTAINER" redis-cli -n "$REDIS_DB" --scan --pattern 'gw:limit:p2-shard-consumer:p2-shard-route*' | wc -l | tr -d ' ')
[[ "$shards" -ge 2 ]] || fail "bucket_shards=4 expected multiple shard keys, got $shards"
pass "gw-limit-req: bucket_shards=4 created ${shards} shard keys"

echo "gw-limit-req tests passed"
