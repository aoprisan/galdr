//! galdr host. The platform has no hosted functions: Roc code is pure and the host
//! calls its three entrypoints (`roc_describe`, `roc_load`, `roc_decide`) with JSON
//! strings. The agent contract (transport, store, plan/commit) comes from bifrost_host;
//! `galdr.zig` adapts the Roc ops to its routes.
//!
//! `invoicing` serves the app over HTTP (PORT, default 8080; GALDR_DB, default
//! app.sqlite; GALDR_COST_BUDGET, cost units per caller per hour, default unlimited).
//! `invoicing --describe` prints the descriptors. `invoicing --check-host`
//! runs each op's load and decide once through the real Roc entrypoints on an
//! in-memory store and fails on a leak, checking argument ownership across the ABI.
//! `invoicing replay <record.json>...` re-runs recorded calls (`GET
//! /_agent/trace/{id}/replay`) through the current Roc code and reports any decision
//! that changed. `invoicing approvals [list [--all] | approve ID [REASON] | reject ID
//! [REASON]]` is how a human decides on calls waiting for approval, and `invoicing jobs
//! [list [--all] | cancel ID]` shows and cancels background jobs; both work on GALDR_DB
//! while the server runs. `invoicing call NAME [JSON | @FILE] [--key KEY]` runs one op,
//! operator ops (`Op.operator`) included, on GALDR_DB, beside a running server too.
//! `invoicing sim <scenario.json>...` runs the server and its
//! clients in a simulated world with faults and kills (`sim.zig`, docs/simulation.md).
const std = @import("std");
const builtin = @import("builtin");
const abi = @import("roc_platform_abi.zig");
const bifrost_host = @import("bifrost_host");
const galdr = @import("galdr.zig");
const discovery = @import("discovery.zig");
/// norn simulates POSIX hosts, so there is no `sim` on Windows.
const can_simulate = builtin.os.tag != .windows;
const norn = if (can_simulate) @import("norn") else struct {
    const logFn = std.log.defaultLog;
};
const simulator = @import("sim.zig");

pub const std_options: std.Options = .{
    .allow_stack_tracing = false,
    // Inside `sim`, a log line goes to its simulated host; elsewhere this is std's default.
    .logFn = norn.logFn,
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
    if (std.mem.eql(u8, arg, "sim")) {
        const args = std.heap.smp_allocator.alloc([]const u8, @intCast(argc - 2)) catch return 1;
        defer std.heap.smp_allocator.free(args);
        for (args, 2..) |*a, i| a.* = std.mem.span(argv[i]);
        return simulate(args);
    }
    if (std.mem.eql(u8, arg, "approvals") or std.mem.eql(u8, arg, "jobs")) {
        const args = std.heap.smp_allocator.alloc([]const u8, @intCast(argc - 1)) catch return 1;
        defer std.heap.smp_allocator.free(args);
        for (args, 1..) |*a, i| a.* = std.mem.span(argv[i]);
        return admin(args);
    }
    if (std.mem.eql(u8, arg, "call")) {
        const args = std.heap.smp_allocator.alloc([]const u8, @intCast(argc - 2)) catch return 1;
        defer std.heap.smp_allocator.free(args);
        for (args, 2..) |*a, i| a.* = std.mem.span(argv[i]);
        return callOne(args);
    }
    if (std.mem.eql(u8, arg, "migrate")) {
        const dry = argc == 3 and std.mem.eql(u8, std.mem.span(argv[2]), "--dry-run");
        if (argc == 2 or dry) return migrateDb(dry);
    }
    if (arg.len > 0) {
        std.log.err("usage: {s} [--describe | --check-host | migrate [--dry-run] | replay <record.json>... | sim <scenario.json>... | approvals ... | jobs ... | call NAME ...]", .{std.mem.span(argv[0])});
        return 2;
    }
    return serve();
}

/// `galdr.Runtime` backed by the Roc entrypoints. Entrypoints take ownership of their
/// arguments (checked by `--check-host`); the result is copied out and released.
const roc_runtime: galdr.Runtime = .{ .load = rocLoad, .decide = rocDecide };

/// `galdr.sources.Runtime` backed by `roc_ingest_load` / `roc_ingest`.
const roc_sources: galdr.sources.Runtime = .{ .load = rocIngestLoad, .ingest = rocIngest };

