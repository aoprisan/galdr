import JsonText
import Codec
import Query
import Effect
import Check
import Service

## An operation: the one declaration every agent-facing artifact is generated from.
##
## `Op.define` is generic over the op's input, loaded, output and error types and
## erases them to the JSON boundary, so an app's `ops` is one `List(Op)`.
Op := {
	name : Str,
	descriptor : Str,
	no_auto_approve : Bool,
	operator : Bool,
	gated : Bool,
	problems : List(Str),
	next_ops : List(Str),
	http : { method : Str, path : Str, status : U16, location : Str, key_optional : Bool, errors : List({ code : Str, status : U16 }), body : Str, body_field : Str, max_body : U64 },
	context : { request : Bool, presence : Bool },
	live : { command : Str, connect : Bool },
	read_only : Bool,
	trace : Str,
	every_ms : U64,
	calls : List(Service),
	calls_out : Bool,
	indexes : List({ table : Str, fields : List(Str) }),
	renames : List({ field : Str, json_name : Str }),
	load : Str -> Str,
	decide : Str, Str -> Str,
}.{
	## The error type of an op with no domain errors (declare `errors: []`). Roc 0.1
	## cannot encode the empty union `[]`, so this stands in for it; never return it.
	NoErrors : [NoErrors]

	## Declare an operation.
	##
	## - `effects`: the classes of effect `decide` may return (`Read` for none).
	## - `idempotency`: `None` for read-only ops, `KeyRequired` otherwise.
	## - `checks`: rules on the parsed input a type cannot state (`Check`); the first
	##   failure is a 400 `invalid_input` before any query runs.
	## - `load`: the queries to run for an input; results arrive in `decide`'s `loaded`,
	##   with `now` (RFC 3339, whole seconds), `now_ms` (the same instant in
	##   milliseconds since 1970, an `I64`) and `idempotency_key` added by the host.
	## - `errors`: every domain error `decide` can return.
	## - `next`: per error, ops that help fix it.
	define = |decl| {
		same_types(decl.checks, decl.load, decl.decide, decl.errors, decl.next)
		# The checks, run on a sample input, put their limits into the input schema.
		check_keywords =
			match Codec.sample_of_arg(decl.load) {
				Ok(sample) => Check.schema_keywords((decl.checks)(sample))
				Err(_) => []
			}
		input_schema = Codec.schema_of_arg(decl.load, check_keywords)
		output_schema = Codec.schema_of_output(decl.decide)
		error_names = decl.errors.map(|e| JsonText.tag(Json.to_str(e)).name)
		next = decl.next.map(|n| { code: JsonText.snake_case(JsonText.tag(Json.to_str(n.error)).name), name: JsonText.tag(Json.to_str(n.error)).name, op: n.op, why: n.why })
		effects = decl.effects.map(|e| JsonText.snake_case(JsonText.tag(Json.to_str(e)).name))
		idempotency = JsonText.snake_case(JsonText.tag(Json.to_str(decl.idempotency)).name)

		errors_json = error_names.map(
			|error_name| {
				code = JsonText.snake_case(error_name)
				helpers = next.keep_if(|n| n.code == code).map(|n| JsonText.object([("op", JsonText.str(n.op)), ("why", JsonText.str(n.why))]))
				JsonText.object([("code", JsonText.str(code)), ("title", JsonText.str(title_of(code))), ("next", JsonText.array(helpers))])
			},
		)

		descriptor_json = JsonText.object(
			[
				("name", JsonText.str(decl.name)),
				("doc", JsonText.str(decl.doc)),
				("input_schema", input_schema ?? "{}"),
				("output_schema", output_schema ?? "{}"),
				("errors", JsonText.array(errors_json)),
				("effects", JsonText.array(effects.map(JsonText.str))),
				("idempotency", JsonText.str(idempotency)),
			],
		)

		writes = effects.any(|e| e != "read")
		problems = [
			if valid_name(decl.name) [] else ["${decl.name}: name must be dotted lowercase, e.g. invoice.create"],
			schema_problem(decl.name, "input", input_schema),
			schema_problem(decl.name, "output", output_schema),
			if writes and idempotency != "key_required" ["${decl.name}: an op with a non-read effect needs idempotency: KeyRequired"] else [],
			if !writes and idempotency != "none" ["${decl.name}: a read-only op takes idempotency: None"] else [],
			next.keep_if(|n| !error_names.contains(n.name)).map(|n| "${decl.name}: next names ${n.name}, which is not in errors"),
		].fold([], List.concat)

		{
			name: decl.name,
			descriptor: descriptor_json,
			no_auto_approve: Bool.False,
			operator: Bool.False,
			gated: effects.any(|e| e == "money" or e == "irreversible"),
			problems,
			next_ops: next.map(|n| n.op),
			http: no_http,
			context: { request: Bool.False, presence: Bool.False },
			live: { command: "", connect: Bool.False },
			read_only: !writes,
			trace: "",
			every_ms: 0,
			calls: [],
			indexes: [],
			renames: [],
			calls_out: effects.any(|e| e == "external" or e == "money"),
			load: |input_json|
				match Codec.parse(input_json) {
					Ok(input) =>
						match Check.first_failure((decl.checks)(input)) {
							Ok(failure) => invalid(Invalid(failure))
							Err(AllPass) => JsonText.object([("ok", "true"), ("queries", JsonText.array((decl.load)(input).map(Query.to_json)))])
						}
					Err(err) => invalid(err)
				},
			decide: |input_json, loaded_json|
				match Codec.parse(input_json) {
					Err(err) => invalid(err)
					Ok(input) =>
						match Codec.parse_lenient(loaded_json) {
							Err(err) => internal("loaded data does not match the op's loaded type: ${describe_error(err)}")
							Ok(loaded) =>
								match (decl.decide)(input, loaded) {
									Ok(decision) =>
										JsonText.object([("ok", "true"), ("output", Json.to_str(decision.output)), ("effects", JsonText.array(decision.effects.map(Effect.to_json)))])
									Err(err) => {
										tag = JsonText.tag(Json.to_str(err))
										JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str(JsonText.snake_case(tag.name))), ("detail", tag.payload)]))])
									}
								}
						}
				},
		}
	}

	## Run the op as a job (agent-contract 2.1): a live call with valid input answers 202
	## `job_started` at once, and the host runs `load` and `decide` in the background;
	## the job's `response` is the envelope a direct call would have returned. Plan mode
	## still answers at once. The descriptor gets `"job": true`.
	job : Op -> Op
	job = |op| with_field(op, "job", "true")

	## The op's cost in units per call (agent-contract 3.1): the envelope reports it, and
	## with a budget (`GALDR_COST_BUDGET`) each caller may spend that many units per hour
	## before 429 `budget_exceeded`. The descriptor gets `"cost": units`.
	cost : Op, U32 -> Op
	cost = |op, units| with_field(op, "cost", units.to_str())

	## The op waits for a human even when the host auto-approves
	## (`AGENT_CONTRACT_AUTO_APPROVE`). Only for ops with a `Money` or `Irreversible`
	## effect: on any other op it is a contract problem.
	no_auto_approve : Op -> Op
	no_auto_approve = |op| {
		..op,
		no_auto_approve: Bool.True,
		problems: if op.gated op.problems else op.problems.append("${op.name}: no_auto_approve needs a Money or Irreversible effect"),
	}

	## Ops that `no_auto_approve` marked (host-only; not part of the descriptor).
	is_no_auto_approve : Op -> Bool
	is_no_auto_approve = |op| op.no_auto_approve

	## Keep the op for whoever runs the server: nobody can call it over HTTP or MCP, no
	## discovery document lists it, and `<app> call NAME [JSON | @FILE] [--key KEY]` runs
	## it on `GALDR_DB`, also while the server runs. For settings, loading data and
	## repairs. It has no `Op.http` and no live channel (rule operator-only).
	operator : Op -> Op
	operator = |op| { ..op, operator: Bool.True }

	## Ops that `operator` marked (host-only; not part of the descriptor).
	is_operator : Op -> Bool
	is_operator = |op| op.operator

	## `op` with `"key": json` appended to its descriptor.
	with_field : Op, Str, Str -> Op
	with_field = |op, key, json| { ..op, descriptor: "${op.descriptor.drop_suffix("}")},${JsonText.str(key)}:${json}}" }

	## Also serve the op as a plain HTTP route (`docs/rest-bindings.md`), for clients
	## that are not agents: `Op.http(op, Get, "/invoices/{invoice_id}")`. Each
	## `{param}` names a top-level input field; the rest of the input comes from the
	## query string (GET, DELETE) or the JSON body (POST, PUT, PATCH). The answer is the
	## output itself (200 unless `http_status` says otherwise), errors are
	## `application/problem+json`. The host checks the binding at startup (rules
	## `http-*`) and refuses to serve a bad one. Not part of the op descriptor.
	http : Op, [Get, Post, Put, Patch, Delete], Str -> Op
	http = |op, method, path| with_http(op, |h| { ..h, method: method_name(method), path })

	## The route's success status: 200 (the default), 201, 202 or 204 (no body).
	http_status : Op, U16 -> Op
	http_status = |op, status| with_http(op, |h| { ..h, status })

	## A `Location` header on success, filled from output fields:
	## `"/invoices/{invoice_id}"`.
	http_location : Op, Str -> Op
	http_location = |op, location| with_http(op, |h| { ..h, location })

	## The route accepts calls without an `Idempotency-Key` (the trace id stands in, so
	## a retry is not deduplicated). Only for routes whose op is not gated.
	http_key_optional : Op -> Op
	http_key_optional = |op| with_http(op, |h| { ..h, key_optional: Bool.True })

	## The status a domain error gets on the route (it is 422 otherwise):
	## `Op.http_error(op, InvoiceNotFound, 404)`. Any from 400 to 599.
	http_error = |op, err, status| {
		code = JsonText.snake_case(JsonText.tag(Json.to_str(err)).name)
		with_http(op, |h| { ..h, errors: h.errors.append({ code, status }) })
	}

	## Where the route's input comes from besides the path and query: `Value("doc")`
	## makes the whole JSON body (any value) the input field `doc`; `Raw("photo")`
	## puts the body's bytes, base64, into the `Str` field `photo` (uploads). The
	## default is the body's members as input fields. POST, PUT and PATCH only.
	http_body : Op, [Value(Str), Raw(Str)] -> Op
	http_body = |op, mode|
		match mode {
			Value(member) => with_http(op, |h| { ..h, body: "value", body_field: member })
			Raw(member) => with_http(op, |h| { ..h, body: "raw", body_field: member })
		}

	## The largest body the route takes, in bytes (413 `payload_too_large` past it);
	## otherwise `GALDR_MAX_BODY` (1 MiB by default).
	http_max_body : Op, U64 -> Op
	http_max_body = |op, bytes| with_http(op, |h| { ..h, max_body: bytes })

	## Who may call the op. `Required`: only callers with a bearer credential
	## (`Authorization: Bearer <token>`, issued by `Effect.issue_credential`), 401
	## otherwise; `Optional`: anyone, signed in or not. `decide` reads the subject as
	## `loaded.caller` ("" for none). Idempotency keys are kept per caller. The
	## descriptor gets `"auth"`, and OpenAPI the bearer scheme.
	auth : Op, [Required, Optional] -> Op
	auth = |op, level|
		with_field(
			op,
			"auth",
			JsonText.str(
				match level {
					Required => "required"
					Optional => "optional"
				},
			),
		)

	## `decide` gets where the call came from as `loaded.request`:
	## `{ peer : Str, client_ip : Str, proxied : Bool, headers : List({ name : Str, value : Str }) }`
	## (`client_ip` from `X-Forwarded-For` behind `GALDR_TRUSTED_PROXIES`; the headers
	## named in `GALDR_CONTEXT_HEADERS`). Not part of the descriptor.
	request_context : Op -> Op
	request_context = |op| { ..op, context: { ..op.context, request: Bool.True } }

	## `decide` gets who is around in `loaded.request`: `online` (live connections,
	## `GALDR_LIVE_PATH`) and `active_day` (callers seen in the last 24 hours).
	presence : Op -> Op
	presence = |op| { ..op, context: { ..op.context, presence: Bool.True } }

	## Run the op on the live channel (`GALDR_LIVE_PATH`) when a client sends a text
	## frame `{"op": "<command>", ...}`; the rest of the frame is the op's input:
	## `Op.live_command(op, "subscribe")`. A command is read-only (`effects: [Read]`)
	## and reached only on the live channel (no `Op.http`; not in `/op`, MCP or
	## discovery) (rule live-op-read-only). It sees the connection: `Query.topics`,
	## and the effects `Effect.subscribe`, `unsubscribe` and `reply`.
	live_command : Op, Str -> Op
	live_command = |op, command| { ..op, live: { ..op.live, command } }

	## Run the op when a live-channel connection opens, with the query string's
	## parameters as its input, all strings (`?symbols=AAPL,SPY` ->
	## `{"symbols":"AAPL,SPY"}`). Read-only like a command (rule live-op-read-only);
	## at most one op per app.
	live_connect : Op -> Op
	live_connect = |op| { ..op, live: { ..op.live, connect: Bool.True } }

	## Which of the op's calls keep a trace at `/_agent/trace/{id}`, overriding
	## `GALDR_TRACE`: `All`, `Writes` (calls that applied effects) or `Errors`.
	## Quiet a hot read with `Errors`; a dropped trace answers 404 `trace_not_kept`.
	trace : Op, [All, Writes, Errors] -> Op
	trace = |op, mode|
		{
			..op,
			trace: match mode {
				All => "all"
				Writes => "writes"
				Errors => "errors"
			},
		}

	## The op's trace mode as JSON for the host, or `None` when it keeps the default.
	trace_json : Op -> Try(Str, [None])
	trace_json = |op|
		if op.trace.is_empty()
			Err(None)
		else
			Ok(JsonText.object([("op", JsonText.str(op.name)), ("mode", JsonText.str(op.trace))]))

	## The server calls the op itself, with input `{}`, once in every interval of `ms`
	## milliseconds (100 or more), for work that is due at a time:
	##
	## ```
	## Op.every(Op.define({ name: "job.settle", load: |_| [Query.page("due", "job", {
	##     filter: [Query.eq("status", "running"), Query.lte_now("due_at_ms")], ... })], ... }), 1000)
	## ```
	##
	## An interval's call happens once, also when the server is killed during it, and
	## intervals in which no server ran are skipped: look for everything that is due, not
	## for what is due just now. A call that finds nothing to do leaves nothing behind.
	## Nobody else can call the op and no document lists it, so it takes no required
	## input, no route, no `Op.auth`, and no `Money` or `Irreversible` effect (rules
	## schedule-*). See docs/schedules.md.
	every : Op, U64 -> Op
	every = |op, ms| { ..op, every_ms: ms }

	## The op's interval as JSON for the host, or `None` when nothing calls it by itself.
	every_json : Op -> Try(Str, [None])
	every_json = |op|
		if op.every_ms == 0
			Err(None)
		else
			Ok(JsonText.object([("op", JsonText.str(op.name)), ("every_ms", op.every_ms.to_str())]))

	## The outside services the op may call (`Service.http`, docs/services.md):
	## `Op.calls(op, [mail])`. `decide` then returns `Effect.external("mail.send", ...)`
	## (class `External`) or `Effect.money_through` (class `Money`); the host refuses a
	## call to a service that is not listed. Not part of the descriptor.
	calls : Op, List(Service) -> Op
	calls = |op, services| {
		..op,
		calls: services,
		problems: if op.calls_out op.problems else op.problems.append("${op.name}: Op.calls needs an External or Money effect (rule service-effects)"),
	}

	## The op's services as JSON for the host, or `None` when it declares none.
	calls_json : Op -> Try(Str, [None])
	calls_json = |op|
		if op.calls.is_empty()
			Err(None)
		else
			Ok(JsonText.object([("op", JsonText.str(op.name)), ("services", JsonText.array(op.calls.map(Service.to_json)))]))

	## Call a field something else in JSON than in Roc, whose field names are lowercase
	## letters, digits and `_`: `Op.rename(op, "vat_id", "vat-id")`. It holds for every
	## field of that name in the input and the output, nested ones too, but not inside an
	## `Any`. Schemas, discovery, error paths, routes and MCP all show the JSON name, and
	## the Roc name is an unknown field to callers. Rows in the store keep the Roc name.
	## Do several by nesting.
	rename : Op, Str, Str -> Op
	rename = |op, field, json_name| { ..op, renames: op.renames.append({ field, json_name }) }

	## The op's renames as JSON for the host, or `None` when it has none.
	renames_json : Op -> Try(Str, [None])
	renames_json = |op|
		if (op.renames.is_empty())
			Err(None)
		else
			Ok(JsonText.object([("op", JsonText.str(op.name)), ("fields", JsonText.array(op.renames.map(JsonText.rename)))]))

	## An index one of the op's queries needs (`Query.find`, `Query.find_mine`,
	## `Query.page`), so it does not read the whole table: the fields compared for
	## equality, then the one ordered by. `Op.index(op, "task", ["state", "due"])`.
	## Give an op several by nesting. The server builds an index in the background the
	## first time it starts with it, and drops a table's indexes that no op declares any
	## more (once the table has at least one declared). Not part of the descriptor.
	index : Op, Str, List(Str) -> Op
	index = |op, table, fields| {
		..op,
		indexes: op.indexes.append({ table, fields }),
		problems: if fields.is_empty() or table.is_empty() op.problems.append("${op.name}: Op.index needs a table and at least one field (rule index-fields)") else op.problems,
	}

	## The op's indexes as JSON for the host.
	indexes_json : Op -> List(Str)
	indexes_json = |op| op.indexes.map(|i| JsonText.object([("table", JsonText.str(i.table)), ("fields", JsonText.array(i.fields.map(JsonText.str)))]))

	## Whether the op runs on the live channel only (`live_command`, `live_connect`).
	is_live : Op -> Bool
	is_live = |op| !op.live.command.is_empty() or op.live.connect

	## The op's live-channel role as JSON for the host, or `None` when it has none.
	live_json : Op -> Try(Str, [None])
	live_json = |op|
		if is_live(op)
			Ok(JsonText.object([("op", JsonText.str(op.name)), ("command", JsonText.str(op.live.command)), ("connect", bool_json(op.live.connect))]))
		else
			Err(None)

	## The op's request context as JSON for the host, or `None` when it wants none.
	context_json : Op -> Try(Str, [None])
	context_json = |op|
		if op.context.request or op.context.presence
			Ok(JsonText.object([("op", JsonText.str(op.name)), ("request", bool_json(op.context.request)), ("presence", bool_json(op.context.presence))]))
		else
			Err(None)

	## The op's route as JSON for the host, or `None` when it has none.
	http_json : Op -> Try(Str, [None])
	http_json = |op| {
		h = op.http
		if h.method.is_empty()
			Err(None)
		else
			Ok(
				JsonText.object(
					[
						("op", JsonText.str(op.name)),
						("method", JsonText.str(h.method)),
						("path", JsonText.str(h.path)),
						("status", h.status.to_str()),
						("location", JsonText.str(h.location)),
						("key", JsonText.str(if h.key_optional "optional" else "required")),
						("errors", JsonText.array(h.errors.map(|e| JsonText.object([("code", JsonText.str(e.code)), ("status", e.status.to_str())])))),
						("body", JsonText.str(if h.body.is_empty() "members" else h.body)),
						("body_field", JsonText.str(h.body_field)),
						("max_body", h.max_body.to_str()),
					],
				),
			)
	}

	## `op` with its route changed by `f`.
	with_http = |op, f| { ..op, http: f(op.http) }

	name : Op -> Str
	name = |op| op.name

	## The op descriptor as JSON (agent-contract section 1).
	descriptor : Op -> Str
	descriptor = |op| op.descriptor

	## Input JSON -> `{"ok":true,"queries":[...]}` or `{"ok":false,"error":{...}}`.
	load : Op, Str -> Str
	load = |op, input_json| (op.load)(input_json)

	## Input JSON, loaded JSON -> `{"ok":true,"output":...,"effects":[...]}` or an error.
	decide : Op, Str, Str -> Str
	decide = |op, input_json, loaded_json| (op.decide)(input_json, loaded_json)

	## Contract problems across all ops: bad names, unsupported types, idempotency,
	## duplicate names and `next` entries naming unknown ops. Empty when the app is valid.
	check : List(Op) -> List(Str)
	check = |ops| {
		names = ops.map(|op| op.name)
		own = ops.fold([], |acc, op| List.concat(acc, op.problems))
		dupes = names.keep_if(|n| names.keep_if(|m| m == n).len() > 1).map(|n| "${n}: declared more than once")
		unknown = ops.fold(
			[],
			|acc, op| List.concat(acc, op.next_ops.keep_if(|n| !names.contains(n)).map(|n| "${op.name}: next names unknown op ${n}")),
		)
		unbound = ops.keep_if(|op| op.http.method.is_empty() and (op.http.status != 0 or !op.http.location.is_empty() or op.http.key_optional or !op.http.errors.is_empty() or !op.http.body.is_empty() or op.http.max_body != 0)).map(|op| "${op.name}: http_status, http_location, http_key_optional, http_error, http_body and http_max_body need Op.http first")
		operators = ops.keep_if(is_operator)
		operator_problems = operators.keep_if(|op| is_live(op) or !op.http.method.is_empty())
			.map(|op| "${op.name}: an operator op is reached only with `<app> call`; drop Op.http, Op.live_command and Op.live_connect (rule operator-only)")
		hidden_next = ops.fold(
			[],
			|acc, op| List.concat(acc, op.next_ops.keep_if(|n| operators.map(name).contains(n)).map(|n| "${op.name}: next names ${n}, which callers cannot reach (rule operator-only)")),
		)
		live = ops.keep_if(is_live)
		live_problems = live.fold(
			[],
			|acc, op|
				List.concat(
					acc,
					[
						if op.read_only [] else ["${op.name}: a live-channel op only reads; declare effects: [Read] (rule live-op-read-only)"],
						if op.http.method.is_empty() [] else ["${op.name}: a live-channel op is reached only on the live channel; drop Op.http (rule live-op-read-only)"],
					].fold([], List.concat),
				),
		)
		commands = live.map(|op| op.live.command).keep_if(|c| !c.is_empty())
		live_dupes = commands.keep_if(|c| commands.keep_if(|d| d == c).len() > 1).map(|c| "live command ${c}: named by more than one op")
		alone = ops.fold([], |acc, op| List.concat(acc, schedule_problems(op)))
		connects = live.keep_if(|op| op.live.connect)
		connect_dupes = if connects.len() > 1 ["live_connect: more than one op (${Str.join_with(connects.map(|op| op.name), ", ")})"] else []
		[own, dupes, unknown, unbound, operator_problems, hidden_next, live_problems, live_dupes, connect_dupes, alone].fold([], List.concat)
	}
}

