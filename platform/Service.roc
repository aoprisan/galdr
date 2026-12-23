import JsonText

## An outside HTTP service an app's ops may call (docs/services.md). Declare it once,
## list it on the ops that use it with `Op.calls`, and call it with `Effect.external`
## or `Effect.money_through`:
##
## ```roc
## mail = Service.bearer(Service.http("mail.send", Post, "https://mail.example/v1/send", { id: "planned" }), "MAIL_TOKEN")
## ```
##
## The host makes the call, never Roc: there are no hosted effects. `decide` names the
## call and is run again with the answer in `loaded.external.mail_send`, a
## `Try(body, { status : U16, body : Str })`: `Ok` with the JSON body of a 2xx, `Err`
## when the service refused (any other status, e.g. a declined card). No answer, a
## timeout, or a 408, 425, 429 or 5xx never reaches `decide`: the call fails with a
## retryable 500 and nothing is applied (`Service.answer_failures` changes that).
Service := {
	name : Str,
	method : Str,
	url : Str,
	planned : Str,
	headers : List(Str),
	encoding : Str,
	answers_failures : Bool,
	key_header : Str,
	timeout_ms : U64,
	renames : List({ field : Str, json_name : Str }),
}.{
	## A JSON over HTTP service.
	##
	## - `name`: dotted lowercase; `mail.send` is read as `loaded.external.mail_send`.
	## - `url`: absolute. Each `{field}` in it is filled from that top-level member of
	##   the request, percent-encoded. The request's other members are the JSON body
	##   (POST, PUT, PATCH) or the query string (GET, DELETE).
	##   `GALDR_SERVICE_MAIL_SEND_URL` overrides it, for staging and tests.
	## - `planned`: the body a plan (and `<app> sim`) gets instead of calling: any
	##   record shaped like a real answer.
	http = |service_name, method, url, planned| {
		name: service_name,
		method: match method {
			Get => "GET"
			Post => "POST"
			Put => "PUT"
			Patch => "PATCH"
			Delete => "DELETE"
		},
		url,
		planned: Json.to_str(planned),
		headers: [],
		encoding: "json",
		answers_failures: Bool.False,
		key_header: "Idempotency-Key",
		timeout_ms: 10000,
		renames: [],
	}

	## Send `Authorization: Bearer <secret>`. `variable` names the environment variable
	## that holds the secret: the host reads it when it starts and refuses to serve
	## without it. Secrets never reach Roc, traces or logs.
	bearer : Service, Str -> Service
	bearer = |s, variable| with_header(s, "Authorization", "bearer", variable, "")

	## Send HTTP Basic credentials; both arguments name environment variables.
	basic : Service, Str, Str -> Service
	basic = |s, user_variable, password_variable| with_header(s, "Authorization", "basic", user_variable, password_variable)

	## Send header `header_name` with the secret in environment variable `variable`.
	secret_header : Service, Str, Str -> Service
	secret_header = |s, header_name, variable| with_header(s, header_name, "env", variable, "")

	## Send a fixed header, e.g. an API version. Not for secrets.
	header : Service, Str, Str -> Service
	header = |s, header_name, value| with_header(s, header_name, "text", value, "")

	## Send the body as `application/x-www-form-urlencoded` instead of JSON. The
	## request's members must be strings, numbers or booleans.
	form : Service -> Service
	form = |s| { ..s, encoding: "form" }

	## Send the body as `multipart/form-data`, for a service that takes files. A member
	## that is a record `{ file_name : Str, content_type : Str, base64 : Str }` is a file
	## part with those bytes; every other one must be a string, a number or a boolean.
	multipart : Service -> Service
	multipart = |s| { ..s, encoding: "multipart" }

	## Send a secret in the URL's query, for a service that takes its key there:
	## `Service.secret_query(s, "api-key", "PLANTS_KEY")` adds `api-key=<secret>`, with
	## the secret read from environment variable `PLANTS_KEY`. Prefer a header where the
	## service takes one: URLs end up in the logs of whatever is on the way.
	secret_query : Service, Str, Str -> Service
	secret_query = |s, parameter, variable| with_header(s, parameter, "query", variable, "")

	## Give `decide` the service's failures as an `Err` too, instead of failing the call:
	## 408, 425, 429 and 5xx with their status, and status 0 (`body` says why) when there
	## was no answer. The op then decides what a failure means, and nobody retries for it.
	## For lookups; not for a service that acts, which may have acted before it failed.
	answer_failures : Service -> Service
	answer_failures = |s| { ..s, answers_failures: Bool.True }

	## The country an address is in, looked up by the host itself in the ranges that
	## `GALDR_GEOIP` names (docs/services.md). List it with `Op.calls` and call it with
	## `Effect.external("geoip.country", { ip })`; `loaded.external.geoip_country` is
	## `Ok({ country : Str })`: two capital letters, or "" when the address is in no range
	## or there is no file.
	geoip : Service
	geoip = {
		name: "geoip.country",
		method: "GET",
		url: "galdr:geoip",
		planned: "{\"country\":\"\"}",
		headers: [],
		encoding: "json",
		answers_failures: Bool.False,
		key_header: "Idempotency-Key",
		timeout_ms: 10000,
		renames: [],
	}

	## The header that carries the call's idempotency key, `Idempotency-Key` by default.
	## The key is the same for every retry of a call, so a service that honours it acts
	## once. One that does not may act twice when a call is retried.
	key_header : Service, Str -> Service
	key_header = |s, header_name| { ..s, key_header: header_name }

	## How long the call may take, 10000 ms by default, 60000 at most.
	timeout_ms : Service, U64 -> Service
	timeout_ms = |s, ms| { ..s, timeout_ms: ms }

	## Call a field something else on the wire than in Roc, whose field names are
	## lowercase letters, digits and `_`: `Service.rename(s, "message_id", "MessageID")`.
	## It holds for every member of that name, at any depth, in the request (`message_id`
	## is sent as `MessageID`) and in a 2xx answer (`MessageID` is read as `message_id`).
	## `planned`, `{field}` in the URL, plans and traces use the Roc name.
	rename : Service, Str, Str -> Service
	rename = |s, field, json_name| { ..s, renames: s.renames.append({ field, json_name }) }

	name : Service -> Str
	name = |s| s.name

	## The service as the host reads it.
	to_json : Service -> Str
	to_json = |s|
		JsonText.object([
			("name", JsonText.str(s.name)),
			("method", JsonText.str(s.method)),
			("url", JsonText.str(s.url)),
			("planned", s.planned),
			("headers", JsonText.array(s.headers)),
			("encoding", JsonText.str(s.encoding)),
			("answers_failures", if (s.answers_failures) "true" else "false"),
			("key_header", JsonText.str(s.key_header)),
			("timeout_ms", s.timeout_ms.to_str()),
			("renames", JsonText.array(s.renames.map(JsonText.rename))),
		])
}

