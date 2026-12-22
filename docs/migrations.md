# Migrations

Rows are stored as JSON and read into the types the ops name now. A new optional field
(`note ?: Str`) or a field no op reads any more needs nothing. A field renamed, retyped or
added as required, or a table renamed, needs a migration: without one, ops that read an old
row answer 500.

Apps export `migrations` beside `ops` and `sources`, `[]` for none:

```roc
migrations : List(Migration)
migrations = [Migration.define({ name: "invoice-cents", table: "invoice", to: "invoice", change: euros_to_cents })]

euros_to_cents : { invoice_id : Str, total_euros : U64 } -> Try({ invoice_id : Str, total_cents : U64 }, [Delete])
euros_to_cents = |old| Ok({ invoice_id: old.invoice_id, total_cents: old.total_euros * 100 })
```

- `change` is pure and sees one row. `Err(Delete)` deletes it.
- The old type must name every field to keep: others are dropped.
- With another table in `to`, rows move there and keep their ids.
- Add new migrations at the end; never rename one or change one that ran. When a table
  changes twice, the first `change` keeps its own types, not today's. The oldest may be
  dropped once every database had them; keep at least the newest.

## Running them

1. Back up the database: `sqlite3 app.sqlite ".backup before.sqlite"`. Only a backup leads
   back.
2. `<app> migrate --dry-run` (with `GALDR_DB`) does the work, undoes it, and prints what each
   migration read, changed and deleted.
3. Stop the old version and start the new one: it migrates before it answers. `<app> migrate`
   does only that part.

All pending migrations run in one transaction. If a row does not fit, nothing changed, the
log names the row and the field, and the server does not start. An old version refuses a
database that a newer one migrated, and one still running then answers 500. Plans not yet
committed expire (410 `plan_expired`).

`examples/refunds` has a migration, and `just migrate-check` runs it. The host side is
bifrost's (`docs/migrations.md` there).
