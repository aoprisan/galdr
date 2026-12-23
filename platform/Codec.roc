## galdr's JSON format. One format, two modes, so a type needs one `parser_for`:
##
## - `Parse` reads JSON strictly: records are closed (an unknown field is an error,
##   agent-contract section 1), every field is required, and an error names the
##   JSON Pointer of the first bad value.
## - `Schema` reads no input. The type's derived parser runs and each value it asks
##   for appends that value's JSON Schema, so schemas come from the types, as `Json.parse`
##   values do.
##
## Supported shapes: Str, Bool, integers, Dec, F32, F64, List, records, and in `Parse`
## mode tag unions (`"Tag"` or `{"Tag":payload}`, as `Json.to_str` writes them).
## Schemas of tag unions are not supported: a format must name the tag it reads and
## cannot list them.
Codec := [].{
	Err : [Invalid({ path : Str, message : Str }), Unsupported(Str)]

	## `bytes`/`pos`: the input (Parse). `out`: the schema so far (Schema).
	## `open`: per open list or record, items or fields seen. `path`: JSON Pointer parts.
	## `lenient`: skip unknown record fields instead of rejecting them (loaded data only).
	## `rules`: in Schema mode, extra keywords for the value at each JSON Pointer (from
	## the op's checks, `Check.schema_keywords`).
	## Schema mode finds optional fields by probing: `fields` collects every record field's
	## pointer, a probe leaves out the field at `omit`, and `optional` lists the pointers
	## whose probe still parsed (see `schema_text`).
	State : {
		mode : [Parse, Schema],
		lenient : Bool,
		bytes : List(U8),
		pos : U64,
		out : Str,
		open : List(U64),
		path : List(Str),
		omit : Str,
		optional : List(Str),
		fields : List(Str),
		rules : List({ pointer : Str, keywords : List((Str, Str)) }),
	}

	Format := [Default].{
		missing_field : Format, Str -> Err
		missing_field = |_, name| Invalid({ path: "/${escape_pointer(name)}", message: "missing required field ${name}" })

		invalid_value : Format, State -> Err
		invalid_value = |_, s| fail(s, "invalid value")

		rename_field = |_, name| name

		parse_str : Format, State -> Try({ value : Str, rest : State }, Err)
		parse_str = |_, s|
			match s.mode {
				Schema => Ok({ value: "", rest: leaf(s, "\"type\":\"string\"", []) })
				Parse => read_string(ws(s))
			}

		parse_bool : Format, State -> Try({ value : Bool, rest : State }, Err)
		parse_bool = |_, s|
			match s.mode {
				Schema => Ok({ value: Bool.False, rest: leaf(s, "\"type\":\"boolean\"", []) })
				Parse => {
					t = ws(s)
					match literal(t, "true") {
						Ok(rest) => Ok({ value: Bool.True, rest })
						Err(_) =>
							match literal(t, "false") {
								Ok(rest) => Ok({ value: Bool.False, rest })
								Err(_) => Err(fail(t, "expected true or false"))
							}
					}
				}
			}

		parse_u8 : Format, State -> Try({ value : U8, rest : State }, Err)
		parse_u8 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", [("minimum", "0")]) })
				Parse => number(s, "an unsigned integer", Bool.True, U8.from_str)
			}

		parse_u16 : Format, State -> Try({ value : U16, rest : State }, Err)
		parse_u16 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", [("minimum", "0")]) })
				Parse => number(s, "an unsigned integer", Bool.True, U16.from_str)
			}

		parse_u32 : Format, State -> Try({ value : U32, rest : State }, Err)
		parse_u32 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", [("minimum", "0")]) })
				Parse => number(s, "an unsigned integer", Bool.True, U32.from_str)
			}

		parse_u64 : Format, State -> Try({ value : U64, rest : State }, Err)
		parse_u64 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", [("minimum", "0")]) })
				Parse => number(s, "an unsigned integer", Bool.True, U64.from_str)
			}

		parse_u128 : Format, State -> Try({ value : U128, rest : State }, Err)
		parse_u128 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", [("minimum", "0")]) })
				Parse => number(s, "an unsigned integer", Bool.True, U128.from_str)
			}

		parse_i8 : Format, State -> Try({ value : I8, rest : State }, Err)
		parse_i8 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", []) })
				Parse => number(s, "an integer", Bool.True, I8.from_str)
			}

		parse_i16 : Format, State -> Try({ value : I16, rest : State }, Err)
		parse_i16 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", []) })
				Parse => number(s, "an integer", Bool.True, I16.from_str)
			}

		parse_i32 : Format, State -> Try({ value : I32, rest : State }, Err)
		parse_i32 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", []) })
				Parse => number(s, "an integer", Bool.True, I32.from_str)
			}

		parse_i64 : Format, State -> Try({ value : I64, rest : State }, Err)
		parse_i64 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", []) })
				Parse => number(s, "an integer", Bool.True, I64.from_str)
			}

		parse_i128 : Format, State -> Try({ value : I128, rest : State }, Err)
		parse_i128 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"integer\"", []) })
				Parse => number(s, "an integer", Bool.True, I128.from_str)
			}

		parse_dec : Format, State -> Try({ value : Dec, rest : State }, Err)
		parse_dec = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"number\"", []) })
				Parse => number(s, "a number", Bool.False, Dec.from_str)
			}

		parse_f32 : Format, State -> Try({ value : F32, rest : State }, Err)
		parse_f32 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"number\"", []) })
				Parse => number(s, "a number", Bool.False, F32.from_str)
			}

		parse_f64 : Format, State -> Try({ value : F64, rest : State }, Err)
		parse_f64 = |_, s|
			match s.mode {
				Schema => Ok({ value: 0, rest: leaf(s, "\"type\":\"number\"", []) })
				Parse => number(s, "a number", Bool.False, F64.from_str)
			}
		parse_list_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], Err)
		parse_list_start = |_, s|
			match s.mode {
				Schema => Ok(Uncounted(push(emit(s, "{\"type\":\"array\"${keywords_text(s, [])},\"items\":"))))
				Parse => {
					t = ws(s)
					if peek(t) == '[' Ok(Uncounted(push(advance(t)))) else Err(fail(t, "expected an array"))
				}
			}

		parse_list_next : Format, State -> Try([Item(State), Done(State)], Err)
		parse_list_next = |_, s|
			match s.mode {
				# One item stands for all items: emit its schema once, then close the array.
				# The item's pointer ends in `/0`, as a check on a one-item list names it.
				Schema => if top(s) == 0 Ok(Item(bump(set_path(s, "0")))) else Ok(Done(pop(emit(s, "}"))))
				Parse => {
					t = ws(s)
					if peek(t) == ']' Ok(Done(pop(advance(t)))) else Ok(Item(bump(set_path(t, top(t).to_str()))))
				}
			}

		parse_list_after_item : Format, State -> Try([Continue(State), Done(State)], Err)
		parse_list_after_item = |_, s|
			match s.mode {
				Schema => Ok(Continue(s))
				Parse => {
					t = ws(s)
					when_byte = peek(t)
					if when_byte == ',' {
						Ok(Continue(advance(t)))
					} else if when_byte == ']' {
						Ok(Done(pop(advance(t))))
					} else {
						Err(fail(t, "expected , or ] in array"))
					}
				}
			}

		parse_record_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], Err)
		parse_record_start = |_, s|
			match s.mode {
				Schema => Ok(Uncounted(push(emit(s, "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{"))))
				Parse => {
					t = ws(s)
					if peek(t) == '{' Ok(Uncounted(push(advance(t)))) else Err(fail(t, "expected an object"))
				}
			}

		parse_record_field : Format, _, State -> Try(_, Err)
		parse_record_field = |_, names, s|
			match s.mode {
				Schema => {
					# Hand the driver each field in turn (but the one a probe omits); after the
					# last, close the object. `top` counts the fields passed so far.
					var $st = s
					var $i = 0
					var $required = []
					for f in names.iter() {
						pointer = field_pointer(s, f.name())
						if $i == top($st) {
							if pointer == s.omit {
								$st = bump($st)
							} else {
								sep = if Str.ends_with($st.out, "{") "" else ","
								seen = { ..$st, fields: $st.fields.append(pointer) }
								return Ok(Field({ field: f, rest: bump(set_path(emit(seen, "${sep}${Json.to_str(f.name())}:"), f.name())) }))
							}
						}
						if !s.optional.contains(pointer) {
							$required = $required.append(Json.to_str(f.name()))
						}
						$i = $i + 1
					}
					# `{ untrusted : Str }` is untrusted text (agent-contract section 8).
					marker = if $required == ["\"untrusted\""] and $i == 1 ",\"x-untrusted\":true" else ""
					Ok(Done(pop(emit($st, "},\"required\":[${Str.join_with($required, ",")}]${marker}}"))))
				}
				Parse => {
					var $t = ws(s)
					while peek($t) != '}' {
						key = read_string($t)?
						colon = ws(key.rest)
						if peek(colon) != ':' {
							return Err(fail(colon, "expected : after field name"))
						}
						at_value = set_path(advance(colon), key.value)
						for f in names.iter() {
							if f.name() == key.value {
								return Ok(Field({ field: f, rest: bump(at_value) }))
							}
						}
						if !s.lenient {
							return Err(fail(at_value, "unknown field ${key.value}"))
						}
						skipped = ws(skip_value(at_value)?)
						after = peek(skipped)
						if after == ',' {
							$t = ws(advance(skipped))
						} else if after == '}' {
							$t = skipped
						} else {
							return Err(fail(skipped, "expected , or } in object"))
						}
					}
					Ok(Done(pop(advance($t))))
				}
			}

		parse_record_after_field : Format, State -> Try([Continue(State), Done(State)], Err)
		parse_record_after_field = |_, s|
			match s.mode {
				Schema => Ok(Continue(s))
				Parse => {
					t = ws(s)
					next_byte = peek(t)
					if next_byte == ',' {
						Ok(Continue(advance(t)))
					} else if next_byte == '}' {
						Ok(Done(pop(advance(t))))
					} else {
						Err(fail(t, "expected , or } in object"))
					}
				}
			}

		skip_record_field : Format, State -> Try(State, Err)
		skip_record_field = |_, s| Err(fail(s, "unknown field"))

		parse_tag_union : Format, Encoding.ParseTagUnionSpec(a, Format, State, Err), State -> Try({ value : a, rest : State }, Err)
		parse_tag_union = |format, spec, s|
			match s.mode {
				Schema => Err(Unsupported("tag unions have no schema yet"))
				Parse => {
					t = ws(s)
					if peek(t) == '"' {
						name = read_string(t)?
						Encoding.ParseTagUnionSpec.parse(
							spec,
							{
								tag: name.value,
								encoding: format,
								state: name.rest,
								start_payloads: |st, n| if n == 0 Ok(st) else Err(fail(st, "${name.value} needs a payload: write {\"${name.value}\": ...}")),
								next_payload: |st, _, _| Err(fail(st, "unexpected payload")),
								finish_payloads: |st, _| Ok(st),
								missing: fail(t, "unknown tag ${name.value}"),
							},
						)
					} else if peek(t) == '{' {
						name = read_string(ws(advance(t)))?
						colon = ws(name.rest)
						if peek(colon) != ':' {
							return Err(fail(colon, "expected : after tag name"))
						}
						Encoding.ParseTagUnionSpec.parse(
							spec,
							{
								tag: name.value,
								encoding: format,
								state: set_path(push(advance(colon)), name.value),
								start_payloads: |st, n| if n <= 1 Ok(st) else expect_byte(ws(st), '[', "expected [ for a multi-value payload"),
								next_payload: |st, _, _| expect_byte(ws(st), ',', "expected , between payload values"),
								finish_payloads: |st, n| {
									closed = if n <= 1 Ok(st) else expect_byte(ws(st), ']', "expected ] after payload values")
									after = closed?
									expect_byte(ws(pop(after)), '}', "expected } after tag payload")
								},
								missing: fail(t, "unknown tag ${name.value}"),
							},
						)
					} else {
						Err(fail(t, "expected a tag: \"Tag\" or {\"Tag\": payload}"))
					}
				}
			}
	}

	## Read any JSON value at the cursor, building it with `make` (`Any`).
	any = |s, make|
		match s.mode {
			Schema => Ok({ value: make.null, rest: emit(s, "{}") })
			Parse => read_any(s, make)
		}

	## Read `null` at the cursor, or where the value starts and how to go on after it
	## (`Maybe`). In Schema mode always the latter, with `null` as the alternative.
	nullable : State -> [Null(State), Value(State, (State -> State))]
	nullable = |s|
		match s.mode {
			Schema => Value(emit(s, "{\"anyOf\":["), |rest| emit(rest, ",{\"type\":\"null\"}]}"))
			Parse =>
				match literal(ws(s), "null") {
					Ok(rest) => Null(rest)
					Err(_) => Value(s, |rest| rest)
				}
		}

	## How to write the JSON number `n` so that it stays the same value.
	number_kind : Str -> [Whole(I128), Decimal(Dec), Float(F64), NoNumber]
	number_kind = |n|
		match I128.from_str(n) {
			Ok(i) => Whole(i)
			Err(_) => {
				exact = !(n.contains("e") or n.contains("E")) and decimals(n) <= 18
				match Dec.from_str(n) {
					Ok(d) if exact => Decimal(d)
					_ =>
						match F64.from_str(n) {
							Ok(f) => if (f - f == 0) Float(f) else NoNumber
							Err(_) => NoNumber
						}
				}
			}
		}

	## Parse JSON text strictly into any supported type.
	parse : Str -> Try(a, Err) where [a.parser_for : Format -> (State -> Try({ value : a, rest : State }, Err))]
	parse = |text| {
		Value : a
		parsed = Value.parser_for(Format.Default)(start(Parse, text))?
		end = ws(parsed.rest)
		if end.pos < end.bytes.len() Err(fail(end, "unexpected text after the value")) else Ok(parsed.value)
	}

	## Like `parse`, but records ignore fields the type does not have. For data the host
	## loads (stored rows, `now`, `idempotency_key`), where the op's type names a subset.
	parse_lenient : Str -> Try(a, Err) where [a.parser_for : Format -> (State -> Try({ value : a, rest : State }, Err))]
	parse_lenient = |text| {
		Value : a
		parsed = Value.parser_for(Format.Default)({ ..start(Parse, text), lenient: Bool.True })?
		end = ws(parsed.rest)
		if end.pos < end.bytes.len() Err(fail(end, "unexpected text after the value")) else Ok(parsed.value)
	}

	## The JSON Schema of the argument type of `f`, with `rules` (extra keywords by
	## JSON Pointer) written into it. `f` is never called.
	schema_of_arg : (a -> _b), List({ pointer : Str, keywords : List((Str, Str)) }) -> Try(Str, Err) where [a.parser_for : Format -> (State -> Try({ value : a, rest : State }, Err))]
	schema_of_arg = |_f, rules| {
		Value : a
		schema_text(Value.parser_for(Format.Default), rules)
	}

	## A sample of the argument type of `f`: every optional field present, every list
	## with one item, strings empty, numbers 0. Running an op's checks on it names
	## every check, so their keywords can go into the schema. `f` is never called.
	sample_of_arg : (a -> _b) -> Try(a, Err) where [a.parser_for : Format -> (State -> Try({ value : a, rest : State }, Err))]
	sample_of_arg = |_f| {
		Value : a
		Ok(Value.parser_for(Format.Default)(start(Schema, ""))?.value)
	}

	## The JSON Schema of the `output` type that `f` decides. `f` is never called.
	schema_of_output : (_a, _b -> Try({ output : o, effects : _e }, _err)) -> Try(Str, Err) where [o.parser_for : Format -> (State -> Try({ value : o, rest : State }, Err))]
	schema_of_output = |_f| {
		Value : o
		schema_text(Value.parser_for(Format.Default), [])
	}
}

