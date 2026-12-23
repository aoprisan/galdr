//! Sources (docs/feeds.md): a host adapter owns a connection to something outside and
//! turns what happens into JSON events; the app's Roc code decides, purely, what each
//! event does (`roc_ingest_load`, `roc_ingest`), and the host applies the effects as a
//! bifrost feed batch: one transaction under the store lock, no idempotency row, no
//! trace. Each source runs as a bifrost task, restarted with backoff when its adapter
//! fails, stopped on shutdown.
//!
//! Events: `{"event":"connected"}`, `{"event":"disconnected"}`,
//! `{"event":"message","data":...}` (`mqtt` adds `"topic"`, `http-poll` `"status"`),
//! and `{"event":"tick"}` every `every` milliseconds.
//!
//! Adapters, chosen by name in `Source.define` (`adapter`), configured by `config`:
//!
//! - `fake-ticks`: `{tickers, interval_ms=100, seed=7, outage_every=0, outage_ms=1000}`;
//!   a message per ticker per interval (`{symbol, bid, ask, last, volume, seq}`), a
//!   random walk from `seed`; every `outage_every` rounds it disconnects for
//!   `outage_ms`. Ignores what is sent to it.
//! - `tcp-frames`: `{host, port, framing="lines"|"length", stale_ms=0, hello=""}`;
//!   `hello` is written as is, unframed, on connect (a protocol's greeting, such as
//!   IBKR's `API\u0000` before its framed version range); each frame
//!   (a line, or a 4-byte big-endian length then the bytes) is a message, its JSON if it
//!   parses, else a string. No frame for `stale_ms` (when not 0) reconnects. A sent
//!   message is written as a frame: a string as its bytes, anything else as JSON.
//! - `websocket-json`: `{url="ws://host:port/path"}`; each text frame is a message;
//!   a sent message is a text frame.
//! - `http-poll`: `{url, interval_ms=1000}`; a GET each interval, the body as
//!   `data` and the status as `status`; `connected` after the first answer,
//!   `disconnected` when one fails.
//! - `mqtt`: `{host, port=1883, client_id, subscribe=[], keepalive_s=30}`; MQTT 3.1.1
//!   at QoS 0: each PUBLISH on a subscribed topic is a message with its `topic`; a sent
//!   `{topic, payload}` is published (a string payload as its bytes, else as JSON).
const std = @import("std");
const Io = std.Io;
const host = @import("bifrost_host");
const galdr = @import("galdr.zig");

const log = std.log.scoped(.galdr);

pub const Adapter = enum { @"fake-ticks", @"tcp-frames", @"websocket-json", @"http-poll", mqtt };

/// One source, from `roc_describe`'s `sources`.
pub const Info = struct {
    name: []const u8,
    adapter: Adapter,
    config: std.json.Value,
    every_ms: u64,
    /// Tables the source keeps in memory only (`ServeOptions.memory_tables`).
    memory: []const []const u8,
};

/// The app's source entrypoints. Each returns JSON allocated from `arena`.
pub const Runtime = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, source: []const u8, event: []const u8) error{OutOfMemory}![]const u8,
    ingest: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, source: []const u8, event: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8,
};

pub const max_sources = 32;
/// Events kept per source for `/_agent/sources/{name}`.
const ring_len = 32;

const State = struct {
    mutex: Io.Mutex = .init,
    /// Messages for the adapter (`Effect.send`), owned by `g_gpa`.
    outbox: std.ArrayList([]u8) = .empty,
    /// The most recent events and what came of them, as JSON lines owned by `g_gpa`.
    ring: [ring_len]?[]u8 = @splat(null),
    next: usize = 0,
    events: u64 = 0,
    failures: u64 = 0,
    connected: bool = false,
};

var g_sources: []const Info = &.{};
var g_runtime: Runtime = undefined;
var g_gpa: std.mem.Allocator = undefined;
var g_io: Io = undefined;
var g_states: [max_sources]State = @splat(.{});

pub const DescribeError = error{ InvalidDescribe, TooManySources, OutOfMemory };

/// Parse `roc_describe`'s `sources` (absent: none).
pub fn parse(gpa: std.mem.Allocator, root: std.json.Value) DescribeError![]const Info {
    const list = root.object.get("sources") orelse return &.{};
    if (list != .array) return error.InvalidDescribe;
    if (list.array.items.len > max_sources) return error.TooManySources;
    const out = try gpa.alloc(Info, list.array.items.len);
    for (list.array.items, out) |d, *info| {
        if (d != .object) return error.InvalidDescribe;
        const name = galdr.strField(d, "name") orelse return error.InvalidDescribe;
        const adapter_name = galdr.strField(d, "adapter") orelse return error.InvalidDescribe;
        const every = galdr.field(d, "every") orelse return error.InvalidDescribe;
        const mem = galdr.field(d, "memory") orelse return error.InvalidDescribe;
        if (every != .integer or every.integer < 0 or mem != .array) return error.InvalidDescribe;
        const tables = try gpa.alloc([]const u8, mem.array.items.len);
        for (mem.array.items, tables) |t, *o| o.* = if (t == .string) t.string else return error.InvalidDescribe;
        info.* = .{
            .name = name,
            .adapter = std.meta.stringToEnum(Adapter, adapter_name) orelse return error.InvalidDescribe,
            .config = galdr.field(d, "config") orelse .null,
            .every_ms = @intCast(every.integer),
            .memory = tables,
        };
    }
    return out;
}

/// Contract problems in the sources: an unknown adapter is caught by `parse`; here,
/// adapters missing a required config member.
pub fn problems(arena: std.mem.Allocator, infos: []const Info) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (infos) |s| {
        const need: []const []const u8 = switch (s.adapter) {
            .@"fake-ticks" => &.{"tickers"},
            .@"tcp-frames" => &.{ "host", "port" },
            .@"websocket-json", .@"http-poll" => &.{"url"},
            .mqtt => &.{"host"},
        };
        for (need) |n| if (s.config != .object or s.config.object.get(n) == null)
            try out.append(arena, try std.fmt.allocPrint(arena, "source {s}: adapter {s} needs config.{s}", .{ s.name, @tagName(s.adapter), n }));
    }
    return out.items;
}

/// Every memory table the sources declare.
pub fn memoryTables(arena: std.mem.Allocator, infos: []const Info) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (infos) |s| for (s.memory) |t| try out.append(arena, t);
    return out.items;
}

