import Codec

## A value or JSON `null`, for a field that is always there but may have nothing to say:
## an entry's `memo`, the `finished_at_ms` of a job that runs. Use it in loaded rows, in
## outputs and in what a service is sent. For an input field a caller may leave out, use an
## optional field (`memo ?: Str`) instead. Its schema is the value's, or null.
Maybe(a) := [Given(a), Nothing].{

	## The value, or `other` when there is none.
	with_default : Maybe(a), a -> a
	with_default = |maybe, other|
		match maybe {
			Given(value) => value
			Nothing => other
		}

	## What an optional field holds: `Maybe.from(input.?memo)`.
	from : Try(a, _err) -> Maybe(a)
	from = |try|
		match try {
			Ok(value) => Given(value)
			Err(_) => Nothing
		}

	parser_for : Codec.Format -> (Codec.State -> Try({ value : Maybe(a), rest : Codec.State }, Codec.Err)) where [a.parser_for : Codec.Format -> (Codec.State -> Try({ value : a, rest : Codec.State }, Codec.Err))]
	parser_for = |format| |state| {
		Value : a
		match Codec.nullable(state) {
			Null(rest) => Ok({ value: Nothing, rest })
			Value(at, close) => {
				parsed = Value.parser_for(format)(at)?
				Ok({ value: Given(parsed.value), rest: close(parsed.rest) })
			}
		}
	}

	encoder_for : encoding -> (Maybe(a), state -> Try(state, err))
		where [
			a.encoder_for : encoding -> (a, state -> Try(state, err)),
			encoding.encode_null : state -> Try(state, err),
		]
	encoder_for = |encoding| {
		Encoding : encoding
		Value : a
		|self, state|
			match self {
				Nothing => Encoding.encode_null(state)
				Given(value) => Value.encoder_for(encoding)(value, state)
			}
	}
}

# Tests

Note : { id : Str, memo : Maybe(Str), left : Maybe(I64) }

round : Str -> Str
round = |json| {
	parsed : Try(Note, Codec.Err)
	parsed = Codec.parse(json)
	match parsed {
		Ok(note) => Json.to_str(note)
		Err(Invalid({ path, message })) => "${path}: ${message}"
		Err(Unsupported(what)) => what
	}
}

expect round("{\"id\":\"a\",\"memo\": null,\"left\":3}") == "{\"id\":\"a\",\"left\":3,\"memo\":null}"
expect round("{\"id\":\"a\",\"memo\":\"null\",\"left\":null}") == "{\"id\":\"a\",\"left\":null,\"memo\":\"null\"}"
expect round("{\"id\":\"a\",\"memo\":nul,\"left\":null}").starts_with("/memo: ")
expect round("{\"id\":\"a\",\"left\":null}") == "/memo: missing required field memo"
expect {
	f : Note -> {}
	f = |_| {}
	Codec.schema_of_arg(f, []) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"id\":{\"type\":\"string\"},\"left\":{\"anyOf\":[{\"type\":\"integer\"},{\"type\":\"null\"}]},\"memo\":{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"null\"}]}},\"required\":[\"id\",\"left\",\"memo\"]}")
}