read_any = |s, make| {
	t = ws(s)
	b = peek(t)
	if b == '"' {
		text = read_string(t)?
		Ok({ value: (make.text)(text.value), rest: text.rest })
	} else if b == '[' or b == '{' {
		if t.open.len() >= 64 {
			return Err(fail(t, "nested more than 64 levels deep"))
		}
		closing = if (b == '[') ']' else '}'
		var $t = ws(push(advance(t)))
		var $items = []
		var $members = []
		if peek($t) == closing {
			return Ok({ value: if (b == '[') (make.items)([]) else (make.members)([]), rest: pop(advance($t)) })
		}
		while Bool.True {
			if b == '[' {
				$t = bump(set_path($t, top($t).to_str()))
			} else {
				key = read_string($t)?
				colon = ws(key.rest)
				if peek(colon) != ':' {
					return Err(fail(colon, "expected : after field name"))
				}
				$t = set_path(advance(colon), key.value)
			}
			name = $t.path.last() ?? ""
			inner = read_any($t, make)?
			if b == '[' {
				$items = $items.append(inner.value)
			} else {
				$members = $members.append({ name, value: inner.value })
			}
			$t = ws(inner.rest)
			if peek($t) == closing {
				return Ok({ value: if (b == '[') (make.items)($items) else (make.members)($members), rest: pop(advance($t)) })
			}
			if peek($t) != ',' {
				return Err(fail($t, "expected , or the end of the array or object"))
			}
			$t = ws(advance($t))
		}
	} else if is_number_byte(b) {
		var $end = t.pos
		while $end < t.bytes.len() and is_number_byte(t.bytes.get($end) ?? 0) {
			$end = $end + 1
		}
		token = Str.from_utf8(t.bytes.sublist({ start: t.pos, len: $end - t.pos })) ?? ""
		match Codec.number_kind(token) {
			NoNumber => Err(fail(t, "not a number that can be kept"))
			_ => Ok({ value: (make.number)(token), rest: { ..t, pos: $end } })
		}
	} else {
		match literal(t, "null") {
			Ok(rest) => Ok({ value: make.null, rest })
			Err(_) =>
				match literal(t, "true") {
					Ok(rest) => Ok({ value: (make.boolean)(Bool.True), rest })
					Err(_) =>
						match literal(t, "false") {
							Ok(rest) => Ok({ value: (make.boolean)(Bool.False), rest })
							Err(_) => Err(fail(t, "expected a JSON value"))
						}
				}
		}
	}
}

