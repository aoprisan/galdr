## Input rules a type cannot state: lengths, ranges, list sizes, allowed values.
##
## An op's `checks` maps its parsed input to a list of checks; the first failing one
## becomes a 400 `invalid_input` whose `path` is the JSON Pointer given here, before any
## query runs. Paths are written by hand, so name them after the input's fields.
Check := [Pass, Fail({ path : Str, message : Str })].{
	## A string of `min` to `max` characters (Unicode code points).
	length : Str, Str, U64, U64 -> Check
	length = |path, value, min, max| {
		n = code_points(value)
		if n >= min and n <= max Pass else Fail({ path, message: "must be ${min.to_str()} to ${max.to_str()} characters, got ${n.to_str()}" })
	}

	## A number from `min` to `max`.
	range : Str, U64, U64, U64 -> Check
	range = |path, value, min, max|
		if value >= min and value <= max Pass else Fail({ path, message: "must be from ${min.to_str()} to ${max.to_str()}, got ${value.to_str()}" })

	## A number of at least `min`.
	at_least : Str, U64, U64 -> Check
	at_least = |path, value, min|
		if value >= min Pass else Fail({ path, message: "must be at least ${min.to_str()}, got ${value.to_str()}" })

	## A list of `min` to `max` items.
	items : Str, List(_a), U64, U64 -> Check
	items = |path, list, min, max| {
		n = list.len()
		if n >= min and n <= max Pass else Fail({ path, message: "must have ${min.to_str()} to ${max.to_str()} items, got ${n.to_str()}" })
	}

	## One of the listed strings.
	one_of : Str, Str, List(Str) -> Check
	one_of = |path, value, allowed|
		if allowed.contains(value) Pass else Fail({ path, message: "must be one of ${Str.join_with(allowed, ", ")}, got ${value}" })

	## Check an optional field (`record.?field`) only when it is present.
	when_present : Try(a, _), (a -> Check) -> Check
	when_present = |field, check|
		match field {
			Ok(value) => check(value)
			Err(_) => Pass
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
			match check {
				Fail(failure) => return Ok(failure)
				Pass => {}
			}
		}
		Err(AllPass)
	}
}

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
