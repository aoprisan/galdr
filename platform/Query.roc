## A read the host runs before `decide`. M1 placeholder; filled in by M2.
Query := [ById({ table : Str, id : Str })].{
	by_id : Str, Str -> Query
	by_id = |table, id| ById({ table, id })
}
