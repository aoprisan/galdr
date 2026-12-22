#!/usr/bin/env python3
"""Operates examples/invoicing as docs/deployment.md says: health, metrics, callers behind a
proxy, a backup under writes, a kill, a restore. Standard library only.

usage: operate_check.py INVOICING_BINARY PORT
"""
import json, os, shutil, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

BIN, PORT = os.path.abspath(sys.argv[1]), sys.argv[2]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def check(ok, what, got=None):
    if not ok:
        sys.exit(f"operate-check: {what}: {got}")


def req(path, body=None, host="127.0.0.1", **headers):
    r = urllib.request.Request(f"http://{host}:{PORT}{path}", data=None if body is None else json.dumps(body).encode())
    for k, v in headers.items():
        r.add_header(k.replace("_", "-"), v)
    try:
        x = opener.open(r, timeout=10)
    except urllib.error.HTTPError as e:
        x = e
    return x.status, x.read().decode()


def add(n):
    status, text = req("/op/customer.create", {"name": f"C{n}", "vat_code": f"RO{n}", "currency": "EUR"}, Idempotency_Key=f"c{n}")
    return status, text


def run(transport, tmp):
    db = f"{tmp}/app.sqlite"
    env = dict(os.environ, PORT=PORT, GALDR_DB=db, GALDR_TRANSPORT=transport, GALDR_ADDRESS="0.0.0.0", GALDR_METRICS_TOKEN="s3cret",
               GALDR_PUBLIC_URL="https://app.example.com", GALDR_COST_BUDGET="10", GALDR_CALLER="proxy")

    def start():
        p = subprocess.Popen([BIN], env=env, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                if req("/_agent/health")[0] == 200:
                    return p
            except OSError:
                time.sleep(0.05)
        p.kill()
        sys.exit("operate-check: the server did not start")

    for name, bad in [("GALDR_CALLER", "me"), ("GALDR_METRICS_TOKEN", "")]:
        r = subprocess.run([BIN], env={**env, name: bad}, capture_output=True, text=True, timeout=20)
        check(r.returncode == 2 and name in r.stderr, f"{name}={bad!r} was accepted", r)

    p = start()
    try:
        # 127.0.0.2 only answers when the server listens on every address.
        check(req("/_agent/health", host="127.0.0.2") == (200, '{"status":"ok"}'), "GALDR_ADDRESS")
        check("https://app.example.com" in req("/.well-known/agent-card.json")[1], "GALDR_PUBLIC_URL")
        check(req("/metrics")[0] == 401 and req("/metrics", Authorization="Bearer no")[0] == 401, "metrics without the token")

        # invoice.export costs 10, the whole budget: one per client, not one per proxy.
        export = lambda ip: req("/op/invoice.export", {"invoice_id": "inv_x"}, X_Forwarded_For=ip)[1]
        codes = [json.loads(export(ip))["error"]["code"] for ip in ("192.0.2.1", "192.0.2.1", "192.0.2.2")]
        check(codes == ["invoice_not_found", "budget_exceeded", "invoice_not_found"], "GALDR_CALLER=proxy", codes)

        done, stop = [], threading.Event()

        def write():
            while not stop.is_set():
                done.append(add(len(done))[0])

        t = threading.Thread(target=write)
        t.start()
        time.sleep(0.3)
        src, dst = sqlite3.connect(db), sqlite3.connect(f"{tmp}/backup.sqlite")
        src.backup(dst)
        src.close(), dst.close()
        time.sleep(0.2)
        stop.set()
        t.join()
        check(set(done) == {200}, "writes during a backup", done)
        page = req("/metrics", Authorization="Bearer s3cret")[1]
        check(f'bifrost_calls_total{{op="customer.create",mode="live",status="2xx"}} {len(done)}\n' in page, "metrics", page)
    finally:
        p.kill()
        p.wait()

    p = start()
    try:
        check(add(0)[0] == 200 and add(len(done) - 1)[0] == 200, "retries after a kill")
        rows = lambda: sqlite3.connect(db).execute("SELECT count(*) FROM records WHERE tbl = 'customer'").fetchone()[0]
        check(rows() == len(done), "customers after a kill", (rows(), len(done)))
    finally:
        p.terminate()
        check(p.wait(20) == 0, "exit status")

    for end in ("", "-wal", "-shm"):
        if os.path.exists(db + end):
            os.remove(db + end)
    shutil.copy(f"{tmp}/backup.sqlite", db)
    p = start()
    try:
        kept = rows()
        check(0 < kept <= len(done), "customers in the backup", (kept, len(done)))
        check(add(0)[0] == 200 and rows() == kept, "a retry after the restore wrote again")
        check(add(len(done))[0] == 200 and rows() == kept + 1, "a new call after the restore")
    finally:
        p.terminate()
        check(p.wait(20) == 0, "exit status")
    print(f"operate-check: {transport}: address, health, metrics, callers, backup under {len(done)} writes, kill, restore ok")


for transport in ("httpz", "std_io"):
    with tempfile.TemporaryDirectory() as tmp:
        run(transport, tmp)
