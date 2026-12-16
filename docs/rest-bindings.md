# Design: plain HTTP routes (REST bindings)

Status: proposed, not implemented. The host side (routing, input assembly, REST
responses, idempotency modes, OpenAPI) lives in `bifrost_host` and is designed in
bifrost's `docs/rest-bindings.md`. This document covers what galdr adds on top.

## 1. Goal

Let a galdr app also serve an ordinary HTTP API (`GET /invoices/{id}`,
`POST /invoices`) for clients that are not agents, with no change to how an op loads
and decides. A REST route is another way to call an op: same `checks`, `load`,
`decide`, effects, approvals, jobs, budgets and traces.

Ground rules that still hold:

- **No hosted effects.** `hosted {}` stays empty; Roc code never sees a request.
- **Only `Str` crosses the boundary.** The host assembles the op's input JSON from the
  path, query and body before `roc_load`; `load` and `decide` receive the same JSON as
  through `POST /op/{name}`.
- **The host owns the contract.** Matching, conversion and response shaping are in Zig.
- **Determinism.** Replay is unchanged: a trace stores the assembled input.

## 2. Declaring a binding (Roc)

A builder in `platform/Op.roc`, in the style of `Op.job` and `Op.cost`:

```roc
ops = [
	Op.define({ name: "invoice.get", ... })
	|> Op.http(Get, "/invoices/{invoice_id}"),

	Op.define({ name: "invoice.create", ... })
	|> Op.http_with(Post, "/invoices", { status: 201, location: "/invoices/{invoice_id}" }),

	Op.define({ name: "invoice.delete", ... })
	|> Op.http(Delete, "/invoices/{invoice_id}"),
]
```

```roc
Method : [Get, Post, Put, Patch, Delete]
http : Op, Method, Str -> Op
http_with : Op, Method, Str, { status ?: U16, location ?: Str, idempotency ?: [Required, Optional] } -> Op
```

The builder adds an `http` member to the op's descriptor JSON (through `with_field`):

```json
"http": { "method": "GET", "path": "/invoices/{invoice_id}", "status": 200,
          "location": null, "idempotency": "required" }
```

## 3. Checks

Roc has no comptime, so the rules bifrost reports as compile errors are checked in two
places, with the same rule names:

- **`Op.check`** (its problems go out in `roc_describe`, and the host refuses to serve
  while there are any): per-op rules
  that need only the descriptor: `http-param-unknown-field` (a `{param}` not in the input
  schema), `http-param-type`, `http-get-read-only`, `http-body-method`,
  `http-reserved-path`, `http-location-unknown-field`, `http-idempotency-gated`, and
  `http-route-duplicate` across the `ops` list.
- **The host** (`bifrost_host` match-table build) repeats `http-route-duplicate`, so a
  broken descriptor can never serve two ops on one route.

The problems come back in the same list `Op.check` already returns, so the app's
`expect Op.check(ops) == []` test and the host report them like today's problems.

## 4. Host wiring (`host/src/galdr.zig`)

1. The descriptor parser reads the optional `http` member into the op table
   (method, path split into segments, status, location, idempotency mode).
2. `install()` copies it into `host.Route.http`, next to `idempotency_key_required`,
   `gated_effects`, `job` and `cost`.
3. Nothing else changes in galdr: `bifrost_host` matches the route, builds the input
   JSON, calls the op's trampoline (`roc_load` / `roc_decide` as now), and shapes the
   REST response.
4. `discovery.zig`, if it shapes descriptors itself, passes `http` through; OpenAPI comes
   from `bifrost_host`.

## 5. Example and tests

- `examples/invoicing/main.roc`: bind `invoice.get`, `invoice.list`, `invoice.create`
  and `invoice.delete`.
- Roc `expect` tests for `Op.http` descriptors and each `Op.check` rule.
- Zig host tests in `galdr.zig` through `app.handle` with the fake runtime: match, 405,
  conversion, conflicting members, REST error bodies, replay across both front doors.
- A Hurl file `tests/rest.hurl` run by `just test`; `just conformance` must still pass
  unchanged.

## 6. Implementation plan

1. Wait for (or pin) the bifrost release that ships REST bindings in `bifrost_host`
   (see bifrost's plan, steps 1 to 6); record the pin in `docs/bifrost-coordination.md`.
2. `Op.http` / `Op.http_with` and the descriptor member; `expect` tests.
3. `Op.check` rules; `expect` tests.
4. Descriptor parsing and `install()` wiring; host tests.
5. Invoicing bindings and `tests/rest.hurl` in `just test`.
6. `docs/target-api.md` section on bindings, `docs/DECISIONS.md` entry (REST bindings
   are an extension beyond agent-contract), README, AGENTS.md milestone.

## 7. Open questions

Shared with bifrost (plan mode on REST routes, list body shape, several routes per op),
plus:

1. Should `Op.http` infer the method from effects (read-only → GET, write → POST) when
   omitted? Proposed: no, keep it explicit.
2. Should galdr's `Op.check` failures for bindings stop startup or only drop the
   binding with a warning? Proposed: stop startup, like other descriptor problems.
