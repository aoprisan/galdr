//! Stage what an x64mingw app links with besides the host: the C runtime and import
//! libraries, which Zig builds from the MinGW-w64 sources it ships. Zig prints where they
//! are when it links a small program, and they are copied from there.
//!
//! Usage: mingw_inputs <zig> <scratch dir> <output dir>
//!        mingw_inputs blank <library> <output>       only `blankCacheKeys`
const std = @import("std");
const Io = std.Io;

/// Import libraries beyond the C runtime's: what bifrost, SQLite and std.Io call.
const system = [_][]const u8{ "advapi32", "crypt32", "ntdll", "shell32", "user32", "ws2_32" };

/// A static library names each object by its path in Zig's cache, `.../o/<32 hex digits>/x`,
/// and the digits depend on the machine. Zeroing them makes the same build the same file.
pub fn blankCacheKeys(library: []u8) void {
    if (!std.mem.startsWith(u8, library, "!<arch>\n")) return;
    var at: usize = 8;
    while (at + 60 <= library.len) {
        const head = library[at..][0..60];
        const size = std.fmt.parseInt(usize, std.mem.trimEnd(u8, head[48..58], " "), 10) catch return;
        const body = library[at + 60 ..][0..@min(size, library.len - at - 60)];
        // The member `//` holds the names too long for a header.
        if (std.mem.startsWith(u8, head, "// ")) {
            var from: usize = 0;
            while (std.mem.findPos(u8, body, from, "/o/")) |i| : (from = i + 3) {
                const rest = body[i + 3 ..];
                if (rest.len < 33 or rest[32] != '/') continue;
                for (rest[0..32]) |c| {
                    if (!std.ascii.isHex(c)) break;
                } else @memset(rest[0..32], '0');
            }
        }
        at += 60 + size + (size & 1);
    }
}

test blankCacheKeys {
    const names = "a/o/0123456789abcdef0123456789abcdef/x.o/\n";
    const spaces: [46]u8 = @splat(' ');
    var lib = ("!<arch>\n//" ++ spaces ++ "42        `\n" ++ names).*;
    blankCacheKeys(&lib);
    try std.testing.expectEqualStrings("a/o/00000000000000000000000000000000/x.o/\n", lib[68..]);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    if (std.mem.eql(u8, args[1], "blank")) {
        const bytes = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(256 << 20));
        blankCacheKeys(bytes);
        return Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = bytes });
    }
    const zig, const scratch, const out_path = .{ args[1], args[2], args[3] };
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, scratch);
    try cwd.createDirPath(io, out_path);
    var dir = try cwd.openDir(io, scratch, .{});
    defer dir.close(io);
    // A new source each time, or Zig would find the program linked and print nothing.
    const now = Io.Clock.real.now(io).nanoseconds;
    try dir.writeFile(io, .{ .sub_path = "stub.c", .data = try std.fmt.allocPrint(arena, "int main(void) {{ return 0; }} /* {d} */\n", .{now}) });

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ zig, "build-exe", "stub.c", "-target", "x86_64-windows-gnu", "-Osmall", "-fstrip", "--global-cache-dir", "cache", "-lc", "--verbose-link" });
    for (system) |lib| try argv.append(arena, try std.fmt.allocPrint(arena, "-l{s}", .{lib}));
    const ran = try std.process.run(arena, io, .{ .argv = argv.items, .cwd = .{ .path = scratch } });
    if (ran.term != .exited or ran.term.exited != 0) {
        std.log.err("{s}", .{ran.stderr});
        return error.ZigFailed;
    }
    const line = blk: {
        var it = std.mem.splitScalar(u8, ran.stderr, '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "lld-link ")) break :blk l;
        return error.NoLinkLine;
    };
    var out = try cwd.openDir(io, out_path, .{});
    defer out.close(io);
    var copied: usize = 0;
    var words = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ' ');
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "-")) continue;
        const name = std.fs.path.basename(word);
        if (!std.mem.endsWith(u8, name, ".lib") and !std.mem.eql(u8, name, "crt2.obj")) continue;
        const bytes = try dir.readFileAlloc(io, word, arena, .limited(64 << 20));
        blankCacheKeys(bytes);
        try out.writeFile(io, .{ .sub_path = name, .data = bytes });
        copied += 1;
    }
    if (copied < 20) return error.TooFewInputs;

    // Their license goes with them into the bundle.
    const env = try std.process.run(arena, io, .{ .argv = &.{ zig, "env" } });
    const key = ".lib_dir = \"";
    const from = (std.mem.find(u8, env.stdout, key) orelse return error.NoLibDir) + key.len;
    const quoted = env.stdout[from - 1 .. from + (std.mem.findScalar(u8, env.stdout[from..], '"') orelse return error.NoLibDir) + 1];
    const lib_dir = try std.zig.string_literal.parseAlloc(arena, quoted);
    try cwd.copyFile(try std.fs.path.join(arena, &.{ lib_dir, "libc", "mingw", "COPYING" }), out, "MINGW-W64-LICENSE.txt", io, .{});
}