## What an op that the server calls (`Op.every`) cannot have.
schedule_problems : Op -> List(Str)
schedule_problems = |op|
	if op.every_ms == 0 {
		[]
	} else {
		[
			if op.operator ["${op.name}: Op.every and Op.operator exclude each other (rule schedule-internal)"] else [],
			if !op.http.method.is_empty() or op.descriptor.contains(",\"auth\":\"") or !op.live.command.is_empty() or op.live.connect ["${op.name}: a scheduled op is called by the server alone; drop Op.http, Op.auth and the live channel (rule schedule-internal)"] else [],
			if op.gated or op.descriptor.contains(",\"job\":true") ["${op.name}: nobody waits for a scheduled op, so it is no job and has no Money or Irreversible effect (rule schedule-internal)"] else [],
			if op.every_ms < 100 ["${op.name}: Op.every takes 100 milliseconds or more (rule schedule-interval)"] else [],
			if !(op.load)("{}").starts_with("{\"ok\":true") ["${op.name}: the server calls a scheduled op with {}; make every input field optional (rule schedule-input)"] else [],
		].fold([], List.concat)
	}

no_http = { method: "", path: "", status: 0, location: "", key_optional: Bool.False, errors: [], body: "", body_field: "", max_body: 0 }

bool_json : Bool -> Str
bool_json = |b| if b "true" else "false"


