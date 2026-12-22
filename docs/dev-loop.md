# Dev loop

## Edit, rebuild, restart: `just dev`

```bash
just dev
```

- Builds the reference app with Roc's dev backend (`--opt=dev`, about a second).
- Runs `roc build --watch`, which rebuilds on every save.
- Restarts the server on :8080 whenever a new binary appears.
- Data persists in `dev.sqlite`. The server runs with `AGENT_CONTRACT_AUTO_APPROVE=1`, so `invoice.issue` runs without waiting for a human. To try the approval gate, run `./invoicing-dev` without it and decide with `GALDR_DB=dev.sqlite ./invoicing-dev approvals [approve|reject] ID`.

Hot code loading: the Roc nightly pinned in `.roc-version` (`nightly-2026-12-15-ab2d50c`) has `roc build --watch` but no way to swap code into a running process. So `just dev` restarts the server instead. Restarting is cheap because the app keeps no state outside SQLite: plans, idempotency records and traces all live in the database and survive the restart. If a later nightly adds in-process reloading, only this recipe needs to change: the host calls Roc through three pure entrypoints and holds no Roc values between calls.

## Check a change against real calls: `replay`

Every operation call is traced. Its trace id is the `trace` member of the response.

- `GET /_agent/trace/{id}` is the contract's trace document.
- `GET /_agent/trace/{id}/replay` is the replay record. It holds the input, the idempotency key, the clock reading the call saw, and every record it read.
- For a call made with a credential, both answer only when the request carries the same credential (`-H 'Authorization: Bearer …'`); without it they answer 404.

Save a record and replay it against your edited code:

```bash
curl -s localhost:8080/_agent/trace/tr_.../replay > my-call.json
```

```bash
./invoicing-dev replay my-call.json
```

Replay works like this:

- It seeds an in-memory store with exactly what the call read.
- It runs `load`, the queries and `decide` again, with the recorded input, key and `now`.
- It compares the decision: status, plus `data` or the error code. `same` means the change did not alter what this call decides. `diverged` prints both decisions and exits 1.

Some records cannot be replayed. Commits, idempotent replays and requests refused before the op ran did not run `decide`, so there is nothing to compare; for these, replay says so and fails.

Replay re-runs the decision, not the request, so the approval gate does not apply: a call recorded under auto-approve, or one a human approved, replays the same way. A job's run has its own trace and replays like a live call. The `job_started` answer only queued the job, so replaying it reports that `decide` did not run.

## Fixtures

`examples/invoicing/fixtures/traces/` holds one replay record per interesting decision of the reference app: each success and each domain error, plus an invalid input and a plan. `just test` replays them all.

`just record-fixtures` re-records them from a fresh server. Ids derive from the idempotency keys, so they stay stable. Re-record when a decision is supposed to change, and review the diff.
