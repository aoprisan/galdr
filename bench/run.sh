#!/usr/bin/env bash
# bifrost's benchmark (docs/bench.md there) against bench/main.roc: `just bench`.
# usage: bench/run.sh MATRIX_PY TRANSPORT [RUNS [SECONDS]]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
slow=""
trap 'kill $slow 2>/dev/null; rm -rf "$tmp"' EXIT
roc build "$here/main.roc" --opt=speed --output="$tmp/app"
# The outside service: answers after a second.
python3 - <<'PY' &
import http.server, time
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        time.sleep(1)
        self.send_response(200)
        self.send_header("Content-Length", "11")
        self.end_headers()
        self.wfile.write(b'{"ok":true}')
    def log_message(self, *_):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", 8098), H).serve_forever()
PY
slow=$!
# matrix.py starts servers as bifrost apps take their settings; galdr's come from GALDR_*.
cat > "$tmp/server" <<SH
#!/bin/sh
[ -z "\$BENCH_TRACE_WRITES" ] || export GALDR_TRACE=writes
PORT=8099 GALDR_DB=bench.sqlite GALDR_TRANSPORT="\$3" GALDR_METRICS_TOKEN=bench exec "$tmp/app"
SH
chmod +x "$tmp/server"
matrix=$1
shift
BENCH_METRICS_TOKEN=bench python3 "$matrix" "$tmp/server" "$@"
