set shell := ["bash", "-euo", "pipefail", "-c"]

# The agent-contract suite (repo aoprisan/agents-web-framework), pinned by commit.
contract_repo := "https://github.com/aoprisan/agents-web-framework"
contract_ref := "7b3e004164d1e675d772473f732c7c6dc7392fb2"
# Suite files galdr passes so far; `just test` runs them. Grows with each milestone.
contract_passing := "03-envelope 04-errors 05-plan-commit"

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
    just contract-fetch
    just serve-and-hurl 18080 $(for f in {{contract_passing}}; do printf '.contract/tests/%s.hurl ' "$f"; done)

# Serve ./invoicing on a fresh database on `port` and run Hurl files against it
serve-and-hurl port +files:
    db=$(mktemp -d)/app.sqlite; \
      PORT={{port}} GALDR_DB="$db" AGENT_CONTRACT_AUTO_APPROVE=1 ./invoicing & pid=$!; \
      trap 'kill $pid 2>/dev/null; rm -rf "$(dirname "$db")"' EXIT; \
      for _ in $(seq 50); do curl -s -o /dev/null --noproxy '*' http://127.0.0.1:{{port}}/_agent/ops && break; sleep 0.1; done; \
      hurl --test --noproxy '*' --variable base=http://127.0.0.1:{{port}} --variable run_id=$(date +%s%N) {{files}}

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
