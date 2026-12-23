import JsonText

## A read the host runs before `decide`. Each query's result lands in `loaded`
## under its `key`:
##
## - `by_id` loads `Ok(row)` or `Err(NotFound)`, JSON `{"Ok":{...}}` / `{"Err":"NotFound"}`.
## - `find` loads the list of rows whose `field` equals `value`.
## - `all` loads every row of the table, ordered by id.
## - `page` loads one page of the rows that match, in an order, and the next page's cursor.
## - `refs` loads the rows whose ids stand in a field of rows loaded before it.
## - `sums` counts and adds up a whole table, however long it is.
## - `mine` and `find_mine` are `by_id` and `find` with the caller's subject (`Op.auth`)
##   as the id or value; with no caller, `Err(NotFound)` and no rows.
##
## `find`, `find_mine` and `all` load at most 10,000 rows; use `page` for tables that may
## have more. Without an index (`Op.index`) `find`, `find_mine` and `page` read the whole
## table, so declare one for tables that grow.
Query := [
	ById({ key : Str, table : Str, id : Str }),
	Find({ key : Str, table : Str, field : Str, value : Str }),
	All({ key : Str, table : Str }),
	Mine({ key : Str, table : Str }),
	FindMine({ key : Str, table : Str, field : Str }),
	Topics({ key : Str }),
	Sums({ key : Str, table : Str, by : Str, fields : List(Str) }),
	Refs({ key : Str, table : Str, from : Str, field : Str }),
	Page({ key : Str, table : Str, filter : List({ field : Str, compare : Str, value : Str }), order : { field : Str, desc : Bool }, after : Str, limit : U64 }),
].{
	## A condition of `page` on one field: `eq`, `eq_given`, `eq_caller`, `gt`, `gte`,
	## `lt`, `lte`, `lte_now`, `gt_loaded`. `value` is JSON text.
	Condition : { field : Str, compare : Str, value : Str }

	## The order of `page`: `asc`, `desc` or `by_id_order`.
	Order : { field : Str, desc : Bool }

	## Load one row by id, under the key `table`.
	by_id : Str, Str -> Query
	by_id = |table, id| ById({ key: table, table, id })

	## `by_id` with the result under `key`, so that one op can load two rows of a table:
	## `Query.by_id_as("payer", "wallet", input.from)`.
	by_id_as : Str, Str, Str -> Query
	by_id_as = |key, table, id| ById({ key, table, id })

	## Load the rows of `table` whose `field` equals `value`, under `key`.
	find : Str, Str, Str, Str -> Query
	find = |key, table, field, value| Find({ key, table, field, value })

	## Load every row of `table`, under `key`; filter in `decide`.
	all : Str, Str -> Query
	all = |key, table| All({ key, table })

	## Load the row of `table` whose id is the caller's subject, under the key `table`.
	mine : Str -> Query
	mine = |table| Mine({ key: table, table })

	## Load the rows of `table` whose `field` is the caller's subject, under `key`.
	find_mine : Str, Str, Str -> Query
	find_mine = |key, table, field| FindMine({ key, table, field })

	## Follow references: load the rows of `table` whose ids are in `field` (a `Str` or a
	## `List(Str)`) of the rows that the earlier query with the key `from` loaded, under
	## `key`:
	##
	## ```
	## load: |input| [Query.by_id("job", input.id), Query.refs("owner", "wallet", "job", "wallet_id")],
	## ```
	##
	## `loaded.owner` is a `List(Wallet)`: each row once, in the order it is first named,
	## without those that do not exist; empty when `from` found nothing. Works from every
	## kind of query, and from another `refs`.
	refs : Str, Str, Str, Str -> Query
	refs = |key, table, from, field| Refs({ key, table, from, field })

	## Count the rows of `table` and add up whole-number `fields` of theirs, by the `Str`
	## in their field `by` (`""` for all rows together), under `key`:
	##
	## ```
	## load: |_| [Query.sums("wallets", "wallet", "kind", ["balance_cents"])],
	## # loaded.wallets : List({ kind : Str, rows : I64, balance_cents : I64 })
	## ```
	##
	## Reads every row, without the limit of `all` and without handing the rows to
	## `decide`; keep running totals in a row instead when a busy op needs them. A row
	## without one of the fields adds nothing to it, one without `by` counts under "".
	sums : Str, Str, Str, List(Str) -> Query
	sums = |key, table, by, fields| Sums({ key, table, by, fields })

	## Load one page of the rows of `table` that meet every condition of `filter`:
	##
	## ```
	## load: |input| [
	##     Query.page("tasks", "task", {
	##         filter: [Query.eq("state", "open"), Query.eq_given("owner", input.?owner)],
	##         order: Query.desc("due"),
	##         after: input.?cursor,
	##         limit: input.?limit ?? 20,
	##     }),
	## ],
	## ```
	##
	## `loaded.tasks` is `{ rows : List(Task), next_cursor : Str }`: return `next_cursor`
	## as the op's, it is `""` on the last page. A cursor that is not from this query's
	## order answers 400 `invalid_input` at `/cursor`. Fast with
	## `Op.index(op, "task", ["state", "due"])`: the fields compared with `eq`, then the
	## one ordered by.
	page : Str, Str, { filter : List(Query.Condition), order : Query.Order, after : Try(Str, _e), limit : U64 } -> Query
	page = |key, table, { filter, order, after, limit }| {
		cursor = match after {
			Ok(c) => c
			Err(_) => ""
		}
		Page({ key, table, filter, order, after: cursor, limit })
	}

	## `field` equals `value` (a `Str`, number or `Bool`).
	eq = |field, value| { field, compare: "eq", value: Json.to_str(value) }

	## `field` equals the value when there is one, and anything otherwise: an optional
	## filter, `Query.eq_given("owner", input.?owner)`.
	eq_given = |field, value|
		match value {
			Ok(v) => { field, compare: "eq", value: Json.to_str(v) }
			Err(_) => { field, compare: "any", value: "null" }
		}

	## `field` is the caller's subject (`Op.auth`); with no caller, the page is empty.
	eq_caller : Str -> Query.Condition
	eq_caller = |field| { field, compare: "caller", value: "null" }

	## `field` is greater than `value`. A row without the field meets no range.
	gt = |field, value| { field, compare: "gt", value: Json.to_str(value) }

	## `field` is greater than or equal to `value`.
	gte = |field, value| { field, compare: "gte", value: Json.to_str(value) }

	## `field` is less than `value`.
	lt = |field, value| { field, compare: "lt", value: Json.to_str(value) }

	## `field` is less than or equal to `value`.
	lte = |field, value| { field, compare: "lte", value: Json.to_str(value) }

	## `field`, in milliseconds since 1970 as `loaded.now_ms` is, is now or earlier: what
	## is due. A row without the field is never due.
	lte_now : Str -> Query.Condition
	lte_now = |field| { field, compare: "lte_now", value: "null" }

	## `field` is greater than `of` of the row that the earlier query with the key `from`
	## loaded: read on from a stored position. Without that row, anything goes.
	gt_loaded : Str, Str, Str -> Query.Condition
	gt_loaded = |field, from, of| { field, compare: "gt_loaded", value: JsonText.object([("from", JsonText.str(from)), ("field", JsonText.str(of))]) }

	## Smallest first, ties by id. Rows without the field come first.
	asc : Str -> Query.Order
	asc = |field| { field, desc: Bool.False }

	## Largest first, ties by id downwards. Rows without the field come last.
	desc : Str -> Query.Order
	desc = |field| { field, desc: Bool.True }

	## By id (ids are hashes, so this is stable but means nothing to a reader).
	by_id_order : Query.Order
	by_id_order = { field: "", desc: Bool.False }

	## Load the topics the live-channel connection running the op is subscribed to,
	## in the order subscribed, under `key` (a `List(Str)`; empty outside a
	## live-channel op).
	topics : Str -> Query
	topics = |key| Topics({ key: key })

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
			Mine({ key, table }) =>
				JsonText.object([("kind", JsonText.str("by_caller")), ("key", JsonText.str(key)), ("table", JsonText.str(table))])
			FindMine({ key, table, field }) =>
				JsonText.object([("kind", JsonText.str("find_caller")), ("key", JsonText.str(key)), ("table", JsonText.str(table)), ("field", JsonText.str(field))])
			Topics({ key }) =>
				JsonText.object([("kind", JsonText.str("topics")), ("key", JsonText.str(key))])
			Sums({ key, table, by, fields }) =>
				JsonText.object([("kind", JsonText.str("sums")), ("key", JsonText.str(key)), ("table", JsonText.str(table)), ("by", JsonText.str(by)), ("fields", JsonText.array(fields.map(JsonText.str)))])
			Refs({ key, table, from, field }) =>
				JsonText.object([("kind", JsonText.str("refs")), ("key", JsonText.str(key)), ("table", JsonText.str(table)), ("from", JsonText.str(from)), ("field", JsonText.str(field))])
			Page({ key, table, filter, order, after, limit }) => {
				conditions = filter.map(|c| JsonText.object([("field", JsonText.str(c.field)), ("compare", JsonText.str(c.compare)), ("value", c.value)]))
				JsonText.object([("kind", JsonText.str("page")), ("key", JsonText.str(key)), ("table", JsonText.str(table)), ("where", JsonText.array(conditions)), ("order", JsonText.str(order.field)), ("desc", if order.desc "true" else "false"), ("after", JsonText.str(after)), ("limit", limit.to_str())])
			}
		}
}

