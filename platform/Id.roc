## Deterministic ids derived from the idempotency key. M1 placeholder; hashing comes in M2.
Id := [].{
	derive : Str, Str -> Str
	derive = |prefix, key| "${prefix}_${key}"
}

expect Id.derive("inv", "key-1") == "inv_key-1"
