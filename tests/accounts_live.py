#!/usr/bin/env python3
"""End to end on a running accounts app (examples/accounts): credentials, the request
context, raw bodies and the live channel. Standard library only (no WebSocket package).

usage: accounts_live.py http://127.0.0.1:18077
"""
import base64, json, os, socket, sys, urllib.request

BASE = sys.argv[1]
HOST, PORT = BASE.split("//")[1].split(":")[0], int(BASE.rsplit(":", 1)[1])
NOPROXY = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def call(method, path, body=None, token=None, raw=None, headers=None):
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
    req = urllib.request.Request(BASE + path, method=method, data=data)
    req.add_header("Content-Type", "application/octet-stream" if raw is not None else "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with NOPROXY.open(req) as r:
            return r.status, json.loads(r.read() or b"null"), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null"), dict(e.headers)


def ws_open(path):
    s = socket.create_connection((HOST, PORT), timeout=5)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET {path} HTTP/1.1\r\nHost: {HOST}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = s.recv(1)
        if not chunk:
            break
        head += chunk
    return s, int(head.split(b" ", 2)[1])


def recv_exact(s, n):
    out = b""
    while len(out) < n:
        chunk = s.recv(n - len(out))
        if not chunk:
            raise EOFError("socket closed")
        out += chunk
    return out


def ws_read(s):
    while True:
        b0, b1 = recv_exact(s, 2)
        n = b1 & 0x7F
        if n == 126:
            n = int.from_bytes(recv_exact(s, 2), "big")
        elif n == 127:
            n = int.from_bytes(recv_exact(s, 8), "big")
        data = recv_exact(s, n)
        if b0 & 0x0F == 1:
            return json.loads(data)
        if b0 & 0x0F == 8:
            return ("closed", int.from_bytes(data[:2], "big"))


def check(ok, what):
    if not ok:
        print("accounts_live: FAILED:", what)
        sys.exit(1)
    print("ok ", what)


status, _, h = call("OPTIONS", "/v1/members", headers={"Origin": "https://game.example", "Access-Control-Request-Method": "POST"})
check(status == 204 and h.get("Access-Control-Allow-Origin") == "https://game.example", "CORS preflight")

status, joined, _ = call("POST", "/v1/members", {"id": "ana", "name": "Ana"})
token = joined.get("token", "")
check(status == 200 and len(token) == 64, "Ana joins and gets a 64-hex token")
check(call("POST", "/v1/members", {"id": "ana", "name": "Ana 2"})[0] == 409, "the id is taken")

sock, status = ws_open("/v1/live?token=" + token)
check(status == 101, "Ana's socket opens with her token")
check(ws_read(sock) == {"type": "hello", "online": 1}, "hello")
check(ws_read(sock) == {"type": "online", "online": 1}, "online count")
_, refused = ws_open("/v1/live")
check(refused == 401, "a socket without a token is refused")

status, me, _ = call("GET", "/v1/me", token=token, headers={"CF-IPCountry": "RO", "X-Forwarded-For": "203.0.113.9"})
check(status == 200 and me == {"id": "ana", "name": "Ana", "ip": "203.0.113.9", "country": "RO"}, f"me through the token, with address and country: {me}")
status, err, _ = call("GET", "/v1/me")
check(status == 401 and "error" in err, "401 without a token")

# Traces hold inputs and records: one made with a token is its caller's only.
def trace_of(headers):
    return "/_agent/trace/" + next(v for k, v in headers.items() if k.lower() == "x-trace-id")


_, eve, h = call("POST", "/v1/members", {"id": "eve", "name": "Eve"})
join = trace_of(h)
for path in (join, join + "/replay"):
    seen = [call("GET", path, token=t)[0] for t in (eve["token"], token, None)]
    check(seen == [200, 404, 404], f"the trace of Eve's join is hers: {seen}")
    check(eve["token"] not in json.dumps(call("GET", path, token=eve["token"])[1]), "and does not hold her token")
check(ws_read(sock) == {"type": "joined", "id": "eve"}, "Ana hears Eve join")
_, _, h = call("GET", "/v1/me", token=token)
mine = trace_of(h)
for path in (mine, mine + "/replay"):
    seen = [call("GET", path, token=t)[0] for t in (token, eve["token"], None)]
    check(seen == [200, 404, 404], f"Ana's trace is shown to her only: {seen}")

check(call("POST", "/v1/ping", {}, token=token)[0] == 200, "ping")
check(ws_read(sock) == {"type": "pong"}, "Ana hears her pong")
call("POST", "/v1/members", {"id": "bo", "name": "Bo"})
check(ws_read(sock) == {"type": "joined", "id": "bo"}, "Ana hears Bo join")

photo = bytes([0x89]) + b"PNG\r\n\x1a\n" + os.urandom(64)
status, out, _ = call("PUT", "/v1/me/photo", raw=photo, token=token)
check(status == 200 and out["bytes"] == 72, f"a binary photograph as the raw body: {out}")
check(call("PUT", "/v1/me/photo", raw=b"x" * 70000, token=token)[0] == 413, "413 past the route's limit")

check(call("DELETE", "/v1/me", token=token)[0] == 204, "Ana leaves (204: no output)")
check(call("GET", "/v1/me", token=token)[0] == 401, "her token no longer works")
check(ws_read(sock) == ("closed", 1008), "her socket closes")
print("accounts_live: all passed")
