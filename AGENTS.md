# AGENTS.md: galdr

You are building galdr, an agent-native web platform for **Roc 0.1** with a **Zig** host.
Read `docs/target-api.md` (the design) and `docs/agent-contract.md` (the wire contract)
first. The agent-contract Hurl suite is the acceptance test.

## Architecture

```
platform/          Roc side: main.roc (header, no hosted effects), Op.roc, Query.roc,
                   Effect.roc, Id.roc, Maybe.roc, Migration.roc; internal Codec.roc (JSON parse + schemas), JsonText.roc
host/              Zig side: built from roc-platform-template-zig, imports bifrost_host
                   outside.zig: HTTP services (docs/services.md); sim.zig: `<app> sim`, the app under norn (docs/simulation.md)
examples/invoicing the reference app from reference-app/invoicing.md in the contract repo
examples/refunds   a small app for Money effects (invoice.refund)
examples/accounts  a small app for accounts, request context, raw bodies and the live channel
examples/quotes    a septar-shaped quote relay: sources, live topics, quiet reads
examples/checkout  outside services: a charge, then receipts (docs/services.md)
examples/economy   a game's economy with fehu-economy's API: scheduled and operator ops (docs/economy.md)
examples/*/sim.json the scenario each example is simulated with
scripts/           helper .roc scripts (blueprint style), schema/codec generation if needed
```

## Ground rules

1. **No hosted effects.** `platform/main.roc` keeps `hosted {}` empty. Any feature that
   seems to need one becomes an `Effect` tag the host applies instead. Never add a
   `!` function to the platform's exposed modules.
2. **Only `Str` crosses the boundary** until the host ABI is stable: JSON in, JSON out
   (see target-api section 1).
3. **The host owns the contract.** Schema checks, idempotency, plan/commit, traces, MCP and
   discovery live in Zig and come from `bifrost_host`. Roc code only loads and decides.
4. **Determinism.** `decide` gets everything it needs in `loaded`; ids come from
   `Id.derive(prefix, idempotency_key)`, time from a `now` field the host puts in `loaded`.
5. **Follow the template's toolchain.** Roc nightly + roc-blueprint + the Zig version the
   template pins (0.17.0 as of 2026-12-15). Do not hand-roll the linker inputs.
6. Record every compiler-forced change to the design in `docs/DECISIONS.md`.

## The loop

