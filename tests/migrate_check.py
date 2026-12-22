#!/usr/bin/env python3
"""Starts examples/refunds on a database whose invoices are in its first shape
(docs/migrations.md). Standard library only.

usage: migrate_check.py REFUNDS_BINARY PORT
"""
import json, os, sqlite3, subprocess, sys, tempfile, time, urllib.error, urllib.request

BIN, PORT = os.path.abspath(sys.argv[1]), sys.argv[2]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def check(ok, what, got=None):
    if not ok:
        sys.exit(f"migrate-check: {what}: {got}")


with tempfile.TemporaryDirectory() as tmp:
    db = f"{tmp}/app.sqlite"
    env = dict(os.environ, PORT=PORT, GALDR_DB=db)

    def app(*args):
        return subprocess.run([BIN, *args], env=env, capture_output=True, text=True, timeout=20)

    def sql(text, *args):
        con = sqlite3.connect(db)
        with con:
            rows = con.execute(text, args).fetchall()
        con.close()
        return rows

    def old(ident, **row):
        sql("INSERT OR REPLACE INTO records (tbl, id, version, body) VALUES ('invoice', ?, 1, ?)", ident, json.dumps({"invoice_id": ident, "customer_id": "cus_1", **row}))

    app("jobs")  # creates the database
    old("inv_a", total_euros=25, status="issued")
    old("inv_b", total_euros=1, status="void")
    old("inv_c", status="issued")
    before = sql("SELECT * FROM records")

    r = app("approvals", "approve", "ap_1")
    check(r.returncode == 1 and "lacks migrations" in r.stderr, "approved before the migration", r)
    for args in [("migrate",), ()]:
        r = app(*args)
        check(r.returncode == 1 and '"inv_c"' in r.stderr and "total_euros" in r.stderr, f"a row that does not fit, {args}", r)
        check(sql("SELECT * FROM records") == before, "a failed migration changed rows")

    old("inv_c", total_euros=3, status="refunded")
    before = sql("SELECT * FROM records")
    r = app("migrate", "--dry-run")
    want = {"migration": "invoice-cents", "table": "invoice", "read": 3, "changed": 2, "deleted": 1, "dry_run": True}
    check(r.returncode == 0 and json.loads(r.stdout) == want, "dry run", r)
    check(sql("SELECT * FROM records") == before, "the dry run changed rows")

    server = subprocess.Popen([BIN], env=env, stderr=subprocess.DEVNULL)
    try:

        def get(ident):
            req = urllib.request.Request(f"http://127.0.0.1:{PORT}/op/invoice.get", data=json.dumps({"invoice_id": ident}).encode())
            for _ in range(100):
                try:
                    return json.loads(opener.open(req, timeout=5).read())
                except urllib.error.HTTPError as e:
                    return json.loads(e.read())
                except OSError:
                    time.sleep(0.05)
            sys.exit("migrate-check: the server did not start")

        a, b, c = get("inv_a"), get("inv_b"), get("inv_c")
        check(a["ok"] and a["data"]["total_cents"] == 2500, "a migrated invoice", a)
        row = json.loads(sql("SELECT body FROM records WHERE id = 'inv_a'")[0][0])
        check(row == {"invoice_id": "inv_a", "customer_id": "cus_1", "currency": "EUR", "total_cents": 2500, "status": "issued"}, "the stored row", row)
        check(b["error"]["code"] == "invoice_not_found", "a deleted invoice", b)
        check(c["data"]["total_cents"] == 300 and c["data"]["status"] == "refunded", "a migrated invoice", c)
    finally:
        server.terminate()
        check(server.wait(10) == 0, "exit status")
    r = app("migrate")
    check(r.returncode == 0 and r.stdout == "", "migrated twice", r)
    sql("INSERT INTO migrations (name, applied_ns) VALUES ('from-the-future', 0)")
    r = app()
    check(r.returncode == 1 and "from-the-future" in r.stderr, "an older version started", r)
print("migrate-check: a row that does not fit, dry run, start, once only, older version refused ok")
