set shell := ["bash", "-euo", "pipefail", "-c"]

# The agent-contract suite (repo aoprisan/agents-web-framework), pinned by commit.
contract_repo := "https://github.com/aoprisan/agents-web-framework"
contract_ref := "3c69e5be917de760de511c01ac7dd355260cf32e"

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
    ./invoicing replay examples/invoicing/fixtures/traces/*.json
    just contract-fetch
    just serve-and-hurl 18080 .contract/tests/*.hurl
    just serve-and-hurl 18081 tests/rest.hurl
    just approvals-check 18079
    roc build examples/refunds/main.roc --output=refunds
    just refunds-check 18078
    just migrate-check 18073
    just operate-check 18072
    just readers-check 18070
    roc build examples/accounts/main.roc --output=accounts
    just accounts-check 18077
    roc build examples/quotes/main.roc --output=quotes
    just quotes-check 18076
    roc build examples/checkout/main.roc --output=checkout
    just services-check 18074
    roc build --opt=dev examples/economy/main.roc --output=economy
    just economy-check 18068
    just sim-check 100

# Real outside services end to end (examples/checkout, built as ./checkout) against fake
# providers, on both transports at once (PORT and PORT + 1).
services-check port:
    python3 tests/services_check.py ./checkout {{port}} httpz & a=$!; \
      python3 tests/services_check.py ./checkout $(({{port}} + 1)) std_io & b=$!; \
      ok=0; wait $a || ok=1; wait $b || ok=1; exit $ok

# The economy example (examples/economy, built as ./economy; docs/economy.md): its rules,
# races for the last units, 600 random calls that must get the answers of fehu's Rust
# server, and two kills under writes, on both transports.
economy-check port:
    PORT={{port}} TRANSPORT=httpz python3 tests/economy.py galdr=./economy
    PORT={{port}} TRANSPORT=std_io python3 tests/economy.py galdr=./economy

# The same on an optimized build, which takes about two minutes.
economy:
    roc build examples/economy/main.roc --output=economy
    just economy-check 8788

# Roc ops on several threads at once (examples/invoicing, built as ./invoicing): readers
# beside a writer, every answer checked, on both transports at once (PORT and PORT + 1).
readers-check port:
    python3 tests/readers_check.py ./invoicing {{port}} httpz & a=$!; \
      python3 tests/readers_check.py ./invoicing $(({{port}} + 1)) std_io & b=$!; \
      ok=0; wait $a || ok=1; wait $b || ok=1; exit $ok

# bifrost's benchmark on Roc ops (bench/main.roc), with bifrost checked out next to this
# repository (about 8 minutes; run it with nothing else running).
bench transport="httpz" *args:
    bench/run.sh ../bifrost/bench/matrix.py {{transport}} {{args}}

# Every example in a simulated world (docs/simulation.md): `just sim`, `just sim 2000`.
sim seeds="200":
    for a in invoicing refunds accounts quotes checkout economy; do roc build examples/$a/main.roc --output=$a; done
    just sim-check {{seeds}}

# The simulations on the binaries already built. The last run plants a client bug (a new
# key for every retry) that must be found: a simulation that cannot fail proves nothing.
sim-check seeds:
    for a in invoicing refunds accounts quotes checkout economy; do ./$a sim examples/$a/sim.json --seeds {{seeds}}; done
    if out=$(./invoicing sim examples/invoicing/sim.json --seeds {{seeds}} --new-keys 2>&1); then echo "sim-check: the planted bug was not found"; exit 1; fi; \
      grep -q '^FAIL seed ' <<<"$out" || { echo "$out"; exit 1; }

# The three repositories against each other, from their checkouts instead of the pins:
# norn's tests, bifrost's tests and its server under norn, then every galdr example
# simulated on both. Needs Zig 0.17.1 as `zig` (norn's tests do). Rebuilds the regular
# host at the end.
stack bifrost="../bifrost" norn="../norn":
    #!/usr/bin/env bash
    set -euo pipefail
    bifrost=$(realpath "{{bifrost}}"); norn=$(realpath "{{norn}}")
    (cd "$norn" && zig build test --summary all)
    (cd "$bifrost" && zig build test --summary all)
    (cd "$bifrost/sim/norn" && zig build test --summary all --fork="$norn")
    trap 'blueprint run build-host' EXIT
    zig build --build-file host/build.zig native -Doptimize=ReleaseSafe --fork="$bifrost" --fork="$norn"
    just sim

# The human-approval gate, which the contract suite cannot cover (it auto-approves):
# without AGENT_CONTRACT_AUTO_APPROVE, invoice.issue waits for `invoicing approvals`.
approvals-check port:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d); db="$dir/app.sqlite"; b=http://127.0.0.1:{{port}}
    PORT={{port}} GALDR_DB="$db" ./invoicing 2>"$dir/log" & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$dir"' EXIT
    for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' $b/_agent/ops && break; sleep 0.1; done
    post() { curl -s --noproxy '*' -X POST "$b$1" -H "Idempotency-Key: $2" -d "$3"; }
    fail() { echo "approvals-check: $1" >&2; exit 1; }
    cus=$(post /op/customer.create c1 '{"name":"Gate SRL","currency":"EUR"}' | jq -r .data.customer_id)
    for n in 1 2; do
      inv[$n]=$(post /op/invoice.create i$n "{\"customer_id\":\"$cus\",\"lines\":[{\"description\":\"x\",\"amount_cents\":100}]}" | jq -r .data.invoice_id)
      res=$(post /op/invoice.issue s$n "{\"invoice_id\":\"${inv[$n]}\"}")
      [ "$(jq -r .error.code <<<"$res")" = approval_required ] || fail "issue was not gated: $res"
      ap[$n]=$(jq -r .approval <<<"$res" | sed 's|.*/||')
    done
    [ "$(GALDR_DB="$db" ./invoicing approvals | wc -l)" -eq 2 ] || fail "approvals list"
    GALDR_DB="$db" ./invoicing approvals approve "${ap[1]}" "totals checked" | jq -e '.status == "approved" and .response.data.status == "issued" and .reason.untrusted == "totals checked"' >/dev/null || fail "approve"
    GALDR_DB="$db" ./invoicing approvals reject "${ap[2]}" | jq -e '.status == "rejected" and (has("response") | not)' >/dev/null || fail "reject"
    ! GALDR_DB="$db" ./invoicing approvals approve "${ap[2]}" 2>/dev/null || fail "a decided approval was decided again"
    get() { post /op/invoice.get "" "{\"invoice_id\":\"$1\"}" | jq -r .data.status; }
    [ "$(get "${inv[1]}")" = issued ] && [ "$(get "${inv[2]}")" = draft ] || fail "invoice states after the decisions"
    [ "$(post /op/invoice.issue s1 "{\"invoice_id\":\"${inv[1]}\"}" | jq -r .data.status)" = issued ] || fail "retry after approval"
    [ "$(post /op/invoice.issue s2 "{\"invoice_id\":\"${inv[2]}\"}" | jq -r .error.code)" = approval_required ] || fail "retry after rejection"
    [ "$(GALDR_DB="$db" ./invoicing approvals | wc -l)" -eq 0 ] || fail "nothing should be pending"
    echo "approvals-check: gate, approve, reject and retries ok"

# Money effects end to end (examples/refunds, built as ./refunds): a plan moves nothing
# and lists a money effect; a live refund waits for a human, then moves the money once
# through payments.transfer; its trace replays from the recorded payment.
refunds-check port:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d); db="$dir/app.sqlite"; b=http://127.0.0.1:{{port}}
    PORT={{port}} GALDR_DB="$db" ./refunds 2>"$dir/log" & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$dir"' EXIT
    for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' $b/_agent/ops && break; sleep 0.1; done
    post() { curl -s --noproxy '*' -X POST "$b$1" -H "Idempotency-Key: $2" -d "$3"; }
    fail() { echo "refunds-check: $1" >&2; exit 1; }
    inv=$(post /op/invoice.record r1 '{"customer_id":"cus_1","currency":"EUR","total_cents":2500}' | jq -r .data.invoice_id)
    plan=$(post '/op/invoice.refund?mode=plan' p1 "{\"invoice_id\":\"$inv\"}")
    jq -e '.data.payment_id == "pay_planned" and ([.plan.effects[] | select(.kind == "money" and .target == "payments.transfer")] | length == 1)' <<<"$plan" >/dev/null || fail "plan: $plan"
    res=$(post /op/invoice.refund f1 "{\"invoice_id\":\"$inv\"}")
    [ "$(jq -r .error.code <<<"$res")" = approval_required ] || fail "refund was not gated: $res"
    get() { post /op/invoice.get "" "{\"invoice_id\":\"$inv\"}"; }
    [ "$(get | jq -r .data.status)" = issued ] || fail "money moved before the approval"
    approved=$(GALDR_DB="$db" ./refunds approvals approve "$(jq -r .approval <<<"$res" | sed 's|.*/||')")
    jq -e '.status == "approved" and (.response.data.payment_id | startswith("pay_"))' <<<"$approved" >/dev/null || fail "approve: $approved"
    done=$(post /op/invoice.refund f1 "{\"invoice_id\":\"$inv\"}")
    pay=$(jq -r .data.payment_id <<<"$done")
    [[ "$pay" =~ ^pay_[0-9a-f]{16}$ ]] || fail "retry after approval: $done"
    [ "$(get | jq -r .data.payment_id)" = "$pay" ] || fail "the invoice does not carry the payment"
    [ "$(post /op/invoice.refund f2 "{\"invoice_id\":\"$inv\"}" | jq -r .error.code)" = already_refunded ] || fail "a second refund was not refused"
    # The approved run moved the money; the retry above was an idempotent replay.
    trace=$(curl -s --noproxy '*' "$b/_agent/trace/$(jq -r .response.trace <<<"$approved")")
    jq -e '[.effects[] | select(.kind == "money" and .target == "payments.transfer")] | length == 1' <<<"$trace" >/dev/null || fail "trace: $trace"
    curl -s --noproxy '*' "$b/_agent/trace/$(jq -r .response.trace <<<"$approved")/replay" > "$dir/refund.json"
    grep -q '"money":true' "$dir/refund.json" || fail "the replay record does not mark the money call"
    ./refunds replay "$dir/refund.json" | grep -q '^same ' || fail "the refund does not replay"
    echo "refunds-check: plan, gate, approval, one payment, trace and replay ok"

# Migrations end to end (examples/refunds, built as ./refunds): a database of the first
# version, a row that does not fit, a dry run, and the start that migrates.
migrate-check port:
    python3 tests/migrate_check.py ./refunds {{port}}

# Operating a server (docs/deployment.md) on the invoicing app, built as ./invoicing:
# health, metrics, a backup under writes, a kill and a restore, on both transports.
operate-check port:
    python3 tests/operate_check.py ./invoicing {{port}}

# Accounts, request context, raw bodies and the live channel end to end
# (examples/accounts, built as ./accounts; tests/accounts_live.py), on both transports,
# then a join replays from its recorded credential.
accounts-check port:
    #!/usr/bin/env bash
    set -euo pipefail
    for transport in httpz std_io; do
      dir=$(mktemp -d); b=http://127.0.0.1:{{port}}
      PORT={{port}} GALDR_DB="$dir/app.sqlite" GALDR_TRANSPORT=$transport GALDR_CORS_ORIGINS=https://game.example \
        GALDR_LIVE_PATH=/v1/live GALDR_LIVE_AUTH=1 GALDR_LIVE_PRESENCE=1 GALDR_CONTEXT_HEADERS=cf-ipcountry ./accounts 2>"$dir/log" & pid=$!
      for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' $b/_agent/ops && break; sleep 0.1; done
      python3 tests/accounts_live.py $b || { cat "$dir/log"; kill $pid; exit 1; }
      trace=$(curl -s --noproxy '*' -X POST $b/v1/members -d '{"id":"cy","name":"Cy"}' -D - -o "$dir/cy.json" | tr -d '\r' | sed -n 's/^[Xx]-[Tt]race-[Ii]d: //p')
      token=$(sed -n 's/.*"token":"\([0-9a-f]*\)".*/\1/p' "$dir/cy.json")
      curl -s --noproxy '*' -H "Authorization: Bearer $token" "$b/_agent/trace/$trace/replay" > "$dir/join.json"
      grep -q '<credential>' "$dir/join.json" || { echo "accounts-check: the token is in the trace"; exit 1; }
      ./accounts replay "$dir/join.json" | grep -q '^same ' || { echo "accounts-check: the join does not replay"; exit 1; }
      kill $pid; wait $pid 2>/dev/null || true; rm -rf "$dir"
      echo "accounts-check ($transport): credentials, context, raw bodies, live channel, replay ok"
    done

# Sources, live topics and quiet reads end to end (examples/quotes, built as ./quotes):
# a fake-ticks source, an mqtt sink against tests/fake_mqtt.py (port 18883, as the
# example's config says), tests/quotes.hurl and tests/quotes_live.py, then SIGTERM
# stops the server cleanly; on both transports.
quotes-check port:
    #!/usr/bin/env bash
    set -euo pipefail
    for transport in httpz std_io; do
      dir=$(mktemp -d); b=http://127.0.0.1:{{port}}
      python3 tests/fake_mqtt.py 18883 "$dir/broker.json" & broker=$!
      PORT={{port}} GALDR_DB="$dir/app.sqlite" GALDR_TRANSPORT=$transport GALDR_LIVE_PATH=/api/v1/ws \
        GALDR_LIVE_THROTTLE_MS=250 GALDR_LIVE_MAX_CONNECTIONS=50 GALDR_TRACE=writes GALDR_NOT_FOUND=rest ./quotes 2>"$dir/log" & pid=$!
      trap 'kill $pid $broker 2>/dev/null || true' EXIT
      for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' $b/health && break; sleep 0.1; done
      hurl --test --noproxy '*' --variable base=$b tests/quotes.hurl || { cat "$dir/log"; exit 1; }
      python3 tests/quotes_live.py $b || { cat "$dir/log"; exit 1; }
      kill -TERM $pid
      for _ in $(seq 50); do kill -0 $pid 2>/dev/null || break; sleep 0.1; done
      if kill -0 $pid 2>/dev/null; then echo "quotes-check: the server ignored SIGTERM"; exit 1; fi
      wait $pid || { echo "quotes-check: the server exited $? on SIGTERM"; cat "$dir/log"; exit 1; }
      kill -TERM $broker; wait $broker || true
      jq -e '."quotes/AAPL" > 0 and ."quotes/SPY" > 0' "$dir/broker.json" >/dev/null || { echo "quotes-check: the broker got $(cat "$dir/broker.json")"; exit 1; }
      trap - EXIT; rm -rf "$dir"
      echo "quotes-check ($transport): sources, mqtt sink, live topics, quiet reads, SIGTERM ok"
    done

# Serve ./invoicing on a fresh database on `port` and run Hurl files against it
# The reference app's cost budget is 30 units per caller per hour, and 03-cost spends all of
# it, so the suite needs a fresh server: refuse a port that already answers.
# The example's REST routes (`Op.http`, docs/rest-bindings.md) on a fresh server.
rest port="18081":
    roc build examples/invoicing/main.roc --output=invoicing
    just serve-and-hurl {{port}} tests/rest.hurl

serve-and-hurl port +files:
    ! curl -s -o /dev/null --noproxy '*' --max-time 1 http://127.0.0.1:{{port}}/ || { echo "port {{port}} already answers; the suite needs a fresh server (03-cost spends the whole budget)" >&2; exit 1; }
    db=$(mktemp -d)/app.sqlite; \
      PORT={{port}} GALDR_DB="$db" GALDR_COST_BUDGET=30 AGENT_CONTRACT_AUTO_APPROVE=1 ${GALDR_BIN:-./invoicing} & pid=$!; \
      trap 'kill $pid 2>/dev/null; rm -rf "$(dirname "$db")"' EXIT; \
      for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' http://127.0.0.1:{{port}}/_agent/ops && break; sleep 0.1; done; \
      hurl --test --noproxy '*' --variable base=http://127.0.0.1:{{port}} --variable run_id=$(date +%s%N) {{files}}

# The platform bundle (.tar.zst) for every target, in `dir`, with an SBOM, plus the
# release gate: the invoicing app, built from the bundle as a user would get it,
# replays the fixtures and passes the whole contract suite (docs/release.md).
bundle dir=".zig-cache/release-platform" version="0.8.1":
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
    sed "1s|.*|app [ops, sources, migrations] { pf: platform \"$url\" }|" examples/invoicing/main.roc > "$app/main.roc"
    roc build "$app/main.roc" --output="$app/invoicing"
    roc build "$app/main.roc" --target=arm64musl --output="$app/invoicing-arm64"
    roc build "$app/main.roc" --target=x64mingw --output="$app/invoicing.exe"
    "$app/invoicing" --check-host
    "$app/invoicing" replay examples/invoicing/fixtures/traces/*.json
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
    # A job op decides synchronously in plan mode; a live call only queues the job.
    call invoice_totals_plan 'invoice.totals?mode=plan' - '{"customer_id":"'"$cus"'"}' >/dev/null
    call invoice_export invoice.export - '{"invoice_id":"'"$inv"'"}' >/dev/null
    call invoice_send_not_issued invoice.send fx-send-draft '{"invoice_id":"'"$inv"'","to":"billing@example.com"}' >/dev/null
    call invoice_issue invoice.issue fx-issue '{"invoice_id":"'"$inv"'"}' >/dev/null
    call invoice_issue_already_issued invoice.issue fx-issue-2 '{"invoice_id":"'"$inv"'"}' >/dev/null
    # External calls: a plan answers the planned response; a live call records the
    # service's response, which replay hands back to the second decide.
    call invoice_send_plan 'invoice.send?mode=plan' fx-send-plan '{"invoice_id":"'"$inv"'","to":"billing@example.com"}' >/dev/null
    call invoice_send invoice.send fx-send '{"invoice_id":"'"$inv"'","to":"billing@example.com"}' >/dev/null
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
        PORT={{port}} GALDR_DB=dev.sqlite GALDR_COST_BUDGET=30 AGENT_CONTRACT_AUTO_APPROVE=1 $bin & pid=$!
      fi
      sleep 0.5
    done

example:
    GALDR_COST_BUDGET=30 roc examples/invoicing/main.roc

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

# Build an invoicing executable with the optional Elm frontend from Bifrost.
ledger-build bifrost="../bifrost":
    #!/usr/bin/env bash
    set -euo pipefail
    web=$(cd "{{bifrost}}/examples/invoicing/web" && pwd)
    (cd "$web" && elm make Main.elm --optimize --output=app.js)
    # Roc links platform/targets. Restore the normal host even on a failed link.
    trap 'blueprint run build-host' EXIT
    zig build --build-file host/build.zig native -Doptimize=ReleaseSafe -Dledger="$web/site.zig"
    roc build examples/invoicing/main.roc --output=.zig-cache/ledger

ledger: ledger-build
    PORT=18128 GALDR_DB=ledger.sqlite ./.zig-cache/ledger
