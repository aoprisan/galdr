import JsonText

## A read the host runs before `decide`. Each query's result lands in `loaded`
## under its `key`:
##
## - `by_id` loads `Ok(row)` or `Err(NotFound)`, JSON `{"Ok":{...}}` / `{"Err":"NotFound"}`.
## - `find` loads the list of rows whose `field` equals `value`.
## - `all` loads every row of the table (up to the host's scan limit), ordered by id.
Query := [
	ById({ key : Str, table : Str, id : Str }),
	Find({ key : Str, table : Str, field : Str, value : Str }),
	All({ key : Str, table : Str }),
].{
	## Load one row by id, under the key `table`.
	by_id : Str, Str -> Query
	by_id = |table, id| ById({ key: table, table, id })

	## Load the rows of `table` whose `field` equals `value`, under `key`.
	find : Str, Str, Str, Str -> Query
	find = |key, table, field, value| Find({ key, table, field, value })

	## Load every row of `table`, under `key`; filter in `decide`.
	all : Str, Str -> Query
	all = |key, table| All({ key, table })

	## The query as the host reads it.
	to_json : Query -> Str
	to_json = |query|
		match query {
			ById({ key, table, id }) =>
				JsonText.object([("kind", JsonText.str("by_id")), ("key", JsonText.str(key)), ("table", JsonText.str(table)), ("id", JsonText.str(id))])
			Find({ key, table, field, value }) =>
				JsonText.object([("kind", JsonText.str("find")), ("key", JsonText.str(key)), ("table", JsonText.str(table)), ("field", JsonText.str(field)), ("value", JsonText.str(value))])
			All({ key, table }) =>
				JsonText.object([("kind", JsonText.str("all")), ("key", JsonText.str(key)), ("table", JsonText.str(table))])
		}
}

expect Query.to_json(Query.by_id("customer", "c1")) == "{\"kind\":\"by_id\",\"key\":\"customer\",\"table\":\"customer\",\"id\":\"c1\"}"
expect Query.to_json(Query.find("by_name", "customer", "name", "Acme")) == "{\"kind\":\"find\",\"key\":\"by_name\",\"table\":\"customer\",\"field\":\"name\",\"value\":\"Acme\"}"
