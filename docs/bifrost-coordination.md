# Coordination with bifrost

galdr's host depends on `bifrost_host` from [bifrost](https://github.com/aoprisan/bifrost),
pinned in `host/build.zig.zon` to commit `a9c66ca` on branch `claude/sharp-bell-1wjfen`
(bifrost's M3; `main` is still the initial commit). These are the changes galdr needs
from bifrost, found while doing galdr's M3 (2026-12-15). Each is verified against that commit.

## 1. aarch64 targets do not compile (needed for galdr's arm64 releases)

`src/host/sqlite.zig` builds `SQLITE_TRANSIENT` as `@ptrFromInt(maxInt(usize))` of a
function-pointer type. On aarch64 a function pointer must be aligned, so every aarch64
target (`aarch64-linux-musl`, `aarch64-macos`) fails with *pointer type ... requires
aligned address*. bifrost's CI builds only x86_64 Linux, so it does not see it. With this
patch galdr's host builds for all its aarch64 targets:

```diff
20c20
< const SQLITE_TRANSIENT: ?*const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(std.math.maxInt(usize));
---
> const SQLITE_TRANSIENT: ?*align(1) const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(std.math.maxInt(usize));
29c29
< extern fn sqlite3_bind_text(stmt: *sqlite3_stmt, i: c_int, text: [*]const u8, n: c_int, destructor: ?*const fn (?*anyopaque) callconv(.c) void) c_int;
---
> extern fn sqlite3_bind_text(stmt: *sqlite3_stmt, i: c_int, text: [*]const u8, n: c_int, destructor: ?*align(1) const fn (?*anyopaque) callconv(.c) void) c_int;
```

Then bump galdr's pin (`url` commit and `hash` in `host/build.zig.zon`).

## 2. Declare `minimum_zig_version = "0.17.0"`

bifrost declares 0.17.1; roc-platform-template-zig, and so galdr, pin 0.17.0. bifrost's
code needs no change: at `a9c66ca` its 35 tests pass on Zig 0.17.0. Zig 0.17.0 does not
enforce a dependency's minimum today, but the declared minimum should be true, and a
0.17.0 job in bifrost's CI would keep it true.

## 3. Check the SQLite dependency hash on a clean machine (suspected)

`build.zig.zon` pins the amalgamation zip with hash `N-V-__8AAH-mpwB7g3MnqYU...`. In
galdr's sandbox, `zig fetch` of the zip file from disk gives that hash, but Zig fetching
the URL gives `N-V-__8AAH-mpwBcuZxPo...` (same on 0.17.0 and 0.17.1). In both cases the
files sit under `sqlite-amalgamation-3490200/`, while `build.zig` reads
`sqlite.path("sqlite3.c")` at the package root. galdr's sandbox proxy interferes with
Zig's downloads, so this is not confirmed. If bifrost's CI is green, ignore it. If not,
pin the hash Zig computes from the URL and use `sqlite.path("sqlite-amalgamation-3490200/sqlite3.c")`
and the matching include path.

## 4. Windows (not asked of bifrost yet)

galdr dropped its `x64win` target: SQLite's C source needs libc headers that Zig does
not ship for the msvc ABI that the Roc template links with. Options for later are a
`windows-gnu` host, or prebuilt SQLite objects for msvc.

## 5. Merge or tag the work branch

A commit on an unmerged branch can disappear if that branch is rebased or deleted. A tag
(e.g. `v0.0.1`) or a merge to `main` would give galdr a stable pin.
