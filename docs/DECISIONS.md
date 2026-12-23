# Decisions

Newest first: date, decision, why.

- 2026-12-23: `examples/economy` (`docs/economy.md`) and what it needed. bifrost is pinned at
  `026cbcd`, a commit after v0.11.1, for its scheduled ops, group commit, MCP 2026-07-28 and
  the credential check's fix; move the pin to its next release tag.
  - `Op.every`: bifrost's scheduled ops. `load` still sees only the input; giving it a
    clock would have changed every op's signature. The host resolves "now" in a condition
    (`Query.lte_now`) and tells `decide` the same instant (`loaded.now_ms`).
  - `Query.refs` and `Query.gt_loaded` read what an earlier query loaded. The alternative, a
    second round of `load` that sees rows, would run app code between reads and need a new
    entrypoint; following a stored id covers what the economy needed. The price: a row must
    hold the ids it will be asked about.
  - `Query.sums` counts and adds up in the store, because checking a million entries in
    `decide` would mean loading them.
  - `call --as SUBJECT`: ops with `Op.auth` can be called from the command line too. Whoever can
    run it can open the database file anyway.
  - `Maybe`: Roc's optional fields leave a member out; an API that promises `null` needs a
    type for it. Not a `Try`, whose encoding is already a tag.
  - Compiler (`nightly-2026-12-15-ab2d50c`), both a crash of `roc build` in monotyping
    while `roc check` passes: a generic function that takes a parameterised alias
    (`Found(row) : Try(row, [NotFound])`; write the `Try` out, with `_none` for the error),
    and in two ops a wallet as `Try(row, [NotFound])` beside the same row type in a `List`
    (load both with `Query.refs`).
  - Compiler: `{ running }` with one field is a block, not a record, so an effect got a
    number; write `{ running: running }`. The host refuses such a row ("not an object").
  - A `revoke_credentials` beside new credentials for its subject runs once, before the first of
    them. One decided only after they were issued is a 500: the store can no longer tell old
    from new, and skipping it would leave the old tokens good without a word.
- 2026-12-23: CI and the release take Zig from one of its community mirrors
  (`scripts/fetch-zig.sh`) and cache it. ziglang.org did not answer for over 15 minutes, and
  nothing could be tested or released. Which bytes are used does not change: the script and then
  Blueprint check them against `Blueprint.lock`. ziglang.org is still asked when no mirror has them.
- 2026-12-23: Version 0.8.1 pins bifrost `v0.11.1`. A good token was answered 401 now and then,
  because the check did not wait for the database's write lock. A token that cannot be checked is
  now a 500 with `retryable` true.
- 2026-12-23: Version 0.8.0 pins bifrost's release tag `v0.11.0`. It keeps compiled SQL statements
  and goes over big bodies fewer times, so small calls take 15 to 40% less time (bifrost's
  `docs/bench.md`). Nothing in the wire format or the database changed.
- 2026-12-23: What the Garden game's multiplayer server needed (aoprisan/garden,
  `server-galdr/`). `examples/checkout` uses all of it, checked by `just services-check`.
  - `Service.multipart`, `Service.secret_query`: Pl@ntNet takes a photograph as a file part
    and its key in the URL. The host adds the key when it starts, escaped, so it is in no
    trace or log.
  - `Service.answer_failures`: an identification that cannot be had is an answer for the
    player, with its own status, not a 500 to retry. Not the default, because rolling back
    and retrying with the same key is what keeps a charge single.
  - `Service.geoip`: a country by address. The file has 700,000 ranges, so it is looked up in
    the host and not in Roc, and as a service, so that a trace holds the answer.
  - `Op.operator` and `<app> call`: loading data and changing settings on the server's
    machine, as bifrost's `runWith` has it. No route, MCP tool or discovery entry (rule
    operator-only). Without `--key` each call has a new key: bifrost derives it from the body,
    and loading the same file a second time did nothing.
  - `loaded.now_ms`, beside `now`: offers, swaps and gifts are ordered and expire by the
    millisecond, and `now` has whole seconds. Ops and sources both have it.
  - A request to a service over 64 KiB is traced as its size and hash, as bifrost traces big
    inputs: a player's photograph must not stay in the database of a call that failed.

- 2026-12-23: bifrost is pinned to its release tag `v0.10.0`, which has the same files (and
  package hash) as the commit pinned before it.
- 2026-12-22: `Any`, and JSON names Roc cannot spell.
  - `Any` is a type for a JSON value of any shape, in inputs, outputs and rows. Its schema is
    `{}`, numbers keep their text, and more than 64 levels are refused.
  - `Op.rename(op, "vat_id", "vat-id")` and `Service.rename` give a field another name in JSON,
    at any depth. The host renames (`host/src/names.zig`): Roc sees only names it can spell,
    and schemas, error pointers and the wire only the others. Rows keep Roc's names. A name
    that starts with `_`, or is `untrusted`, is refused (rule rename-field).
  - Not renamed: live messages (`reply`, `notify`, `publish`), source events, and the detail
    of a domain error.
- 2026-12-22: Ops that only read run beside other calls (`Route.reads_only`; bifrost's
  decisions give the design), so Roc code runs on several threads. That is safe: Roc counts
  references with atomic instructions (seen in the machine code), constants are not counted,
  the host's allocator is thread-safe, and ops have no state. `just readers-check` checks
  answers while 12 readers and a writer run.