method_name : [Get, Post, Put, Patch, Delete] -> Str
method_name = |method|
	match method {
		Get => "GET"
		Post => "POST"
		Put => "PUT"
		Patch => "PATCH"
		Delete => "DELETE"
	}

## `customer_not_found` -> `Customer not found`.
title_of : Str -> Str
title_of = |code| {
	bytes = Str.to_utf8(code).map(|b| if b == '_' ' ' else b)
	first = bytes.first() ?? 0
	capital = if first >= 'a' and first <= 'z' first - 32 else first
	Str.from_utf8(bytes.drop_first(1).prepend(capital)) ?? code
}

expect title_of("customer_not_found") == "Customer not found"

## Ties `load`'s input to `decide`'s, and the element types of `errors` and `next` to
## `decide`'s error type, so the compiler rejects an error tag `decide` cannot return.
## Only the types matter.
same_types : (input -> List(Check)), (input -> List(Query)), (input, _loaded -> Try(_decision, err)), List(err), List({ error : err, op : Str, why : Str }) -> {}
same_types = |_, _, _, _, _| {}

valid_name : Str -> Bool
valid_name = |name| {
	parts = Str.split_on(name, ".")
	parts.len() >= 2 and parts.all(|p| !p.is_empty() and p.to_utf8().all(|b| (b >= 'a' and b <= 'z') or b == '_'))
}

