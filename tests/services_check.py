#!/usr/bin/env python3
"""Runs examples/checkout against fake payment and mail services (docs/services.md):
what is sent, refusals, outages and retries, timeouts, redirects, plans, the approval
gate, traces, replay, and that secrets stay in the host. Standard library only.

usage: services_check.py CHECKOUT_BINARY PORT TRANSPORT
"""
import base64, email, http.client, http.server, json, os, re, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

BIN, PORT, TRANSPORT = os.path.abspath(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
PAY_KEY, MAIL_KEY, LABELS_KEY = "sk_secret_payments", "secret-mail-token", "secret-labels&key"
seen, script, acted = [], [], {}


class Fake(http.server.BaseHTTPRequestHandler):
    """Answers from `script` if it holds something, else acts once per idempotency key."""

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode("latin-1")
        seen.append({"path": self.path, "headers": dict(self.headers), "body": body})
        step = script.pop(0) if script else None
        if step == "hang":
            time.sleep(4)
            return
        if step == "slow":
            time.sleep(1)
            step = None
        if step == "drop":
            self.close_connection = True
            return
        if step:
            status, headers, text = step
        else:
            ident = acted.setdefault(self.headers["Idempotency-Key"], f"id_{len(acted) + 1}")
            status, headers, text = 200, {}, json.dumps({"id" if "charges" in self.path else "MessageID": ident, "extra": [1, {"a": None}]})
        data = text.encode()
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


fake = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake)
fake.daemon_threads = True
threading.Thread(target=fake.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{fake.server_port}"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
n = 0


def request(path, key=None, body=None):
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", method="GET" if body is None else "POST")
    if key:
        req.add_header("Idempotency-Key", key)
    try:
        res = opener.open(req, None if body is None else json.dumps(body).encode(), timeout=20)
    except urllib.error.HTTPError as e:
        res = e
    return res.status, res.read().decode()


def call(op, key, body):
    status, text = request(f"/op/{op}", key, body)
    return status, json.loads(text)


def cut_off(op, key, body):
    """A call whose server is killed before it answers."""
    try:
        call(op, key, body)
    except (OSError, http.client.HTTPException):
        pass


def check(ok, what, got=None):
    if not ok:
        sys.exit(f"services-check ({TRANSPORT}): {what}: {got}\n{open(log).read()}")


def order(customer="cus_1"):
    global n
    n += 1
    seen.clear()
    return call("order.create", f"o{n}", {"customer": customer, "email": "a@example.com", "total_cents": 2500})[1]["data"]["order_id"]


def status_of(o):
    return call("order.get", None, {"order_id": o})[1]["data"]["status"]


with tempfile.TemporaryDirectory() as tmp:
    log = f"{tmp}/log"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("GALDR_", "PAYMENTS_", "MAIL_", "LABELS_"))}
    env |= {"PORT": str(PORT), "GALDR_DB": f"{tmp}/app.sqlite", "GALDR_TRANSPORT": TRANSPORT}
    open(log, "w").close()
    open(f"{tmp}/ranges.csv", "w").write("10.0.0.0,10.255.255.255,DE\n127.0.0.0,127.255.255.255,RO\n")

    # Without its secrets the app refuses to serve, and names them.
    bare = subprocess.run([BIN], env=env, capture_output=True, text=True, timeout=20)
    check(bare.returncode == 1 and "PAYMENTS_KEY is not set" in bare.stderr and "MAIL_TOKEN is not set" in bare.stderr and "LABELS_KEY is not set" in bare.stderr, "started without secrets", bare.stderr)

    env |= {
        "PAYMENTS_KEY": PAY_KEY + "\n",
        "MAIL_TOKEN": MAIL_KEY,
        "LABELS_KEY": LABELS_KEY,
        "GALDR_SERVICE_LABEL_READ_URL": base + "/label?lang=en",
        "GALDR_GEOIP": f"{tmp}/ranges.csv",
        "GALDR_SERVICE_PAY_CHARGE_URL": base + "/v1/customers/{customer}/charges",
        "GALDR_SERVICE_MAIL_SEND_URL": base + "/mail",
    }

    def start(**more):
        p = subprocess.Popen([BIN], env=env | more, stderr=open(log, "a"))
        for _ in range(100):
            try:
                request("/_agent/ops")
                return p
            except OSError:
                time.sleep(0.05)
        check(False, "the server did not start")

    server = start()
    try:
        # A plan calls nothing; a live call waits for a human, who runs it.
        o = order()
        status, plan = call("order.pay?mode=plan", "p1", {"order_id": o})
        kinds = [e["kind"] for e in plan["plan"]["effects"]]
        check(plan["data"]["charge_id"] == "ch_planned" and kinds.count("money") == 1 and kinds.count("external") == 2, "plan", plan)
        status, res = call("order.pay", "a1", {"order_id": o})
        check(status == 202 and not seen, "a payment ran without approval", res)
        approve = [BIN, "approvals", "approve", res["approval"].rsplit("/", 1)[1]]
        bare_env = {k: v for k, v in env.items() if not k.startswith(("PAYMENTS_", "MAIL_", "LABELS_"))}

        # The payment service is down: the approval stays, and the next one sends its key.
        script[:] = [(503, {}, "")]
        failed = subprocess.run(approve, env=bare_env, capture_output=True, text=True)
        check(failed.returncode == 1 and "approved again" in failed.stderr and status_of(o) == "unpaid", "an approval during an outage", failed)

        # The server makes the call, with its own secrets, and goes on meanwhile.
        script[:] = ["slow"]
        done = subprocess.Popen(approve, env=bare_env, stdout=subprocess.PIPE, text=True)
        while script:
            time.sleep(0.01)
        t = time.time()
        check(call("order.create", "w1", {"customer": "c", "email": "b@example.com", "total_cents": 1})[0] == 200 and time.time() - t < 0.5, f"a write during an approval took {time.time() - t:.1f} s")
        check(done.poll() is None, "the approval was over before the write")
        check(done.wait(10) == 0 and '"status":"approved"' in done.stdout.read() and status_of(o) == "paid", "approval")
        charges = [s["headers"]["Idempotency-Key"] for s in seen if "charges" in s["path"]]
        check(len(charges) == 2 and len(set(charges)) == 1, "the second approval sent another key", seen)

        # The server dies during the call: the approval waits for a human again.
        o = order()
        approval = call("order.pay", "a2", {"order_id": o})[1]["approval"]
        approve = [BIN, "approvals", "approve", approval.rsplit("/", 1)[1]]
        before = len(acted)
        script[:] = ["slow"]
        done = subprocess.Popen(approve, env=bare_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        while script:
            time.sleep(0.01)
        server.kill()
        server.wait()
        server = start()
        check(done.wait(10) == 1 and "died during the call" in done.stderr.read() and status_of(o) == "unpaid", "a server killed during an approval")
        check(json.loads(request(approval)[1])["status"] == "pending", "the approval after the kill")
    finally:
        server.terminate()
        server.wait(10)

    # Without a server the command makes the call itself, so it needs the secrets.
    check(subprocess.run(approve, env=bare_env, capture_output=True).returncode == 1, "approved without the secret")
    done = subprocess.run(approve, env=env, capture_output=True, text=True)
    check(done.returncode == 0 and '"status":"approved"' in done.stdout, "approval without a server", done)
    charges = {s["headers"]["Idempotency-Key"] for s in seen if "charges" in s["path"]}
    check(len(charges) == 1 and len(acted) == before + 3, "one charge across the kill", seen)

    server = start(AGENT_CONTRACT_AUTO_APPROVE="1")
    try:
        # What is sent: the path from the request, a form body, secrets, a stable key.
        o = order("cus/../1 é")
        status, res = call("order.pay", "s1", {"order_id": o})
        check(status == 200 and res["data"]["status"] == "paid", "pay", res)
        pay, receipt, copy = seen
        h = {k.lower(): v for k, v in pay["headers"].items()}
        check(pay["path"] == "/v1/customers/cus%2F..%2F1%20%C3%A9/charges", "path", pay)
        check(pay["body"] == "amount=2500&currency=eur" and h["content-type"] == "application/x-www-form-urlencoded", "form body", pay)
        check(h["authorization"] == f"Bearer {PAY_KEY}", "bearer", pay)
        check(json.loads(receipt["body"])["TextBody"].endswith(res["data"]["charge_id"] + ".") and json.loads(receipt["body"])["To"] == "a@example.com" and res["data"]["receipt"].startswith("id_"), "the receipt lacks the charge id", receipt)
        mail_headers = {k.lower(): v for k, v in receipt["headers"].items()}
        check(mail_headers["x-mail-token"] == MAIL_KEY and "authorization" not in mail_headers, "mail headers", receipt)
        check(receipt["headers"]["Idempotency-Key"] != copy["headers"]["Idempotency-Key"], "two calls share a key", copy)
        check(call("order.pay", "s1", {"order_id": o})[1]["data"] == res["data"] and len(seen) == 3, "a replayed answer called out again", seen)

        # The trace and its replay record hold the answers and no secret.
        trace, record = request(f"/_agent/trace/{res['trace']}")[1], request(f"/_agent/trace/{res['trace']}/replay")[1]
        check(PAY_KEY not in trace + record and MAIL_KEY not in trace + record, "a secret in the trace", trace)
        open(f"{tmp}/record.json", "w").write(record)
        again = subprocess.run([BIN, "replay", f"{tmp}/record.json"], capture_output=True, text=True)
        check(again.stdout.startswith("same ") and len(seen) == 3, "replay", again)

        # A free-form field keeps its value; it and its schema have the JSON name.
        for i, free in enumerate(({"vat-id": [None, True, -1.5, {"shop_data": "é\n"}], "": 12345678901234567890}, [], None, "x")):
            made = call("order.create", f"f{i}", {"customer": "c", "email": "a@b.c", "total_cents": 1, "shop-data": free})[1]["data"]
            got = call("order.get", None, {"order_id": made["order_id"]})[1]["data"]
            check(got["shop-data"] == free and "shop_data" not in got, "free-form", got)
        schema = json.loads(request("/_agent/ops/order.create")[1])["input_schema"]
        check(schema["properties"]["shop-data"] == {} and "shop-data" not in schema["required"] and "shop_data" not in schema["properties"], "schema", schema)
        bad = call("order.create", "f9", {"customer": "c", "email": "a@b.c", "total_cents": 1, "shop_data": 1})
        check(bad[0] == 400 and bad[1]["error"]["path"] == "/shop_data", "a Roc name on the wire", bad)

        # A refusal reaches decide: a domain error, no mail, nothing stored.
        o = order()
        script[:] = [(402, {}, '{"error":"card_declined"}')]
        status, res = call("order.pay", "d1", {"order_id": o})
        check(res["error"]["code"] == "payment_declined" and "card_declined" in json.dumps(res) and len(seen) == 1 and status_of(o) == "unpaid", "decline", res)

        # A refused receipt does not undo the payment.
        o = order()
        script[:] = [(200, {}, '{"id":"ch_x"}'), (422, {}, "bad address")]
        status, res = call("order.pay", "m1", {"order_id": o})
        check(res["data"]["receipt"] == "refused with 422" and status_of(o) == "paid", "refused receipt", res)

        # A picture as a file part, the key in the query, the caller's country from the
        # host's ranges; and a service whose failures the op itself answers for.
        seen.clear()
        jpeg = bytes([0xFF, 0xD8, 0xFF, 0, 13, 10])
        picture = {"picture": base64.b64encode(jpeg).decode()}
        script[:] = [(200, {}, '{"text":"To: Ann"}')]
        status, res = call("parcel.scan", "g1", picture)
        check(status == 200 and res["data"] == {"text": "To: Ann", "country": "RO"}, "scan", res)
        kind = {k.lower(): v for k, v in seen[0]["headers"].items()}["content-type"]
        parts = email.message_from_bytes(f"Content-Type: {kind}\r\n\r\n".encode() + seen[0]["body"].encode("latin-1")).get_payload()
        check(kind.startswith("multipart/form-data") and parts[0].get_payload(decode=True) == jpeg and parts[0].get_filename() == "parcel.jpg" and parts[1].get_payload() == "top", "multipart", seen)
        check(seen[0]["path"] == "/label?lang=en&api-key=secret-labels%26key", "the key in the query", seen)
        trace = request(f"/_agent/trace/{res['trace']}")[1]
        check("secret-labels" not in trace + open(log).read(), "the key in the query is in the trace or the log", trace)
        for i, (step, want) in enumerate([((503, {}, "busy"), {"status": 503, "why": "busy"}), ((429, {}, ""), {"status": 429, "why": ""}), ("drop", {"status": 0, "why": "no answer"}), ("hang", {"status": 0, "why": "timeout"})]):
            script[:] = [step]
            status, res = call("parcel.scan", f"g{i + 2}", picture)
            check(status == 422 and res["error"]["code"] == "unreadable" and json.loads(res["error"]["detail"]) == want, f"a failure for decide: {step}", res)

        # An operator op: nobody reaches it from outside; the command runs it beside the server.
        o = order()
        check(call("order.settle", "x1", {"order_id": o})[0] == 404 and "order.settle" not in request("/_agent/ops")[1] + request("/openapi.json")[1] + request("/llms.txt")[1], "an operator op is served")
        done = subprocess.run([BIN, "call", "order.settle", json.dumps({"order_id": o})], env=bare_env, capture_output=True, text=True)
        check(done.returncode == 0 and json.loads(done.stdout)["ok"] and status_of(o) == "paid", "call", done)
        open(f"{tmp}/missing.json", "w").write('{"order_id":"none"}')
        done = subprocess.run([BIN, "call", "order.settle", f"@{tmp}/missing.json", "--key", "k"], env=bare_env, capture_output=True, text=True)
        check(done.returncode == 1 and json.loads(done.stdout)["error"]["code"] == "order_not_found", "a call that fails", done)
        check(subprocess.run([BIN, "call", "order.nope"], env=bare_env, capture_output=True).returncode == 1, "a call of no op")

        # Outages roll back and are retried with the same key, so the charge is one.
        for i, broken in enumerate([(503, {}, ""), (429, {}, ""), "drop"]):
            o = order()
            before = len(acted)
            script[:] = [None, broken]
            status, res = call("order.pay", f"r{i}", {"order_id": o})
            check(status == 500 and res["error"]["retryable"] and status_of(o) == "unpaid", f"outage {broken}", res)
            status, res = call("order.pay", f"r{i}", {"order_id": o})
            charges = [s["headers"]["Idempotency-Key"] for s in seen if "charges" in s["path"]]
            check(status == 200 and len(charges) == 2 and len(set(charges)) == 1 and len(acted) == before + 3, f"retry after {broken}", (res, seen))

        # A service that hangs is cut off at its timeout (2 s), and the server goes on.
        o = order()
        script[:] = [None, "hang"]
        t = time.time()
        status, res = call("order.pay", "t1", {"order_id": o})
        check(status == 500 and 1.5 < time.time() - t < 3.5, f"timeout after {time.time() - t:.1f} s", res)
        check(call("order.pay", "t1", {"order_id": o})[0] == 200, "retry after the timeout")

        # While a service answers, the server goes on; a second payment of the same order
        # waits for the first and is then refused, so the order is charged once.
        o = order()
        before = len(acted)
        script[:] = ["slow"]
        got = {}
        pay = lambda key: got.__setitem__(key, call("order.pay", key, {"order_id": o}))
        first = threading.Thread(target=pay, args=("p1",))
        first.start()
        while script:
            time.sleep(0.01)
        second = threading.Thread(target=pay, args=("p2",))
        second.start()
        t = time.time()
        check(status_of(o) == "unpaid" and time.time() - t < 0.5, f"a read during a slow charge took {time.time() - t:.1f} s")
        check(first.is_alive(), "the slow charge was over before the read")
        first.join()
        second.join()
        charges = [s for s in seen if "charges" in s["path"]]
        check(got["p1"][0] == 200 and got["p2"][1]["error"]["code"] == "already_paid", "two payments at once", got)
        check(len(charges) == 1 and len(acted) == before + 3, "two payments at once: one charge, two mails", seen)

        # A redirect is a refusal, not followed: the secret goes nowhere else.
        o = order()
        script[:] = [(307, {"Location": base + "/elsewhere"}, "")]
        status, res = call("order.pay", "l1", {"order_id": o})
        check(res["error"]["code"] == "payment_declined" and len(seen) == 1, "redirect", (res, seen))

        # An answer past 1 MiB fails the call.
        o = order()
        script[:] = [(200, {}, json.dumps({"id": "x" * (1 << 20)}))]
        check(call("order.pay", "b1", {"order_id": o})[0] == 500 and status_of(o) == "unpaid", "oversized answer")
        logged = open(log).read()
        check(PAY_KEY not in logged and MAIL_KEY not in logged, "a secret in the log")
    finally:
        server.terminate()
        check(server.wait(10) == 0, "exit status")

    # Killed during a plan's commit: the commit sent again finishes the payment.
    server = start(AGENT_CONTRACT_AUTO_APPROVE="1")
    try:
        o = order()
        token = json.loads(request("/op/order.pay?mode=plan", "c1", {"order_id": o})[1])["plan"]["commit_token"]
        script[:] = ["slow"]
        cut = threading.Thread(target=lambda: cut_off("order.pay/commit", "c1", {"commit_token": token}))
        cut.start()
        while script:
            time.sleep(0.01)
        server.kill()
        server.wait()
        cut.join()
        server = start(AGENT_CONTRACT_AUTO_APPROVE="1")
        # Until then the charge may or may not have happened, so nobody else may pay.
        status, res = call("order.pay", "c2", {"order_id": o})
        check(status == 503 and res["error"]["code"] == "records_in_doubt" and res["error"]["retryable"], "another payment after the kill", res)
        check(status_of(o) == "unpaid", "a read after the kill")
        status, res = call("order.pay/commit", "c1", {"commit_token": token})
        check(status == 200 and res["data"]["status"] == "paid" and status_of(o) == "paid", "a commit sent again after a kill", res)
        check(call("order.pay/commit", "c1", {"commit_token": token})[1]["data"] == res["data"], "a commit sent a third time")
        charges = [s["headers"]["Idempotency-Key"] for s in seen if "charges" in s["path"]]
        check(len(charges) == 2 and len(set(charges)) == 1, "the commit after the kill sent another key", seen)
    finally:
        server.terminate()
        server.wait(10)

    # Stopped during a slow charge: httpz finishes the call, std_io cuts it short. Either
    # way the server exits, and the same call after a restart leaves one charge.
    server = start(AGENT_CONTRACT_AUTO_APPROVE="1")
    try:
        o = order()
        before = len(acted)
        script[:] = ["slow"]
        first = threading.Thread(target=pay, args=("q1",))
        first.start()
        while script:
            time.sleep(0.01)
        t = time.time()
        server.terminate()
        check(server.wait(10) == 0 and time.time() - t < 3, f"stopping took {time.time() - t:.1f} s")
        first.join()
        status, res = got["q1"]
        check(status == 200 if TRANSPORT == "httpz" else res["error"]["code"] == "shutting_down" and res["error"]["retryable"], "a call during the stop", res)
        server = start(AGENT_CONTRACT_AUTO_APPROVE="1")
        check(call("order.pay", "q1", {"order_id": o})[0] == 200 and status_of(o) == "paid", "retry after the restart")
        charges = {s["headers"]["Idempotency-Key"] for s in seen if "charges" in s["path"]}
        check(len(charges) == 1 and len(acted) == before + 3, "one charge across the restart", seen)
    finally:
        server.terminate()
        check(server.wait(10) == 0, "exit status")
print(f"services-check ({TRANSPORT}): secrets, approvals (outage, writes meanwhile, kill, no server), a commit cut off, encoding, refusals, retries, timeout, files, failures as answers, countries, operator ops, two payments at once, stop, redirect, trace and replay ok")
