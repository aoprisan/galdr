app [ops] { pf: platform "../../platform/main.roc" }

import pf.Op
import pf.Query
import pf.Effect
import pf.Id

Customer : { id : Str, name : Str, vat_code : Str, currency : Str }

ops : List(Op)
ops = [
	Op.define(
		{
			name: "customer.create",
			doc: "Create a customer. `currency` is an ISO 4217 code such as EUR; invoices for this customer must use it.",
			effects: [Write],
			idempotency: KeyRequired,
			load: |_input| [],
			decide: create_customer,
			errors: [InvalidCurrency],
			next: [],
		},
	),
	Op.define(
		{
			name: "customer.search",
			doc: "Find customers whose name or VAT code equals `query` exactly. `query` must not be empty.",
			effects: [Read],
			idempotency: None,
			load: |input| [Query.find("by_name", "customer", "name", input.query), Query.find("by_vat", "customer", "vat_code", input.query)],
			decide: search_customers,
			errors: [QueryTooShort],
			next: [],
		},
	),
	Op.define(
		{
			name: "invoice.create",
			doc: "Create a draft invoice for an existing customer. Amounts are integer cents.",
			effects: [Write],
			idempotency: KeyRequired,
			load: |input| [Query.by_id("customer", input.customer_id)],
			decide: create_invoice,
			errors: [CustomerNotFound, CurrencyMismatch],
			next: [
				{ error: CustomerNotFound, op: "customer.search", why: "find the id by name or VAT code" },
				{ error: CurrencyMismatch, op: "customer.search", why: "check the customer's currency" },
			],
		},
	),
]

# customer.create

CreateCustomerIn : { name : Str, vat_code : Str, currency : Str }
KeyOnly : { idempotency_key : Str }

create_customer : CreateCustomerIn, KeyOnly -> Try({ output : { customer_id : Str }, effects : List(Effect) }, [InvalidCurrency])
create_customer = |input, loaded| {
	code = input.currency.to_utf8()
	if code.len() != 3 or !code.all(|b| b >= 'A' and b <= 'Z') {
		Err(InvalidCurrency)
	} else {
		id = Id.derive("cus", loaded.idempotency_key)
		customer : Customer
		customer = { id, name: input.name, vat_code: input.vat_code, currency: input.currency }
		Ok({ output: { customer_id: id }, effects: [Effect.insert("customer", id, customer)] })
	}
}

# customer.search

SearchIn : { query : Str }
SearchLoaded : { by_name : List(Customer), by_vat : List(Customer) }

search_customers : SearchIn, SearchLoaded -> Try({ output : { customers : List(Customer) }, effects : List(Effect) }, [QueryTooShort])
search_customers = |input, loaded|
	if input.query.is_empty() {
		Err(QueryTooShort)
	} else {
		extra = loaded.by_vat.keep_if(|c| !loaded.by_name.any(|n| n.id == c.id))
		Ok({ output: { customers: List.concat(loaded.by_name, extra) }, effects: [] })
	}

# invoice.create

LineIn : { description : Str, amount_cents : U64 }
CreateInvoiceIn : { customer_id : Str, currency : Str, lines : List(LineIn) }
CreateInvoiceLoaded : { customer : Try(Customer, [NotFound]), idempotency_key : Str, now : Str }

create_invoice : CreateInvoiceIn, CreateInvoiceLoaded -> Try({ output : { invoice_id : Str, total_cents : U64 }, effects : List(Effect) }, [CustomerNotFound, CurrencyMismatch])
create_invoice = |input, loaded| {
	customer = loaded.customer.map_err(|_| CustomerNotFound)?
	if customer.currency != input.currency {
		Err(CurrencyMismatch)
	} else {
		total = input.lines.fold(0, |sum, line| sum + line.amount_cents)
		id = Id.derive("inv", loaded.idempotency_key)
		row = { customer_id: customer.id, currency: customer.currency, total_cents: total, status: "draft", created_at: loaded.now }
		Ok({ output: { invoice_id: id, total_cents: total }, effects: [Effect.insert("invoice", id, row)] })
	}
}

