# galdr's stand-in for agent-contract tests/05-plan-commit.hurl (contract section 5).
# Variables: base, run_id.

POST {{base}}/op/customer.create
Idempotency-Key: {{run_id}}-pc-c
{"name":"Plan {{run_id}}","vat_code":"PLAN{{run_id}}","currency":"EUR"}
HTTP 200
[Captures]
customer_id: jsonpath "$.data.customer_id"

# A plan returns the data and the effects, and applies nothing.
POST {{base}}/op/invoice.create?mode=plan
Idempotency-Key: {{run_id}}-pc-1
{"customer_id":"{{customer_id}}","currency":"EUR","lines":[{"description":"a","amount_cents":1500},{"description":"b","amount_cents":250}]}
HTTP 200
[Asserts]
jsonpath "$.ok" == true
jsonpath "$.data.total_cents" == 1750
jsonpath "$.data.invoice_id" startsWith "inv_"
jsonpath "$.plan.effects" count == 1
jsonpath "$.plan.effects[0].kind" == "insert"
jsonpath "$.plan.effects[0].target" == "invoice"
jsonpath "$.plan.commit_token" startsWith "ct_"
jsonpath "$.plan.expires_at" matches /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/
[Captures]
token: jsonpath "$.plan.commit_token"
planned_id: jsonpath "$.data.invoice_id"

# A second plan with the same key reports the same id (ids derive from the key).
POST {{base}}/op/invoice.create?mode=plan
Idempotency-Key: {{run_id}}-pc-1
{"customer_id":"{{customer_id}}","currency":"EUR","lines":[{"description":"a","amount_cents":1500},{"description":"b","amount_cents":250}]}
HTTP 200
[Asserts]
jsonpath "$.data.invoice_id" == {{planned_id}}

# Commit needs the plan's Idempotency-Key.
POST {{base}}/op/invoice.create/commit
Idempotency-Key: {{run_id}}-pc-other
{"commit_token":"{{token}}"}
HTTP 400
[Asserts]
jsonpath "$.error.code" == "invalid_input"

# Commit applies the plan and returns the same data.
POST {{base}}/op/invoice.create/commit
Idempotency-Key: {{run_id}}-pc-1
{"commit_token":"{{token}}"}
HTTP 200
[Asserts]
jsonpath "$.ok" == true
jsonpath "$.data.invoice_id" == {{planned_id}}
jsonpath "$.data.total_cents" == 1750

# A token commits once.
POST {{base}}/op/invoice.create/commit
Idempotency-Key: {{run_id}}-pc-1
{"commit_token":"{{token}}"}
HTTP 410
[Asserts]
jsonpath "$.error.code" == "plan_expired"
jsonpath "$.error.next[0].op" == "invoice.create"

# After the commit, the key replays the committed response.
POST {{base}}/op/invoice.create
Idempotency-Key: {{run_id}}-pc-1
{"customer_id":"{{customer_id}}","currency":"EUR","lines":[{"description":"a","amount_cents":1500},{"description":"b","amount_cents":250}]}
HTTP 200
Idempotent-Replayed: true
[Asserts]
jsonpath "$.data.invoice_id" == {{planned_id}}

# Unknown token.
POST {{base}}/op/invoice.create/commit
Idempotency-Key: {{run_id}}-pc-2
{"commit_token":"ct_nope"}
HTTP 410
[Asserts]
jsonpath "$.error.code" == "plan_expired"

# A domain error in plan mode is the same error, with no plan.
POST {{base}}/op/invoice.create?mode=plan
Idempotency-Key: {{run_id}}-pc-3
{"customer_id":"cus_missing","currency":"EUR","lines":[]}
HTTP 422
[Asserts]
jsonpath "$.error.code" == "customer_not_found"
jsonpath "$.plan" not exists

# A plan whose data changed before commit is stale. Two plans with one key derive the
# same customer id; each saw it absent, so committing one makes the other stale.
POST {{base}}/op/customer.create?mode=plan
Idempotency-Key: {{run_id}}-pc-s
{"name":"Stale {{run_id}}","vat_code":"STALE{{run_id}}","currency":"EUR"}
HTTP 200
[Captures]
stale_a: jsonpath "$.plan.commit_token"

POST {{base}}/op/customer.create?mode=plan
Idempotency-Key: {{run_id}}-pc-s
{"name":"Stale {{run_id}}","vat_code":"STALE{{run_id}}","currency":"EUR"}
HTTP 200
[Captures]
stale_b: jsonpath "$.plan.commit_token"

POST {{base}}/op/customer.create/commit
Idempotency-Key: {{run_id}}-pc-s
{"commit_token":"{{stale_a}}"}
HTTP 200

POST {{base}}/op/customer.create/commit
Idempotency-Key: {{run_id}}-pc-s
{"commit_token":"{{stale_b}}"}
HTTP 409
[Asserts]
jsonpath "$.error.code" == "plan_stale"