## Digits after the point.
decimals : Str -> U64
decimals = |n|
	match Str.split_first(n, ".") {
		Ok({ after, .. }) => after.to_utf8().len()
		Err(_) => 0
	}

start : [Parse, Schema], Str -> Codec.State
start = |mode, text| { mode, lenient: Bool.False, bytes: Str.to_utf8(text), pos: 0, out: "", open: [], path: [], omit: "", optional: [], fields: [], rules: [] }

## The JSON Schema a derived parser describes. A first pass lists the record fields;
## a field is optional when the parser still succeeds with that field left out (a
## required one makes the driver call `missing_field`); the last pass writes `required`
## without the optional ones.
schema_text : (Codec.State -> Try({ value : _a, rest : Codec.State }, Codec.Err)), List({ pointer : Str, keywords : List((Str, Str)) }) -> Try(Str, Codec.Err)
schema_text = |parser, rules| {
	blank = { ..start(Schema, ""), rules }
	first = parser(blank)?
	optional = first.rest.fields.keep_if(|pointer| parser({ ..blank, omit: pointer }).is_ok())
	final = parser({ ..blank, optional })?
	Ok(final.rest.out)
}

## A scalar's schema: `{type, defaults..., rules...}`. A rule replaces a default with the
## same keyword (a check's `minimum` over an unsigned type's `0`).
leaf : Codec.State, Str, List((Str, Str)) -> Codec.State
leaf = |s, type_keyword, defaults| emit(s, "{${type_keyword}${keywords_text(s, defaults)}}")