expect Query.to_json(Query.by_id("customer", "c1")) == "{\"kind\":\"by_id\",\"key\":\"customer\",\"table\":\"customer\",\"id\":\"c1\"}"
expect Query.to_json(Query.find("by_name", "customer", "name", "Acme")) == "{\"kind\":\"find\",\"key\":\"by_name\",\"table\":\"customer\",\"field\":\"name\",\"value\":\"Acme\"}"
expect Query.to_json(Query.mine("member")) == "{\"kind\":\"by_caller\",\"key\":\"member\",\"table\":\"member\"}"
expect Query.to_json(Query.find_mine("notes", "note", "owner")) == "{\"kind\":\"find_caller\",\"key\":\"notes\",\"table\":\"note\",\"field\":\"owner\"}"
expect Query.to_json(Query.refs("owner", "wallet", "job", "wallet_id")) == "{\"kind\":\"refs\",\"key\":\"owner\",\"table\":\"wallet\",\"from\":\"job\",\"field\":\"wallet_id\"}"
expect Query.to_json(Query.sums("w", "wallet", "kind", ["cents"])) == "{\"kind\":\"sums\",\"key\":\"w\",\"table\":\"wallet\",\"by\":\"kind\",\"fields\":[\"cents\"]}"
expect Query.to_json(Query.by_id_as("payer", "wallet", "w1")) == "{\"kind\":\"by_id\",\"key\":\"payer\",\"table\":\"wallet\",\"id\":\"w1\"}"
expect Query.gt_loaded("seq", "box", "cursor").value == "{\"from\":\"box\",\"field\":\"cursor\"}"
expect Query.to_json(Query.topics("mine")) == "{\"kind\":\"topics\",\"key\":\"mine\"}"

