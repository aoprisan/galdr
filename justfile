set shell := ["bash", "-euo", "pipefail", "-c"]

contract_tag := "main"

default: check test

# One-time: fetch the Roc 0.1 Zig platform template to build from
bootstrap:
    mkdir -p vendor
    test -d vendor/template || git clone --depth 1 https://github.com/lukewilliamboswell/roc-platform-template-zig vendor/template
    @echo "Next: follow vendor/template/README.md (roc nightly + roc-blueprint), then milestone M1."

check:
    @test -f platform/main.roc || { echo "platform/main.roc missing: do milestones M0 and M1 first"; exit 1; }
    roc check platform/main.roc
    for f in examples/*/main.roc; do roc check "$f"; done
    cd host && zig build

test:
    for f in examples/*/main.roc; do roc test "$f"; done
    cd host && zig build test

example:
    roc examples/invoicing/main.roc

conformance:
    rm -rf .contract && git clone --depth 1 --branch {{contract_tag}} https://github.com/aoprisan/agent-contract .contract
    roc build examples/invoicing/main.roc --output invoicing
    AGENT_CONTRACT_AUTO_APPROVE=1 ./invoicing & echo $! > .example.pid
    sleep 1
    hurl --test --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) .contract/tests/*.hurl; status=$?; kill $(cat .example.pid); exit $status
