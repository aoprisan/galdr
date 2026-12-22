# Coordination with bifrost

galdr's host depends on `bifrost_host` from [bifrost](https://github.com/aoprisan/bifrost),
pinned in `host/build.zig.zon` to tag `v0.2.0` (`985ed33`), for agent-contract v0.2.0:
human approvals, jobs, cost budgets and outside calls (section 7). galdr v0.1.0 shipped
on tag `v0.1.1` (`9051a4e`), which contains
aoprisan/bifrost#3 (`ce63a31`), which brought branch `claude/galdr-aarch64-zig0170`
(bifrost v0.1.0 plus the fixes below) into `main`, and the work merged later from
`claude/sharp-bell-1wjfen` (aoprisan/bifrost#6). The fixes were first
proposed in aoprisan/bifrost#2 (base `claude/sharp-bell-1wjfen`, merged there at
`93a623d`, before `65a774b`). Status as of 2026-12-16:

## 1. aarch64 targets do not compile: fixed in `1f68c78`

`SQLITE_TRANSIENT` was `@ptrFromInt(maxInt(usize))` of a function-pointer type, which
aarch64 rejects (*pointer type ... requires aligned address*). The constant and the
`sqlite3_bind_text` destructor parameter are now `?*align(1) const fn`. bifrost's CI
also cross-compiles for aarch64-linux-musl, aarch64-macos and x86_64-macos, so it keeps
working. galdr's `blueprint run build-release` now builds all six targets.

## 2. `minimum_zig_version = "0.17.0"`: done in `65d1d85`

bifrost declares 0.17.0, and its CI runs on both 0.17.0 and 0.17.1 (41/41 tests pass on
each).

## 3. SQLite dependency hash: not a bifrost problem

bifrost's CI is green on a clean network with the pinned hash, so the mismatch seen in
galdr's sandbox comes from its proxy. Nothing to change. The sandbox workaround is in
`docs/toolchain.md`.

## 4. Windows: done, as `x64mingw`

bifrost builds and is tested for `x86_64-windows-gnu`, and galdr's Windows target is
`x64mingw`. What follows is why there is no `x64win`.

galdr dropped its `x64win` target: SQLite's C source needs libc headers that Zig does
not ship for the msvc ABI that the Roc template links with.

## 5. Contract alignment for M5: in aoprisan/bifrost#2

Galdr passes the pinned agent-contract suite only with these host changes:

- traces in the contract's schema, with replay records moved to `/_agent/trace/{id}/replay`;
- traces for idempotent replays (each with a new trace id) and for refusals;
- applied effects only in traces;
- `next_cursor`, `?fields` and `X-Agent-Budget`;
- MCP session ids, `_` tool names and the `_meta` idempotency key.

