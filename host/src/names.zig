//! Members whose JSON names Roc cannot spell (`Op.rename`, `Service.rename`). The host
//! translates them where JSON enters and leaves Roc, so Roc, the store and the loaded data
//! only know the Roc names, and callers and services only the JSON names.
const std = @import("std");
const galdr = @import("galdr.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Rename = struct { roc: []const u8, json: []const u8 };

fn toJson(names: []const Rename, roc: []const u8) ?[]const u8 {
    for (names) |n| if (std.mem.eql(u8, n.roc, roc)) return n.json;
    return null;
}

fn toRoc(names: []const Rename, json: []const u8) ?[]const u8 {
    for (names) |n| if (std.mem.eql(u8, n.json, json)) return n.roc;
    return null;
}

/// `[{"roc","json"}...]`. What is wrong with it goes to `why`.
pub fn parse(gpa: Allocator, list: Value, why: *?[]const u8) error{ InvalidDescribe, OutOfMemory }![]const Rename {
    if (list != .array) return error.InvalidDescribe;
    const out = try gpa.alloc(Rename, list.array.items.len);
    for (list.array.items, out, 0..) |v, *n, i| {
        n.* = .{ .roc = galdr.strField(v, "roc") orelse return error.InvalidDescribe, .json = galdr.strField(v, "json") orelse return error.InvalidDescribe };
        const problem: ?[]const u8 = if (std.mem.eql(u8, n.roc, "untrusted") or std.mem.eql(u8, n.json, "untrusted"))
            "\"untrusted\" marks untrusted text and keeps its name"
        else if (std.mem.startsWith(u8, n.json, "_") or n.json.len == 0)
            "a JSON name may not be empty or start with _, which the host keeps"
        else if (std.mem.eql(u8, n.roc, n.json))
            "a rename to the same name"
        else if (toJson(out[0..i], n.roc) != null or toRoc(out[0..i], n.json) != null)
            "two renames share a name"
        else
            null;
        if (problem) |p| why.* = try std.fmt.allocPrint(gpa, "rename of \"{s}\" to \"{s}\": {s}", .{ n.roc, n.json, p });
    }
    return out;
}

/// Rename the properties of `schema` in place. `found[i]` is set when rename `i` applied.
/// Returns a property that two fields would share, if any.
pub fn schema(gpa: Allocator, names: []const Rename, s: *Value, found: []bool) error{OutOfMemory}!?[]const u8 {
    if (s.* != .object) return null;
    if (s.object.getPtr("items")) |items| if (try schema(gpa, names, items, found)) |clash| return clash;
    const props = s.object.getPtr("properties") orelse return null;
    if (props.* != .object) return null;
    var out: std.json.ObjectMap = .empty;
    var it = props.object.iterator();
    while (it.next()) |e| {
        if (try schema(gpa, names, e.value_ptr, found)) |clash| return clash;
        for (names, found) |n, *f| if (std.mem.eql(u8, n.roc, e.key_ptr.*)) {
            f.* = true;
        };
        const name = toJson(names, e.key_ptr.*) orelse e.key_ptr.*;
        if ((try out.fetchPut(gpa, name, e.value_ptr.*)) != null) return name;
    }
    props.* = .{ .object = out };
    if (s.object.getPtr("required")) |req| if (req.* == .array) for (req.array.items) |*r| {
        if (r.* == .string) if (toJson(names, r.string)) |n| {
            r.* = .{ .string = n };
        };
    };
    return null;
}

pub const Direction = enum { to_roc, to_json };

/// `text` with its members renamed. With `shape` (a schema already renamed), only members
/// it knows, so what lies in an `Any` stays as it is; without, all of them. Numbers keep
/// their text. Null when a caller used a renamed field's Roc name: `path` is its pointer.
pub fn rewrite(arena: Allocator, names: []const Rename, shape: ?Value, text: []const u8, to: Direction, path: *[]const u8) error{OutOfMemory}!?[]const u8 {
    var v = std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return text, // Roc says what is wrong with it
    };
    if (!try value(arena, names, shape, &v, to, path)) return null;
    return try std.json.Stringify.valueAlloc(arena, v, .{});
}