## `,"key":value` for each default and each rule at the current value's pointer.
keywords_text : Codec.State, List((Str, Str)) -> Str
keywords_text = |s, defaults| {
	pointer = value_pointer(s)
	ruled = s.rules.keep_if(|r| r.pointer == pointer).fold([], |acc, r| acc.concat(r.keywords))
	kept = defaults.keep_if(|(key, _)| !ruled.any(|(k, _)| k == key))
	kept.concat(ruled).map(|(key, value)| ",${Json.to_str(key)}:${value}").fold("", Str.concat)
}

## The JSON Pointer of the value being read.
value_pointer : Codec.State -> Str
value_pointer = |s| s.path.keep_if(|p| !p.is_empty()).map(|p| "/${escape_pointer(p)}").fold("", Str.concat)

## The pointer of field `name` in the record being read (the record's own part is last).
field_pointer : Codec.State, Str -> Str
field_pointer = |s, name| Str.join_with(s.path.drop_last(1).append(name).map(|part| "/${escape_pointer(part)}"), "")

emit : Codec.State, Str -> Codec.State
emit = |s, text| { ..s, out: Str.concat(s.out, text) }

push : Codec.State -> Codec.State
push = |s| { ..s, open: s.open.append(0), path: s.path.append("") }

pop : Codec.State -> Codec.State
pop = |s| { ..s, open: s.open.drop_last(1), path: s.path.drop_last(1) }

