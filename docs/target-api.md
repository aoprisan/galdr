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
	exposes [Op, Query, Effect, Id, Check, Page]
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
import pf.Check

ops : List(Op)
ops = [
	Op.define({
		name: "invoice.create",
		doc: "Create a draft invoice for an existing customer. Amounts are integer cents.",
		effects: [Write],
		idempotency: KeyRequired,
		checks: |input| [Check.items("/lines", input.lines, 1, 100)],
		load: |input| [Query.by_id("customer", input.customer_id)],
		decide: create_invoice,
		errors: [CustomerNotFound, CurrencyMismatch],
		next: [
			{ error: CustomerNotFound, op: "customer.search", why: "find the id by name or VAT code" },
			{ error: CurrencyMismatch, op: "customer.search", why: "check the customer's currency" },
		],
	}),
]
```

`Op.define` is generic over the input, output and error types and erases them to the JSON
boundary, so `ops` can be one `List(Op)`. `errors` lists every error tag `decide` can
return; the compiler checks each tag in `errors` and `next` against `decide`'s error type.
An op without domain errors declares `errors: []` and uses `Op.NoErrors` as its error
type. Optional input fields are Roc optional fields (`currency ?: Str`); a member that is always
there but may be `null` is a `Maybe` (`note : Maybe(Str)`, `Given` or `Nothing`). `checks` states
rules a type cannot (lengths, ranges, list sizes, allowed strings) with the JSON Pointer
each one reports as `path` in a 400 `invalid_input`.
`loaded` is a record: one field per query key (`by_id` gives `Try(row, [NotFound])`, `find`
gives `List(row)`), plus `now` (a date), `now_ms` (milliseconds since 1970) and
`idempotency_key`, which the host adds. Two rows of one
table need two keys: `Query.by_id_as("payer", "wallet", input.from)`. The working
example is `examples/invoicing/main.roc`.

Two behaviours come from the declaration and need no code in `decide`:

- **Approvals.** An op whose `effects` include `Money` or `Irreversible` waits for a
  human. A live call answers 202 `approval_required` with an approval URL, and
  `<app> approvals approve ID` runs it (agent-contract 2.2).
- **Time.** `Op.every(op, 1000)`: the server calls the op itself. `Op.operator(op)`: only
  `<app> call` does. `docs/schedules.md` has both, and the queries that go with them.
- **Jobs.** `Op.job(Op.define({...}))` runs the op in the background. A live call with
  valid input answers 202 `job_started` with a job URL to poll or stream, and plan mode
  still answers at once (agent-contract 2.1).
- **REST routes.** `Op.http(op, Get, "/invoices/{invoice_id}")` also serves the op as a
  plain HTTP route for clients that are not agents; `Op.http_status`,
  `Op.http_location`, `Op.http_key_optional` and `Op.http_error` shape it. The answer is
  the output itself, errors are `application/problem+json` (`docs/rest-bindings.md`).

## 3. The decision

```roc
Decision(out) : {
	output : out,
	effects : List(Effect),
}

Effect := [
	Insert({ table : Str, id : Str, fields : Str }),
	Update({ table : Str, id : Str, fields : Str }),
	Delete({ table : Str, id : Str }),
	External({ service : Str, request : Str, label : Str }),
	Money({ amount_cents : U64, currency : Str, to : Str }),
	MoneyThrough({ service : Str, request : Str, label : Str }),
]
```

`fields` and `request` hold JSON text. Build effects with `Effect.insert(table, id, row)`,
`Effect.update(table, id, fields)` (sets those fields), `Effect.delete`, `Effect.external`
and `Effect.money`; `row` is any
record and is stored as its JSON encoding.

The host rejects any effect whose class is not in the op's `effects` list, and any
`Money` effect without an approval.

A `Money` effect moves money through the host's payments service, `payments.transfer`
(a fake in the examples), the same way as an `External` call: the second decide gets
`loaded.external.payments_transfer` (`{ payment_id : Str }`), a plan gets
`pay_planned`, and plans and traces list it as a `money` effect. See
`examples/refunds`.

An `External` effect is a call to an outside service: one the app declares with
`Service.http` and `Op.calls` (`docs/services.md`), or the host's fake `mail.send`.
`decide` runs first without the response, to name the calls; the host makes them (a plan
gets the service's planned response) and runs `decide` again with the responses in
`loaded.external`, keyed by service name with `.` as `_`. Type the field as optional and
repeat the calls already made; new ones may follow them. With the fake:

```roc
SendLoaded : { invoice : Try(Invoice, [NotFound]), external ?: { mail_send : { message_id : Str } } }
message_id = match loaded.?external { Ok(r) => r.mail_send.message_id, Err(_) => "" }
```

Op modifiers wrap `Op.define`: `Op.job` (run in the background), `Op.cost(op, units)`
(charged against the caller's budget, `GALDR_COST_BUDGET`), `Op.no_auto_approve`
(a gated op that always waits for a human), and `Op.operator` (only `<app> call` runs it).

## 4. Open design questions (resolve in order)

1. **JSON codecs.** *Resolved (M2).* Roc 0.1 derives parsers and encoders for any type
   from a format's methods. galdr encodes with the builtin `Json.to_str` and parses and
   derives JSON Schemas with its own format, `platform/Codec.roc`. No generation script.
2. **Unknown-field rejection.** *Resolved (M2).* `Codec.parse` rejects unknown fields with
   `invalid_input` and the field's JSON Pointer; the schemas say `additionalProperties:
   false` for hosts that check first.
3. **Errors as tags.** *Done (M2).* Each error tag maps to a snake_case `code`
   (`CustomerNotFound` → `customer_not_found`); a payload goes in `detail`.
4. **Untrusted text.** *Resolved (M5).* A field typed `{ untrusted : Str }` encodes to
   `{"untrusted": …}`, and its schema carries `"x-untrusted": true`. Wrap user-written
   text in outputs: `name: { untrusted: c.name }`.
5. **Pagination.** *Resolved (M5).* `Page.of(rows, id_of, cursor, limit)` returns `rows`
   and `next_cursor`. Return `next_cursor : Str` at the top of the output (`""` on the
   last page), and the host moves it into the envelope. For a table that grows, load one
   page with `Query.page` and return its `next_cursor` instead; `Op.index` keeps it fast.
6. **Checks in schemas.** *Resolved (M10).* Each `Check` carries its JSON Schema keywords
   (`length` → `minLength`/`maxLength`, `range` → `minimum`/`maximum`, `at_least` →
   `minimum`, `items` → `minItems`/`maxItems`, `one_of` → `enum`). `Op.define` runs the
   op's `checks` on a sample input (every optional field present, one item per list) and
   writes the keywords into the input schema at each check's path; a path into a list
   names its item as `/0` (`/lines/0/description` → the items schema).