/// Install the sources and return their bifrost tasks: one per source for its adapter,
/// and one more for each source with `every`. Call once before serving.
pub fn install(io: Io, gpa: std.mem.Allocator, infos: []const Info, runtime: Runtime) error{OutOfMemory}![]const host.Task {
    g_sources = infos;
    g_runtime = runtime;
    g_gpa = gpa;
    g_io = io;
    // A server started again in one process (`sim`) begins with nothing: what the killed
    // one held was freed with its allocator.
    g_states = @splat(.{});
    var out: std.ArrayList(host.Task) = .empty;
    for (infos, 0..) |s, i| {
        try out.append(gpa, .{ .name = s.name, .run = adapter_tasks[i], .restart = .{ .min_ms = 500, .max_ms = 30_000 } });
        if (s.every_ms > 0) try out.append(gpa, .{ .name = try std.fmt.allocPrint(gpa, "{s}.every", .{s.name}), .run = tick_tasks[i] });
    }
    return out.toOwnedSlice(gpa);
}

const adapter_tasks = blk: {
    var t: [max_sources]*const fn (*host.TaskCtx) anyerror!void = undefined;
    for (0..max_sources) |i| t[i] = struct {
        fn run(ctx: *host.TaskCtx) anyerror!void {
            return runAdapter(ctx, i);
        }
    }.run;
    break :blk t;
};

const tick_tasks = blk: {
    var t: [max_sources]*const fn (*host.TaskCtx) anyerror!void = undefined;
    for (0..max_sources) |i| t[i] = struct {
        fn run(ctx: *host.TaskCtx) anyerror!void {
            while (true) {
                try ctx.sleep(.fromMilliseconds(@intCast(g_sources[i].every_ms)));
                try emit(ctx, i, "{\"event\":\"tick\"}");
                ctx.turn();
            }
        }
    }.run;
    break :blk t;
};

fn runAdapter(t: *host.TaskCtx, i: usize) anyerror!void {
    return switch (g_sources[i].adapter) {
        .@"fake-ticks" => fakeTicks(t, i),
        .@"tcp-frames" => tcpFrames(t, i),
        .@"websocket-json" => websocketJson(t, i),
        .@"http-poll" => httpPoll(t, i),
        .mqtt => mqtt(t, i),
    };
}

// --- ingest ----------------------------------------------------------------------------

/// Run one event through the source's Roc code and apply its effects in one feed batch;
/// `Effect.send`s go to their adapters after the commit. A failure in the Roc code is
/// recorded and logged, not returned (the connection is fine); a store failure is.
pub fn ingest(feed: host.Feed, arena: std.mem.Allocator, i: usize, event: []const u8, now_ns: i64) !void {
    const src = g_sources[i];
    var sends: std.ArrayList(struct { to: usize, message: []const u8 }) = .empty;
    const outcome: []const u8 = blk: {
        var b = try feed.batch();
        defer b.deinit();
        var tx: host.Tx = .{ .store = feed.store, .arena = arena, .mode = .plan, .op = src.name, .id_seed = "" };

        const load = galdr.parseReply(arena, try g_runtime.load(g_runtime.ctx, arena, src.name, event)) orelse
            break :blk "{\"ok\":false,\"error\":\"roc_ingest_load returned invalid JSON\"}";
        if (!load.ok) break :blk try failure(arena, load.value);
        const queries = galdr.field(load.value, "queries") orelse .null;
        if (queries != .array) break :blk "{\"ok\":false,\"error\":\"roc_ingest_load returned no queries\"}";

        var aw: Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.writeByte('{');
        if (galdr.writeQueries(w, arena, &tx, queries.array.items, "") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StoreFailed => return error.StoreFailed,
        }) |p| break :blk try std.fmt.allocPrint(arena, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(p.title, .{})});
        try w.writeAll("\"now\":");
        try galdr.writeJsonStr(w, try galdr.nowRfc3339(arena, now_ns));
        try w.print(",\"now_ms\":{d}", .{@divFloor(now_ns, std.time.ns_per_ms)});
        try w.writeByte('}');

        const decided = galdr.parseReply(arena, try g_runtime.ingest(g_runtime.ctx, arena, src.name, event, aw.written())) orelse
            break :blk "{\"ok\":false,\"error\":\"roc_ingest returned invalid JSON\"}";
        if (!decided.ok) break :blk try failure(arena, decided.value);
        const effects = galdr.field(decided.value, "effects") orelse .null;
        if (effects != .array) break :blk "{\"ok\":false,\"error\":\"roc_ingest returned no effects\"}";

        for (effects.array.items) |e| {
            const kind = galdr.strField(e, "kind") orelse "";
            const str = galdr.strField;
            if (std.mem.eql(u8, kind, "put")) {
                const fields = galdr.field(e, "fields") orelse .null;
                if (fields != .object or str(e, "table") == null or str(e, "id") == null) break :blk "{\"ok\":false,\"error\":\"put without table, id or fields\"}";
                try b.put(str(e, "table").?, str(e, "id").?, try std.json.Stringify.valueAlloc(arena, fields, .{}));
            } else if (std.mem.eql(u8, kind, "remove")) {
                if (str(e, "table") == null or str(e, "id") == null) break :blk "{\"ok\":false,\"error\":\"remove without table or id\"}";
                try b.delete(str(e, "table").?, str(e, "id").?);
            } else if (std.mem.eql(u8, kind, "publish") or std.mem.eql(u8, kind, "notify")) {
                const notify = kind[0] == 'n';
                const topic = if (notify) (str(e, "to") orelse "") else (str(e, "topic") orelse "");
                if (notify and topic.len > 0) break :blk "{\"ok\":false,\"error\":\"a source notifies every connection (Effect.notify_all) or publishes by topic; it has no caller to notify\"}";
                const key = if (notify) "" else (str(e, "key") orelse "");
                const message = try std.json.Stringify.valueAlloc(arena, galdr.field(e, "message") orelse .null, .{});
                try b.publish(if (topic.len == 0) null else topic, if (key.len == 0) null else key, message);
            } else if (std.mem.eql(u8, kind, "send")) {
                const to = str(e, "source") orelse "";
                const target = indexOf(to) orelse break :blk try std.fmt.allocPrint(arena, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(try std.fmt.allocPrint(arena, "send to unknown source {s}", .{to}), .{})});
                try sends.append(arena, .{ .to = target, .message = try std.json.Stringify.valueAlloc(arena, galdr.field(e, "message") orelse .null, .{}) });
            } else {
                break :blk try std.fmt.allocPrint(arena, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(try std.fmt.allocPrint(arena, "a source returned a {s} effect (rule source-effects)", .{kind}), .{})});
            }
        }
        try b.commit();
        break :blk try std.fmt.allocPrint(arena, "{{\"ok\":true,\"effects\":{d}}}", .{effects.array.items.len});
    };
    for (sends.items) |s| try queue(s.to, s.message);
    try record(i, event, outcome, now_ns);
}