fn value(arena: Allocator, names: []const Rename, shape: ?Value, v: *Value, to: Direction, path: *[]const u8) error{OutOfMemory}!bool {
    const here = path.*;
    switch (v.*) {
        .array => |a| {
            const items = if (shape) |s| galdr.field(s, "items") orelse return true else null;
            for (a.items, 0..) |*item, i| {
                path.* = try std.fmt.allocPrint(arena, "{s}/{d}", .{ here, i });
                if (!try value(arena, names, items, item, to, path)) return false;
            }
        },
        .object => {
            const props = if (shape) |s| galdr.field(s, "properties") orelse return true else null;
            var out: std.json.ObjectMap = .empty;
            var it = v.object.iterator();
            while (it.next()) |e| {
                const key = e.key_ptr.*;
                path.* = try pointer(arena, here, key);
                const new = switch (to) {
                    .to_roc => toRoc(names, key) orelse key,
                    .to_json => toJson(names, key) orelse key,
                };
                if (props) |p| {
                    if (galdr.field(p, if (to == .to_roc) key else new)) |inner| {
                        if (!try value(arena, names, inner, e.value_ptr, to, path)) return false;
                        try out.put(arena, new, e.value_ptr.*);
                        continue;
                    }
                    if (to == .to_roc and toJson(names, key) != null) return false;
                    try out.put(arena, key, e.value_ptr.*);
                } else {
                    if (!try value(arena, names, null, e.value_ptr, to, path)) return false;
                    // Another member already has the name: the renamed one wins.
                    if (new.ptr == key.ptr and out.contains(key)) continue;
                    try out.put(arena, new, e.value_ptr.*);
                }
            }
            v.* = .{ .object = out };
        },
        else => {},
    }
    path.* = here;
    return true;
}

fn pointer(arena: Allocator, here: []const u8, key: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, here);
    try out.append(arena, '/');
    for (key) |c| switch (c) {
        '~' => try out.appendSlice(arena, "~0"),
        '/' => try out.appendSlice(arena, "~1"),
        else => try out.append(arena, c),
    };
    return out.items;
}

/// A JSON Pointer that names Roc fields, with their JSON names.
pub fn renamePointer(arena: Allocator, names: []const Rename, p: []const u8) error{OutOfMemory}![]const u8 {
    if (names.len == 0 or p.len == 0) return p;
    var out: []const u8 = "";
    var it = std.mem.splitScalar(u8, p[1..], '/');
    // A part no rename touches keeps its escapes.
    while (it.next()) |part| out = if (toJson(names, part)) |n| try pointer(arena, out, n) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ out, part });
    return out;
}

const testing = std.testing;

test "renames: schemas, input, output and pointers; Any stays as it is" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const names: []const Rename = &.{ .{ .roc = "vat_id", .json = "vat-id" }, .{ .roc = "lines", .json = "Lines/All" } };
    var s = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"object","properties":{"vat_id":{"type":"string"},"lines":{"type":"array","items":{"type":"object","properties":{"vat_id":{"type":"string"}},"required":["vat_id"]}},"extra":{}},"required":["extra","lines","vat_id"]}
    , .{});
    var found = [_]bool{ false, false };
    try testing.expectEqual(null, try schema(a, names, &s, &found));
    try testing.expectEqual([2]bool{ true, true }, found);
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"vat-id":{"type":"string"},"Lines/All":{"type":"array","items":{"type":"object","properties":{"vat-id":{"type":"string"}},"required":["vat-id"]}},"extra":{}},"required":["extra","Lines/All","vat-id"]}
    , try std.json.Stringify.valueAlloc(a, s, .{}));

    const json =
        \\{"vat-id":"x","Lines/All":[{"vat-id":"y"}],"extra":{"vat-id":1.50,"vat_id":123456789012345678901234567890}}
    ;
    const roc =
        \\{"vat_id":"x","lines":[{"vat_id":"y"}],"extra":{"vat-id":1.50,"vat_id":123456789012345678901234567890}}
    ;
    var path: []const u8 = "";
    try testing.expectEqualStrings(roc, (try rewrite(a, names, s, json, .to_roc, &path)).?);
    try testing.expectEqualStrings(json, (try rewrite(a, names, s, roc, .to_json, &path)).?);
    try testing.expectEqual(null, try rewrite(a, names, s, "{\"Lines/All\":[{},{\"vat_id\":\"y\"}]}", .to_roc, &path));
    try testing.expectEqualStrings("/Lines~1All/1/vat_id", path);
    path = "";
    // An unknown member stays, for Roc to refuse.
    try testing.expectEqualStrings("{\"nope\":{\"vat-id\":1}}", (try rewrite(a, names, s, "{\"nope\":{\"vat-id\":1}}", .to_roc, &path)).?);
    try testing.expectEqualStrings("/Lines~1All/1/vat-id", try renamePointer(a, names, "/lines/1/vat_id"));
    // Without a schema (services): every member.
    try testing.expectEqualStrings("{\"a\":[{\"vat-id\":1}]}", (try rewrite(a, names, null, "{\"a\":[{\"vat_id\":1}]}", .to_json, &path)).?);
    try testing.expectEqualStrings("{\"vat_id\":2}", (try rewrite(a, names, null, "{\"vat_id\":1,\"vat-id\":2}", .to_roc, &path)).?);
}
