import JsonText

## A change described as data. `decide` returns effects; the host applies them in one
## transaction, and only if each effect's class is in the op's declared `effects`.
## Row fields are stored as JSON object text, encoded from a record. Load, decide and
## apply run in one serialised transaction, so a decision never acts on stale rows; a
## plan whose rows changed before its commit is refused with `plan_stale`.
Effect := [
	Insert({ table : Str, id : Str, fields : Str }),
	Update({ table : Str, id : Str, fields : Str }),
	Delete({ table : Str, id : Str }),
	External({ service : Str, request : Str }),
	Money({ amount_cents : U64, currency : Str, to : Str }),
	Notify({ to : Str, message : Str }),
	Credential({ subject : Str }),
	Revoke({ subject : Str }),
	Put({ table : Str, id : Str, fields : Str }),
	Remove({ table : Str, id : Str }),
	Publish({ topic : Str, key : Str, message : Str }),
	Send({ source : Str, message : Str }),
	Subscribe({ topic : Str }),
	Unsubscribe({ topic : Str }),
	Reply({ message : Str }),
].{
	## Insert a row. `row` is any record; it is stored as its JSON encoding.
	insert = |table, id, row| Insert({ table, id, fields: Json.to_str(row) })

	## Set the given fields of an existing row; its other fields stay. `fields` is any record.
	update = |table, id, fields| Update({ table, id, fields: Json.to_str(fields) })

	## Delete an existing row.
	delete : Str, Str -> Effect
	delete = |table, id| Delete({ table, id })

	## Call an external service. `request` is any value; it is sent as its JSON encoding.
	external = |service, request| External({ service, request: Json.to_str(request) })

	## Move money. Always needs a human approval.
	money : U64, Str, Str -> Effect
	money = |amount_cents, currency, to| Money({ amount_cents, currency, to })

	## Send `message` (any record) on the live channel (`GALDR_LIVE_PATH`) to the
	## connections of subject `to`, once the call commits. Nothing is sent in plan
	## mode or on replay. A `Write` effect.
	notify = |to, message| Notify({ to, message: Json.to_str(message) })

	## Send `message` to every live connection, once the call commits.
	notify_all = |message| Notify({ to: "", message: Json.to_str(message) })

	## Issue a bearer credential for `subject` (an app's user id). Two-phase like
	## `external`: `decide` runs again with the token in
	## `loaded.external.credential_issue` (a `Str`; "planned" in plan mode), and
	## returns the same effect. The host keeps only its hash; traces show
	## `<credential>`. Callers send it as `Authorization: Bearer <token>`, and ops
	## declared with `Op.auth` read the subject as `loaded.caller`. A `Write` effect.
	issue_credential : Str -> Effect
	issue_credential = |subject| Credential({ subject: subject })

	## Revoke every credential issued for `subject`. A `Write` effect.
	revoke_credentials : Str -> Effect
	revoke_credentials = |subject| Revoke({ subject: subject })

	## Insert or replace a row, from a source (`Source.define`): no idempotency row,
	## no trace; a memory table's row if the source declares the table `memory`.
	put = |table, id, row| Put({ table, id, fields: Json.to_str(row) })

	## Delete a row if it exists, from a source.
	remove : Str, Str -> Effect
	remove = |table, id| Remove({ table, id })

	## Send `message` (any record) to the live connections subscribed to `topic`, once
	## the call or event commits (all connections when `topic` is ""). `key` is what
	## `GALDR_LIVE_THROTTLE_MS` merges on (a ticker): per connection and key, the
	## newest message in a window wins. A `Write` effect in an op.
	publish = |topic, key, message| Publish({ topic, key, message: Json.to_str(message) })

	## Hand `message` (any record) to source `source`'s adapter, once the event
	## commits: a command to the outside system (subscribe to market data, publish
	## to an MQTT topic). From sources only.
	send = |source, message| Send({ source, message: Json.to_str(message) })

	## Subscribe the connection a live-channel command runs for (`Op.live_command`,
	## `Op.live_connect`) to `topic`: it then gets what `publish` sends there. Only in
	## live-channel ops (rule live-effects); applied at once.
	subscribe : Str -> Effect
	subscribe = |topic| Subscribe({ topic: topic })

	## Unsubscribe the command's connection from `topic`. Live-channel ops only.
	unsubscribe : Str -> Effect
	unsubscribe = |topic| Unsubscribe({ topic: topic })

	## Send `message` (any record) to the command's connection alone, at once (an
	## answer: the list of its topics, an error). Live-channel ops only.
	reply = |message| Reply({ message: Json.to_str(message) })

	## The kind of effect, as the host names it.
	kind : Effect -> Str
	kind = |effect|
		match effect {
			Insert(_) => "insert"
			Update(_) => "update"
			Delete(_) => "delete"
			External(_) => "external"
			Money(_) => "money"
			Notify(_) => "notify"
			Credential(_) => "credential"
			Revoke(_) => "revoke"
			Put(_) => "put"
			Remove(_) => "remove"
			Publish(_) => "publish"
			Send(_) => "send"
			Subscribe(_) => "subscribe"
			Unsubscribe(_) => "unsubscribe"
			Reply(_) => "reply"
		}

	## Whether a source may return the effect (rule source-effects).
	for_source : Effect -> Bool
	for_source = |effect|
		match effect {
			Put(_) => Bool.True
			Remove(_) => Bool.True
			Publish(_) => Bool.True
			Send(_) => Bool.True
			Notify(_) => Bool.True
			_ => Bool.False
		}

	## The effect class an op must declare to return this effect. `Feed` effects
	## (`put`, `remove`, `send`) are for sources; no op can declare them.
	## `Live` effects (`subscribe`, `unsubscribe`, `reply`) need no declared class: they
	## are for live-channel ops, which only read.
	class : Effect -> [Write, External, Money, Feed, Live]
	class = |effect|
		match effect {
			Insert(_) => Write
			Update(_) => Write
			Delete(_) => Write
			External(_) => External
			Money(_) => Money
			Notify(_) => Write
			Credential(_) => Write
			Revoke(_) => Write
			Put(_) => Feed
			Remove(_) => Feed
			Publish(_) => Write
			Send(_) => Feed
			Subscribe(_) => Live
			Unsubscribe(_) => Live
			Reply(_) => Live
		}

	## The effect as the host reads it.
	to_json : Effect -> Str
	to_json = |effect|
		match effect {
			Insert({ table, id, fields }) =>
				JsonText.object([("kind", JsonText.str("insert")), ("table", JsonText.str(table)), ("id", JsonText.str(id)), ("fields", fields)])
			Update({ table, id, fields }) =>
				JsonText.object([("kind", JsonText.str("update")), ("table", JsonText.str(table)), ("id", JsonText.str(id)), ("fields", fields)])
			Delete({ table, id }) =>
				JsonText.object([("kind", JsonText.str("delete")), ("table", JsonText.str(table)), ("id", JsonText.str(id))])
			External({ service, request }) =>
				JsonText.object([("kind", JsonText.str("external")), ("service", JsonText.str(service)), ("request", request)])
			Money({ amount_cents, currency, to }) =>
				JsonText.object([("kind", JsonText.str("money")), ("amount_cents", amount_cents.to_str()), ("currency", JsonText.str(currency)), ("to", JsonText.str(to))])
			Notify({ to, message }) =>
				JsonText.object([("kind", JsonText.str("notify")), ("to", JsonText.str(to)), ("message", message)])
			Credential({ subject }) =>
				JsonText.object([("kind", JsonText.str("credential")), ("subject", JsonText.str(subject))])
			Revoke({ subject }) =>
				JsonText.object([("kind", JsonText.str("revoke")), ("subject", JsonText.str(subject))])
			Put({ table, id, fields }) =>
				JsonText.object([("kind", JsonText.str("put")), ("table", JsonText.str(table)), ("id", JsonText.str(id)), ("fields", fields)])
			Remove({ table, id }) =>
				JsonText.object([("kind", JsonText.str("remove")), ("table", JsonText.str(table)), ("id", JsonText.str(id))])
			Publish({ topic, key, message }) =>
				JsonText.object([("kind", JsonText.str("publish")), ("topic", JsonText.str(topic)), ("key", JsonText.str(key)), ("message", message)])
			Send({ source, message }) =>
				JsonText.object([("kind", JsonText.str("send")), ("source", JsonText.str(source)), ("message", message)])
			Subscribe({ topic: topic }) =>
				JsonText.object([("kind", JsonText.str("subscribe")), ("topic", JsonText.str(topic))])
			Unsubscribe({ topic: topic }) =>
				JsonText.object([("kind", JsonText.str("unsubscribe")), ("topic", JsonText.str(topic))])
			Reply({ message }) =>
				JsonText.object([("kind", JsonText.str("reply")), ("message", message)])
		}
}

