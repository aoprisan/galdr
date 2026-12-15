# Decisions

Newest first: date, decision, why.

- 2026-12-15: Build on `roc-platform-template-zig` (Roc 0.1, Zig 0.17, roc-blueprint)
  rather than a hand-made host, so linker inputs and releases follow upstream.
- 2026-12-15: Only JSON strings cross the Roc/Zig boundary until the flat host ABI
  settles. Costs some speed; buys a stable, debuggable interface.
- 2026-12-15: The platform has no hosted effects. All I/O is described as `Effect`
  data and applied by the host.
