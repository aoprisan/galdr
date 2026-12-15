import JsonText

## A change described as data. `decide` returns effects; the host applies them in one
## transaction, and only if each effect's class is in the op's declared `effects`.
## Row fields are stored as JSON object text, encoded from a record.
Effect := [
	Insert({ table : Str, id : Str, fields : Str }),
	Update({ table : Str, id : Str, version : U64, fields : Str }),
	Delete({ table : Str, id : Str, version : U64 }),
	External({ service : Str, request : Str }),
	Money({ amount_cents : U64, currency : Str, to : Str }),
].{
	## Insert a row. `row` is any record; it is stored as its JSON encoding.
	insert = |table, id, row| Insert({ table, id, fields: Json.to_str(row) })

	## Update the given fields of a row, if it is still at `version` (else `plan_stale`).
	update = |table, id, version, fields| Update({ table, id, version, fields: Json.to_str(fields) })

	## Delete a row, if it is still at `version`.
	delete : Str, Str, U64 -> Effect
	delete = |table, id, version| Delete({ table, id, version })

	## Call an external service. `request` is any value; it is sent as its JSON encoding.
	external = |service, request| External({ service, request: Json.to_str(request) })

	## Move money. Always needs a human approval.
	money : U64, Str, Str -> Effect
	money = |amount_cents, currency, to| Money({ amount_cents, currency, to })

	## The effect class an op must declare to return this effect.
	class : Effect -> [Write, External, Money]
	class = |effect|
		match effect {
			Insert(_) => Write
			Update(_) => Write
			Delete(_) => Write
			External(_) => External
			Money(_) => Money
		}

	## The effect as the host reads it.
	to_json : Effect -> Str
	to_json = |effect|
		match effect {
			Insert({ table, id, fields }) =>
				JsonText.object([("kind", JsonText.str("insert")), ("table", JsonText.str(table)), ("id", JsonText.str(id)), ("fields", fields)])
			Update({ table, id, version, fields }) =>
				JsonText.object([("kind", JsonText.str("update")), ("table", JsonText.str(table)), ("id", JsonText.str(id)), ("version", version.to_str()), ("fields", fields)])
			Delete({ table, id, version }) =>
				JsonText.object([("kind", JsonText.str("delete")), ("table", JsonText.str(table)), ("id", JsonText.str(id)), ("version", version.to_str())])
			External({ service, request }) =>
				JsonText.object([("kind", JsonText.str("external")), ("service", JsonText.str(service)), ("request", request)])
			Money({ amount_cents, currency, to }) =>
				JsonText.object([("kind", JsonText.str("money")), ("amount_cents", amount_cents.to_str()), ("currency", JsonText.str(currency)), ("to", JsonText.str(to))])
		}
}

expect Effect.to_json(Effect.insert("invoice", "inv_1", { total_cents: 5.U64 })) == "{\"kind\":\"insert\",\"table\":\"invoice\",\"id\":\"inv_1\",\"fields\":{\"total_cents\":5}}"
expect Effect.to_json(Effect.delete("invoice", "inv_1", 2)) == "{\"kind\":\"delete\",\"table\":\"invoice\",\"id\":\"inv_1\",\"version\":2}"
expect Effect.class(Effect.money(100, "EUR", "acct_1")) == Money
expect Effect.class(Effect.insert("t", "i", { a: 1.U64 })) == Write