fn failure(arena: std.mem.Allocator, reply: std.json.Value) ![]const u8 {
    const err = galdr.field(reply, "error") orelse .null;
    return std.fmt.allocPrint(arena, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(err, .{})});
}

fn indexOf(name: []const u8) ?usize {
    for (g_sources, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
    return null;
}

fn queue(i: usize, message: []const u8) !void {
    const st = &g_states[i];
    st.mutex.lockUncancelable(ioOf());
    defer st.mutex.unlock(ioOf());
    if (st.outbox.items.len >= 1024) {
        log.warn("source {s}: outbox full, dropping a message", .{g_sources[i].name});
        return;
    }
    try st.outbox.append(g_gpa, try g_gpa.dupe(u8, message));
}

/// The messages waiting for source `i`'s adapter, copied into `arena`.
fn takeOutbox(i: usize, arena: std.mem.Allocator) ![]const []const u8 {
    const st = &g_states[i];
    st.mutex.lockUncancelable(ioOf());
    defer st.mutex.unlock(ioOf());
    const out = try arena.alloc([]const u8, st.outbox.items.len);
    for (st.outbox.items, out) |m, *o| {
        o.* = try arena.dupe(u8, m);
        g_gpa.free(m);
    }
    st.outbox.clearRetainingCapacity();
    return out;
}

fn record(i: usize, event: []const u8, outcome: []const u8, now_ns: i64) !void {
    var buf: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const at = galdr.nowRfc3339(fba.allocator(), now_ns) catch "";
    const ok = std.mem.startsWith(u8, outcome, "{\"ok\":true");
    const line = try std.fmt.allocPrint(g_gpa, "{{\"at\":\"{s}\",\"event\":{s},\"outcome\":{s}}}", .{ at, event, outcome });
    const st = &g_states[i];
    st.mutex.lockUncancelable(ioOf());
    defer st.mutex.unlock(ioOf());
    if (st.ring[st.next]) |old| g_gpa.free(old);
    st.ring[st.next] = line;
    st.next = (st.next + 1) % ring_len;
    st.events += 1;
    if (!ok) {
        st.failures += 1;
        log.warn("source {s}: event failed: {s}", .{ g_sources[i].name, outcome });
    }
    if (std.mem.startsWith(u8, event, "{\"event\":\"connected\"")) st.connected = true;
    if (std.mem.startsWith(u8, event, "{\"event\":\"disconnected\"")) st.connected = false;
}

/// The io the source states' mutexes use (`install`'s).
fn ioOf() Io {
    return g_io;
}

/// Free the outboxes and rings (tests).
pub fn reset() void {
    for (&g_states) |*st| {
        for (st.outbox.items) |m| g_gpa.free(m);
        st.outbox.deinit(g_gpa);
        for (st.ring) |r| if (r) |l| g_gpa.free(l);
        st.* = .{};
    }
}

/// `GET /_agent/sources/{name}`: the source's adapter, whether it is connected, how
/// many events it took and failed, and the most recent events, oldest first.
pub fn document(arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    const i = indexOf(name) orelse return null;
    const s = g_sources[i];
    const st = &g_states[i];
    st.mutex.lockUncancelable(ioOf());
    defer st.mutex.unlock(ioOf());
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"name\":{f},\"adapter\":\"{s}\",\"every\":{d},\"connected\":{},\"events\":{d},\"failures\":{d},\"recent\":[", .{ std.json.fmt(s.name, .{}), @tagName(s.adapter), s.every_ms, st.connected, st.events, st.failures });
    var first = true;
    for (0..ring_len) |k| if (st.ring[(st.next + k) % ring_len]) |line| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll(line);
    };
    try w.writeAll("]}");
    return aw.written();
}

/// The route serving `document`: a host route with a REST binding only (`live`, so
/// neither `/op` nor MCP list it), keeping traces of failures only.
pub fn route() host.Route {
    return .{
        .name = "galdr.sources",
        .call = sourcesCall,
        .live = true,
        .trace = .errors,
        .http = .{ .method = .GET, .path = "/_agent/sources/{name}", .fields = &.{.{ .name = "name", .kind = .string }} },
    };
}

fn sourcesCall(c: *const host.Call) host.Outcome {
    const arena = c.arena;
    const in = std.json.parseFromSliceLeaky(struct { name: []const u8 }, arena, c.body, .{ .ignore_unknown_fields = true }) catch
        return .{ .err = galdr.internal("bad source name", false) };
    const doc = (document(arena, in.name) catch return .{ .err = galdr.internal("out of memory", true) }) orelse {
        var p = host.Problem.framework(404, "source_not_found", "No such source");
        p.detail = std.fmt.allocPrint(arena, "no source named \"{s}\"", .{in.name}) catch "no such source";
        return .{ .err = p };
    };
    return .{ .ok = .{ .data = doc } };
}

// --- adapter helpers -------------------------------------------------------------------

fn emit(t: *host.TaskCtx, i: usize, event: []const u8) !void {
    return ingest(t.feed, t.arena(), i, event, t.now());
}

/// `{"event":"message","data":<text as JSON, or as a string>}` plus `extra` members.
fn messageEvent(arena: std.mem.Allocator, text: []const u8, extra: []const u8) ![]const u8 {
    const valid = std.json.validate(arena, text) catch false;
    if (valid) return std.fmt.allocPrint(arena, "{{\"event\":\"message\"{s},\"data\":{s}}}", .{ extra, text });
    return std.fmt.allocPrint(arena, "{{\"event\":\"message\"{s},\"data\":{f}}}", .{ extra, std.json.fmt(text, .{}) });
}

/// The bytes to send for a queued message: a JSON string's contents, else the JSON.
fn payloadOf(arena: std.mem.Allocator, message: []const u8) ![]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, message, .{}) catch return message;
    return if (v == .string) v.string else message;
}

fn cfgStr(i: usize, name: []const u8, default: []const u8) []const u8 {
    const c = g_sources[i].config;
    if (c != .object) return default;
    const v = c.object.get(name) orelse return default;
    return if (v == .string) v.string else default;
}