schema_problem : Str, Str, Try(Str, Codec.Err) -> List(Str)
schema_problem = |name, which, schema|
	match schema {
		Ok(_) => []
		Err(err) => ["${name}: ${which} type has no JSON Schema (${describe_error(err)}); use records, lists, Str, Bool and numbers"]
	}

describe_error : Codec.Err -> Str
describe_error = |err|
	match err {
		Invalid({ path, message }) => if path.is_empty() message else "${path}: ${message}"
		Unsupported(why) => why
	}

## agent-contract section 4: 400 invalid_input, `path` = JSON Pointer of the first bad field.
invalid : Codec.Err -> Str
invalid = |err| {
	{ path, title } = match err {
		Invalid(invalid_value) => { path: invalid_value.path, title: invalid_value.message }
		Unsupported(why) => { path: "", title: why }
	}
	JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("invalid_input")), ("title", JsonText.str(title)), ("path", JsonText.str(path))]))])
}

internal : Str -> Str
internal = |message| JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("internal")), ("title", JsonText.str(message))]))])

# Tests

TestIn : { id : Str }

test_decide : TestIn, {} -> Try({ output : { id : Str }, effects : List(Effect) }, [Gone])
test_decide = |input, {}| Ok({ output: { id: input.id }, effects: [] })

