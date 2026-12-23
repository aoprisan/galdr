//! galdr's op adapter: turns the Roc app's descriptors into bifrost_host routes and
//! runs one call as load -> queries -> decide -> effects.
//!
//! Roc is reached only through a `Runtime` (three functions on JSON strings), so this
//! file is tested with a Zig fake and the real binary plugs in the Roc entrypoints.
//! Every call runs inside `App.run`, which holds the store mutex and one SQLite
//! transaction: reads, decide and writes see one consistent snapshot, and a failure
//! anywhere rolls back every write.
const std = @import("std");
const host = @import("bifrost_host");
const outside = @import("outside.zig");
const rename = @import("names.zig");
pub const sources = @import("sources.zig");

/// The outside services ops reach through `Effect.external` (`outside.zig`).
pub const externals = outside.externals;
pub const startServices = outside.goLive;
pub const standInServices = outside.standIn;
pub const stopServices = outside.stop;

/// The app's pure entrypoints. Each returns JSON allocated from `arena`.
pub const Runtime = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8) error{OutOfMemory}![]const u8,
    decide: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8,
};

/// Effect classes an op may declare (agent-contract section 1).
pub const Class = enum { read, write, external, money, irreversible };

pub const ErrorInfo = struct { code: []const u8, title: []const u8, next: []const host.Next };

/// What the host needs from one op descriptor.
pub const OpInfo = struct {
    name: []const u8,
    classes: std.EnumSet(Class),
    key_required: bool,
    errors: []const ErrorInfo,
    /// The descriptor as served at `/_agent/ops/{name}`.
    json: []const u8,
    /// The same descriptor, parsed (for the generated discovery documents).
    value: std.json.Value,
    /// The output has a top-level `next_cursor` (`Page`): the host moves it to the
    /// envelope.
    pages: bool,
    /// The descriptor says `"job": true` (`Op.job`): a live call runs in the background.
    job: bool = false,
    /// The op's `money` and `irreversible` classes: a live call waits for a human
    /// approval (bifrost's gate) unless the app runs with auto-approve.
    gated: []const host.EffectKind = &.{},
    /// The descriptor's `cost` (`Op.cost`): units one call spends from the caller's budget.
    cost: u32 = 0,
    /// The op's plain HTTP route (`Op.http`, `docs/rest-bindings.md`), if it has one.
    http: ?host.rest.Binding = null,
    /// Who may call it: the descriptor's `auth` (`Op.auth`). The caller's subject
    /// reaches `decide` as `loaded.caller`.
    auth: host.Auth = .none,
    /// What `loaded.request` carries (`Op.context`).
    context: host.Context = .{},
    /// The op runs on the live channel only (`Op.live_command`, `Op.live_connect`):
    /// hidden from `/op`, MCP and discovery.
    live: ?Live = null,
    /// Only `<app> call` runs it (`Op.operator`): it has no route in a server.
    operator: bool = false,
    /// Which calls keep a trace (`Op.trace`); null: `GALDR_TRACE`.
    trace: ?host.TraceMode = null,
    /// The HTTP services the op may call (`Op.calls`).
    services: []const outside.Http = &.{},
    /// The server calls it once in each interval of this many nanoseconds (`Op.every`).
    every_ns: ?i64 = null,
    /// Fields called something else in JSON than in Roc (`Op.rename`). The schemas in
    /// `value` have the JSON names.
    renames: []const rename.Rename = &.{},

    pub const Live = struct { command: []const u8, connect: bool };

    /// Whether callers can see and call it: not a live-channel, scheduled or operator op.
    pub fn public(op: *const OpInfo) bool {
        return op.live == null and op.every_ns == null and !op.operator;
    }

    fn errorInfo(op: *const OpInfo, code: []const u8) ?ErrorInfo {
        for (op.errors) |e| if (std.mem.eql(u8, e.code, code)) return e;
        return null;
    }
};

/// Routes are plain function pointers with no context, so each op gets one of
/// `max_ops` comptime trampolines that index the installed table.
pub const max_ops = 256;

var g_ops: []const OpInfo = &.{};
var g_runtime: Runtime = undefined;

/// The parsed output of `roc_describe`.
pub const App = struct {
    ops: []const OpInfo,
    /// Contract problems the platform found (`Op.check`); the host refuses to serve
    /// while there are any.
    problems: []const []const u8,
    /// Gated ops that wait for a human even under auto-approve (`Op.no_auto_approve`).
    no_auto_approve: []const []const u8 = &.{},
    /// `[descriptor...]`, served at `/_agent/ops`.
    ops_index: []const u8,
    descriptors: []const host.Descriptor,
    /// The app's sources (`Source.define`), run by `sources.install`.
    sources: []const sources.Info = &.{},
    /// Every HTTP service an op declares (`Op.calls`), once each.
    services: []const outside.Http = &.{},
    /// The indexes the ops declare (`Op.index`), by table.
    indexes: []const host.queries.TableIndexes = &.{},
    /// Changes to stored rows (`Migration.define`), oldest first.
    migrations: []const MigrationInfo = &.{},
};

/// One declared migration; `change` runs in Roc.
pub const MigrationInfo = struct { name: []const u8, table: []const u8, to: []const u8 };

/// Migration name, row JSON -> `{"ok":true,"row":{...}}` (no `row`: delete it) or an error.
pub const MigrateFn = *const fn (arena: std.mem.Allocator, name: []const u8, row: []const u8) error{OutOfMemory}![]const u8;

/// The declared migrations as bifrost runs them. `infos` must outlive the result.
pub fn migrations(arena: std.mem.Allocator, infos: []const MigrationInfo, comptime change: MigrateFn) ![]const host.migrate.Migration {
    const run = struct {
        fn f(ctx: ?*const anyopaque, a: std.mem.Allocator, id: []const u8, row: []const u8) anyerror!?[]const u8 {
            const info: *const MigrationInfo = @ptrCast(@alignCast(ctx.?));
            const r = parseReply(a, try change(a, info.name, row)) orelse return error.InvalidReply;
            if (!r.ok) {
                const err = field(r.value, "error") orelse .null;
                std.log.scoped(.galdr).warn("migration \"{s}\", row \"{s}\": {s}", .{ info.name, id, strField(err, "title") orelse "failed" });
                return error.RowRefused;
            }
            const new = field(r.value, "row") orelse return null;
            if (new != .object) return error.RowIsNoRecord;
            return try std.json.Stringify.valueAlloc(a, new, .{});
        }
    }.f;
    const out = try arena.alloc(host.migrate.Migration, infos.len);
    for (infos, out) |*i, *o| o.* = .{ .name = i.name, .table = i.table, .to = if (std.mem.eql(u8, i.table, i.to)) null else i.to, .ctx = i, .change = run };
    return out;
}

pub const DescribeError = error{ InvalidDescribe, TooManyOps, TooManySources, OutOfMemory };

/// Parse `roc_describe` JSON. `gpa` owns the result for the process lifetime.
pub fn parseDescribe(gpa: std.mem.Allocator, json: []const u8) DescribeError!App {
    const root = std.json.parseFromSliceLeaky(std.json.Value, gpa, json, .{ .allocate = .alloc_always }) catch return error.InvalidDescribe;
    if (root != .object) return error.InvalidDescribe;
    const ops_v = root.object.get("ops") orelse return error.InvalidDescribe;
    if (ops_v != .array) return error.InvalidDescribe;
    const items = ops_v.array.items;
    if (items.len > max_ops) return error.TooManyOps;

    var rename_problems: std.ArrayList([]const u8) = .empty;
    const ops = try gpa.alloc(OpInfo, items.len);
    const descs = try gpa.alloc(host.Descriptor, items.len);
    for (items, ops, descs) |d, *op, *desc| {
        if (d != .object) return error.InvalidDescribe;
        const name = try str(d, "name");
        var classes: std.EnumSet(Class) = .empty;
        for (try arr(d, "effects")) |e| {
            if (e != .string) return error.InvalidDescribe;
            classes.insert(std.meta.stringToEnum(Class, e.string) orelse return error.InvalidDescribe);
        }
        const errs_v = try arr(d, "errors");
        const errs = try gpa.alloc(ErrorInfo, errs_v.len);
        for (errs_v, errs) |ev, *e| {
            const next_v = try arr(ev, "next");
            const next = try gpa.alloc(host.Next, next_v.len);
            for (next_v, next) |nv, *n| n.* = .{ .op = try str(nv, "op"), .why = try str(nv, "why") };
            const code = try str(ev, "code");
            e.* = .{ .code = code, .title = if (strField(ev, "title")) |t| t else try titleOf(gpa, code), .next = next };
        }
        const pages = try liftCursor(gpa, d);
        const renames = try renameSchemas(gpa, name, d, root.object.get("renames"), &rename_problems);
        var gated: std.ArrayList(host.EffectKind) = .empty;
        if (classes.contains(.money)) try gated.append(gpa, .money);
        if (classes.contains(.irreversible)) try gated.append(gpa, .irreversible);
        const cost: u32 = if (d.object.get("cost")) |c| (if (c == .integer and c.integer >= 0 and c.integer <= std.math.maxInt(u32)) @intCast(c.integer) else return error.InvalidDescribe) else 0;
        const job = if (d.object.get("job")) |j| (if (j == .bool) j.bool else return error.InvalidDescribe) else false;
        const auth: host.Auth = if (d.object.get("auth")) |v|
            (if (v == .string) std.meta.stringToEnum(host.Auth, v.string) orelse return error.InvalidDescribe else return error.InvalidDescribe)
        else
            .none;
        const doc_json = std.json.Stringify.valueAlloc(gpa, d, .{}) catch return error.OutOfMemory;
        op.* = .{
            .name = name,
            .classes = classes,
            .key_required = std.mem.eql(u8, try str(d, "idempotency"), "key_required"),
            .errors = errs,
            .json = doc_json,
            .value = d,
            .pages = pages,
            .job = job,
            .gated = gated.items,
            .cost = cost,
            .auth = auth,
            .renames = renames,
        };
        desc.* = .{ .name = name, .json = doc_json };
    }

    var problems: []const []const u8 = &.{};
    if (root.object.get("problems")) |p| {
        if (p != .array) return error.InvalidDescribe;
        const out = try gpa.alloc([]const u8, p.array.items.len);
        for (p.array.items, out) |v, *o| o.* = if (v == .string) v.string else return error.InvalidDescribe;
        problems = out;
    }

    if (rename_problems.items.len > 0) problems = try std.mem.concat(gpa, []const u8, &.{ problems, rename_problems.items });
    if (root.object.get("http")) |h| problems = try bindRoutes(gpa, ops, h, problems);
    const srcs = try sources.parse(gpa, root);
    const src_problems = try sources.problems(gpa, srcs);
    if (src_problems.len > 0) problems = try std.mem.concat(gpa, []const u8, &.{ problems, src_problems });
    if (root.object.get("context")) |list| {
        if (list != .array) return error.InvalidDescribe;
        for (list.array.items) |cv| {
            const name = try str(cv, "op");
            for (ops) |*o| if (std.mem.eql(u8, o.name, name)) {
                o.context = .{
                    .request = if (cv.object.get("request")) |b| b == .bool and b.bool else false,
                    .presence = if (cv.object.get("presence")) |b| b == .bool and b.bool else false,
                };
            };
        }
    }

    if (root.object.get("live")) |list| {
        if (list != .array) return error.InvalidDescribe;
        for (list.array.items) |lv| {
            const name = try str(lv, "op");
            for (ops) |*o| if (std.mem.eql(u8, o.name, name)) {
                o.live = .{ .command = try str(lv, "command"), .connect = if (lv.object.get("connect")) |b| b == .bool and b.bool else false };
            };
        }
    }

    if (root.object.get("every")) |list| {
        if (list != .array) return error.InvalidDescribe;
        for (list.array.items) |ev| {
            const name = try str(ev, "op");
            const ms = field(ev, "every_ms") orelse return error.InvalidDescribe;
            if (ms != .integer or ms.integer < 1) return error.InvalidDescribe;
            for (ops) |*o| if (std.mem.eql(u8, o.name, name)) {
                o.every_ns = ms.integer *| std.time.ns_per_ms;
            };
        }
    }

    if (root.object.get("operator")) |list| {
        if (list != .array) return error.InvalidDescribe;
        for (list.array.items) |v| {
            if (v != .string) return error.InvalidDescribe;
            for (ops) |*o| if (std.mem.eql(u8, o.name, v.string)) {
                o.operator = true;
            };
        }
    }

    if (root.object.get("trace")) |list| {
        if (list != .array) return error.InvalidDescribe;
        for (list.array.items) |tv| {
            const name = try str(tv, "op");
            const mode = std.meta.stringToEnum(host.TraceMode, try str(tv, "mode")) orelse return error.InvalidDescribe;
            for (ops) |*o| if (std.mem.eql(u8, o.name, name)) {
                o.trace = mode;
            };
        }
    }

    var services: std.ArrayList(outside.Http) = .empty;
    if (root.object.get("calls")) |list| {
        if (list != .array) return error.InvalidDescribe;
        var found: std.ArrayList([]const u8) = .empty;
        try found.appendSlice(gpa, problems);
        for (list.array.items) |cv| {
            const name = try str(cv, "op");
            const own = try outside.parse(gpa, name, field(cv, "services") orelse return error.InvalidDescribe, &found);
            for (ops) |*o| if (std.mem.eql(u8, o.name, name)) {
                o.services = own;
            };
            next: for (own) |s| {
                for (services.items) |known| if (std.mem.eql(u8, known.name, s.name)) {
                    if (!outside.same(known, s)) try found.append(gpa, try std.fmt.allocPrint(gpa, "{s}: service {s} differs from another op's; declare it once and list it on both (rule service-one-meaning)", .{ name, s.name }));
                    continue :next;
                };
                try services.append(gpa, s);
            }
        }
        problems = found.items;
    }

    var indexes: std.ArrayList(host.queries.TableIndexes) = .empty;
    if (root.object.get("indexes")) |list| {
        if (list != .array) return error.InvalidDescribe;
        var found: std.ArrayList([]const u8) = .empty;
        try found.appendSlice(gpa, problems);
        for (list.array.items) |iv| {
            const table = try str(iv, "table");
            const names = field(iv, "fields") orelse return error.InvalidDescribe;
            if (names != .array) return error.InvalidDescribe;
            const fields = try gpa.alloc([]const u8, names.array.items.len);
            for (names.array.items, fields) |v, *o| {
                o.* = if (v == .string) v.string else return error.InvalidDescribe;
                if (badName(table) or badName(o.*)) try found.append(gpa, try std.fmt.allocPrint(gpa, "an index on {f}, field {f}: names are not empty and have no quotes, backslashes or control characters (rule index-fields)", .{ std.json.fmt(table, .{}), std.json.fmt(o.*, .{}) }));
            }
            try addIndex(gpa, &indexes, table, fields);
        }
        problems = found.items;
    }

    var moves: std.ArrayList(MigrationInfo) = .empty;
    if (root.object.get("migrations")) |list| {
        if (list != .array) return error.InvalidDescribe;
        for (list.array.items) |m| {
            const info: MigrationInfo = .{ .name = try str(m, "name"), .table = try str(m, "table"), .to = try str(m, "to") };
            const why: ?[]const u8 = if (info.name.len == 0 or info.table.len == 0 or info.to.len == 0)
                "needs a name, a table and a table to write to"
            else for (moves.items) |o| {
                if (std.mem.eql(u8, o.name, info.name)) break "is declared twice";
            } else null;
            if (why) |w| problems = try std.mem.concat(gpa, []const u8, &.{ problems, &.{try std.fmt.allocPrint(gpa, "migration \"{s}\" {s} (rule migration-name)", .{ info.name, w })} });
            try moves.append(gpa, info);
        }
    }

    var no_auto: []const []const u8 = &.{};
    if (root.object.get("no_auto_approve")) |p| {
        if (p != .array) return error.InvalidDescribe;
        const out = try gpa.alloc([]const u8, p.array.items.len);
        for (p.array.items, out) |v, *o| o.* = if (v == .string) v.string else return error.InvalidDescribe;
        no_auto = out;
    }

    // Live-channel, scheduled and operator ops are not in the published contract.
    var public: std.ArrayList(host.Descriptor) = .empty;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    aw.writer.writeAll("[") catch return error.OutOfMemory;
    for (ops, descs) |op, desc| {
        if (!op.public()) continue;
        if (public.items.len > 0) aw.writer.writeAll(",") catch return error.OutOfMemory;
        aw.writer.writeAll(op.json) catch return error.OutOfMemory;
        try public.append(gpa, desc);
    }
    aw.writer.writeAll("]") catch return error.OutOfMemory;
    return .{ .ops = ops, .problems = problems, .no_auto_approve = no_auto, .ops_index = aw.written(), .descriptors = public.items, .sources = srcs, .services = services.items, .indexes = indexes.items, .migrations = moves.items };
}

