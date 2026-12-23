//! `<app> sim <scenario.json>...`: the whole stack in a simulated world.
//!
//! norn runs this binary's own server (bifrost's std.Io transport, the app's real Roc
//! `load` and `decide`) on host `srv`, and clients on hosts `c0`, `c1`, ... that work
//! through the scenario's steps as agents would: one `Idempotency-Key` per call, and a
//! retry after a reset, a timeout or a lost answer. Meanwhile links are cut, swarm faults
//! run and the server is killed and restarted on its database. One seed is one execution.
//!
//! The scenario says what to call; what must hold comes from the agent contract:
//! - every call gets its expected answer in the end, and never a 5xx;
//! - sending a finished call again answers with the same `data`;
//! - the records left are the ones a calm run leaves, no more and no fewer;
//! - the same seed gives the same trace hash.
//!
//! SQLite does its own I/O, which norn cannot see, so the database is in memory and
//! outlives the server (`Store.afterCrash`): kills are simulated, power loss is not.
//! The scenario format is in docs/simulation.md.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const json = std.json;
const Allocator = std.mem.Allocator;
const bifrost_host = @import("bifrost_host");
const norn = @import("norn");

/// Makes one operator's call (`<app> call`) on `store`, before any server runs; returns the
/// envelope.
pub const CallFn = *const fn (io: Io, arena: Allocator, store: *bifrost_host.Store, op: []const u8, key: []const u8, body: []const u8) []const u8;

/// Starts the app's server on `io` and `store`; returns only when it stops.
pub const ServerFn = *const fn (init: std.process.Init, store: *bifrost_host.Store) anyerror!void;

pub const max_clients = 8;
const client_hosts: [max_clients][]const u8 = .{ "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7" };
const port = 8080;
/// A client gives up on an attempt after this long and retries.
const attempt_timeout_ms = 500;
/// Seeds that run twice to compare trace hashes.
const twice = 5;

pub const Step = struct {
    op: []const u8,
    input: json.Value = .{ .object = .empty },
    /// A bearer credential to call with, usually `"${member.token}"`.
    auth: []const u8 = "",
    /// Wait this long first, on the simulated clock: for what a scheduled op does by itself.
    after_ms: u32 = 0,
    /// Name later steps use for this step's `data`: `"${name.field}"`.
    as: []const u8 = "",
    /// The domain or framework error code this call must end with, instead of ok.
    @"error": []const u8 = "",
    /// Members `data` must have, with these values.
    expect: json.Value = .null,
    /// Members of `data` that must be arrays of these lengths.
    count: json.Value = .null,
};

pub const Scenario = struct {
    doc: []const u8 = "",
    /// Clients working at the same time.
    clients: u32 = 3,
    /// How often each client works through `steps`.
    rounds: u32 = 4,
    /// Calls an operator makes before the server starts, as `<app> call` does: the only way
    /// to operator ops. Every other step can use their answers.
    setup: []const Step = &.{},
    steps: []const Step,
    /// Calls made once, after every client is done and the network is healed.
    finally: []const Step = &.{},
};

pub const Options = struct {
    seeds: norn.Seeds = .{ .count = 100 },
    faults: norn.Faults = .swarm,
    /// Kill and restart the server.
    kill: bool = true,
    /// Plant a client bug: a new key for every attempt. The simulation must then fail.
    new_keys: bool = false,
    /// Where the events of every run go, as text.
    trace: ?*Io.Writer = null,
};

/// A keyed call that ended ok, to send again at the end.
const Done = struct { op: []const u8, auth: []const u8, key: []const u8, body: []const u8, data: []const u8 };