test_sweep : {}, {} -> Try({ output : {}, effects : List(Effect) }, [Gone])
test_sweep = |_, _| Ok({ output: {}, effects: [] })

test_op = |name, effects, idempotency, next|
	Op.define({ name, doc: "Test op.", effects, idempotency, checks: |_| [], load: |_| [], decide: test_decide, errors: [Gone], next })

expect Op.check([test_op("thing.get", [Read], None, [])]) == []

expect Op.check([test_op("Thing", [Read], None, [])]) == ["Thing: name must be dotted lowercase, e.g. invoice.create"]

expect Op.descriptor(Op.job(test_op("thing.sum", [Read], None, []))).ends_with(",\"idempotency\":\"none\",\"job\":true}")
expect Op.name(Op.job(test_op("thing.sum", [Read], None, []))) == "thing.sum"
expect Op.descriptor(Op.cost(test_op("thing.sum", [Read], None, []), 10)).ends_with(",\"idempotency\":\"none\",\"cost\":10}")
expect Op.is_no_auto_approve(Op.no_auto_approve(test_op("thing.drop", [Write, Irreversible], KeyRequired, [])))
expect !Op.is_no_auto_approve(test_op("thing.drop", [Write, Irreversible], KeyRequired, []))
expect Op.check([Op.no_auto_approve(test_op("thing.drop", [Write, Irreversible], KeyRequired, []))]) == []
expect Op.check([Op.no_auto_approve(test_op("thing.put", [Write], KeyRequired, []))]) == ["thing.put: no_auto_approve needs a Money or Irreversible effect"]
expect Op.check([Op.operator(test_op("thing.load", [Write], KeyRequired, []))]) == []
expect Op.check([Op.http(Op.operator(test_op("thing.load", [Write], KeyRequired, [])), Post, "/things")]) == ["thing.load: an operator op is reached only with `<app> call`; drop Op.http, Op.live_command and Op.live_connect (rule operator-only)"]
expect Op.check([Op.operator(test_op("thing.load", [Read], None, [])), test_op("thing.get", [Read], None, [{ error: Gone, op: "thing.load", why: "load it" }])]) == ["thing.get: next names thing.load, which callers cannot reach (rule operator-only)"]
expect Op.check([test_op("thing.put", [Write], None, [])]) == ["thing.put: an op with a non-read effect needs idempotency: KeyRequired"]

