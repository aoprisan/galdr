# Feeds on galdr: relaying a live outside source

Status: built (M14 to M17 in `AGENTS.md`, galdr 0.6.0 on bifrost 0.8.0); section 0
says what was built and where it differs from the design below. The host pieces
come from bifrost (bifrost `docs/feeds.md`); this document covers what galdr adds so a
Roc app can do what septar (MieluNegru/septar: IBKR quotes served on the LAN over REST,
WebSocket and MQTT) does.

## 0. As built

- `Source.define({ name, adapter, config, every, memory, load, on_event })` in
  `platform/Source.roc`; apps declare `sources : List(Source)` beside `ops` (`[]` for
  none). `on_event : event, loaded -> List(Effect)`; `every` is milliseconds (0: none);
  `memory` lists the tables the source keeps in memory only.
- The host (`host/src/sources.zig`) runs each source's adapter as a bifrost task
  (restarted with backoff, stopped on SIGINT/SIGTERM) and a second task for `every`
  ticks. Each event is one feed batch: `roc_ingest_load`, the queries, then
  `roc_ingest`, its effects applied in one transaction with no idempotency row and no
  trace. `Effect.send` goes to the target source's adapter after the commit.
- Effects from sources: `Effect.put`, `remove`, `publish(topic, key, message)`, `send`
  and `notify_all` (rule source-effects). Ops may `publish` too; `put`, `remove` and
  `send` in an op are refused.
- `GET /_agent/sources/{name}`: the adapter, whether it is connected, event and failure
  counts and the last 32 events with what came of each.
- Adapters: `fake-ticks`, `tcp-frames` (lines or 4-byte length frames, `stale_ms`,
  an unframed `hello`), `websocket-json`, `http-poll`, `mqtt` (3.1.1, QoS 0). Their
  config is documented at the top of `host/src/sources.zig`.
- Live topics: `Op.live_command(op, "subscribe")`, `Op.live_connect(op)`,
  `Effect.subscribe` / `unsubscribe` / `reply`, `Query.topics(key)`;
  `GALDR_LIVE_THROTTLE_MS`, `GALDR_LIVE_MAX_CONNECTIONS`. Live-channel ops are not in
  `/op`, MCP or discovery.
- Quiet reads: `GALDR_TRACE=all|writes|errors`, `Op.trace(op, Errors)`,
  `GALDR_NOT_FOUND=rest`; list outputs answer bare arrays.
- `examples/quotes` and `just quotes-check` (both transports, a fake MQTT broker in
  `tests/fake_mqtt.py`). Adapter packages were not built (`docs/DECISIONS.md`).

## 1. Why galdr could not do it before 0.6.0

A galdr app's Roc code runs only inside a request (`roc_load`, `roc_decide`), and
`hosted {}` is empty by design. Outside services are a fixed list compiled into the
host (`host/src/outside.zig`) and are only called from a request. So nothing in an app
can hold a connection to IBKR, receive ticks, publish to MQTT, or run on a timer. The
REST half is already expressible: read ops with `Query.by_id` (the id lowercased in
`load`), `now` from `loaded` for staleness and `Op.http_error` for 404.

## 2. Sources: the host does I/O, Roc decides what a message means

Keeping ground rule 1 (no hosted effects), a source is split like an op:

- A **host adapter** (Zig, in `host/src/sources/`, registered like outside services)
  owns the connection: connect, reconnect with backoff, framing, decoding to JSON. It
  runs as a bifrost task (`ServeOptions.tasks`) and turns everything that happens into
  JSON events: `{"event":"connected"}`, `{"event":"disconnected"}`,
  `{"event":"message", ...}`, `{"event":"tick"}` from a schedule.
- A **Roc source declaration** decides, purely, what each event does:

```roc
sources = [
	Source.define({
		name: "ibkr",
		adapter: "ibkr",                        # a host adapter by name
		every: Some(1000),                      # a `tick` event each second (staleness, rolls)
		load: |event| [Query.list("ticker")],   # same Query as ops
		on_event: on_ibkr_event,                # event, loaded -> Try(List(Effect), _)
	}),
]
```

- New export `roc_ingest : Str, Str, Str -> Str` (source name, event JSON, loaded JSON
  -> effects JSON) and `roc_ingest_load : Str, Str -> Str`, mirroring `roc_load` /
  `roc_decide`; `roc_describe` lists sources besides ops. Glue regenerated (`just glue`).
- Effects a source may return: `Effect.put(table, id, record)` / `Effect.remove` (feed
  writes, bifrost `host.Feed`), `Effect.publish(topic, key, msg)` (live topics) and
  `Effect.send(adapter, msg)`, a command back to an adapter: on `connected`, the IBKR
  source answers `send("ibkr", {"req":"mkt_data", ...})` for each ticker. Rule
  **source-effects**: no `Insert`/`Update` of op records, no `External`, no `Money`.
- Determinism: an event's `loaded` carries `now`; ingest is recorded in a ring of the
  last N events per source (`/_agent/sources/{name}`), and `galdr replay` can rerun one.

### Adapters

Which adapters the host ships is the open question, because an IBKR adapter is large
and app-specific:

1. **Generic adapters in the platform**: `tcp-frames` (length-prefixed), `websocket-json`,
   `http-poll`, `mqtt` (publish and subscribe), `fake-ticks` (deterministic, for tests
   and examples). An app speaks IBKR's protocol in Roc on top of `tcp-frames`: possible,
   but the TWS handshake and field decoding in Roc is a lot of work.
2. **Adapter packages**: the bundle gains a way to link a Zig adapter package chosen by
   the app at build time (for IBKR, a native Zig TWS client: bifrost `docs/feeds.md`
   section 9). This changes the release flow ("one platform bundle"), so it needs a
   decision in `docs/DECISIONS.md` before it is built.

Recommended: ship 1 (M14), then decide 2 with a working example in hand.

## 3. Memory tables

`Op.define` apps declare tables a source writes and ops read:
`tables: [{ name: "quote", durability: Memory }]` maps to bifrost `durability = .memory`.

## 4. Live topics

Following bifrost "Live topics": `Op.live_command(op, "subscribe")` binds an op to a
client frame `{"op":"subscribe", ...}`; `Op.live_connect(op)` gets the connect query;
such ops may return `Effect.subscribe(topic)`, `Effect.unsubscribe(topic)`,
`Effect.reply(msg)` (rule live-op-read-only). `GALDR_LIVE_THROTTLE_MS`,
`GALDR_LIVE_MAX_CONNECTIONS`.

## 5. Quiet reads, REST errors, shutdown

`GALDR_TRACE=all|writes|errors`, `GALDR_NOT_FOUND=rest`, and SIGINT/SIGTERM handling
come from bifrost's settings. Also check that an op's output may be a list (septar's
`GET /api/v1/quotes` answers a bare array) and allow it if not.

## 6. `examples/quotes`

The Roc counterpart of bifrost's `examples/quotes`: a `fake-ticks` source, quotes as
memory records, septar's REST paths and `/api/v1/ws` protocol, an `mqtt` sink against a
fake broker in tests. `just quotes-check` runs it on both transports (part of `just test`).