const Run = struct {
    arena: Allocator,
    scenario: *const Scenario,
    keyed: *const fn (op: []const u8) bool,
    server: ServerFn,
    call: CallFn,
    options: Options,
    store: *bifrost_host.Store,
    /// The answers of `setup`.
    vars: Vars = .empty,
    done: [max_clients]std.ArrayList(Done) = @splat(.empty),
    heard: usize = 0,
    attempts: usize = 0,
    retries: usize = 0,
    cuts: usize = 0,
    kills: usize = 0,
    violation: ?[]const u8 = null,

    fn violate(r: *Run, comptime fmt: []const u8, args: anytype) error{ContractViolated} {
        if (r.violation == null) r.violation = std.fmt.allocPrint(r.arena, fmt, args) catch "out of memory";
        return error.ContractViolated;
    }
};

/// The run in progress. Tasks of a norn world are plain functions, and one world runs at
/// a time on one thread.
var current: *Run = undefined;

// --- the scenario file -------------------------------------------------------------------

pub const ParseError = error{ InvalidScenario, OutOfMemory };

/// Parse a scenario file. Everything is allocated from `arena`.
pub fn parse(arena: Allocator, text: []const u8) ParseError!Scenario {
    const s = json.parseFromSliceLeaky(Scenario, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.err("sim: not a scenario ({s}); see docs/simulation.md", .{@errorName(err)});
            return error.InvalidScenario;
        },
    };
    if (s.clients == 0 or s.clients > max_clients or s.rounds == 0 or s.steps.len == 0) {
        std.log.err("sim: a scenario needs 1 to {d} clients, 1 or more rounds and at least one step", .{max_clients});
        return error.InvalidScenario;
    }
    return s;
}

const RenderError = error{ UnknownVariable, WriteFailed, OutOfMemory };

/// Names a template can use: numbers such as `client`, and the `data` of earlier steps.
const Vars = std.StringArrayHashMapUnmanaged(json.Value);

/// `template` as JSON text with every `${path}` filled in. A string that is only
/// `"${path}"` becomes the value itself; inside a longer string it becomes text.
fn render(arena: Allocator, template: json.Value, vars: *const Vars) RenderError![]u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    try renderInto(arena, &aw.writer, template, vars);
    return aw.toOwnedSlice();
}

fn renderInto(arena: Allocator, w: *Io.Writer, v: json.Value, vars: *const Vars) RenderError!void {
    switch (v) {
        .object => |o| {
            try w.writeByte('{');
            for (o.keys(), o.values(), 0..) |k, member, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{f}:", .{json.fmt(k, .{})});
                try renderInto(arena, w, member, vars);
            }
            try w.writeByte('}');
        },
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try renderInto(arena, w, item, vars);
            }
            try w.writeByte(']');
        },
        .string => |s| {
            if (std.mem.startsWith(u8, s, "${") and std.mem.indexOfScalar(u8, s, '}') == s.len - 1)
                return w.print("{f}", .{json.fmt(try lookup(s[2 .. s.len - 1], vars), .{})});
            var text: std.ArrayList(u8) = .empty;
            var rest = s;
            while (std.mem.indexOf(u8, rest, "${")) |at| {
                const end = std.mem.indexOfScalarPos(u8, rest, at, '}') orelse break;
                try text.appendSlice(arena, rest[0..at]);
                switch (try lookup(rest[at + 2 .. end], vars)) {
                    .string => |x| try text.appendSlice(arena, x),
                    else => |x| try text.appendSlice(arena, try std.fmt.allocPrint(arena, "{f}", .{json.fmt(x, .{})})),
                }
                rest = rest[end + 1 ..];
            }
            try text.appendSlice(arena, rest);
            try w.print("{f}", .{json.fmt(text.items, .{})});
        },
        else => try w.print("{f}", .{json.fmt(v, .{})}),
    }
}

/// `customer.customer_id`: a name, then members of its value.
fn lookup(path: []const u8, vars: *const Vars) error{UnknownVariable}!json.Value {
    var it = std.mem.splitScalar(u8, path, '.');
    var v = vars.get(it.first()) orelse return error.UnknownVariable;
    while (it.next()) |name| {
        if (v != .object) return error.UnknownVariable;
        v = v.object.get(name) orelse return error.UnknownVariable;
    }
    return v;
}