expect Op.check([test_op("thing.get", [Read], KeyRequired, [])]) == ["thing.get: a read-only op takes idempotency: None"]

expect Op.check([test_op("thing.get", [Read], None, []), test_op("thing.get", [Read], None, [])]) == ["thing.get: declared more than once", "thing.get: declared more than once"]

expect Op.check([test_op("thing.get", [Read], None, [{ error: Gone, op: "thing.find", why: "look it up" }])]) == ["thing.get: next names unknown op thing.find"]

expect Op.decide(test_op("thing.get", [Read], None, []), "{\"id\":\"a\"}", "{}") == "{\"ok\":true,\"output\":{\"id\":\"a\"},\"effects\":[]}"

expect Op.decide(test_op("thing.get", [Read], None, []), "{\"id\":\"a\",\"x\":1}", "{}") == "{\"ok\":false,\"error\":{\"code\":\"invalid_input\",\"title\":\"unknown field x\",\"path\":\"/x\"}}"

expect {
	op = Op.define({ name: "thing.get", doc: "Test op.", effects: [Read], idempotency: None, checks: |input| [Check.length("/id", input.id, 1, 3)], load: |_| [], decide: test_decide, errors: [Gone], next: [] })
	Op.load(op, "{\"id\":\"abcd\"}") == "{\"ok\":false,\"error\":{\"code\":\"invalid_input\",\"title\":\"must be 1 to 3 characters, got 4\",\"path\":\"/id\"}}"
}

