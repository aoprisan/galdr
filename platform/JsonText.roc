## Small helpers for building JSON text by hand. Values are encoded with the
## builtin `Json.to_str`; these only assemble already-encoded pieces.
JsonText := [].{
	## A Str as a JSON string literal, quoted and escaped.
	str : Str -> Str
	str = |s| Json.to_str(s)

	## A JSON object from (key, already-encoded value) pairs, in order.
	object : List((Str, Str)) -> Str
	object = |pairs| {
		members = pairs.map(|(k, v)| "${JsonText.str(k)}:${v}")
		"{${Str.join_with(members, ",")}}"
	}

	## A field's Roc and JSON names, as the host reads them.
	rename : { field : Str, json_name : Str } -> Str
	rename = |r| object([("roc", str(r.field)), ("json", str(r.json_name))])

	## A JSON array from already-encoded items.
	array : List(Str) -> Str
	array = |items| "[${Str.join_with(items, ",")}]"

	## Name and JSON payload of a tag value, from its derived JSON encoding:
	## `"Tag"` or `{"Tag":payload}`. A payload-less tag has payload `null`.
	tag : Str -> { name : Str, payload : Str }
	tag = |encoded|
		if Str.starts_with(encoded, "\"") {
			{ name: encoded.drop_prefix("\"").drop_suffix("\""), payload: "null" }
		} else {
			inner = encoded.drop_prefix("{\"").drop_suffix("}")
			match Str.split_first(inner, "\":") {
				Ok({ before, after }) => { name: before, payload: after }
				Err(_) => { name: inner, payload: "null" }
			}
		}

	## `CustomerNotFound` -> `customer_not_found`.
	snake_case : Str -> Str
	snake_case = |name| {
		bytes = name.to_utf8().fold(
			[],
			|acc, b|
				if b >= 'A' and b <= 'Z' {
					lower = b + 32
					if acc.is_empty() acc.append(lower) else acc.append('_').append(lower)
				} else {
					acc.append(b)
				},
		)
		Str.from_utf8(bytes) ?? name
	}
}

expect JsonText.snake_case("CustomerNotFound") == "customer_not_found"
expect JsonText.snake_case("Write") == "write"
expect JsonText.tag(Json.to_str(CustomerNotFound)) == { name: "CustomerNotFound", payload: "null" }
expect JsonText.tag(Json.to_str(Conflict({ version: 3.U64 }))) == { name: "Conflict", payload: "{\"version\":3}" }
expect JsonText.object([("a", "1"), ("b", JsonText.str("x\"y"))]) == "{\"a\":1,\"b\":\"x\\\"y\"}"