fn textOf(arena: Allocator, v: json.Value) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{json.fmt(v, .{})});
}

// --- clients -----------------------------------------------------------------------------

const Answer = struct { ok: bool, code: []const u8 = "", data: json.Value = .null };

const Client = struct {
    io: Io,
    arena: Allocator,
    hc: http.Client,
    /// The `Authorization` header of the current step's calls, or "".
    authorization: []const u8 = "",

    /// Make one call until it has a final answer, as an agent would: the same key and
    /// body after every attempt that got none.
    fn call(c: *Client, op: []const u8, key: []const u8, body: []const u8) !Answer {
        const r = current;
        const path = try std.fmt.allocPrint(c.arena, "/op/{s}", .{op});
        var backoff: i64 = 50;
        var tries: usize = 0;
        while (true) : (tries += 1) {
            r.attempts += 1;
            if (tries > 0) r.retries += 1;
            const k = if (r.options.new_keys and key.len > 0) try std.fmt.allocPrint(c.arena, "{s}-try{d}", .{ key, tries }) else key;
            if (try c.attempt(.POST, path, k, body)) |reply| {
                const env = try c.envelope(op, reply);
                if (env.object.get("job")) |job| if (job == .string) return c.follow(op, job.string);
                return answerOf(op, env);
            }
            try c.io.sleep(.fromMilliseconds(backoff), .awake);
            backoff = @min(backoff * 2, 2000);
        }
    }

    /// Poll a job's document until it ends; its `response` is the call's answer.
    fn follow(c: *Client, op: []const u8, url: []const u8) !Answer {
        while (true) {
            try c.io.sleep(.fromMilliseconds(100), .awake);
            const reply = try c.attempt(.GET, url, "", "") orelse continue;
            const doc = try c.envelope(op, reply);
            const status = doc.object.get("status") orelse return current.violate("{s}: a job document without a status: {s}", .{ op, reply.body });
            if (status != .string) return current.violate("{s}: a job document without a status: {s}", .{ op, reply.body });
            if (std.mem.eql(u8, status.string, "cancelled")) return current.violate("{s}: its job was cancelled", .{op});
            const response = doc.object.get("response") orelse continue;
            if (response != .object) return current.violate("{s}: its job has no response: {s}", .{ op, reply.body });
            return answerOf(op, response);
        }
    }

    fn envelope(c: *Client, op: []const u8, reply: Reply) !json.Value {
        if (reply.status >= 500) return current.violate("{s} answered {d}: {s}", .{ op, reply.status, reply.body });
        const v = json.parseFromSliceLeaky(json.Value, c.arena, reply.body, .{ .allocate = .alloc_always }) catch
            return current.violate("{s} answered {d} without JSON: {s}", .{ op, reply.status, reply.body });
        if (v != .object) return current.violate("{s} answered {d} without an envelope: {s}", .{ op, reply.status, reply.body });
        return v;
    }

    const Reply = struct { status: u16, body: []const u8 };

    /// One request, given up (canceled) after `attempt_timeout_ms`; null when it has no
    /// answer.
    fn attempt(c: *Client, method: http.Method, path: []const u8, key: []const u8, body: []const u8) !?Reply {
        const U = union(enum) { reply: anyerror!Reply, timeout: Io.Cancelable!void };
        var buf: [2]U = undefined;
        var sel: Io.Select(U) = .init(c.io, &buf);
        sel.concurrent(.reply, send, .{ c, method, path, key, body }) catch return null;
        sel.concurrent(.timeout, Io.sleep, .{ c.io, .fromMilliseconds(attempt_timeout_ms), .awake }) catch {
            sel.cancelDiscard();
            return null;
        };
        const first = sel.await() catch |err| {
            sel.cancelDiscard();
            return err;
        };
        sel.cancelDiscard();
        return switch (first) {
            .reply => |reply| reply catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| e,
                else => null,
            },
            .timeout => null,
        };
    }

    /// Through the request API, never reusing a connection after an error: `fetch` and
    /// reuse hit std bugs norn found (norn's src/sim/http.zig).
    fn send(c: *Client, method: http.Method, path: []const u8, key: []const u8, body: []const u8) anyerror!Reply {
        const uri = try std.Uri.parse(try std.fmt.allocPrint(c.arena, "http://srv:{d}{s}", .{ port, path }));
        const extra: []const http.Header = if (key.len > 0) &.{.{ .name = "Idempotency-Key", .value = key }} else &.{};
        const authorization: http.Client.Request.Headers.Value = if (c.authorization.len > 0) .{ .override = c.authorization } else .omit;
        var req = try c.hc.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .content_type = .{ .override = "application/json" }, .authorization = authorization },
            .extra_headers = extra,
        });
        defer req.deinit();
        errdefer if (req.connection) |conn| {
            conn.closing = true;
        };
        if (method == .GET) try req.sendBodiless() else try req.sendBodyComplete(try c.arena.dupe(u8, body));
        var res = try req.receiveHead(&.{});
        var tbuf: [256]u8 = undefined;
        const text = try res.reader(&tbuf).allocRemaining(c.arena, .limited(4 << 20));
        return .{ .status = @backingInt(res.head.status), .body = text };
    }

    fn authorize(c: *Client, step: *const Step, vars: *const Vars) !void {
        c.authorization = "";
        if (step.auth.len == 0) return;
        const text = render(c.arena, .{ .string = step.auth }, vars) catch |err| return current.violate("{s}: cannot fill in `auth` ({s})", .{ step.op, @errorName(err) });
        const token = json.parseFromSliceLeaky([]const u8, c.arena, text, .{}) catch return current.violate("{s}: `auth` is not a string: {s}", .{ step.op, text });
        c.authorization = try std.fmt.allocPrint(c.arena, "Bearer {s}", .{token});
    }

    /// Make `step`'s call and check its answer. Returns the body sent and the answer.
    fn play(c: *Client, step: *const Step, vars: *const Vars, key: []const u8) !struct { []const u8, Answer } {
        const r = current;
        if (step.after_ms > 0) try c.io.sleep(.fromMilliseconds(step.after_ms), .awake);
        const body = render(c.arena, step.input, vars) catch |err| return r.violate("{s}: cannot fill in `input` ({s})", .{ step.op, @errorName(err) });
        try c.authorize(step, vars);
        const a = try c.call(step.op, key, body);
        if (step.@"error".len > 0) {
            if (a.ok or !std.mem.eql(u8, a.code, step.@"error"))
                return r.violate("{s} {s}: expected error {s}, got {s}", .{ step.op, body, step.@"error", if (a.ok) "ok" else a.code });
            return .{ body, a };
        }
        if (!a.ok) return r.violate("{s} {s}: got error {s}", .{ step.op, body, a.code });
        if (step.expect == .object) for (step.expect.object.keys(), step.expect.object.values()) |name, template| {
            const want = render(c.arena, template, vars) catch |err| return r.violate("{s}: cannot fill in `expect` ({s})", .{ step.op, @errorName(err) });
            const got = if (a.data == .object) a.data.object.get(name) else null;
            const text = if (got) |g| try textOf(c.arena, g) else "nothing";
            if (!std.mem.eql(u8, want, text)) return r.violate("{s} {s}: expected {s} = {s}, got {s}", .{ step.op, body, name, want, text });
        };
        if (step.count == .object) for (step.count.object.keys(), step.count.object.values()) |name, template| {
            const want = render(c.arena, template, vars) catch |err| return r.violate("{s}: cannot fill in `count` ({s})", .{ step.op, @errorName(err) });
            const got = if (a.data == .object) a.data.object.get(name) else null;
            const len = if (got) |g| (if (g == .array) g.array.items.len else null) else null;
            const text = if (len) |n| try std.fmt.allocPrint(c.arena, "{d}", .{n}) else "no array";
            if (!std.mem.eql(u8, want, text)) return r.violate("{s} {s}: expected {s} items in {s}, got {s}", .{ step.op, body, want, name, text });
        };
        return .{ body, a };
    }
};