fn cfgInt(i: usize, name: []const u8, default: i64) i64 {
    const c = g_sources[i].config;
    if (c != .object) return default;
    const v = c.object.get(name) orelse return default;
    return if (v == .integer) v.integer else default;
}

fn cfgList(i: usize, name: []const u8) []const std.json.Value {
    const c = g_sources[i].config;
    if (c != .object) return &.{};
    const v = c.object.get(name) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

/// Connect, giving up after `timeout` (Zig 0.17's threaded Io has no connect timeout).
fn connect(t: *host.TaskCtx, address: []const u8, port: u16, timeout: Io.Duration) !Io.net.Stream {
    const io = t.io;
    const U = union(enum) { stream: anyerror!Io.net.Stream, timeout: Io.Cancelable!void };
    const C = struct {
        fn go(io_: Io, h: []const u8, p: u16) anyerror!Io.net.Stream {
            const opts: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
            if (Io.net.IpAddress.parse(h, p)) |ip| return ip.connect(io_, opts) else |_| {}
            return (try Io.net.HostName.init(h)).connect(io_, p, opts);
        }
        fn drain(sel: *Io.Select(U), io_: Io) void {
            while (sel.cancel()) |u| switch (u) {
                .stream => |r| if (r) |st| st.close(io_) else |_| {},
                .timeout => {},
            };
        }
    };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    try sel.concurrent(.stream, C.go, .{ io, address, port });
    sel.concurrent(.timeout, host.TaskCtx.sleep, .{ t, timeout }) catch |err| {
        C.drain(&sel, io);
        return err;
    };
    const first = sel.await() catch |err| {
        C.drain(&sel, io);
        return err;
    };
    C.drain(&sel, io);
    return switch (first) {
        .stream => |r| r,
        .timeout => |slept| {
            try slept;
            return error.Timeout;
        },
    };
}

/// `function(args...)`, or `error.Timeout` after `timeout` (the call is canceled).
fn within(t: *host.TaskCtx, timeout: Io.Duration, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !Payload(@TypeOf(function)) {
    const P = Payload(@TypeOf(function));
    const U = union(enum) { value: anyerror!P, timeout: Io.Cancelable!void };
    const C = struct {
        fn go(a: std.meta.ArgsTuple(@TypeOf(function))) anyerror!P {
            return @call(.auto, function, a);
        }
    };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(t.io, &buf);
    try sel.concurrent(.value, C.go, .{args});
    sel.concurrent(.timeout, host.TaskCtx.sleep, .{ t, timeout }) catch |err| {
        sel.cancelDiscard();
        return err;
    };
    const first = sel.await() catch |err| {
        sel.cancelDiscard();
        return err;
    };
    sel.cancelDiscard();
    return switch (first) {
        .value => |r| r,
        .timeout => |slept| {
            try slept;
            return error.Timeout;
        },
    };
}

fn Payload(comptime F: type) type {
    const R = @typeInfo(F).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
}

/// Runs `write(ctx, message)` for each queued message every 20 ms until canceled.
fn Writer(comptime Ctx: type, comptime write: fn (Ctx, []const u8) anyerror!void, comptime idle: ?fn (Ctx) anyerror!void) type {
    return struct {
        fn loop(t: *host.TaskCtx, i: usize, ctx: Ctx) Io.Cancelable!void {
            var arena_state: std.heap.ArenaAllocator = .init(t.gpa);
            defer arena_state.deinit();
            while (true) {
                const msgs = takeOutbox(i, arena_state.allocator()) catch &.{};
                for (msgs) |m| write(ctx, m) catch |err| {
                    log.warn("source {s}: send failed: {s}", .{ g_sources[i].name, @errorName(err) });
                    return;
                };
                if (idle) |f| f(ctx) catch return;
                _ = arena_state.reset(.retain_capacity);
                try t.io.sleep(.fromMilliseconds(20), .awake);
            }
        }
    };
}

// --- fake-ticks ------------------------------------------------------------------------

fn fakeTicks(t: *host.TaskCtx, i: usize) !void {
    const tickers = cfgList(i, "tickers");
    const interval: u64 = @intCast(@max(1, cfgInt(i, "interval_ms", 100)));
    const outage_every: u64 = @intCast(@max(0, cfgInt(i, "outage_every", 0)));
    const outage_ms: u64 = @intCast(@max(0, cfgInt(i, "outage_ms", 1000)));
    var prng: std.Random.DefaultPrng = .init(@bitCast(cfgInt(i, "seed", 7)));
    const r = prng.random();
    const prices = try t.gpa.alloc(f64, tickers.len);
    defer t.gpa.free(prices);
    for (prices, 0..) |*p, k| p.* = 100 + @as(f64, @floatFromInt(k)) * 50;
    var volume: i64 = 0;
    var seq: u64 = 0;
    var round: u64 = 0;
    try emit(t, i, "{\"event\":\"connected\"}");
    defer emit(t, i, "{\"event\":\"disconnected\"}") catch {};
    while (true) {
        round += 1;
        for (tickers, prices) |sym, *p| {
            if (sym != .string) continue;
            p.* = @max(1, p.* + (r.float(f64) - 0.5));
            volume += r.intRangeAtMost(i64, 1, 100);
            seq += 1;
            const px = @round(p.* * 100) / 100;
            const ev = try std.fmt.allocPrint(t.arena(), "{{\"event\":\"message\",\"data\":{{\"symbol\":{f},\"bid\":{d:.2},\"ask\":{d:.2},\"last\":{d:.2},\"volume\":{d},\"seq\":{d}}}}}", .{ std.json.fmt(sym.string, .{}), px - 0.01, px + 0.01, px, volume, seq });
            try emit(t, i, ev);
        }
        for (try takeOutbox(i, t.arena())) |m| log.debug("source {s}: fake-ticks ignores {s}", .{ g_sources[i].name, m });
        t.turn();
        if (outage_every > 0 and round % outage_every == 0) {
            try emit(t, i, "{\"event\":\"disconnected\"}");
            try t.sleep(.fromMilliseconds(@intCast(outage_ms)));
            try emit(t, i, "{\"event\":\"connected\"}");
        }
        try t.sleep(.fromMilliseconds(@intCast(interval)));
    }
}

// --- tcp-frames ------------------------------------------------------------------------

const TcpOut = struct {
    w: *Io.Writer,
    lines: bool,
    fn write(o: TcpOut, m: []const u8) anyerror!void {
        var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer a.deinit();
        const bytes = try payloadOf(a.allocator(), m);
        if (o.lines) {
            try o.w.writeAll(bytes);
            try o.w.writeByte('\n');
        } else {
            try o.w.writeInt(u32, @intCast(bytes.len), .big);
            try o.w.writeAll(bytes);
        }
        try o.w.flush();
    }
};

fn tcpFrames(t: *host.TaskCtx, i: usize) !void {
    const io = t.io;
    const lines = !std.mem.eql(u8, cfgStr(i, "framing", "lines"), "length");
    const stale: u64 = @intCast(@max(0, cfgInt(i, "stale_ms", 0)));
    const s = try connect(t, cfgStr(i, "host", "127.0.0.1"), @intCast(cfgInt(i, "port", 0)), .fromSeconds(5));
    defer s.close(io);
    var rbuf: [64 << 10]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    var writer = s.writer(io, &wbuf);
    const hello = cfgStr(i, "hello", "");
    if (hello.len > 0) {
        try writer.interface.writeAll(hello);
        try writer.interface.flush();
    }
    try emit(t, i, "{\"event\":\"connected\"}");
    defer emit(t, i, "{\"event\":\"disconnected\"}") catch {};
    var out = try io.concurrent(Writer(TcpOut, TcpOut.write, null).loop, .{ t, i, TcpOut{ .w = &writer.interface, .lines = lines } });
    defer out.cancel(io) catch {};
    while (true) {
        const frame = if (stale > 0)
            try within(t, .fromMilliseconds(@intCast(stale)), readFrame, .{ &reader.interface, lines })
        else
            try readFrame(&reader.interface, lines);
        try emit(t, i, try messageEvent(t.arena(), frame, ""));
        t.turn();
    }
}

fn readFrame(r: *Io.Reader, lines: bool) anyerror![]const u8 {
    if (lines) return std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
    const n = try r.takeInt(u32, .big);
    return r.take(n);
}

// --- websocket-json --------------------------------------------------------------------

const Url = struct { host: []const u8, port: u16, path: []const u8 };

fn parseUrl(url: []const u8, scheme: []const u8, default_port: u16) !Url {
    if (!std.mem.startsWith(u8, url, scheme)) return error.BadUrl;
    const rest = url[scheme.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const hostport = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c|
        return .{ .host = hostport[0..c], .port = try std.fmt.parseInt(u16, hostport[c + 1 ..], 10), .path = path };
    return .{ .host = hostport, .port = default_port, .path = path };
}

const WsOut = struct {
    w: *Io.Writer,
    mutex: *Io.Mutex,
    io: Io,
    fn write(o: WsOut, m: []const u8) anyerror!void {
        var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer a.deinit();
        try o.frame(0x1, try payloadOf(a.allocator(), m));
    }
    /// A masked client frame (RFC 6455 section 5.3).
    fn frame(o: WsOut, opcode: u8, payload: []const u8) !void {
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        try o.w.writeByte(0x80 | opcode);
        if (payload.len < 126) {
            try o.w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= 0xffff) {
            try o.w.writeByte(0x80 | 126);
            try o.w.writeInt(u16, @intCast(payload.len), .big);
        } else {
            try o.w.writeByte(0x80 | 127);
            try o.w.writeInt(u64, payload.len, .big);
        }
        var mask: [4]u8 = undefined;
        o.io.random(&mask);
        try o.w.writeAll(&mask);
        for (payload, 0..) |b, k| try o.w.writeByte(b ^ mask[k % 4]);
        try o.w.flush();
    }
};

fn websocketJson(t: *host.TaskCtx, i: usize) !void {
    const io = t.io;
    const url = try parseUrl(cfgStr(i, "url", ""), "ws://", 80);
    const s = try connect(t, url.host, url.port, .fromSeconds(5));
    defer s.close(io);
    var rbuf: [64 << 10]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    var writer = s.writer(io, &wbuf);
    var key_raw: [16]u8 = undefined;
    io.random(&key_raw);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &key_raw);
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{ url.path, url.host, url.port, &key });
    try writer.interface.flush();
    const status = try reader.interface.takeDelimiterInclusive('\n');
    if (std.mem.indexOf(u8, status, " 101 ") == null) return error.WebSocketRefused;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.trimEnd(u8, line, "\r\n").len == 0) break;
    }
    var mutex: Io.Mutex = .init;
    const out_ctx: WsOut = .{ .w = &writer.interface, .mutex = &mutex, .io = io };
    try emit(t, i, "{\"event\":\"connected\"}");
    defer emit(t, i, "{\"event\":\"disconnected\"}") catch {};
    var out = try io.concurrent(Writer(WsOut, WsOut.write, null).loop, .{ t, i, out_ctx });
    defer out.cancel(io) catch {};
    const r = &reader.interface;
    while (true) {
        const b0 = try r.takeByte();
        const b1 = try r.takeByte();
        var n: u64 = b1 & 0x7f;
        if (n == 126) n = try r.takeInt(u16, .big) else if (n == 127) n = try r.takeInt(u64, .big);
        var mask: ?[4]u8 = null;
        if (b1 & 0x80 != 0) mask = (try r.takeArray(4)).*;
        const data = try t.arena().dupe(u8, try r.take(@intCast(n)));
        if (mask) |mk| for (data, 0..) |*b, k| {
            b.* ^= mk[k % 4];
        };
        switch (b0 & 0x0f) {
            0x1 => try emit(t, i, try messageEvent(t.arena(), data, "")),
            0x8 => return error.Closed,
            0x9 => try out_ctx.frame(0xA, data),
            else => {},
        }
        t.turn();
    }
}