with_header : Service, Str, Str, Str, Str -> Service
with_header = |s, header_name, kind, value, password|
	{
		..s,
		headers: s.headers.append(
			JsonText.object(
				[
					("name", JsonText.str(header_name)),
					("kind", JsonText.str(kind)),
					("value", JsonText.str(value)),
					("password", JsonText.str(password)),
				],
			),
		),
	}

# Tests

expect Service.to_json(Service.rename(test_mail, "message_id", "MessageID")).ends_with("\"renames\":[{\"roc\":\"message_id\",\"json\":\"MessageID\"}]}")

test_mail = Service.http("mail.send", Post, "https://mail.example/send", { id: "planned" })

expect Service.to_json(test_mail) == "{\"name\":\"mail.send\",\"method\":\"POST\",\"url\":\"https://mail.example/send\",\"planned\":{\"id\":\"planned\"},\"headers\":[],\"encoding\":\"json\",\"answers_failures\":false,\"key_header\":\"Idempotency-Key\",\"timeout_ms\":10000,\"renames\":[]}"
expect Service.to_json(Service.bearer(test_mail, "MAIL_TOKEN")).contains("\"headers\":[{\"name\":\"Authorization\",\"kind\":\"bearer\",\"value\":\"MAIL_TOKEN\",\"password\":\"\"}]")
expect Service.to_json(Service.basic(test_mail, "USER", "PASS")).contains("\"kind\":\"basic\",\"value\":\"USER\",\"password\":\"PASS\"")
expect Service.to_json(Service.form(Service.timeout_ms(test_mail, 500))).contains("\"encoding\":\"form\",\"answers_failures\":false,\"key_header\":\"Idempotency-Key\",\"timeout_ms\":500")
expect Service.to_json(Service.secret_query(test_mail, "api-key", "KEY")).contains("\"headers\":[{\"name\":\"api-key\",\"kind\":\"query\",\"value\":\"KEY\",\"password\":\"\"}]")
expect Service.to_json(Service.answer_failures(Service.multipart(test_mail))).contains("\"encoding\":\"multipart\",\"answers_failures\":true")
expect Service.to_json(Service.geoip).starts_with("{\"name\":\"geoip.country\",\"method\":\"GET\",\"url\":\"galdr:geoip\",\"planned\":{\"country\":\"\"}")
