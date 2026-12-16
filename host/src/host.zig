//! galdr host. The platform has no hosted functions: Roc code is pure and the host
//! calls its three entrypoints (`roc_describe`, `roc_load`, `roc_decide`) with JSON
//! strings. The agent contract (transport, store, plan/commit) comes from bifrost_host;
//! `galdr.zig` adapts the Roc ops to its routes.
//!
//! `invoicing` serves the app over HTTP (PORT, default 8080; GALDR_DB, default
//! app.sqlite). `invoicing --describe` prints the descriptors. `invoicing --check-host`
//! runs each op's load and decide once through the real Roc entrypoints on an
//! in-memory store and fails on a leak, checking argument ownership across the ABI.
//! `invoicing replay <record.json>...` re-runs recorded calls (`GET
//! /_agent/trace/{id}/replay`) through the current Roc code and reports any decision
//! that changed.
const std = @import("std");
const builtin = @import("builtin");
const abi = @import("roc_platform_abi.zig");
const bifrost_host = @import("bifrost_host");
const galdr = @import("galdr.zig");
const discovery = @import("discovery.zig");

pub const std_options: std.Options = .{
    .allow_stack_tracing = false,
};

/// Private RocHost used by host helpers and the exported runtime symbols.
var g_roc_host: ?*abi.RocHost = null;

comptime {
    if (!builtin.is_test) {
        @export(&main, .{ .name = "main" });
        // The C runtime on Windows calls __main from main for constructor initialization.
        if (builtin.os.tag == .windows) @export(&__main, .{ .name = "__main" });

        @export(&hostAlloc, .{ .name = "roc_alloc", .visibility = .hidden });
        @export(&hostDealloc, .{ .name = "roc_dealloc", .visibility = .hidden });
        @export(&hostRealloc, .{ .name = "roc_realloc", .visibility = .hidden });
        @export(&hostDbg, .{ .name = "roc_dbg", .visibility = .hidden });
        @export(&hostExpectFailed, .{ .name = "roc_expect_failed", .visibility = .hidden });
        @export(&hostCrashed, .{ .name = "roc_crashed", .visibility = .hidden });
    }
}

fn __main() callconv(.c) void {}

fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    const arg: []const u8 = if (argc > 1) std.mem.span(argv[1]) else "";
    if (std.mem.eql(u8, arg, "--check-host")) return checkHost();
    if (std.mem.eql(u8, arg, "--describe")) return printDescribe();
    if (std.mem.eql(u8, arg, "replay")) {
        const files = std.heap.smp_allocator.alloc([]const u8, @intCast(argc - 2)) catch return 1;
        defer std.heap.smp_allocator.free(files);
        for (files, 2..) |*f, i| f.* = std.mem.span(argv[i]);
        return replayFiles(files);
    }
    if (arg.len > 0) {
        std.log.err("usage: {s} [--describe | --check-host | replay <record.json>...]", .{std.mem.span(argv[0])});
        return 2;
    }
    return serve();
}

/// `galdr.Runtime` backed by the Roc entrypoints. Entrypoints take ownership of their
/// arguments (checked by `--check-host`); the result is copied out and released.
const roc_runtime: galdr.Runtime = .{ .load = rocLoad, .decide = rocDecide };

fn rocLoad(_: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8) error{OutOfMemory}![]const u8 {
    const rh = g_roc_host.?;
    const out = abi.roc_load(abi.RocStr.fromSlice(op, rh), abi.RocStr.fromSlice(input, rh));
    defer out.decref(rh);
    return arena.dupe(u8, out.asSlice());
}

