//! galdr host. The platform has no hosted functions: Roc code is pure and the host
//! calls its three entrypoints (`roc_describe`, `roc_load`, `roc_decide`) with JSON
//! strings. The agent contract (transport, store, plan/commit) comes from bifrost_host.
//!
//! Until M4 serves HTTP: with no arguments, print the descriptor JSON from
//! `roc_describe`; with `--check-host`, answer one request through bifrost_host's
//! `App.handle` on an in-memory store, proving it links into the Roc executable.
const std = @import("std");
const builtin = @import("builtin");
const abi = @import("roc_platform_abi.zig");
const bifrost_host = @import("bifrost_host");

pub const std_options: std.Options = .{
    .allow_stack_tracing = false,
};

/// Host environment. Embeds `abi.RocEnv` so helpers in the generated glue can
/// recover it from a `RocHost`.
const HostEnv = struct {
    gpa: std.heap.DebugAllocator(.{}),
    roc_env: abi.RocEnv,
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
    if (argc > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "--check-host")) return checkHost();
    return platformMain();
}

/// Answer `POST /op/galdr.missing` with no routes: bifrost_host's 404 `unknown_op` envelope.
fn answerWithoutRoutes(io: std.Io, arena: std.mem.Allocator) !bifrost_host.Response {
    var store = try bifrost_host.Store.open(":memory:");
    defer store.close();
    const app: bifrost_host.App = .{ .io = io, .routes = &.{}, .store = &store };
    return app.handle(arena, .{ .method = .POST, .path = "/op/galdr.missing", .body = "{}" });
}

fn checkHost() c_int {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    const res = answerWithoutRoutes(io, arena_state.allocator()) catch return 1;
    const out = std.fmt.allocPrint(arena_state.allocator(), "{d} {s}\n", .{ res.status, res.body }) catch return 1;
    std.Io.File.stdout().writeStreamingAll(io, out) catch return 1;
    return if (res.status == 404) 0 else 1;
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

fn platformMain() c_int {
    var host_env = HostEnv{
        .gpa = std.heap.DebugAllocator(.{}){},
        .roc_env = undefined,
    };
    host_env.roc_env = .{
        .allocator = host_env.gpa.allocator(),
        .roc_io = abi.RocIo.default(),
    };
    var roc_host = abi.makeRocHost(&host_env.roc_env);
    g_roc_host = &roc_host;

    const allocator = host_env.gpa.allocator();
    const status: c_int = run: {
        const json = describe(allocator, &roc_host) catch break :run 1;
        defer allocator.free(json);
        const io = std.Io.Threaded.global_single_threaded.io();
        const stdout = std.Io.File.stdout();
        stdout.writeStreamingAll(io, json) catch break :run 1;
        stdout.writeStreamingAll(io, "\n") catch break :run 1;
        break :run 0;
    };

    if (host_env.gpa.deinit() == .leak) {
        std.log.err("Memory leak detected", .{});
        return 1;
    }
    return status;
}

test "RocStr round-trips host bytes through the Roc allocator" {
    var env = abi.RocEnv{ .allocator = std.testing.allocator, .roc_io = abi.RocIo.default() };
    var roc_host = abi.makeRocHost(&env);
    const text = "{\"galdr\":\"0.1.0\",\"ops\":[]} and enough bytes to need a heap allocation";
    const str = abi.RocStr.fromSlice(text, &roc_host);
    defer str.decref(&roc_host);
    try std.testing.expectEqualStrings(text, str.asSlice());
}

test "bifrost_host answers through App.handle on an in-memory store" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const res = try answerWithoutRoutes(std.testing.io, arena_state.allocator());
    try std.testing.expectEqual(@as(u16, 404), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"code\":\"unknown_op\"") != null);
}
