app [ops, sources, migrations] { pf: platform "../../platform/main.roc" }

## A small app for `Money` effects, kept apart from the contract's reference app (whose
## op list the agent-contract suite fixes): issued invoices are recorded directly and
## refunded through the host's `payments.transfer`, behind the human-approval gate.

import pf.Op
import pf.Source
import pf.Migration
import pf.Query
import pf.Effect
import pf.Id
import pf.Check

currencies = ["EUR", "RON", "USD"]

Invoice : { invoice_id : Str, customer_id : Str, currency : Str, total_cents : U64, status : Str }

## What `payments.transfer` answers for a `Money` effect (`loaded.external.payments_transfer`).
Payment : { payment_id : Str }

ops : List(Op)
ops = [
	Op.define(
		{
			name: "invoice.record",
			doc: "Record an issued invoice of `total_cents` in `currency` (EUR, RON or USD) owed by `customer_id`.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |input| [Check.length("/customer_id", input.customer_id, 1, 100), Check.one_of("/currency", input.currency, currencies), Check.at_least("/total_cents", input.total_cents, 1)],
			load: |_input| [],
			decide: record_invoice,
			errors: [],
			next: [],
		},
	),
	Op.define(
		{
			name: "invoice.get",
			doc: "Get one invoice: its status (issued or refunded) and, once refunded, the payment id.",
			effects: [Read],
			idempotency: None,
			checks: |_input| [],
			load: |input| [Query.by_id("invoice", input.invoice_id)],
			decide: get_invoice,
			errors: [InvoiceNotFound],
			next: [],
		},
	),
	Op.define(
		{
			name: "invoice.refund",
			doc: "Refund an issued invoice's total to its customer through payments.transfer and mark it refunded. Moving money waits for a human approval; a plan moves nothing and answers a placeholder payment id.",
			effects: [Write, Money],
			idempotency: KeyRequired,
			checks: |_input| [],
			load: |input| [Query.by_id("invoice", input.invoice_id)],
			decide: refund_invoice,
			errors: [InvoiceNotFound, AlreadyRefunded],
			next: [
				{ error: InvoiceNotFound, op: "invoice.record", why: "record the invoice first" },
				{ error: AlreadyRefunded, op: "invoice.get", why: "read the invoice and its payment id" },
			],
		},
	),
]

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

record_invoice : { customer_id : Str, currency : Str, total_cents : U64 }, { idempotency_key : Str } -> Decision({ invoice_id : Str }, Op.NoErrors)
record_invoice = |input, loaded| {
	invoice_id = Id.derive("inv", loaded.idempotency_key)
	row : Invoice
	row = { invoice_id, customer_id: input.customer_id, currency: input.currency, total_cents: input.total_cents, status: "issued" }
	Ok({ output: { invoice_id }, effects: [Effect.insert("invoice", invoice_id, row)] })
}

get_invoice : { invoice_id : Str }, { invoice : Try({ invoice_id : Str, customer_id : Str, currency : Str, total_cents : U64, status : Str, payment_id ?: Str }, [NotFound]) } -> Decision({ invoice_id : Str, status : Str, total_cents : U64, payment_id : Str }, [InvoiceNotFound])
get_invoice = |_input, loaded| {
	i = loaded.invoice.map_err(|_| InvoiceNotFound)?
	Ok({ output: { invoice_id: i.invoice_id, status: i.status, total_cents: i.total_cents, payment_id: i.?payment_id ?? "" }, effects: [] })
}

RefundLoaded : { invoice : Try(Invoice, [NotFound]), external ?: { payments_transfer : Payment } }

## Two-phase decide (docs/DECISIONS.md): the first call names the money to move; the
## host moves it and decides again with the payment id, which goes on the invoice.
refund_invoice : { invoice_id : Str }, RefundLoaded -> Decision({ invoice_id : Str, status : Str, payment_id : Str }, [InvoiceNotFound, AlreadyRefunded])
refund_invoice = |_input, loaded| {
	invoice = loaded.invoice.map_err(|_| InvoiceNotFound)?
	if invoice.status == "refunded" {
		Err(AlreadyRefunded)
	} else {
		refund = Effect.money(invoice.total_cents, invoice.currency, invoice.customer_id)
		match loaded.?external {
			Err(_) => Ok({ output: { invoice_id: invoice.invoice_id, status: "refunded", payment_id: "" }, effects: [refund] })
			Ok(responses) => {
				payment_id = responses.payments_transfer.payment_id
				Ok(
					{
						output: { invoice_id: invoice.invoice_id, status: "refunded", payment_id },
						effects: [refund, Effect.update("invoice", invoice.invoice_id, { status: "refunded", payment_id })],
					},
				)
			}
		}
	}
}

# Tests

op_named : Str -> Op
op_named = |name|
	match ops.find_first(|op| Op.name(op) == name) {
		Ok(op) => op
		Err(_) => crash "no op ${name}"
	}

issued = "{\"Ok\":{\"invoice_id\":\"inv_1\",\"customer_id\":\"cus_1\",\"currency\":\"EUR\",\"total_cents\":2500,\"status\":\"issued\"}}"

expect Op.check(ops) == []
expect {
	first = Op.decide(op_named("invoice.refund"), "{\"invoice_id\":\"inv_1\"}", "{\"invoice\":${issued},\"idempotency_key\":\"k\",\"now\":\"t\"}")
	second = Op.decide(op_named("invoice.refund"), "{\"invoice_id\":\"inv_1\"}", "{\"invoice\":${issued},\"idempotency_key\":\"k\",\"now\":\"t\",\"external\":{\"payments_transfer\":{\"payment_id\":\"pay_1\"}}}")
	money = "{\"kind\":\"money\",\"amount_cents\":2500,\"currency\":\"EUR\",\"to\":\"cus_1\"}"
	first == "{\"ok\":true,\"output\":{\"invoice_id\":\"inv_1\",\"payment_id\":\"\",\"status\":\"refunded\"},\"effects\":[${money}]}"
	and second == "{\"ok\":true,\"output\":{\"invoice_id\":\"inv_1\",\"payment_id\":\"pay_1\",\"status\":\"refunded\"},\"effects\":[${money},{\"kind\":\"update\",\"table\":\"invoice\",\"id\":\"inv_1\",\"fields\":{\"payment_id\":\"pay_1\",\"status\":\"refunded\"}}]}"
}
expect {
	refunded = "{\"invoice\":{\"Ok\":{\"invoice_id\":\"inv_1\",\"customer_id\":\"cus_1\",\"currency\":\"EUR\",\"total_cents\":1,\"status\":\"refunded\"}},\"idempotency_key\":\"k\",\"now\":\"t\"}"
	Op.decide(op_named("invoice.refund"), "{\"invoice_id\":\"inv_1\"}", refunded) == "{\"ok\":false,\"error\":{\"code\":\"already_refunded\",\"detail\":null}}"
}
expect Op.descriptor(op_named("invoice.refund")).contains("\"effects\":[\"write\",\"money\"]")

sources : List(Source)
sources = []

## Invoices were first stored in whole euros, without a currency. `just migrate-check`
## starts this app on such a database.
migrations : List(Migration)
migrations = [Migration.define({ name: "invoice-cents", table: "invoice", to: "invoice", change: euros_to_cents })]

euros_to_cents : { invoice_id : Str, customer_id : Str, total_euros : U64, status : Str } -> Try(Invoice, [Delete])
euros_to_cents = |old|
	if old.status == "void"
		Err(Delete)
	else
		Ok({ invoice_id: old.invoice_id, customer_id: old.customer_id, currency: "EUR", total_cents: old.total_euros * 100, status: old.status })
