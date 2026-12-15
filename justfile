set shell := ["bash", "-euo", "pipefail", "-c"]

contract_tag := "main"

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
    just serve-and-hurl tests/contract

# Serve ./invoicing on a fresh database (PORT, default 18080) and run Hurl files against it
serve-and-hurl dir port="18080":
    db=$(mktemp -d)/app.sqlite; \
      PORT={{port}} GALDR_DB="$db" AGENT_CONTRACT_AUTO_APPROVE=1 ./invoicing & pid=$!; \
      trap 'kill $pid 2>/dev/null; rm -rf "$(dirname "$db")"' EXIT; \
      for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' http://127.0.0.1:{{port}}/_agent/ops && break; sleep 0.1; done; \
      hurl --test --noproxy '*' --variable base=http://127.0.0.1:{{port}} --variable run_id=$(date +%s%N) {{dir}}/*.hurl

example:
    roc examples/invoicing/main.roc

# Regenerate host/src/roc_platform_abi.zig after changing the platform header.
# ROC_SRC: a roc-lang/roc checkout at the commit named in .roc-version.
glue roc_src=env_var("ROC_SRC"):
    roc glue {{roc_src}}/src/glue/src/ZigGlue.roc host/src platform/main.roc

conformance:
    rm -rf .contract && git clone --depth 1 --branch {{contract_tag}} https://github.com/aoprisan/agent-contract .contract
    roc build examples/invoicing/main.roc --output=invoicing
    just serve-and-hurl .contract/tests 8080
