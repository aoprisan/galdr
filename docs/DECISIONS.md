# Decisions

Newest first: date, decision, why.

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
