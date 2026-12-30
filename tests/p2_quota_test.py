#!/usr/bin/env python3
"""P2 test: gw-quota unified tenant quota across HTTP / streaming HTTP / WebSocket."""
import base64
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

GATEWAY = os.environ.get("GATEWAY_URL", "http://127.0.0.1:9080")
GW_HOST = GATEWAY.replace("http://", "").split(":")[0]
GW_PORT = int(GATEWAY.rsplit(":", 1)[1].split("/")[0])
QUOTA_KEY = os.environ.get("QUOTA_KEY", "quota-key-333")
REDIS_CONTAINER = os.environ.get("REDIS_CONTAINER", "gateway-lab_redis_1")
REDIS_DB = os.environ.get("REDIS_DB", "2")


def fail(msg):
    print("FAIL:", msg)
    sys.exit(1)


def ok(msg):
    print("PASS:", msg)


def rcli(*args):
    out = subprocess.check_output(
        ["docker", "exec", REDIS_CONTAINER, "redis-cli", "-n", REDIS_DB, *args],
        text=True, stderr=subprocess.DEVNULL)
    return out.strip()


def clean_quota():
    out = rcli("--scan", "--pattern", "gw:quota:*")
    for k in out.splitlines():
        k = k.strip()
        if k:
            rcli("del", k)


def now_ms():
    return str(int(time.time() * 1000))


def slot_count():
    # leases are logical: only members whose score (expiry timestamp) >= now are active
    try:
        return int(rcli("ZCOUNT", "gw:quota:{quota-demo}:slot", now_ms(), "+inf"))
    except ValueError:
        return -1


def slot_members():
    out = rcli("ZRANGEBYSCORE", "gw:quota:{quota-demo}:slot", now_ms(), "+inf")
    return [x for x in out.splitlines() if x]


def http_get(path, timeout=12):
    req = urllib.request.Request(GATEWAY + path, headers={"X-API-KEY": QUOTA_KEY})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status
    except urllib.error.HTTPError as exc:
        return exc.code


def post_stream(rid, seq):
    req = urllib.request.Request(
        GATEWAY + "/stream", method="POST",
        headers={"X-API-KEY": QUOTA_KEY, "Request-Id": rid, "Sequence-Id": str(seq)})
    try:
        with urllib.request.urlopen(req, timeout=12) as resp:
            return resp.status
    except urllib.error.HTTPError as exc:
        return exc.code


