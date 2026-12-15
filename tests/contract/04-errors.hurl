# galdr's stand-in for agent-contract tests/04-errors.hurl (contract sections 3-4),
# written from docs/agent-contract.md against examples/invoicing until the suite is
# reachable. Variables: base, run_id.

# 404 unknown_op names the closest operation.
POST {{base}}/op/invoice.creat
{}
HTTP 404
[Asserts]
jsonpath "$.ok" == false
jsonpath "$.trace" startsWith "tr_"
jsonpath "$.error.code" == "unknown_op"
jsonpath "$.error.type" == "urn:agent-contract:unknown_op"
jsonpath "$.error.next[0].op" == "invoice.create"

# 428 without an Idempotency-Key on an op with a write effect.
POST {{base}}/op/invoice.create
{"customer_id":"cus_x","currency":"EUR","lines":[]}
HTTP 428
[Asserts]
jsonpath "$.error.code" == "idempotency_key_required"

# 400 invalid_input: unknown field, with its JSON Pointer.
POST {{base}}/op/invoice.create
Idempotency-Key: {{run_id}}-e1
{"customer_id":"cus_x","currency":"EUR","lines":[],"admin":true}
HTTP 400
[Asserts]
jsonpath "$.error.code" == "invalid_input"
jsonpath "$.error.path" == "/admin"

# 400 invalid_input: wrong type, nested path.
POST {{base}}/op/invoice.create
Idempotency-Key: {{run_id}}-e2
{"customer_id":"cus_x","currency":"EUR","lines":[{"description":"a","amount_cents":-5}]}
HTTP 400
[Asserts]
jsonpath "$.error.code" == "invalid_input"
jsonpath "$.error.path" == "/lines/0/amount_cents"

# 400 invalid_input: missing field.
POST {{base}}/op/customer.search
{}
HTTP 400
[Asserts]
jsonpath "$.error.code" == "invalid_input"
jsonpath "$.error.path" == "/query"

# 422 domain error, typed by op, with a next hint.
POST {{base}}/op/invoice.create
Idempotency-Key: {{run_id}}-e3
{"customer_id":"cus_missing","currency":"EUR","lines":[]}
HTTP 422
[Asserts]
jsonpath "$.ok" == false
jsonpath "$.error.code" == "customer_not_found"
jsonpath "$.error.type" == "urn:op:invoice.create:customer_not_found"
jsonpath "$.error.title" == "Customer not found"
jsonpath "$.error.retryable" == false
jsonpath "$.error.next[0].op" == "customer.search"
jsonpath "$.error.next[0].why" exists

# 422 from a decision that read data: currency mismatch.
POST {{base}}/op/customer.create
Idempotency-Key: {{run_id}}-c1
{"name":"Errors {{run_id}}","vat_code":"ERR{{run_id}}","currency":"EUR"}
HTTP 200
[Captures]
customer_id: jsonpath "$.data.customer_id"

POST {{base}}/op/invoice.create
Idempotency-Key: {{run_id}}-e4
{"customer_id":"{{customer_id}}","currency":"USD","lines":[]}
HTTP 422
[Asserts]
jsonpath "$.error.code" == "currency_mismatch"

# 422 idempotency_key_reused: same key, different body.
POST {{base}}/op/customer.create
Idempotency-Key: {{run_id}}-c1
{"name":"Someone else","vat_code":"ERR{{run_id}}","currency":"EUR"}
HTTP 422
[Asserts]
jsonpath "$.error.code" == "idempotency_key_reused"

# Same key, same body: the stored response, marked as replayed.
POST {{base}}/op/customer.create
Idempotency-Key: {{run_id}}-c1
{"name":"Errors {{run_id}}","vat_code":"ERR{{run_id}}","currency":"EUR"}
HTTP 200
Idempotent-Replayed: true
[Asserts]
jsonpath "$.data.customer_id" == {{customer_id}}

# Non-POST on an operation.
GET {{base}}/op/invoice.create
HTTP 405