expect Op.http_json(test_op("thing.get", [Read], None, [])) == Err(None)

expect
	Op.http_json(Op.http(test_op("thing.get", [Read], None, []), Get, "/things/{id}"))
	== Ok("{\"op\":\"thing.get\",\"method\":\"GET\",\"path\":\"/things/{id}\",\"status\":0,\"location\":\"\",\"key\":\"required\",\"errors\":[],\"body\":\"members\",\"body_field\":\"\",\"max_body\":0}")

expect {
	routed = Op.http(test_op("thing.make", [Write], KeyRequired, []), Post, "/things")
	op = Op.http_error(Op.http_key_optional(Op.http_location(Op.http_status(routed, 201), "/things/{id}")), Gone, 410)
	Op.http_json(op) == Ok("{\"op\":\"thing.make\",\"method\":\"POST\",\"path\":\"/things\",\"status\":201,\"location\":\"/things/{id}\",\"key\":\"optional\",\"errors\":[{\"code\":\"gone\",\"status\":410}],\"body\":\"members\",\"body_field\":\"\",\"max_body\":0}")
}

expect Op.check([Op.http_status(test_op("thing.make", [Write], KeyRequired, []), 201)]) == ["thing.make: http_status, http_location, http_key_optional, http_error, http_body and http_max_body need Op.http first"]

expect Op.descriptor(Op.http(test_op("thing.get", [Read], None, []), Get, "/things/{id}")) == Op.descriptor(test_op("thing.get", [Read], None, []))