/// Op `name`'s renames, applied to its schemas in `d`.
fn renameSchemas(gpa: std.mem.Allocator, name: []const u8, d: std.json.Value, list: ?std.json.Value, problems: *std.ArrayList([]const u8)) DescribeError![]const rename.Rename {
    const all = list orelse return &.{};
    if (all != .array) return error.InvalidDescribe;
    const fields = for (all.array.items) |v| {
        if (std.mem.eql(u8, try str(v, "op"), name)) break field(v, "fields") orelse return error.InvalidDescribe;
    } else return &.{};
    var why: ?[]const u8 = null;
    const renames = try rename.parse(gpa, fields, &why);
    const found = try gpa.alloc(bool, renames.len);
    @memset(found, false);
    for ([_][]const u8{ "input_schema", "output_schema" }) |key| {
        const schema = d.object.getPtr(key) orelse return error.InvalidDescribe;
        if (try rename.schema(gpa, renames, schema, found)) |clash| why = try std.fmt.allocPrint(gpa, "two fields would be called \"{s}\" in {s}", .{ clash, key });
    }
    for (renames, found) |r, f| if (!f and why == null) {
        why = try std.fmt.allocPrint(gpa, "no field is called \"{s}\"", .{r.roc});
    };
    if (why) |w| try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: {s} (rule rename-field)", .{ name, w }));
    return renames;
}

/// Add an index to its table's; several ops may declare the same one.
fn addIndex(gpa: std.mem.Allocator, all: *std.ArrayList(host.queries.TableIndexes), table: []const u8, fields: host.queries.Index) error{OutOfMemory}!void {
    const t = for (all.items) |*t| {
        if (std.mem.eql(u8, t.table, table)) break t;
    } else blk: {
        try all.append(gpa, .{ .table = table, .indexes = &.{} });
        break :blk &all.items[all.items.len - 1];
    };
    for (t.indexes) |known| {
        if (known.len == fields.len and for (known, fields) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true) return;
    }
    t.indexes = try std.mem.concat(gpa, host.queries.Index, &.{ t.indexes, &.{fields} });
}

/// Parse the `http` list of `roc_describe` (`Op.http`) into the ops' bindings, and
/// check each one with bifrost's rules (`host.rest.check`, `host.rest.duplicate`): a
/// violation becomes a contract problem, so the host refuses to serve.
fn bindRoutes(gpa: std.mem.Allocator, ops: []OpInfo, list: std.json.Value, problems_in: []const []const u8) DescribeError![]const []const u8 {
    if (list != .array) return error.InvalidDescribe;
    var problems: std.ArrayList([]const u8) = .empty;
    try problems.appendSlice(gpa, problems_in);
    for (list.array.items) |h| {
        const name = try str(h, "op");
        const op = for (ops) |*o| {
            if (std.mem.eql(u8, o.name, name)) break o;
        } else {
            try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: has a route but no such op is declared", .{name}));
            continue;
        };
        const method_s = try str(h, "method");
        const method = std.meta.stringToEnum(host.rest.Method, method_s) orelse return error.InvalidDescribe;
        const path = try str(h, "path");
        const status_v = h.object.get("status") orelse return error.InvalidDescribe;
        if (status_v != .integer or status_v.integer < 0 or status_v.integer > 999) return error.InvalidDescribe;
        const location = try str(h, "location");
        const errs_v = try arr(h, "errors");
        const errs = try gpa.alloc(host.rest.ErrorStatus, errs_v.len);
        for (errs_v, errs) |ev, *e| {
            const st = (if (ev == .object) ev.object.get("status") else null) orelse return error.InvalidDescribe;
            if (st != .integer or st.integer < 0 or st.integer > 999) return error.InvalidDescribe;
            e.* = .{ .code = try str(ev, "code"), .status = @intCast(st.integer) };
        }
        const out_fields = try propertyNames(gpa, op.value, "output_schema");
        const status: u16 = if (status_v.integer != 0) @intCast(status_v.integer) else if (out_fields != null and out_fields.?.len == 0 and !op.pages) 204 else 200;
        const body_field = strField(h, "body_field") orelse "";
        const body: host.rest.Body = if (strField(h, "body")) |mode|
            (if (std.mem.eql(u8, mode, "value")) .{ .value = body_field } else if (std.mem.eql(u8, mode, "raw")) .{ .raw = body_field } else if (std.mem.eql(u8, mode, "members")) .members else return error.InvalidDescribe)
        else
            .members;
        const max_body: ?usize = if (h.object.get("max_body")) |mb|
            (if (mb == .integer and mb.integer >= 0) (if (mb.integer == 0) null else @as(usize, @intCast(mb.integer))) else return error.InvalidDescribe)
        else
            null;
        const binding: host.rest.Binding = .{
            .method = method,
            .path = path,
            .status = status,
            .location = if (location.len > 0) location else null,
            .key = if (std.mem.eql(u8, try str(h, "key"), "optional")) .optional else .required,
            .errors = errs,
            .fields = try inputFields(gpa, op.value),
            .body = body,
            .max_body = max_body,
        };
        const codes = try gpa.alloc([]const u8, op.errors.len);
        for (op.errors, codes) |e, *c| c.* = e.code;
        const facts: host.rest.OpFacts = .{
            .read_only = op.classes.count() == 1 and op.classes.contains(.read),
            .gated = op.gated.len > 0,
            .error_codes = codes,
            .output_fields = out_fields,
        };
        if (host.rest.check(binding, facts)) |v| {
            const subject = if (v.subject.len > 0) try std.fmt.allocPrint(gpa, " ({s})", .{v.subject}) else "";
            try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: binds {s} {s}: {s}{s} (rule {s})", .{ name, method_s, path, v.message, subject, v.rule }));
        } else if (op.http != null) {
            try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: has more than one route", .{name}));
        } else op.http = binding;
    }
    // Rule http-route-duplicate: `duplicate` only reads `Route.http`.
    const routes = try gpa.alloc(host.Route, ops.len);
    for (ops, routes) |op, *r| r.* = .{ .name = op.name, .call = trampolines[0], .http = op.http };
    if (host.rest.duplicate(routes)) |pair| {
        const b = ops[pair[1]].http.?;
        try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s} and {s} both bind {s} {s} (rule http-route-duplicate)", .{ ops[pair[0]].name, ops[pair[1]].name, @tagName(b.method), b.path }));
    }
    return problems.items;
}

/// Top-level property names of a descriptor schema, or null when it has none listed.
fn propertyNames(gpa: std.mem.Allocator, d: std.json.Value, key: []const u8) DescribeError!?[]const []const u8 {
    const schema = d.object.get(key) orelse return null;
    if (schema != .object) return null;
    const props = schema.object.get("properties") orelse return null;
    if (props != .object) return null;
    const out = try gpa.alloc([]const u8, props.object.count());
    for (props.object.keys(), out) |k, *o| o.* = k;
    return out;
}

/// The input's top-level fields with the kind a path or query string converts to.
fn inputFields(gpa: std.mem.Allocator, d: std.json.Value) DescribeError![]const host.rest.Field {
    const schema = d.object.get("input_schema") orelse return &.{};
    if (schema != .object) return &.{};
    const props = schema.object.get("properties") orelse return &.{};
    if (props != .object) return &.{};
    const out = try gpa.alloc(host.rest.Field, props.object.count());
    var it = props.object.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) out[i] = .{ .name = e.key_ptr.*, .kind = kindOf(e.value_ptr.*) };
    return out;
}

/// `{"type":"integer"}`, `{"type":["integer","null"]}` or an `anyOf` with one non-null
/// member -> `.integer`; anything else (objects, arrays, unions) -> `.other`.
fn kindOf(schema: std.json.Value) host.rest.Kind {
    if (schema != .object) return .other;
    if (schema.object.get("type")) |t| switch (t) {
        .string => |name| return kindNamed(name),
        .array => |a| {
            var kind: ?host.rest.Kind = null;
            for (a.items) |v| {
                if (v != .string) return .other;
                if (std.mem.eql(u8, v.string, "null")) continue;
                if (kind != null) return .other;
                kind = kindNamed(v.string);
            }
            return kind orelse .other;
        },
        else => return .other,
    };
    if (schema.object.get("anyOf") orelse schema.object.get("oneOf")) |any| if (any == .array) {
        var kind: ?host.rest.Kind = null;
        for (any.array.items) |m| {
            if (m == .object) if (m.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "null")) continue;
            if (kind != null) return .other;
            kind = kindOf(m);
        }
        return kind orelse .other;
    };
    return .other;
}

fn kindNamed(name: []const u8) host.rest.Kind {
    return std.meta.stringToEnum(host.rest.Kind, name) orelse .other;
}

/// When the descriptor's output schema has a top-level `next_cursor` (see platform
/// `Page`), take it out of the schema: it travels in the envelope, not in `data`.
fn liftCursor(gpa: std.mem.Allocator, d: std.json.Value) DescribeError!bool {
    const out = d.object.getPtr("output_schema") orelse return error.InvalidDescribe;
    if (out.* != .object) return false;
    const props = out.object.getPtr("properties") orelse return false;
    if (props.* != .object or !props.object.orderedRemove("next_cursor")) return false;
    if (out.object.getPtr("required")) |req| if (req.* == .array) {
        var kept: std.json.Array = .init(gpa);
        for (req.array.items) |r| if (!(r == .string and std.mem.eql(u8, r.string, "next_cursor"))) try kept.append(r);
        req.* = .{ .array = kept };
    };
    return true;
}

fn str(v: std.json.Value, key: []const u8) DescribeError![]const u8 {
    if (v != .object) return error.InvalidDescribe;
    const f = v.object.get(key) orelse return error.InvalidDescribe;
    return if (f == .string) f.string else error.InvalidDescribe;
}

fn arr(v: std.json.Value, key: []const u8) DescribeError![]const std.json.Value {
    if (v != .object) return error.InvalidDescribe;
    const f = v.object.get(key) orelse return error.InvalidDescribe;
    return if (f == .array) f.array.items else error.InvalidDescribe;
}

var route_table: [max_ops + 1]host.Route = undefined;

/// Install the op table and runtime, and return a route for every op a server serves:
/// all but the operator ops. Call once before serving (not thread-safe); the routes read
/// the installed table.
pub fn install(app: App, runtime: Runtime) []const host.Route {
    return installFor(app, runtime, .serve);
}

/// `install` for `<app> call` (`operate`: the operator ops too) and for replays.
pub fn installFor(app: App, runtime: Runtime, purpose: enum { serve, operate }) []const host.Route {
    g_ops = app.ops;
    g_runtime = runtime;
    outside.install(app.services);
    var n: usize = 0;
    for (app.ops, 0..) |op, i| {
        if (op.operator and purpose == .serve) continue;
        route_table[n] = .{
            .name = op.name,
            .call = trampolines[i],
            .idempotency_key_required = op.key_required,
            .gated_effects = op.gated,
            // Roc counts references atomically, so its code may run on several threads.
            .reads_only = op.classes.count() == 1 and op.classes.contains(.read),
            .job = op.job,
            .cost = op.cost,
            .http = op.http,
            .auth = op.auth,
            .context = op.context,
            .live = op.live != null,
            .trace = op.trace,
            .every_ns = op.every_ns,
        };
        n += 1;
    }
    if (app.sources.len == 0) return route_table[0..n];
    // `/_agent/sources/{name}`: a REST-only route (hidden from `/op` and MCP).
    route_table[n] = sources.route();
    return route_table[0 .. n + 1];
}

fn routeFor(comptime i: usize) *const fn (*const host.Call) host.Outcome {
    return struct {
        fn call(c: *const host.Call) host.Outcome {
            return callOp(&g_ops[i], c);
        }
    }.call;
}

const trampolines = blk: {
    var t: [max_ops]*const fn (*const host.Call) host.Outcome = undefined;
    for (0..max_ops) |i| t[i] = routeFor(i);
    break :blk t;
};

/// Replay one recorded call (the JSON of `GET /_agent/trace/{id}/replay`): a fresh
/// in-memory store holds exactly what the call read, the op runs again through
/// `runtime` with the recorded input, idempotency key and clock, and the decision is
/// compared with the recorded one. Run it on a deterministic `io` (`host.Sim`) so plan
/// tokens and expiry are reproducible; they are not part of the decision anyway.
pub fn replay(io: std.Io, app: App, runtime: Runtime, arena: std.mem.Allocator, record_json: []const u8) !host.Replayed {
    return host.replay(io, installFor(app, runtime, .operate), arena, record_json);
}

/// One call: never fails; every failure is a Problem.
fn callOp(op: *const OpInfo, c: *const host.Call) host.Outcome {
    return runOp(op, c) catch |err| switch (err) {
        error.OutOfMemory => .{ .err = internal("out of memory", true) },
        error.StoreFailed => .{ .err = internal("the store failed", true) },
    };
}

pub const RunError = error{ OutOfMemory, StoreFailed };

