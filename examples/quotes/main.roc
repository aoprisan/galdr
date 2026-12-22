app [ops, sources, migrations] { pf: platform "../../platform/main.roc" }

## A septar-shaped quote relay (docs/feeds.md section 6): a `fake-ticks` source writes
## each ticker's latest quote as a memory record and publishes it on the topic
## `quote:<SYMBOL>`; clients read quotes over REST (`/api/v1/quotes`) or stream them
## over the live channel (`GALDR_LIVE_PATH=/api/v1/ws`), subscribing by symbol; an
## `mqtt` sink copies every quote to a broker (`quotes/<SYMBOL>`) and counts what the
## broker sends back on `quotes/#`. When the source drops, every quote goes stale and
## clients hear it.
##
## The Roc counterpart of bifrost's examples/quotes; `just quotes-check` runs it.

import pf.Op
import pf.Source
import pf.Migration
import pf.Query
import pf.Effect

Quote : { symbol : Str, bid : Dec, ask : Dec, last : Dec, volume : I64, updated_at : Str, stale : Bool }

SourceRow : { connected : Bool, since : Str }

SinkRow : { connected : Bool, received : U64, last_topic : Str }

Decision(out, err) : Try({ output : out, effects : List(Effect) }, err)

## The tickers the source serves.
tickers : List(Str)
tickers = ["AAPL", "QQQ", "SPY"]

## The broker the sink talks to (tests/fake_mqtt.py in `just quotes-check`).
broker_port : U64
broker_port = 18883

ops : List(Op)
ops = [
	Op.http(Op.define(
		{
			name: "tickers.list",
			doc: "The symbols this server serves, as a bare JSON array.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [],
			decide: list_tickers,
			errors: [],
			next: [],
		},
	), Get, "/api/v1/tickers"),
	Op.http(Op.define(
		{
			name: "quotes.list",
			doc: "The latest quote of every ticker, as a bare JSON array; `stale` while the source is away or before its first tick.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.all("quotes", "quote")],
			decide: list_quotes,
			errors: [],
			next: [],
		},
	), Get, "/api/v1/quotes"),
	Op.trace(Op.http_error(Op.http(Op.define(
		{
			name: "quote.get",
			doc: "The latest quote of one ticker (case-insensitive symbol). Unknown symbols answer 404 with `error` \"unknown symbol: XYZ\".",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |input| [Query.by_id("quote", key(input.symbol))],
			decide: get_quote,
			errors: [UnknownSymbol("")],
			next: [{ error: UnknownSymbol(""), op: "tickers.list", why: "the symbols this server serves" }],
		},
	), Get, "/api/v1/quotes/{symbol}"), UnknownSymbol(""), 404), Errors),
	Op.http(Op.define(
		{
			name: "server.health",
			doc: "Whether the server is up, how many tickers it serves, and the state of its source and sink.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| [Query.by_id("source", "source"), Query.by_id("sink", "sink"), Query.by_id("clock", "clock")],
			decide: health,
			errors: [],
			next: [],
		},
	), Get, "/health"),
	Op.live_connect(Op.define(
		{
			name: "stream.connect",
			doc: "Run when a client opens /api/v1/ws: sends the source's status, then subscribes it to `?symbols=AAPL,SPY` (if given) and sends its subscriptions and a snapshot.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| stream_queries,
			decide: connect,
			errors: [UnknownSymbol("")],
			next: [],
		},
	)),
	Op.live_command(Op.define(
		{
			name: "stream.subscribe",
			doc: "Client frame {\"op\":\"subscribe\",\"symbols\":[\"AAPL\"]}: add symbols to this connection's stream, then send its subscriptions and a snapshot of their quotes.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| stream_queries,
			decide: |input, loaded| change(input.symbols, Bool.True, loaded),
			errors: [UnknownSymbol("")],
			next: [],
		},
	), "subscribe"),
	Op.live_command(Op.define(
		{
			name: "stream.unsubscribe",
			doc: "Client frame {\"op\":\"unsubscribe\",\"symbols\":[\"AAPL\"]}: remove symbols from this connection's stream, then send its subscriptions.",
			effects: [Read],
			idempotency: None,
			checks: |_| [],
			load: |_| stream_queries,
			decide: |input, loaded| change(input.symbols, Bool.False, loaded),
			errors: [UnknownSymbol("")],
			next: [],
		},
	), "unsubscribe"),
]

list_tickers : {}, {} -> Decision(List(Str), Op.NoErrors)
list_tickers = |{}, {}| Ok({ output: tickers, effects: [] })

list_quotes : {}, { quotes : List(Quote) } -> Decision(List(Quote), Op.NoErrors)
list_quotes = |{}, loaded| Ok({ output: tickers.map(|s| latest(s, loaded.quotes)), effects: [] })

