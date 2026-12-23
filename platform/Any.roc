import Codec

## Any JSON value, for a field whose shape the app does not know or does not care about:
## a form's answers, a webhook's payload, settings another program owns. Use it as the
## type of a field in an op's input, loaded rows or output, in a service's request or
## answer, or in a source's event. Its schema is `{}`: anything goes.
##
## Numbers are kept as text (`Number("1.50")`) and written back as the same value (a
## fraction to 17 digits).
## Validate what you use: nothing in it was checked beyond being JSON at most 64 levels
## deep. Text in it is as untrusted as its author.
Any := [Null, Boolean(Bool), Number(Str), Text(Str), Items(List(Any)), Members(List({ name : Str, value : Any }))].{

	## The value of member `name`: `Err(NotFound)` when there is none, or no object.
	get : Any, Str -> Try(Any, [NotFound])
	get = |any, name|
		match any {
			Members(members) =>
				match members.find_first(|m| m.name == name) {
					Ok(m) => Ok(m.value)
					Err(_) => Err(NotFound)
				}
			_ => Err(NotFound)
		}

	parser_for : Codec.Format -> (Codec.State -> Try({ value : Any, rest : Codec.State }, Codec.Err))
	parser_for = |_| |state|
		Codec.any(
			state,
			{
				null: Null,
				boolean: |b| Boolean(b),
				number: |n| Number(n),
				text: |t| Text(t),
				items: |list| Items(list),
				members: |list| Members(list),
			},
		)

	encoder_for : encoding -> (Any, state -> Try(state, err))
		where [
			encoding.encode_null : state -> Try(state, err),
			encoding.encode_bool : Bool, state -> Try(state, err),
			encoding.encode_str : Str, state -> Try(state, err),
			encoding.encode_i128 : I128, state -> Try(state, err),
			encoding.encode_dec : Dec, state -> Try(state, err),
			encoding.encode_f64 : F64, state -> Try(state, [Infinity, NaN, NegativeInfinity]),
			encoding.encode_list : state, U64, (c, (c, (state -> Try(state, err)) -> Try(c, err)) -> Try(c, err)) -> Try(state, err),
			encoding.encode_record : state, U64, (r, (r, Str, (state -> Try(state, err)) -> Try(r, err)) -> Try(r, err)) -> Try(state, err),
		]
	encoder_for = |encoding| {
		Encoding : encoding
		|self, state|
			match self {
				Null => Encoding.encode_null(state)
				Boolean(b) => Encoding.encode_bool(b, state)
				Text(t) => Encoding.encode_str(t, state)
				Number(n) =>
					match Codec.number_kind(n) {
						Whole(i) => Encoding.encode_i128(i, state)
						Decimal(d) => Encoding.encode_dec(d, state)
						Float(f) =>
							match Encoding.encode_f64(f, state) {
								Ok(done) => Ok(done)
								Err(_) => Encoding.encode_null(state)
							}
						NoNumber => Encoding.encode_null(state)
					}
				Items(items) =>
					Encoding.encode_list(
						state,
						items.len(),
						|start, write_item|
							items.fold(
								Ok(start),
								|acc, item|
									match acc {
										Ok(s) => write_item(s, |inner| Any.encoder_for(encoding)(item, inner))
										Err(e) => Err(e)
									},
							),
					)
				Members(members) =>
					Encoding.encode_record(
						state,
						members.len(),
						|start, write_field|
							members.fold(
								Ok(start),
								|acc, m|
									match acc {
										Ok(s) => write_field(s, m.name, |inner| Any.encoder_for(encoding)(m.value, inner))
										Err(e) => Err(e)
									},
							),
					)
			}
	}
}

# Tests

Form : { id : Str, answers : Any }

round : Str -> Str
round = |json| {
	parsed : Try(Form, Codec.Err)
	parsed = Codec.parse(json)
	match parsed {
		Ok(form) => Json.to_str(form)
		Err(Invalid({ path, message })) => "${path}: ${message}"
		Err(Unsupported(what)) => what
	}
}

expect round("{\"id\":\"f\", \"answers\" : { \"vat-id\":[null, true, 12,-1.50, \"q\\\"\\u00e9\"],\"\":{},\"x\":[]} }") == "{\"answers\":{\"vat-id\":[null,true,12,-1.5,\"q\\\"é\"],\"\":{},\"x\":[]},\"id\":\"f\"}"
expect round("{\"id\":\"f\",\"answers\":1e3}") == "{\"answers\":1000,\"id\":\"f\"}" or round("{\"id\":\"f\",\"answers\":1e3}") == "{\"answers\":1000.0,\"id\":\"f\"}"
expect round("{\"id\":\"f\",\"answers\":170141183460469231731687303715884105727}").contains("170141183460469231731687303715884105727")
expect round("{\"id\":\"f\",\"answers\":{\"a\":[1e999]}}") == "/answers/a/0: not a number that can be kept"
expect round("{\"id\":\"f\",\"answers\":{\"a\":[1,]}}").starts_with("/answers/a/1: ")
expect round("{\"id\":\"f\",\"answers\":tru}").starts_with("/answers: ")
expect round("{\"id\":\"f\",\"answers\":${Str.repeat("[", 80)}${Str.repeat("]", 80)}}").ends_with("nested more than 64 levels deep")
expect {
	parsed : Try(Form, Codec.Err)
	parsed = Codec.parse("{\"id\":\"f\",\"answers\":{\"vat-id\":\"RO1\"}}")
	match parsed {
		Ok(form) =>
			match Any.get(form.answers, "vat-id") {
				Ok(Text(t)) => t == "RO1" and Any.get(form.answers, "no").is_err()
				_ => Bool.False
			}
		Err(_) => Bool.False
	}
}
expect {
	f : Form -> {}
	f = |_| {}
	Codec.schema_of_arg(f, []) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"answers\":{},\"id\":{\"type\":\"string\"}},\"required\":[\"answers\",\"id\"]}")
}