fn runOp(op: *const OpInfo, c: *const host.Call) RunError!host.Outcome {
    const arena = c.arena;

    // Approvals (money, irreversible) are bifrost's gate: by the time this runs live,
    // a human approved the call or the app auto-approves (`OpInfo.gated`).

    // 0. The host passes the caller and the request context as the input members
    // `_caller` and `_request`; Roc ops get them in `loaded` instead.
    const split = try splitInput(arena, c.body);
    var bad_path: []const u8 = "";
    const input = if (op.renames.len == 0) split.input else (try rename.rewrite(arena, op.renames, field(op.value, "input_schema"), split.input, .to_roc, &bad_path)) orelse {
        var p = host.Problem.framework(400, "invalid_input", "unknown field");
        p.path = bad_path;
        return .{ .err = p };
    };

    // 1. load: input -> queries.
    const load_json = try g_runtime.load(g_runtime.ctx, arena, op.name, input);
    const load = parseReply(arena, load_json) orelse return .{ .err = internal("roc_load returned invalid JSON", false) };
    if (!load.ok) return .{ .err = try problemFrom(arena, op, load.value) };
    const queries = field(load.value, "queries") orelse return .{ .err = internal("roc_load returned no queries", false) };
    if (queries != .array) return .{ .err = internal("roc_load queries is not a list", false) };
    // A job's input check before it is queued: `load` parsed and checked the input.
    if (c.validate_only) return .{ .ok = .{ .data = "null" } };

    // 2. run the queries; build `loaded`.
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    w.writeByte('{') catch return error.OutOfMemory;
    if (try writeQueries(w, arena, c.tx, queries.array.items, split.caller, c.now_ns)) |p| return .{ .err = p };
    w.writeAll("\"idempotency_key\":") catch return error.OutOfMemory;
    writeJsonStr(w, c.idempotency_key orelse "") catch return error.OutOfMemory;
    w.writeAll(",\"now\":") catch return error.OutOfMemory;
    writeJsonStr(w, try nowRfc3339(arena, c.now_ns)) catch return error.OutOfMemory;
    w.print(",\"now_ms\":{d}", .{@divFloor(c.now_ns, std.time.ns_per_ms)}) catch return error.OutOfMemory;
    w.writeAll(",\"caller\":") catch return error.OutOfMemory;
    writeJsonStr(w, split.caller) catch return error.OutOfMemory;
    w.print(",\"request\":{s}", .{split.request}) catch return error.OutOfMemory;
    const base = aw.written();

    // 3. decide.
    var decided = switch (try decideOnce(op, c, input, try std.fmt.allocPrint(arena, "{s}}}", .{base}))) {
        .decision => |d| d,
        .outcome => |o| return o,
    };

    // 4. outside calls: decide in rounds (docs/DECISIONS.md). A decision names calls; the
    // host makes them through the Tx (a plan gets each service's planned response, a
    // replay the recorded one) and decides again with the responses in
    // `loaded.external`, keyed by label or by service name with `.` as `_`. That decision
    // repeats the calls already made and may add more (a receipt once the charge went
    // through). The one that adds none counts.
    var calls = try externalEffects(arena, decided.effects);
    var made: usize = 0;
    var ew: std.Io.Writer.Allocating = .init(arena);
    ew.writer.writeAll(",\"external\":{") catch return error.OutOfMemory;
    // Subjects whose old credentials were withdrawn before they got a new one.
    var withdrawn: std.array_hash_map.String(void) = .empty;
    while (made < calls.len) {
        if (calls.len > max_calls) {
            var p = internal("too many outside calls", false);
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned {d} outside calls; the limit is {d}", .{ op.name, calls.len, max_calls });
            return .{ .err = p };
        }
        for (calls[made..], made..) |call, i| {
            if (!outside.validKey(call.key)) {
                var p = internal("an outside call's label is not a record field name", false);
                p.detail = try std.fmt.allocPrint(arena, "\"{s}\" labelled a call to {s} \"{s}\"; use lowercase letters, digits and _", .{ op.name, call.service, call.key });
                return .{ .err = p };
            }
            for (calls[0..i]) |prev| if (std.mem.eql(u8, prev.key, call.key)) {
                var p = internal("two outside calls share a name in loaded.external", false);
                p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned two calls read as loaded.external.{s}; label them with Effect.external_as", .{ op.name, call.key });
                return .{ .err = p };
            };
            if (call.builtin) {
                // Once, before the first new one, so that every new one stays.
                const first = for (calls[0..i]) |prev| {
                    if (prev.builtin and std.mem.eql(u8, prev.subject, call.subject)) break false;
                } else true;
                if (first and revokes(decided.effects, call.subject)) {
                    try c.tx.revokeCredentials(call.subject);
                    try withdrawn.put(arena, call.subject, {});
                }
                const token = c.tx.issueCredential(call.subject) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.StoreFailed,
                };
                if (i > 0) ew.writer.writeByte(',') catch return error.OutOfMemory;
                writeJsonStr(&ew.writer, call.key) catch return error.OutOfMemory;
                ew.writer.writeByte(':') catch return error.OutOfMemory;
                writeJsonStr(&ew.writer, token) catch return error.OutOfMemory;
                continue;
            }
            const planned = outside.plannedFor(op.services, call.service) orelse {
                var p = internal("unknown outside service", false);
                p.detail = try std.fmt.allocPrint(arena, "\"{s}\" called {s}, which it does not list; declare it with Service.http and add it to Op.calls", .{ op.name, call.service });
                return .{ .err = p };
            };
            const outcome = if (call.money)
                c.tx.money(call.service, call.request, planned)
            else
                c.tx.external(call.service, call.request, planned);
            const response = outcome catch |err| switch (err) {
                error.ExternalFailed => {
                    var p = internal("External call failed", true);
                    p.detail = try std.fmt.allocPrint(arena, "the call to {s} failed; nothing was applied, retry with the same Idempotency-Key", .{call.service});
                    return .{ .err = p };
                },
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.StoreFailed,
            };
            if (c.tx.calls.items.len > 0) {
                const made_call = &c.tx.calls.items[c.tx.calls.items.len - 1];
                made_call.request = try tracedRequest(arena, made_call.request);
            }
            if (i > 0) ew.writer.writeByte(',') catch return error.OutOfMemory;
            writeJsonStr(&ew.writer, call.key) catch return error.OutOfMemory;
            ew.writer.print(":{s}", .{response}) catch return error.OutOfMemory;
        }
        made = calls.len;
        decided = switch (try decideOnce(op, c, input, try std.fmt.allocPrint(arena, "{s}{s}}}}}", .{ base, ew.written() }))) {
            .decision => |d| d,
            .outcome => |o| return o,
        };
        const again = try externalEffects(arena, decided.effects);
        const same = again.len >= made and for (again[0..@min(made, again.len)], calls[0..@min(made, again.len)]) |a, b| {
            if (a.money != b.money or a.builtin != b.builtin or !std.mem.eql(u8, a.service, b.service) or !std.mem.eql(u8, a.key, b.key) or !std.mem.eql(u8, a.request, b.request)) break false;
        } else true;
        if (!same) {
            var p = internal("a later decide changed the outside calls", false);
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned different external effects once it had the responses; repeat the calls already made, in order, and add new ones after them", .{op.name});
            return .{ .err = p };
        }
        calls = again;
    }
    const output = decided.output;
    const effects = decided.effects;

    // 5. writes, through the Tx (recorded only in plan mode).
    for (effects.array.items) |e| {
        const kind = strField(e, "kind").?;
        if (std.mem.eql(u8, kind, "external") or std.mem.eql(u8, kind, "money") or std.mem.eql(u8, kind, "credential")) continue;
        if (std.mem.eql(u8, kind, "notify")) {
            const to = strField(e, "to").?;
            const message = try std.json.Stringify.valueAlloc(arena, field(e, "message").?, .{});
            try c.tx.notify(if (to.len == 0) null else to, message);
            continue;
        }
        if (std.mem.eql(u8, kind, "subscribe")) {
            try c.tx.subscribe(strField(e, "topic").?);
            continue;
        }
        if (std.mem.eql(u8, kind, "unsubscribe")) {
            _ = c.tx.unsubscribe(strField(e, "topic").?);
            continue;
        }
        if (std.mem.eql(u8, kind, "reply")) {
            c.tx.reply(try std.json.Stringify.valueAlloc(arena, field(e, "message").?, .{}));
            continue;
        }
        if (std.mem.eql(u8, kind, "revoke")) {
            const subject = strField(e, "subject").?;
            if (withdrawn.contains(subject)) continue;
            for (calls) |call| if (call.builtin and std.mem.eql(u8, call.subject, subject)) {
                // The new one exists already and would go with the old ones.
                var p = internal("credentials are revoked after a new one was issued", false);
                p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned revoke_credentials for \"{s}\" only after issue_credential had run; return both from the first decide", .{ op.name, subject });
                return .{ .err = p };
            };
            try c.tx.revokeCredentials(subject);
            continue;
        }
        if (std.mem.eql(u8, kind, "publish")) {
            const topic = strField(e, "topic").?;
            const key = strField(e, "key").?;
            const message = try std.json.Stringify.valueAlloc(arena, field(e, "message").?, .{});
            try c.tx.publish(if (topic.len == 0) null else topic, if (key.len == 0) null else key, message);
            continue;
        }
        const table = strField(e, "table") orelse return .{ .err = internal("write effect without table", false) };
        const id = strField(e, "id") orelse return .{ .err = internal("write effect without id", false) };
        if (std.mem.eql(u8, kind, "delete")) {
            c.tx.delete(table, id) catch |err| return switch (err) {
                error.NotFound => .{ .err = try missingRecord(arena, op, "delete", table, id) },
                else => |x| x,
            };
            continue;
        }
        const fields = field(e, "fields") orelse return .{ .err = internal("write effect without fields", false) };
        if (fields != .object) return .{ .err = internal("write effect fields is not an object", false) };
        if (std.mem.eql(u8, kind, "insert")) {
            const body = try std.json.Stringify.valueAlloc(arena, fields, .{});
            c.tx.insert(table, id, body) catch |err| return switch (err) {
                error.Conflict => blk: {
                    var p = internal("insert of a record that exists", false);
                    p.detail = try std.fmt.allocPrint(arena, "\"{s}\" inserted {s} {s}, which already exists; derive ids with Id.derive from the idempotency key", .{ op.name, table, id });
                    break :blk .{ .err = p };
                },
                else => |x| x,
            };
        } else {
            // Update sets the given fields; the row's other fields stay.
            const current = (try c.tx.get(table, id)) orelse return .{ .err = try missingRecord(arena, op, "update", table, id) };
            var row = std.json.parseFromSliceLeaky(std.json.Value, arena, current, .{}) catch return .{ .err = internal("stored row is not JSON", false) };
            if (row != .object) return .{ .err = internal("stored row is not an object", false) };
            var it = fields.object.iterator();
            while (it.next()) |kv| try row.object.put(arena, kv.key_ptr.*, kv.value_ptr.*);
            const body = try std.json.Stringify.valueAlloc(arena, row, .{});
            c.tx.update(table, id, body) catch |err| return switch (err) {
                error.NotFound => .{ .err = try missingRecord(arena, op, "update", table, id) },
                else => |x| x,
            };
        }
    }

    var data = output;
    var next_cursor: ?[]const u8 = null;
    if (op.pages and data == .object) {
        if (data.object.fetchOrderedRemove("next_cursor")) |kv| {
            if (kv.value == .string and kv.value.string.len > 0) next_cursor = kv.value.string;
        }
    }
    var body: []const u8 = try std.json.Stringify.valueAlloc(arena, data, .{});
    if (op.renames.len > 0) body = (try rename.rewrite(arena, op.renames, field(op.value, "output_schema"), body, .to_json, &bad_path)).?;
    return .{ .ok = .{ .data = body, .next_cursor = next_cursor } };
}

/// Run `queries` (from `roc_load` or `roc_ingest_load`) on `tx` and write each result
/// as a `"key":value,` member of `loaded` (the caller writes the braces). `caller` is
/// the subject `mine` queries use ("" for none), `now_ns` the call's time. A malformed
/// query is a Problem.
pub fn writeQueries(out: *std.Io.Writer, arena: std.mem.Allocator, tx: *host.Tx, queries: []const std.json.Value, caller: []const u8, now_ns: i64) RunError!?host.Problem {
    // Each result by itself, for the queries after it that follow it.
    var earlier: Earlier = .{ .arena = arena };
    var one: std.Io.Writer.Allocating = .init(arena);
    const w = &one.writer;
    for (queries) |q| {
        const kind = strField(q, "kind") orelse return internal("query without kind", false);
        const key = strField(q, "key") orelse return internal("query without key", false);
        writeJsonStr(out, key) catch return error.OutOfMemory;
        out.writeByte(':') catch return error.OutOfMemory;
        if (std.mem.eql(u8, kind, "topics")) {
            // The live-channel connection's topics (empty outside a live-channel op).
            const topics = try tx.topics();
            out.print("{f},", .{std.json.fmt(topics, .{})}) catch return error.OutOfMemory;
            continue;
        }
        const table = strField(q, "table") orelse return internal("query without table", false);
        if (std.mem.eql(u8, kind, "by_id") or std.mem.eql(u8, kind, "by_caller")) {
            const id = if (kind.len == "by_caller".len) caller else strField(q, "id") orelse return internal("by_id query without id", false);
            if (if (id.len == 0) null else try tx.get(table, id)) |body| {
                w.print("{{\"Ok\":{s}}}", .{body}) catch return error.OutOfMemory;
            } else {
                w.writeAll("{\"Err\":\"NotFound\"}") catch return error.OutOfMemory;
            }
        } else if (std.mem.eql(u8, kind, "all")) {
            try writeRows(w, try tx.list(table, find_limit));
        } else if (std.mem.eql(u8, kind, "find") or std.mem.eql(u8, kind, "find_caller")) {
            const mine = std.mem.eql(u8, kind, "find_caller");
            const name = strField(q, "field") orelse return internal("find query without field", false);
            const value = if (mine) caller else strField(q, "value") orelse return internal("find query without value", false);
            if (badName(table) or badName(name)) return try badQuery(arena, table, name);
            if (mine and value.len == 0) {
                try writeRows(w, &.{});
            } else {
                const where: host.queries.Where = .{ .field = name, .value = try std.json.Stringify.valueAlloc(arena, value, .{}) };
                const found = tx.select(table, .{ .where = &.{where}, .limit = find_limit }) catch |err| switch (err) {
                    error.InvalidCursor => unreachable, // no cursor
                    else => |e| return e,
                };
                try writeRows(w, found.bodies);
            }
        } else if (std.mem.eql(u8, kind, "page")) {
            if (try writePage(w, arena, tx, table, q, caller, now_ns, &earlier)) |p| return p;
        } else if (std.mem.eql(u8, kind, "sums")) {
            if (try writeSums(w, arena, tx, table, q)) |p| return p;
        } else if (std.mem.eql(u8, kind, "refs")) {
            const from = strField(q, "from") orelse return internal("refs query without from", false);
            const name = strField(q, "field") orelse return internal("refs query without field", false);
            const rows = (try earlier.rows(from)) orelse return try notEarlier(arena, key, from);
            var ids: std.array_hash_map.String(void) = .empty;
            for (rows) |row| if (row == .object) {
                const v = row.object.get(name) orelse continue;
                for (if (v == .array) v.array.items else &.{v}) |id| {
                    if (id != .string) {
                        var p = internal("a query follows a field that holds no ids", false);
                        p.detail = try std.fmt.allocPrint(arena, "\"{s}\" follows \"{s}\" of \"{s}\", which is {f}; follow a Str or a List(Str)", .{ key, name, from, std.json.fmt(id, .{}) });
                        return p;
                    }
                    if (id.string.len > 0) try ids.put(arena, id.string, {});
                }
            };
            var bodies: std.ArrayList([]const u8) = .empty;
            for (ids.keys()) |id| if (try tx.get(table, id)) |body| try bodies.append(arena, body);
            try writeRows(w, bodies.items);
        } else {
            return internal("unknown query kind", false);
        }
        const result = try one.toOwnedSlice();
        out.print("{s},", .{result}) catch return error.OutOfMemory;
        try earlier.results.put(arena, key, .{ .json = result });
    }
    return null;
}

/// What the queries of one call loaded so far, parsed only when a later one follows it.
const Earlier = struct {
    arena: std.mem.Allocator,
    results: std.StringHashMapUnmanaged(struct { json: []const u8, rows: ?[]const std.json.Value = null }) = .empty,

    /// The rows under `key`, however they were loaded; null when no query has that key.
    fn rows(e: *Earlier, key: []const u8) RunError!?[]const std.json.Value {
        const r = e.results.getPtr(key) orelse return null;
        if (r.rows) |known| return known;
        const v = std.json.parseFromSliceLeaky(std.json.Value, e.arena, r.json, .{}) catch return error.StoreFailed;
        const list: []const std.json.Value = switch (v) {
            .array => |a| a.items,
            .object => |o| if (o.get("rows")) |page| page.array.items else if (o.get("Ok")) |row| try e.arena.dupe(std.json.Value, &.{row}) else &.{},
            else => &.{},
        };
        r.rows = list;
        return list;
    }
};