get_quote : { symbol : Str }, { quote : Try(Quote, [NotFound]) } -> Decision(Quote, [UnknownSymbol(Str)])
get_quote = |input, loaded| {
	sym = key(input.symbol)
	match loaded.quote {
		Ok(q) => Ok({ output: q, effects: [] })
		Err(_) =>
			if tickers.contains(sym)
				Ok({ output: blank(sym), effects: [] })
			else
				Err(UnknownSymbol("unknown symbol: ${sym}"))
	}
}

health : {}, { source : Try(SourceRow, [NotFound]), sink : Try(SinkRow, [NotFound]), clock : Try({ at : Str }, [NotFound]) } -> Decision({ status : Str, tickers : U64, source : Str, sink : Str, received : U64, last_topic : Str, checked_at : Str }, Op.NoErrors)
health = |{}, loaded| {
	src = loaded.source ?? { connected: Bool.False, since: "" }
	snk = loaded.sink ?? { connected: Bool.False, received: 0, last_topic: "" }
	clock = loaded.clock ?? { at: "" }
	Ok(
		{
			output: {
				status: "ok",
				tickers: tickers.len(),
				source: state(src.connected),
				sink: state(snk.connected),
				received: snk.received,
				last_topic: snk.last_topic,
				checked_at: clock.at,
			},
			effects: [],
		},
	)
}

state : Bool -> Str
state = |connected| if connected "connected" else "disconnected"

# The live stream: septar's /api/v1/ws protocol.

StreamLoaded : { source : Try(SourceRow, [NotFound]), quotes : List(Quote), topics : List(Str) }

stream_queries : List(Query)
stream_queries = [Query.by_id("source", "source"), Query.all("quotes", "quote"), Query.topics("topics")]

connect : { symbols ?: Str }, StreamLoaded -> Decision({}, [UnknownSymbol(Str)])
connect = |input, loaded| {
	connected = match loaded.source {
		Ok(s) => s.connected
		Err(_) => Bool.False
	}
	status = Effect.reply({ type: "status", source: state(connected) })
	match input.?symbols {
		Err(_) => Ok({ output: {}, effects: [status] })
		Ok(list) => {
			changed = change(list.split_on(","), Bool.True, loaded)?
			Ok({ output: {}, effects: List.concat([status], changed.effects) })
		}
	}
}

## Subscribe (or unsubscribe) the connection to each of `symbols`, then reply its
## subscriptions (and, subscribing, a snapshot of their quotes). An unknown symbol
## changes nothing and fails the command.
change : List(Str), Bool, StreamLoaded -> Decision({}, [UnknownSymbol(Str)])
change = |symbols, on, loaded| {
	syms = symbols.map(key).keep_if(|s| !s.is_empty())
	match syms.find_first(|s| !tickers.contains(s)) {
		Ok(bad) => Err(UnknownSymbol("unknown symbol: ${bad}"))
		Err(_) => {
			wanted = syms.map(topic)
			topics =
				if on
					wanted.fold(loaded.topics, |acc, t| if acc.contains(t) acc else acc.append(t))
				else
					loaded.topics.keep_if(|t| !wanted.contains(t))
			subscribed = topics.map(|t| t.drop_prefix("quote:"))
			changes = wanted.map(|t| if on Effect.subscribe(t) else Effect.unsubscribe(t))
			replies = [
				[Effect.reply({ type: "subscriptions", symbols: subscribed })],
				if on [Effect.reply({ type: "snapshot", quotes: subscribed.map(|s| latest(s, loaded.quotes)) })] else [],
			].fold([], List.concat)
			Ok({ output: {}, effects: List.concat(changes, replies) })
		}
	}
}

# Sources.

Tick : { symbol : Str, bid : Dec, ask : Dec, last : Dec, volume : I64 }

TickEvent : { event : Str, data ?: Tick }

SinkEvent : { event : Str, topic ?: Str }

migrations : List(Migration)
migrations = []

sources : List(Source)
sources = [
	Source.define(
		{
			name: "ticks",
			adapter: "fake-ticks",
			config: { tickers, interval_ms: 100.U64, seed: 7.U64, outage_every: 50.U64, outage_ms: 1500.U64 },
			every: 1000,
			memory: ["quote", "source", "clock"],
			load: |event| if event.event == "disconnected" [Query.all("quotes", "quote")] else [],
			on_event: on_tick,
		},
	),
	Source.define(
		{
			name: "sink",
			adapter: "mqtt",
			config: { host: "127.0.0.1", port: broker_port, client_id: "galdr-quotes", subscribe: ["quotes/#"], keepalive_s: 30.U64 },
			every: 0,
			memory: ["sink"],
			load: |_| [Query.by_id("sink", "sink")],
			on_event: on_sink,
		},
	),
]