expect Effect.to_json(Effect.insert("invoice", "inv_1", { total_cents: 5.U64 })) == "{\"kind\":\"insert\",\"table\":\"invoice\",\"id\":\"inv_1\",\"fields\":{\"total_cents\":5}}"
expect Effect.to_json(Effect.delete("invoice", "inv_1")) == "{\"kind\":\"delete\",\"table\":\"invoice\",\"id\":\"inv_1\"}"
expect Effect.to_json(Effect.update("invoice", "inv_1", { status: "issued" })) == "{\"kind\":\"update\",\"table\":\"invoice\",\"id\":\"inv_1\",\"fields\":{\"status\":\"issued\"}}"
expect Effect.class(Effect.money(100, "EUR", "acct_1")) == Money
expect Effect.class(Effect.insert("t", "i", { a: 1.U64 })) == Write
expect Effect.to_json(Effect.notify("gd-a", { type: "inbox" })) == "{\"kind\":\"notify\",\"to\":\"gd-a\",\"message\":{\"type\":\"inbox\"}}"
expect Effect.to_json(Effect.notify_all({ type: "market" })) == "{\"kind\":\"notify\",\"to\":\"\",\"message\":{\"type\":\"market\"}}"
expect Effect.to_json(Effect.issue_credential("gd-a")) == "{\"kind\":\"credential\",\"subject\":\"gd-a\"}"
expect Effect.class(Effect.revoke_credentials("gd-a")) == Write
expect Effect.to_json(Effect.remove("quote", "A")) == "{\"kind\":\"remove\",\"table\":\"quote\",\"id\":\"A\"}"
expect Effect.to_json(Effect.send("sink", { topic: "q/A" })) == "{\"kind\":\"send\",\"source\":\"sink\",\"message\":{\"topic\":\"q/A\"}}"
expect Effect.class(Effect.put("quote", "A", { a: 1.U64 })) == Feed
expect Effect.for_source(Effect.publish("", "", { type: "status" }))
expect !Effect.for_source(Effect.insert("t", "i", { a: 1.U64 }))
expect Effect.to_json(Effect.subscribe("quote:AAPL")) == "{\"kind\":\"subscribe\",\"topic\":\"quote:AAPL\"}"
expect Effect.to_json(Effect.reply({ type: "topics" })) == "{\"kind\":\"reply\",\"message\":{\"type\":\"topics\"}}"
expect Effect.class(Effect.unsubscribe("q")) == Live