// --- http-poll -------------------------------------------------------------------------

fn httpPoll(t: *host.TaskCtx, i: usize) !void {
    const url = cfgStr(i, "url", "");
    const interval: u64 = @intCast(@max(1, cfgInt(i, "interval_ms", 1000)));
    var client: std.http.Client = .{ .allocator = t.gpa, .io = t.io };
    defer client.deinit();
    var up = false;
    defer if (up) emit(t, i, "{\"event\":\"disconnected\"}") catch {};
    while (true) {
        var body: Io.Writer.Allocating = .init(t.arena());
        const got = client.fetch(.{ .location = .{ .url = url }, .response_writer = &body.writer, .keep_alive = false });
        if (got) |res| {
            if (!up) try emit(t, i, "{\"event\":\"connected\"}");
            up = true;
            const extra = try std.fmt.allocPrint(t.arena(), ",\"status\":{d}", .{@intFromEnum(res.status)});
            try emit(t, i, try messageEvent(t.arena(), body.written(), extra));
        } else |err| {
            log.debug("source {s}: poll failed: {s}", .{ g_sources[i].name, @errorName(err) });
            if (up) try emit(t, i, "{\"event\":\"disconnected\"}");
            up = false;
        }
        for (try takeOutbox(i, t.arena())) |m| log.debug("source {s}: http-poll ignores {s}", .{ g_sources[i].name, m });
        t.turn();
        try t.sleep(.fromMilliseconds(@intCast(interval)));
    }
}

