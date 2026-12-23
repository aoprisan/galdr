app [ops, sources, migrations] { pf: platform "../../platform/main.roc" }

## A small app for real outside services (docs/services.md): an order is paid through a
## payment provider and, only if the charge went through, a receipt goes to the customer
## and a copy to the shop. `just services-check` runs it against `tests/fake_services.py`.

import pf.Op
import pf.Source
import pf.Migration
import pf.Service
import pf.Query
import pf.Effect
import pf.Id
import pf.Check
import pf.Any

## A provider with a form-encoded API and a bearer key, as Stripe has.
payments = Service.form(Service.bearer(Service.http("pay.charge", Post, "https://payments.example/v1/customers/{customer}/charges", { id: "ch_planned" }), "PAYMENTS_KEY"))

## One whose members are called `To`, `TextBody` and `MessageID`, as Postmark's are.
mail =
	Service.http("mail.send", Post, "https://mail.example/v1/messages", { message_id: "msg_planned" })
		->Service.secret_header("X-Mail-Token", "MAIL_TOKEN")
		->Service.timeout_ms(2000)
		->Service.rename("to", "To")
		->Service.rename("text_body", "TextBody")
		->Service.rename("message_id", "MessageID")

## One that takes pictures and its key in the URL, as Pl@ntNet does. It only reads, so its
## failures are an answer like any other.
labels =
	Service.http("label.read", Post, "https://labels.example/v1/read?lang=en", { text: "" })
		->Service.multipart
		->Service.secret_query("api-key", "LABELS_KEY")
		->Service.timeout_ms(2000)
		->Service.answer_failures

Order : { order_id : Str, customer : Str, email : Str, total_cents : U64, status : Str, charge_id : Str, shop_data ?: Any }

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

ops : List(Op)
ops = [
	Op.rename(Op.define(
		{
			name: "order.create",
			doc: "Record an unpaid order of `total_cents` (EUR) for the payment provider's `customer`; receipts go to `email`. `shop-data` is any JSON the shop wants back with the order.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |input| [Check.length("/customer", input.customer, 1, 100), Check.length("/email", input.email, 3, 200), Check.at_least("/total_cents", input.total_cents, 1)],
			load: |_input| [],
			decide: create_order,
			errors: [],
			next: [],
		},
	), "shop_data", "shop-data"),
	Op.rename(Op.define(
		{
			name: "order.get",
			doc: "Get one order: its status (unpaid or paid) and the charge that paid it.",
			effects: [Read],
			idempotency: None,
			checks: |_input| [],
			load: |input| [Query.by_id("order", input.order_id)],
			decide: get_order,
			errors: [OrderNotFound],
			next: [],
		},
	), "shop_data", "shop-data"),
	Op.calls(
		Op.define(
			{
				name: "order.pay",
				doc: "Charge the order's customer and mail a receipt. Moving money waits for a human approval; a plan charges nothing.",
				effects: [Write, Money, External],
				idempotency: KeyRequired,
				checks: |_input| [],
				load: |input| [Query.by_id("order", input.order_id)],
				decide: pay_order,
				errors: [OrderNotFound, AlreadyPaid, PaymentDeclined({ reason: "" })],
				next: [
					{ error: OrderNotFound, op: "order.create", why: "create the order first" },
					{ error: AlreadyPaid, op: "order.get", why: "read the charge that paid it" },
				],
			},
		),
		[payments, mail],
	),
	Op.request_context(
		Op.calls(
			Op.define(
				{
					name: "parcel.scan",
					doc: "Read the label in a picture of a parcel (base64 JPEG), and tell which country the caller is in.",
					effects: [External],
					idempotency: KeyRequired,
					checks: |input| [Check.length("/picture", input.picture, 4, 100000)],
					load: |_input| [],
					decide: scan_parcel,
					errors: [Unreadable({ status: 0, why: "" })],
					next: [],
				},
			),
			[labels, Service.geoip],
		),
	),
	Op.operator(
		Op.define(
			{
				name: "order.settle",
				doc: "Mark an order paid that was paid some other way.",
				effects: [Write],
				idempotency: KeyRequired,
				checks: |_input| [],
				load: |input| [Query.by_id("order", input.order_id)],
				decide: settle_order,
				errors: [OrderNotFound],
				next: [],
			},
		),
	),
]

settle_order : { order_id : Str }, { order : Try(Order, [NotFound]) } -> Decision({ order_id : Str }, [OrderNotFound])
settle_order = |_input, loaded| {
	order = loaded.order.map_err(|_| OrderNotFound)?
	Ok({ output: { order_id: order.order_id }, effects: [Effect.update("order", order.order_id, { status: "paid" })] })
}

ScanLoaded : { request : { client_ip : Str }, external ?: { label_read : Answer({ text : Str }), geoip_country : Answer({ country : Str }) } }

scan_parcel : { picture : Str }, ScanLoaded -> Decision({ text : Str, country : Str }, [Unreadable({ status : U16, why : Str })])
scan_parcel = |input, loaded| {
	calls = [
		Effect.external("label.read", { picture: { file_name: "parcel.jpg", content_type: "image/jpeg", base64: input.picture }, side: "top" }),
		Effect.external("geoip.country", { ip: loaded.request.client_ip }),
	]
	match loaded.?external {
		Err(_) => Ok({ output: { text: "", country: "" }, effects: calls })
		Ok(answers) => {
			label = answers.label_read.map_err(|e| Unreadable({ status: e.status, why: e.body }))?
			country = answers.geoip_country.map_ok(|g| g.country) ?? ""
			Ok({ output: { text: label.text, country }, effects: calls })
		}
	}
}