fn notEarlier(arena: std.mem.Allocator, key: []const u8, from: []const u8) error{OutOfMemory}!host.Problem {
    var p = internal("a query follows one that did not run before it", false);
    p.detail = try std.fmt.allocPrint(arena, "\"{s}\" follows \"{s}\"; put the query with that key before it in load", .{ key, from });
    return p;
}

/// One `Query.sums`: `[{"<by>":"...","rows":n,"<field>":sum,...}]`, the groups in the
/// order they first appear by row id; without `by`, always the one group.
fn writeSums(w: *std.Io.Writer, arena: std.mem.Allocator, tx: *host.Tx, table: []const u8, q: std.json.Value) RunError!?host.Problem {
    const by = strField(q, "by") orelse return internal("sums query without by", false);
    const names = field(q, "fields") orelse return internal("sums query without fields", false);
    if (names != .array) return internal("malformed sums query", false);
    const fields = names.array.items;
    for (fields) |f| if (f != .string) return internal("malformed sums query", false);
    if (badName(table)) return try badQuery(arena, table, by);
    // Per group: the number of rows, then a sum per field.
    var groups: std.array_hash_map.String([]i128) = .empty;
    if (by.len == 0) try groups.put(arena, "", try zeros(arena, fields.len + 1));
    var after: ?[]const u8 = null;
    while (true) {
        const page = tx.select(table, .{ .after = after, .limit = 1000 }) catch |err| switch (err) {
            error.InvalidCursor => return error.StoreFailed, // its own
            else => |e| return e,
        };
        for (page.bodies) |body| {
            const row = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.StoreFailed;
            const group = try groups.getOrPut(arena, if (by.len == 0) "" else strField(row, by) orelse "");
            if (!group.found_existing) group.value_ptr.* = try zeros(arena, fields.len + 1);
            const sums = group.value_ptr.*;
            sums[0] += 1;
            for (fields, sums[1..]) |f, *sum| switch (field(row, f.string) orelse .null) {
                .integer => |n| sum.* += n,
                .null => {},
                else => |v| {
                    var p = internal("a query adds up a field that is no whole number", false);
                    p.detail = try std.fmt.allocPrint(arena, "\"{s}\" of {s} has {f}", .{ f.string, table, std.json.fmt(v, .{}) });
                    return p;
                },
            };
        }
        after = page.next orelse break;
    }
    w.writeByte('[') catch return error.OutOfMemory;
    for (groups.keys(), groups.values(), 0..) |name, sums, i| {
        w.print("{s}{{\"rows\":{d}", .{ if (i > 0) "," else "", sums[0] }) catch return error.OutOfMemory;
        if (by.len > 0) w.print(",{f}:{f}", .{ std.json.fmt(by, .{}), std.json.fmt(name, .{}) }) catch return error.OutOfMemory;
        for (fields, sums[1..]) |f, sum| w.print(",{f}:{d}", .{ std.json.fmt(f.string, .{}), sum }) catch return error.OutOfMemory;
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeByte(']') catch return error.OutOfMemory;
    return null;
}

fn zeros(arena: std.mem.Allocator, n: usize) error{OutOfMemory}![]i128 {
    const all = try arena.alloc(i128, n);
    @memset(all, 0);
    return all;
}

/// One `Query.page`: `{"rows":[...],"next_cursor":"..."}`, the cursor "" on the last page.
fn writePage(w: *std.Io.Writer, arena: std.mem.Allocator, tx: *host.Tx, table: []const u8, q: std.json.Value, caller: []const u8, now_ns: i64, earlier: *Earlier) RunError!?host.Problem {
    const conditions = field(q, "where") orelse return internal("page query without where", false);
    const order = strField(q, "order") orelse return internal("page query without order", false);
    const after = strField(q, "after") orelse return internal("page query without after", false);
    const limit = field(q, "limit") orelse return internal("page query without limit", false);
    const desc = field(q, "desc") orelse return internal("page query without desc", false);
    if (conditions != .array or limit != .integer or limit.integer < 0 or desc != .bool) return internal("malformed page query", false);
    if (badName(table)) return try badQuery(arena, table, order);
    if (order.len > 0 and badName(order)) return try badQuery(arena, table, order);
    var where: std.ArrayList(host.queries.Where) = .empty;
    for (conditions.array.items) |c| {
        const name = strField(c, "field") orelse return internal("page condition without field", false);
        const compare = strField(c, "compare") orelse return internal("page condition without compare", false);
        if (badName(name)) return try badQuery(arena, table, name);
        if (std.mem.eql(u8, compare, "any")) continue;
        if (std.mem.eql(u8, compare, "caller")) {
            if (caller.len == 0) {
                w.writeAll("{\"rows\":[],\"next_cursor\":\"\"}") catch return error.OutOfMemory;
                return null;
            }
            try where.append(arena, .{ .field = name, .value = try std.json.Stringify.valueAlloc(arena, caller, .{}) });
            continue;
        }
        if (std.mem.eql(u8, compare, "lte_now")) {
            try where.append(arena, .{ .field = name, .compare = .lte, .value = try std.fmt.allocPrint(arena, "{d}", .{@divFloor(now_ns, std.time.ns_per_ms)}) });
            continue;
        }
        const value = field(c, "value") orelse return internal("page condition without value", false);
        if (std.mem.eql(u8, compare, "gt_loaded")) {
            const from = strField(value, "from") orelse return internal("gt_loaded condition without from", false);
            const of = strField(value, "field") orelse return internal("gt_loaded condition without field", false);
            const rows = (try earlier.rows(from)) orelse return try notEarlier(arena, strField(q, "key").?, from);
            const bound = if (rows.len > 0 and rows[0] == .object) rows[0].object.get(of) orelse continue else continue;
            if (bound != .integer and bound != .float and bound != .string) return internal("a query compares with a field that is no number or text", false);
            try where.append(arena, .{ .field = name, .compare = .gt, .value = try std.json.Stringify.valueAlloc(arena, bound, .{}) });
            continue;
        }
        if (value == .object or value == .array) {
            var p = internal("a query compares with a record or a list", false);
            p.detail = try std.fmt.allocPrint(arena, "the condition on \"{s}\" of {s} has {f}; compare with a Str, a number or a Bool", .{ name, table, std.json.fmt(value, .{}) });
            return p;
        }
        try where.append(arena, .{
            .field = name,
            .compare = std.meta.stringToEnum(host.queries.Compare, compare) orelse return internal("page condition with an unknown compare", false),
            .value = try std.json.Stringify.valueAlloc(arena, value, .{}),
        });
    }
    const page = tx.select(table, .{
        .where = where.items,
        .order_by = if (order.len > 0) order else null,
        .desc = desc.bool,
        .after = if (after.len > 0) after else null,
        .limit = @min(@as(usize, @intCast(limit.integer)), find_limit),
    }) catch |err| switch (err) {
        error.InvalidCursor => return host.invalidCursor(),
        else => |e| return e,
    };
    w.writeAll("{\"rows\":") catch return error.OutOfMemory;
    try writeRows(w, page.bodies);
    w.writeAll(",\"next_cursor\":") catch return error.OutOfMemory;
    writeJsonStr(w, page.next orelse "") catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    return null;
}

fn writeRows(w: *std.Io.Writer, bodies: []const []const u8) error{OutOfMemory}!void {
    w.writeByte('[') catch return error.OutOfMemory;
    for (bodies, 0..) |body, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll(body) catch return error.OutOfMemory;
    }
    w.writeByte(']') catch return error.OutOfMemory;
}

fn badName(name: []const u8) bool {
    return !host.queries.validName(name);
}

fn badQuery(arena: std.mem.Allocator, table: []const u8, name: []const u8) error{OutOfMemory}!host.Problem {
    var p = internal("a query names a table or field that cannot exist", false);
    p.detail = try std.fmt.allocPrint(arena, "table {f}, field {f}: names are not empty and have no quotes, backslashes or control characters", .{ std.json.fmt(table, .{}), std.json.fmt(name, .{}) });
    return p;
}

const Decided = struct { output: std.json.Value, effects: std.json.Value };

/// One `roc_decide` with `loaded`: the decision once its effects' classes are checked,
/// or the outcome to answer with (a domain error or a broken decision).
fn decideOnce(op: *const OpInfo, c: *const host.Call, input: []const u8, loaded: []const u8) RunError!union(enum) { decision: Decided, outcome: host.Outcome } {
    const arena = c.arena;
    const decide_json = try g_runtime.decide(g_runtime.ctx, arena, op.name, input, loaded);
    const decision = parseReply(arena, decide_json) orelse return .{ .outcome = .{ .err = internal("roc_decide returned invalid JSON", false) } };
    if (!decision.ok) return .{ .outcome = .{ .err = try problemFrom(arena, op, decision.value) } };
    const output = field(decision.value, "output") orelse return .{ .outcome = .{ .err = internal("decision without output", false) } };
    const effects = field(decision.value, "effects") orelse return .{ .outcome = .{ .err = internal("decision without effects", false) } };
    if (effects != .array) return .{ .outcome = .{ .err = internal("decision effects is not a list", false) } };
    for (effects.array.items) |e| {
        const kind = strField(e, "kind") orelse return .{ .outcome = .{ .err = internal("effect without kind", false) } };
        if (isLiveEffect(kind)) {
            if (op.live == null) {
                var p = internal("a live-channel effect returned by an op off the live channel", false);
                p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned a {s} effect; subscribe, unsubscribe and reply are for live-channel ops (Op.live_command, Op.live_connect) (rule live-effects)", .{ op.name, kind });
                return .{ .outcome = .{ .err = p } };
            }
            if (std.mem.eql(u8, kind, "reply") and field(e, "message") == null or !std.mem.eql(u8, kind, "reply") and strField(e, "topic") == null)
                return .{ .outcome = .{ .err = internal("live effect without topic or message", false) } };
            continue;
        }
        if (isSourceEffect(kind)) {
            var p = internal("a source effect returned by an op", false);
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned a {s} effect; put, remove and send are for sources (rule source-effects): use insert, update and delete in ops", .{ op.name, kind });
            return .{ .outcome = .{ .err = p } };
        }
        if (std.mem.eql(u8, kind, "publish") and (strField(e, "topic") == null or strField(e, "key") == null or field(e, "message") == null))
            return .{ .outcome = .{ .err = internal("publish effect without topic, key or message", false) } };
        const class = classOf(kind) orelse return .{ .outcome = .{ .err = internal("unknown effect kind", false) } };
        if (!op.classes.contains(class)) {
            var p = internal("an effect's class is not in the op's declared effects", false);
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned a {s} effect but declares effects {f}; add {s} to its effects", .{ op.name, @tagName(class), fmtClasses(op.classes), @tagName(class) });
            return .{ .outcome = .{ .err = p } };
        }
        if ((class == .external or (class == .money and field(e, "service") != null)) and (strField(e, "service") == null or field(e, "request") == null))
            return .{ .outcome = .{ .err = internal("external effect without service or request", false) } };
        if (std.mem.eql(u8, kind, "notify") and (strField(e, "to") == null or field(e, "message") == null))
            return .{ .outcome = .{ .err = internal("notify effect without to or message", false) } };
        if ((std.mem.eql(u8, kind, "revoke") or std.mem.eql(u8, kind, "credential")) and strField(e, "subject") == null)
            return .{ .outcome = .{ .err = internal("credential effect without subject", false) } };
        if (class == .money and field(e, "service") == null) {
            const amount = field(e, "amount_cents");
            if (amount == null or amount.? != .integer or amount.?.integer <= 0 or strField(e, "currency") == null or strField(e, "to") == null)
                return .{ .outcome = .{ .err = internal("money effect needs a positive amount_cents, a currency and to", false) } };
        }
    }
    return .{ .decision = .{ .output = output, .effects = effects } };
}

/// `builtin`: a credential for `subject` from the host (`Effect.issue_credential`),
/// answered in `loaded.external.credential_issue` with the token.
/// `key`: the call's member of `loaded.external`.
const ExternalCall = struct { service: []const u8, key: []const u8, request: []const u8, money: bool, builtin: bool = false, subject: []const u8 = "" };

/// What a trace keeps of a request to a service: a big one (an upload) as its size and hash,
/// as bifrost keeps big inputs. Nothing reads it back: a replay uses the recorded answers.
fn tracedRequest(arena: std.mem.Allocator, request: []const u8) ![]const u8 {
    if (request.len <= host.App.trace_input_max) return request;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(request, &digest, .{});
    return std.fmt.allocPrint(arena, "{{\"_elided\":{{\"bytes\":{d},\"sha256\":\"{x}\"}}}}", .{ request.len, digest });
}

/// The outside calls of a decision, in order, with each request as JSON text: each
/// `external` effect, and each `money` effect as a call to `outside.money_service` with
/// `{amount_cents, currency, to}`.
fn externalEffects(arena: std.mem.Allocator, effects: std.json.Value) error{OutOfMemory}![]const ExternalCall {
    var out: std.ArrayList(ExternalCall) = .empty;
    for (effects.array.items) |e| {
        const kind = strField(e, "kind").?;
        // `Effect.money_through` is a `money` effect that names its service.
        if (std.mem.eql(u8, kind, "external") or (std.mem.eql(u8, kind, "money") and field(e, "service") != null)) {
            const service = strField(e, "service").?;
            const key = try arena.dupe(u8, strField(e, "as") orelse service);
            if (field(e, "as") == null) std.mem.replaceScalar(u8, key, '.', '_');
            try out.append(arena, .{
                .service = service,
                .key = key,
                .request = try std.json.Stringify.valueAlloc(arena, field(e, "request").?, .{}),
                .money = std.mem.eql(u8, kind, "money"),
            });
        } else if (std.mem.eql(u8, kind, "credential")) {
            const subject = strField(e, "subject").?;
            try out.append(arena, .{ .service = "credential.issue", .key = strField(e, "as") orelse "credential_issue", .request = subject, .money = false, .builtin = true, .subject = subject });
        } else if (std.mem.eql(u8, kind, "money")) {
            try out.append(arena, .{
                .service = outside.money_service,
                .key = "payments_transfer",
                .request = try std.fmt.allocPrint(arena, "{{\"amount_cents\":{d},\"currency\":{f},\"to\":{f}}}", .{
                    field(e, "amount_cents").?.integer,
                    std.json.fmt(strField(e, "currency").?, .{}),
                    std.json.fmt(strField(e, "to").?, .{}),
                }),
                .money = true,
            });
        }
    }
    return out.items;
}

/// Whether `effects` withdraw the credentials of `subject`.
fn revokes(effects: std.json.Value, subject: []const u8) bool {
    for (effects.array.items) |e| {
        if (std.mem.eql(u8, strField(e, "kind").?, "revoke") and std.mem.eql(u8, strField(e, "subject").?, subject)) return true;
    }
    return false;
}

/// Outside calls one op call may make.
const max_calls = 16;

/// Rows a query loads at most. Bounded so one call cannot load a whole large table.
const find_limit = 10_000;

fn missingRecord(arena: std.mem.Allocator, op: *const OpInfo, verb: []const u8, table: []const u8, id: []const u8) !host.Problem {
    var p = internal("write to a record that does not exist", false);
    p.detail = try std.fmt.allocPrint(arena, "\"{s}\" tried to {s} {s} {s}, which does not exist; load it with Query.by_id and handle NotFound", .{ op.name, verb, table, id });
    return p;
}

/// Effects only a live-channel op may return (rule live-effects).
pub fn isLiveEffect(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "subscribe") or std.mem.eql(u8, kind, "unsubscribe") or std.mem.eql(u8, kind, "reply");
}