// --- mqtt ------------------------------------------------------------------------------

/// MQTT 3.1.1 packets at QoS 0 (OASIS mqtt-v3.1.1, sections 2 and 3).
pub const Mqtt = struct {
    fn remaining(w: *Io.Writer, n: usize) !void {
        var x = n;
        while (true) {
            var b: u8 = @intCast(x % 128);
            x /= 128;
            if (x > 0) b |= 0x80;
            try w.writeByte(b);
            if (x == 0) break;
        }
    }

    fn string(w: *Io.Writer, s: []const u8) !void {
        try w.writeInt(u16, @intCast(s.len), .big);
        try w.writeAll(s);
    }

    pub fn connect(w: *Io.Writer, client_id: []const u8, keepalive_s: u16) !void {
        try w.writeByte(0x10);
        try remaining(w, 10 + 2 + client_id.len);
        try string(w, "MQTT");
        try w.writeByte(4); // protocol level 3.1.1
        try w.writeByte(0x02); // clean session
        try w.writeInt(u16, keepalive_s, .big);
        try string(w, client_id);
        try w.flush();
    }

    pub fn subscribe(w: *Io.Writer, id: u16, filter: []const u8) !void {
        try w.writeByte(0x82);
        try remaining(w, 2 + 2 + filter.len + 1);
        try w.writeInt(u16, id, .big);
        try string(w, filter);
        try w.writeByte(0); // QoS 0
        try w.flush();
    }

    pub fn publish(w: *Io.Writer, topic: []const u8, payload: []const u8) !void {
        try w.writeByte(0x30);
        try remaining(w, 2 + topic.len + payload.len);
        try string(w, topic);
        try w.writeAll(payload);
        try w.flush();
    }

    pub fn ping(w: *Io.Writer) !void {
        try w.writeAll(&.{ 0xC0, 0 });
        try w.flush();
    }

    pub const Packet = struct { kind: u8, flags: u8, body: []const u8 };

    pub fn read(r: *Io.Reader) !Packet {
        const head = try r.takeByte();
        var n: usize = 0;
        var mult: usize = 1;
        for (0..4) |_| {
            const b = try r.takeByte();
            n += (b & 0x7f) * mult;
            if (b & 0x80 == 0) break;
            mult *= 128;
        } else return error.BadPacket;
        return .{ .kind = head >> 4, .flags = head & 0x0f, .body = try r.take(n) };
    }

    /// A PUBLISH packet's topic and payload (QoS 1 and 2 carry a packet id first).
    pub fn published(p: Packet) !struct { topic: []const u8, payload: []const u8 } {
        if (p.body.len < 2) return error.BadPacket;
        const tl = std.mem.readInt(u16, p.body[0..2], .big);
        if (p.body.len < 2 + tl) return error.BadPacket;
        const id_len: usize = if ((p.flags >> 1) & 3 > 0) 2 else 0;
        if (p.body.len < 2 + tl + id_len) return error.BadPacket;
        return .{ .topic = p.body[2 .. 2 + tl], .payload = p.body[2 + tl + id_len ..] };
    }
};

const MqttOut = struct {
    w: *Io.Writer,
    mutex: *Io.Mutex,
    io: Io,
    keepalive_ns: i96,
    last: *i96,
    fn write(o: MqttOut, m: []const u8) anyerror!void {
        var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer a.deinit();
        const msg = std.json.parseFromSliceLeaky(struct { topic: []const u8, payload: std.json.Value }, a.allocator(), m, .{ .ignore_unknown_fields = true }) catch {
            log.warn("mqtt: a sent message needs {{topic, payload}}: {s}", .{m});
            return;
        };
        const bytes = if (msg.payload == .string) msg.payload.string else try std.json.Stringify.valueAlloc(a.allocator(), msg.payload, .{});
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        try Mqtt.publish(o.w, msg.topic, bytes);
        o.last.* = Io.Clock.awake.now(o.io).nanoseconds;
    }
    fn idle(o: MqttOut) anyerror!void {
        const now = Io.Clock.awake.now(o.io).nanoseconds;
        if (now - o.last.* < @divFloor(o.keepalive_ns, 2)) return;
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        try Mqtt.ping(o.w);
        o.last.* = now;
    }
};

fn mqtt(t: *host.TaskCtx, i: usize) !void {
    const io = t.io;
    const s = try connect(t, cfgStr(i, "host", "127.0.0.1"), @intCast(cfgInt(i, "port", 1883)), .fromSeconds(5));
    defer s.close(io);
    var rbuf: [64 << 10]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    var writer = s.writer(io, &wbuf);
    const keepalive: u16 = @intCast(std.math.clamp(cfgInt(i, "keepalive_s", 30), 1, 65535));
    const client_id = cfgStr(i, "client_id", g_sources[i].name);
    try Mqtt.connect(&writer.interface, client_id, keepalive);
    const ack = try within(t, .fromSeconds(5), Mqtt.read, .{&reader.interface});
    if (ack.kind != 2 or ack.body.len < 2 or ack.body[1] != 0) return error.MqttRefused;
    for (cfgList(i, "subscribe"), 1..) |f, id| if (f == .string) try Mqtt.subscribe(&writer.interface, @intCast(id), f.string);
    var mutex: Io.Mutex = .init;
    var last: i96 = Io.Clock.awake.now(io).nanoseconds;
    const out_ctx: MqttOut = .{ .w = &writer.interface, .mutex = &mutex, .io = io, .keepalive_ns = @as(i96, keepalive) * std.time.ns_per_s, .last = &last };
    try emit(t, i, "{\"event\":\"connected\"}");
    defer emit(t, i, "{\"event\":\"disconnected\"}") catch {};
    var out = try io.concurrent(Writer(MqttOut, MqttOut.write, MqttOut.idle).loop, .{ t, i, out_ctx });
    defer out.cancel(io) catch {};
    while (true) {
        // A broker answers a ping within the keepalive; nothing for 1.5 keepalives is a dead link.
        const p = try within(t, .fromMilliseconds(@as(i64, keepalive) * 1500), Mqtt.read, .{&reader.interface});
        if (p.kind == 3) {
            const pub_ = try Mqtt.published(p);
            const extra = try std.fmt.allocPrint(t.arena(), ",\"topic\":{f}", .{std.json.fmt(pub_.topic, .{})});
            try emit(t, i, try messageEvent(t.arena(), pub_.payload, extra));
        }
        t.turn();
    }
}

