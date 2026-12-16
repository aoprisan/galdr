import JsonText

## Input rules a type cannot state: lengths, ranges, list sizes, allowed values.
##
## An op's `checks` maps its parsed input to a list of checks; the first failing one
## becomes a 400 `invalid_input` whose `path` is the JSON Pointer given here, before any
## query runs. Paths are written by hand, so name them after the input's fields.
Check := { path : Str, keywords : List((Str, Str)), outcome : [Pass, Fail(Str)] }.{
	## A string of `min` to `max` characters (Unicode code points).
	length : Str, Str, U64, U64 -> Check
	length = |path, value, min, max| {
		n = code_points(value)
		rule(path, [("minLength", min.to_str()), ("maxLength", max.to_str())], n >= min and n <= max, "must be ${min.to_str()} to ${max.to_str()} characters, got ${n.to_str()}")
	}

	## A number from `min` to `max`.
	range : Str, U64, U64, U64 -> Check
	range = |path, value, min, max|
		rule(path, [("minimum", min.to_str()), ("maximum", max.to_str())], value >= min and value <= max, "must be from ${min.to_str()} to ${max.to_str()}, got ${value.to_str()}")

	## A number of at least `min`.
	at_least : Str, U64, U64 -> Check
	at_least = |path, value, min|
		rule(path, [("minimum", min.to_str())], value >= min, "must be at least ${min.to_str()}, got ${value.to_str()}")

	## A list of `min` to `max` items.
	items : Str, List(_a), U64, U64 -> Check
	items = |path, list, min, max| {
		n = list.len()
		rule(path, [("minItems", min.to_str()), ("maxItems", max.to_str())], n >= min and n <= max, "must have ${min.to_str()} to ${max.to_str()} items, got ${n.to_str()}")
	}

	## One of the listed strings.
	one_of : Str, Str, List(Str) -> Check
	one_of = |path, value, allowed|
		rule(path, [("enum", JsonText.array(allowed.map(JsonText.str)))], allowed.contains(value), "must be one of ${Str.join_with(allowed, ", ")}, got ${value}")

	## Check an optional field (`record.?field`) only when it is present.
	when_present : Try(a, _), (a -> Check) -> Check
	when_present = |field, check|
		match field {
			Ok(value) => check(value)
			Err(_) => { path: "", keywords: [], outcome: Pass }
		}

	## Checks for every item of the list at `path`; `item_checks` gets each item and
	## its pointer (`/lines/0`, `/lines/1`, ...).
	each : List(a), Str, (a, Str -> List(Check)) -> List(Check)
	each = |list, path, item_checks| {
		var $out = []
		var $i = 0.U64
		for item in list {
			$out = List.concat($out, item_checks(item, "${path}/${$i.to_str()}"))
			$i = $i + 1
		}
		$out
	}

	## The first failing check, if any.
	first_failure : List(Check) -> Try({ path : Str, message : Str }, [AllPass])
	first_failure = |checks| {
		for check in checks {
			match check.outcome {
				Fail(message) => return Ok({ path: check.path, message })
				Pass => {}
			}
		}
		Err(AllPass)
	}

	## What the checks say as JSON Schema keywords, by the JSON Pointer they check
	## (`[("minLength", "3")]` for `/to`). Values are JSON text. The first check at a
	## pointer wins a keyword two checks both set.
	schema_keywords : List(Check) -> List({ pointer : Str, keywords : List((Str, Str)) })
	schema_keywords = |checks|
		checks.fold(
			[],
			|acc, check|
				if check.keywords.is_empty() {
					acc
				} else {
					match acc.find_first(|entry| entry.pointer == check.path) {
						Ok(entry) => {
							added = check.keywords.keep_if(|(key, _)| !entry.keywords.any(|(k, _)| k == key))
							acc.map(|e| if e.pointer == check.path { pointer: e.pointer, keywords: e.keywords.concat(added) } else e)
						}
						Err(_) => acc.append({ pointer: check.path, keywords: check.keywords })
					}
				},
		)
}

rule : Str, List((Str, Str)), Bool, Str -> Check
rule = |path, keywords, ok, message| { path, keywords, outcome: if ok Pass else Fail(message) }

code_points : Str -> U64
code_points = |s| s.to_utf8().keep_if(|b| b < 0x80 or b >= 0xC0).len()

expect Check.first_failure([Check.length("/name", "Acme", 1, 200), Check.range("/limit", 51, 1, 50)]) == Ok({ path: "/limit", message: "must be from 1 to 50, got 51" })
expect Check.first_failure([Check.length("/name", "é", 1, 1), Check.one_of("/currency", "RON", ["EUR", "RON", "USD"])]) == Err(AllPass)
expect Check.first_failure([Check.length("/name", "", 1, 200)]) == Ok({ path: "/name", message: "must be 1 to 200 characters, got 0" })
expect Check.first_failure(Check.each([3.U64, 0, 4], "/lines", |n, at| [Check.at_least("${at}/amount_cents", n, 1)])) == Ok({ path: "/lines/1/amount_cents", message: "must be at least 1, got 0" })
expect {
	r : { limit ?: U64 }
	r = {}
	Check.first_failure([Check.when_present(r.?limit, |l| Check.range("/limit", l, 1, 50))]) == Err(AllPass)
}
expect
	Check.schema_keywords([Check.length("/to", "", 3, 200), Check.when_present(Err(Missing), |n| Check.range("/n", n, 1, 2)), Check.one_of("/c", "", ["EUR", "RON"]), Check.length("/to", "", 1, 1)])
	== [{ pointer: "/to", keywords: [("minLength", "3"), ("maxLength", "200")] }, { pointer: "/c", keywords: [("enum", "[\"EUR\",\"RON\"]")] }]