top : Codec.State -> U64
top = |s| s.open.last() ?? 0

bump : Codec.State -> Codec.State
bump = |s| { ..s, open: s.open.drop_last(1).append(top(s) + 1) }

set_path : Codec.State, Str -> Codec.State
set_path = |s, part| { ..s, path: s.path.drop_last(1).append(part) }

escape_pointer : Str -> Str
escape_pointer = |part| Str.join_with(Str.split_on(Str.join_with(Str.split_on(part, "~"), "~0"), "/"), "~1")

fail : Codec.State, Str -> Codec.Err
fail = |s, message| {
	path = s.path.keep_if(|p| !p.is_empty()).map(escape_pointer).fold("", |acc, p| "${acc}/${p}")
	Invalid({ path, message })
}

## The byte at the cursor, or 0 at the end of input.
peek : Codec.State -> U8
peek = |s| s.bytes.get(s.pos) ?? 0

advance : Codec.State -> Codec.State
advance = |s| { ..s, pos: s.pos + 1 }

ws : Codec.State -> Codec.State
ws = |s| {
	var $pos = s.pos
	while $pos < s.bytes.len() and [' ', '\t', '\n', '\r'].contains(s.bytes.get($pos) ?? 0) {
		$pos = $pos + 1
	}
	{ ..s, pos: $pos }
}