/// Effects only a source may return (rule source-effects).
pub fn isSourceEffect(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "put") or std.mem.eql(u8, kind, "remove") or std.mem.eql(u8, kind, "send");
}

fn classOf(kind: []const u8) ?Class {
    if (std.mem.eql(u8, kind, "insert") or std.mem.eql(u8, kind, "update") or std.mem.eql(u8, kind, "delete")) return .write;
    if (std.mem.eql(u8, kind, "notify") or std.mem.eql(u8, kind, "revoke") or std.mem.eql(u8, kind, "credential") or std.mem.eql(u8, kind, "publish")) return .write;
    if (std.mem.eql(u8, kind, "external")) return .external;
    if (std.mem.eql(u8, kind, "money")) return .money;
    return null;
}

const Split = struct { input: []const u8, caller: []const u8, request: []const u8 };

/// The input without the host's `_caller` and `_request` members, the caller's
/// subject ("" for none) and the request context as `loaded.request` reads it:
/// `{peer, client_ip, proxied, online, active_day, headers: [{name, value}]}`.
fn splitInput(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}!Split {
    const empty_request = "{\"peer\":\"\",\"client_ip\":\"\",\"proxied\":false,\"online\":0,\"active_day\":0,\"headers\":[]}";
    const none: Split = .{ .input = body, .caller = "", .request = empty_request };
    if (std.mem.indexOf(u8, body, "\"_caller\"") == null and std.mem.indexOf(u8, body, "\"_request\"") == null) return none;
    var v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return none;
    if (v != .object) return none;
    var out: Split = none;
    if (v.object.fetchOrderedRemove("_caller")) |kv| {
        if (kv.value == .string) out.caller = kv.value.string;
    }
    if (v.object.fetchOrderedRemove("_request")) |kv| if (kv.value == .object) {
        const r = kv.value.object;
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        const text = struct {
            fn of(o: std.json.ObjectMap, key: []const u8) []const u8 {
                return if (o.get(key)) |x| (if (x == .string) x.string else "") else "";
            }
            fn int(o: std.json.ObjectMap, key: []const u8) i64 {
                return if (o.get(key)) |x| (if (x == .integer) x.integer else 0) else 0;
            }
        };
        const proxied = if (r.get("proxied")) |x| x == .bool and x.bool else false;
        w.print("{{\"peer\":{f},\"client_ip\":{f},\"proxied\":{},\"online\":{d},\"active_day\":{d},\"headers\":[", .{
            std.json.fmt(text.of(r, "peer"), .{}), std.json.fmt(text.of(r, "client_ip"), .{}), proxied, text.int(r, "online"), text.int(r, "active_day"),
        }) catch return error.OutOfMemory;
        if (r.get("headers")) |hs| if (hs == .object) {
            var it = hs.object.iterator();
            var first = true;
            while (it.next()) |h| {
                if (h.value_ptr.* != .string) continue;
                if (!first) w.writeByte(',') catch return error.OutOfMemory;
                first = false;
                w.print("{{\"name\":{f},\"value\":{f}}}", .{ std.json.fmt(h.key_ptr.*, .{}), std.json.fmt(h.value_ptr.string, .{}) }) catch return error.OutOfMemory;
            }
        };
        w.writeAll("]}") catch return error.OutOfMemory;
        out.request = aw.written();
    };
    out.input = try std.json.Stringify.valueAlloc(arena, v, .{});
    return out;
}

fn fmtClasses(set: std.EnumSet(Class)) std.fmt.Alt(std.EnumSet(Class), writeClasses) {
    return .{ .data = set };
}

fn writeClasses(set: std.EnumSet(Class), w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('[');
    var it = set.iterator();
    var first = true;
    while (it.next()) |c| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll(@tagName(c));
    }
    try w.writeByte(']');
}

pub const Reply = struct { ok: bool, value: std.json.Value };

pub fn parseReply(arena: std.mem.Allocator, json: []const u8) ?Reply {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return null;
    const ok = field(v, "ok") orelse return null;
    if (ok != .bool) return null;
    return .{ .ok = ok.bool, .value = v };
}

pub fn field(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

pub fn strField(v: std.json.Value, key: []const u8) ?[]const u8 {
    const f = field(v, key) orelse return null;
    return if (f == .string) f.string else null;
}

pub fn writeJsonStr(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.Stringify.value(s, .{}, w);
}

pub fn internal(title: []const u8, retryable: bool) host.Problem {
    var p = host.Problem.framework(500, "internal", title);
    p.retryable = retryable;
    return p;
}

/// The `error` member of a failed Roc reply as a Problem.
fn problemFrom(arena: std.mem.Allocator, op: *const OpInfo, reply: std.json.Value) !host.Problem {
    const e = field(reply, "error") orelse return internal("Roc returned ok:false without an error", false);
    const code = strField(e, "code") orelse return internal("Roc error without a code", false);
    if (std.mem.eql(u8, code, "invalid_input")) {
        var p = host.Problem.framework(400, "invalid_input", strField(e, "title") orelse "Invalid input");
        p.path = try rename.renamePointer(arena, op.renames, strField(e, "path") orelse "");
        for (op.renames) |r| if (std.mem.eql(u8, p.title, try std.fmt.allocPrint(arena, "missing required field {s}", .{r.roc}))) {
            p.title = try std.fmt.allocPrint(arena, "missing required field {s}", .{r.json});
        };
        return p;
    }
    if (std.mem.eql(u8, code, "internal")) {
        var p = internal("Internal error", false);
        p.detail = strField(e, "title");
        return p;
    }
    const info = op.errorInfo(code) orelse {
        var p = internal("undeclared domain error", false);
        p.detail = try std.fmt.allocPrint(arena, "\"{s}\" returned error {s}, which is not in its errors", .{ op.name, code });
        return p;
    };
    var p: host.Problem = .{
        .status = 422,
        .code = info.code,
        .type = try std.fmt.allocPrint(arena, "urn:op:{s}:{s}", .{ op.name, info.code }),
        .title = info.title,
        .next = info.next,
    };
    if (field(e, "detail")) |d| switch (d) {
        .null => {},
        .string => |s| p.detail = s,
        else => p.detail = try std.json.Stringify.valueAlloc(arena, d, .{}),
    };
    return p;
}

/// `customer_not_found` -> `Customer not found`.
fn titleOf(arena: std.mem.Allocator, code: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, code);
    for (out) |*ch| if (ch.* == '_') {
        ch.* = ' ';
    };
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// Tests pin `now` with this.
var g_fixed_now: ?[]const u8 = null;

/// `now` for `loaded`: the call's clock reading from bifrost_host (`Call.now_ns`), which
/// a trace records and replay hands back, so `decide` sees the same time on replay.
pub fn nowRfc3339(arena: std.mem.Allocator, now_ns: i64) ![]const u8 {
    if (g_fixed_now) |t| return t;
    return rfc3339(arena, now_ns);
}

pub fn rfc3339(arena: std.mem.Allocator, ns: i96) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(ns, std.time.ns_per_s)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

// ---- tests: a Zig fake stands in for the Roc app ----

const testing = std.testing;

const fake_describe =
    \\{"galdr":"0.1.0","ops":[
    \\{"name":"t.put","doc":"","input_schema":{},"output_schema":{},"effects":["write"],"idempotency":"key_required",
    \\ "errors":[{"code":"already_exists","next":[{"op":"t.find","why":"look it up"}]}]},
    \\{"name":"t.find","doc":"","input_schema":{},"output_schema":{},"effects":["read"],"idempotency":"none","errors":[]},
    \\{"name":"t.sneaky","doc":"","input_schema":{},"output_schema":{},"effects":["read"],"idempotency":"none","errors":[]},
    \\{"name":"t.all","doc":"","input_schema":{},"output_schema":{"type":"object","properties":{"rows":{},"next_cursor":{"type":"string"}},"required":["rows","next_cursor"]},"effects":["read"],"idempotency":"none","errors":[]},
    \\{"name":"t.seal","doc":"","input_schema":{},"output_schema":{},"effects":["write","irreversible"],"idempotency":"key_required","errors":[]},
    \\{"name":"t.count","doc":"","input_schema":{},"output_schema":{},"effects":["read"],"idempotency":"none","errors":[],"job":true},
    \\{"name":"t.mail","doc":"","input_schema":{},"output_schema":{},"effects":["write","external"],"idempotency":"key_required","errors":[]},
    \\{"name":"t.fickle","doc":"","input_schema":{},"output_schema":{},"effects":["external"],"idempotency":"key_required","errors":[]},
    \\{"name":"t.refund","doc":"","input_schema":{},"output_schema":{},"effects":["money"],"idempotency":"key_required","errors":[]}
    \\],"problems":[]}
;

const fake = struct {
    fn load(_: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8) error{OutOfMemory}![]const u8 {
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch
            return "{\"ok\":false,\"error\":{\"code\":\"invalid_input\",\"title\":\"expected an object\",\"path\":\"\"}}";
        if (std.mem.eql(u8, op, "t.put")) {
            const id = strField(v, "id") orelse
                return "{\"ok\":false,\"error\":{\"code\":\"invalid_input\",\"title\":\"missing required field id\",\"path\":\"/id\"}}";
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"queries\":[{{\"kind\":\"by_id\",\"key\":\"row\",\"table\":\"t\",\"id\":\"{s}\"}}]}}", .{id});
        }
        if (std.mem.eql(u8, op, "t.count")) return if (v != .object)
            "{\"ok\":false,\"error\":{\"code\":\"invalid_input\",\"title\":\"expected an object\",\"path\":\"\"}}"
        else
            "{\"ok\":true,\"queries\":[{\"kind\":\"all\",\"key\":\"rows\",\"table\":\"t\"}]}";
        if (std.mem.eql(u8, op, "t.all")) return "{\"ok\":true,\"queries\":[{\"kind\":\"all\",\"key\":\"rows\",\"table\":\"t\"}]}";
        if (std.mem.eql(u8, op, "t.seal")) {
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"queries\":[{{\"kind\":\"by_id\",\"key\":\"row\",\"table\":\"t\",\"id\":\"{s}\"}}]}}", .{strField(v, "id") orelse ""});
        }
        if (std.mem.eql(u8, op, "t.find")) {
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"queries\":[{{\"kind\":\"find\",\"key\":\"rows\",\"table\":\"t\",\"field\":\"name\",\"value\":\"{s}\"}}]}}", .{strField(v, "name") orelse ""});
        }
        return "{\"ok\":true,\"queries\":[]}";
    }

    fn decide(_: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8 {
        const l = std.json.parseFromSliceLeaky(std.json.Value, arena, loaded, .{}) catch unreachable;
        if (std.mem.eql(u8, op, "t.put")) {
            if (field(field(l, "row").?, "Ok") != null)
                return "{\"ok\":false,\"error\":{\"code\":\"already_exists\",\"detail\":null}}";
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch unreachable;
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"id\":\"{s}\",\"key\":\"{s}\"}},\"effects\":[{{\"kind\":\"insert\",\"table\":\"t\",\"id\":\"{s}\",\"fields\":{s}}}]}}", .{
                strField(v, "id").?, strField(l, "idempotency_key").?, strField(v, "id").?, input,
            });
        }
        if (std.mem.eql(u8, op, "t.seal")) {
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch unreachable;
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{}},\"effects\":[{{\"kind\":\"update\",\"table\":\"t\",\"id\":\"{s}\",\"fields\":{{\"sealed\":true}}}}]}}", .{strField(v, "id").?});
        }
        if (std.mem.eql(u8, op, "t.count")) {
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"n\":{d}}},\"effects\":[]}}", .{field(l, "rows").?.array.items.len});
        }
        if (std.mem.eql(u8, op, "t.mail")) {
            // Phase 1 names the call; phase 2 has the response and records it.
            const call = "{\"kind\":\"external\",\"service\":\"mail.send\",\"request\":{\"to\":\"a@b.c\"}}";
            const ext = field(l, "external") orelse
                return "{\"ok\":true,\"output\":{\"message_id\":\"\"},\"effects\":[" ++ call ++ "]}";
            const id = strField(field(ext, "mail_send").?, "message_id").?;
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"message_id\":\"{s}\"}},\"effects\":[{s},{{\"kind\":\"insert\",\"table\":\"sent\",\"id\":\"{s}\",\"fields\":{{}}}}]}}", .{ id, call, id });
        }
        if (std.mem.eql(u8, op, "t.refund")) {
            const pay = "{\"kind\":\"money\",\"amount_cents\":500,\"currency\":\"EUR\",\"to\":\"cus_1\"}";
            const ext = field(l, "external") orelse
                return "{\"ok\":true,\"output\":{\"payment_id\":\"\"},\"effects\":[" ++ pay ++ "]}";
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"payment_id\":\"{s}\"}},\"effects\":[{s}]}}", .{ strField(field(ext, "payments_transfer").?, "payment_id").?, pay });
        }
        if (std.mem.eql(u8, op, "t.fickle")) {
            // Asks for a different call once it has the first response.
            const to = if (field(l, "external") == null) "a" else "b";
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{}},\"effects\":[{{\"kind\":\"external\",\"service\":\"mail.send\",\"request\":{{\"to\":\"{s}\"}}}}]}}", .{to});
        }
        if (std.mem.eql(u8, op, "t.find") or std.mem.eql(u8, op, "t.all")) {
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"rows\":{s}{s}}},\"effects\":[]}}", .{
                try std.json.Stringify.valueAlloc(arena, field(l, "rows").?, .{}),
                if (std.mem.eql(u8, op, "t.all")) ",\"next_cursor\":\"y\"" else "",
            });
        }
        return "{\"ok\":true,\"output\":{},\"effects\":[{\"kind\":\"insert\",\"table\":\"t\",\"id\":\"z\",\"fields\":{}}]}";
    }
};

const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    store: host.Store,
    app: host.App,

    fn init(h: *Harness) !void {
        return h.initWith(false);
    }

    fn initWith(h: *Harness, auto_approve: bool) !void {
        h.arena_state = .init(testing.allocator);
        const a = h.arena_state.allocator();
        const described = try parseDescribe(a, fake_describe);
        h.store = try host.Store.open(":memory:");
        g_fixed_now = "2026-12-15T12:00:00Z";
        h.app = .{
            .io = testing.io,
            .routes = install(described, .{ .load = fake.load, .decide = fake.decide }),
            .store = &h.store,
            .auto_approve = auto_approve,
            .externals = externals,
            .docs = .{ .ops_index = described.ops_index, .descriptors = described.descriptors },
        };
    }

    fn deinit(h: *Harness) void {
        h.store.close();
        h.arena_state.deinit();
        g_fixed_now = null;
    }

    const Res = struct { status: u16, v: std.json.Value, replayed: bool };

    fn post(h: *Harness, path: []const u8, query: []const u8, key: ?[]const u8, body: []const u8) !Res {
        const a = h.arena_state.allocator();
        const res = h.app.handle(a, .{ .method = .POST, .path = path, .query = query, .body = body, .idempotency_key = key });
        return .{ .status = res.status, .v = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body, .{}), .replayed = res.replayed };
    }

    fn getRaw(h: *Harness, path: []const u8) ![]const u8 {
        const res = h.app.handle(h.arena_state.allocator(), .{ .method = .GET, .path = path });
        if (res.status != 200) return error.NotFound;
        return res.body;
    }

    fn get(h: *Harness, path: []const u8) !Res {
        const a = h.arena_state.allocator();
        const res = h.app.handle(a, .{ .method = .GET, .path = path });
        return .{ .status = res.status, .v = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body, .{}), .replayed = res.replayed };
    }
};

fn errCode(r: Harness.Res) []const u8 {
    return strField(field(r.v, "error").?, "code").?;
}