# Tests drive each op through the same JSON boundary the host uses.

op_named : Str -> Op
op_named = |name|
	match ops.find_first(|op| Op.name(op) == name) {
		Ok(op) => op
		Err(_) => crash "no op ${name}"
	}

acme = "{\"id\":\"cus_1\",\"name\":\"Acme\",\"vat_code\":\"RO1\",\"currency\":\"EUR\"}"
invoice_in = "{\"customer_id\":\"cus_1\",\"currency\":\"EUR\",\"lines\":[{\"description\":\"a\",\"amount_cents\":1500},{\"description\":\"b\",\"amount_cents\":250}]}"

expect Op.check(ops) == []

expect Op.load(op_named("invoice.create"), invoice_in) == "{\"ok\":true,\"queries\":[{\"kind\":\"by_id\",\"key\":\"customer\",\"table\":\"customer\",\"id\":\"cus_1\"}]}"

expect {
	loaded = "{\"customer\":{\"Ok\":${acme}},\"idempotency_key\":\"k1\",\"now\":\"2026-12-15T12:00:00Z\"}"
	id = Id.derive("inv", "k1")
	Op.decide(op_named("invoice.create"), invoice_in, loaded)
	== "{\"ok\":true,\"output\":{\"invoice_id\":\"${id}\",\"total_cents\":1750},\"effects\":[{\"kind\":\"insert\",\"table\":\"invoice\",\"id\":\"${id}\",\"fields\":{\"created_at\":\"2026-12-15T12:00:00Z\",\"currency\":\"EUR\",\"customer_id\":\"cus_1\",\"status\":\"draft\",\"total_cents\":1750}}]}"
}

expect {
	loaded = "{\"customer\":{\"Err\":\"NotFound\"},\"idempotency_key\":\"k1\",\"now\":\"2026-12-15T12:00:00Z\"}"
	Op.decide(op_named("invoice.create"), invoice_in, loaded) == "{\"ok\":false,\"error\":{\"code\":\"customer_not_found\",\"detail\":null}}"
}

expect {
	usd = "{\"customer_id\":\"cus_1\",\"currency\":\"USD\",\"lines\":[]}"
	loaded = "{\"customer\":{\"Ok\":${acme}},\"idempotency_key\":\"k1\",\"now\":\"2026-12-15T12:00:00Z\"}"
	Op.decide(op_named("invoice.create"), usd, loaded) == "{\"ok\":false,\"error\":{\"code\":\"currency_mismatch\",\"detail\":null}}"
}

expect {
	# Same key, same decision: what plan and commit rely on.
	loaded = "{\"customer\":{\"Ok\":${acme}},\"idempotency_key\":\"k1\",\"now\":\"2026-12-15T12:00:00Z\"}"
	Op.decide(op_named("invoice.create"), invoice_in, loaded) == Op.decide(op_named("invoice.create"), invoice_in, loaded)
}

expect {
	loaded = "{\"by_name\":[${acme}],\"by_vat\":[${acme}]}"
	Op.decide(op_named("customer.search"), "{\"query\":\"Acme\"}", loaded) == "{\"ok\":true,\"output\":{\"customers\":[${acme_sorted}]},\"effects\":[]}"
}

expect Str.starts_with(Op.decide(op_named("customer.create"), "{\"name\":\"Acme\",\"vat_code\":\"RO1\",\"currency\":\"eur\"}", "{\"idempotency_key\":\"k\"}"), "{\"ok\":false,\"error\":{\"code\":\"invalid_currency\"")

expect Str.starts_with(Op.load(op_named("invoice.create"), "{\"customer_id\":7}"), "{\"ok\":false,\"error\":{\"code\":\"invalid_input\"")

acme_sorted = "{\"currency\":\"EUR\",\"id\":\"cus_1\",\"name\":\"Acme\",\"vat_code\":\"RO1\"}"
