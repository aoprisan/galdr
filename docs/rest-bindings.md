# REST bindings: plain HTTP routes into ops

Status: implemented (bifrost 0.7.0 pinned by commit; see `docs/bifrost-coordination.md`).
Accounts, request context, CORS, body modes and the live channel are section 8.
The host side (route matching, input assembly, REST responses, the rules, OpenAPI path
items) is `bifrost_host`'s `host.rest`, designed in bifrost's `docs/rest-bindings.md`.
This document covers what galdr adds on top.

## 1. What it is

A galdr app can also serve an ordinary HTTP API (`GET /invoices/{invoice_id}`,
`POST /invoices`, `DELETE /invoices/{invoice_id}`) for clients that are not agents:
browsers, mobile apps, curl, other services. A route is another way to call an op:
the same `checks`, `load`, `decide`, effects, approvals, jobs, budgets, outside calls
and traces. `/op/*`, `/mcp` and discovery answer exactly as before.

The ground rules still hold:

- **No hosted effects.** `hosted {}` stays empty; Roc code never sees a request.
- **Only `Str` crosses the boundary.** The host assembles the op's input JSON from the
  path, query and body before `roc_load`; `load` and `decide` receive the same JSON as
  through `POST /op/{name}`.
- **The host owns the contract.** Matching, conversion, checking and response shaping
  are in Zig.
- **Determinism.** A trace stores the assembled input (and `http: {method, path}`), so
  `invoicing replay` is unchanged.

## 2. Declaring a route (Roc)

Builders in `platform/Op.roc`, in the style of `Op.job` and `Op.cost`:

```roc
ops = [
	Op.http_error(
		Op.http(Op.define({ name: "invoice.get", ... }), Get, "/invoices/{invoice_id}"),
		InvoiceNotFound,
		404,
	),
	Op.http_location(
		Op.http_status(Op.http(Op.define({ name: "invoice.create", ... }), Post, "/invoices"), 201),
		"/invoices/{invoice_id}",
	),
	Op.http(Op.define({ name: "invoice.list", ... }), Get, "/invoices"),
]
```

| Builder | Meaning |
| --- | --- |
| `Op.http(op, method, path)` | Bind the op. `method` is `Get`, `Post`, `Put`, `Patch` or `Delete` (HEAD is served for GET routes; OPTIONS answers 204 with `Allow`). `path` has literal segments and `{field}` parameters, each a whole segment, each naming a top-level input field of a scalar type. |
| `Op.http_status(op, status)` | Success status: 200, 201, 202 or 204. Default 200, or 204 when the output record is empty (`{}`); 204 sends no body. |
| `Op.http_location(op, template)` | `Location` header on success, filled from top-level output fields, e.g. `"/invoices/{invoice_id}"`. |
| `Op.http_key_optional(op)` | Calls without `Idempotency-Key` are accepted; the trace id stands in, so a keyless retry is a new call. Refused on ops with `Money` or `Irreversible` effects. |
| `Op.http_error(op, Tag, status)` | The status a domain error gets on the route instead of 422, e.g. `Op.http_error(op, AlreadyIssued, 409)`. Repeat it for each mapped error. |

An op has at most one route. The input comes from the path parameters, then the query
string, then the JSON body (GET and DELETE take no body). Values from the path and query
convert by the field's type in the input schema (`U64` → integer, `Bool` → boolean,
`Str` → string; optional fields `x ?: T` work the same).

The binding is not part of the op descriptor: agent-contract keeps descriptors closed.
`roc_describe` sends it to the host in a separate top-level list:

```json
"http": [{"op": "invoice.get", "method": "GET", "path": "/invoices/{invoice_id}",
          "status": 0, "location": "", "key": "required",
          "errors": [{"code": "invoice_not_found", "status": 404}]}]
```

(`status` 0 means "the default".)

## 3. Checks

Roc has no comptime, so the rules bifrost reports as compile errors run in the host at
startup, from the same code (`host.rest.check` and `host.rest.duplicate`), with the
same rule names: `http-path-syntax`, `http-reserved-path`, `http-param-unknown-field`,
`http-param-type`, `http-get-read-only`, `http-body-method`, `http-reserved-field`,
`http-status`, `http-location-unknown-field`, `http-idempotency-gated`,
`http-error-unknown`, `http-error-status` and `http-route-duplicate`. Their table is in
bifrost's `docs/rest-bindings.md`.

A violation becomes a contract problem, like the ones `Op.check` reports, and the host
refuses to serve:

```
galdr: contract problem: invoice.delete: binds GET /invoices/{invoice_id}: GET is for ops whose only effect is read (/invoices/{invoice_id}) (rule http-get-read-only)
```

`Op.check` itself adds one rule the host cannot see: `http_status`, `http_location`,
`http_key_optional` or `http_error` on an op without `Op.http` is a problem.

## 4. Host wiring (`host/src/galdr.zig`, `discovery.zig`)