fn answerOf(op: []const u8, env: json.Value) error{ContractViolated}!Answer {
    const ok = env.object.get("ok") orelse return current.violate("{s}: an envelope without `ok`", .{op});
    if (ok == .bool and ok.bool) return .{ .ok = true, .data = env.object.get("data") orelse .null };
    const e = env.object.get("error") orelse return current.violate("{s}: a failed envelope without `error`", .{op});
    if (e != .object) return current.violate("{s}: `error` is not an object", .{op});
    const code = e.object.get("code") orelse return current.violate("{s}: an error without a code", .{op});
    return .{ .ok = false, .code = if (code == .string) code.string else "" };
}

fn number(n: usize) json.Value {
    return .{ .integer = @intCast(n) };
}

/// A client that stops on a violation returns normally: the run reports it.
fn clientMain(init: std.process.Init) !void {
    clientWork(init) catch |err| switch (err) {
        error.ContractViolated => {},
        else => return err,
    };
}

fn clientWork(init: std.process.Init) !void {
    const r = current;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const id = try std.fmt.parseInt(usize, args[1], 10);
    var c: Client = .{ .io = init.io, .arena = init.arena.allocator(), .hc = .{ .allocator = init.gpa, .io = init.io } };
    defer c.hc.deinit();
    for (0..r.scenario.rounds) |round| {
        var vars = try r.vars.clone(c.arena);
        try vars.put(c.arena, "client", number(id));
        try vars.put(c.arena, "round", number(round));
        for (r.scenario.steps, 0..) |*step, i| {
            // Think time, so calls are still being made when the faults come.
            var think: [1]u8 = undefined;
            c.io.random(&think);
            try c.io.sleep(.fromMilliseconds(20 + @as(i64, think[0] / 2)), .awake);
            const keyed = r.keyed(step.op);
            const key = if (keyed) try std.fmt.allocPrint(c.arena, "sim-c{d}-r{d}-s{d}", .{ id, round, i }) else "";
            const body, const a = try c.play(step, &vars, key);
            if (keyed and a.ok) {
                // The run outlives this process, so the record of it is not on its arena.
                try r.done[id].append(r.arena, .{
                    .op = step.op,
                    .auth = try r.arena.dupe(u8, c.authorization),
                    .key = try r.arena.dupe(u8, key),
                    .body = try r.arena.dupe(u8, body),
                    .data = try textOf(r.arena, a.data),
                });
                r.heard += 1;
            }
            if (step.as.len > 0) try vars.put(c.arena, step.as, a.data);
        }
    }
}

