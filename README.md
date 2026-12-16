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

galdr implements [agent-contract](https://github.com/aoprisan/agents-web-framework) v0.2. Its host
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
`just bundle` builds the release platform bundle and checks it (`docs/release.md`).
Start with `AGENTS.md`. The target API is in `docs/target-api.md`, and toolchain setup is in
`docs/toolchain.md`.