test {
    _ = outside;
}

test "parseDescribe reads classes, idempotency and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const app = try parseDescribe(arena_state.allocator(), fake_describe);
    try testing.expectEqual(@as(usize, 9), app.ops.len);
    try testing.expect(app.ops[0].key_required and app.ops[0].classes.contains(.write));
    try testing.expectEqualStrings("t.find", app.ops[0].errors[0].next[0].op);
    try testing.expect(!app.ops[1].key_required);
    try testing.expect(std.mem.startsWith(u8, app.ops_index, "[{\"name\":\"t.put\""));
    try testing.expectEqualStrings("Already exists", app.ops[0].errors[0].title);
    try testing.expect(app.ops[3].pages and !app.ops[0].pages);
    // Jobs and the approval gate come from the descriptor's `job` and effect classes.
    try testing.expect(app.ops[5].job and !app.ops[0].job);
    try testing.expectEqualSlices(host.EffectKind, &.{.irreversible}, app.ops[4].gated);
    try testing.expectEqual(@as(usize, 0), app.ops[0].gated.len);
    try testing.expectError(error.InvalidDescribe, parseDescribe(arena_state.allocator(), "{\"ops\":[{}]}"));
}

test "parseDescribe reads cost and the ops that never auto-approve" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const app = try parseDescribe(a,
        \\{"ops":[{"name":"t.x","doc":"","input_schema":{},"output_schema":{},"effects":["read"],"idempotency":"none","errors":[],"cost":10},
        \\ {"name":"t.del","doc":"","input_schema":{},"output_schema":{},"effects":["write","irreversible"],"idempotency":"key_required","errors":[]}],
        \\ "problems":[],"no_auto_approve":["t.del"]}
    );
    try testing.expectEqual(@as(u32, 10), app.ops[0].cost);
    try testing.expectEqual(@as(u32, 0), app.ops[1].cost);
    try testing.expectEqual(@as(usize, 1), app.no_auto_approve.len);
    try testing.expectEqualStrings("t.del", app.no_auto_approve[0]);
    const routes = install(app, .{ .load = fake.load, .decide = fake.decide });
    try testing.expectEqual(@as(u32, 10), routes[0].cost);
    try testing.expectError(error.InvalidDescribe, parseDescribe(a, "{\"ops\":[{\"name\":\"t\",\"doc\":\"\",\"input_schema\":{},\"output_schema\":{},\"effects\":[],\"idempotency\":\"none\",\"errors\":[],\"cost\":-1}]}"));
}

test "operator ops: called by the operator, not served, not in discovery" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const json = try std.mem.concat(a, u8, &.{ fake_describe[0 .. fake_describe.len - 1], ",\"operator\":[\"t.put\"]}" });
    const app = try parseDescribe(a, json);
    try testing.expect(app.ops[0].operator and !app.ops[1].operator);
    try testing.expectEqual(app.ops.len - 1, app.descriptors.len);
    try testing.expect(std.mem.indexOf(u8, app.ops_index, "\"name\":\"t.put\"") == null);
    const runtime: Runtime = .{ .load = fake.load, .decide = fake.decide };
    var store = try host.Store.open(":memory:");
    defer store.close();
    const req: host.Request = .{ .method = .POST, .path = "/op/t.put", .body = "{\"id\":\"a\",\"name\":\"Ann\"}", .idempotency_key = "k" };
    const served: host.App = .{ .io = testing.io, .routes = install(app, runtime), .store = &store };
    try testing.expectEqual(app.ops.len - 1, served.routes.len);
    try testing.expectEqual(@as(u16, 404), served.handle(a, req).status);
    // Each route still runs its own op.
    const found = served.handle(a, .{ .method = .POST, .path = "/op/t.find", .body = "{\"name\":\"Ann\"}" });
    try testing.expectEqual(@as(u16, 200), found.status);
    const operated: host.App = .{ .io = testing.io, .routes = installFor(app, runtime, .operate), .store = &store, .hold_lock = true };
    try testing.expectEqual(@as(u16, 200), operated.handle(a, req).status);
}

test "errors: 428, invalid_input with path, domain error with next, unknown op" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const no_key = try h.post("/op/t.put", "", null, "{\"id\":\"x\"}");
    try testing.expectEqual(@as(u16, 428), no_key.status);
    try testing.expectEqualStrings("idempotency_key_required", errCode(no_key));

    const bad = try h.post("/op/t.put", "", "k0", "{}");
    try testing.expectEqual(@as(u16, 400), bad.status);
    try testing.expectEqualStrings("invalid_input", errCode(bad));
    try testing.expectEqualStrings("/id", strField(field(bad.v, "error").?, "path").?);

    try testing.expectEqual(@as(u16, 200), (try h.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}")).status);
    const dup = try h.post("/op/t.put", "", "k2", "{\"id\":\"x\",\"name\":\"a\"}");
    try testing.expectEqual(@as(u16, 422), dup.status);
    const e = field(dup.v, "error").?;
    try testing.expectEqualStrings("already_exists", strField(e, "code").?);
    try testing.expectEqualStrings("urn:op:t.put:already_exists", strField(e, "type").?);
    try testing.expectEqualStrings("Already exists", strField(e, "title").?);
    try testing.expectEqualStrings("t.find", strField(field(e, "next").?.array.items[0], "op").?);

    const missing = try h.post("/op/t.putt", "", null, "{}");
    try testing.expectEqual(@as(u16, 404), missing.status);
    try testing.expectEqualStrings("unknown_op", errCode(missing));
}

test "live call writes; find reads them; replay is idempotent" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const put = try h.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}");
    try testing.expectEqual(@as(u16, 200), put.status);
    try testing.expectEqualStrings("k1", strField(field(put.v, "data").?, "key").?);
    try testing.expect(try h.store.version("t", "x") > 0);

    const again = try h.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}");
    try testing.expect(again.replayed);
    const reused = try h.post("/op/t.put", "", "k1", "{\"id\":\"y\",\"name\":\"a\"}");
    try testing.expectEqual(@as(u16, 422), reused.status);
    try testing.expectEqualStrings("idempotency_key_reused", errCode(reused));

    const found = try h.post("/op/t.find", "", null, "{\"name\":\"a\"}");
    try testing.expectEqual(@as(u16, 200), found.status);
    const rows = field(field(found.v, "data").?, "rows").?.array.items;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("x", strField(rows[0], "id").?);
    try testing.expectEqual(@as(usize, 0), field(field((try h.post("/op/t.find", "", null, "{\"name\":\"b\"}")).v, "data").?, "rows").?.array.items.len);
}

test "a big request to a service is traced as its size and hash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("{\"a\":1}", try tracedRequest(arena, "{\"a\":1}"));
    const photo = try arena.alloc(u8, host.App.trace_input_max + 1);
    @memset(photo, 'x');
    const kept = try tracedRequest(arena, photo);
    try testing.expect(std.mem.startsWith(u8, kept, "{\"_elided\":{\"bytes\":65537,\"sha256\":\""));
    try testing.expect(kept.len < 128);
}

test "external: two-phase decide; plans call nothing; retries answer the same id" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const plan = try h.post("/op/t.mail", "mode=plan", "k1", "{}");
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expectEqualStrings("msg_planned", strField(field(plan.v, "data").?, "message_id").?);
    const effects = field(field(plan.v, "plan").?, "effects").?.array.items;
    try testing.expectEqual(@as(usize, 2), effects.len);
    try testing.expectEqualStrings("external", strField(effects[1], "kind").?);
    try testing.expectEqual(@as(i64, 0), try h.store.version("sent", "msg_planned"));

    const live = try h.post("/op/t.mail", "", "k2", "{}");
    try testing.expectEqual(@as(u16, 200), live.status);
    const id = strField(field(live.v, "data").?, "message_id").?;
    try testing.expect(std.mem.startsWith(u8, id, "msg_") and id.len == 20);
    try testing.expect(try h.store.version("sent", id) > 0);
    const again = try h.post("/op/t.mail", "", "k2", "{}");
    try testing.expect(again.replayed);
    try testing.expectEqualStrings(id, strField(field(again.v, "data").?, "message_id").?);

    // Committing the plan runs the call live.
    const token = strField(field(plan.v, "plan").?, "commit_token").?;
    const commit = try h.post("/op/t.mail/commit", "", "k1", try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"commit_token\":\"{s}\"}}", .{token}));
    try testing.expectEqual(@as(u16, 200), commit.status);
    const committed = strField(field(commit.v, "data").?, "message_id").?;
    try testing.expect(std.mem.startsWith(u8, committed, "msg_") and !std.mem.eql(u8, committed, "msg_planned"));

    const fickle = try h.post("/op/t.fickle", "", "k3", "{}");
    try testing.expectEqual(@as(u16, 500), fickle.status);
    try testing.expectEqualStrings("a later decide changed the outside calls", strField(field(fickle.v, "error").?, "title").?);
}

test "money: a Money effect moves money through payments.transfer behind the gate" {
    var h: Harness = undefined;
    try h.initWith(true);
    defer h.deinit();

    const plan = try h.post("/op/t.refund", "mode=plan", "r1", "{}");
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expectEqualStrings("pay_planned", strField(field(plan.v, "data").?, "payment_id").?);
    const effect = field(field(plan.v, "plan").?, "effects").?.array.items[0];
    try testing.expectEqualStrings("money", strField(effect, "kind").?);
    try testing.expectEqualStrings("payments.transfer", strField(effect, "target").?);

    const live = try h.post("/op/t.refund", "", "r2", "{}");
    try testing.expectEqual(@as(u16, 200), live.status);
    const id = strField(field(live.v, "data").?, "payment_id").?;
    try testing.expect(std.mem.startsWith(u8, id, "pay_") and id.len == 20);

    // Without auto-approve, the call waits for a human and moves nothing.
    var g: Harness = undefined;
    try g.init();
    defer g.deinit();
    try testing.expectEqual(@as(u16, 202), (try g.post("/op/t.refund", "", "r3", "{}")).status);
}

test "plan applies nothing; commit applies it once; stale plans are refused" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const plan = try h.post("/op/t.put", "mode=plan", "k1", "{\"id\":\"x\",\"name\":\"a\"}");
    try testing.expectEqual(@as(u16, 200), plan.status);
    const p = field(plan.v, "plan").?;
    const eff = field(p, "effects").?.array.items[0];
    try testing.expectEqualStrings("insert", strField(eff, "kind").?);
    try testing.expectEqualStrings("insert t x", strField(eff, "summary").?);
    try testing.expectEqual(@as(i64, 0), try h.store.version("t", "x"));

    const token = strField(p, "commit_token").?;
    const body = try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"commit_token\":\"{s}\"}}", .{token});
    const commit = try h.post("/op/t.put/commit", "", "k1", body);
    try testing.expectEqual(@as(u16, 200), commit.status);
    try testing.expectEqualStrings("x", strField(field(commit.v, "data").?, "id").?);
    try testing.expect(try h.store.version("t", "x") > 0);
    // Sent again with its key: the stored answer. With another key the token is used up.
    const again = try h.post("/op/t.put/commit", "", "k1", body);
    try testing.expectEqual(@as(u16, 200), again.status);
    try testing.expect(again.replayed);
    try testing.expectEqual(@as(u16, 410), (try h.post("/op/t.put/commit", "", "k2", body)).status);

    // A plan for y goes stale when y is created before the commit.
    const plan_y = try h.post("/op/t.put", "mode=plan", "k2", "{\"id\":\"y\",\"name\":\"b\"}");
    const body_y = try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"commit_token\":\"{s}\"}}", .{strField(field(plan_y.v, "plan").?, "commit_token").?});
    try testing.expectEqual(@as(u16, 200), (try h.post("/op/t.put", "", "k3", "{\"id\":\"y\",\"name\":\"c\"}")).status);
    const stale = try h.post("/op/t.put/commit", "", "k2", body_y);
    try testing.expectEqual(@as(u16, 409), stale.status);
    try testing.expectEqualStrings("plan_stale", errCode(stale));
}

test "an effect outside the declared classes is refused and nothing is written" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const r = try h.post("/op/t.sneaky", "", null, "{}");
    try testing.expectEqual(@as(u16, 500), r.status);
    try testing.expectEqualStrings("internal", errCode(r));
    try testing.expect(std.mem.indexOf(u8, strField(field(r.v, "error").?, "detail").?, "add write to its effects") != null);
    try testing.expectEqual(@as(i64, 0), try h.store.version("t", "z"));
}

test "all queries; updates merge fields; irreversible ops need approval" {
    var h: Harness = undefined;
    try h.initWith(true);
    defer h.deinit();
    try testing.expectEqual(@as(u16, 200), (try h.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}")).status);
    try testing.expectEqual(@as(u16, 200), (try h.post("/op/t.put", "", "k2", "{\"id\":\"y\",\"name\":\"b\"}")).status);
    const all = try h.post("/op/t.all", "", null, "{}");
    try testing.expectEqual(@as(usize, 2), field(field(all.v, "data").?, "rows").?.array.items.len);
    // A paged op's next_cursor moves from data to the envelope, and out of its schema.
    try testing.expectEqualStrings("y", strField(all.v, "next_cursor").?);
    try testing.expect(field(field(all.v, "data").?, "next_cursor") == null);
    const desc = (try h.get("/_agent/ops/t.all")).v;
    try testing.expect(field(field(field(desc, "output_schema").?, "properties").?, "next_cursor") == null);
    try testing.expectEqual(@as(usize, 1), field(field(desc, "output_schema").?, "required").?.array.items.len);

    try testing.expectEqual(@as(u16, 200), (try h.post("/op/t.seal", "", "k3", "{\"id\":\"x\"}")).status);
    const rows = field(field((try h.post("/op/t.find", "", null, "{\"name\":\"a\"}")).v, "data").?, "rows").?.array.items;
    try testing.expectEqual(true, field(rows[0], "sealed").?.bool);
    try testing.expectEqualStrings("a", strField(rows[0], "name").?);

    var strict: Harness = undefined;
    try strict.init();
    defer strict.deinit();
    _ = try strict.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}");
    const asked = try strict.post("/op/t.seal", "", "k2", "{\"id\":\"x\"}");
    try testing.expectEqual(@as(u16, 202), asked.status);
    try testing.expectEqualStrings("approval_required", errCode(asked));
    const url = strField(asked.v, "approval").?;
    try testing.expect(std.mem.startsWith(u8, url, "/_agent/approvals/ap_"));
    // Nothing applied while pending; approving runs the call and stores its envelope.
    const sa = strict.arena_state.allocator();
    try testing.expectEqualStrings("pending", strField((try strict.get(url)).v, "status").?);
    _ = try strict.app.decide(sa, url["/_agent/approvals/".len..], true, "ok by me");
    const decided = (try strict.get(url)).v;
    try testing.expectEqualStrings("approved", strField(decided, "status").?);
    try testing.expectEqual(true, field(field(decided, "response").?, "ok").?.bool);
    const sealed = field(field((try strict.post("/op/t.find", "", null, "{\"name\":\"a\"}")).v, "data").?, "rows").?.array.items;
    try testing.expectEqual(true, field(sealed[0], "sealed").?.bool);
}

