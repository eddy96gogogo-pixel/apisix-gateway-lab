#!/usr/bin/env python3
"""P3 HA tests: LB spread, instance failover, config consistency,
cross-instance limit/session/quota, Redis outage, etcd node failure."""
import base64
import json
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

GATEWAY = "http://127.0.0.1:9080"
GW_HOST = "127.0.0.1"
GW_PORT = 9080
ADMIN_KEY = "lab-admin-key"
ADMINS = [
    "http://127.0.0.1:9180/apisix/admin",
    "http://127.0.0.1:9181/apisix/admin",
    "http://127.0.0.1:9182/apisix/admin",
]
DEMO_KEY = "demo-key-123456"
QUOTA_KEY = "quota-key-333"
REDIS = "gateway-lab_redis_1"
APISIX = ["gateway-lab_apisix-1_1", "gateway-lab_apisix-2_1", "gateway-lab_apisix-3_1"]
ETCD = ["gateway-lab_etcd-1_1", "gateway-lab_etcd-2_1", "gateway-lab_etcd-3_1"]


def sh(*args):
    return subprocess.run(args, capture_output=True, text=True, check=False)


def http(method, path, headers=None, base=GATEWAY, timeout=15):
    req = urllib.request.Request(base + path, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, {k.lower(): v for k, v in resp.headers.items()}, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, {k.lower(): v for k, v in exc.headers.items()}, exc.read()


def admin(i, method, path, body=None, timeout=10):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        ADMINS[i] + path, data=data, method=method,
        headers={"X-API-KEY": ADMIN_KEY, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


def rcli(*args):
    return sh("docker", "exec", REDIS, "redis-cli", "-n", "2", *args).stdout.strip()


def redis_del(pattern):
    for k in rcli("--scan", "--pattern", pattern).splitlines():
        k = k.strip()
        if k:
            rcli("del", k)


def ip_of(container):
    out = sh("docker", "inspect", "-f",
             "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", container).stdout
    return out.strip()


def wait_until(pred, timeout=15.0, interval=0.2):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(interval)
    return pred()


def ok(msg):
    print("PASS:", msg)


def fail(msg):
    print("FAIL:", msg)
    sys.exit(1)


class WSConn:
    def __init__(self, key):
        self.sock = socket.create_connection((GW_HOST, GW_PORT), timeout=6)
        ws_key = base64.b64encode(os.urandom(16)).decode()
        req = (
            "GET /ws HTTP/1.1\r\n"
            "Host: " + GW_HOST + ":" + str(GW_PORT) + "\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            "Sec-WebSocket-Key: " + ws_key + "\r\n"
            "Sec-WebSocket-Version: 13\r\n"
            "X-API-KEY: " + key + "\r\n\r\n"
        )
        self.sock.sendall(req.encode())
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            data += chunk
        head = data.split(b"\r\n\r\n")[0].decode(errors="replace")
        lines = head.split("\r\n")
        first = lines[0].split()
        self.status = int(first[1]) if len(first) >= 2 else 0
        self.headers = {}
        for ln in lines[1:]:
            if ":" in ln:
                k, v = ln.split(":", 1)
                self.headers[k.strip().lower()] = v.strip()

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def ha1_lb_spread():
    addrs = set()
    for _ in range(30):
        status, headers, _ = http("GET", "/ping")
        if status != 200:
            fail("HA-1: expected 200, got %s" % status)
        addrs.add(headers.get("x-apisix-addr"))
    addrs.discard(None)
    if len(addrs) < 2:
        fail("HA-1: LB did not spread requests across instances: %s" % addrs)
    ok("HA-1 LB spreads requests across %d APISIX instances (%s)" % (len(addrs), sorted(addrs)))


def ha2_instance_failover():
    target = APISIX[1]
    target_ip = ip_of(target)
    other_ips = {ip_of(APISIX[0]), ip_of(APISIX[2])}
    try:
        sh("docker", "stop", target)
        time.sleep(0.5)
        addrs = set()
        for _ in range(20):
            status, headers, _ = http("GET", "/ping")
            if status != 200:
                fail("HA-2: expected 200 without %s, got %s" % (target, status))
            addrs.add(headers.get("x-apisix-addr"))
        if addrs & {target_ip}:
            fail("HA-2: stopped instance %s still received traffic" % target_ip)
        if not (addrs & other_ips):
            fail("HA-2: traffic did not reach healthy instances: %s" % addrs)
        ok("HA-2 instance failover: stopped %s -> 20/20 requests 200 on remaining instances" % target)
    finally:
        sh("docker", "start", target)

    up = wait_until(lambda: admin(1, "GET", "/routes")[0] == 200, timeout=25)
    if not up:
        fail("HA-2: restarted %s admin did not come back" % target)
    # container IP may change on restart: reload LB so nginx re-resolves the upstream names
    sh("docker", "exec", "gateway-lab_lb_1", "nginx", "-s", "reload")
    new_ip = ip_of(target)
    time.sleep(1.0)
    seen = wait_until(
        lambda: http("GET", "/ping")[1].get("x-apisix-addr") == new_ip,
        timeout=25)
    if not seen:
        addrs = set()
        for _ in range(12):
            addrs.add(http("GET", "/ping")[1].get("x-apisix-addr"))
        if new_ip not in addrs:
            fail("HA-2: restarted instance %s (%s) not re-included: %s" % (target, new_ip, addrs))
    ok("HA-2 instance recovery: %s (%s) re-included after restart" % (target, new_ip))


def ha3_config_consistency():
    route = {
        "name": "ha-consistency-test",
        "uri": "/ha-consistency",
        "methods": ["GET"],
        "upstream_id": "echo-upstream",
    }
    status, body = admin(0, "PUT", "/routes/ha-consistency-test", route)
    if status not in (200, 201):
        fail("HA-3: PUT route failed: %s %s" % (status, body[:200]))
    for i in range(3):
        visible = wait_until(
            lambda i=i: admin(i, "GET", "/routes/ha-consistency-test")[0] == 200, timeout=5)
        if not visible:
            fail("HA-3: route not visible on apisix-%d admin" % (i + 1))
    status, _, body = http("GET", "/ha-consistency")
    if status != 200 or json.loads(body).get("path") != "/ha-consistency":
        fail("HA-3: data plane route failed: %s %s" % (status, body[:200]))
    status, _ = admin(1, "DELETE", "/routes/ha-consistency-test")
    if status not in (200, 204):
        fail("HA-3: DELETE route failed: %s" % status)
    for i in range(3):
        gone = wait_until(
            lambda i=i: admin(i, "GET", "/routes/ha-consistency-test")[0] == 404, timeout=5)
        if not gone:
            fail("HA-3: route delete not visible on apisix-%d admin" % (i + 1))
    ok("HA-3 config consistency: route written on instance 1 visible on all admins + LB; delete propagated")


def ha4_cross_instance_rate_limit():
    redis_del("limit_req*")
    time.sleep(1.3)
    results = []
    lock = threading.Lock()

    def one():
        status, headers, _ = http("GET", "/limited", {"X-API-KEY": DEMO_KEY})
        with lock:
            results.append((status, headers.get("x-apisix-addr")))

    threads = [threading.Thread(target=one) for _ in range(12)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    n200 = sum(1 for s, _ in results if s == 200)
    n429 = sum(1 for s, _ in results if s == 429)
    addrs = {a for _, a in results if a}
    if n200 < 1 or n429 < 6:
        fail("HA-4: expected global rate=2 across instances, got 200=%d 429=%d (%s)" %
             (n200, n429, results))
    if len(addrs) < 2:
        fail("HA-4: requests hit only one instance: %s" % addrs)
    ok("HA-4 cross-instance limit-req: 12 parallel via LB -> %dx200 + %dx429 across %d instances" %
       (n200, n429, len(addrs)))


def ha5_cross_instance_session_affinity():
    rid = "ha-sess-1"
    nodes = set()
    addrs = set()
    for seq in range(1, 10):
        status, headers, body = http(
            "POST", "/stream",
            {"X-API-KEY": DEMO_KEY, "Request-Id": rid, "Sequence-Id": str(seq)})
        if status != 200:
            fail("HA-5: chunk seq=%d expected 200, got %s" % (seq, status))
        nodes.add(json.loads(body)["node"])
        addrs.add(headers.get("x-apisix-addr"))
    if len(nodes) != 1:
        fail("HA-5: session affinity broken across instances, nodes=%s" % nodes)
    if len(addrs) < 2:
        fail("HA-5: chunks did not hit multiple gateway instances: %s" % addrs)
    ok("HA-5 cross-instance session affinity: 9 chunks hit %d instances, all on node %s" %
       (len(addrs), next(iter(nodes))))


def ha6_cross_instance_quota():
    redis_del("gw:quota:*")
    time.sleep(0.3)
    conns = []
    addrs = set()
    try:
        for i in range(10):
            c = WSConn(QUOTA_KEY)
            if c.status != 101:
                fail("HA-6: WS handshake %d expected 101, got %s" % (i + 1, c.status))
            conns.append(c)
            addrs.add(c.headers.get("x-apisix-addr"))
        extra = WSConn(QUOTA_KEY)
        if extra.status != 429:
            fail("HA-6: 11th WS handshake expected 429, got %s" % extra.status)
        extra.close()
        if len(addrs) < 2:
            fail("HA-6: WS handshakes hit only one instance: %s" % addrs)
        ok("HA-6 cross-instance gw-quota: 10 WS accepted across %d instances, 11th handshake 429" %
           len(addrs))
    finally:
        for c in conns:
            c.close()
    cleared = wait_until(lambda: int(rcli("zcard", "gw:quota:{quota-demo}:slot") or 0) == 0, timeout=6)
    if not cleared:
        fail("HA-6: slots not released after closing WS connections")
    ok("HA-6 slots released after closing connections")


def ha7_redis_outage():
    try:
        sh("docker", "pause", REDIS)
        time.sleep(1.0)
        status, _, _ = http("GET", "/echo", {"X-API-KEY": DEMO_KEY})
        if status != 200:
            fail("HA-7: demo-project request expected 200 during redis outage, got %s" % status)
        status, _, _ = http("GET", "/echo", {"X-API-KEY": QUOTA_KEY})
        if status != 200:
            fail("HA-7: quota-demo request expected 200 during redis outage (fail_open), got %s" % status)
        ok("HA-7 redis outage: requests still 200 (fail_open degradation)")
    finally:
        sh("docker", "unpause", REDIS)
    back = wait_until(lambda: "PONG" in sh(
        "docker", "exec", REDIS, "redis-cli", "ping").stdout, timeout=20)
    if not back:
        fail("HA-7: redis did not restart")
    time.sleep(0.5)
    status, _, _ = http("GET", "/echo", {"X-API-KEY": QUOTA_KEY})
    if status != 200:
        fail("HA-7: request after redis recovery expected 200, got %s" % status)
    ok("HA-7 redis recovered and serving")


def ha8_drain_with_lb():
    # find a session pinned to mock-b
    rid_b = None
    for i in range(40):
        rid = "ha-drain-%d" % i
        status, _, body = http("POST", "/stream",
                               {"X-API-KEY": DEMO_KEY, "Request-Id": rid, "Sequence-Id": "1"})
        if status == 200 and json.loads(body).get("node") == "mock-b":
            rid_b = rid
            break
    if not rid_b:
        fail("HA-8: could not find a session pinned to mock-b")
    payload = json.dumps({"draining_nodes": ["mock-upstream-b:8080"]}).encode()
    req = urllib.request.Request(
        ADMINS[0] + "/plugin_metadata/gw-session-affinity", data=payload, method="PUT",
        headers={"X-API-KEY": ADMIN_KEY, "Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=10).read()
    time.sleep(1.0)
    try:
        for i in range(9):
            status, _, body = http("POST", "/stream",
                                   {"X-API-KEY": DEMO_KEY, "Request-Id": "ha-new-%d" % i,
                                    "Sequence-Id": "1"})
            if status != 200 or json.loads(body).get("node") != "mock-a":
                fail("HA-8: new session should avoid draining mock-b: %s %s" % (status, body[:120]))
        status, _, body = http("POST", "/stream",
                               {"X-API-KEY": DEMO_KEY, "Request-Id": rid_b, "Sequence-Id": "2"})
        if status != 200 or json.loads(body).get("node") != "mock-b":
            fail("HA-8: existing session on draining node broken: %s %s" % (status, body[:120]))
        ok("HA-8 draining via LB: new sessions -> mock-a, existing session stays on mock-b")
    finally:
        payload = json.dumps({"draining_nodes": []}).encode()
        req = urllib.request.Request(
            ADMINS[0] + "/plugin_metadata/gw-session-affinity", data=payload, method="PUT",
            headers={"X-API-KEY": ADMIN_KEY, "Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=10).read()
        time.sleep(0.5)


def ha9_etcd_node_failure():
    target = ETCD[0]
    status, _, _ = http("GET", "/echo", {"X-API-KEY": DEMO_KEY})
    if status != 200:
        fail("HA-9: baseline request failed: %s" % status)
    try:
        sh("docker", "stop", target)
        time.sleep(1.5)
        # data plane unaffected (config loaded in memory)
        status, _, _ = http("GET", "/echo", {"X-API-KEY": DEMO_KEY})
        if status != 200:
            fail("HA-9: data plane request failed while %s down: %s" % (target, status))
        # admin write still works via remaining 2 etcd nodes
        route = {"name": "ha-etcd-test", "uri": "/ha-etcd", "methods": ["GET"],
                 "upstream_id": "echo-upstream"}
        # first admin write after a node failure may take one etcd timeout to fail over
        status, body = 0, b""
        deadline = time.time() + 20
        while time.time() < deadline:
            try:
                status, body = admin(0, "PUT", "/routes/ha-etcd-test", route)
            except Exception as exc:
                status, body = 0, str(exc).encode()
            if status in (200, 201):
                break
            time.sleep(1)
        if status not in (200, 201):
            fail("HA-9: admin PUT failed while %s down: %s %s" % (target, status, body[:200]))
        status, _, body = http("GET", "/ha-etcd")
        if status != 200 or json.loads(body).get("path") != "/ha-etcd":
            fail("HA-9: new route not working via LB: %s" % status)
        status, _ = admin(2, "GET", "/routes/ha-etcd-test")
        if status != 200:
            fail("HA-9: route not propagated to apisix-3 while etcd node down")
        admin(0, "DELETE", "/routes/ha-etcd-test")
        ok("HA-9 etcd node failure: stopped %s -> data plane 200, admin write/read/propagate OK (quorum 2/3)" %
           target)
    finally:
        sh("docker", "start", target)
    healthy = wait_until(lambda: sh(
        "docker", "exec", target, "etcdctl", "--endpoints=http://127.0.0.1:2379",
        "endpoint", "health").returncode == 0, timeout=30)
    if not healthy:
        fail("HA-9: etcd node %s did not recover" % target)
    ok("HA-9 etcd node %s recovered" % target)


def cleanup():
    sh("docker", "unpause", REDIS)
    for c in ETCD + APISIX:
        sh("docker", "start", c)
    for path in ("/routes/ha-consistency-test", "/routes/ha-etcd-test", "/routes/ha-ping"):
        admin(0, "DELETE", path)


def main():
    status, body = admin(0, "PUT", "/routes/ha-ping", {
        "uri": "/ping", "methods": ["GET"], "upstream_id": "echo-upstream"})
    if status not in (200, 201):
        fail("HA setup: could not create /ping route: %s %s" % (status, body[:200]))
    time.sleep(0.3)
    try:
        ha1_lb_spread()
        ha2_instance_failover()
        ha3_config_consistency()
        ha4_cross_instance_rate_limit()
        ha5_cross_instance_session_affinity()
        ha6_cross_instance_quota()
        ha7_redis_outage()
        ha8_drain_with_lb()
        ha9_etcd_node_failure()
    finally:
        cleanup()
    print("HA tests passed")


if __name__ == "__main__":
    main()