on_tick : TickEvent, { now : Str, quotes ?: List(Quote) } -> List(Effect)
on_tick = |event, loaded|
	match event.event {
		"connected" => [Effect.put("source", "source", { connected: Bool.True, since: loaded.now }), Effect.publish("", "", { type: "status", source: "connected" })]
		"disconnected" => {
			quotes = loaded.?quotes ?? []
			stale = quotes.map(|q| Effect.put("quote", q.symbol, { ..q, stale: Bool.True }))
			List.concat(stale, [Effect.put("source", "source", { connected: Bool.False, since: loaded.now }), Effect.publish("", "", { type: "status", source: "disconnected" })])
		}
		"tick" => [Effect.put("clock", "clock", { at: loaded.now })]
		_ =>
			match event.?data {
				Err(_) => []
				Ok(t) => {
					q : Quote
					q = { symbol: t.symbol, bid: t.bid, ask: t.ask, last: t.last, volume: t.volume, updated_at: loaded.now, stale: Bool.False }
					[
						Effect.put("quote", q.symbol, q),
						Effect.publish(topic(q.symbol), q.symbol, { type: "quote", quote: q }),
						Effect.send("sink", { topic: "quotes/${q.symbol}", payload: q }),
					]
				}
			}
	}

on_sink : SinkEvent, { sink : Try(SinkRow, [NotFound]) } -> List(Effect)
on_sink = |event, loaded| {
	row = loaded.sink ?? { connected: Bool.False, received: 0, last_topic: "" }
	match event.event {
		"connected" => [Effect.put("sink", "sink", { ..row, connected: Bool.True })]
		"disconnected" => [Effect.put("sink", "sink", { ..row, connected: Bool.False })]
		_ => [Effect.put("sink", "sink", { ..row, received: row.received + 1, last_topic: event.?topic ?? "" })]
	}
}

# Helpers.

## `" spy"` -> `"SPY"`: the id a symbol's records are kept under.
key : Str -> Str
key = |symbol| {
	bytes = symbol.trim().to_utf8().map(|b| if b >= 'a' and b <= 'z' b - 32 else b)
	Str.from_utf8(bytes) ?? ""
}

topic : Str -> Str
topic = |symbol| "quote:${symbol}"

latest : Str, List(Quote) -> Quote
latest = |symbol, quotes| quotes.find_first(|q| q.symbol == symbol) ?? blank(symbol)

blank : Str -> Quote
blank = |symbol| { symbol, bid: 0, ask: 0, last: 0, volume: 0, updated_at: "", stale: Bool.True }

# Tests

op_named : Str -> Op
op_named = |name|
	match ops.find_first(|op| Op.name(op) == name) {
		Ok(op) => op
		Err(_) => crash "no op ${name}"
	}

source_named : Str -> Source
source_named = |name|
	match sources.find_first(|s| Source.name(s) == name) {
		Ok(s) => s
		Err(_) => crash "no source ${name}"
	}

expect Op.check(ops) == []
expect Source.check(sources) == []
expect key(" spy") == "SPY"
expect Op.decide(op_named("tickers.list"), "{}", "{}") == "{\"ok\":true,\"output\":[\"AAPL\",\"QQQ\",\"SPY\"],\"effects\":[]}"
expect Op.decide(op_named("quote.get"), "{\"symbol\":\"msft\"}", "{\"quote\":{\"Err\":\"NotFound\"}}").contains("\"detail\":\"unknown symbol: MSFT\"")
expect {
	loaded = "{\"source\":{\"Ok\":{\"connected\":true,\"since\":\"t\"}},\"quotes\":[],\"topics\":[\"quote:AAPL\"]}"
	out = Op.decide(op_named("stream.subscribe"), "{\"symbols\":[\"spy\"]}", loaded)
	out.contains("{\"kind\":\"subscribe\",\"topic\":\"quote:SPY\"}") and out.contains("\"symbols\":[\"AAPL\",\"SPY\"]")
}
expect {
	out = Source.ingest(source_named("ticks"), "{\"event\":\"message\",\"data\":{\"symbol\":\"AAPL\",\"bid\":1.5,\"ask\":1.52,\"last\":1.51,\"volume\":7,\"seq\":1}}", "{\"now\":\"t\"}")
	out.contains("{\"kind\":\"publish\",\"topic\":\"quote:AAPL\",\"key\":\"AAPL\"") and out.contains("{\"kind\":\"send\",\"source\":\"sink\"")
}