| Command | Does |
| --- | --- |
| `just bootstrap` | Clones roc-platform-template-zig into `vendor/template` (reference) and fetches the locked linker inputs (once). |
| `just check` | `roc check` on the platform and examples, then builds the native host (`blueprint run build-host`). |
| `just test` | Roc `expect` tests, Zig host tests, and runs the invoicing app. |
| `just glue` | Regenerates `host/src/roc_platform_abi.zig` after a platform header change (needs `ROC_SRC`). |
| `just example` | Runs the invoicing app on :8080. |
| `just dev` | Rebuilds on save and restarts the app on :8080 (`docs/dev-loop.md`). |
| `just record-fixtures` | Re-records the replay fixtures from a fresh server. |
| `just approvals-check PORT` | Runs the human-approval gate end to end (part of `just test`). |
| `just rest` | Runs `tests/rest.hurl` (the invoicing app's REST routes) on a fresh server (part of `just test`). |
| `just accounts-check PORT` | Runs `examples/accounts` (credentials, request context, raw bodies, the live channel) end to end on both transports (part of `just test`). |
| `just quotes-check PORT` | Runs `examples/quotes` (sources, an MQTT sink against a fake broker, live topics, quiet reads, SIGTERM) on both transports (part of `just test`). |
| `just services-check PORT` | Runs `examples/checkout` against fake payment and mail services on both transports (part of `just test`). |
| `just economy-check PORT` | Runs `examples/economy` on both transports: rules, races, the answers of fehu's Rust server, kills (part of `just test`; `just economy` on an optimized build). |
| `just readers-check PORT` | Roc ops on several threads: 12 readers beside a writer, every answer checked (part of `just test`). |
| `just bench` | bifrost's benchmark on `bench/main.roc`, from the bifrost checkout next to this one (about 8 minutes, alone on the machine). |
| `just refunds-check PORT` | Runs a `Money` effect end to end on `examples/refunds` (part of `just test`). |
| `just migrate-check PORT` | Starts `examples/refunds` on a database in its first shape (part of `just test`). |
| `just operate-check PORT` | Health, metrics, a backup under writes, a kill and a restore on both transports (part of `just test`). |
| `just sim [SEEDS]` | Runs every example in a simulated world with faults and server kills (`docs/simulation.md`; 100 seeds each in `just test`). |
| `just stack` | Tests the bifrost and norn checkouts next to this one, then simulates every example on them instead of the pins. |
| `just bundle` | Builds the release platform bundle and gates it (`docs/release.md`). |
| `just conformance` | Runs the whole agent-contract suite (aoprisan/agents-web-framework, pinned in the justfile) against it. |

## Milestones

- [x] **M0: template up.** `just bootstrap`, then follow the template README until
      `roc examples/hello_world/main.roc` prints `Hello, World!` from `vendor/template`.
      Write the exact Roc nightly tag into `.roc-version`.
- [x] **M1: pure platform.** Copy the template's host and platform into `host/` and
      `platform/`. Replace the header with the one in target-api section 1 (`hosted {}`
      empty) and export `roc_describe` returning a constant JSON string. The host prints it.
- [x] **M2: Op.define.** Implement `Op`, `Query`, `Effect`, `Id`. Resolve open question 1
      (JSON codecs). `roc_describe` returns real descriptors for the invoicing ops.
- [x] **M3: Zig version alignment.** bifrost_host declares Zig 0.17.0 as its minimum and
      builds on the template's 0.17.0 for all six targets; the host depends on it by pinned
      commit and `--check-host` runs `App.handle` from the Roc-built binary. The one open
      ask for bifrost (a stable tag) is in `docs/bifrost-coordination.md`.
- [x] **M4: serve.** Host wires `bifrost_host` transport and store to `roc_load` /
      `roc_decide`, applies effects in one SQLite transaction, enforces effect classes.
      `04-errors.hurl` and `05-plan-commit.hurl` pass (and `03-envelope.hurl`); `just test`
      runs them from the pinned suite.
- [x] **M5: full contract.** Discovery, MCP, idempotency, untrusted text, traces.
      Whole suite passes (`just test` runs all nine files). The host-side fixes are in
      bifrost (aoprisan/bifrost#2, pinned by commit).
- [x] **M6: replay and hot reload.** `galdr replay <trace>` re-runs `decide` on a recorded
      trace; document the dev loop with the new compiler's hot code loading.
      `invoicing replay <record>...` and `just dev` (watch rebuild + restart: the pinned
      nightly has no in-process hot loading); see `docs/dev-loop.md`.
- [x] **M7: release.** Bundle the platform (`.tar.zst` with the template's release flow),
      publish on GitHub Releases, tag v0.1.0, add to roc-awesome.
      `just bundle` and `.github/workflows/release.yml` (`docs/release.md`); v0.1.0 is
      published. The roc-awesome entry is left to the maintainer (outside this repo).
- [x] **M8: contract v0.2.0.** Pin bifrost `v0.2.0` and agent-contract v0.2.0. Human
      approvals through bifrost's gate (`invoicing approvals`, `just approvals-check`),
      jobs (`Op.job`, `invoice.totals`, `invoicing jobs`). The whole v0.2.0 suite passes
      (ten files, `02-jobs.hurl` included).
- [x] **M9: contract v0.3.0.** Pin bifrost `v0.3.0` and agent-contract v0.3.0. Ops that
      never auto-approve (`Op.no_auto_approve`, `invoice.delete`), cost budgets
      (`Op.cost`, `invoice.export`, `GALDR_COST_BUDGET`), and outside calls by two-phase
      decide (`Effect.external`, `invoice.send` through a fake `mail.send` in the host).
      The whole v0.3.0 suite passes (13 files).
- [x] **M10: checks in schemas.** An op's `checks` appear in its published input schema
      (`minLength`/`maxLength`, `minimum`/`maximum`, `minItems`/`maxItems`, `enum`), so
      discovery and MCP show the limits the server enforces.
- [x] **M11: money.** `Money` effects move money through the host's `payments.transfer`
      (a fake) with bifrost's `Tx.money` (aoprisan/bifrost#17), behind the approval gate,
      shown as `money` effects. Example `examples/refunds` (`invoice.refund`), checked end
      to end by `just refunds-check`.
- [x] **M12: REST routes.** `Op.http` (with `Op.http_status`, `Op.http_location`,
      `Op.http_key_optional`, `Op.http_error`) binds an op to a plain HTTP route served
      by bifrost's `host.rest` (0.6.0, pinned by commit); the host checks bindings at
      startup (rules `http-*`) and adds them to OpenAPI. Six invoicing routes;
      `tests/rest.hurl` runs in `just test` (`just rest`). See `docs/rest-bindings.md`.
- [x] **M13: app backends.** bifrost 0.7.0 (tag v0.7.0): `Op.auth`,
      `Op.request_context` / `Op.presence` (`loaded.caller`, `loaded.request`),
      `Query.mine` / `Query.find_mine`, `Effect.issue_credential` /
      `revoke_credentials` / `notify` / `notify_all`, `Op.http_body`,
      `Op.http_max_body`, CORS and the live channel from `GALDR_*` variables.
      `examples/accounts`; `just accounts-check` (in `just test`) runs it on both
      transports. See `docs/rest-bindings.md` section 8.
- [x] **M14: sources.** Pin bifrost 0.8.0 (tasks, `host.Feed`, memory tables,
      shutdown). `Source.define` with `roc_ingest_load` / `roc_ingest` (no hosted
      effects: host adapters do the I/O, Roc decides), `Effect.put` / `remove` / `send`,
      `every` ticks, rule source-effects, `/_agent/sources/{name}`; generic adapters
      `tcp-frames`, `websocket-json`, `http-poll`, `mqtt`, `fake-ticks`; memory tables
      declared per source. See `docs/feeds.md` section 0.
- [x] **M15: live topics.** `Op.live_command`, `Op.live_connect` (rule
      live-op-read-only), `Effect.subscribe` / `unsubscribe` / `reply` (rule
      live-effects), `Effect.publish`, `Query.topics`, `GALDR_LIVE_THROTTLE_MS`,
      `GALDR_LIVE_MAX_CONNECTIONS`.
- [x] **M16: quiet reads.** `GALDR_TRACE`, `Op.trace`, `GALDR_NOT_FOUND=rest`,
      SIGINT/SIGTERM shutdown, list outputs (a bare JSON array) allowed and tested.
- [x] **M17: examples/quotes.** A septar-shaped app on `fake-ticks` with an `mqtt` sink;
      `just quotes-check` on both transports (in `just test`). Adapter packages are not
      built: `docs/DECISIONS.md` (2026-12-16) says why and when to revisit. Version 0.6.0.
- [x] **M18: simulation.** `<app> sim <scenario.json>` runs the Roc app on bifrost's
      server inside a norn world (norn v0.2.0): clients retry through cuts, swarm faults
      and server kills, and the contract's guarantees are checked on every seed. All
      four examples have a scenario; `just sim-check` is in `just test` and also proves
      that a planted bug is found. `just stack` tests the three repositories together.
- [x] **M19: outside services.** `Service.http` and `Op.calls` declare real HTTP
      services: secrets from the environment, path and form encoding, timeouts, refusals
      as `Err`, outages as retryable failures. `Effect.external_as` (several calls to one
      service), `Effect.money_through`, and `decide` in rounds, so a call can depend on
      an earlier answer. `examples/checkout`, `just services-check`, `docs/services.md`.
- [x] **M20: private traces, bounded store.** bifrost `cc52d60`: traces, jobs and approvals of
      a call made with a credential are its caller's only, and finished calls are forgotten
      after `GALDR_RETRY_DAYS` (30). Checked by `just accounts-check` on both transports.
- [x] **M21: queries and indexes.** `Query.page` (conditions, order, cursor) and
      `Op.index`; `find` and `find_mine` search the whole table. `invoice.list` uses both.
      Checked by host tests, the contract suite, and a server started on an older database.
- [x] **M22: outside calls without the lock.** The server goes on while a service answers;
      rows the op uses stay claimed (`docs/services.md`). `just services-check` reads during
      a slow charge and pays one order twice at once.
- [x] **M23: migrations.** `Migration.define` and the app's `migrations` list change stored
      rows once, before the server starts; `<app> migrate [--dry-run]`
      (`docs/migrations.md`). `examples/refunds` has one; `just migrate-check`.
- [x] **M24: operations.** Metrics, `/_agent/health`, `GALDR_ADDRESS`, `GALDR_CALLER`,
      `GALDR_PUBLIC_URL` and `docs/deployment.md`; `just operate-check`.
- [x] **M25: any JSON and any name.** `Any`, `Op.rename`, `Service.rename`; both used by
      `examples/checkout`, checked by `just services-check`.
- [x] **M26: Windows, reproducible bundles, reads side by side.** Target `x64mingw`, run on
      Windows by CI (`tests/smoke.py`); `build-release` gives the same bytes on every x86-64
      Linux machine; ops that only read run beside the others (`just readers-check`);
      `just bench` measures Roc ops with bifrost's benchmark.
- [x] **M27: files, countries, operator ops.** `Service.multipart`, `Service.secret_query`,
      `Service.answer_failures`, `Service.geoip` (`GALDR_GEOIP`), `Op.operator` and
      `<app> call`, for the Garden game's server. Checked by `just services-check`.
- [x] **M28: an economy, and work at a time.** `Op.every`, `call --as`,
      `Query.refs`, `Query.sums`, `Query.by_id_as`, `Query.lte_now`, `Query.gt_loaded`,
      `Maybe`, `loaded.now_ms`, several credentials in one call (`docs/schedules.md`).
      `examples/economy` serves fehu-economy's API; `just economy-check` gets the same digest
      of answers from the Rust, the Zig and the Roc server on both transports, and
      `sim.json` runs it under faults (`setup` steps and `after_ms`). Checked 2026-12-23.
- [ ] **M29: next.** Candidates: renames in live messages and source events; the roc-awesome
      entry (the maintainer's).

## Definition of done

`just check`, `just test` and the relevant conformance files pass; no hosted effects;
DECISIONS.md updated for any deviation.