/// Runs last, on a healed network: every finished call again, then `finally`.
fn checkMain(init: std.process.Init) !void {
    check(init) catch |err| switch (err) {
        error.ContractViolated => {},
        else => return err,
    };
}

fn check(init: std.process.Init) !void {
    const r = current;
    var c: Client = .{ .io = init.io, .arena = init.arena.allocator(), .hc = .{ .allocator = init.gpa, .io = init.io } };
    defer c.hc.deinit();
    if (!r.options.new_keys) for (&r.done) |*list| for (list.items) |d| {
        c.authorization = d.auth;
        const a = try c.call(d.op, d.key, d.body);
        const data = if (a.ok) try textOf(c.arena, a.data) else a.code;
        if (!a.ok or !std.mem.eql(u8, data, d.data))
            return r.violate("{s} {s}: sent again with its key {s} it answers {s}, not {s}", .{ d.op, d.body, d.key, data, d.data });
    };
    var vars = try r.vars.clone(c.arena);
    try vars.put(c.arena, "clients", number(r.scenario.clients));
    try vars.put(c.arena, "rounds", number(r.scenario.rounds));
    try vars.put(c.arena, "total", number(r.scenario.clients * r.scenario.rounds));
    for (r.scenario.finally, 0..) |*step, i| {
        const key = if (r.keyed(step.op)) try std.fmt.allocPrint(c.arena, "sim-finally-{d}", .{i}) else "";
        _, const a = try c.play(step, &vars, key);
        if (step.as.len > 0) try vars.put(c.arena, step.as, a.data);
    }
}