M6 added `Call.now_ns`, the call's clock reading. It is recorded in the replay record and handed back on replay, so galdr's `now` replays exactly (`65a774b`, merged to `main` in aoprisan/bifrost#3).

## 6. Merge or tag the work branch: done, tags `v0.1.1` and `v0.2.0`

The fixes are merged into `main` (aoprisan/bifrost#3), and galdr pins the release tag
`v0.1.1`. galdr's whole test suite (Roc tests, host tests, replays, the 9 contract files)
also passed against `main` at `e87c13f`. That commit differs from the tag only in docs,
the package version string and bifrost's own contract builder, which galdr does not use.
The tag's `build.zig.zon` still says version `0.1.0` (bifrost `e649f68`), so the Zig
package hash starts `bifrost-0.1.0-`.

## 7. v0.2.0: approvals, jobs, cost budgets, outside calls

galdr moved to `v0.2.0` with no change to bifrost. galdr uses:

- **Approvals.** `Route.gated_effects` is set from an op's `money` and `irreversible`
  classes, and `App.auto_approve` from `AGENT_CONTRACT_AUTO_APPROVE`. Humans decide
  through `App.approvals` and `App.decide` (`invoicing approvals ...`).
- **Jobs.** `Route.job` comes from the descriptor's `job`. `Call.validate_only` stops
  after `load`, which parses and checks the input. The transport's worker runs queued
  jobs. `App.jobs` and `App.cancelJob` back `invoicing jobs ...`.

Not used yet: cost budgets (`Route.cost`, `ServeOptions.cost_budget`) and outside
calls (`Tx.external`, `ServeOptions.externals`). galdr still answers 501 for `External`
and `Money` effects.

## 8. v0.3.0: never-auto-approved ops, cost budgets, outside calls

galdr moved to tag `v0.3.0` (`594583c`) with no change to bifrost, and now uses
everything section 7 listed as unused:

- **`App.auto_approve_except`** from the ops marked `Op.no_auto_approve`
  (`invoice.delete`).
- **Cost.** `Route.cost` from the descriptor's `cost`; `App.cost_budget` from
  `GALDR_COST_BUDGET`. `Request.caller` (the peer IP) is the budget's key.
- **Outside calls.** `App.externals` routes calls to `host/src/outside.zig`;
  `Tx.external` is called between the two decides (`docs/DECISIONS.md`). Plan mode,
  trace replay and commit-reruns-live are bifrost's and needed nothing from galdr.

Nothing open for bifrost. 

## 9. v0.5.0: `Tx.money`

galdr needed a way to move money that plans and traces show as a `money` effect, and
v0.3.0 could only list outside calls as `external`. aoprisan/bifrost#17 adds
`Tx.money` (host) and `ctx.money` (Zig apps): the outside-call path with the effect
kind `money` and `"money": true` in records. It is merged (`1ef9291`, version 0.5.0,
which also carries the untagged v0.4.1 work); galdr pins that commit.

The tag `v0.5.0` (`cb4d6ef`) came after one more merge (aoprisan/bifrost#18, a std.Io
transport galdr does not use); galdr pins the tag's commit.

## 10. 0.6.0: REST routes

bifrost 0.6.0 adds `host.rest` (`src/host/rest.zig`): `Route.http`, route matching and
input assembly in `App.handle`, REST responses (`Response.headers`), the `http-*`
rules as the allocation-free `rest.check` / `rest.duplicate`, and
`rest.openapiPaths`. galdr fills `Route.http` from `roc_describe`, runs the rules at
startup and splices the OpenAPI path items into its own document. galdr pins the
commit `06c24c7` on bifrost's branch `claude/adoring-ramanujan-u5pb6y` (package
`bifrost-0.6.0-IQych8z4…`) until it is merged and tagged `v0.6.0`; moving the pin to
the tag then changes only the URL, as for v0.5.0.


## 11. 0.7.0: app backends

bifrost 0.7.0 adds what an ordinary app backend needs: host-issued bearer credentials
(`Tx.issueCredential`, `revokeCredentials`, `Route.auth`), the request context
(`Route.context`, injected as the input members `_caller` and `_request`), CORS, the
live channel (`ServeOptions.live`, `Tx.notify`, a WebSocket hub), REST body modes and
per-route limits, and a `"error"` member on REST problems. galdr pins the tag `v0.7.0`
(commit `c7d028e`, bifrost's main after its CI fix aoprisan/bifrost#21; package
`bifrost-0.7.0-IQych6E7…`). The hash was computed from GitHub's tarball of the tag,
which gives the same hash as the git fetch (checked against the 0.6.0 pin). galdr
moves `_caller` and `_request` out of the input and into `loaded` (`caller`,
`request`), since Roc ops parse their input strictly.

## 12. After 0.9.0: private traces and a retry window

galdr pins `cc52d60` on bifrost's main (aoprisan/bifrost#28), which has no tag yet.
`App.handle` checks who may read a trace, job or approval, so galdr adds nothing there;
`ServeOptions.retry_window_ns` comes from `GALDR_RETRY_DAYS`. When bifrost tags its next
version, move the pin to the tag.

## 13. Queries and indexes

`Tx.select`
behind `Query.find`, `find_mine` and `page`, `ServeOptions.indexes` from `Op.index`, and
`host.invalidCursor` (aoprisan/bifrost#29).

## 14. Outside calls without the store lock

A live call releases the lock while a service answers and holds claims on its rows
(aoprisan/bifrost#30). galdr only sets `App.hold_lock` for the `approvals` command.

## 15. Migrations

galdr pins `29b6076` on bifrost's branch `claude/admiring-hypatia-txhtlx`:
`ServeOptions.migrations` and `host.migrate`. galdr supplies each change as a call to
`roc_migrate`. aoprisan/bifrost#31 put that commit on main.

## 16. Metrics, health, threads

galdr pins `2af6880` on bifrost's branch `claude/admiring-hypatia-txhtlx`:
`ServeOptions.metrics`, `/_agent/health` and 256 request threads. Once that branch is
merged, check that the pinned commit is on main.

## 17. Stopping with a job running

galdr pins `cfb41d3`: a server that is told to stop during an outside call exits, the job runs
after the restart, and a job that kills the server three times is given up. Nothing to do
in galdr.

## 18. Approvals run in the server

galdr pins `3cbcee1`: `App.decideBeside` hands an approved call to the running server,
`App.approvalFailure` tells why one failed, and `ServerLock` says whether a server runs
(and keeps a second one out).

## 19. After a crash or a power loss

galdr pins `197ed11`: a plan's commit can be sent again with its key, a server starts beside a
shell command after a crash, and calls wait for the disk (`ServeOptions.durable_writes`,
here `GALDR_DURABLE_WRITES`).

## 20. Access boundaries

galdr pins `acc0f6c`: four ways past the documented limits are closed (tokens in traces, the
trace of a registration, another caller's commit token, live connections after a revocation).
bifrost's `docs/deployment.md` (Who can use what) maps the rest, and what is left to the app.

## 21. What limits the server

galdr pins `494e524`: traces are written out without the store lock, and
`bifrost_store_hold_seconds` measures how busy it is. Not measured with Roc ops yet.