// --- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "mqtt packets: connect, subscribe, publish and reading one back" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try Mqtt.connect(&w, "galdr", 30);
    try testing.expectEqualSlices(u8, &.{ 0x10, 17, 0, 4, 'M', 'Q', 'T', 'T', 4, 2, 0, 30, 0, 5, 'g', 'a', 'l', 'd', 'r' }, w.buffered());
    w = .fixed(&buf);
    try Mqtt.subscribe(&w, 1, "q/#");
    try testing.expectEqualSlices(u8, &.{ 0x82, 8, 0, 1, 0, 3, 'q', '/', '#', 0 }, w.buffered());
    w = .fixed(&buf);
    try Mqtt.publish(&w, "q/A", "{\"x\":1}");
    var r: Io.Reader = .fixed(w.buffered());
    const p = try Mqtt.read(&r);
    try testing.expectEqual(@as(u8, 3), p.kind);
    const got = try Mqtt.published(p);
    try testing.expectEqualStrings("q/A", got.topic);
    try testing.expectEqualStrings("{\"x\":1}", got.payload);
    // A long payload needs a two-byte remaining length.
    w = .fixed(&buf);
    try Mqtt.publish(&w, "t", &@as([200]u8, @splat('x')));
    r = .fixed(w.buffered());
    try testing.expectEqual(@as(usize, 200), (try Mqtt.published(try Mqtt.read(&r))).payload.len);
}

test "message events: JSON stays JSON, other text becomes a string" {
    const a = testing.allocator;
    const j = try messageEvent(a, "{\"a\":1}", ",\"topic\":\"t\"");
    defer a.free(j);
    try testing.expectEqualStrings("{\"event\":\"message\",\"topic\":\"t\",\"data\":{\"a\":1}}", j);
    const s = try messageEvent(a, "hello \"x\"", "");
    defer a.free(s);
    try testing.expectEqualStrings("{\"event\":\"message\",\"data\":\"hello \\\"x\\\"\"}", s);
}

test "urls" {
    const u = try parseUrl("ws://127.0.0.1:9200/stream", "ws://", 80);
    try testing.expectEqualStrings("127.0.0.1", u.host);
    try testing.expectEqual(@as(u16, 9200), u.port);
    try testing.expectEqualStrings("/stream", u.path);
    try testing.expectEqualStrings("/", (try parseUrl("ws://h", "ws://", 80)).path);
}

