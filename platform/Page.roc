## Cursor pagination (agent-contract section 7). The cursor is opaque to callers: here
## it is the id of the last item of the previous page, and rows arrive ordered by id
## (the host lists tables by id). An op returns `next_cursor` as a top-level `Str`
## field of its output, `""` on the last page; the host moves it from `data` to the
## envelope and leaves it out of the descriptor's output schema.
Page := [].{
	## The page of `all` after `cursor` (from the start when absent or unknown), at most
	## `limit` rows, and the cursor of the next page (`""` when there is none).
	of : List(a), (a -> Str), Try(Str, _e), U64 -> { rows : List(a), next_cursor : Str }
	of = |all, id_of, cursor, limit| {
		rest = match cursor {
			Ok(c) =>
				match all.find_first_index(|row| id_of(row) == c) {
					Ok(i) => all.drop_first(i + 1)
					Err(_) => all
				}
			Err(_) => all
		}
		rows = rest.take_first(limit)
		next_cursor = if rest.len() > limit (rows.last().map_ok(id_of) ?? "") else ""
		{ rows, next_cursor }
	}
}

expect {
	p = Page.of(["a", "b", "c"], |x| x, Err(MissingField), 2)
	p.rows == ["a", "b"] and p.next_cursor == "b"
}

expect {
	p = Page.of(["a", "b", "c"], |x| x, Ok("b"), 2)
	p.rows == ["c"] and p.next_cursor == ""
}

expect {
	p = Page.of(["a", "b"], |x| x, Ok("zz"), 2)
	p.rows == ["a", "b"] and p.next_cursor == ""
}
