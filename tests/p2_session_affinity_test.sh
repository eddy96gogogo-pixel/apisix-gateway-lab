#!/usr/bin/env bash
# P2 test: gw-session-affinity (sticky routing + graceful draining + redis fallback).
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

req_json() {
  curl -sS -X POST -H "X-API-KEY: ${DEMO_KEY}" -H "Request-Id: ${1}" -H "Sequence-Id: ${2}" "${GATEWAY_URL}/stream"
}
node_of() {
  python3 -c 'import json,sys; print(json.load(sys.stdin)["node"])'
}
rcli() {
  docker exec "${REDIS_CONTAINER}" redis-cli -n "${REDIS_DB}" "$@"
}
redis_del_pattern() {
  local pattern="$1" k
  for k in $(rcli --scan --pattern "$pattern" 2>/dev/null); do
    rcli del "$k" >/dev/null 2>&1 || true
  done
}
plugin_meta_put() {
  curl -sS -o /dev/null -w '%{http_code}' -X PUT "${ADMIN_URL}/plugin_metadata/gw-session-affinity" \
    -H "X-API-KEY: ${ADMIN_KEY}" -H 'Content-Type: application/json' -d "$1"
}

cleanup() {
  docker start "${REDIS_CONTAINER}" >/dev/null 2>&1 || true
  plugin_meta_put '{"draining_nodes":[]}' >/dev/null 2>&1 || true
}
trap cleanup EXIT

plugin_meta_put '{"draining_nodes":[]}' >/dev/null
redis_del_pattern 'gw:sess:*'

# ---------- 1. sticky routing ----------
sleep 0.3
n1=$(req_json sess-sticky-1 1 | node_of)
[[ "$n1" == "mock-a" || "$n1" == "mock-b" ]] || fail "unexpected node: $n1"
for s in 2 3 4; do
  n=$(req_json sess-sticky-1 "$s" | node_of)
  [[ "$n" == "$n1" ]] || fail "sticky broken: seq1=$n1 seq$s=$n"
done
pass "same Request-Id seq1..4 -> same node ($n1)"

# ---------- 2. distribution across nodes ----------
nodes=""
for i in $(seq 1 24); do
  n=$(req_json "sess-dist-$i" 1 | node_of)
  nodes="$nodes $n"
done
echo "$nodes" | grep -q "mock-a" || fail "distribution: no mock-a in [$nodes]"
echo "$nodes" | grep -q "mock-b" || fail "distribution: no mock-b in [$nodes]"
pass "24 distinct Request-Ids are spread across mock-a and mock-b"

# ---------- 3. seq=-1 (non-stream) skips session management ----------
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-API-KEY: ${DEMO_KEY}" \
  -H 'Request-Id: sess-skip-1' -H 'Sequence-Id: -1' "${GATEWAY_URL}/stream")
[[ "$code" == "200" ]] || fail "seq=-1 expected 200, got $code"
exists=$(rcli EXISTS gw:sess:demo-project:sess-skip-1 | tr -d '\r')
[[ "$exists" == "0" ]] || fail "seq=-1 should not store session mapping"
pass "Sequence-Id=-1 skips session management (no mapping stored)"

# ---------- 4. redis key + sliding TTL ----------
req_json sess-ttl-1 1 >/dev/null
val=$(rcli GET gw:sess:demo-project:sess-ttl-1 | tr -d '\r')
[[ -n "$val" ]] || fail "session mapping missing in redis"
ttl=$(rcli TTL gw:sess:demo-project:sess-ttl-1 | tr -d '\r')
[[ "$ttl" -gt 0 && "$ttl" -le 60 ]] || fail "unexpected TTL: $ttl"
sleep 4
req_json sess-ttl-1 2 >/dev/null
pttl=$(rcli PTTL gw:sess:demo-project:sess-ttl-1 | tr -d '\r')
[[ "$pttl" -gt 58000 ]] || fail "TTL not renewed on lookup (pttl=$pttl)"
pass "redis mapping present (value=$val), sliding TTL renewed (pttl=${pttl}ms)"

# ---------- 5. graceful draining ----------
rid_b=""
for i in $(seq 1 40); do
  rid="sess-drain-$i"
  n=$(req_json "$rid" 1 | node_of)
  if [[ "$n" == "mock-b" ]]; then rid_b="$rid"; break; fi
done
[[ -n "$rid_b" ]] || fail "could not find a session pinned to mock-b"
n=$(req_json "$rid_b" 2 | node_of)
[[ "$n" == "mock-b" ]] || fail "existing session expected mock-b, got $n"

plugin_meta_put '{"draining_nodes":["mock-upstream-b:8080"]}' >/dev/null
sleep 1
for i in $(seq 1 16); do
  n=$(req_json "sess-new-$i" 1 | node_of)
  [[ "$n" == "mock-a" ]] || fail "new session should avoid draining mock-b, got $n"
done
n=$(req_json "$rid_b" 3 | node_of)
[[ "$n" == "mock-b" ]] || fail "existing session on draining node should continue, got $n"
plugin_meta_put '{"draining_nodes":[]}' >/dev/null
sleep 0.5
pass "draining: new sessions avoid mock-b, existing session ($rid_b) still routed to mock-b"

# ---------- 5b. per-tenant key isolation (same Request-Id across projects) ----------
rid="sess-tenant-shared"
rcli SET "gw:sess:demo-project:${rid}" "mock-upstream-b:8080" PX 60000 >/dev/null
rcli SET "gw:sess:demo-project-b:${rid}" "mock-upstream:8080" PX 60000 >/dev/null
n_a=$(curl -sS -X POST -H "X-API-KEY: ${DEMO_KEY}" -H "Request-Id: ${rid}" -H 'Sequence-Id: 2' "${GATEWAY_URL}/stream" | node_of)
n_b=$(curl -sS -X POST -H "X-API-KEY: ${DEMO_B_KEY}" -H "Request-Id: ${rid}" -H 'Sequence-Id: 2' "${GATEWAY_URL}/stream" | node_of)
[[ "$n_a" == "mock-b" ]] || fail "tenant A should route to mock-b via its own key, got $n_a"
[[ "$n_b" == "mock-a" ]] || fail "tenant B should route to mock-a via its own key, got $n_b"
pass "session mapping is isolated per tenant (same Request-Id -> different nodes)"

# ---------- 6. redis outage -> local shared dict fallback ----------
rid="sess-degrade-1"
n1=$(req_json "$rid" 1 | node_of)
docker stop "${REDIS_CONTAINER}" >/dev/null
sleep 1
n2=$(req_json "$rid" 2 | node_of)
[[ "$n2" == "$n1" ]] || fail "degrade: expected $n1 from local fallback, got $n2"
n3=$(req_json "sess-degrade-2" 1 | node_of)
[[ "$n3" == "mock-a" || "$n3" == "mock-b" ]] || fail "degrade: new request failed, got $n3"
docker start "${REDIS_CONTAINER}" >/dev/null
for _ in $(seq 1 30); do
  if docker exec "${REDIS_CONTAINER}" redis-cli ping >/dev/null 2>&1; then break; fi
  sleep 1
done
pass "redis outage: session stickiness preserved via local shared dict fallback"

# ---------- 7. requests continue after redis recovery ----------
req_json "$rid" 3 >/dev/null
pass "after redis recovery requests continue to succeed"

echo "gw-session-affinity tests passed"