expect_byte : Codec.State, U8, Str -> Try(Codec.State, Codec.Err)
expect_byte = |s, byte, message| if peek(s) == byte Ok(advance(s)) else Err(fail(s, message))

literal : Codec.State, Str -> Try(Codec.State, [NoMatch])
literal = |s, word| {
	w = Str.to_utf8(word)
	if s.bytes.sublist({ start: s.pos, len: w.len() }) == w Ok({ ..s, pos: s.pos + w.len() }) else Err(NoMatch)
}

## Skip one JSON value at the cursor, after whitespace. Checks strings and bracket
## nesting only; the skipped value is never used.
skip_value : Codec.State -> Try(Codec.State, Codec.Err)
skip_value = |s| {
	var $t = ws(s)
	var $depth = 0.U64
	var $started = Bool.False
	while !$started or $depth > 0 {
		$started = Bool.True
		b = peek($t)
		if b == '"' {
			str = read_string($t)?
			$t = str.rest
		} else if b == '{' or b == '[' {
			$depth = $depth + 1
			$t = advance($t)
		} else if b == '}' or b == ']' {
			if $depth == 0 {
				return Err(fail($t, "expected a value"))
			}
			$depth = $depth - 1
			$t = advance($t)
		} else if $t.pos >= $t.bytes.len() {
			return Err(fail($t, "unexpected end of input"))
		} else if [',', ':', ' ', '\t', '\n', '\r'].contains(b) {
			$t = advance($t)
		} else {
			# A number or literal: up to the next delimiter.
			while $t.pos < $t.bytes.len() and ![',', ':', '}', ']', ' ', '\t', '\n', '\r'].contains(peek($t)) {
				$t = advance($t)
			}
		}
	}
	Ok($t)
}

## A JSON number token at the cursor, after whitespace.
number : Codec.State, Str, Bool, (Str -> Try(n, _)) -> Try({ value : n, rest : Codec.State }, Codec.Err)
number = |s, what, integer, from_str| {
	t = ws(s)
	var $end = t.pos
	while $end < t.bytes.len() and is_number_byte(t.bytes.get($end) ?? 0) {
		$end = $end + 1
	}
	token = Str.from_utf8(t.bytes.sublist({ start: t.pos, len: $end - t.pos })) ?? ""
	fractional = Str.contains(token, ".") or Str.contains(token, "e") or Str.contains(token, "E")
	if token.is_empty() or (integer and fractional) {
		Err(fail(t, "expected ${what}"))
	} else {
		match from_str(token) {
			Ok(value) => Ok({ value, rest: { ..t, pos: $end } })
			Err(_) => Err(fail(t, "expected ${what}, got ${token}"))
		}
	}
}

is_number_byte : U8 -> Bool
is_number_byte = |b| (b >= '0' and b <= '9') or b == '-' or b == '+' or b == '.' or b == 'e' or b == 'E'

## A JSON string at the cursor (no leading whitespace), unescaped.
read_string : Codec.State -> Try({ value : Str, rest : Codec.State }, Codec.Err)
read_string = |s| {
	if peek(s) != '"' {
		return Err(fail(s, "expected a string"))
	}
	var $pos = s.pos + 1
	var $out = []
	while $pos < s.bytes.len() {
		b = s.bytes.get($pos) ?? 0
		if b == '"' {
			value = Str.from_utf8($out) ?? ""
			return Ok({ value, rest: { ..s, pos: $pos + 1 } })
		} else if b == '\\' {
			e = s.bytes.get($pos + 1) ?? 0
			if e == 'u' {
				unit = hex4(s.bytes, $pos + 2)?
				if unit >= 0xD800 and unit <= 0xDBFF and s.bytes.get($pos + 6) == Ok('\\') and s.bytes.get($pos + 7) == Ok('u') {
					low = hex4(s.bytes, $pos + 8)?
					code_point = 0x10000 + ((unit - 0xD800) * 0x400) + (low - 0xDC00)
					$out = append_utf8($out, code_point)
					$pos = $pos + 12
				} else {
					$out = append_utf8($out, unit)
					$pos = $pos + 6
				}
			} else {
				unescaped = match e {
					'"' => Ok('"')
					'\\' => Ok('\\')
					'/' => Ok('/')
					'b' => Ok(8)
					'f' => Ok(12)
					'n' => Ok('\n')
					'r' => Ok('\r')
					't' => Ok('\t')
					_ => Err(fail({ ..s, pos: $pos }, "invalid escape in string"))
				}
				$out = $out.append(unescaped?)
				$pos = $pos + 2
			}
		} else {
			$out = $out.append(b)
			$pos = $pos + 1
		}
	}
	Err(fail(s, "unterminated string"))
}

