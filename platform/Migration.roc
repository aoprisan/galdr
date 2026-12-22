import JsonText
import Codec

## A change to every stored row of a table, for when old rows do not fit the type the
## ops read any more: a field renamed, retyped, or added that is not optional (`?:`).
## The app lists its migrations, oldest first, in `migrations`. The host applies the ones
## its database lacks in one transaction before it serves; if one fails, nothing changed
## and the server does not start (docs/migrations.md).
Migration := {
	name : Str,
	table : Str,
	to : Str,
	change : Str -> Str,
}.{
	## Declare a migration.
	##
	## - `name`: unique; the database remembers it, so never rename one.
	## - `table`: the table whose rows change; `to`: where they go, usually the same.
	## - `change`: old row -> `Ok(new row)`, or `Err(Delete)` to delete it. Annotate both
	##   types: fields of the stored row the old type does not name are dropped.
	define = |decl| {
		name: decl.name,
		table: decl.table,
		to: decl.to,
		change: |row_json|
			match Codec.parse_lenient(row_json) {
				Err(err) => failed("the row does not match the migration's old type: ${describe(err)}")
				Ok(old) =>
					match (decl.change)(old) {
						Ok(new) => JsonText.object([("ok", "true"), ("row", Json.to_str(new))])
						Err(Delete) => JsonText.object([("ok", "true")])
					}
			},
	}

	name : Migration -> Str
	name = |m| m.name

	## The migration as the host reads it.
	descriptor : Migration -> Str
	descriptor = |m| JsonText.object([("name", JsonText.str(m.name)), ("table", JsonText.str(m.table)), ("to", JsonText.str(m.to))])

	## Row JSON -> `{"ok":true,"row":{...}}`, without `row` to delete it, or an error.
	change : Migration, Str -> Str
	change = |m, row| (m.change)(row)
}

describe : Codec.Err -> Str
describe = |err|
	match err {
		Invalid({ path, message }) => if path.is_empty() message else "${path}: ${message}"
		Unsupported(why) => why
	}

failed : Str -> Str
failed = |message| JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("internal")), ("title", JsonText.str(message))]))])

# Tests

to_cents : { id : Str, euros : U64 } -> Try({ id : Str, cents : U64 }, [Delete])
to_cents = |old| if old.euros == 0 Err(Delete) else Ok({ id: old.id, cents: old.euros * 100 })

cents = Migration.define({ name: "cents", table: "bill", to: "bill", change: to_cents })

expect Migration.descriptor(cents) == "{\"name\":\"cents\",\"table\":\"bill\",\"to\":\"bill\"}"
expect Migration.change(cents, "{\"id\":\"a\",\"euros\":3,\"gone\":true}") == "{\"ok\":true,\"row\":{\"cents\":300,\"id\":\"a\"}}"
expect Migration.change(cents, "{\"id\":\"a\",\"euros\":0}") == "{\"ok\":true}"
expect Migration.change(cents, "{\"id\":\"a\"}").contains("does not match the migration's old type")