create_order : { customer : Str, email : Str, total_cents : U64, shop_data ?: Any }, { idempotency_key : Str } -> Decision({ order_id : Str }, Op.NoErrors)
create_order = |input, loaded| {
	order_id = Id.derive("ord", loaded.idempotency_key)
	row : Order
	row = { order_id, customer: input.customer, email: input.email, total_cents: input.total_cents, status: "unpaid", charge_id: "", shop_data: input.?shop_data ?? Null }
	Ok({ output: { order_id }, effects: [Effect.insert("order", order_id, row)] })
}

get_order : { order_id : Str }, { order : Try(Order, [NotFound]) } -> Decision({ order_id : Str, status : Str, total_cents : U64, charge_id : Str, shop_data : Any }, [OrderNotFound])
get_order = |_input, loaded| {
	o = loaded.order.map_err(|_| OrderNotFound)?
	Ok({ output: { order_id: o.order_id, status: o.status, total_cents: o.total_cents, charge_id: o.charge_id, shop_data: o.?shop_data ?? Null }, effects: [] })
}

## What a service answered: the body of a 2xx, or the refusal.
Answer(body) : Try(body, { status : U16, body : Str })

## The charge is there from the second decide on, the mails from the third.
PayLoaded : {
	order : Try(Order, [NotFound]),
	external ?: { pay_charge : Answer({ id : Str }), receipt ?: Answer({ message_id : Str }), shop_copy ?: Answer({ message_id : Str }) },
}

## Each decide repeats the calls already made and may add more. A refused charge becomes
## a domain error, so nothing is mailed and nothing is stored. A refused mail does not
## undo a payment: the order is paid and `receipt` says so.
pay_order : { order_id : Str }, PayLoaded -> Decision({ order_id : Str, status : Str, charge_id : Str, receipt : Str }, [OrderNotFound, AlreadyPaid, PaymentDeclined({ reason : Str })])
pay_order = |_input, loaded| {
	order = loaded.order.map_err(|_| OrderNotFound)?
	charge = Effect.money_through("pay.charge", { customer: order.customer, amount: order.total_cents, currency: "eur" })
	if order.status == "paid" {
		Err(AlreadyPaid)
	} else {
		match loaded.?external {
			Err(_) => Ok({ output: { order_id: order.order_id, status: "unpaid", charge_id: "", receipt: "" }, effects: [charge] })
			Ok(answers) => {
				charged = answers.pay_charge.map_err(|refusal| PaymentDeclined({ reason: refusal.body }))?
				receipt = Effect.external_as("receipt", "mail.send", { to: order.email, text_body: "Paid ${order.total_cents.to_str()} cents, charge ${charged.id}." })
				shop_copy = Effect.external_as("shop_copy", "mail.send", { to: "shop@example.com", text_body: "Order ${order.order_id} is paid." })
				sent = match answers.?receipt {
					Ok(Ok(message)) => message.message_id
					Ok(Err(refusal)) => "refused with ${refusal.status.to_str()}"
					Err(_) => ""
				}
				Ok(
					{
						output: { order_id: order.order_id, status: "paid", charge_id: charged.id, receipt: sent },
						effects: [charge, receipt, shop_copy, Effect.update("order", order.order_id, { status: "paid", charge_id: charged.id })],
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

unpaid = "{\"order\":{\"Ok\":{\"order_id\":\"ord_1\",\"customer\":\"cus_1\",\"email\":\"a@b.c\",\"total_cents\":2500,\"status\":\"unpaid\",\"charge_id\":\"\"}},\"idempotency_key\":\"k\",\"now\":\"t\""

pay : Str -> Str
pay = |external| Op.decide(op_named("order.pay"), "{\"order_id\":\"ord_1\"}", "${unpaid}${external}}")

expect Op.check(ops) == []
expect Op.decide(op_named("parcel.scan"), "{\"picture\":\"/9j/\"}", "{\"request\":{\"client_ip\":\"1.2.3.4\"},\"external\":{\"label_read\":{\"Err\":{\"status\":0,\"body\":\"timeout\"}},\"geoip_country\":{\"Ok\":{\"country\":\"RO\"}}}}") == "{\"ok\":false,\"error\":{\"code\":\"unreadable\",\"detail\":{\"status\":0,\"why\":\"timeout\"}}}"
expect pay("").contains("\"effects\":[{\"kind\":\"money\",\"service\":\"pay.charge\",\"request\":{\"amount\":2500,\"currency\":\"eur\",\"customer\":\"cus_1\"}}]")
expect {
	second = pay(",\"external\":{\"pay_charge\":{\"Ok\":{\"id\":\"ch_1\",\"livemode\":false}}}")
	second.contains("\"as\":\"receipt\"") and second.contains("charge ch_1")
}
expect pay(",\"external\":{\"pay_charge\":{\"Err\":{\"status\":402,\"body\":\"card_declined\"}}}") == "{\"ok\":false,\"error\":{\"code\":\"payment_declined\",\"detail\":{\"reason\":\"card_declined\"}}}"
expect pay(",\"external\":{\"pay_charge\":{\"Ok\":{\"id\":\"ch_1\"}},\"receipt\":{\"Err\":{\"status\":422,\"body\":\"\"}},\"shop_copy\":{\"Ok\":{\"message_id\":\"m\"}}}").contains("\"receipt\":\"refused with 422\"")

sources : List(Source)
sources = []

migrations : List(Migration)
migrations = []
