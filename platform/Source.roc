import JsonText
import Codec
import Query
import Effect

## A live outside source: the host's adapter owns the connection, Roc decides what
## each event means (docs/feeds.md). No hosted effects: an event arrives as JSON, the
## source's `load` names the rows it needs, and `on_event` returns effects for the host
## to apply in one transaction.
##
## Events, as the source's event type reads them (any record; unknown fields are
## skipped, so read only what you need):
##
## - `{"event":"connected"}` and `{"event":"disconnected"}` from the adapter;
## - `{"event":"message","data":...}` for each message (`topic` too, from `mqtt`);
## - `{"event":"tick"}` every `every` milliseconds, when `every` is not 0.
##
## `on_event`'s `loaded` holds the queries' rows, `now` (RFC 3339) and `now_ms`
## (milliseconds), as an op's does.
Source := {
	name : Str,
	descriptor : Str,
	problems : List(Str),
	load : Str -> Str,
	ingest : Str, Str -> Str,
}.{
	## Declare a source.
	##
	## - `adapter`: the host adapter that does the I/O: `fake-ticks`, `tcp-frames`,
	##   `websocket-json`, `http-poll` or `mqtt` (docs/feeds.md section 2).
	## - `config`: the adapter's settings, any record (sent as JSON), e.g.
	##   `{ host: "127.0.0.1", port: 9100 }`.
	## - `every`: milliseconds between `tick` events, 0 for none.
	## - `memory`: tables this source writes that live in memory only (a restart
	##   empties them), e.g. quotes. Ops read them like any table.
	## - `load`: queries for an event.
	## - `on_event`: event, loaded -> effects: `Effect.put`, `remove`, `publish`,
	##   `send` and `notify_all` (rule source-effects: no inserts or updates of op
	##   records, no outside calls, no money).
	define = |decl| {
		same_event(decl.load, decl.on_event)
		desc_json = JsonText.object(
			[
				("name", JsonText.str(decl.name)),
				("adapter", JsonText.str(decl.adapter)),
				("config", Json.to_str(decl.config)),
				("every", ms_text(decl.every)),
				("memory", JsonText.array(decl.memory.map(JsonText.str))),
			],
		)
		problems = if valid_name(decl.name) [] else ["source ${decl.name}: name must be lowercase letters, digits and -"]
		{
			name: decl.name,
			descriptor: desc_json,
			problems,
			load: |event_json|
				match Codec.parse_lenient(event_json) {
					Ok(event) => JsonText.object([("ok", "true"), ("queries", JsonText.array((decl.load)(event).map(Query.to_json)))])
					Err(err) => failed("the event does not match the source's event type: ${describe(err)}")
				},
			ingest: |event_json, loaded_json|
				match Codec.parse_lenient(event_json) {
					Err(err) => failed("the event does not match the source's event type: ${describe(err)}")
					Ok(event) =>
						match Codec.parse_lenient(loaded_json) {
							Err(err) => failed("loaded data does not match the source's loaded type: ${describe(err)}")
							Ok(loaded) => {
								effects = (decl.on_event)(event, loaded)
								bad = effects.keep_if(|e| !Effect.for_source(e)).map(Effect.kind)
								if bad.is_empty()
									JsonText.object([("ok", "true"), ("effects", JsonText.array(effects.map(Effect.to_json)))])
								else
									failed("source ${decl.name} returned ${Str.join_with(bad, ", ")} (rule source-effects: sources put, remove, publish, send and notify)")
							}
						}
				},
		}
	}

	name : Source -> Str
	name = |s| s.name

	## The source as the host reads it: name, adapter, config, every, memory.
	descriptor : Source -> Str
	descriptor = |s| s.descriptor

	## Event JSON -> `{"ok":true,"queries":[...]}` or an error.
	load : Source, Str -> Str
	load = |s, event| (s.load)(event)

	## Event JSON, loaded JSON -> `{"ok":true,"effects":[...]}` or an error.
	ingest : Source, Str, Str -> Str
	ingest = |s, event, loaded| (s.ingest)(event, loaded)

	## Contract problems across all sources: bad or repeated names.
	check : List(Source) -> List(Str)
	check = |sources| {
		names = sources.map(|s| s.name)
		own = sources.fold([], |acc, s| List.concat(acc, s.problems))
		dupes = names.keep_if(|n| names.keep_if(|m| m == n).len() > 1).map(|n| "source ${n}: declared more than once")
		List.concat(own, dupes)
	}
}

## Ties `load`'s event type to `on_event`'s. Only the types matter.
same_event : (event -> List(Query)), (event, _loaded -> List(Effect)) -> {}
same_event = |_, _| {}

ms_text : U64 -> Str
ms_text = |ms| ms.to_str()

valid_name : Str -> Bool
valid_name = |name| !name.is_empty() and name.to_utf8().all(|b| (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '-')

describe : Codec.Err -> Str
describe = |err|
	match err {
		Invalid({ path, message }) => if path.is_empty() message else "${path}: ${message}"
		Unsupported(why) => why
	}

failed : Str -> Str
failed = |message| JsonText.object([("ok", "false"), ("error", JsonText.object([("code", JsonText.str("internal")), ("title", JsonText.str(message))]))])

# Tests

TestEvent : { event : Str, data ?: { symbol : Str, last : Dec } }

test_on_event : TestEvent, { now : Str } -> List(Effect)
test_on_event = |ev, loaded|
	match ev.?data {
		Ok(d) => [Effect.put("quote", d.symbol, { symbol: d.symbol, last: d.last, at: loaded.now }), Effect.publish("quote:${d.symbol}", d.symbol, { type: "quote" })]
		Err(_) => if ev.event == "bad" [Effect.insert("quote", "x", { a: 1.U64 })] else []
	}

test_source = Source.define({ name: "feed", adapter: "fake-ticks", config: { tickers: ["AAPL"] }, every: 1000, memory: ["quote"], load: |_| [], on_event: test_on_event })

expect Source.descriptor(test_source) == "{\"name\":\"feed\",\"adapter\":\"fake-ticks\",\"config\":{\"tickers\":[\"AAPL\"]},\"every\":1000,\"memory\":[\"quote\"]}"
expect Source.load(test_source, "{\"event\":\"tick\"}") == "{\"ok\":true,\"queries\":[]}"
expect
	Source.ingest(test_source, "{\"event\":\"message\",\"data\":{\"symbol\":\"A\",\"last\":2.5},\"extra\":1}", "{\"now\":\"t\"}")
	== "{\"ok\":true,\"effects\":[{\"kind\":\"put\",\"table\":\"quote\",\"id\":\"A\",\"fields\":{\"at\":\"t\",\"last\":2.5,\"symbol\":\"A\"}},{\"kind\":\"publish\",\"topic\":\"quote:A\",\"key\":\"A\",\"message\":{\"type\":\"quote\"}}]}"
expect Source.ingest(test_source, "{\"event\":\"bad\"}", "{\"now\":\"t\"}").contains("rule source-effects")
expect Source.check([test_source, test_source]) == ["source feed: declared more than once", "source feed: declared more than once"]
