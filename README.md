# galdr

An agent-native web platform for Roc 0.1.

galdr's platform exposes **no effectful functions at all**. Application code is pure:
each operation names the data it needs (`load`) and returns a decision plus a list of
effects as plain data (`decide`). The Zig host runs the queries, applies the effects in
one transaction and serves the agent contract. So:

- **Agent-written code cannot do undeclared I/O.** There is nothing to call; the compiler
  rejects `!` functions in pure code.
- **Dry runs are free.** Plan mode is the same call with the apply step skipped.
- **Replay is exact.** A trace stores the input, what the call read and the time it
  saw; `decide` is a pure function, so `invoicing replay <record>` re-runs it and gets
  the same decision, or shows how a code change altered it.
- **Failures are rehearsed.** `invoicing sim <scenario>` runs the app, its server and its
  clients in a simulated world, cuts the network, kills the server, and checks that no
  call is lost or applied twice (`docs/simulation.md`). A failing seed replays exactly.

```roc
create_invoice : CreateIn, Loaded -> Try(Decision(CreateOut), [CustomerNotFound, CurrencyMismatch])
create_invoice = |input, loaded| {
	customer = loaded.customer.map_err(|_| CustomerNotFound)?
	currency = input.?currency ?? "EUR"
	if customer.currency != currency {
		Err(CurrencyMismatch)
	} else {
		total = input.lines.fold(0, |sum, line| sum + line.amount_cents)
		id = Id.derive("inv", loaded.idempotency_key)
		Ok({ output: { invoice_id: id, total_cents: total }, effects: [Effect.insert("invoice", id, invoice_row(customer, total))] })
	}
}
```

## The stack

Three repositories make one web framework:

| | |
| --- | --- |
| **galdr** | Write the app in Roc, as pure functions. |
| [bifrost](https://github.com/aoprisan/bifrost) | Serves it: transport, store, idempotency, plans, jobs, discovery. Also usable from Zig directly. |
| [norn](https://github.com/aoprisan/norn) | The simulated world the whole server is tested in. |

`just stack` tests the three checkouts against each other.

galdr implements [agent-contract](https://github.com/aoprisan/agents-web-framework) v0.3.0. Its host
reuses `bifrost_host` from [bifrost](https://github.com/aoprisan/bifrost).

## Status

Pre-alpha. `just example` serves the reference invoicing app on :8080, and it passes the
whole agent-contract suite. `just dev` is the edit-rebuild-restart loop, and
`invoicing replay` checks a change against recorded calls (`docs/dev-loop.md`).
Ops with `money` or `irreversible` effects wait for a human (`invoicing approvals`),
and `Op.job` runs an op in the background (`invoicing jobs`).
`Op.http` also serves an op as a plain REST route (`GET /invoices/{invoice_id}`,
`POST /invoices` with 201 and `Location`, problem+json errors) for clients that are not
agents, through the same pipeline (`docs/rest-bindings.md`, `just rest`).
Sources (`Source.define`) relay a live outside system without hosted effects: a host
adapter (`tcp-frames`, `websocket-json`, `http-poll`, `mqtt`, `fake-ticks`) does the
I/O and Roc decides what each event writes, publishes or sends; live-channel ops
subscribe clients to topics (`docs/feeds.md`, `examples/quotes`, `just quotes-check`).
Outside services (`Service.http`, `Op.calls`) are real HTTP calls the host makes for an
op, with secrets from the environment and a stable key for every retry
(`docs/services.md`, `examples/checkout`, `just services-check`).
`Op.every` runs an op at an interval and `Op.operator` keeps one for the command line
(`docs/schedules.md`); `examples/economy`, a game's economy, uses both (`docs/economy.md`).
`docs/deployment.md` says how to run an app in production (`just operate-check`).
An app is one executable for Linux, macOS or Windows, built from any of them
(`docs/release.md`, Targets).
`just bundle` builds the release platform bundle and checks it (`docs/release.md`).
Start with `AGENTS.md`. The target API is in `docs/target-api.md`, and toolchain setup is in
`docs/toolchain.md`.

## Run the Elm invoicing app

With the normal Galdr toolchain and linker inputs installed, put Zig 0.17.0
and Elm 0.19.1 on PATH. Check out Bifrost v0.12.0 alongside Galdr at
`../bifrost`. Run `just ledger` and open [Ledger](http://127.0.0.1:18128/ui).
The example uses a separate `ledger.sqlite` database. Search for or create a
customer, select the customer and save a draft invoice with one or more lines.

`just ledger-build /path/to/bifrost` builds only the executable at
`.zig-cache/ledger`. The frontend is compiled from the Bifrost example and
embedded into the native host. The executable serves the files directly
and calls the existing Roc invoicing operations on the same origin. The
recipe restores the regular platform host after linking, so run it separately
from other platform builds. Release bundles do not include this example UI.
