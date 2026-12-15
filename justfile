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
    out=$(./invoicing); \
      grep -q '"name":"invoice.create"' <<<"$out" || { echo "host did not print the invoicing descriptors"; exit 1; }; \
      grep -q '"problems":\[\]' <<<"$out" || { echo "contract problems: $out"; exit 1; }

example:
    roc examples/invoicing/main.roc

# Regenerate host/src/roc_platform_abi.zig after changing the platform header.
# ROC_SRC: a roc-lang/roc checkout at the commit named in .roc-version.
glue roc_src=env_var("ROC_SRC"):
    roc glue {{roc_src}}/src/glue/src/ZigGlue.roc host/src platform/main.roc

conformance:
    rm -rf .contract && git clone --depth 1 --branch {{contract_tag}} https://github.com/aoprisan/agent-contract .contract
    roc build examples/invoicing/main.roc --output=invoicing
    AGENT_CONTRACT_AUTO_APPROVE=1 ./invoicing & echo $! > .example.pid
    sleep 1
    hurl --test --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) .contract/tests/*.hurl; status=$?; kill $(cat .example.pid); exit $status