const fake_rt = struct {
    fn load(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8, event: []const u8) error{OutOfMemory}![]const u8 {
        if (std.mem.indexOf(u8, event, "\"A\"") != null) return arena.dupe(u8, "{\"ok\":true,\"queries\":[{\"kind\":\"by_id\",\"key\":\"quote\",\"table\":\"quote\",\"id\":\"A\"}]}");
        return arena.dupe(u8, "{\"ok\":true,\"queries\":[]}");
    }
    fn ingest(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8, event: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8 {
        if (std.mem.indexOf(u8, event, "\"bad\"") != null) return arena.dupe(u8, "{\"ok\":true,\"effects\":[{\"kind\":\"insert\",\"table\":\"t\",\"id\":\"x\",\"fields\":{}}]}");
        if (std.mem.indexOf(u8, event, "\"A\"") == null) return arena.dupe(u8, "{\"ok\":true,\"effects\":[{\"kind\":\"send\",\"source\":\"feed\",\"message\":{\"hi\":1}}]}");
        // Count the quote's updates: loaded.quote is Ok(row) after the first.
        const n: u32 = if (std.mem.indexOf(u8, loaded, "\"n\":1") != null) 2 else 1;
        return std.fmt.allocPrint(arena, "{{\"ok\":true,\"effects\":[{{\"kind\":\"put\",\"table\":\"quote\",\"id\":\"A\",\"fields\":{{\"n\":{d}}}}},{{\"kind\":\"publish\",\"topic\":\"quote:A\",\"key\":\"A\",\"message\":{{\"n\":{d}}}}}]}}", .{ n, n });
    }
};

test "ingest: loads, puts in memory, publishes, sends, records; a bad effect writes nothing" {
    testing.log_level = .err; // the bad effect logs a warning
    var store = try host.Store.open(":memory:");
    defer store.close();
    store.markMemory("quote");
    const io = testing.io;
    var hub: host.live.Hub = .init(io, testing.allocator, .{ .presence = false });
    defer hub.deinit();
    var box: host.live.Outbox = .{ .io = io, .gpa = testing.allocator };
    defer box.deinit();
    const c = try hub.join("", box.sink());
    defer hub.leave(c);
    try hub.subscribe(c, "quote:A");

    const infos = [_]Info{.{ .name = "feed", .adapter = .@"fake-ticks", .config = .null, .every_ms = 0, .memory = &.{"quote"} }};
    testing.allocator.free(try install(io, testing.allocator, &infos, .{ .load = fake_rt.load, .ingest = fake_rt.ingest }));
    defer reset();
    const feed: host.Feed = .{ .io = io, .gpa = testing.allocator, .store = &store, .hub = &hub };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try ingest(feed, arena, 0, "{\"event\":\"message\",\"data\":\"A\"}", 0);
    try ingest(feed, arena, 0, "{\"event\":\"message\",\"data\":\"A\"}", 0);
    try ingest(feed, arena, 0, "{\"event\":\"tick\"}", 0);
    try ingest(feed, arena, 0, "{\"event\":\"bad\"}", 0);
    try testing.expectEqualStrings("{\"n\":2}", (try feed.get(arena, "quote", "A")).?);
    try testing.expect(try feed.get(arena, "t", "x") == null);
    const got = box.take();
    defer {
        for (got) |m| testing.allocator.free(m);
        testing.allocator.free(got);
    }
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("{\"n\":2}", got[1]);
    const sent = try takeOutbox(0, arena);
    try testing.expectEqual(@as(usize, 1), sent.len);
    try testing.expectEqualStrings("{\"hi\":1}", sent[0]);
    const doc = (try document(arena, "feed")).?;
    try testing.expect(std.mem.indexOf(u8, doc, "\"events\":4,\"failures\":1") != null);
    try testing.expect(std.mem.indexOf(u8, doc, "rule source-effects") != null);
    try testing.expect(try document(arena, "nope") == null);
}

/// Runs adapter 0 of `config` (a JSON object, `{port}` filled in with a fresh
/// listener's) while `server` plays the other end; then cancels it and returns the
/// source's `/_agent/sources` document.
fn adapterRig(arena: std.mem.Allocator, adapter: Adapter, config_fmt: []const u8, server: *const fn (Io, Io.net.Stream) anyerror!void) ![]const u8 {
    const io = testing.io;
    var store = try host.Store.open(":memory:");
    defer store.close();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var cfg_buf: [256]u8 = undefined;
    const cfg_text = try std.mem.replaceOwned(u8, arena, config_fmt, "{port}", try std.fmt.bufPrint(&cfg_buf, "{d}", .{port}));
    const config = try std.json.parseFromSliceLeaky(std.json.Value, arena, cfg_text, .{});
    const infos = try arena.dupe(Info, &.{.{ .name = "src", .adapter = adapter, .config = config, .every_ms = 0, .memory = &.{} }});
    const empty = struct {
        fn load(_: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8) error{OutOfMemory}![]const u8 {
            return a.dupe(u8, "{\"ok\":true,\"queries\":[]}");
        }
        fn ingest(_: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) error{OutOfMemory}![]const u8 {
            return a.dupe(u8, "{\"ok\":true,\"effects\":[]}");
        }
    };
    testing.allocator.free(try install(io, testing.allocator, infos, .{ .load = empty.load, .ingest = empty.ingest }));
    try queue(0, "{\"x\":1}");
    var t: host.TaskCtx = .{ .io = io, .gpa = testing.allocator, .name = "src", .feed = .{ .io = io, .gpa = testing.allocator, .store = &store, .hub = null }, .arena_state = .init(testing.allocator) };
    defer t.arena_state.deinit();
    var task = try io.concurrent(runAdapter, .{ &t, 0 });
    const conn = try listener.accept(io);
    defer conn.close(io);
    try server(io, conn);
    // Let the adapter take what was sent, then stop it.
    for (0..200) |_| {
        if (g_states[0].events >= 3) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    task.cancel(io) catch {};
    return (try document(arena, "src")).?;
}

test "tcp-frames: a hello, then length frames in and out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    defer reset();
    const doc = try adapterRig(arena_state.allocator(), .@"tcp-frames", "{\"host\":\"127.0.0.1\",\"port\":{port},\"framing\":\"length\",\"hello\":\"API\\u0000\"}", struct {
        fn serve(io: Io, s: Io.net.Stream) anyerror!void {
            var rb: [256]u8 = undefined;
            var wb: [256]u8 = undefined;
            var r = s.reader(io, &rb);
            var w = s.writer(io, &wb);
            try testing.expectEqualStrings("API\x00", try r.interface.take(4));
            try w.interface.writeInt(u32, 5, .big);
            try w.interface.writeAll("15\x001\x00");
            try w.interface.flush();
            try testing.expectEqual(@as(u32, 7), try r.interface.takeInt(u32, .big));
            try testing.expectEqualStrings("{\"x\":1}", try r.interface.take(7));
        }
    }.serve);
    try testing.expect(std.mem.indexOf(u8, doc, "\"data\":\"15\\u00001\\u0000\"") != null);
}

test "tcp-frames: lines in, a line out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    defer reset();
    const doc = try adapterRig(arena_state.allocator(), .@"tcp-frames", "{\"host\":\"127.0.0.1\",\"port\":{port}}", struct {
        fn serve(io: Io, s: Io.net.Stream) anyerror!void {
            var rb: [256]u8 = undefined;
            var wb: [256]u8 = undefined;
            var r = s.reader(io, &rb);
            var w = s.writer(io, &wb);
            try w.interface.writeAll("{\"a\":1}\nplain\n");
            try w.interface.flush();
            try testing.expectEqualStrings("{\"x\":1}\n", try r.interface.takeDelimiterInclusive('\n'));
        }
    }.serve);
    try testing.expect(std.mem.indexOf(u8, doc, "\"data\":{\"a\":1}") != null);
    try testing.expect(std.mem.indexOf(u8, doc, "\"data\":\"plain\"") != null);
}

test "websocket-json: a text frame in, a masked frame out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    defer reset();
    const doc = try adapterRig(arena_state.allocator(), .@"websocket-json", "{\"url\":\"ws://127.0.0.1:{port}/feed\"}", struct {
        fn serve(io: Io, s: Io.net.Stream) anyerror!void {
            var rb: [1024]u8 = undefined;
            var wb: [256]u8 = undefined;
            var r = s.reader(io, &rb);
            var w = s.writer(io, &wb);
            try testing.expect(std.mem.startsWith(u8, try r.interface.takeDelimiterInclusive('\n'), "GET /feed HTTP/1.1"));
            while (std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n").len > 0) {}
            try w.interface.writeAll("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n");
            try w.interface.writeAll(&.{ 0x81, 7 });
            try w.interface.writeAll("{\"b\":2}");
            try w.interface.flush();
            const head = try r.interface.takeArray(2);
            try testing.expectEqual(@as(u8, 0x81), head[0]);
            try testing.expectEqual(@as(u8, 0x80 | 7), head[1]);
            const mask = (try r.interface.takeArray(4)).*;
            const body = try r.interface.take(7);
            for (body, 0..) |*b, k| b.* ^= mask[k % 4];
            try testing.expectEqualStrings("{\"x\":1}", body);
        }
    }.serve);
    try testing.expect(std.mem.indexOf(u8, doc, "\"data\":{\"b\":2}") != null);
}

test "http-poll: the body and the status" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    defer reset();
    const doc = try adapterRig(arena_state.allocator(), .@"http-poll", "{\"url\":\"http://127.0.0.1:{port}/status\",\"interval_ms\":5000}", struct {
        fn serve(io: Io, s: Io.net.Stream) anyerror!void {
            var rb: [1024]u8 = undefined;
            var wb: [256]u8 = undefined;
            var r = s.reader(io, &rb);
            var w = s.writer(io, &wb);
            try testing.expect(std.mem.startsWith(u8, try r.interface.takeDelimiterInclusive('\n'), "GET /status HTTP/1.1"));
            while (std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n").len > 0) {}
            try w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"c\":3}");
            try w.interface.flush();
        }
    }.serve);
    try testing.expect(std.mem.indexOf(u8, doc, "\"status\":200,\"data\":{\"c\":3}") != null);
}
