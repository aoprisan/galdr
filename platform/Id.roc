## Deterministic ids. A plan and its commit see the same idempotency key, so they
## report the same ids (agent-contract section 5).
Id := [].{
	## `prefix` + `_` + the first 16 hex digits of SHA-256(`prefix:key`).
	derive : Str, Str -> Str
	derive = |prefix, key| {
		digest = Crypto.SHA256.hash(Str.to_utf8("${prefix}:${key}")).to_hex()
		short = Str.from_utf8(digest.to_utf8().sublist({ start: 0, len: 16 })) ?? digest
		"${prefix}_${short}"
	}
}

expect Id.derive("inv", "key-1") == Id.derive("inv", "key-1")
expect Id.derive("inv", "key-1") != Id.derive("inv", "key-2")
expect Id.derive("inv", "key-1") != Id.derive("cus", "key-1")
expect Str.starts_with(Id.derive("inv", "key-1"), "inv_")
expect Str.count_utf8_bytes(Id.derive("inv", "key-1")) == 20