/// `setup`, on a store no server has yet: a fixed clock and entropy, the same in every run.
fn setUp(r: *Run) !void {
    var sim: bifrost_host.Sim = .init(1);
    for (r.scenario.setup, 0..) |*step, i| {
        const body = render(r.arena, step.input, &r.vars) catch |err| return r.violate("{s}: cannot fill in `input` ({s})", .{ step.op, @errorName(err) });
        const key = try std.fmt.allocPrint(r.arena, "sim-setup-{d}", .{i});
        const text = r.call(sim.io(), r.arena, r.store, step.op, key, body);
        const env = json.parseFromSliceLeaky(json.Value, r.arena, text, .{ .allocate = .alloc_always }) catch return r.violate("{s}: no JSON: {s}", .{ step.op, text });
        if (env != .object) return r.violate("{s}: no envelope: {s}", .{ step.op, text });
        const a = try answerOf(step.op, env);
        if (!a.ok) return r.violate("{s} {s}: got error {s}", .{ step.op, body, a.code });
        if (step.as.len > 0) try r.vars.put(r.arena, step.as, a.data);
    }
}

fn serverMain(init: std.process.Init) !void {
    return current.server(init, current.store);
}

// --- one world ---------------------------------------------------------------------------

fn hosts(s: *const Scenario) []const []const u8 {
    return client_hosts[0..s.clients];
}

fn play(w: *norn.World, calm: bool) !void {
    const r = current;
    try setUp(r);
    try w.spawnMain("srv", serverMain, .{});
    for (hosts(r.scenario)) |h| try w.spawnMain(h, clientMain, .{ .args = &.{ "client", h[1..] } });
    if (!calm) try disturb(w);
    w.heal();
    try w.runUntil(clientsDone, .fromSeconds(600));
    if (r.violation != null) return error.ContractViolated;
    try w.spawnMain("chk", checkMain, .{});
    try w.runUntil(checkDone, .fromSeconds(600));
    if (r.violation != null) return error.ContractViolated;
}

/// Four disturbances while the clients work: a client cut off from the server, or the
/// server killed. Half of the kills come right after a commit whose answer is in flight,
/// with the clients cut off, so that the answer is lost and only a retry can tell.
fn disturb(w: *norn.World) !void {
    const r = current;
    var prng: std.Random.DefaultPrng = .init(w.seed());
    const rand = prng.random();
    const all = hosts(r.scenario);
    for (0..4) |_| {
        try w.runFor(.fromMilliseconds(rand.intRangeLessThan(i64, 20, 500)));
        if (clientsDone(w)) return;
        if (r.options.kill and rand.boolean()) {
            const unheard = rand.boolean();
            if (unheard) {
                w.runUntil(committedUnheard, .fromSeconds(2)) catch |err| switch (err) {
                    error.Timeout, error.Deadlock => {},
                    else => |e| return e,
                };
                try w.partition(all, &.{"srv"});
            }
            try w.crash("srv");
            try r.store.afterCrash();
            r.kills += 1;
            try w.runFor(.fromMilliseconds(rand.intRangeLessThan(i64, 0, 400)));
            try w.restartMain("srv", serverMain, .{});
            if (unheard) try w.unpartition(all, &.{"srv"});
        } else {
            const one = all[rand.uintLessThan(usize, all.len)..][0..1];
            try w.partition(one, &.{"srv"});
            r.cuts += 1;
            try w.runFor(.fromMilliseconds(rand.intRangeLessThan(i64, 100, 3000)));
            try w.unpartition(one, &.{"srv"});
        }
    }
}

