app [ops] { pf: platform "../../platform/main.roc" }

## The agent-contract reference app (agents-web-framework `reference-app/invoicing.md`):
## customers and draft invoices, issued with a sequential number.

import pf.Op
import pf.Query
import pf.Effect
import pf.Id
import pf.Check

currencies = ["EUR", "RON", "USD"]

Customer : { customer_id : Str, name : Str, currency : Str, vat_code : Str }
Line : { description : Str, amount_cents : U64 }
Invoice : { invoice_id : Str, customer_id : Str, currency : Str, total_cents : U64, status : Str, lines : List(Line) }

ops : List(Op)
ops = [
	Op.define(
		{
			name: "customer.create",
			doc: "Create a customer. `currency` (EUR, RON or USD) is the currency of all its invoices. `vat_code` is optional and unique.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |input| [Check.length("/name", input.name, 1, 200), Check.one_of("/currency", input.currency, currencies)],
			load: |input|
				match input.?vat_code {
					Ok(vat_code) => [Query.find("same_vat", "customer", "vat_code", vat_code)]
					Err(_) => []
				},
			decide: create_customer,
			errors: [DuplicateVatCode],
			next: [{ error: DuplicateVatCode, op: "customer.search", why: "find the customer that already has this VAT code" }],
		},
	),
	Op.define(
		{
			name: "customer.search",
			doc: "Find customers whose name contains `query`, or whose VAT code equals it. Returns at most `limit` (1 to 50, default 20).",
			effects: [Read],
			idempotency: None,
			checks: |input| [Check.length("/query", input.query, 1, 200), Check.when_present(input.?limit, |limit| Check.range("/limit", limit, 1, 50))],
			load: |_input| [Query.all("customers", "customer")],
			decide: search_customers,
			errors: [],
			next: [],
		},
	),
	Op.define(
		{
			name: "invoice.create",
			doc: "Create a draft invoice for an existing customer. Amounts are integer cents; `currency` defaults to EUR and must be the customer's.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |input|
				List.concat(
					[
						Check.items("/lines", input.lines, 1, 100),
						Check.when_present(input.?currency, |currency| Check.one_of("/currency", currency, currencies)),
					],
					Check.each(input.lines, "/lines", |line, at| [Check.length("${at}/description", line.description, 1, 500), Check.at_least("${at}/amount_cents", line.amount_cents, 1)]),
				),
			load: |input| [Query.by_id("customer", input.customer_id)],
			decide: create_invoice,
			errors: [CustomerNotFound, CurrencyMismatch],
			next: [
				{ error: CustomerNotFound, op: "customer.search", why: "find the id by name or VAT code" },
				{ error: CurrencyMismatch, op: "customer.search", why: "check the customer's currency" },
			],
		},
	),
	Op.define(
		{
			name: "invoice.get",
			doc: "Get one invoice with its lines.",
			effects: [Read],
			idempotency: None,
			checks: |_input| [],
			load: |input| [Query.by_id("invoice", input.invoice_id)],
			decide: get_invoice,
			errors: [InvoiceNotFound],
			next: [{ error: InvoiceNotFound, op: "invoice.list", why: "list invoices to find the id" }],
		},
	),
	Op.define(
		{
			name: "invoice.list",
			doc: "List invoices, optionally of one customer. Returns at most `limit` (1 to 50, default 20).",
			effects: [Read],
			idempotency: None,
			checks: |input| [Check.when_present(input.?limit, |limit| Check.range("/limit", limit, 1, 50))],
			load: |input|
				match input.?customer_id {
					Ok(customer_id) => [Query.find("invoices", "invoice", "customer_id", customer_id)]
					Err(_) => [Query.all("invoices", "invoice")]
				},
			decide: list_invoices,
			errors: [],
			next: [],
		},
	),
	Op.define(
		{
			name: "invoice.issue",
			doc: "Issue a draft invoice and give it its number. Issuing cannot be undone and needs a human approval.",
			effects: [Write, Irreversible],
			idempotency: KeyRequired,
			checks: |_input| [],
			load: |input| [Query.by_id("invoice", input.invoice_id)],
			decide: issue_invoice,
			errors: [InvoiceNotFound, AlreadyIssued],
			next: [
				{ error: InvoiceNotFound, op: "invoice.list", why: "list invoices to find the id" },
				{ error: AlreadyIssued, op: "invoice.get", why: "read the invoice and its number" },
			],
		},
	),
]

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

# customer.create

CreateCustomerIn : { name : Str, currency : Str, vat_code ?: Str }
CreateCustomerLoaded : { same_vat ?: List(Customer), idempotency_key : Str }

create_customer : CreateCustomerIn, CreateCustomerLoaded -> Decision({ customer_id : Str }, [DuplicateVatCode])
create_customer = |input, loaded| {
	taken = loaded.?same_vat ?? []
	if !taken.is_empty() {
		Err(DuplicateVatCode)
	} else {
		customer_id = Id.derive("cus", loaded.idempotency_key)
		customer : Customer
		customer = { customer_id, name: input.name, currency: input.currency, vat_code: input.?vat_code ?? "" }
		Ok({ output: { customer_id }, effects: [Effect.insert("customer", customer_id, customer)] })
	}
}

