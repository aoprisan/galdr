set shell := ["bash", "-euo", "pipefail", "-c"]

# The agent-contract suite (repo aoprisan/agents-web-framework), pinned by commit.
contract_repo := "https://github.com/aoprisan/agents-web-framework"
contract_ref := "7b3e004164d1e675d772473f732c7c6dc7392fb2"

default: check test

# One-time: fetch the Roc 0.1 Zig platform template (reference only) and the locked linker inputs
bootstrap:
    mkdir -p vendor
    test -d vendor/template || git clone --depth 1 https://github.com/lukewilliamboswell/roc-platform-template-zig vendor/template
    blueprint run fetch-link-inputs

check:
    roc check platform/main.roc
    for f in examples/*/main.roc; do roc check "$f"; done
    blueprint run build-host

test: check
    for f in examples/*/main.roc; do roc test "$f"; done
    blueprint run test-host
    roc build examples/invoicing/main.roc --output=invoicing
    ./invoicing --check-host
    out=$(./invoicing --describe); \
      grep -q '"name":"invoice.create"' <<<"$out" || { echo "host did not print the invoicing descriptors"; exit 1; }; \
      grep -q '"problems":\[\]' <<<"$out" || { echo "contract problems: $out"; exit 1; }
    AGENT_CONTRACT_AUTO_APPROVE=1 ./invoicing replay examples/invoicing/fixtures/traces/*.json
    just contract-fetch
    just serve-and-hurl 18080 .contract/tests/*.hurl

# Serve ./invoicing on a fresh database on `port` and run Hurl files against it
serve-and-hurl port +files:
    db=$(mktemp -d)/app.sqlite; \
      PORT={{port}} GALDR_DB="$db" AGENT_CONTRACT_AUTO_APPROVE=1 ${GALDR_BIN:-./invoicing} & pid=$!; \
      trap 'kill $pid 2>/dev/null; rm -rf "$(dirname "$db")"' EXIT; \
      for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' http://127.0.0.1:{{port}}/_agent/ops && break; sleep 0.1; done; \
      hurl --test --noproxy '*' --variable base=http://127.0.0.1:{{port}} --variable run_id=$(date +%s%N) {{files}}

# The platform bundle (.tar.zst) for every target, in `dir`, with an SBOM, plus the
# release gate: the invoicing app, built from the bundle as a user would get it,
# replays the fixtures and passes the whole contract suite (docs/release.md).
bundle dir=".zig-cache/release-platform" version="0.1.0":
    #!/usr/bin/env bash
    set -euo pipefail
    blueprint run build-release
    blueprint run script-tests
    rm -rf "{{dir}}" && mkdir -p "{{dir}}"
    out=$(blueprint run bundle -- --output-dir "{{dir}}" | tee /dev/stderr)
    archive=$(sed -n 's/^Created: //p' <<<"$out")
    name=$(basename "$archive" .tar.zst)
    # scripts/sbom.roc (the template's) reads the archive from dist/ and writes dist/platform.spdx.json.
    mkdir -p dist
    [ "$(realpath "$(dirname "$archive")")" = "$(realpath dist)" ] || cp "$archive" dist/
    blueprint run sbom
    [ "$(realpath "{{dir}}")" = "$(realpath dist)" ] || cp dist/platform.spdx.json "{{dir}}/"
    test -s "{{dir}}/platform.spdx.json"
    # Roc finds a platform URL's archive in its cache by the hash in the name.
    cache="${XDG_CACHE_HOME:-$HOME/.cache}/roc/packages/$name"
    rm -rf "$cache" && mkdir -p "$cache" && tar --zstd -xf "$archive" -C "$cache"
    app=$(mktemp -d); trap 'rm -rf "$app"' EXIT
    url="https://github.com/aoprisan/galdr/releases/download/v{{version}}/$name.tar.zst"
    sed "1s|.*|app [ops] { pf: platform \"$url\" }|" examples/invoicing/main.roc > "$app/main.roc"
    roc build "$app/main.roc" --output="$app/invoicing"
    roc build "$app/main.roc" --target=arm64musl --output="$app/invoicing-arm64"
    "$app/invoicing" --check-host
    AGENT_CONTRACT_AUTO_APPROVE=1 "$app/invoicing" replay examples/invoicing/fixtures/traces/*.json
    just contract-fetch
    GALDR_BIN="$app/invoicing" just serve-and-hurl 18081 .contract/tests/*.hurl
    echo "platform: $url"

# Record replay fixtures from a running app: one call per interesting decision, each
# saved as the replay record (GET /_agent/trace/{id}/replay). `just test` replays them.
record-fixtures port="18099":
    #!/usr/bin/env bash
    set -euo pipefail
    roc build examples/invoicing/main.roc --output=invoicing
    out=examples/invoicing/fixtures/traces
    rm -rf "$out" && mkdir -p "$out"
    db=$(mktemp -d)/app.sqlite
    PORT={{port}} GALDR_DB="$db" AGENT_CONTRACT_AUTO_APPROVE=1 ./invoicing & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$(dirname "$db")"' EXIT
    b=http://127.0.0.1:{{port}}
    for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' $b/_agent/ops && break; sleep 0.1; done
    # call <fixture> <op[?query]> <key or -> <body>: prints the response's data
    call() {
      local key=() res trace
      [ "$3" != "-" ] && key=(-H "Idempotency-Key: $3")
      res=$(curl -s --noproxy '*' -X POST "${key[@]}" -H 'Content-Type: application/json' -d "$4" "$b/op/$2")
      trace=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["trace"])' <<<"$res")
      curl -s --noproxy '*' "$b/_agent/trace/$trace/replay" | python3 -m json.tool --indent 2 > "$out/$1.json"
      python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("data")))' <<<"$res"
    }
    id() { python3 -c "import json,sys; print(json.load(sys.stdin)['$1'])"; }
    cus=$(call customer_create customer.create fx-cus '{"name":"Acme SRL","currency":"EUR","vat_code":"RO1"}' | id customer_id)
    call customer_create_duplicate_vat customer.create fx-cus-2 '{"name":"Other SRL","currency":"EUR","vat_code":"RO1"}' >/dev/null
    call customer_create_invalid_currency customer.create fx-cus-3 '{"name":"Pound Ltd","currency":"GBP"}' >/dev/null
    call customer_search customer.search - '{"query":"Acme"}' >/dev/null
    inv=$(call invoice_create invoice.create fx-inv '{"customer_id":"'"$cus"'","lines":[{"description":"Consulting","amount_cents":150000},{"description":"Travel","amount_cents":4500}]}' | id invoice_id)
    call invoice_create_plan 'invoice.create?mode=plan' fx-inv-plan '{"customer_id":"'"$cus"'","lines":[{"description":"Plan","amount_cents":100}]}' >/dev/null
    call invoice_create_currency_mismatch invoice.create fx-inv-usd '{"customer_id":"'"$cus"'","currency":"USD","lines":[{"description":"a","amount_cents":1}]}' >/dev/null
    call invoice_get invoice.get - '{"invoice_id":"'"$inv"'"}' >/dev/null
    call invoice_list invoice.list - '{"customer_id":"'"$cus"'","limit":1}' >/dev/null
    call invoice_issue invoice.issue fx-issue '{"invoice_id":"'"$inv"'"}' >/dev/null
    call invoice_issue_already_issued invoice.issue fx-issue-2 '{"invoice_id":"'"$inv"'"}' >/dev/null
    ls "$out"

# Dev loop: rebuild on every save (dev backend) and restart the server on each new
# binary; data persists in dev.sqlite. Replay recorded calls against your change with
# `./invoicing-dev replay <record.json>` (see docs/dev-loop.md).
dev port="8080":
    #!/usr/bin/env bash
    set -uo pipefail
    bin=./invoicing-dev; stamp=$(mktemp); pid=""
    roc build --opt=dev examples/invoicing/main.roc --output=$bin || exit 1
    roc build --watch --opt=dev examples/invoicing/main.roc --output=$bin & watch=$!
    trap 'kill $watch $pid 2>/dev/null; rm -f "$stamp"' EXIT
    touch -t 197001020000 "$stamp"  # older than any build
    while true; do
      if [ $bin -nt "$stamp" ]; then
        sleep 0.3  # let the linker finish writing
        touch -r $bin "$stamp"
        [ -n "$pid" ] && kill $pid 2>/dev/null && wait $pid 2>/dev/null
        echo "galdr dev: (re)starting on :{{port}}"
        PORT={{port}} GALDR_DB=dev.sqlite AGENT_CONTRACT_AUTO_APPROVE=1 $bin & pid=$!
      fi
      sleep 0.5
    done

example:
    roc examples/invoicing/main.roc

# Regenerate host/src/roc_platform_abi.zig after changing the platform header.
# ROC_SRC: a roc-lang/roc checkout at the commit named in .roc-version.
glue roc_src=env_var("ROC_SRC"):
    roc glue {{roc_src}}/src/glue/src/ZigGlue.roc host/src platform/main.roc

# Fetch the pinned suite into .contract (once per ref)
contract-fetch:
    if [ "$(git -C .contract rev-parse HEAD 2>/dev/null)" != "{{contract_ref}}" ]; then \
      rm -rf .contract && git init -q .contract && \
      git -C .contract fetch -q --depth 1 {{contract_repo}} {{contract_ref}} && \
      git -C .contract checkout -q FETCH_HEAD; \
    fi

# The whole agent-contract suite against the invoicing app
conformance: contract-fetch
    roc build examples/invoicing/main.roc --output=invoicing
    just serve-and-hurl 8080 .contract/tests/*.hurl