- 2026-12-22: Windows as `x64mingw`, not `x64win`: SQLite needs the C headers Zig ships for
  MinGW only. The C runtime and import libraries are built by Zig itself from the sources it
  carries (`host/tools/mingw_inputs.zig`), so `link-inputs.lock.json` stays the template's.
  norn does not build for Windows, so `<app> sim` refuses there. CI builds the app on Linux
  and runs it on Windows (`tests/smoke.py`).
- 2026-12-22: Bundles are reproducible (`docs/release.md`).
- 2026-12-22: What limits a server (bifrost pinned at `494e524`; its `docs/bench.md` has the
  numbers, for ops in Zig). A call's trace is written out after it lets go of the store.
  An op that reads a whole table stops the others while it reads, also as a job: use
  `Query.page` with an index, and `Op.trace` for one that must read much.
- 2026-12-22: A token and what it opened (bifrost pinned at `acc0f6c`, whose decisions give the
  reasons). `Effect.revoke_credentials` closes the subject's live connections, the trace of an
  anonymous call that answers a token is its subject's, no trace holds a valid token, and a
  commit token works for its caller only. Checked by `just accounts-check`.
- 2026-12-22: Calls are answered once their writes are on the disk (bifrost pinned at
  `197ed11`; `GALDR_DURABLE_WRITES=off` for a slow disk). A plan's commit cut off by a crash
  can be sent again with its key: it answered 410, though the charge may have happened.
- 2026-12-22: `approvals approve` leaves the call to the running server (bifrost pinned at
  `3cbcee1`, whose decisions give the reasons). The command needs the services' secrets only
  when no server runs. A call that failed for a passing reason can be approved again.
- 2026-12-22: bifrost pinned at `cfb41d3`, which exits when told to stop while a job waits for a
  service (it did not), and gives up a job during which the server died three times.
  `just services-check` now stops the server during a charge.
- 2026-12-22: Operating a server (`docs/deployment.md`, `just operate-check`; bifrost pinned
  at `2af6880`). `GALDR_ADDRESS`, because the host only listened on 127.0.0.1 and so could
  not serve from a container; `GALDR_PUBLIC_URL`; `GALDR_CALLER`, because behind a proxy
  every client shared one cost budget; `GALDR_METRICS_TOKEN`, with no way to serve metrics
  without a token, because they tell who reads them which ops are used.
- 2026-12-22: Migrations (`Migration.define`, `docs/migrations.md`): a pure function from an
  old row to a new one, run by bifrost before the server starts, through a sixth entrypoint
  `roc_migrate`. Its order across tables matters, so it is one list the app exports, and not
  part of an op. **Breaking:** an app must now export `migrations` (`[]` for none) and name it
  in its `app` header. `roc_platform_abi.zig` got the new entrypoint by hand, in the form
  `just glue` gives the others, because no Roc source checkout was at hand.
- 2026-12-22: Other requests go on while an outside service answers (bifrost pinned at
  `8925546`, whose decisions and `docs/bench.md` give the reasons and numbers). `load` and
  `decide` run again after each answer, which pure functions allow; the service is still
  called once. Rows the op loaded or wrote stay claimed until it ends, so two payments of
  one order charge once. `approvals approve` runs beside the server and keeps the database
  lock instead.
