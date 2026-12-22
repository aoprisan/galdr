#!/usr/bin/env python3
"""Runs Roc ops on several threads at once on examples/invoicing: readers ask for records
whose contents are known while others write, and every answer must be right. An op that only
reads runs beside the others (docs/DECISIONS.md, 2026-12-22). Standard library only.

usage: readers_check.py INVOICING_BINARY PORT TRANSPORT [SECONDS]
"""
import http.client, json, os, random, subprocess, sys, tempfile, threading, time

BIN, PORT, TRANSPORT = os.path.abspath(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
SECONDS = float(sys.argv[4]) if len(sys.argv) > 4 else 5
bad, counts = [], [0, 0]


class Client:
    def __init__(self):
        self.c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=20)

    def call(self, op, body, key=None):
        self.c.request("POST", f"/op/{op}", json.dumps(body), {"Idempotency-Key": key} if key else {})
        res = self.c.getresponse()
        return res.status, json.loads(res.read())


def make(client, name):
    # Long names and texts, so Roc allocates and counts references to them.
    text = f"work done for {name}, " * 8
    cus = client.call("customer.create", {"name": f"{name} " + "x" * 60, "currency": "EUR"}, f"c{name}")[1]["data"]["customer_id"]
    lines = [{"description": f"{text}{i}", "amount_cents": 100 + i} for i in range(12)]
    status, inv = client.call("invoice.create", {"customer_id": cus, "lines": lines}, f"i{name}")
    assert status == 200, inv
    return cus, inv["data"]["invoice_id"], sum(l["amount_cents"] for l in lines)


def checked(f, *args):
    try:
        f(*args)
    except Exception as e:
        bad.append(repr(e))


def reader(seed, known, stop):
    rnd, client = random.Random(seed), Client()
    while time.time() < stop and not bad:
        cus, inv, total = rnd.choice(known)
        status, res = client.call("invoice.get", {"invoice_id": inv})
        if status != 200 or res["data"]["customer_id"] != cus or res["data"]["total_cents"] != total:
            bad.append(res)
        status, res = client.call("invoice.list", {"customer_id": cus})
        if status != 200 or [i["invoice_id"] for i in res["data"]["items"]] != [inv]:
            bad.append(res)
        counts[0] += 2


def writer(known, stop):
    client, n = Client(), 0
    while time.time() < stop and not bad:
        known.append(make(client, f"w{n}"))  # its readers must see it at once
        n += 1
        counts[1] += 2


with tempfile.TemporaryDirectory() as tmp:
    log = open(os.path.join(tmp, "log"), "w+")
    env = os.environ | {"PORT": str(PORT), "GALDR_DB": os.path.join(tmp, "app.sqlite"), "GALDR_TRANSPORT": TRANSPORT, "GALDR_DURABLE_WRITES": "off"}
    server = subprocess.Popen([BIN], env=env, stderr=log)
    try:
        for _ in range(200):
            try:
                client = Client()
                client.call("customer.search", {"query": "x"})
                break
            except OSError:
                time.sleep(0.05)
        known = [make(client, f"k{i}") for i in range(20)]
        stop = time.time() + SECONDS
        threads = [threading.Thread(target=checked, args=(reader, i, known, stop)) for i in range(12)] + [threading.Thread(target=checked, args=(writer, known, stop))]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        assert server.poll() is None, f"the server died: {server.returncode}"
        assert not bad, bad[0]
        assert counts[0] > 100 and counts[1] > 10, counts
    except BaseException:
        log.seek(0)
        print(log.read()[-2000:], file=sys.stderr)
        raise
    finally:
        server.kill()
        server.wait()
print(f"readers-check ({TRANSPORT}): {counts[0]} reads beside {counts[1]} writes, all right")