expect Op.descriptor(Op.auth(test_op("thing.get", [Read], None, []), Required)).ends_with(",\"auth\":\"required\"}")
expect Op.context_json(test_op("thing.get", [Read], None, [])) == Err(None)
expect Op.context_json(Op.presence(Op.request_context(test_op("thing.get", [Read], None, [])))) == Ok("{\"op\":\"thing.get\",\"request\":true,\"presence\":true}")
expect {
	op = Op.http_max_body(Op.http_body(Op.http(test_op("thing.put", [Write], KeyRequired, []), Put, "/things/{id}/photo"), Raw("photo")), 1000)
	Op.http_json(op) == Ok("{\"op\":\"thing.put\",\"method\":\"PUT\",\"path\":\"/things/{id}/photo\",\"status\":0,\"location\":\"\",\"key\":\"required\",\"errors\":[],\"body\":\"raw\",\"body_field\":\"photo\",\"max_body\":1000}")
}
expect Op.live_json(Op.live_command(test_op("quotes.subscribe", [Read], None, []), "subscribe")) == Ok("{\"op\":\"quotes.subscribe\",\"command\":\"subscribe\",\"connect\":false}")
expect Op.live_json(test_op("thing.get", [Read], None, [])) == Err(None)
expect Op.check([Op.live_connect(test_op("quotes.hello", [Read], None, []))]) == []
expect Op.check([Op.live_command(test_op("thing.make", [Write], KeyRequired, []), "make")]) == ["thing.make: a live-channel op only reads; declare effects: [Read] (rule live-op-read-only)"]
expect Op.check([Op.live_connect(test_op("a.b", [Read], None, [])), Op.live_connect(test_op("a.c", [Read], None, []))]) == ["live_connect: more than one op (a.b, a.c)"]
expect Op.check([Op.live_command(test_op("a.b", [Read], None, []), "x"), Op.live_command(test_op("a.c", [Read], None, []), "x")]) == ["live command x: named by more than one op", "live command x: named by more than one op"]
expect Op.trace_json(Op.trace(test_op("quote.get", [Read], None, []), Errors)) == Ok("{\"op\":\"quote.get\",\"mode\":\"errors\"}")
expect Op.trace_json(test_op("quote.get", [Read], None, [])) == Err(None)
expect Op.calls_json(test_op("thing.get", [Read], None, [])) == Err(None)
expect {
	tick = Op.define({ name: "thing.sweep", doc: "Test op.", effects: [Write], idempotency: KeyRequired, checks: |_| [], load: |_| [], decide: test_sweep, errors: [Gone], next: [] })
	ok = Op.every(tick, 1000)
	Op.check([ok]) == []
	and Op.every_json(ok) == Ok("{\"op\":\"thing.sweep\",\"every_ms\":1000}")
	and Op.every_json(tick) == Err(None)
	and Op.check([Op.every(tick, 99)]) == ["thing.sweep: Op.every takes 100 milliseconds or more (rule schedule-interval)"]
	and Op.check([Op.every(Op.http(tick, Post, "/sweep"), 100)]) == ["thing.sweep: a scheduled op is called by the server alone; drop Op.http, Op.auth and the live channel (rule schedule-internal)"]
	and Op.check([Op.every(Op.job(tick), 100)]) == ["thing.sweep: nobody waits for a scheduled op, so it is no job and has no Money or Irreversible effect (rule schedule-internal)"]
	and Op.check([Op.every(Op.operator(tick), 100)]) == ["thing.sweep: Op.every and Op.operator exclude each other (rule schedule-internal)"]
}
expect Op.check([Op.every(test_op("thing.get", [Read], None, []), 1000)]) == ["thing.get: the server calls a scheduled op with {}; make every input field optional (rule schedule-input)"]
expect Op.check([Op.calls(test_op("thing.get", [Read], None, []), [Service.http("a.b", Get, "https://a.example/", {})])]) == ["thing.get: Op.calls needs an External or Money effect (rule service-effects)"]
expect {
	op = Op.calls(test_op("thing.make", [External], KeyRequired, []), [Service.http("a.b", Get, "https://a.example/", {})])
	Op.check([op]) == [] and (Op.calls_json(op) ?? "").starts_with("{\"op\":\"thing.make\",\"services\":[{\"name\":\"a.b\",")
}
expect Op.indexes_json(Op.index(test_op("thing.list", [Read], None, []), "thing", ["state", "due"])) == ["{\"table\":\"thing\",\"fields\":[\"state\",\"due\"]}"]
expect Op.check([Op.index(test_op("thing.list", [Read], None, []), "thing", [])]) == ["thing.list: Op.index needs a table and at least one field (rule index-fields)"]