- 2026-12-22: `Query.page` loads one page of a table's rows, filtered, ordered and with
  the next cursor, and `Op.index` declares the indexes that keep it fast. bifrost is
  pinned at `5ccedde`, which has both underneath.
  - `Query.find` and `find_mine` used to filter the table's first 10,000 rows in the
    host, so in a larger table they missed matches without a word (a duplicate VAT code,
    say). The store now does the filtering; the 10,000 limits what they load.
  - An index is declared on the op whose query needs it, like `Op.calls`, so existing
    apps compile unchanged. Ops may repeat one; the host joins them by table.
  - The conditions are called `filter` because `where` is a Roc keyword. A condition's
    value is any `Str`, number or `Bool`; `eq_given` takes an optional input field.
  - A cursor of `Query.page` is opaque text the host checks: a wrong one answers 400 at
    `/cursor`, where `Page.of` starts over. `invoice.list` changed to it, so its old
    cursors (the last invoice's id) answer that 400. `Page.of` stays for rows `decide`
    filters itself.
- 2026-12-22: bifrost is pinned at `cc52d60` (aoprisan/bifrost#28), still by commit until
  its next tag. Two things change for apps:
  - The trace, replay record, job and approval of a call made with a credential are
    served to the same member only; others get a 404. Reading one with `curl`, for
    `<app> replay` say, now needs that call's token. `<app> jobs` and `approvals` still
    show everything.
  - Finished calls are forgotten after 30 days, so a key sent again later makes a new
    call. `GALDR_RETRY_DAYS` changes that (0: forever). It is an environment variable, not
    app code, like the other server limits.
- 2026-12-22: Outside services are declared in Roc and called by the host
  (`Service.http`, `Op.calls`, `docs/services.md`).
  - They hang on ops, not on a third list in the app header, so existing apps compile
    unchanged and each op can reach only what it lists.
  - A refusal (4xx, 3xx) is an answer, `Err({ status, body })`: only the app knows what a
    declined card means. An outage is not: rolling back and retrying with the same key is
    always right, so `decide` never sees one.
  - `decide` now runs in rounds, not two phases: it repeats the calls made and may add
    more. With all calls named up front, a declined charge would still mail a receipt.
    Apps written for two phases behave as before.
  - A plan and `<app> sim` use the declared `planned` body. Secrets are read at startup by
    the host; a missing one stops it, rather than failing the first payment.
  - The `mail.send` and `payments.transfer` fakes stay for the contract's reference app.
    An op that relies on them is named in a warning at startup, and a fake never answers
    for a service the app declares.
- 2026-12-22: `<app> sim` (`host/src/sim.zig`, `docs/simulation.md`) runs the app, its
  server and its clients in a norn world. It is a subcommand of every app, like
  `replay`, not a separate package as in bifrost: a Roc author has no Zig build to add
  a test to, and only the linked binary has the app's Roc code. It costs about 370 KB.
  The checks come from the contract, not from the scenario; "exactly once" is checked by
  comparing record ids with a fault-free run, which works because ids derive from the
  idempotency key. norn is pinned by its tag `v0.2.0`. It declares Zig 0.17.1, for its
  own tests; Zig does not enforce that on dependencies, and the simulations give the
  same digests on 0.17.0 and 0.17.1, so the host stays on the template's 0.17.0.
  bifrost is pinned by commit (then `152fbd3`) until its next tag, for `Store.afterCrash` and
  for jobs that finish after a restart.
- 2026-12-16: Sources, live topics and quiet reads on bifrost 0.8.0 (M14 to M17,
  `docs/feeds.md` section 0). Deviations from the design in that document:
  `on_event` returns `List(Effect)`, not a `Try`: a source has no caller to answer,
  so a failure is an empty list (or a `put` of an error row); the host still records a
  Roc-side failure in the source's ring at `/_agent/sources/{name}`. `every` is a `U64`
  in milliseconds (0: none) rather than `Some(ms)`. Memory tables are declared by the
  source that writes them (`memory: ["quote"]`), not by an `Op.define` table list,
  since ops declare no tables. The adapters live in one file, `host/src/sources.zig`.
  `galdr replay` does not rerun a source event yet; the ring keeps each event and what
  came of it. `roc_ingest_load` / `roc_ingest` were added to
  `host/src/roc_platform_abi.zig` by hand in the glue's format: `just glue` needs
  `ROC_SRC`, which this session lacks; regenerate it when available. The
  `/_agent/sources/{name}` document is served by a host route with a REST binding and
  `live = true`, so bifrost keeps it out of `/op`, MCP and discovery without a change
  there. Zig 0.17's threaded `Io` panics on a connect timeout, so the adapters race
  connect (and reads that must not hang: `stale_ms`, MQTT keepalive) against a sleep,
  as bifrost's `Task.connect` / `Task.within` do; `bifrost_host` cannot reach those.
  Live-channel ops (`Op.live_command`, `Op.live_connect`) are read-only (rule
  live-op-read-only, checked by `Op.check`) and the only ops that may return
  `subscribe`, `unsubscribe` and `reply` (rule live-effects, checked by the host);
  their subscriptions are applied as the op runs and listed by `Query.topics`.
  An op's output may be a list (a bare JSON array); the schema and the REST answer
  follow, and `examples/quotes` serves two.
- 2026-12-16: Adapter packages (feeds.md section 2, option 2) are not built. The
  generic adapters carry a septar-shaped app: `examples/quotes` runs on `fake-ticks`
  and `mqtt`, and IBKR's TWS protocol is 4-byte length frames of NUL-separated text
  after an unframed `API\0` greeting, which `tcp-frames` carries (`framing:
  "length"`, `hello`); the decoding is Roc string work in `on_event`. Linking an
  app-chosen Zig package would split the one platform bundle per release, which costs
  every app for the benefit of one. Revisit when an app needs a protocol the generic
  adapters cannot carry (binary payloads, TLS to the source, a vendor SDK).
- 2026-12-16: App backends on bifrost 0.7.0 (`docs/rest-bindings.md` section 8). The
  host's `_caller` and `_request` input members move into `loaded.caller` and
  `loaded.request` before `load` and `decide` run, because a Roc op's input type is
  strict and its schema is published; `load` sees only the input, so the caller's rows
  are loaded by `Query.mine` / `Query.find_mine`, which the host fills in. Request
  headers reach Roc as a list of `{name, value}`, since a record cannot have open
  keys. Credential issue is a two-phase effect like `Effect.external` (the token is in
  `loaded.external.credential_issue`) so `decide` stays pure. `Op.auth` is a
  descriptor member (as in bifrost); the request context is host-only, sent in a
  top-level `context` list of `roc_describe`. Serve options come from environment
  variables (`GALDR_CORS_ORIGINS`, `GALDR_LIVE_PATH`, `GALDR_MAX_BODY`,
  `GALDR_CONTEXT_HEADERS`, `GALDR_TRUSTED_PROXIES`, `GALDR_TRANSPORT`). Roc 0.1
  quirks met on the way: a one-field record shorthand `{ subject }` inside a tag
  is read as the bare value, so write `{ subject: subject }`; method chaining on
  `Op.define(...)` does not resolve, so the builders nest. Record update
  (`{ ..op, field }`) works and replaced the hand-copied records in `Op.roc`.

- 2026-12-16: REST routes (`Op.http`, `docs/rest-bindings.md`), an extension beyond
  agent-contract, on bifrost 0.6.0 (`host.rest`). The binding stays out of the op
  descriptor, which the contract keeps closed: `roc_describe` sends it in a separate
  top-level `http` list, as it does `no_auto_approve`. The binding rules run in the
  host at startup through bifrost's `host.rest.check` and `host.rest.duplicate`, not
  in Roc's `Op.check`, so galdr and bifrost report the same rule names from the same
  code; a violation is a contract problem and the host refuses to serve. Field kinds
  for path and query conversion come from the input schema. The builders take
  separate calls (`Op.http_status`, `Op.http_location`, `Op.http_key_optional`,
  `Op.http_error`) instead of one record with optional fields, matching `Op.job` and
  `Op.cost`. Domain errors stay 422 unless `Op.http_error` maps them.
- 2026-12-16: M11, `Money` effects. Money moves through an outside service, so it uses
  the External machinery: bifrost's new `Tx.money` (aoprisan/bifrost#17, version 0.5.0)
  is `Tx.external` with the call listed as a `money` effect in plans and traces and
  marked `"money": true` in records. `Effect.money(amount_cents, currency, to)` keeps
  its shape (no service name in Roc): the host sends every Money effect to one service,
  `payments.transfer`, with `{amount_cents, currency, to}`, and the second decide gets
  `loaded.external.payments_transfer` (`{payment_id}`), as External responses arrive.
  The op declares `Money`, so bifrost's gate holds a live call for a human (or
  auto-approve) before anything moves; plan mode moves nothing (`pay_planned`).
  `payments.transfer` is a fake in `host/src/outside.zig` (`pay_` + 16 hex digits of
  Wyhash(key)). The host rejects a Money effect without a positive `amount_cents`, a
  `currency` and a `to`; the 501 for Money is gone.
- 2026-12-16: The Money example is a second app, `examples/refunds` (`invoice.record`,
  `invoice.get`, `invoice.refund`), not an op in `examples/invoicing`: the contract
  suite counts the reference app's ops (02-discovery and 02-mcp expect exactly ten),
  so the reference app stays the contract's. `just refunds-check` (part of `just
  test`) runs it end to end without auto-approve: plan, gate, approval through
  `refunds approvals`, one payment, the trace's money effect, and replay. A second
  refund of a refunded invoice answers `already_refunded` before the gate: bifrost
  decides in plan mode first, and a domain error needs no approval.
- 2026-12-16: galdr pins bifrost by the merge commit of aoprisan/bifrost#17 (`1ef9291`,
  package 0.5.0) until the `v0.5.0` tag exists: this session's git proxy does not
  push tags. The package hash is the tag's, so moving the pin to the tag changes only
  the URL.
- 2026-12-16: M10, checks in the published input schemas. A `Check` now carries its JSON
  Schema keywords next to its outcome, and `Op.define` finds them by running the op's
  `checks` on a sample input: Codec's schema mode already builds a value as it walks
  the type (strings empty, numbers 0), with every optional field present and one item
  per list, so every check is reached. The keywords are written in during the schema
  pass at the value's JSON Pointer; list items are pointed to as `/0`, the index a
  check on the one-item sample uses. A check's keyword replaces a type default
  (`minimum` 0 for unsigned integers). Limits: a check whose presence depends on input
  values (other than `when_present` and `each`) is published as it applies to the
  sample, and a check on a path the sample does not have (`/lines/3`) is not
  published; the server still enforces both. The host and bifrost are unchanged.
- 2026-12-16: M9, agent-contract v0.3.0 on bifrost `v0.3.0`. **External effects use a
  two-phase decide.** `decide` returns `Effect.external(service, request)`; the host
  makes each call through `Tx.external` and runs `decide` again with the responses in
  `loaded.external`, keyed by service name with `.` as `_` (`mail.send` ->
  `loaded.external.mail_send`; Roc field names cannot hold a dot). The op types that
  field as optional (`external ?: { mail_send : MailSent }`): the first phase sees it
  absent and its output is discarded; the second decision is the one applied, and it
  must name the same calls (service and request), or the call fails 500. The host,
  not Roc, fills nothing in: `decide` stays a pure function of `input` and `loaded`
  (ground rule 4), so replay reruns both phases from the record. How it meets the
  rest of the contract:
  - Plan mode: `Tx.external` calls nothing and returns the service's planned response
    (`msg_planned` for `mail.send`), so the second phase decides on a placeholder and
    the plan shows the `external` effect. Committing such a plan does not apply its
    writes: bifrost re-runs the op live with the plan's input and key.
  - Traces: one call, one trace. `Tx.external` records each call (request and
    response) once; the first decide makes no call and leaves no record. The trace's
    decision is the second phase's. `galdr replay` gets the recorded responses back
    from `Tx.external`, so a send fixture replays `same` without a service.
  - Retries: the service key is bifrost's `ext_<hash>` of op, Idempotency-Key and
    position, and a retry with the same key is an idempotent replay anyway.
  The alternative, the host filling a placeholder in the output, was rejected: it puts
  output shaping in the host and a value in the result that `decide` never saw. Each
  op calls a service at most once (a second call to the same service is a 500), which
  keeps the `loaded.external` keys unique; lift it when an op needs two calls.
- 2026-12-16: Outside services live in the host (`host/src/outside.zig`), each with a
  planned response and a call. The only one is a fake `mail.send` that sends nothing
  and answers `msg_` plus 16 hex digits of Wyhash(key), as bifrost's reference fake
  does, so a retried call answers the same id. An unknown service is a 500 naming it.
  `Money` effects still answer 501.
- 2026-12-16: Cost is `Op.cost(op, units)`, a modifier like `Op.job`, adding `"cost"`
  to the descriptor; the host maps it onto `Route.cost`. The budget is deployment
  configuration, not app code: `GALDR_COST_BUDGET` (units per caller IP per hour),
  unset means unlimited. `just serve-and-hurl` and `just example` set 30, the
  contract's figure. Because 03-cost spends the whole budget, the suite recipe refuses
  to start when its port already answers (as bifrost's does).
- 2026-12-16: `Op.no_auto_approve(op)` marks a gated op that always waits for a human
  (bifrost's `App.auto_approve_except`), e.g. `invoice.delete`. It is host-only: the
  describe JSON lists such ops in a top-level `no_auto_approve`, not in the
  descriptor. On an op with no `Money` or `Irreversible` effect it is a contract
  problem, since there is no gate to keep shut.
- 2026-12-16: M8, agent-contract v0.2.0 on bifrost `v0.2.0`. Approvals and jobs are
  bifrost's, as the host owns the contract. galdr maps descriptors onto routes:
  `money` and `irreversible` classes become `gated_effects`, and `"job": true` becomes
  `Route.job`. galdr's own 501 for gated ops is gone. A human decides with `invoicing
  approvals [list [--all] | approve ID [REASON] | reject ID [REASON]]`; this is a CLI
  on the app binary, not an HTTP endpoint, because the contract leaves deciding to the
  server and an HTTP approve would let an agent approve its own call. The command runs
  against `GALDR_DB` while the server runs, and SQLite serialises the two processes.
- 2026-12-16: Jobs are declared with `Op.job(Op.define(...))`, not a new `define`
  field, so existing ops stay unchanged. The modifier adds `"job": true` to the
  descriptor. Before queuing a job, bifrost calls the route with `validate_only`;
  galdr then runs `load`, which parses and checks the input, and stops. Input errors
  come back at once, and domain errors (`customer_not_found`) arrive as the failed
  job's `response`, which the contract allows.
- 2026-12-16: `just approvals-check` covers the human side of the gate end to end,
  because the contract suite runs with auto-approve. It checks: gated, approve
  (reason untrusted), reject, no second decision, invoice states, and retries after
  each decision.
- 2026-12-16: Replay skips the approval gate. It re-runs the decision through
  bifrost's `execute`, so `AGENT_CONTRACT_AUTO_APPROVE` no longer matters there. A
  `job_started` record is not replayable (the handler only validated); the job's own
  run trace is. `examples/invoicing/fixtures/traces/invoice_totals_plan.json` covers
  the job op in plan mode.

- 2026-12-16: galdr v0.1.0 is published from `main` (`5f42d64`), without an SBOM. The
  template's `scripts/sbom.roc` reads the archive from `dist/`, and `just bundle` left it
  in its output dir. The failure sat in an `a && b` line, which `set -e` does not stop on.
  `just bundle` now stages the archive into `dist/` and fails when the SBOM is missing.
  v0.1.0 was not re-cut for this: bundles are not reproducible across machines, so a
  rebuild would publish a different archive under the same tag.

- 2026-12-16: bifrost is pinned to its release tag `v0.1.1` (`9051a4e`), not to a
  work-branch commit, so galdr v0.1.0 depends on released code. The tag contains the
  galdr fixes (aoprisan/bifrost#3) and the later bifrost-side work (aoprisan/bifrost#6:
  `listAfter`, MCP tool lookup by name, `ops_index` defaulting to an array). All of it is
  compatible with galdr's host, and `just test` passes on both the tag and `main`.

- 2026-12-16: M7 release flow. galdr reuses the template's `scripts/bundle.roc`,
  `scripts/sbom.roc` and their `src/Bundle.roc`/`src/Sbom.roc`, run by the template's
  tooling nightly (`roc-stable`, `nightly-2026-10-09-258ab27`) with basic-cli 0.25.0.
  There are three changes. `zig build` gets `--build-file host/build.zig`, because
  galdr's build.zig is under `host/`. `bundle_targets` drops x64win, because the host
  is not built for it (M3). The SBOM is named `galdr`.
- 2026-12-16: The release workflow does not use the template's `release-package` or
  roc-automation publish/docs-deploy steps. Those package example archives and a docs
  site that galdr does not have. galdr's gate is stronger for its purpose: the invoicing
  app is built from the bundle through its release URL, then must replay the fixtures and
  pass the whole contract suite before anything is published (`just bundle`,
  `docs/release.md`).
- 2026-12-16: The `roc-stable` entries in `Blueprint.lock` are copied verbatim from the
  template's lock, for the same proxy reason as the Zig entries.

- 2026-12-16: M6 replay uses bifrost_host's trace replay. It reads the replay record
  (`GET /_agent/trace/{id}/replay`), seeds an in-memory store with the records the call
  read, and runs the op again, through `load`, the queries and `decide`, with the
  recorded input, key, id seed and clock. galdr does not store its own `loaded` JSON:
  rebuilding it from the recorded reads also checks `load` and the query plumbing, and
  bifrost already records the reads. `invoicing replay <record>...` is the command (the
  app binary is the galdr host, so it is not a separate `galdr` executable).
- 2026-12-16: `now` in `loaded` comes from bifrost's `Call.now_ns` (one clock reading
  per call, recorded and reused on replay), not from the host's own clock read. Before
  this, a replay on another day would see a different `now`.
- 2026-12-16: Replay fixtures in `examples/invoicing/fixtures/traces/` are recorded from
  a real server (`just record-fixtures`), not written by hand, and `just test` replays
  them. Their ids derive from fixed idempotency keys, so re-recording gives a reviewable
  diff.
- 2026-12-16: Dev loop. Roc `nightly-2026-12-15-ab2d50c` has `roc build --watch` but no
  in-process hot code loading. `just dev` combines a watch build on the dev backend with
  a server restart on each new binary. Restarting loses nothing, because all state
  (records, plans, idempotency, traces) is in SQLite.
- 2026-12-16: M5 acceptance. `just test` runs the whole pinned suite (02-discovery,
  02-mcp, 03 to 09); `contract_passing` is gone.
- 2026-12-16: The contract gaps M5 found in `bifrost_host` were fixed there, not worked
  around in galdr, because the host owns the contract. Trace shape, traces for replays
  and refusals, `next_cursor`, `?fields`, `X-Agent-Budget`, MCP session ids, `_` tool
  names and the `_meta` idempotency key are on bifrost branch
  `claude/galdr-aarch64-zig0170`, which is upstream v0.1.0 merged with galdr's aarch64
  and Zig 0.17.0 fixes. That branch is proposed in aoprisan/bifrost#2, and galdr pins
  `93a623d`.
- 2026-12-16: Descriptors follow `schemas/op-descriptor.schema.json`: `input_schema` and
  `output_schema` (were `input`/`output`), and each error has a `title` (`Customer not
  found`, from its code). `/_agent/ops` is a JSON array of descriptors.
- 2026-12-16: OpenAPI 3.1, llms.txt, the A2A agent card and the MCP tool list are
  generated in Zig (`host/src/discovery.zig`) from the descriptors `roc_describe`
  returns, not in Roc. They are formatting of data the host already has. MCP tools are
  named with `_` (`invoice_create`), and their `inputSchema` is the descriptor's
  `input_schema`. A keyed op takes its key as `params._meta.idempotency_key`. The host
  refuses to serve two ops with the same tool name. `GALDR_APP_NAME` sets the app name
  shown in these documents.
- 2026-12-16: Untrusted text is the record `{ untrusted : Str }`, not an opaque nominal
  type (target-api open question 4). It encodes to the contract's `{"untrusted": "..."}`
  and parses back with the derived codecs, so no custom encoder is needed in Roc 0.1.
  `Codec`'s schema marks any record whose only field is `untrusted` with
  `"x-untrusted": true`. The reference app stores plain text and wraps it in its
  outputs (`customer.search` names, `invoice.get` line descriptions).
- 2026-12-16: Pagination is `Page.of(rows, id_of, cursor, limit)`. The cursor is the id
  of the last item returned, and rows come ordered by id. An unknown cursor starts from
  the beginning. An op returns `next_cursor : Str` as a top-level output field, `""` on
  the last page. The host moves a non-empty one into the envelope and removes the field
  from `data` and from the descriptor's `output_schema`. This keeps `decide`'s return
  type unchanged.
- 2026-12-15: M4 acceptance. The contract lives in `aoprisan/agents-web-framework` (its
  README calls it agent-contract); the justfile pins it by commit (`contract_ref`, no
  tags yet) and `just test` runs the suite files galdr passes (`contract_passing`: 03, 04,
  05). galdr's interim Hurl stand-ins are gone. `docs/agent-contract.md` is synced to the
  pinned commit. The suite runs its files in parallel against one server.
- 2026-12-15: Invoice numbers are `INV-` plus the invoice id's hex, not a sequence. A
  shared counter row is read by every `invoice.issue` plan, so issuing any invoice made
  every other open plan `plan_stale`, which failed 05 whenever 04 ran beside it. A
  sequence needs either a counter outside the plan's read set or numbers assigned at
  commit, which the contract's "commit returns the plan's data" rules out.
- 2026-12-15: `examples/invoicing` implements the full reference app (six ops). Optional
  input fields are Roc 0.1 optional fields (`vat_code ?: Str`): derived parsers leave them
  absent, and Codec's schema mode now finds them by probing (one pass per field, left
  out) so they are not `required`. Enums such as `currency` are `Str` plus
  `Check.one_of`: Codec cannot write a schema for a tag union, so a tag-union field would
  make the op's descriptor fail. The schemas do not yet carry the `checks` (lengths,
  ranges, enums); M5's discovery work decides how.
- 2026-12-15: `Op.define` takes `checks : input -> List(Check)` (module `Check`: `length`,
  `range`, `at_least`, `items`, `one_of`, `when_present`, `each`). The first failure is a
  400 `invalid_input` with the check's JSON Pointer, after parsing and before any query.
- 2026-12-15: `Op.NoErrors` (`[NoErrors]`) is the error type of an op with `errors: []`:
  the empty union still has no JSON encoder, and the reference app has two ops with no
  domain errors.
- 2026-12-15: `Effect.update(table, id, fields)` sets the given fields and keeps the
  rest; `update` and `delete` lost their `version`. Load, decide and apply share one
  serialised transaction, so a live call cannot act on a stale row, and plans get
  `plan_stale` from the rows their `Tx` read. `Query.all(key, table)` loads a whole table
  (up to 10 000 rows) for filters `find` cannot express.
- 2026-12-15: Ops declaring `money` or `irreversible` answer 501 `not_implemented` unless
  the host runs with `AGENT_CONTRACT_AUTO_APPROVE=1`: the contract's 202 approval flow
  does not exist yet (M5). The conformance suite sets the variable.
- 2026-12-15: The host's CLI: no argument serves (`PORT`, default 8080; `GALDR_DB`,
  default `app.sqlite`); `--describe` prints the descriptors; `--check-host` runs every
  op once through the real Roc entrypoints under a leak-checking allocator. It found no
  leak with the host handing its argument strings to Roc and releasing only the result,
  so entrypoints take ownership of their arguments, as hosted functions do.
- 2026-12-15: Effects. Every effect's class is checked against the op's declared
  `effects` before any is applied; a mismatch is a 500 `internal` whose `detail` names the
  class to add. Insert/Update/Delete go through bifrost_host's `Tx`, so they share the
  request's SQLite transaction and are only recorded in plan mode. `External` and `Money`
  effects answer 501 `not_implemented` until approvals and jobs exist.
- 2026-12-15: `loaded` as the host builds it: a `by_id` query gives `{"Ok": row}` or
  `{"Err": "NotFound"}`; a `find` gives the rows whose field equals the value as a string
  (committed rows only, scanning at most 10 000). The host adds `idempotency_key` (`""`
  without one) and `now` (request time, RFC 3339 UTC). `loaded` is parsed leniently, so a
  type names only the fields it needs; input stays strict.
- 2026-12-15: bifrost_host's `Route.call` is a plain function pointer with no context, so
  the host gives each op one of 256 comptime trampolines indexing the op table built from
  `roc_describe`. An app with more ops is refused at startup.
- 2026-12-15: bifrost_host pin bumped to `65d1d85` (branch `claude/galdr-aarch64-zig0170`):
  bifrost's M4 plus the aarch64 `SQLITE_TRANSIENT` fix and `minimum_zig_version = 0.17.0`.
  All six release targets build again (`arm64musl`, `arm64v1musl`, `arm64mac`, `x64musl`,
  `x64v1musl`, `x64mac`). This supersedes the aarch64 entry below.
- 2026-12-15: M3, Zig alignment. The design assumed bifrost_host targets Zig 0.16. By
  now bifrost (branch `claude/sharp-bell-1wjfen`, commit `a9c66ca`) targets 0.17.1, and
  its 35 tests pass unchanged on 0.17.0. galdr therefore stays on the template's 0.17.0
  and depends on `bifrost_host` as a Zig package (`git+https` URL pinned by commit and
  hash in `host/build.zig.zon`). Nothing is vendored. Zig 0.17.0 does not enforce
  bifrost's declared `minimum_zig_version = 0.17.1`. The fixes galdr needs from bifrost
  are in `docs/bifrost-coordination.md`.
- 2026-12-15: The host imports `bifrost_host` into every target build and the host test
  module. Until M4 serves HTTP, `invoicing --check-host` answers one request through
  `App.handle` on an in-memory SQLite store, and `just test` runs it. That proves
  bifrost_host, httpz and SQLite link into a Roc-built executable.
- 2026-12-15: `x64win` is no longer a galdr target. bifrost_host compiles SQLite's C
  source, which needs libc headers that Zig lacks for x86_64-windows-msvc, the ABI of the
  template's Windows linker inputs.
- 2026-12-15: The aarch64 targets (`arm64musl`, `arm64v1musl`, `arm64mac`) do not build
  until bifrost fixes `SQLITE_TRANSIENT` alignment (patch in
  `docs/bifrost-coordination.md`, verified to fix all three). `just check`/`just test`
  build only the native x86_64 host and pass; `blueprint run build-release` fails on aarch64
  until the pin is bumped.
- 2026-12-15: `roc build` takes `--output=path`, not `--output path`; the conformance
  recipe is fixed.
- 2026-12-15: M2, open question 1. Roc 0.1 derives parsers and encoders for every type from
  a *format*'s methods (`a.parser_for(format)`, `a.encoder_for(format)`). Output is encoded
  with the builtin `Json.to_str`. Input and loaded data are parsed by galdr's own format,
  `Codec`, not `Json.parse`, for three reasons: (1) a generic function cannot constrain
  one type variable's `parser_for` at two formats, so `Op.define` could not both
  `Json.parse` the input and walk its type for a schema; (2) the builtin JSON state type
  is private, so a format cannot delegate to it; (3) `Json.parse` silently skips unknown
  fields and reports no path. `Codec` has a `Parse` mode (strict JSON, closed records,
  JSON Pointer errors) and a `Schema` mode, in which the derived parser runs on no input and
  each value emits its JSON Schema. Descriptors' schemas therefore come from the types.
  Tag unions parse but have no schema yet; `Op.check` reports such ops.
- 2026-12-15: The descriptor shape is galdr's reading of agent-contract section 1, since
  the agent-contract repository (and its op-descriptor schema) was not reachable from the
  build session: `{name, doc, input, output, errors: [{code, next: [{op, why}]}], effects,
  idempotency}`. `roc_describe` wraps them as `{galdr, agent_contract, ops, problems}`;
  `problems` (from `Op.check`) must be empty before the host serves. Align with
  `schemas/op-descriptor.schema.json` once it is available.
- 2026-12-15: `Op.define` takes an `errors` list besides `next`. The descriptor must list
  every error, and Roc cannot enumerate a tag union's tags. The compiler ties `errors`
  and `next` to `decide`'s error type, but cannot check that `errors` is exhaustive.
- 2026-12-15: An op's error type needs at least one tag: the empty union `[]` has no JSON
  encoder on this nightly.
- 2026-12-15: The idempotency key reaches `decide` as `loaded.idempotency_key` (with
  `loaded.now`), not as an input field. The contract sends it as the `Idempotency-Key`
  header, and closed input schemas would otherwise make callers send it twice.
- 2026-12-15: `Try.ok_or` is `with_default` in Roc 0.1; the README example now uses
  `map_err(|_| CustomerNotFound)?`. A record field holding a function is called as
  `(record.field)(arg)`: `record.field(arg)` is a method call.
- 2026-12-15: `Id.derive(prefix, key)` is `prefix_` + the first 16 hex digits of
  SHA-256(`prefix:key`), using the builtin `Crypto.SHA256`.
- 2026-12-15: The reference app spec (`agent-contract/reference-app/invoicing.md`) was not
  reachable either; the invoicing example has `customer.create`, `customer.search` and
  `invoice.create`, inferred from target-api's `next` hints. Revisit when it is available.
- 2026-12-15: M1 layout. The template's Zig sources live in `host/` and build with
  `zig build --build-file host/build.zig` (blueprint tasks have no working-directory
  option). `host/build.zig` stages libraries into `../platform/targets` and runs the
  linker-input tool from the repository root, where `link-inputs.lock.json` stays.
  `platform/targets/` and `.zig-cache/` are build output, as in the template.
- 2026-12-15: `host/src/roc_platform_abi.zig` is generated by `roc glue` with `ZigGlue.roc`
  from roc-lang/roc at `ab2d50c`, the pinned nightly, not copied from the template: the
  template's file predates that nightly (`roc_alloc` now returns a non-null pointer, and
  erased callables gained fields). Regenerate with `just glue` after any header change.
- 2026-12-15: A provided `{} -> Str` (`describe_for_host`) compiles to a zero-argument C
  function, `roc_describe() RocStr`; `Str, Str -> Str` takes two `RocStr` by value. The
  host owns and must `decref` each returned `RocStr`.
- 2026-12-15: `Blueprint.lock` holds only the five Zig 0.17.0 entries, copied verbatim
  (urls, sizes, sha256) from the template's lock: `blueprint update` could not download
  through the sandbox proxy. Run `blueprint update` on an unrestricted machine to
  regenerate it; the digests should not change.
- 2026-12-15: `Op`, `Query`, `Effect` and `Id` are M1 placeholders so the target header
  compiles; `roc_load`/`roc_decide` return a `not implemented` error JSON until M2.
- 2026-12-15: The starter `.gitignore` entry `invoicing` also hid `examples/invoicing/`;
  it is now `/invoicing` (the built binary only).
- 2026-12-15: M0 pinned Roc `nightly-2026-12-15-ab2d50c` (`.roc-version`) with
  roc-blueprint 0.13.0 and Zig 0.17.0, against template commit `233ec7a`. With these,
  `roc examples/hello_world/main.roc` in `vendor/template` prints `Hello, World!`.
  CI installs the same pair with the template's own `setup-roc`/`setup-blueprint` actions.
- 2026-12-15: Build on `roc-platform-template-zig` (Roc 0.1, Zig 0.17, roc-blueprint)
  rather than a hand-made host, so linker inputs and releases follow upstream.
- 2026-12-15: Only JSON strings cross the Roc/Zig boundary until the flat host ABI
  settles. Costs some speed; buys a stable, debuggable interface.
- 2026-12-15: The platform has no hosted effects. All I/O is described as `Effect`
  data and applied by the host.

## 2026-12-21 — Bifrost v0.9.0 and the optional Ledger example

The host now pins Bifrost v0.9.0 by tag and package hash. The native host
build accepts `-Dledger=/absolute/path/to/site.zig` for the invoicing
example. The module supplies public files through `ServeOptions.site`.
Roc entry points and effects stay unchanged. Normal builds and platform
bundles omit the site. The Elm sources live in the Bifrost checkout.
