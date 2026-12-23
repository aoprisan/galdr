# Work at a time, and ops for the operator

## `Op.every`: the server calls the op itself

```roc
Op.every(
	Op.define({
		name: "job.settle",
		doc: "Deliver what jobs that are due have made.",
		effects: [Write],
		idempotency: KeyRequired,
		checks: |_| [],
		load: |_| [
			Query.page("due", "jobs", {
				filter: [Query.eq("status", "running"), Query.lte_now("due_at_ms")],
				order: Query.asc("due_at_ms"),
				after: no_cursor, # no_cursor : Try(Str, [None]), Err(None)
				limit: 100,
			}),
			Query.refs("goods", "goods", "due", "goods"),
		],
		decide: settle_jobs,
		errors: [],
		next: [],
	}),
	1000,
)
```

The server calls the op with `{}` once in every interval of that many milliseconds (100 or
more). `load` sees only the input, never the time, so the queries say "now" for it:

| | |
| --- | --- |
| `Query.lte_now(field)` | Rows whose `field`, in milliseconds since 1970, is not after now. |
| `Query.gt_loaded(field, from, of)` | Rows whose `field` is greater than the member `of` of the row that the earlier query `from` loaded. |
| `Query.refs(key, table, from, field)` | The rows whose ids stand in `field` (an id or a list of ids) of the rows that the earlier query `from` loaded. |
| `Query.sums(key, table, by, fields)` | One `{ <by>, rows, <field>... }` per value of `by`: a count and sums over the whole table. `by` `""` gives one group. |

`decide` finds the same instant in `loaded.now_ms`.

What to expect:

- **Look for everything that is due, not for one interval's share.** Intervals in which no
  server ran are skipped, so the first call after a stop has more to do.
- **One interval changes the store at most once**, also when the server is killed and started
  again within it. The key is made from the op's name and the interval's start.
- **A call that changes nothing leaves nothing behind**, so looking every second is cheap.
- **Take a bounded page.** The call holds the store while it runs. What is left waits for
  the next interval.
- Scheduled ops run one after another. Put slow outside calls in a job (`Op.job`).

Nobody else can call the op, and no document lists it. It has no `Op.http`, `Op.auth`, live
command, job, `Money` or `Irreversible` effect (rules `schedule-internal`,
`schedule-interval`, `schedule-input`).

`<app> sim` runs scheduled ops too; a step's `after_ms` waits for them
(`docs/simulation.md`).

## `Op.operator`: only the command line calls the op

Something has to issue the first credential. `Op.operator(op)` takes an op off the network and
out of every document; the operator calls it on the server's machine:

```sh
GALDR_DB=game.db ./economy call world.open '{"treasury_cents":100000000}'
```

`call NAME [JSON | @FILE] [--key KEY] [--as SUBJECT]` prints the envelope and exits 1 when the
call failed. It works for every op and beside a running server. `--as` makes the call with that
subject (`loaded.caller`). Without `--key` every call has a new key, so the same command twice
does the thing twice; to retry one whose answer was lost, give both the same key.