fn clientsDone(w: *norn.World) bool {
    if (current.violation != null) return true;
    for (hosts(current.scenario)) |h| if (w.exitCode(h) == null) return false;
    return true;
}

fn checkDone(w: *norn.World) bool {
    return current.violation != null or w.exitCode("chk") != null;
}

/// The store holds the response of a keyed call that no client has heard.
fn committedUnheard() bool {
    var st = current.store.db.prepare("SELECT count(*) FROM idempotency WHERE status = 200") catch return false;
    defer st.deinit();
    if (!(st.step() catch return false)) return false;
    return st.int(0) > current.heard;
}

/// `table/id` of every record of the app, sorted. Tables named `_...` are the host's own
/// (`_seen`, when each caller was last here).
fn records(arena: Allocator, store: *bifrost_host.Store) ![]const []const u8 {
    var st = try store.db.prepare("SELECT tbl || '/' || id FROM records WHERE substr(tbl, 1, 1) <> '_' ORDER BY 1");
    defer st.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    while (try st.step()) try out.append(arena, (try st.text(arena, 0)) orelse "");
    return out.items;
}

/// The first record only one of the runs has.
fn firstDifference(r: *Run, calm: []const []const u8, got: []const []const u8) error{ContractViolated}!void {
    var i: usize = 0;
    var j: usize = 0;
    while (i < calm.len or j < got.len) {
        const order: std.math.Order = if (i == calm.len) .gt else if (j == got.len) .lt else std.mem.order(u8, calm[i], got[j]);
        switch (order) {
            .eq => {
                i += 1;
                j += 1;
            },
            .lt => return r.violate("{d} records instead of {d}: {s} is missing", .{ got.len, calm.len, calm[i] }),
            .gt => return r.violate("{d} records instead of {d}: {s} should not exist", .{ got.len, calm.len, got[j] }),
        }
    }
}

// --- the command -------------------------------------------------------------------------

pub const Summary = struct { seeds: u32, attempts: usize, retries: usize, cuts: usize, kills: usize, records: usize, digest: u64 };

/// Run `scenario` calmly once, then once per seed with faults. On the first failure,
/// print what broke, what the world was doing and the seed, and return
/// `error.SimulationFailed`.
pub fn run(gpa: Allocator, scenario: *const Scenario, server: ServerFn, call: CallFn, keyed: *const fn (op: []const u8) bool, options: Options) error{ SimulationFailed, OutOfMemory }!Summary {
    var calm_arena: std.heap.ArenaAllocator = .init(gpa);
    defer calm_arena.deinit();
    var calm_options = options;
    calm_options.faults = .none;
    calm_options.new_keys = false;
    var calm: Run = .{ .arena = calm_arena.allocator(), .scenario = scenario, .keyed = keyed, .server = server, .call = call, .options = calm_options, .store = undefined };
    const reference, _ = try once(gpa, &calm, norn.World.default_seed, null);

    var sum: Summary = .{ .seeds = options.seeds.count, .attempts = 0, .retries = 0, .cuts = 0, .kills = 0, .records = reference.len, .digest = 0 };
    for (0..options.seeds.count) |i| {
        const seed = options.seeds.get(@intCast(i));
        var hash: ?u64 = null;
        for (0..if (i < twice) 2 else 1) |_| {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            var r: Run = .{ .arena = arena_state.allocator(), .scenario = scenario, .keyed = keyed, .server = server, .call = call, .options = options, .store = undefined };
            _, const h = try once(gpa, &r, seed, reference);
            if (hash) |first| {
                if (h != first) {
                    std.log.err("sim: seed 0x{x:0>16} gave two different runs: something reads a clock, entropy or an address outside `Io`", .{seed});
                    return error.SimulationFailed;
                }
                continue;
            }
            hash = h;
            sum.attempts += r.attempts;
            sum.retries += r.retries;
            sum.cuts += r.cuts;
            sum.kills += r.kills;
            sum.digest = std.hash.Wyhash.hash(sum.digest, std.mem.asBytes(&h));
        }
    }
    return sum;
}

