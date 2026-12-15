# galdr

An agent-native web platform for Roc 0.1.

galdr's platform exposes **no effectful functions at all**. Application code is pure:
each operation names the data it needs (`load`) and returns a decision plus a list of
effects as plain data (`decide`). The Zig host runs the queries, applies the effects in
one transaction and serves the agent contract. So:

- **Agent-written code cannot do undeclared I/O.** There is nothing to call; the compiler
  rejects `!` functions in pure code.
- **Dry runs are free.** Plan mode is the same call with the apply step skipped.
- **Replay is exact.** A trace stores the input and the loaded data; `decide` is a pure
  function, so re-running it gives the same decision.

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

galdr implements [agent-contract](https://github.com/aoprisan/agents-web-framework) v0.1. Its host
reuses `bifrost_host` from [bifrost](https://github.com/aoprisan/bifrost).

## Status

Pre-alpha. `just example` serves the reference invoicing app on :8080; it passes the
contract's envelope, error and plan/commit tests. Start with `AGENTS.md`; the target API is in `docs/target-api.md`;
toolchain setup is in `docs/toolchain.md`.
