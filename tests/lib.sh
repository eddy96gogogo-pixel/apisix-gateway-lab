#!/usr/bin/env bash
# Shared helpers for gateway integration test scripts (source this file).
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://127.0.0.1:9080}"
ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-lab-admin-key}"
REDIS_CONTAINER="${REDIS_CONTAINER:-gateway-lab_redis_1}"
REDIS_DB="${REDIS_DB:-2}"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

rcli() {
  docker exec "$REDIS_CONTAINER" redis-cli -n "$REDIS_DB" "$@"
}

redis_del_pattern() {
  local pattern="$1" k
  for k in $(rcli --scan --pattern "$pattern" 2>/dev/null); do
    rcli del "$k" >/dev/null 2>&1 || true
  done
}

admin_put() {
  curl -sS -o /tmp/gw-test-admin-resp.json -w '%{http_code}' -X PUT "$ADMIN_URL$1" \
    -H "X-API-KEY: $ADMIN_KEY" -H 'Content-Type: application/json' -d "$2"
}

admin_del() {
  curl -sS -o /dev/null -X DELETE "$ADMIN_URL$1" -H "X-API-KEY: $ADMIN_KEY" || true
}

burst_codes() {
  local url="$1" key="$2" total="$3" tmp
  tmp=$(mktemp)
  for _ in $(seq 1 "$total"); do
    curl -s -o /dev/null -w '%{http_code}\n' -H "X-API-KEY: $key" "$url" >> "$tmp" &
  done
  wait
  sort "$tmp" | uniq -c | tr -s ' '
  rm -f "$tmp"
}

count_code() { echo "$1" | awk -v c="$2" '$2 == c {print $1}' | head -1; }