1. `parseDescribe` reads the `http` list (`bindRoutes`). Each binding's
   `host.rest.Binding.fields` come from the op's input schema properties (`type`
   string, integer, number or boolean; a `["T","null"]` type or a one-member `anyOf`
   counts as `T`; anything else is `other`). The facts for the rules come from the
   descriptor: read-only from the effects, gated from `money`/`irreversible`, error
   codes, output properties.
2. `install()` sets `host.Route.http`. From there `bifrost_host` does the rest: it
   matches the route in `App.handle`, assembles the input, runs the op's trampoline
   (`roc_load` / `roc_decide` as for `/op`) and shapes the REST response (status,
   `Location`, `Link`, `X-Trace-Id`, problem+json with the mapped statuses, 202 for
   approvals and jobs, plans with a commit at `/op/{name}/commit`).
3. `discovery.zig` adds the route path items from `host.rest.openapiPaths` to
   `/openapi.json` (operation id `<op>_http`), and llms.txt says
   "Also served as `GET /invoices/{invoice_id}`" per bound op.

## 5. Example and tests

- `examples/invoicing/main.roc` binds six ops: `POST /customers` (201,
  `duplicate_vat_code` 409), `POST /invoices` (201 with `Location`),
  `GET /invoices/{invoice_id}` (404), `GET /invoices`,
  `POST /invoices/{invoice_id}/issue` and `DELETE /invoices/{invoice_id}` (404, 409).
- Roc `expect` tests for the builders, the JSON they send and the `Op.check` rule.
- Zig host tests in `galdr.zig` drive `app.handle` with the fake runtime: 201 and
  `Location`, mapped errors as problem+json, a path/body conflict, a GET with a query,
  405 with `Allow`, 202 for a gated op, the 204 default, and bad bindings as problems.
- `tests/rest.hurl` (22 requests, shared with bifrost's example) runs in `just test`
  on its own fresh server; `just rest` runs it alone. The agent-contract suite still
  passes unchanged.

## 6. Differences from bifrost

- Domain errors carry no `path` pointer in galdr (bifrost's `.paths`), so a REST
  problem for a domain error has none either.
- Bindings are checked at startup, not at compile time.

## 7. Later

As in bifrost: raw handlers (webhooks, HTML), `ETag`, and several routes per op. Each
would need a design that keeps `hosted {}` empty. Not yet in galdr (bifrost has them):
free-form JSON fields (`bf.Json`; a Roc input field must have a type the codec knows),
`lastSeen`, random codes (`Id.derive` from the idempotency key stands in), operator
ops run from the command line, and `active_day`/`online` beyond what `loaded.request`
carries.

## 8. Backends for apps (bifrost 0.7.0)

Everything an app backend needs beyond the agent contract, with no hosted effect: the
host does the I/O, Roc decides. `examples/accounts` uses all of it and
`just accounts-check` runs it end to end on both transports (`tests/accounts_live.py`).

| Need | Roc | Host |
| --- | --- | --- |
| Accounts | `Effect.issue_credential(subject)`: two-phase, the token arrives in `loaded.external.credential_issue`; `Effect.revoke_credentials(subject)` | 64-hex bearer tokens, stored hashed, `<credential>` in traces |
| Signed-in callers | `Op.auth(op, Required)` (401 without a token) or `Optional`; `decide` reads `loaded.caller` ("" for none) | descriptor `"auth"`, OpenAPI `security` |
| The caller's rows | `Query.mine(table)`, `Query.find_mine(key, table, field)`, `Query.eq_caller(field)` in a `Query.page` (`load` cannot see the caller) | the caller's subject as id or value |
| Where a call came from | `Op.request_context(op)`: `loaded.request` = `{peer, client_ip, proxied, headers: [{name, value}]}`; `Op.presence(op)` adds `online` and `active_day` | `GALDR_CONTEXT_HEADERS`, `GALDR_TRUSTED_PROXIES` |
| Push | `Effect.notify(subject, record)`, `Effect.notify_all(record)`: sent after commit | `GALDR_LIVE_PATH` (WebSocket; `?token=`), `GALDR_LIVE_AUTH`, `GALDR_LIVE_PRESENCE` |
| Browsers | | `GALDR_CORS_ORIGINS` |
| How long calls are remembered | | `GALDR_RETRY_DAYS` (30; 0 is forever) |
| Whole-value and raw bodies | `Op.http_body(op, Value("doc"))`, `Op.http_body(op, Raw("photo"))` (base64 in a `Str` field), `Op.http_max_body(op, bytes)` | `GALDR_MAX_BODY` (default 1 MiB) |
| Errors with a message | a domain error's payload is its `detail`; REST problems carry `"error"` too | |
| Transport | | `GALDR_TRANSPORT=std_io` |

`Effect.notify`, `issue_credential` and `revoke_credentials` are `Write` effects. A
credential effect is answered like an outside call: `decide` returns it, the host
issues the token (plan mode: `"planned"`; replay: the recorded placeholder) and runs
`decide` again with it; the second decision must return the same effect.
