app [ops, sources, migrations] { pf: platform "../../platform/main.roc" }

## A small app for accounts, kept apart from the contract's reference app: members join
## and get a bearer credential, read themselves through it, hear the server on the live
## channel, post a photograph as a raw body, and leave. The features an ordinary app
## backend needs beyond the agent contract (docs/rest-bindings.md section 9).

import pf.Op
import pf.Source
import pf.Migration
import pf.Query
import pf.Effect
import pf.Check

Member : { id : Str, name : Str, joined : Str }

Request : { client_ip : Str, headers : List({ name : Str, value : Str }) }

ops : List(Op)
ops = [
	Op.http_error(Op.http_key_optional(Op.http(Op.define(
		{
			name: "member.join",
			doc: "Join as `id` with a display name; answers the bearer token to send as `Authorization: Bearer <token>`. Every live connection hears a `joined` message with the id.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |input| [Check.length("/id", input.id, 1, 64), Check.length("/name", input.name, 1, 40)],
			load: |input| [Query.by_id("member", input.id)],
			decide: join,
			errors: [IdTaken],
			next: [],
		},
	), Post, "/v1/members")), IdTaken, 409),
	Op.http_error(Op.http(Op.request_context(Op.auth(Op.define(
		{
			name: "member.me",
			doc: "The signed-in member, with the address and country the server sees the call from.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.mine("member")],
			decide: me,
			errors: [NotAMember],
			next: [],
		},
	), Required)), Get, "/v1/me"), NotAMember, 404),
	Op.http_key_optional(Op.http(Op.auth(Op.define(
		{
			name: "member.ping",
			doc: "Send the signed-in member a `pong` on the live channel.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [],
			decide: ping,
			errors: [],
			next: [],
		},
	), Required), Post, "/v1/ping")),
	Op.http_error(Op.http_key_optional(Op.http_max_body(Op.http_body(Op.http(Op.auth(Op.define(
		{
			name: "member.photo",
			doc: "Keep the signed-in member's photograph: the raw body (at most 64 KiB), stored base64.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |input| [Check.length("/photo", input.photo, 1, 90000)],
			load: |_| [Query.mine("member")],
			decide: photo,
			errors: [NotAMember],
			next: [],
		},
	), Required), Put, "/v1/me/photo"), Raw("photo")), 65536)), NotAMember, 404),
	Op.http_error(Op.http_key_optional(Op.http(Op.auth(Op.define(
		{
			name: "member.leave",
			doc: "Leave: the member is deleted and every credential of theirs stops working.",
			effects: [Write],
			idempotency: KeyRequired,
			checks: |_| [],
			load: |_| [Query.mine("member")],
			decide: leave,
			errors: [NotAMember],
			next: [],
		},
	), Required), Delete, "/v1/me")), NotAMember, 404),
]

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

JoinLoaded : { member : Try(Member, [NotFound]), now : Str, external ?: { credential_issue : Str } }

## Two-phase: the first decision asks for a credential, the host issues it and decides
## again with the token in `loaded.external.credential_issue`.
join : { id : Str, name : Str }, JoinLoaded -> Decision({ id : Str, token : Str }, [IdTaken])
join = |input, loaded|
	match loaded.member {
		Ok(_) => Err(IdTaken)
		Err(_) => {
			row : Member
			row = { id: input.id, name: input.name, joined: loaded.now }
			token = match loaded.?external {
				Ok(responses) => responses.credential_issue
				Err(_) => ""
			}
			Ok(
				{
					output: { id: input.id, token },
					effects: [Effect.insert("member", input.id, row), Effect.issue_credential(input.id), Effect.notify_all({ type: "joined", id: input.id })],
				},
			)
		}
	}

me : {}, { member : Try(Member, [NotFound]), caller : Str, request : Request } -> Decision({ id : Str, name : Str, ip : Str, country : Str }, [NotAMember])
me = |_, loaded| {
	m = loaded.member.map_err(|_| NotAMember)?
	country = match loaded.request.headers.find_first(|h| h.name == "cf-ipcountry") {
		Ok(h) => h.value
		Err(_) => ""
	}
	Ok({ output: { id: m.id, name: m.name, ip: loaded.request.client_ip, country }, effects: [] })
}

ping : {}, { caller : Str } -> Decision({ sent : Bool }, Op.NoErrors)
ping = |_, loaded| Ok({ output: { sent: Bool.True }, effects: [Effect.notify(loaded.caller, { type: "pong" })] })

photo : { photo : Str }, { member : Try(Member, [NotFound]) } -> Decision({ bytes : U64 }, [NotAMember])
photo = |input, loaded| {
	m = loaded.member.map_err(|_| NotAMember)?
	Ok({ output: { bytes: input.photo.count_utf8_bytes() // 4 * 3 }, effects: [Effect.update("member", m.id, { photo: input.photo })] })
}

leave : {}, { member : Try(Member, [NotFound]) } -> Decision({}, [NotAMember])
leave = |_, loaded| {
	m = loaded.member.map_err(|_| NotAMember)?
	Ok({ output: {}, effects: [Effect.delete("member", m.id), Effect.revoke_credentials(m.id)] })
}

# Tests

op_named : Str -> Op
op_named = |name|
	match ops.find_first(|op| Op.name(op) == name) {
		Ok(op) => op
		Err(_) => crash "no op ${name}"
	}

expect Op.check(ops) == []
expect {
	loaded = "{\"member\":{\"Err\":\"NotFound\"},\"idempotency_key\":\"k\",\"now\":\"t\",\"caller\":\"\",\"request\":{}}"
	first = Op.decide(op_named("member.join"), "{\"id\":\"ana\",\"name\":\"Ana\"}", loaded)
	first.contains("\"token\":\"\"") and first.contains("{\"kind\":\"credential\",\"subject\":\"ana\"}")
}
expect {
	loaded = "{\"member\":{\"Err\":\"NotFound\"},\"idempotency_key\":\"k\",\"now\":\"t\",\"external\":{\"credential_issue\":\"abc\"}}"
	Op.decide(op_named("member.join"), "{\"id\":\"ana\",\"name\":\"Ana\"}", loaded).contains("\"token\":\"abc\"")
}
expect Op.descriptor(op_named("member.me")).contains("\"auth\":\"required\"")

sources : List(Source)
sources = []

migrations : List(Migration)
migrations = []