class WSConn:
    def __init__(self):
        self.sock = socket.create_connection((GW_HOST, GW_PORT), timeout=6)
        ws_key = base64.b64encode(os.urandom(16)).decode()
        req = (
            "GET /ws HTTP/1.1\r\n"
            "Host: " + GW_HOST + ":" + str(GW_PORT) + "\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            "Sec-WebSocket-Key: " + ws_key + "\r\n"
            "Sec-WebSocket-Version: 13\r\n"
            "X-API-KEY: " + QUOTA_KEY + "\r\n\r\n"
        )
        self.sock.sendall(req.encode())
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            data += chunk
        head = data.split(b"\r\n\r\n")[0].decode(errors="replace")
        first = head.split("\r\n")[0].split()
        self.status = int(first[1]) if len(first) >= 2 else 0
        self.buffered = b""

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def wait_until(pred, timeout=3.0, interval=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(interval)
    return pred()


def main():
    clean_quota()
    time.sleep(0.2)

    # 1) normal HTTP concurrency: 10 slow concurrent allowed, 11th -> 429
    results = [None] * 10

    def slow(idx):
        results[idx] = http_get("/echo?sleep=1.5")

    threads = [threading.Thread(target=slow, args=(i,)) for i in range(10)]
    for t in threads:
        t.start()
    if not wait_until(lambda: slot_count() == 10, timeout=2.0):
        fail("expected 10 slots occupied by 10 slow HTTP requests, got %s" % slot_count())
    code11 = http_get("/echo")
    if code11 != 429:
        fail("11th concurrent HTTP expected 429, got %s" % code11)
    for t in threads:
        t.join()
    if any(code != 200 for code in results):
        fail("slow HTTP results unexpected: %s" % results)
    if not wait_until(lambda: slot_count() == 0, timeout=2.5):
        fail("slots should be released after HTTP finished, got %s" % slot_count())
    ok("normal HTTP: 10 concurrent allowed, 11th -> 429, slots released after completion")

    # 2) streaming HTTP: same Request-Id 5 chunks -> 1 slot
    rid = "q-stream-1"
    for seq in range(1, 6):
        code = post_stream(rid, seq)
        if code != 200:
            fail("stream chunk %s expected 200, got %s" % (seq, code))
    members = slot_members()
    if slot_count() != 1 or ("sess:" + rid) not in members:
        fail("expected 1 slot sess:%s, got slots=%s members=%s" % (rid, slot_count(), members))
    ok("streaming HTTP: 5 chunks with same Request-Id occupy 1 slot")

    # 3) idle TTL expiry of streaming session (session_idle_ttl_ms=4000)
    if not wait_until(lambda: slot_count() == 0, timeout=8.0):
        fail("streaming session slot should expire by idle TTL, got %s" % slot_count())
    ok("streaming session slot expired after idle TTL")

    # 4) WebSocket: 10 connections allowed, 11th -> 429, close one frees slot
    clean_quota()
    time.sleep(0.2)
    conns = []
    for i in range(10):
        c = WSConn()
        if c.status != 101:
            fail("WS connection %d expected 101, got %s" % (i + 1, c.status))
        conns.append(c)
    if slot_count() != 10:
        fail("expected 10 slots for 10 WS connections, got %s" % slot_count())
    extra = WSConn()
    if extra.status != 429:
        fail("11th WS handshake expected 429, got %s" % extra.status)
    extra.close()
    ok("WS: 10 concurrent connections allowed, 11th handshake -> 429")
    conns[0].close()
    if not wait_until(lambda: slot_count() <= 9, timeout=3.0):
        fail("expected a WS slot released after close, got %s" % slot_count())
    new_conn = WSConn()
    if new_conn.status != 101:
        fail("new WS after close expected 101, got %s" % new_conn.status)
    conns.append(new_conn)
    ok("WS: closing one connection frees a slot; new connection allowed")
    for c in conns:
        c.close()
    if not wait_until(lambda: slot_count() == 0, timeout=3.5):
        fail("WS cleanup expected 0 slots, got %s" % slot_count())

    # 5) shared pool: 7 WS + 3 in-flight HTTP = 10; extra HTTP/streaming -> 429
    clean_quota()
    time.sleep(0.2)
    ws = []
    for _ in range(7):
        c = WSConn()
        if c.status != 101:
            fail("shared test WS expected 101, got %s" % c.status)
        ws.append(c)
    if slot_count() != 7:
        fail("expected 7 slots with 7 WS, got %s" % slot_count())
    slow_res = [None] * 3

    def slow2(idx):
        slow_res[idx] = http_get("/echo?sleep=1.5")

    ths = [threading.Thread(target=slow2, args=(i,)) for i in range(3)]
    for t in ths:
        t.start()
    if not wait_until(lambda: slot_count() == 10, timeout=2.0):
        fail("expected 7 WS + 3 HTTP = 10 slots, got %s" % slot_count())
    code_http = http_get("/echo")
    if code_http != 429:
        fail("extra HTTP while shared pool full expected 429, got %s" % code_http)
    code_stream = post_stream("q-stream-full", 1)
    if code_stream != 429:
        fail("new streaming session while shared pool full expected 429, got %s" % code_stream)
    ok("shared pool: 7 WS + 3 in-flight HTTP = 10; extra HTTP and new streaming session -> 429")
    for t in ths:
        t.join()
    if any(c != 200 for c in slow_res):
        fail("slow HTTP results unexpected: %s" % slow_res)
    if not wait_until(lambda: slot_count() == 7, timeout=2.5):
        fail("expected HTTP slots released, got %s" % slot_count())
    c1 = post_stream("q-stream-full", 1)
    c2 = post_stream("q-stream-full", 2)
    if (c1, c2) != (200, 200):
        fail("streaming after release expected (200,200), got %s" % ((c1, c2),))
    if not wait_until(lambda: slot_count() == 8, timeout=1.5):
        fail("expected 7 WS + 1 streaming session = 8 slots, got %s" % slot_count())
    ok("shared pool: after HTTP released streaming session takes 1 slot (7 WS + 1 session = 8)")
    for c in ws:
        c.close()
    if not wait_until(lambda: slot_count() == 1, timeout=3.5):
        fail("expected 7 WS slots released, got %s" % slot_count())
    ok("WS closed: 7 slots released, 1 streaming session remains")
    if not wait_until(lambda: slot_count() == 0, timeout=8.0):
        fail("streaming slot should expire by idle TTL, got %s" % slot_count())
    ok("streaming session slot expired by idle TTL")

    # 6) Sequence-Id=-1 (non-stream) handled as normal HTTP (released immediately)
    clean_quota()
    time.sleep(0.2)
    code = post_stream("q-skip-1", -1)
    if code != 200:
        fail("Sequence-Id=-1 expected 200, got %s" % code)
    if not wait_until(lambda: slot_count() == 0, timeout=1.5):
        fail("seq=-1 should release slot after response, got %s" % slot_count())
    ok("Sequence-Id=-1 handled as normal HTTP (slot released after response)")

    # 7) redis outage -> degrade fail_open allows request; recovers after redis restart
    subprocess.run(["docker", "pause", REDIS_CONTAINER], capture_output=True, check=False)
    time.sleep(1.0)
    code = http_get("/echo")
    if code != 200:
        fail("fail_open expected 200 during redis outage, got %s" % code)
    subprocess.run(["docker", "unpause", REDIS_CONTAINER], capture_output=True, check=False)
    recovered = False
    for _ in range(30):
        try:
            if rcli("ping") == "PONG":
                recovered = True
                break
        except subprocess.CalledProcessError:
            pass
        time.sleep(1)
    if not recovered:
        fail("redis did not recover")
    code = http_get("/echo")
    if code != 200:
        fail("request after redis recovery expected 200, got %s" % code)
    ok("redis outage: degrade fail_open allowed requests; recovered after restart")

    print("gw-quota tests passed")


if __name__ == "__main__":
    main()
