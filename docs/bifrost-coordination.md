# Coordination with bifrost

galdr's host depends on `bifrost_host` from [bifrost](https://github.com/aoprisan/bifrost),
pinned in `host/build.zig.zon` to `ce63a31` on bifrost `main`: the merge of
aoprisan/bifrost#3, which brought branch `claude/galdr-aarch64-zig0170` (bifrost v0.1.0
plus the fixes below, tree identical to `65a774b`) into `main`. The fixes were first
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

## 4. Windows (not asked of bifrost yet)

galdr dropped its `x64win` target: SQLite's C source needs libc headers that Zig does
not ship for the msvc ABI that the Roc template links with. Options for later are a
`windows-gnu` host, or prebuilt SQLite objects for msvc.

## 5. Contract alignment for M5: in aoprisan/bifrost#2

Galdr passes the pinned agent-contract suite only with these host changes:

- traces in the contract's schema, with replay records moved to `/_agent/trace/{id}/replay`;
- traces for idempotent replays (each with a new trace id) and for refusals;
- applied effects only in traces;
- `next_cursor`, `?fields` and `X-Agent-Budget`;
- MCP session ids, `_` tool names and the `_meta` idempotency key.

M6 added `Call.now_ns`, the call's clock reading. It is recorded in the replay record and handed back on replay, so galdr's `now` replays exactly (`65a774b`, merged to `main` in aoprisan/bifrost#3).

## 6. Merge or tag the work branch: merged to `main` (aoprisan/bifrost#3, `ce63a31`)

A commit on an unmerged branch can disappear if that branch is rebased or deleted, so
galdr pins the merge commit on `main`. A bifrost release tag after v0.1.0 would be a
nicer pin. `claude/sharp-bell-1wjfen` has further work that overlaps these fixes; galdr
does not use it.