test "queries: find, find_mine and pages; bad names, values and cursors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try host.Store.open(":memory:");
    defer store.close();
    var tx: host.Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "a.b", .id_seed = "k" };
    for ([_][2][]const u8{
        .{ "a", "{\"id\":\"a\",\"owner\":\"ann\",\"due\":3}" },
        .{ "b", "{\"id\":\"b\",\"owner\":\"ann\",\"due\":9}" },
        .{ "c", "{\"id\":\"c\",\"owner\":\"bob\",\"due\":5}" },
        .{ "d", "{\"id\":\"d\",\"owner\":\"ann\"}" },
    }) |r| try tx.insert("task", r[0], r[1]);
    const run_ = struct {
        /// The ids loaded, in order, then ">" with a next page; or the problem's title.
        fn f(a: std.mem.Allocator, t: *host.Tx, query: []const u8, caller: []const u8, next: *[]const u8) ![]const u8 {
            const qs = try std.json.parseFromSliceLeaky(std.json.Value, a, query, .{});
            var aw: std.Io.Writer.Allocating = .init(a);
            if (try writeQueries(&aw.writer, a, t, &.{qs}, caller, 0)) |p| return p.title;
            const body = aw.written()[0 .. aw.written().len - 1]; // the comma
            const got = field(try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{{s}}}", .{body}), .{}), "k").?;
            var out: std.ArrayList(u8) = .empty;
            const rows = if (got == .array) got else field(got, "rows").?;
            for (rows.array.items) |row| try out.appendSlice(a, strField(row, "id").?);
            if (got == .object) {
                next.* = strField(got, "next_cursor").?;
                if (next.len > 0) try out.append(a, '>');
            }
            return out.items;
        }
    }.f;
    var next: []const u8 = "";
    const by_due = "{\"kind\":\"page\",\"key\":\"k\",\"table\":\"task\",\"order\":\"due\",\"desc\":true,\"limit\":2,\"after\":\"";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "{\"kind\":\"find\",\"key\":\"k\",\"table\":\"task\",\"field\":\"owner\",\"value\":\"ann\"}", "", "abd" },
        .{ "{\"kind\":\"find_caller\",\"key\":\"k\",\"table\":\"task\",\"field\":\"owner\"}", "bob", "c" },
        .{ "{\"kind\":\"find_caller\",\"key\":\"k\",\"table\":\"task\",\"field\":\"owner\"}", "", "" },
        .{ "{\"kind\":\"all\",\"key\":\"k\",\"table\":\"task\"}", "", "abcd" },
        .{ "{\"kind\":\"find\",\"key\":\"k\",\"table\":\"task\",\"field\":\"o\\\"r\",\"value\":\"ann\"}", "", "a query names a table or field that cannot exist" },
        .{ by_due ++ "\",\"where\":[{\"field\":\"owner\",\"compare\":\"any\",\"value\":null}]}", "", "bc>" },
        .{ by_due ++ "\",\"where\":[{\"field\":\"owner\",\"compare\":\"caller\",\"value\":null},{\"field\":\"due\",\"compare\":\"lt\",\"value\":9}]}", "ann", "a" },
        .{ by_due ++ "\",\"where\":[{\"field\":\"owner\",\"compare\":\"caller\",\"value\":null}]}", "", "" },
        .{ by_due ++ "\",\"where\":[{\"field\":\"owner\",\"compare\":\"eq\",\"value\":[1]}]}", "", "a query compares with a record or a list" },
        .{ by_due ++ "zz\",\"where\":[]}", "", "Invalid cursor" },
        // Last, for the cursor below.
        .{ by_due ++ "\",\"where\":[{\"field\":\"owner\",\"compare\":\"eq\",\"value\":\"ann\"}]}", "", "ba>" },
    }) |c| try testing.expectEqualStrings(c[2], try run_(arena, &tx, c[0], c[1], &next));
    const second = try std.mem.concat(arena, u8, &.{ by_due, next, "\",\"where\":[{\"field\":\"owner\",\"compare\":\"eq\",\"value\":\"ann\"}]}" });
    try testing.expectEqualStrings("d", try run_(arena, &tx, second, "", &next));
}

test "queries: what is due, what an earlier query names, and sums" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try host.Store.open(":memory:");
    defer store.close();
    var tx: host.Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "a.b", .id_seed = "k" };
    for ([_][3][]const u8{
        .{ "job", "a", "{\"id\":\"a\",\"who\":\"w2\",\"due\":2000,\"parts\":[\"w1\",\"w2\",\"\"]}" },
        .{ "job", "b", "{\"id\":\"b\",\"who\":\"w1\",\"due\":2001}" },
        .{ "job", "c", "{\"id\":\"c\",\"who\":\"gone\",\"n\":7}" },
        .{ "who", "w1", "{\"id\":\"w1\",\"boss\":\"w2\",\"kind\":\"x\",\"cents\":5}" },
        .{ "who", "w2", "{\"id\":\"w2\",\"kind\":\"y\",\"cents\":-2}" },
        .{ "who", "w3", "{\"id\":\"w3\",\"kind\":\"x\"}" },
    }) |r| try tx.insert(r[0], r[1], r[2]);
    const page = "{\"kind\":\"page\",\"key\":\"p\",\"table\":\"job\",\"order\":\"\",\"desc\":false,\"limit\":9,\"after\":\"\",\"where\":[";
    const row = "{\"kind\":\"by_id\",\"key\":\"p\",\"table\":\"job\",\"id\":\"";
    const follow = "\"},{\"kind\":\"refs\",\"key\":\"k\",\"table\":\"who\",\"from\":\"p\",\"field\":\"";
    const all = "{\"kind\":\"all\",\"key\":\"p\",\"table\":\"job\"},{\"kind\":\"refs\",\"key\":\"k\",\"table\":\"who\",\"from\":\"p\",\"field\":\"who\"}";
    for ([_][2][]const u8{
        .{ page ++ "{\"field\":\"due\",\"compare\":\"lte_now\",\"value\":null}]}", "p a" },
        .{ row ++ "a" ++ follow ++ "who\"}", "p a k w2" },
        .{ row ++ "a" ++ follow ++ "parts\"}", "p a k w1 w2" },
        .{ row ++ "zz" ++ follow ++ "who\"}", "p k" },
        .{ row ++ "b" ++ follow ++ "due\"}", "a query follows a field that holds no ids" },
        .{ all, "p a b c k w2 w1" },
        .{ all ++ ",{\"kind\":\"refs\",\"key\":\"m\",\"table\":\"who\",\"from\":\"k\",\"field\":\"boss\"}", "p a b c k w2 w1 m w2" },
        .{ "{\"kind\":\"refs\",\"key\":\"k\",\"table\":\"who\",\"from\":\"p\",\"field\":\"who\"}", "a query follows one that did not run before it" },
        .{ "{\"kind\":\"by_id\",\"key\":\"q\",\"table\":\"job\",\"id\":\"a\"}," ++ page ++ "{\"field\":\"due\",\"compare\":\"gt_loaded\",\"value\":{\"from\":\"q\",\"field\":\"due\"}}]}", "q a p b" },
        .{ "{\"kind\":\"by_id\",\"key\":\"q\",\"table\":\"job\",\"id\":\"zz\"}," ++ page ++ "{\"field\":\"due\",\"compare\":\"gt_loaded\",\"value\":{\"from\":\"q\",\"field\":\"due\"}}]}", "q p a b c" },
    }) |c| {
        const qs = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, "[{s}]", .{c[0]}), .{});
        var aw: std.Io.Writer.Allocating = .init(arena);
        const got = if (try writeQueries(&aw.writer, arena, &tx, qs.array.items, "", 2000 * std.time.ns_per_ms)) |p| p.title else blk: {
            var out: std.ArrayList(u8) = .empty;
            const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, "{{{s}}}", .{std.mem.trimEnd(u8, aw.written(), ",")}), .{});
            for (v.object.keys(), v.object.values()) |k, loaded| {
                if (out.items.len > 0) try out.append(arena, ' ');
                try out.appendSlice(arena, k);
                const rows: []const std.json.Value = if (loaded == .array) loaded.array.items else if (field(loaded, "rows")) |r| r.array.items else if (field(loaded, "Ok")) |r| &.{r} else &.{};
                for (rows) |r| try out.print(arena, " {s}", .{strField(r, "id").?});
            }
            break :blk out.items;
        };
        try testing.expectEqualStrings(c[1], got);
    }
    for ([_][2][]const u8{
        .{ "{\"kind\":\"sums\",\"key\":\"k\",\"table\":\"who\",\"by\":\"kind\",\"fields\":[\"cents\"]}", "\"k\":[{\"rows\":2,\"kind\":\"x\",\"cents\":5},{\"rows\":1,\"kind\":\"y\",\"cents\":-2}]," },
        .{ "{\"kind\":\"sums\",\"key\":\"k\",\"table\":\"none\",\"by\":\"\",\"fields\":[\"cents\"]}", "\"k\":[{\"rows\":0,\"cents\":0}]," },
    }) |c| {
        const q = try std.json.parseFromSliceLeaky(std.json.Value, arena, c[0], .{});
        var aw: std.Io.Writer.Allocating = .init(arena);
        try testing.expect(try writeQueries(&aw.writer, arena, &tx, &.{q}, "", 0) == null);
        try testing.expectEqualStrings(c[1], aw.written());
    }
    // More rows than one page of the scan.
    for (0..2500) |i| try tx.insert("many", try std.fmt.allocPrint(arena, "{d:0>5}", .{i}), try std.fmt.allocPrint(arena, "{{\"n\":{d}}}", .{i}));
    var aw: std.Io.Writer.Allocating = .init(arena);
    const many = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"kind\":\"sums\",\"key\":\"k\",\"table\":\"many\",\"by\":\"\",\"fields\":[\"n\"]}", .{});
    try testing.expect(try writeQueries(&aw.writer, arena, &tx, &.{many}, "", 0) == null);
    try testing.expectEqualStrings("\"k\":[{\"rows\":2500,\"n\":3123750}],", aw.written());
}

test "scheduled ops are nobody's to call, and published nowhere" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const app = try parseDescribe(a, try std.mem.concat(a, u8, &.{ fake_describe[0 .. fake_describe.len - 1], ",\"every\":[{\"op\":\"t.put\",\"every_ms\":1000}]}" }));
    try testing.expect(std.mem.indexOf(u8, app.ops_index, "\"name\":\"t.put\"") == null);
    var store = try host.Store.open(":memory:");
    defer store.close();
    const served: host.App = .{ .io = testing.io, .routes = install(app, .{ .load = fake.load, .decide = fake.decide }), .store = &store };
    try testing.expectEqual(@as(?i64, std.time.ns_per_s), served.routes[0].every_ns);
    try testing.expectEqual(@as(u16, 404), served.handle(a, .{ .method = .POST, .path = "/op/t.put", .body = "{\"id\":\"x\",\"name\":\"n\"}", .idempotency_key = "k" }).status);
}

test "indexes: ops' declarations joined by table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var all: std.ArrayList(host.queries.TableIndexes) = .empty;
    try addIndex(arena, &all, "a", &.{"x"});
    try addIndex(arena, &all, "b", &.{"x"});
    try addIndex(arena, &all, "a", &.{ "x", "y" });
    try addIndex(arena, &all, "a", &.{"x"});
    try testing.expectEqual(@as(usize, 2), all.items.len);
    try testing.expectEqual(@as(usize, 2), all.items[0].indexes.len);
}

test "job ops: input checked at once, then queued and run in the background" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena_state.allocator();
    _ = try h.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}");
    try testing.expectEqual(true, field((try h.get("/_agent/ops/t.count")).v, "job").?.bool);

    const bad = try h.post("/op/t.count", "", null, "[]");
    try testing.expectEqual(@as(u16, 400), bad.status);
    try testing.expectEqualStrings("invalid_input", errCode(bad));

    const plan = try h.post("/op/t.count", "mode=plan", null, "{}");
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expectEqual(@as(i64, 1), field(field(plan.v, "data").?, "n").?.integer);

    const started = try h.post("/op/t.count", "", "j1", "{}");
    try testing.expectEqual(@as(u16, 202), started.status);
    try testing.expectEqualStrings("job_started", errCode(started));
    const url = strField(started.v, "job").?;
    try testing.expectEqual(@as(usize, 1), try h.app.runJobs(testing.allocator));
    const done = (try h.get(url)).v;
    try testing.expectEqualStrings("succeeded", strField(done, "status").?);
    try testing.expectEqual(@as(i64, 1), field(field(field(done, "response").?, "data").?, "n").?.integer);
    _ = a;
}

test "replay: a recorded call decides the same; a changed decide diverges" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena_state.allocator();
    const put = try h.post("/op/t.put", "", "k1", "{\"id\":\"x\",\"name\":\"a\"}");
    const dup = try h.post("/op/t.put", "", "k2", "{\"id\":\"x\",\"name\":\"b\"}");
    const found = try h.post("/op/t.find", "", null, "{\"name\":\"a\"}");
    const app = try parseDescribe(a, fake_describe);
    var sim: host.Sim = .init(0);

    for ([_]Harness.Res{ put, dup, found }) |r| {
        const rec = try h.getRaw(try std.fmt.allocPrint(a, "/_agent/trace/{s}/replay", .{strField(r.v, "trace").?}));
        const got = try replay(sim.io(), app, .{ .load = fake.load, .decide = fake.decide }, a, rec);
        try testing.expect(got.same);
    }

    // A decide that finds no rows decides differently from the same reads.
    const changed = struct {
        fn decide(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) error{OutOfMemory}![]const u8 {
            return "{\"ok\":true,\"output\":{\"rows\":[]},\"effects\":[]}";
        }
    };
    const rec = try h.getRaw(try std.fmt.allocPrint(a, "/_agent/trace/{s}/replay", .{strField(found.v, "trace").?}));
    const got = try replay(sim.io(), app, .{ .load = fake.load, .decide = changed.decide }, a, rec);
    try testing.expect(!got.same);
    try testing.expect(std.mem.indexOf(u8, got.recorded, "\"name\":\"a\"") != null);
    try testing.expectEqualStrings("{\"status\":200,\"ok\":true,\"data\":{\"rows\":[]}}", got.replayed);
}

test "rfc3339" {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    try testing.expectEqualStrings("2026-12-15T12:05:00Z", try rfc3339(fba.allocator(), 1_797_336_300 * std.time.ns_per_s));
}

// ---- REST routes (`Op.http`, docs/rest-bindings.md) ----

const rest_describe =
    \\{"galdr":"0.5.0","ops":[
    \\{"name":"t.put","doc":"Put.","input_schema":{"type":"object","properties":{"id":{"type":"string"},"n":{"type":["integer","null"]}}},
    \\ "output_schema":{"type":"object","properties":{"id":{"type":"string"},"key":{"type":"string"}}},"effects":["write"],"idempotency":"key_required",
    \\ "errors":[{"code":"already_exists","next":[]}]},
    \\{"name":"t.find","doc":"Find.","input_schema":{"type":"object","properties":{"name":{"type":"string"}}},"output_schema":{"type":"object","properties":{"rows":{}}},
    \\ "effects":["read"],"idempotency":"none","errors":[]},
    \\{"name":"t.seal","doc":"Seal.","input_schema":{"type":"object","properties":{"id":{"type":"string"}}},"output_schema":{"type":"object","properties":{}},
    \\ "effects":["write","irreversible"],"idempotency":"key_required","errors":[]}
    \\],"http":[
    \\{"op":"t.put","method":"PUT","path":"/t/{id}","status":201,"location":"/t/{id}","key":"required","errors":[{"code":"already_exists","status":409}]},
    \\{"op":"t.find","method":"GET","path":"/t","status":0,"location":"","key":"required","errors":[]},
    \\{"op":"t.seal","method":"POST","path":"/t/{id}/seal","status":0,"location":"","key":"required","errors":[]}
    \\],"problems":[]}
;