# customer.search

SearchIn : { query : Str, cursor ?: Str, limit ?: U64 }
CustomerItem : { customer_id : Str, name : Str, currency : Str }

search_customers : SearchIn, { customers : List(Customer) } -> Decision({ items : List(CustomerItem) }, Op.NoErrors)
search_customers = |input, loaded| {
	matches = loaded.customers.keep_if(|c| Str.contains(c.name, input.query) or (!c.vat_code.is_empty() and c.vat_code == input.query))
	items = matches.take_first(input.?limit ?? 20).map(|c| { customer_id: c.customer_id, name: c.name, currency: c.currency })
	Ok({ output: { items }, effects: [] })
}

# invoice.create

CreateInvoiceIn : { customer_id : Str, lines : List(Line), currency ?: Str }
CreateInvoiceLoaded : { customer : Try(Customer, [NotFound]), idempotency_key : Str, now : Str }

create_invoice : CreateInvoiceIn, CreateInvoiceLoaded -> Decision({ invoice_id : Str, total_cents : U64 }, [CustomerNotFound, CurrencyMismatch])
create_invoice = |input, loaded| {
	customer = loaded.customer.map_err(|_| CustomerNotFound)?
	currency = input.?currency ?? "EUR"
	if customer.currency != currency {
		Err(CurrencyMismatch)
	} else {
		total_cents = input.lines.fold(0, |sum, line| sum + line.amount_cents)
		invoice_id = Id.derive("inv", loaded.idempotency_key)
		row = { invoice_id, customer_id: customer.customer_id, currency, total_cents, status: "draft", lines: input.lines, created_at: loaded.now }
		Ok({ output: { invoice_id, total_cents }, effects: [Effect.insert("invoice", invoice_id, row)] })
	}
}

# invoice.get

get_invoice : { invoice_id : Str }, { invoice : Try(Invoice, [NotFound]) } -> Decision(Invoice, [InvoiceNotFound])
get_invoice = |_input, loaded| {
	invoice = loaded.invoice.map_err(|_| InvoiceNotFound)?
	Ok({ output: invoice, effects: [] })
}

# invoice.list

ListIn : { customer_id ?: Str, cursor ?: Str, limit ?: U64 }
InvoiceItem : { invoice_id : Str, customer_id : Str, total_cents : U64, status : Str }

list_invoices : ListIn, { invoices : List(Invoice) } -> Decision({ items : List(InvoiceItem) }, Op.NoErrors)
list_invoices = |input, loaded| {
	items = loaded.invoices.take_first(input.?limit ?? 20).map(|i| { invoice_id: i.invoice_id, customer_id: i.customer_id, total_cents: i.total_cents, status: i.status })
	Ok({ output: { items }, effects: [] })
}

# invoice.issue

issue_invoice : { invoice_id : Str }, { invoice : Try(Invoice, [NotFound]) } -> Decision({ invoice_id : Str, status : Str, number : Str }, [InvoiceNotFound, AlreadyIssued])
issue_invoice = |_input, loaded| {
	invoice = loaded.invoice.map_err(|_| InvoiceNotFound)?
	if invoice.status == "issued" {
		Err(AlreadyIssued)
	} else {
		number = invoice_number(invoice.invoice_id)
		Ok(
			{
				output: { invoice_id: invoice.invoice_id, status: "issued", number },
				effects: [Effect.update("invoice", invoice.invoice_id, { status: "issued", number })],
			},
		)
	}
}

## `inv_3c856373b03ec5ac` -> `INV-3C856373B03EC5AC`. Derived from the invoice, not a
## shared counter: a counter row would be read by every issue plan, so issuing any
## invoice would make every other open plan stale.
invoice_number : Str -> Str
invoice_number = |invoice_id| {
	hex = Str.drop_prefix(invoice_id, "inv_").to_utf8().map(|b| if b >= 'a' and b <= 'z' b - 32 else b)
	"INV-${Str.from_utf8(hex) ?? ""}"
}

# Tests drive each op through the same JSON boundary the host uses.

op_named : Str -> Op
op_named = |name|
	match ops.find_first(|op| Op.name(op) == name) {
		Ok(op) => op
		Err(_) => crash "no op ${name}"
	}

acme = "{\"customer_id\":\"cus_1\",\"name\":\"Acme SRL\",\"currency\":\"EUR\",\"vat_code\":\"RO1\"}"
invoice_in = "{\"customer_id\":\"cus_1\",\"lines\":[{\"description\":\"a\",\"amount_cents\":1500},{\"description\":\"b\",\"amount_cents\":250}]}"
draft = "{\"invoice_id\":\"inv_1\",\"customer_id\":\"cus_1\",\"currency\":\"EUR\",\"total_cents\":1750,\"status\":\"draft\",\"lines\":[],\"created_at\":\"t\"}"

