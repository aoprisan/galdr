# Simulation: `<app> sim`

Every galdr app can run itself in a simulated world:

```bash
roc build examples/invoicing/main.roc --output=invoicing
```

```bash
./invoicing sim examples/invoicing/sim.json --seeds 1000
```

One process then holds the whole stack. [norn](https://github.com/aoprisan/norn) provides
the world: scheduler, network and clock, all drawn from a seed.
[bifrost](https://github.com/aoprisan/bifrost)'s HTTP server runs in it, on the `std_io`
transport, and calls the app's real Roc `load` and `decide`. Clients on other simulated
hosts work through a scenario. Meanwhile clients are cut off from the server, connections
reset and stall, and the server is killed and started again on its database.

The scenario says what to call. What must hold comes from the agent contract, so there is
nothing to write for it:

- Every call gets its expected answer in the end, and never a 5xx.
- A finished call sent again with its key answers with the same `data`.
- The records left are the ones a calm run leaves: no call lost, none applied twice.
- The same seed gives the same execution (the first five seeds run twice).

## A scenario

```json
{
	"clients": 3,
	"rounds": 4,
	"steps": [
		{ "op": "customer.create", "input": { "name": "Client ${client}", "currency": "EUR" }, "as": "customer" },
		{ "op": "invoice.create", "input": { "customer_id": "${customer.customer_id}", "lines": [] }, "error": "invalid_input" }
	],
	"finally": [{ "op": "customer.search", "input": { "query": "Client" }, "count": { "items": "${total}" } }]
}
```

`setup` is a list of steps an operator makes before the server starts, as `<app> call` does;
operator ops (`Op.operator`) can only be called there. Every client and `finally` can use the
answers it names with `as`; `examples/economy/sim.json` gets its keys so.

Each client works through `steps` `rounds` times. `finally` runs once, after everyone is
done and the network is healed. Unknown members are refused.

| Step member | Meaning |
| --- | --- |
| `op` | The operation. The simulator sends an `Idempotency-Key` when the op needs one. |
| `input` | Its input. Default `{}`. |
| `as` | Names the answer's `data` for later steps. |
| `after_ms` | Wait this long first, on the simulated clock, for what a scheduled op (`Op.every`) does by itself. |
| `auth` | A bearer credential to call with, such as `"${member.token}"`. |
| `error` | The error code the call must end with. Without it the call must succeed. |
| `expect` | Members of `data` and the values they must have. |
| `count` | Members of `data` that must be arrays, and their lengths. |

`${name.member}` reads an earlier answer. `${client}` and `${round}` count from 0;
`finally` has `${clients}`, `${rounds}` and `${total}` (clients times rounds) instead. A
string that is only `"${...}"` becomes the value itself, so a number stays a number.

A job op (`Op.job`) is polled until it ends, and its response is the answer. Calls that
need approval are approved, except for ops marked `Op.no_auto_approve`: those end with
`approval_required`.

Keep clients independent of each other: give each its own names and ids with `${client}`
and `${round}`. When two clients race for one thing, who wins depends on the seed, and the
records then differ from the calm run's although nothing is wrong.

## When it fails

The report ends with what broke and the seed:

```
FAIL seed 0x9e3779b97f4a7c15: invoice.totals {"customer_id":"cus_b2265864c37f00e1"}: expected invoices = 1, got 2
replay it with --seed 0x9e3779b97f4a7c15
```

Above that it lists what every simulated task was waiting for, the last log lines of each
host and the last events. A failure in the calm run needs no faults, so fix the scenario or
the app first.

| Option | |
| --- | --- |
| `--seeds N` | How many seeds to run. Default 100. |
| `--seed 0x...` | Only this one. |
| `--faults none` | Only cuts and kills, without norn's random network faults. |
| `--no-kill` | Never kill the server. |
| `--trace FILE` | Write every event of every run to `FILE`. |
| `--new-keys` | Plant a client bug, a new key for each retry. The simulation must then fail. |

## What it does not cover

- **Disk faults and power loss.** SQLite does its own I/O, which norn cannot see. The
  database is in memory and outlives a kill, as a file would (bifrost's
  `Store.afterCrash`).
- **The default transport.** http.zig uses its own threads. The contract suite covers it.
- **Outside services.** Declared services answer as planned, always and at once; no
  secrets are needed. `just services-check` covers refusals, outages and timeouts.
- **The live channel**, REST routes, plan and commit: the clients call `/op/{name}` only.
- **`GALDR_*` variables.** The simulated server runs with defaults, auto-approving.

`just sim` builds and simulates every example. `just stack` does so with the bifrost and
norn checkouts next to this one instead of the pinned versions, after running their tests.
