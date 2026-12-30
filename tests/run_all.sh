#!/usr/bin/env bash
# Run the whole integration test suite sequentially.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "waiting for gateway via LB..."
for i in $(seq 1 40); do
  code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9080/echo || true)
  if [ "$code" = "401" ]; then echo "gateway ready (LB -> APISIX cluster)"; break; fi
  sleep 1
done

bash tests/smoke_test.sh
bash tests/p1_test.sh
bash tests/p2_auth_log_test.sh
bash tests/p2_limit_req_test.sh
python3 tests/p2_quota_test.py
sleep 2
bash tests/p2_session_affinity_test.sh
python3 tests/ha_test.py

echo "ALL TESTS PASSED"