expect {
	no_owner : Try(Str, [MissingField])
	no_owner = Err(MissingField)
	q = Query.page("tasks", "task", { filter: [Query.eq("state", "open"), Query.gte("due", 3.U64), Query.eq_given("owner", no_owner)], order: Query.desc("due"), after: Ok("abc"), limit: 20 })
	Query.to_json(q) == "{\"kind\":\"page\",\"key\":\"tasks\",\"table\":\"task\",\"where\":[{\"field\":\"state\",\"compare\":\"eq\",\"value\":\"open\"},{\"field\":\"due\",\"compare\":\"gte\",\"value\":3},{\"field\":\"owner\",\"compare\":\"any\",\"value\":null}],\"order\":\"due\",\"desc\":true,\"after\":\"abc\",\"limit\":20}"
}
expect {
	q = Query.page("mine", "task", { filter: [Query.eq_caller("owner"), Query.eq_given("state", Ok("open"))], order: Query.by_id_order, after: Err(MissingField), limit: 5 })
	Query.to_json(q) == "{\"kind\":\"page\",\"key\":\"mine\",\"table\":\"task\",\"where\":[{\"field\":\"owner\",\"compare\":\"caller\",\"value\":null},{\"field\":\"state\",\"compare\":\"eq\",\"value\":\"open\"}],\"order\":\"\",\"desc\":false,\"after\":\"\",\"limit\":5}"
}
