# Toolchain setup

Pinned versions: Roc nightly in `.roc-version`, roc-blueprint 0.13.0 (it supplies Zig
0.17.0 and the template's `roc-stable`), plus `just`, `zstd`, `gh`, `zip`/`unzip`.

```sh
just bootstrap      # template into vendor/template (reference), then locked linker inputs
just check          # roc check + native host build into platform/targets
just test           # roc expects, host tests, runs examples/invoicing
just example        # prints the roc_describe JSON
```

The template itself still runs the same way (`cd vendor/template && blueprint run
fetch-link-inputs && blueprint run build-release && roc examples/hello_world/main.roc`).

Downloads: Roc nightlies from `github.com/roc-lang/nightlies/releases`, blueprint from
`github.com/lukewilliamboswell/roc-blueprint/releases`, Zig from `ziglang.org`.

## Behind an HTTPS proxy (e.g. sandboxed agent sessions)

The HTTP clients in Roc, roc-blueprint and the template's `link_inputs` tool (all Zig
`std.http`) can fail to follow GitHub's release redirects through a CONNECT proxy, with
`DownloadFailed` or `could not reach`. curl works, and every cache is content-addressed,
so prefill the caches with curl; each tool still verifies what it finds:

- **Roc packages**: extract `<url>/…-<HASH>.tar.zst` into `~/.cache/roc/packages/<HASH>/`.
  Repeat for each package `roc check` reports as failed (dependencies come one at a time).
- **Blueprint artifacts**: download each URL for your system from `Blueprint.lock` to
  `~/.cache/blueprint/v1/artifacts/sha256/<sha256>` after checking the sha256.
- **Linker inputs**: download the `link-inputs-all.tar` asset named in
  `link-inputs.lock.json` (release `<release>` of `<repository>`) to
  `.zig-cache/linker-inputs/<targets.all.sha256>/archive.tar.gz` at the repository root
  (check the sha256), untar it into `tree/` beside it, then run
  `blueprint run fetch-link-inputs`, which re-verifies and reuses it.
- **`blueprint update`** downloads every system's Zig to record digests, so it cannot run
  behind such a proxy; see DECISIONS.md for how `Blueprint.lock` was produced.