fn restHeader(res: host.Response, name: []const u8) ?[]const u8 {
    for (res.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

test "REST routes: bound from roc_describe and served by bifrost_host" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const described = try parseDescribe(a, rest_describe);
    try testing.expectEqual(@as(usize, 0), described.problems.len);
    const put = described.ops[0].http.?;
    try testing.expectEqual(host.rest.Method.PUT, put.method);
    try testing.expectEqual(host.rest.Kind.integer, put.fields[1].kind);
    // An output with no fields answers 204.
    try testing.expectEqual(@as(u16, 204), described.ops[2].http.?.status);
    try testing.expectEqual(@as(u16, 200), described.ops[1].http.?.status);

    var store = try host.Store.open(":memory:");
    defer store.close();
    g_fixed_now = "2026-12-15T12:00:00Z";
    defer g_fixed_now = null;
    const app: host.App = .{
        .io = testing.io,
        .routes = install(described, .{ .load = fake.load, .decide = fake.decide }),
        .store = &store,
        .docs = .{ .ops_index = described.ops_index, .descriptors = described.descriptors },
    };

    const made = app.handle(a, .{ .method = .PUT, .path = "/t/a", .body = "{\"n\":3}", .idempotency_key = "k1" });
    try testing.expectEqual(@as(u16, 201), made.status);
    try testing.expectEqualStrings("{\"id\":\"a\",\"key\":\"k1\"}", made.body);
    try testing.expectEqualStrings("/t/a", restHeader(made, "Location").?);

    // A domain error gets the binding's status, as problem+json.
    const dup = app.handle(a, .{ .method = .PUT, .path = "/t/a", .body = "{}", .idempotency_key = "k2" });
    try testing.expectEqual(@as(u16, 409), dup.status);
    try testing.expectEqualStrings("application/problem+json", dup.content_type);
    try testing.expect(std.mem.indexOf(u8, dup.body, "\"code\":\"already_exists\"") != null);

    // Path and body disagree: 400 before the op runs.
    const clash = app.handle(a, .{ .method = .PUT, .path = "/t/a", .body = "{\"id\":\"b\"}", .idempotency_key = "k3" });
    try testing.expectEqual(@as(u16, 400), clash.status);

    const found = app.handle(a, .{ .method = .GET, .path = "/t", .query = "name=x" });
    try testing.expectEqual(@as(u16, 200), found.status);
    try testing.expectEqualStrings("{\"rows\":[]}", found.body);

    const wrong = app.handle(a, .{ .method = .DELETE, .path = "/t" });
    try testing.expectEqual(@as(u16, 405), wrong.status);
    try testing.expectEqualStrings("GET, HEAD", restHeader(wrong, "Allow").?);

    // A gated op answers 202 with the approval to wait for.
    const sealed = app.handle(a, .{ .method = .POST, .path = "/t/a/seal", .body = "{}", .idempotency_key = "k4" });
    try testing.expectEqual(@as(u16, 202), sealed.status);
    try testing.expect(restHeader(sealed, "Location") != null);

    // The envelope endpoint is unchanged.
    const env = app.handle(a, .{ .method = .POST, .path = "/op/t.find", .body = "{\"name\":\"x\"}" });
    try testing.expect(std.mem.startsWith(u8, env.body, "{\"ok\":true"));
}

test "REST routes: a bad binding is a contract problem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bad = try std.mem.replaceOwned(u8, a, rest_describe,
        \\{"op":"t.find","method":"GET","path":"/t","status":0
    ,
        \\{"op":"t.nope","method":"GET","path":"/x","status":0,"location":"","key":"required","errors":[]},
        \\{"op":"t.put","method":"GET","path":"/q/{id}","status":0,"location":"","key":"required","errors":[]},
        \\{"op":"t.put","method":"PUT","path":"/z/{id}","status":0,"location":"","key":"required","errors":[]},
        \\{"op":"t.find","method":"PUT","path":"/t/{name}","status":0
    );
    const described = try parseDescribe(a, bad);
    var all: std.ArrayList(u8) = .empty;
    for (described.problems) |p| try all.print(a, "{s}\n", .{p});
    try testing.expect(std.mem.indexOf(u8, all.items, "t.nope: has a route but no such op is declared") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "t.put: has more than one route") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "(rule http-route-duplicate)") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "t.put: binds GET /q/{id}: ") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "(rule http-get-read-only)") != null);
}

// ---- Accounts, request context, live notices, body modes (bifrost 0.7.0) ----

const acct_describe =
    \\{"galdr":"0.5.0","ops":[
    \\{"name":"acct.join","doc":"Join.","input_schema":{"type":"object","properties":{"name":{"type":"string"}}},"output_schema":{"type":"object","properties":{"token":{"type":"string"}}},
    \\ "effects":["write"],"idempotency":"key_required","errors":[]},
    \\{"name":"acct.ping","doc":"Ping.","input_schema":{"type":"object","properties":{}},"output_schema":{"type":"object","properties":{"caller":{"type":"string"},"ip":{"type":"string"},"country":{"type":"string"}}},
    \\ "effects":["write"],"idempotency":"key_required","errors":[],"auth":"required"},
    \\{"name":"acct.leave","doc":"Leave.","input_schema":{"type":"object","properties":{}},"output_schema":{"type":"object","properties":{}},
    \\ "effects":["write"],"idempotency":"key_required","errors":[],"auth":"required"},
    \\{"name":"acct.photo","doc":"Photo.","input_schema":{"type":"object","properties":{"photo":{"type":"string"}}},"output_schema":{"type":"object","properties":{"photo":{"type":"string"}}},
    \\ "effects":["write"],"idempotency":"key_required","errors":[]}
    \\],"http":[
    \\{"op":"acct.join","method":"POST","path":"/join","status":0,"location":"","key":"optional","errors":[]},
    \\{"op":"acct.ping","method":"POST","path":"/ping","status":0,"location":"","key":"optional","errors":[]},
    \\{"op":"acct.photo","method":"POST","path":"/photo","status":0,"location":"","key":"optional","errors":[],"body":"raw","body_field":"photo","max_body":4}
    \\],"context":[{"op":"acct.ping","request":true,"presence":false}],"problems":[]}
;

const acct = struct {
    fn load(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) error{OutOfMemory}![]const u8 {
        return "{\"ok\":true,\"queries\":[]}";
    }
    fn decide(_: ?*anyopaque, arena: std.mem.Allocator, op: []const u8, input: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8 {
        const l = std.json.parseFromSliceLeaky(std.json.Value, arena, loaded, .{}) catch unreachable;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch unreachable;
        // The host's members never reach the op's input.
        std.debug.assert(field(v, "_caller") == null and field(v, "_request") == null);
        if (std.mem.eql(u8, op, "acct.join")) {
            const name = strField(v, "name").?;
            const token = if (field(l, "external")) |e| strField(e, "credential_issue").? else "";
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"token\":{f}}},\"effects\":[{{\"kind\":\"credential\",\"subject\":{f}}}]}}", .{ std.json.fmt(token, .{}), std.json.fmt(name, .{}) });
        }
        if (std.mem.eql(u8, op, "acct.ping")) {
            const caller = strField(l, "caller").?;
            const r = field(l, "request").?;
            const headers = field(r, "headers").?.array.items;
            const country = if (headers.len > 0) strField(headers[0], "value").? else "";
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"caller\":{f},\"ip\":{f},\"country\":{f}}},\"effects\":[{{\"kind\":\"notify\",\"to\":{f},\"message\":{{\"type\":\"pong\"}}}}]}}", .{
                std.json.fmt(caller, .{}), std.json.fmt(strField(r, "client_ip").?, .{}), std.json.fmt(country, .{}), std.json.fmt(caller, .{}),
            });
        }
        if (std.mem.eql(u8, op, "acct.leave"))
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{}},\"effects\":[{{\"kind\":\"revoke\",\"subject\":{f}}}]}}", .{std.json.fmt(strField(l, "caller").?, .{})});
        return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"photo\":{f}}},\"effects\":[]}}", .{std.json.fmt(strField(v, "photo").?, .{})});
    }
};

const TestHeaders = struct {
    pairs: []const [2][]const u8,
    fn get(ctx: *const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const TestHeaders = @ptrCast(@alignCast(ctx));
        for (self.pairs) |p| if (std.ascii.eqlIgnoreCase(p[0], name)) return p[1];
        return null;
    }
    fn of(self: *const TestHeaders) host.Headers {
        return .{ .ctx = self, .get = get };
    }
};

test "accounts: credentials, loaded.caller and loaded.request, notices, revoke, raw bodies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const described = try parseDescribe(a, acct_describe);
    try testing.expectEqual(@as(usize, 0), described.problems.len);
    try testing.expectEqual(host.Auth.required, described.ops[1].auth);
    try testing.expect(described.ops[1].context.request);
    try testing.expectEqual(@as(?usize, 4), described.ops[3].http.?.max_body);
    const spec = try @import("discovery.zig").openapi(a, described.ops, .{ .name = "t", .version = "0" });
    try testing.expect(std.mem.indexOf(u8, spec, "\"securitySchemes\":{\"bearer\"") != null);
    try testing.expect(std.mem.indexOf(u8, spec, "\"security\":[{\"bearer\":[]}]") != null);

    var store = try host.Store.open(":memory:");
    defer store.close();
    g_fixed_now = "2026-12-15T12:00:00Z";
    defer g_fixed_now = null;
    const app: host.App = .{
        .io = testing.io,
        .routes = install(described, .{ .load = acct.load, .decide = acct.decide }),
        .store = &store,
        .context_headers = &.{"cf-ipcountry"},
        .docs = .{ .ops_index = described.ops_index, .descriptors = described.descriptors },
    };

    const joined = app.handle(a, .{ .method = .POST, .path = "/join", .body = "{\"name\":\"ana\"}" });
    try testing.expectEqual(@as(u16, 200), joined.status);
    const token = strField(try std.json.parseFromSliceLeaky(std.json.Value, a, joined.body, .{}), "token").?;
    try testing.expectEqual(@as(usize, 64), token.len);

    // Without a credential: 401; with one, the op sees its subject and where it came from.
    try testing.expectEqual(@as(u16, 401), app.handle(a, .{ .method = .POST, .path = "/ping", .body = "{}" }).status);
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    const hs: TestHeaders = .{ .pairs = &.{ .{ "authorization", bearer }, .{ "cf-ipcountry", "RO" } } };
    const pinged = app.handle(a, .{ .method = .POST, .path = "/ping", .body = "{}", .caller = "203.0.113.5", .headers = hs.of() });
    try testing.expectEqual(@as(u16, 200), pinged.status);
    try testing.expectEqualStrings("{\"caller\":\"ana\",\"ip\":\"203.0.113.5\",\"country\":\"RO\"}", pinged.body);
    // A client may not send the host's members.
    try testing.expectEqual(@as(u16, 400), app.handle(a, .{ .method = .POST, .path = "/ping", .body = "{\"_caller\":\"bo\"}", .headers = hs.of() }).status);

    // The notice is a recorded effect of the call; revoking ends the credential.
    const left = app.handle(a, .{ .method = .POST, .path = "/op/acct.leave", .body = "{}", .idempotency_key = "l1", .headers = hs.of() });
    try testing.expectEqual(@as(u16, 200), left.status);
    try testing.expectEqual(@as(u16, 401), app.handle(a, .{ .method = .POST, .path = "/ping", .body = "{}", .headers = hs.of() }).status);

    // A raw body arrives base64; past the route's limit, 413.
    const photo = app.handle(a, .{ .method = .POST, .path = "/photo", .body = "\x89PN" });
    try testing.expectEqual(@as(u16, 200), photo.status);
    try testing.expectEqualStrings("{\"photo\":\"iVBO\"}", photo.body);
    try testing.expectEqual(@as(u16, 413), app.handle(a, .{ .method = .POST, .path = "/photo", .body = "12345" }).status);
}

/// Renews every credential of ana: at once, or (`late`) by deciding to only once it has the
/// new token.
const renew = struct {
    var late = false;
    fn decide(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8, _: []const u8, loaded: []const u8) error{OutOfMemory}![]const u8 {
        const l = std.json.parseFromSliceLeaky(std.json.Value, arena, loaded, .{}) catch unreachable;
        const got = field(l, "external");
        const revoke = if (late and got == null) "" else ",{\"kind\":\"revoke\",\"subject\":\"ana\"}";
        return std.fmt.allocPrint(arena, "{{\"ok\":true,\"output\":{{\"tokens\":{f}}},\"effects\":[{{\"kind\":\"credential\",\"subject\":\"ana\",\"as\":\"phone\"}},{{\"kind\":\"credential\",\"subject\":\"ana\",\"as\":\"laptop\"}}{s}]}}", .{ std.json.fmt(got, .{}), revoke });
    }
};

test "accounts: a revoke beside new credentials ends the old ones and none of the new" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var store = try host.Store.open(":memory:");
    defer store.close();
    try store.saveCredential(a, "old", "ana", 1);
    const app: host.App = .{ .io = testing.io, .routes = install(try parseDescribe(a, acct_describe), .{ .load = acct.load, .decide = renew.decide }), .store = &store };

    // Too late to tell old from new: refused, and nothing changes.
    renew.late = true;
    const refused = app.handle(a, .{ .method = .POST, .path = "/op/acct.join", .body = "{}", .idempotency_key = "late" });
    try testing.expectEqual(@as(u16, 500), refused.status);
    try testing.expect(std.mem.indexOf(u8, refused.body, "return both from the first decide") != null);
    try testing.expect(try store.credential(a, "old") != null);

    renew.late = false;
    const res = app.handle(a, .{ .method = .POST, .path = "/op/acct.join", .body = "{}", .idempotency_key = "now" });
    try testing.expectEqual(@as(u16, 200), res.status);
    const env = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body, .{});
    const tokens = field(field(env, "data").?, "tokens").?;
    for ([_][]const u8{ "phone", "laptop" }) |name| try testing.expect(try store.credential(a, strField(tokens, name).?) != null);
    try testing.expect(try store.credential(a, "old") == null);
}

test "migrations: declared, run through Roc's answers, refused by name or by row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const app = try parseDescribe(arena, "{\"ops\":[],\"migrations\":[{\"name\":\"m\",\"table\":\"t\",\"to\":\"u\"},{\"name\":\"m\",\"table\":\"t\",\"to\":\"t\"}]}");
    try testing.expectEqual(@as(usize, 1), app.problems.len);
    try testing.expectEqualStrings("migration \"m\" is declared twice (rule migration-name)", app.problems[0]);

    const roc = struct {
        fn f(_: std.mem.Allocator, _: []const u8, row: []const u8) error{OutOfMemory}![]const u8 {
            if (std.mem.eql(u8, row, "{}")) return "{\"ok\":true}";
            if (std.mem.eql(u8, row, "{\"bad\":1}")) return "{\"ok\":false,\"error\":{\"title\":\"no\"}}";
            return "{\"ok\":true,\"row\":{\"b\":2}}";
        }
    }.f;
    const list = (try migrations(arena, app.migrations, roc))[0..1];
    var store = try host.Store.open(":memory:");
    defer store.close();
    try store.put("t", "1", "{\"a\":1}");
    try store.put("t", "2", "{}");
    try store.put("t", "3", "{\"bad\":1}");
    const no = try host.migrate.run(&store, testing.allocator, arena, list, 1, false);
    try testing.expect(std.mem.indexOf(u8, no.refused, "\"3\": RowRefused") != null);
    try store.put("t", "3", "{}");
    const yes = try host.migrate.run(&store, testing.allocator, arena, list, 1, false);
    try testing.expectEqual(@as(usize, 2), yes.applied[0].deleted);
    var tx: host.Tx = .{ .store = &store, .arena = arena, .mode = .plan, .op = "", .id_seed = "" };
    try testing.expectEqualStrings("{\"b\":2}", (try tx.get("u", "1")).?);
}