fn rocIngestLoad(_: ?*anyopaque, arena: std.mem.Allocator, source: []const u8, event: []const u8) error{OutOfMemory}![]const u8 {
    const rh = g_roc_host.?;
    const out = abi.roc_ingest_load(abi.RocStr.fromSlice(source, rh), abi.RocStr.fromSlice(event, rh));
    defer out.decref(rh);
    return arena.dupe(u8, out.asSlice());
}

fn rocMigrate(arena: std.mem.Allocator, name: []const u8, row: []const u8) error{OutOfMemory}![]const u8 {
    const rh = g_roc_host.?;
    const out = abi.roc_migrate(abi.RocStr.fromSlice(name, rh), abi.RocStr.fromSlice(row, rh));
    defer out.decref(rh);
    return arena.dupe(u8, out.asSlice());
}

fn rocIngest(_: ?*anyopaque, arena: std.mem.Allocator, source: []const u8, event: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8 {
    const rh = g_roc_host.?;
    const out = abi.roc_ingest(abi.RocStr.fromSlice(source, rh), abi.RocStr.fromSlice(event, rh), abi.RocStr.fromSlice(loaded, rh));
    defer out.decref(rh);
    return arena.dupe(u8, out.asSlice());
}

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

/// The app's descriptors, refusing an app with contract problems.
fn describedApp(arena: std.mem.Allocator, roc_host: *abi.RocHost) ?galdr.App {
    const json = describe(arena, roc_host) catch return null;
    const described = galdr.parseDescribe(arena, json) catch |err| {
        std.log.err("galdr: roc_describe returned unusable JSON ({s})", .{@errorName(err)});
        return null;
    };
    if (discovery.toolNameClash(arena, described.ops) catch null) |clash| {
        std.log.err("galdr: contract problem: {s}", .{clash});
        return null;
    }
    if (described.problems.len > 0) {
        for (described.problems) |p| std.log.err("galdr: contract problem: {s}", .{p});
        return null;
    }
    return described;
}

fn openStore(arena: std.mem.Allocator) ?bifrost_host.Store {
    const db_path = arena.dupeSentinel(u8, getenv("GALDR_DB") orelse "app.sqlite", 0) catch return null;
    return bifrost_host.Store.open(db_path) catch {
        std.log.err("galdr: cannot open the database at {s}", .{db_path});
        return null;
    };
}

/// `migrate [--dry-run]`: apply the app's migrations to GALDR_DB without serving, or try
/// them and undo it; one JSON line per migration. Serving applies them by itself.
fn migrateDb(dry_run: bool) c_int {
    const gpa = std.heap.smp_allocator;
    var env: abi.RocEnv = .{ .allocator = gpa, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const described = describedApp(arena, &roc_host) orelse return 1;
    var store = openStore(arena) orelse return 1;
    defer store.close();
    const list = galdr.migrations(arena, described.migrations, rocMigrate) catch return 1;
    const now: i64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
    switch (bifrost_host.migrate.run(&store, gpa, arena, list, now, dry_run) catch |e| return adminFailed("migrating", e)) {
        .refused => |why| {
            std.log.err("galdr: {s}", .{why});
            return 1;
        },
        .applied => |all| for (all) |m| {
            const line = std.json.Stringify.valueAlloc(arena, .{ .migration = m.name, .table = m.table, .read = m.read, .changed = m.changed, .deleted = m.deleted, .dry_run = dry_run }, .{}) catch return 1;
            std.Io.File.stdout().writeStreamingAll(io, line) catch return 1;
            std.Io.File.stdout().writeStreamingAll(io, "\n") catch return 1;
        },
    }
    return 0;
}

/// Whether the database has every migration of this version; logs why not. A command that
/// runs an op would otherwise read and write rows in another shape.
fn isMigrated(arena: std.mem.Allocator, described: galdr.App, store: *bifrost_host.Store) bool {
    const list = galdr.migrations(arena, described.migrations, rocMigrate) catch return false;
    switch (bifrost_host.migrate.pending(store, arena, list) catch |e| {
        _ = adminFailed("checking migrations", e);
        return false;
    }) {
        .refused => |why| std.log.err("galdr: {s}", .{why}),
        .todo => |t| {
            if (t.len == 0) return true;
            std.log.err("galdr: the database lacks migrations of this version: start the server or run `migrate` first", .{});
        },
    }
    return false;
}

/// The largest file `call NAME @FILE` reads.
const max_call_file = 64 << 20;

/// `call NAME [JSON | @FILE] [--key KEY] [--as SUBJECT]`: run one op on GALDR_DB and print its
/// envelope. `--as` makes the call as that subject, for ops with `Op.auth`.
/// Without `--key` a call gets a new key, so running the command twice does it twice.
fn callOne(args: []const []const u8) c_int {
    var body: []const u8 = "{}";
    var key: ?[]const u8 = null;
    var subject: ?[]const u8 = null;
    const usage = "usage: call NAME [JSON | @FILE] [--key KEY] [--as SUBJECT]";
    if (args.len == 0) {
        std.log.err(usage, .{});
        return 2;
    }
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--key") and i + 1 < args.len) {
            i += 1;
            key = args[i];
        } else if (std.mem.eql(u8, args[i], "--as") and i + 1 < args.len) {
            i += 1;
            subject = args[i];
        } else if (i == 1) {
            body = args[i];
        } else {
            std.log.err(usage, .{});
            return 2;
        }
    }

    const gpa = std.heap.smp_allocator;
    var env: abi.RocEnv = .{ .allocator = gpa, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (body.len > 1 and body[0] == '@') body = std.Io.Dir.cwd().readFileAlloc(io, body[1..], arena, .limited(max_call_file)) catch |e| {
        std.log.err("{s}: cannot read ({s})", .{ body[1..], @errorName(e) });
        return 1;
    };
    const described = describedApp(arena, &roc_host) orelse return 1;
    const op = for (described.ops) |o| {
        if (std.mem.eql(u8, o.name, args[0]) and o.live == null) break o;
    } else return notice("the app has no op {s}", args[0]);
    var store = openStore(arena) orelse return 1;
    defer store.close();
    if (!isMigrated(arena, described, &store)) return 1;
    const app: bifrost_host.App = .{ .io = io, .routes = galdr.installFor(described, roc_runtime, .operate), .store = &store, .externals = galdr.externals, .hold_lock = true, .max_body = max_call_file };
    // Only an op that calls out needs the services and their secrets.
    if (op.classes.contains(.external) or op.classes.contains(.money)) {
        if (!startServices(io, gpa, arena)) return 1;
    }
    defer galdr.stopServices();
    var random: [8]u8 = undefined;
    io.random(&random);
    const res = app.handle(arena, .{
        .method = .POST,
        .path = std.fmt.allocPrint(arena, "/op/{s}", .{op.name}) catch return 1,
        .body = body,
        .idempotency_key = key orelse std.fmt.allocPrint(arena, "call-{x}", .{&random}) catch return 1,
        .subject = subject,
        .caller = "operator",
    });
    const out = std.Io.File.stdout();
    out.writeStreamingAll(io, res.body) catch return 1;
    out.writeStreamingAll(io, "\n") catch return 1;
    return if (res.status < 300) 0 else 1;
}

/// `approvals ...` and `jobs ...`: the human side of the approval gate, and job admin.
fn admin(args: []const []const u8) c_int {
    const gpa = std.heap.smp_allocator;
    var env: abi.RocEnv = .{ .allocator = gpa, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const described = describedApp(arena, &roc_host) orelse return 1;
    var store = openStore(arena) orelse return 1;
    defer store.close();
    const app: bifrost_host.App = .{ .io = io, .routes = galdr.install(described, roc_runtime), .store = &store, .externals = galdr.externals, .hold_lock = true };
    if (args.len > 1 and std.mem.eql(u8, args[1], "approve") and !isMigrated(arena, described, &store)) return 1;
    // Without a server, approving runs the op here, outside calls and their secrets included.
    if (args.len > 1 and std.mem.eql(u8, args[1], "approve")) {
        const lock = bifrost_host.ServerLock.take(io, arena, &store) catch |e| return adminFailed("looking for a server", e);
        if (lock) |l| {
            l.release(io);
            if (!startServices(io, gpa, arena)) return 1;
        }
    }
    defer galdr.stopServices();
    const out = std.Io.File.stdout();
    const usage =
        \\usage: approvals [list [--all] | approve ID [REASON] | reject ID [REASON]]
        \\       jobs [list [--all] | cancel ID]
    ;

    const what = args[0];
    const verb: []const u8 = if (args.len > 1) args[1] else "list";
    const lines: []const []const u8 = blk: {
        if (std.mem.eql(u8, verb, "list")) {
            const all = args.len > 2 and std.mem.eql(u8, args[2], "--all");
            if (args.len > 3 or (args.len == 3 and !all)) break :blk null;
            break :blk if (std.mem.eql(u8, what, "approvals"))
                app.approvals(arena, !all) catch |e| return adminFailed("listing approvals", e)
            else
                app.jobs(arena, !all) catch |e| return adminFailed("listing jobs", e);
        }
        if (args.len < 3) break :blk null;
        const id = args[2];
        if (std.mem.eql(u8, what, "approvals") and (std.mem.eql(u8, verb, "approve") or std.mem.eql(u8, verb, "reject"))) {
            if (args.len > 4) break :blk null;
            const reason: ?[]const u8 = if (args.len == 4) args[3] else null;
            const doc = app.decideBeside(arena, id, std.mem.eql(u8, verb, "approve"), reason) catch |e| return switch (e) {
                error.ApprovalNotFound => notice("no approval {s}", id),
                error.ApprovalNotPending => notice("approval {s} is not pending", id),
                else => adminFailed("deciding", e),
            };
            if (app.approvalFailure(arena, id) catch |e| return adminFailed("reading the approval", e)) |why| {
                std.log.err("the call failed and nothing was applied; it can be approved again: {s}", .{why});
                return 1;
            }
            break :blk arena.dupe([]const u8, &.{doc}) catch return 1;
        }
        if (std.mem.eql(u8, what, "jobs") and std.mem.eql(u8, verb, "cancel") and args.len == 3) {
            const doc = app.cancelJob(arena, id) catch |e| return switch (e) {
                error.JobNotFound => notice("no job {s}", id),
                error.JobNotQueued => notice("job {s} is no longer queued", id),
                else => adminFailed("cancelling", e),
            };
            break :blk arena.dupe([]const u8, &.{doc}) catch return 1;
        }
        break :blk null;
    } orelse {
        std.log.err("{s}", .{usage});
        return 2;
    };
    for (lines) |l| {
        out.writeStreamingAll(io, l) catch return 1;
        out.writeStreamingAll(io, "\n") catch return 1;
    }
    return 0;
}

fn notice(comptime fmt: []const u8, id: []const u8) c_int {
    std.log.err(fmt, .{id});
    return 1;
}

fn adminFailed(what: []const u8, e: anyerror) c_int {
    std.log.err("galdr: {s} failed: {s}", .{ what, @errorName(e) });
    return 1;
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
    const described = describedApp(arena, &roc_host) orelse return 1;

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

    const max_body: usize = if (getenv("GALDR_MAX_BODY")) |text| std.fmt.parseInt(usize, text, 10) catch {
        std.log.err("galdr: GALDR_MAX_BODY must be a number of bytes, got \"{s}\"", .{text});
        return 2;
    } else (bifrost_host.ServeOptions{}).max_body;
    if (getenv("GALDR_METRICS_TOKEN")) |token| if (token.len == 0) {
        std.log.err("galdr: GALDR_METRICS_TOKEN is empty", .{});
        return 2;
    };
    const web = @import("ledger");
    var options: bifrost_host.ServeOptions = .{
        .site = if (@hasDecl(web, "ledger")) web.ledger(bifrost_host) else null,
        // GALDR_ADDRESS: the IP address to listen on, e.g. 0.0.0.0 in a container.
        .address = getenv("GALDR_ADDRESS") orelse (bifrost_host.ServeOptions{}).address,
        .port = port,
        // GALDR_METRICS_TOKEN: serve /metrics to whoever sends it as a bearer token.
        .metrics = if (getenv("GALDR_METRICS_TOKEN")) |token| .{ .token = token } else null,
        // GALDR_CALLER: who GALDR_COST_BUDGET counts as one caller.
        .caller_of = if (getenv("GALDR_CALLER")) |text| (callerOf(text) orelse {
            std.log.err("galdr: GALDR_CALLER must be peer, proxy or credential, got \"{s}\"", .{text});
            return 2;
        }) else null,
        .db_path = db_path,
        .auto_approve = getenv("AGENT_CONTRACT_AUTO_APPROVE") != null,
        .info = .{ .name = getenv("GALDR_APP_NAME") orelse "galdr app", .version = "0.1.0", .public_url = getenv("GALDR_PUBLIC_URL") },
        .transport = if (getenv("GALDR_TRANSPORT")) |t| (if (std.mem.eql(u8, t, "std_io")) .std_io else .httpz) else .httpz,
        // GALDR_CORS_ORIGINS: comma-separated origins (or *) a browser may call from.
        .cors = if (getenv("GALDR_CORS_ORIGINS")) |text| .{ .origins = splitList(arena, text) catch return 1 } else null,
        // GALDR_LIVE_PATH: serve the live channel (WebSocket, `Effect.notify`) there;
        // GALDR_LIVE_AUTH requires a credential, GALDR_LIVE_PRESENCE sends hello/online.
        // GALDR_LIVE_THROTTLE_MS: per connection and publish key, at most one message
        // per window (the newest wins); GALDR_LIVE_MAX_CONNECTIONS: 503 `live_full`
        // past it. Live-channel ops become its commands and its on-connect op.
        .live = if (getenv("GALDR_LIVE_PATH")) |path| .{
            .path = path,
            .auth = getenv("GALDR_LIVE_AUTH") != null,
            .presence = getenv("GALDR_LIVE_PRESENCE") != null,
            .commands = liveCommands(arena, described) catch return 1,
            .on_connect = for (described.ops) |op| (if (op.live) |l| (if (l.connect) break op.name)) else null,
            .throttle_ms = envNumber(u32, "GALDR_LIVE_THROTTLE_MS") orelse return 2,
            .max_connections = envNumber(u32, "GALDR_LIVE_MAX_CONNECTIONS") orelse return 2,
        } else null,
        .max_body = max_body,
        // GALDR_TRACE: which calls keep a trace (all, writes, errors); `Op.trace` per op.
        .trace = if (getenv("GALDR_TRACE")) |text| std.meta.stringToEnum(bifrost_host.TraceMode, text) orelse {
            std.log.err("galdr: GALDR_TRACE must be all, writes or errors, got \"{s}\"", .{text});
            return 2;
        } else .all,
        // GALDR_NOT_FOUND=rest: unbound paths answer a REST problem (a string `error`)
        // instead of the agent envelope (`agent`, the default).
        .not_found = if (getenv("GALDR_NOT_FOUND")) |text| std.meta.stringToEnum(bifrost_host.NotFound, text) orelse {
            std.log.err("galdr: GALDR_NOT_FOUND must be agent or rest, got \"{s}\"", .{text});
            return 2;
        } else .agent,
        // GALDR_RETRY_DAYS: how long a finished call is remembered (default 30, 0 forever).
        .retry_window_ns = retryWindow(getenv("GALDR_RETRY_DAYS")) orelse {
            std.log.err("galdr: GALDR_RETRY_DAYS must be a number of days from 0 (forever) to {d}, got \"{s}\"", .{ max_retry_days, getenv("GALDR_RETRY_DAYS").? });
            return 2;
        },
        // GALDR_DURABLE_WRITES=off: answer calls before their writes are on the disk.
        .durable_writes = if (getenv("GALDR_DURABLE_WRITES")) |text| (std.meta.stringToEnum(enum { on, off }, text) orelse {
            std.log.err("galdr: GALDR_DURABLE_WRITES must be on or off, got \"{s}\"", .{text});
            return 2;
        }) == .on else true,
        // GALDR_CONTEXT_HEADERS: request headers ops with `Op.context` see.
        .context_headers = if (getenv("GALDR_CONTEXT_HEADERS")) |text| splitList(arena, text) catch return 1 else &.{},
        // GALDR_TRUSTED_PROXIES: addresses whose X-Forwarded-For is believed.
        .trusted_proxies = if (getenv("GALDR_TRUSTED_PROXIES")) |text| splitList(arena, text) catch return 1 else (bifrost_host.ServeOptions{}).trusted_proxies,
    };
    // GALDR_COST_BUDGET: cost units each caller (peer IP) may spend per hour; unset is
    // unlimited (the envelope still reports each call's `cost.units`).
    const budget: ?bifrost_host.CostBudget = if (getenv("GALDR_COST_BUDGET")) |text| .{
        .units = std.fmt.parseInt(u32, text, 10) catch {
            std.log.err("galdr: GALDR_COST_BUDGET must be a whole number of cost units, got \"{s}\"", .{text});
            return 2;
        },
    } else null;
    var shutdown: bifrost_host.Shutdown = .{};
    bifrost_host.handleSignals(&shutdown);
    options.shutdown = &shutdown;
    if (options.live == null) for (described.ops) |op| if (op.live != null) {
        std.log.warn("galdr: {s} runs on the live channel, which is off: set GALDR_LIVE_PATH", .{op.name});
        break;
    };
    if (options.auto_approve) std.log.warn("galdr: AGENT_CONTRACT_AUTO_APPROVE is set: money and irreversible calls run without a human approval", .{});
    for (described.ops) |op| if (op.services.len == 0 and (op.classes.contains(.external) or op.classes.contains(.money))) {
        std.log.warn("galdr: {s} lists no services (Op.calls): its outside calls reach the host's fakes, which send and move nothing", .{op.name});
    };
    serveApp(io, gpa, arena, described, &store, options, budget, .live) catch |err| {
        std.log.err("galdr: server stopped: {s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}

/// Serve the described app on `io` and `store` until it is shut down: what `serve` and
/// `sim` share. `arena` lives as long as the server.
fn serveApp(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, described: galdr.App, store: *bifrost_host.Store, base: bifrost_host.ServeOptions, budget: ?bifrost_host.CostBudget, services: enum { live, stand_in }) !void {
    var options = base;
    // Sources: their tasks and the tables they keep in memory. Tasks and the server stop
    // on `options.shutdown` (SIGINT / SIGTERM in `serve`; the process exits 0).
    options.tasks = try galdr.sources.install(io, gpa, described.sources, roc_sources);
    options.memory_tables = try galdr.sources.memoryTables(arena, described.sources);
    options.indexes = described.indexes;
    options.migrations = try galdr.migrations(arena, described.migrations, rocMigrate);
    const app: bifrost_host.App = .{
        .io = io,
        .routes = galdr.install(described, roc_runtime),
        .store = store,
        .auto_approve = options.auto_approve,
        .auto_approve_except = described.no_auto_approve,
        .cost_budget = budget,
        .caller_of = options.caller_of,
        .externals = galdr.externals,
        .docs = try discovery.build(arena, described, options.info),
    };
    switch (services) {
        .live => if (!startServices(io, gpa, arena)) return error.ServicesNotConfigured,
        .stand_in => galdr.standInServices(),
    }
    defer galdr.stopServices();
    return bifrost_host.serve(io, gpa, &app, options);
}

/// Allow the declared services' HTTP calls (after `galdr.install`); logs what their
/// environment lacks and answers false.
fn startServices(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator) bool {
    const bad = galdr.startServices(io, gpa, arena, getenv) catch return false;
    for (bad) |b| std.log.err("galdr: {s}", .{b});
    return bad.len == 0;
}

/// The app under simulation, described once: Roc is pure, so every server start sees it.
var g_sim_app: galdr.App = undefined;

fn simServer(init: std.process.Init, store: *bifrost_host.Store) anyerror!void {
    return serveApp(init.io, init.gpa, init.arena.allocator(), g_sim_app, store, .{
        .address = "0.0.0.0",
        .port = 8080,
        .transport = .std_io,
        .auto_approve = true,
        .info = .{ .name = "galdr app", .version = "0.1.0" },
    }, null, .stand_in);
}

/// A `setup` step of a scenario: what `<app> call` does, on the simulation's store.
fn simCall(io: std.Io, arena: std.mem.Allocator, store: *bifrost_host.Store, op: []const u8, key: []const u8, body: []const u8) []const u8 {
    const app: bifrost_host.App = .{ .io = io, .routes = galdr.installFor(g_sim_app, roc_runtime, .operate), .store = store, .externals = galdr.externals, .hold_lock = true };
    const path = std.fmt.allocPrint(arena, "/op/{s}", .{op}) catch return "";
    return app.handle(arena, .{ .method = .POST, .path = path, .body = body, .idempotency_key = key, .caller = "cli" }).body;
}

fn simKeyed(op: []const u8) bool {
    for (g_sim_app.ops) |o| if (std.mem.eql(u8, o.name, op)) return o.key_required;
    return false;
}

/// `sim <scenario.json>... [--seeds N] [--seed 0x...] [--faults swarm|none] [--no-kill]
/// [--new-keys] [--trace FILE]`. Prints one line per scenario; exits 1 on a failure.
fn simulate(args: []const []const u8) c_int {
    if (comptime !can_simulate) {
        std.log.err("sim does not run on Windows; run it on Linux or macOS (docs/simulation.md)", .{});
        return 1;
    } else return simulateHere(args);
}

fn simulateHere(args: []const []const u8) c_int {
    const gpa = std.heap.smp_allocator;
    var env: abi.RocEnv = .{ .allocator = gpa, .roc_io = abi.RocIo.default() };
    var roc_host: abi.RocHost = undefined;
    useRocEnv(&env, &roc_host);
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var options: simulator.Options = .{};
    var files: std.ArrayList([]const u8) = .empty;
    var trace_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!std.mem.startsWith(u8, a, "--")) {
            files.append(arena, a) catch return 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--no-kill")) {
            options.kill = false;
            continue;
        }
        if (std.mem.eql(u8, a, "--new-keys")) {
            options.new_keys = true;
            continue;
        }
        i += 1;
        if (i == args.len) return simUsage();
        const v = args[i];
        if (std.mem.eql(u8, a, "--seeds")) {
            options.seeds.count = std.fmt.parseInt(u32, v, 10) catch return simUsage();
        } else if (std.mem.eql(u8, a, "--seed")) {
            const first = std.fmt.parseInt(u64, v, 0) catch return simUsage();
            if (first == 0) return simUsage();
            options.seeds = .{ .first = first, .count = 1 };
        } else if (std.mem.eql(u8, a, "--faults")) {
            options.faults = std.meta.stringToEnum(norn.Faults, v) orelse return simUsage();
        } else if (std.mem.eql(u8, a, "--trace")) {
            trace_path = v;
        } else return simUsage();
    }
    if (files.items.len == 0 or options.seeds.count == 0) return simUsage();

    g_sim_app = describedApp(arena, &roc_host) orelse return 1;
    var trace_buffer: [64 << 10]u8 = undefined;
    var trace_file: ?std.Io.File = null;
    defer if (trace_file) |f| f.close(io);
    var trace_writer: std.Io.File.Writer = undefined;
    if (trace_path) |path| {
        trace_file = std.Io.Dir.cwd().createFile(io, path, .{}) catch |e| {
            std.log.err("{s}: cannot write ({s})", .{ path, @errorName(e) });
            return 1;
        };
        trace_writer = trace_file.?.writer(io, &trace_buffer);
        options.trace = &trace_writer.interface;
    }
    defer if (options.trace) |t| t.flush() catch {};

    const out = std.Io.File.stdout();
    for (files.items) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch |e| {
            std.log.err("{s}: cannot read ({s})", .{ path, @errorName(e) });
            return 1;
        };
        const scenario = simulator.parse(arena, text) catch return 1;
        for ([_][]const simulator.Step{ scenario.setup, scenario.steps, scenario.finally }) |steps| for (steps) |s| {
            for (g_sim_app.ops) |o| (if (std.mem.eql(u8, o.name, s.op)) break) else {
                std.log.err("{s}: the app has no op {s}", .{ path, s.op });
                return 1;
            }
        };
        const r = simulator.run(gpa, &scenario, simServer, simCall, simKeyed, options) catch |e| {
            if (e == error.OutOfMemory) std.log.err("sim: out of memory", .{});
            return 1;
        };
        const line = std.fmt.allocPrint(arena, "ok {s}: {d} seeds, {d} attempts ({d} retries), {d} cuts, {d} kills, {d} records each time, digest 0x{x:0>16}\n", .{ path, r.seeds, r.attempts, r.retries, r.cuts, r.kills, r.records, r.digest }) catch return 1;
        out.writeStreamingAll(io, line) catch return 1;
    }
    return 0;
}

fn simUsage() c_int {
    std.log.err("usage: sim <scenario.json>... [--seeds N | --seed 0x...] [--faults swarm|none] [--no-kill] [--new-keys] [--trace FILE] (docs/simulation.md)", .{});
    return 2;
}

/// The live channel's commands: each `Op.live_command`.
fn liveCommands(arena: std.mem.Allocator, described: galdr.App) error{OutOfMemory}![]const bifrost_host.live.Command {
    var out: std.ArrayList(bifrost_host.live.Command) = .empty;
    for (described.ops) |op| if (op.live) |l| if (l.command.len > 0)
        try out.append(arena, .{ .name = l.command, .op = op.name });
    return out.items;
}

/// `GALDR_CALLER`: `peer` is the connecting address, `proxy` the client a proxy on this
/// machine names in X-Forwarded-For, `credential` the Authorization header.
fn callerOf(text: []const u8) ?bifrost_host.CallerFn {
    if (std.mem.eql(u8, text, "peer")) return bifrost_host.callers.peer;
    if (std.mem.eql(u8, text, "proxy")) return bifrost_host.callers.forwardedFor(&.{ "127.0.0.1", "::1" });
    if (std.mem.eql(u8, text, "credential")) return bifrost_host.callers.credential;
    return null;
}

const max_retry_days = 36_500;

/// `GALDR_RETRY_DAYS` in nanoseconds; bifrost's default when unset, null when invalid.
fn retryWindow(text: ?[]const u8) ?i64 {
    const days = std.fmt.parseInt(u32, text orelse return bifrost_host.default_retry_window_ns, 10) catch return null;
    if (days > max_retry_days) return null;
    return @as(i64, days) * std.time.ns_per_day;
}

test "GALDR_RETRY_DAYS: unset, forever, a number of days, invalid" {
    try std.testing.expectEqual(@as(?i64, 30 * std.time.ns_per_day), retryWindow(null));
    try std.testing.expectEqual(@as(?i64, 0), retryWindow("0"));
    try std.testing.expectEqual(@as(?i64, 7 * std.time.ns_per_day), retryWindow("7"));
    try std.testing.expect(retryWindow("36500") != null);
    for ([_][]const u8{ "", "-1", "1.5", "36501", "week" }) |bad| try std.testing.expect(retryWindow(bad) == null);
}

/// A whole-number environment variable, 0 when unset; null (after logging) when it
/// is not a number.
fn envNumber(comptime T: type, comptime name: [:0]const u8) ?T {
    const text = getenv(name) orelse return 0;
    return std.fmt.parseInt(T, text, 10) catch {
        std.log.err("galdr: {s} must be a whole number, got \"{s}\"", .{ name, text });
        return null;
    };
}

/// `a, b ,c` -> `{"a", "b", "c"}`.
fn splitList(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " ");
        if (t.len > 0) try out.append(arena, t);
    }
    return out.items;
}