/// One world. Null `reference`: the calm run. Returns its records and trace hash.
fn once(gpa: Allocator, r: *Run, seed: u64, reference: ?[]const []const u8) error{ SimulationFailed, OutOfMemory }!struct { []const []const u8, u64 } {
    var store = bifrost_host.Store.open(":memory:") catch return error.SimulationFailed;
    defer store.close();
    r.store = &store;
    current = r;
    var names: [max_clients + 2][]const u8 = undefined;
    names[0] = "srv";
    names[1] = "chk";
    @memcpy(names[2..][0..r.scenario.clients], hosts(r.scenario));
    const w = norn.World.init(gpa, .{
        .seed = seed,
        .hosts = names[0 .. 2 + r.scenario.clients],
        .faults = r.options.faults,
        // Roc code runs on these stacks; pages are only used when touched.
        .stack_size = 4 << 20,
        .trace_out = r.options.trace,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyHosts, error.DuplicateHost => unreachable,
    };
    defer w.deinit();
    play(w, reference == null) catch |err| return failed(w, r, err, reference == null);
    const left = records(r.arena, &store) catch return error.SimulationFailed;
    if (reference) |want| firstDifference(r, want, left) catch |err| return failed(w, r, err, false);
    return .{ left, w.traceHash() };
}

fn failed(w: *norn.World, r: *Run, err: anyerror, calm: bool) error{SimulationFailed} {
    var buf: [4096]u8 = undefined;
    const stderr = std.debug.lockStderr(&buf);
    defer std.debug.unlockStderr();
    const out = &stderr.file_writer.interface;
    w.writeReport(out) catch {};
    if (calm) out.writeAll("FAIL in the calm run (no faults: fix the scenario or the app first)") catch {} else out.print("FAIL seed 0x{x:0>16}", .{w.seed()}) catch {};
    out.print(": {s}\n", .{r.violation orelse @errorName(err)}) catch {};
    if (!calm) out.print("replay it with --seed 0x{x:0>16}\n", .{w.seed()}) catch {};
    return error.SimulationFailed;
}

test "templates: values, text and unknown names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var vars: Vars = .empty;
    try vars.put(arena, "round", .{ .integer = 3 });
    try vars.put(arena, "customer", try json.parseFromSliceLeaky(json.Value, arena, "{\"id\":\"cus_1\",\"tags\":[1,2]}", .{}));
    const cases = [_][2][]const u8{
        .{ "{\"n\":\"${round}\",\"name\":\"Client ${round} of ${customer.id}\"}", "{\"n\":3,\"name\":\"Client 3 of cus_1\"}" },
        .{ "[\"${customer.tags}\",true,null,1.5]", "[[1,2],true,null,1.5]" },
        .{ "\"no ${ end\"", "\"no ${ end\"" },
    };
    for (cases) |c| {
        const template = try json.parseFromSliceLeaky(json.Value, arena, c[0], .{});
        try std.testing.expectEqualStrings(c[1], try render(arena, template, &vars));
    }
    try std.testing.expectError(error.UnknownVariable, render(arena, .{ .string = "${nobody.id}" }, &vars));
    try std.testing.expectError(error.UnknownVariable, render(arena, .{ .string = "${customer.id.deeper}" }, &vars));
}

test "scenarios: defaults and refusals" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const s = try parse(arena_state.allocator(), "{\"steps\":[{\"op\":\"a.b\",\"error\":\"nope\"}]}");
    try std.testing.expectEqual(@as(u32, 3), s.clients);
    try std.testing.expectEqualStrings("nope", s.steps[0].@"error");
}