hex4 : List(U8), U64 -> Try(U64, Codec.Err)
hex4 = |bytes, at| {
	var $value = 0
	for i in [0, 1, 2, 3] {
		b = bytes.get(at + i) ?? 0
		digit = if b >= '0' and b <= '9' {
			Ok(b - '0')
		} else if b >= 'a' and b <= 'f' {
			Ok(b - 'a' + 10)
		} else if b >= 'A' and b <= 'F' {
			Ok(b - 'A' + 10)
		} else {
			Err(Invalid({ path: "", message: "invalid \\u escape" }))
		}
		$value = $value * 16 + (digit?).to_u64()
	}
	Ok($value)
}

append_utf8 : List(U8), U64 -> List(U8)
append_utf8 = |out, cp|
	if cp < 0x80 {
		out.append(cp.to_u8_wrap())
	} else if cp < 0x800 {
		out.append((0xC0 + cp // 0x40).to_u8_wrap()).append((0x80 + cp % 0x40).to_u8_wrap())
	} else if cp < 0x10000 {
		out.append((0xE0 + cp // 0x1000).to_u8_wrap()).append((0x80 + (cp // 0x40) % 0x40).to_u8_wrap()).append((0x80 + cp % 0x40).to_u8_wrap())
	} else {
		out.append((0xF0 + cp // 0x40000).to_u8_wrap()).append((0x80 + (cp // 0x1000) % 0x40).to_u8_wrap()).append((0x80 + (cp // 0x40) % 0x40).to_u8_wrap()).append((0x80 + cp % 0x40).to_u8_wrap())
	}

# Tests

Line : { description : Str, amount_cents : U64 }
In : { customer_id : Str, lines : List(Line), paid : Bool }

expect {
	f : In -> Str
	f = |input| input.customer_id
	Codec.schema_of_arg(f, []) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"customer_id\":{\"type\":\"string\"},\"lines\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"amount_cents\":{\"type\":\"integer\",\"minimum\":0},\"description\":{\"type\":\"string\"}},\"required\":[\"amount_cents\",\"description\"]}},\"paid\":{\"type\":\"boolean\"}},\"required\":[\"customer_id\",\"lines\",\"paid\"]}")
}

expect {
	f : I64, {} -> Try({ output : { total : Dec }, effects : List(Str) }, [Nope])
	f = |_, _| Err(Nope)
	Codec.schema_of_output(f) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"total\":{\"type\":\"number\"}},\"required\":[\"total\"]}")
}

expect {
	parsed : Try(In, Codec.Err)
	parsed = Codec.parse(" { \"paid\": false, \"customer_id\": \"c\\u00e9\\n\", \"lines\": [ {\"description\":\"a\",\"amount_cents\":5}, {\"amount_cents\":7,\"description\":\"\"} ] } ")
	parsed == Ok({ customer_id: "cé\n", lines: [{ description: "a", amount_cents: 5 }, { description: "", amount_cents: 7 }], paid: Bool.False })
}

expect {
	parsed : Try(In, Codec.Err)
	parsed = Codec.parse("{\"customer_id\":\"c\",\"lines\":[{\"description\":\"a\",\"amount_cents\":-5}],\"paid\":true}")
	parsed == Err(Invalid({ path: "/lines/0/amount_cents", message: "expected an unsigned integer, got -5" }))
}

expect {
	parsed : Try(In, Codec.Err)
	parsed = Codec.parse("{\"customer_id\":\"c\",\"lines\":[],\"paid\":true,\"admin\":true}")
	parsed == Err(Invalid({ path: "/admin", message: "unknown field admin" }))
}

expect {
	parsed : Try(In, Codec.Err)
	parsed = Codec.parse("{\"customer_id\":\"c\",\"lines\":[]}")
	parsed == Err(Invalid({ path: "/paid", message: "missing required field paid" }))
}

expect {
	parsed : Try(In, Codec.Err)
	parsed = Codec.parse("{\"customer_id\":\"c\",\"lines\":[],\"paid\":true} x")
	parsed == Err(Invalid({ path: "", message: "unexpected text after the value" }))
}

expect {
	parsed : Try({ customer : Try({ id : Str }, [NotFound]), n : I64 }, Codec.Err)
	parsed = Codec.parse("{\"customer\":{\"Ok\":{\"id\":\"c1\"}},\"n\":-3}")
	parsed == Ok({ customer: Ok({ id: "c1" }), n: -3 })
}

expect {
	parsed : Try({ customer : Try({ id : Str }, [NotFound]) }, Codec.Err)
	parsed = Codec.parse("{\"customer\":{\"Err\":\"NotFound\"}}")
	parsed == Ok({ customer: Err(NotFound) })
}

expect {
	parsed : Try(List(Str), Codec.Err)
	parsed = Codec.parse("[\"\\ud83d\\ude00\", \"a\\\"b\"]")
	parsed == Ok(["😀", "a\"b"])
}

expect {
	parsed : Try({ customer : Try({ id : Str }, [NotFound]), now : Str }, Codec.Err)
	parsed = Codec.parse_lenient("{\"extra\":[1,{\"a\":\"}\"},null],\"customer\":{\"Ok\":{\"name\":\"x\",\"id\":\"c1\",\"n\":-2.5e3}},\"now\":\"t\",\"k\":true}")
	parsed == Ok({ customer: Ok({ id: "c1" }), now: "t" })
}

expect {
	parsed : Try({ id : Str }, Codec.Err)
	parsed = Codec.parse_lenient("{\"id\":\"c\",\"x\":}")
	parsed.is_err()
}

expect {
	parsed : Try({ query : Str, limit ?: U64 }, Codec.Err)
	parsed = Codec.parse("{\"query\":\"q\"}")
	match parsed {
		Ok(r) => r.query == "q" and r.?limit == Err(MissingField)
		Err(_) => Bool.False
	}
}

expect {
	parsed : Try({ query : Str, limit ?: U64 }, Codec.Err)
	parsed = Codec.parse("{\"limit\":7,\"query\":\"q\"}")
	match parsed {
		Ok(r) => r.?limit == Ok(7)
		Err(_) => Bool.False
	}
}

expect {
	f : { query : Str, limit ?: U64, lines : List({ a : Str, b ?: Str }) } -> {}
	f = |_| {}
	Codec.schema_of_arg(f, []) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"limit\":{\"type\":\"integer\",\"minimum\":0},\"lines\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"string\"}},\"required\":[\"a\"]}},\"query\":{\"type\":\"string\"}},\"required\":[\"lines\",\"query\"]}")
}

expect {
	# Same field name in two nested records: each keeps its own optionality.
	f : { a : { x : Str }, b : { x ?: Str } } -> {}
	f = |_| {}
	Codec.schema_of_arg(f, []) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"a\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"x\":{\"type\":\"string\"}},\"required\":[\"x\"]},\"b\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"x\":{\"type\":\"string\"}},\"required\":[]}},\"required\":[\"a\",\"b\"]}")
}

expect {
	# A record of just `untrusted : Str` is untrusted text: its schema says so.
	f : I64, {} -> Try({ output : { name : { untrusted : Str } }, effects : List(Str) }, [Nope])
	f = |_, _| Err(Nope)
	Codec.schema_of_output(f) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"name\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"untrusted\":{\"type\":\"string\"}},\"required\":[\"untrusted\"],\"x-untrusted\":true}},\"required\":[\"name\"]}")
}

expect {
	f : { name : Str, limit ?: U64, lines : List({ amount_cents : U64 }) } -> {}
	f = |_| {}
	rules = [
		{ pointer: "/name", keywords: [("minLength", "1"), ("maxLength", "200")] },
		{ pointer: "/limit", keywords: [("minimum", "1"), ("maximum", "50")] },
		{ pointer: "/lines", keywords: [("minItems", "1"), ("maxItems", "100")] },
		{ pointer: "/lines/0/amount_cents", keywords: [("minimum", "1")] },
	]
	Codec.schema_of_arg(f, rules) == Ok("{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":50},\"lines\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":100,\"items\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"amount_cents\":{\"type\":\"integer\",\"minimum\":1}},\"required\":[\"amount_cents\"]}},\"name\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":200}},\"required\":[\"lines\",\"name\"]}")
}

expect {
	f : { name : Str, limit ?: U64, lines : List({ a : Str }) } -> {}
	f = |_| {}
	match Codec.sample_of_arg(f) {
		Ok(sample) => sample.name == "" and sample.?limit == Ok(0) and sample.lines.len() == 1
		Err(_) => Bool.False
	}
}

# An op's output may be a list: the answer is then a bare JSON array.
expect {
	f : I64, {} -> Try({ output : List({ symbol : Str, last : Dec }), effects : List(Str) }, [Nope])
	f = |_, _| Err(Nope)
	Codec.schema_of_output(f) == Ok("{\"type\":\"array\",\"items\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"last\":{\"type\":\"number\"},\"symbol\":{\"type\":\"string\"}},\"required\":[\"last\",\"symbol\"]}}")
}