/// `replay <file>...`: each file is a replay record. Prints `same <file>` or
/// `diverged <file>` with both decisions; exits 1 when any diverged or failed. Runs on a
/// simulated `Io`. Replay re-runs the decision itself, so the approval gate does not
/// apply: a gated call replays the same whether or not it was auto-approved.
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

    var failed = false;
    for (files) |path| {
        const record = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch |e| {
            std.log.err("{s}: cannot read ({s})", .{ path, @errorName(e) });
            failed = true;
            continue;
        };
        var sim: bifrost_host.Sim = .init(0);
        const r = galdr.replay(sim.io(), described, roc_runtime, arena, record) catch |e| {
            const why = switch (e) {
                error.BadTrace => "not a replay record; fetch it from GET /_agent/trace/{id}/replay",
                error.NotReplayable => "this call did not run its handler (a commit, an idempotent replay, a refusal or a job start; replay the job's own trace)",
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
        const app: bifrost_host.App = .{ .io = io, .routes = galdr.install(described, roc_runtime), .store = &store, .auto_approve = true, .externals = galdr.externals };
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
        // An unknown row, so only that the answer and its strings cross the boundary.
        for (described.migrations) |m| {
            const answer = rocMigrate(arena, m.name, "{\"galdr_check_host_unknown_field_to_force_a_heap_string\":true}") catch break :run 1;
            if (galdr.parseReply(arena, answer) == null) failed = true;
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
    _ = simulator;
}
