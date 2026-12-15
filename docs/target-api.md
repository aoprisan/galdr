# galdr target API (draft)

Status: design target, not yet compiled. The Roc syntax follows the Roc 0.1 examples in
`lukewilliamboswell/roc-platform-template-zig` (`|x| { … }` blocks, `match`, `Try(a, b)`,
`?`, static dispatch such as `list.len()`, `var $x`, `for`). The first milestone is to make
these files real and compiling; where the compiler disagrees, the compiler wins and the
change goes in `docs/DECISIONS.md`.

## 1. The boundary

The host and the app talk through three **pure** entry points and JSON strings. JSON keeps
the ABI flat (only `Str` crosses), which matters while the Roc 0.1 host ABI is young.

| Export | Signature | Called |
| --- | --- | --- |
| `roc_describe` | `{} -> Str` | Once at startup. Returns all op descriptors as JSON. |
| `roc_load` | `Str, Str -> Str` | Per request: op name, input JSON → queries JSON or error JSON. |
| `roc_decide` | `Str, Str, Str -> Str` | Per request: op name, input JSON, loaded JSON → decision JSON. |

The platform header has an empty `hosted {}` block. That is the security model.

```roc
platform ""
	requires {
		ops : List(Op)
	}
	exposes [Op, Query, Effect, Id]
	packages {}
	provides {
		"roc_describe": describe_for_host,
		"roc_load": load_for_host,
		"roc_decide": decide_for_host,
	}
	hosted {}
	targets: {
		# copy the targets block from the template unchanged
	}
```

## 2. Declaring an operation

```roc
app [ops] { pf: platform "../../platform/main.roc" }

import pf.Op
import pf.Query
import pf.Effect
import pf.Id

ops : List(Op)
ops = [
	Op.define({
		name: "invoice.create",
		doc: "Create a draft invoice for an existing customer. Amounts are integer cents.",
		effects: [Write],
		idempotency: KeyRequired,
		load: |input| [Query.by_id("customer", input.customer_id)],
		decide: create_invoice,
		next: [
			{ error: CustomerNotFound, op: "customer.search", why: "find the id by name or VAT code" },
			{ error: CurrencyMismatch, op: "customer.search", why: "check the customer's currency" },
		],
	}),
]
```

`Op.define` is generic over the input, output and error types and erases them to the JSON
boundary, so `ops` can be one `List(Op)`.

## 3. The decision

```roc
Decision(out) : {
	output : out,
	effects : List(Effect),
}

Effect : [
	Insert({ table : Str, id : Str, fields : List((Str, Json)) }),
	Update({ table : Str, id : Str, version : U64, fields : List((Str, Json)) }),
	Delete({ table : Str, id : Str, version : U64 }),
	External({ service : Str, request : Json }),
	Money({ amount_cents : U64, currency : Str, to : Str }),
]
```

The host rejects any effect whose class is not in the op's `effects` list, and any
`Money` effect without an approval.

## 4. Open design questions (resolve in order)

1. **JSON codecs.** Does Roc 0.1 derive encoding/decoding for records? If yes, use it in
   `Op.define`. If not, generate codecs and JSON Schemas from type annotations with a
   script in `scripts/`.
2. **Unknown-field rejection.** Must happen in the host before `roc_load`, against the
   schema from `roc_describe`.
3. **Errors as tags.** Map each error tag to snake_case `code` (`CustomerNotFound` →
   `customer_not_found`). Tags with payloads put the payload in `detail`.
4. **Untrusted text.** An opaque `Untrusted` nominal type whose encoder writes
   `{"untrusted": …}`.
