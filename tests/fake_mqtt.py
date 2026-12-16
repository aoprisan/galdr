#!/usr/bin/env python3
"""A fake MQTT 3.1.1 broker for `just quotes-check`: QoS 0 only, one process.

Accepts connections (CONNACK), subscriptions (SUBACK, filters with a trailing `#` or
exact), pings (PINGRESP), and forwards each PUBLISH to every connection subscribed to a
matching filter. Counts publishes by topic and writes the counts as JSON to the file
given as the second argument on SIGTERM. Standard library only.

usage: fake_mqtt.py PORT COUNTS_FILE
"""
import json, signal, socket, sys, threading

PORT = int(sys.argv[1])
OUT = sys.argv[2]
subs = {}  # conn -> [filter]
counts = {}
lock = threading.Lock()


def matches(flt, topic):
    if flt.endswith("#"):
        return topic.startswith(flt[:-1])
    return flt == topic


def read_exact(c, n):
    out = b""
    while len(out) < n:
        chunk = c.recv(n - len(out))
        if not chunk:
            raise ConnectionError("closed")
        out += chunk
    return out


def read_packet(c):
    head = read_exact(c, 1)[0]
    n, mult = 0, 1
    while True:
        b = read_exact(c, 1)[0]
        n += (b & 0x7F) * mult
        if not b & 0x80:
            break
        mult *= 128
    return head, read_exact(c, n)


def remaining(n):
    out = b""
    while True:
        b = n % 128
        n //= 128
        out += bytes([b | (0x80 if n else 0)])
        if not n:
            return out


def publish_packet(topic, payload):
    t = topic.encode()
    body = len(t).to_bytes(2, "big") + t + payload
    return bytes([0x30]) + remaining(len(body)) + body


def serve(c):
    try:
        while True:
            head, body = read_packet(c)
            kind = head >> 4
            if kind == 1:  # CONNECT
                c.sendall(bytes([0x20, 2, 0, 0]))
            elif kind == 8:  # SUBSCRIBE
                pid, i, filters = body[:2], 2, []
                while i < len(body):
                    n = int.from_bytes(body[i:i + 2], "big")
                    filters.append(body[i + 2:i + 2 + n].decode())
                    i += 2 + n + 1
                with lock:
                    subs.setdefault(c, []).extend(filters)
                c.sendall(bytes([0x90, 2 + len(filters)]) + pid + bytes(len(filters)))
            elif kind == 3:  # PUBLISH
                n = int.from_bytes(body[:2], "big")
                topic = body[2:2 + n].decode()
                payload = body[2 + n:]
                with lock:
                    counts[topic] = counts.get(topic, 0) + 1
                    targets = [s for s, fl in subs.items() if any(matches(f, topic) for f in fl)]
                for s in targets:
                    try:
                        s.sendall(publish_packet(topic, payload))
                    except OSError:
                        pass
            elif kind == 12:  # PINGREQ
                c.sendall(bytes([0xD0, 0]))
            elif kind == 14:  # DISCONNECT
                break
    except (ConnectionError, OSError):
        pass
    finally:
        with lock:
            subs.pop(c, None)
        c.close()


def stop(*_):
    with lock, open(OUT, "w") as f:
        json.dump(counts, f)
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)
srv = socket.create_server(("127.0.0.1", PORT), reuse_port=False)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
while True:
    conn, _ = srv.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
