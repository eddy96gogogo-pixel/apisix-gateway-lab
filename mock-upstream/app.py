"""Minimal echo upstream: HTTP echo (+ optional ?sleep= seconds) + simple WebSocket echo."""
import base64
import hashlib
import json
import os
import struct
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

NODE = os.environ.get("NODE_NAME", "mock")
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class EchoHandler(BaseHTTPRequestHandler):
    def _handle(self):
        if (self.headers.get("Upgrade") or "").lower() == "websocket":
            self._handle_ws()
            return

        parsed = urlparse(self.path)
        qs = parse_qs(parsed.query)
        try:
            sleep_s = min(float(qs.get("sleep", ["0"])[0]), 10.0)
        except ValueError:
            sleep_s = 0.0
        if sleep_s > 0:
            time.sleep(sleep_s)

        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        payload = {
            "node": NODE,
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body.decode("utf-8", "replace"),
        }
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = _handle

    def _recv_exact(self, sock, n):
        data = b""
        while len(data) < n:
            chunk = sock.recv(n - len(data))
            if not chunk:
                return None
            data += chunk
        return data

    def _send_ws_frame(self, sock, opcode, payload):
        out = bytearray([0x80 | opcode])
        n = len(payload)
        if n < 126:
            out.append(n)
        elif n < 65536:
            out.append(126)
            out.extend(struct.pack("!H", n))
        else:
            out.append(127)
            out.extend(struct.pack("!Q", n))
        out.extend(payload)
        sock.sendall(bytes(out))

    def _handle_ws(self):
        key = self.headers.get("Sec-WebSocket-Key", "")
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        resp = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            "Sec-WebSocket-Accept: " + accept + "\r\n\r\n"
        )
        self.connection.sendall(resp.encode())
        self.close_connection = True
        sock = self.connection
        sock.settimeout(None)
        try:
            while True:
                hdr = self._recv_exact(sock, 2)
                if not hdr:
                    break
                b1, b2 = hdr[0], hdr[1]
                opcode = b1 & 0x0F
                masked = (b2 & 0x80) != 0
                length = b2 & 0x7F
                if length == 126:
                    ext = self._recv_exact(sock, 2)
                    if not ext:
                        break
                    length = struct.unpack("!H", ext)[0]
                elif length == 127:
                    ext = self._recv_exact(sock, 8)
                    if not ext:
                        break
                    length = struct.unpack("!Q", ext)[0]
                mask = self._recv_exact(sock, 4) if masked else None
                payload = self._recv_exact(sock, length) if length else b""
                if payload is None:
                    break
                if masked and mask:
                    payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
                if opcode == 0x8:
                    try:
                        self._send_ws_frame(sock, 0x8, b"")
                    except OSError:
                        pass
                    break
                if opcode == 0x9:
                    self._send_ws_frame(sock, 0xA, payload)
                    continue
                if opcode in (0x1, 0x2):
                    out = payload[:100]
                    if opcode == 0x1:
                        out = (out.decode("utf-8", "replace") + "|" + NODE).encode("utf-8")
                    self._send_ws_frame(sock, opcode, out)
        except OSError:
            pass
        finally:
            try:
                sock.close()
            except OSError:
                pass

    def log_message(self, *args):
        pass


class EchoServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8080"))
    EchoServer(("0.0.0.0", port), EchoHandler).serve_forever()