fn rocDecide(_: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8 {
    const rh = g_roc_host.?;
    const out = abi.roc_decide(abi.RocStr.fromSlice(op, rh), abi.RocStr.fromSlice(input, rh), abi.RocStr.fromSlice(loaded, rh));
    defer out.decref(rh);
    return arena.dupe(u8, out.asSlice());
}

/// Point the Roc runtime symbols at `env`'s allocator.
fn useRocEnv(env: *abi.RocEnv, roc_host: *abi.RocHost) void {
    roc_host.* = abi.makeRocHost(env);
    g_roc_host = roc_host;
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |v| std.mem.span(v) else null;
}

fn serve() c_int {
    const gpa = std.heap.smp_allocator;
    var env: abi.RocEnv = .{ .allocator = gpa, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Descriptors and routes live for the whole process.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json = describe(arena, &roc_host) catch return 1;
    const described = galdr.parseDescribe(arena, json) catch |err| {
        std.log.err("galdr: roc_describe returned unusable JSON ({s})", .{@errorName(err)});
        return 1;
    };
    if (discovery.toolNameClash(arena, described.ops) catch null) |clash| {
        std.log.err("galdr: contract problem: {s}", .{clash});
        return 1;
    }
    if (described.problems.len > 0) {
        for (described.problems) |p| std.log.err("galdr: contract problem: {s}", .{p});
        return 1;
    }

    const port_text = getenv("PORT") orelse "8080";
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        std.log.err("galdr: PORT must be a port number, got \"{s}\"", .{port_text});
        return 2;
    };
    const db_path = arena.dupeSentinel(u8, getenv("GALDR_DB") orelse "app.sqlite", 0) catch return 1;
    var store = bifrost_host.Store.open(db_path) catch {
        std.log.err("galdr: cannot open the database at {s}", .{db_path});
        return 1;
    };
    defer store.close();

    const options: bifrost_host.ServeOptions = .{
        .port = port,
        .db_path = db_path,
        .auto_approve = getenv("AGENT_CONTRACT_AUTO_APPROVE") != null,
        .info = .{ .name = getenv("GALDR_APP_NAME") orelse "galdr app", .version = "0.1.0" },
    };
    const app: bifrost_host.App = .{
        .io = io,
        .routes = galdr.install(described, roc_runtime, .{ .auto_approve = options.auto_approve }),
        .store = &store,
        .docs = discovery.build(arena, described, options.info) catch {
            std.log.err("galdr: out of memory building the discovery documents", .{});
            return 1;
        },
    };
    bifrost_host.Transport.serve(io, gpa, &app, options) catch |err| {
        std.log.err("galdr: server stopped: {s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}

/// `replay <file>...`: each file is a replay record. Prints `same <file>` or
/// `diverged <file>` with both decisions; exits 1 when any diverged or failed. Runs on a
/// simulated `Io`, with AGENT_CONTRACT_AUTO_APPROVE as when serving (a record made under
/// it needs it to replay the same way).
fn replayFiles(files: []const []const u8) c_int {
    const gpa = std.heap.smp_allocator;
    var env: abi.RocEnv = .{ .allocator = gpa, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    const io = std.Io.Threaded.global_single_threaded.io();
    const out = std.Io.File.stdout();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (files.len == 0) {
        std.log.err("usage: replay <record.json>... (records come from GET /_agent/trace/{{id}}/replay)", .{});
        return 2;
    }
    const json = describe(arena, &roc_host) catch return 1;
    const described = galdr.parseDescribe(arena, json) catch return 1;
    const options: galdr.Options = .{ .auto_approve = getenv("AGENT_CONTRACT_AUTO_APPROVE") != null };

    var failed = false;
    for (files) |path| {
        const record = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch |e| {
            std.log.err("{s}: cannot read ({s})", .{ path, @errorName(e) });
            failed = true;
            continue;
        };
        var sim: bifrost_host.Sim = .init(0);
        const r = galdr.replay(sim.io(), described, roc_runtime, options, arena, record) catch |e| {
            const why = switch (e) {
                error.BadTrace => "not a replay record; fetch it from GET /_agent/trace/{id}/replay",
                error.NotReplayable => "this call did not run its handler (a commit, an idempotent replay or a refusal)",
                error.UnknownOp => "the app no longer has this operation",
                else => @errorName(e),
            };
            std.log.err("{s}: {s}", .{ path, why });
            failed = true;
            continue;
        };
        const line = if (r.same)
            std.fmt.allocPrint(arena, "same {s}\n", .{path})
        else
            std.fmt.allocPrint(arena, "diverged {s}\n  recorded: {s}\n  replayed: {s}\n", .{ path, r.recorded, r.replayed });
        out.writeStreamingAll(io, line catch return 1) catch return 1;
        if (!r.same) failed = true;
    }
    return if (failed) 1 else 0;
}

fn printDescribe() c_int {
    var env: abi.RocEnv = .{ .allocator = std.heap.smp_allocator, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    const json = describe(std.heap.smp_allocator, &roc_host) catch return 1;
    defer std.heap.smp_allocator.free(json);
    const io = std.Io.Threaded.global_single_threaded.io();
    const stdout = std.Io.File.stdout();
    stdout.writeStreamingAll(io, json) catch return 1;
    stdout.writeStreamingAll(io, "\n") catch return 1;
    return 0;
}

/// Call every op once in plan mode (load, queries, decide, effects) with an empty
/// object as input, through the real Roc entrypoints, with a leak-checking allocator.
/// Prints `status op` per call; fails on a 5xx or a leak.
fn checkHost() c_int {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    var env: abi.RocEnv = .{ .allocator = gpa.allocator(), .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    const io = std.Io.Threaded.global_single_threaded.io();

    const status: c_int = run: {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const json = describe(arena, &roc_host) catch break :run 1;
        const described = galdr.parseDescribe(arena, json) catch break :run 1;
        var store = bifrost_host.Store.open(":memory:") catch break :run 1;
        defer store.close();
        const app: bifrost_host.App = .{ .io = io, .routes = galdr.install(described, roc_runtime, .{ .auto_approve = true }), .store = &store };
        var failed = false;
        for (described.ops) |op| {
            // Long enough that Roc heap-allocates the strings (small ones are inline).
            const body = "{\"galdr_check_host_unknown_field_to_force_a_heap_string\":true}";
            const path = std.fmt.allocPrint(arena, "/op/{s}", .{op.name}) catch break :run 1;
            const res = app.handle(arena, .{ .method = .POST, .path = path, .query = "mode=plan", .body = body, .idempotency_key = "check-host-idempotency-key" });
            const line = std.fmt.allocPrint(arena, "{d} {s} {s}\n", .{ res.status, op.name, res.body }) catch break :run 1;
            std.Io.File.stdout().writeStreamingAll(io, line) catch break :run 1;
            if (res.status >= 500) failed = true;
        }
        break :run if (failed) 1 else 0;
    };
    if (gpa.deinit() == .leak) {
        std.log.err("galdr: Roc strings leaked across the entrypoints", .{});
        return 1;
    }
    return status;
}

fn hostAlloc(length: usize, alignment: usize) callconv(.c) *anyopaque {
    return abi.DefaultAllocators.rocAlloc(g_roc_host.?, length, alignment);
}

fn hostDealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    abi.DefaultAllocators.rocDealloc(g_roc_host.?, ptr, alignment);
}

fn hostRealloc(ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    return abi.DefaultAllocators.rocRealloc(g_roc_host.?, ptr, new_length, alignment);
}

fn hostDbg(bytes: [*]const u8, len: usize) callconv(.c) void {
    abi.DefaultHandlers.rocDbg(g_roc_host.?, bytes, len);
}

fn hostExpectFailed(bytes: [*]const u8, len: usize) callconv(.c) void {
    abi.DefaultHandlers.rocExpectFailed(g_roc_host.?, bytes, len);
}

fn hostCrashed(bytes: [*]const u8, len: usize) callconv(.c) void {
    abi.DefaultHandlers.rocCrashed(g_roc_host.?, bytes, len);
}

/// Call `roc_describe` and return its JSON as host-owned bytes.
fn describe(allocator: std.mem.Allocator, roc_host: *abi.RocHost) ![]u8 {
    const json = abi.roc_describe();
    defer json.decref(roc_host);
    return allocator.dupe(u8, json.asSlice());
}

test "RocStr round-trips host bytes through the Roc allocator" {
    var env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.default() };
    var roc_host = abi.makeRocHost(&env);
    const text = "{\"galdr\":\"0.1.0\",\"ops\":[]} and enough bytes to need a heap allocation";
    const str = abi.RocStr.fromSlice(text, &roc_host);
    defer str.decref(&roc_host);
    try std.testing.expectEqualStrings(text, str.asSlice());
}

test {
    _ = galdr;
    _ = discovery;
}
