## A write described as data; the host applies it. M1 placeholder; filled in by M2.
Effect := [Delete({ table : Str, id : Str, version : U64 })].{
	delete : Str, Str, U64 -> Effect
	delete = |table, id, version| Delete({ table, id, version })
}
