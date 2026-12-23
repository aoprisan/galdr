# Releasing galdr

galdr ships as a Roc platform bundle (`<hash>.tar.zst`) on GitHub Releases. The flow is
roc-platform-template-zig's, trimmed to what galdr needs.

## Local dry run

```bash
blueprint run fetch-link-inputs
```

```bash
just bundle
```

`just bundle [dir] [version]`, with defaults `.zig-cache/release-platform` and `0.1.0`:

1. `blueprint run build-release` builds `libhost.a` for every bundle target.
2. `blueprint run script-tests` runs the expects in `scripts/src/Bundle.roc`.
3. `blueprint run bundle` runs the template's `scripts/bundle.roc` with `roc-stable`.
   It checks the linker inputs against `link-inputs.lock.json`, stages an explicit
   inventory (the `platform/*.roc` modules, each target's host library and locked linker
   inputs, their licenses and sources, and `LICENSE`), and runs `roc bundle`.
4. `blueprint run sbom` writes the SPDX SBOM next to the archive.
5. The release gate: it unpacks the archive into the Roc package cache under its hash,
   then builds the invoicing app from the **release URL** the way a user's app would.
   The x64 musl, arm64 musl and x64mingw builds must succeed, and the x64 binary runs
   `--check-host`, the replay fixtures and the whole agent-contract suite.

The last line printed is the platform URL for the app header:

```roc
app [ops, sources, migrations] { pf: platform "https://github.com/aoprisan/galdr/releases/download/v0.1.0/<hash>.tar.zst" }
```

The archive name is a content hash. `build-release` makes the host libraries the same bytes
on every x86-64 Linux machine: it compiles on one CPU, because the names of some symbols say
which compiler thread made them, with Zig's cache inside the checkout, and blanks the cache
keys that static libraries hold (`host/tools/mingw_inputs.zig`). CI's bundle of `3155b3f` and one built on another
machine had the same SHA-256 (2026-12-23). Before 0.7.0 a local build had another name than CI's. The release URL is the one CI publishes.

## Releases

- **v0.1.0** (2026-12-16): https://github.com/aoprisan/galdr/releases/tag/v0.1.0. It ships
  the archive and `SHA256SUMS`, and the archive's build provenance is attested. It has
  **no SBOM**: `just bundle` failed to write it at that commit (fixed since), and an SBOM
  for this exact archive cannot be rebuilt outside that CI run. Later releases carry
  `platform.spdx.json`.
- **v0.2.0** (2026-12-16, agent-contract v0.2.0): https://github.com/aoprisan/galdr/releases/tag/v0.2.0,
  archive `7Mtyx8PzeL6mxvdfKhxAvGCtQgnXqmXovjWgcTxH5DKk.tar.zst`, with SBOM.
- **v0.3.0** (2026-12-16, agent-contract v0.3.0): https://github.com/aoprisan/galdr/releases/tag/v0.3.0,
  archive `CZNaJZxv3jVM9djgkpyiKPFDgJZ6qTgYNsfWDRhjgqP1.tar.zst`, with SBOM.
- **v0.4.0** (2026-12-16, agent-contract v0.3.0; input checks in the schemas):
  https://github.com/aoprisan/galdr/releases/tag/v0.4.0, archive
  `CdbQs1E4gc3aHrEmcLAouhkfcduPnctZaNh81yUmQGEX.tar.zst`, with SBOM.
- **v0.5.0** and **v0.6.0** (2026-12-16) are tags without a bundle: they were not made by the
  workflow. Use v0.7.0.
- **v0.7.0** (2026-12-23, agent-contract v0.3.0, bifrost v0.10.0; Windows):
  https://github.com/aoprisan/galdr/releases/tag/v0.7.0, archive
  `7fVxqY5f12kyiQKNg1TJ33gJRqmQKjybTAK8fzbFjjAF.tar.zst`, with SBOM.
- **v0.8.0** (2026-12-23, agent-contract v0.3.0, bifrost v0.11.0; files and query keys for
  services, countries by address, operator ops, less work per call):
  https://github.com/aoprisan/galdr/releases/tag/v0.8.0, archive
  `4Md3iD6K9f27taQrZmsBRADZHXWsqs18ZLqvwxM5Xg4P.tar.zst`, with SBOM.
- **v0.8.1** (2026-12-23, agent-contract v0.3.0, bifrost v0.11.1; a good token is no longer
  answered 401 now and then): https://github.com/aoprisan/galdr/releases/tag/v0.8.1, archive
  `27xY6p5xdTAjNL3HxjGhochoDrZwzUmmgpZU4Q9BLydF.tar.zst`, with SBOM.
- **v0.9.0** (2026-12-23, agent-contract v0.3.0, bifrost v0.12.0; scheduled ops, queries that
  follow and add up rows, writes that share a disk flush, MCP 2026-07-28):
  https://github.com/aoprisan/galdr/releases/tag/v0.9.0, archive
  `81qJMgTbQj6QNTpYcwojCBFWQ61yg1F9WEH41WGwB1M8.tar.zst`, with SBOM.

## Targets

x64mac, arm64mac, x64musl, x64v1musl, arm64musl, arm64v1musl and x64mingw (Windows).
There is no x64win: the host compiles SQLite, which needs libc headers that Zig does not
ship for the msvc ABI. An x64mingw app needs nothing installed on Windows 10 or later, and
`<app> sim` does not run there. Build one from any machine:

```bash
roc build main.roc --target=x64mingw --output=app.exe
```

## Publishing

`.github/workflows/release.yml` runs `just test` and then `just bundle` on every push to
`main`, as a dry run that publishes nothing. To cut a release, run the workflow
manually (workflow_dispatch) on `main` with a version such as `0.1.0`. Do not draft the
release or push its tag by hand: a release made that way has no bundle, and the workflow
fails when the version exists. It:

- creates the tag `v<version>` at the commit it built;
- uploads the archive, the SBOM and `SHA256SUMS`;
- attests build provenance for the archive;
- writes release notes that carry the platform URL.