expect Op.check(ops) == []

expect invoice_number("inv_3c856373b03ec5ac") == "INV-3C856373B03EC5AC"

expect Op.load(op_named("invoice.create"), invoice_in) == "{\"ok\":true,\"queries\":[{\"kind\":\"by_id\",\"key\":\"customer\",\"table\":\"customer\",\"id\":\"cus_1\"}]}"

expect Str.contains(Op.load(op_named("invoice.create"), "{\"customer_id\":\"c\",\"lines\":[{\"description\":\"a\",\"amount_cents\":1},{\"description\":\"b\",\"amount_cents\":0}]}"), "\"path\":\"/lines/1/amount_cents\"")

expect Str.contains(Op.load(op_named("customer.create"), "{\"name\":\"Enum SRL\",\"currency\":\"GBP\"}"), "\"path\":\"/currency\"")

expect Str.contains(Op.load(op_named("customer.search"), "{\"query\":\"x\",\"limit\":51}"), "\"path\":\"/limit\"")

expect Op.load(op_named("customer.create"), "{\"name\":\"Acme SRL\",\"currency\":\"EUR\"}") == "{\"ok\":true,\"queries\":[]}"

expect {
	loaded = "{\"customer\":{\"Ok\":${acme}},\"idempotency_key\":\"k1\",\"now\":\"2026-12-15T12:00:00Z\"}"
	id = Id.derive("inv", "k1")
	Op.decide(op_named("invoice.create"), invoice_in, loaded)
	== "{\"ok\":true,\"output\":{\"invoice_id\":\"${id}\",\"total_cents\":1750},\"effects\":[{\"kind\":\"insert\",\"table\":\"invoice\",\"id\":\"${id}\",\"fields\":{\"created_at\":\"2026-12-15T12:00:00Z\",\"currency\":\"EUR\",\"customer_id\":\"cus_1\",\"invoice_id\":\"${id}\",\"lines\":[{\"amount_cents\":1500,\"description\":\"a\"},{\"amount_cents\":250,\"description\":\"b\"}],\"status\":\"draft\",\"total_cents\":1750}}]}"
}

expect {
	loaded = "{\"customer\":{\"Err\":\"NotFound\"},\"idempotency_key\":\"k1\",\"now\":\"t\"}"
	Op.decide(op_named("invoice.create"), invoice_in, loaded) == "{\"ok\":false,\"error\":{\"code\":\"customer_not_found\",\"detail\":null}}"
}

expect {
	usd = "{\"customer_id\":\"cus_1\",\"currency\":\"USD\",\"lines\":[{\"description\":\"a\",\"amount_cents\":1}]}"
	loaded = "{\"customer\":{\"Ok\":${acme}},\"idempotency_key\":\"k1\",\"now\":\"t\"}"
	Op.decide(op_named("invoice.create"), usd, loaded) == "{\"ok\":false,\"error\":{\"code\":\"currency_mismatch\",\"detail\":null}}"
}

expect {
	loaded = "{\"same_vat\":[${acme}],\"idempotency_key\":\"k\",\"now\":\"t\"}"
	Str.starts_with(Op.decide(op_named("customer.create"), "{\"name\":\"B\",\"currency\":\"EUR\",\"vat_code\":\"RO1\"}", loaded), "{\"ok\":false,\"error\":{\"code\":\"duplicate_vat_code\"")
}

expect {
	loaded = "{\"customers\":[${acme}],\"idempotency_key\":\"\",\"now\":\"t\"}"
	Op.decide(op_named("customer.search"), "{\"query\":\"Acme\"}", loaded) == "{\"ok\":true,\"output\":{\"items\":[{\"currency\":\"EUR\",\"customer_id\":\"cus_1\",\"name\":\"Acme SRL\"}]},\"effects\":[]}"
}

expect {
	loaded = "{\"invoice\":{\"Ok\":${draft}},\"idempotency_key\":\"k\",\"now\":\"t\"}"
	Op.decide(op_named("invoice.issue"), "{\"invoice_id\":\"inv_1\"}", loaded)
	== "{\"ok\":true,\"output\":{\"invoice_id\":\"inv_1\",\"number\":\"INV-1\",\"status\":\"issued\"},\"effects\":[{\"kind\":\"update\",\"table\":\"invoice\",\"id\":\"inv_1\",\"fields\":{\"number\":\"INV-1\",\"status\":\"issued\"}}]}"
}

expect {
	issued = Str.replace_each(draft, "\"draft\"", "\"issued\"")
	loaded = "{\"invoice\":{\"Ok\":${issued}},\"idempotency_key\":\"k\",\"now\":\"t\"}"
	Str.starts_with(Op.decide(op_named("invoice.issue"), "{\"invoice_id\":\"inv_1\"}", loaded), "{\"ok\":false,\"error\":{\"code\":\"already_issued\"")
}
