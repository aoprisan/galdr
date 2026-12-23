//! The outside services an app's ops may call (`Effect.external`, `Effect.money`,
//! `Effect.money_through`), outside Roc. Three kinds:
//!
//! - HTTP services the app declares (`Service.http` on `Op.calls`, docs/services.md).
//!   A 2xx answers `{"Ok": <body>}` and a refusal `{"Err": {"status", "body"}}`, which
//!   `decide` reads as a `Try`. No answer, a timeout, 408, 425, 429 and 5xx are errors:
//!   the call rolls back, and a retry sends the service the same idempotency key. With
//!   `Service.answer_failures` they are an `Err` too (status 0 when nobody answered).
//! - `geoip.country` (`Service.geoip`), which the host answers from the file of address
//!   ranges in `GALDR_GEOIP`.
//! - Built-in fakes for the contract's reference app: `mail.send` sends nothing and
//!   answers a message id derived from the call's retry-stable key; `payments.transfer`,
//!   behind every `Money` effect, moves nothing and answers a payment id the same way. A
//!   declared service of the same name replaces a fake for the ops that list it.
//!
//! A plan gets a service's `planned` response without calling anything. HTTP calls are
//! made only after `goLive`, which reads the secrets; a simulation uses `standIn`, where
//! every HTTP service answers as planned.
const std = @import("std");
const Io = std.Io;
const host = @import("bifrost_host");
const galdr = @import("galdr.zig");
const rename = @import("names.zig");

const log = std.log.scoped(.galdr);

/// One declared HTTP service (`Service.http`), from `roc_describe`'s `calls`.
pub const Http = struct {
    name: []const u8,
    method: std.http.Method,
    url: []const u8,
    /// `{"Ok": <planned body>}`.
    planned: []const u8,
    headers: []const Header,
    encoding: Encoding = .json,
    /// `decide` gets failures as an `Err` (`Service.answer_failures`).
    answers_failures: bool = false,
    key_header: []const u8,
    timeout_ms: u32,
    /// Members called something else on the wire (`Service.rename`).
    renames: []const rename.Rename = &.{},

    pub const Encoding = enum { json, form, multipart };

    fn isGeoip(s: Http) bool {
        return std.mem.eql(u8, s.url, geoip_url);
    }

    pub const Header = struct {
        name: []const u8,
        kind: Kind,
        /// The value (`text`) or the environment variable that holds it. `query` is no
        /// header but a parameter of the URL.
        value: []const u8,
        /// `basic`: the environment variable that holds the password.
        password: []const u8,

        pub const Kind = enum { text, env, bearer, basic, query };
    };
};

pub const max_timeout_ms = 60_000;
/// The largest answer read from a service; a longer one fails the call.
const max_response = 1 << 20;
/// What `Service.geoip` has for a URL.
const geoip_url = "galdr:geoip";
/// The largest `GALDR_GEOIP` file.
const max_ranges_file = 1 << 30;

pub const Service = struct {
    name: []const u8,
    /// The response a plan gets: the shape of a real one, with placeholder values.
    planned: []const u8,
    call: *const fn (req: host.ExternalRequest) anyerror![]const u8,
};

pub const services = [_]Service{
    .{ .name = "mail.send", .planned = "{\"message_id\":\"msg_planned\"}", .call = fakeMailSend },
    .{ .name = money_service, .planned = "{\"payment_id\":\"pay_planned\"}", .call = fakePaymentsTransfer },
};

/// The service every `Money` effect moves money through (`Tx.money`).
pub const money_service = "payments.transfer";

fn find(name: []const u8) ?*const Service {
    for (&services) |*s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// What a plan gets from service `name` in an op that declares `declared`, or null when
/// the op may not call it: an op reaches the services it lists, and the fakes.
pub fn plannedFor(declared: []const Http, name: []const u8) ?[]const u8 {
    for (declared) |s| if (std.mem.eql(u8, s.name, name)) return s.planned;
    // A fake never answers for a service that is real elsewhere in the app.
    for (g_http) |s| if (std.mem.eql(u8, s.name, name)) return null;
    return if (find(name)) |s| s.planned else null;
}

// ---- declared services ----

var g_http: []const Http = &.{};
var g_mode: union(enum) { off, stand_in, live: Live } = .off;

const Live = struct {
    /// Per service, what to send: the URL (after overrides) and the headers with their
    /// secrets.
    targets: []const Target,
    ranges: Ranges = .{},
    client: std.http.Client,
    /// Guards `client`, whose root certificates are read again every hour.
    mutex: Io.Mutex = .init,
    certs_at: ?Io.Timestamp = null,

    const Target = struct { url: []const u8, headers: []const std.http.Header };
};

/// Make `list` the app's declared services. HTTP calls fail until `goLive` or `standIn`.
pub fn install(list: []const Http) void {
    g_http = list;
    g_mode = .off;
}

/// Answer every HTTP service with its planned response (`<app> sim`).
pub fn standIn() void {
    g_mode = .stand_in;
}

pub const Getenv = *const fn (name: [*:0]const u8) ?[]const u8;

/// Read the services' secrets and URL overrides (`GALDR_SERVICE_<NAME>_URL`) and allow
/// HTTP calls, and the address ranges (`GALDR_GEOIP`) if a service needs them. Returns what is missing or malformed, naming variables but never their
/// values; calls stay off unless that is empty. `gpa` keeps the settings while serving;
/// `client_gpa` (thread-safe) serves the connections.
pub fn goLive(io: Io, client_gpa: std.mem.Allocator, gpa: std.mem.Allocator, getenv: Getenv) error{OutOfMemory}![]const []const u8 {
    var bad: std.ArrayList([]const u8) = .empty;
    const targets = try gpa.alloc(Live.Target, g_http.len);
    for (g_http, targets) |s, *t| {
        if (s.isGeoip()) {
            t.* = .{ .url = s.url, .headers = &.{} };
            continue;
        }
        const url_var = try urlVariable(gpa, s.name);
        var url = getenv(url_var) orelse s.url;
        if (!validUrl(url)) try bad.append(gpa, try std.fmt.allocPrint(gpa, "{s} must be an absolute http or https URL", .{url_var}));
        var headers: std.ArrayList(std.http.Header) = .empty;
        for (s.headers) |h| try headers.append(gpa, .{ .name = h.name, .value = switch (h.kind) {
            .text => h.value,
            .env => try secret(gpa, getenv, s.name, h.value, &bad),
            .bearer => try std.fmt.allocPrint(gpa, "Bearer {s}", .{try secret(gpa, getenv, s.name, h.value, &bad)}),
            .basic => blk: {
                const pair = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ try secret(gpa, getenv, s.name, h.value, &bad), try secret(gpa, getenv, s.name, h.password, &bad) });
                break :blk try std.fmt.allocPrint(gpa, "Basic {b64}", .{pair});
            },
            .query => {
                var out: Io.Writer.Allocating = .init(gpa);
                const w = &out.writer;
                writeParameter(w, url, h.name, try secret(gpa, getenv, s.name, h.value, &bad)) catch return error.OutOfMemory;
                url = out.written();
                continue;
            },
        } });
        t.* = .{ .url = url, .headers = headers.items };
    }
    const ranges: Ranges = for (g_http) |s| {
        if (!s.isGeoip()) continue;
        const path = getenv("GALDR_GEOIP") orelse break .{};
        const text = Io.Dir.cwd().readFileAlloc(io, path, client_gpa, .limited(max_ranges_file)) catch |err| {
            try bad.append(gpa, try std.fmt.allocPrint(gpa, "GALDR_GEOIP: cannot read {s} ({s})", .{ path, @errorName(err) }));
            break .{};
        };
        defer client_gpa.free(text);
        const r = try Ranges.parse(gpa, text);
        if (r.list.len == 0) try bad.append(gpa, try std.fmt.allocPrint(gpa, "GALDR_GEOIP: {s} has no line \"first address,last address,country\"", .{path}));
        break r;
    } else .{};
    if (bad.items.len == 0) g_mode = .{ .live = .{ .targets = targets, .ranges = ranges, .client = .{ .allocator = client_gpa, .io = io } } };
    return bad.items;
}

/// Close the HTTP client; calls fail again until the next `goLive`.
pub fn stop() void {
    if (g_mode == .live) g_mode.live.client.deinit();
    g_mode = .off;
}

/// `url` with one more parameter in its query. The value is escaped, so it cannot be read
/// as a `{field}` either.
fn writeParameter(w: *Io.Writer, url: []const u8, name: []const u8, value: []const u8) Io.Writer.Error!void {
    try w.print("{s}{c}", .{ url, @as(u8, if (std.mem.indexOfScalar(u8, url, '?') == null) '?' else '&') });
    try percent(w, name);
    try w.writeByte('=');
    try percent(w, value);
}

/// The secret in environment variable `name`, without surrounding whitespace.
fn secret(gpa: std.mem.Allocator, getenv: Getenv, service: []const u8, name: []const u8, bad: *std.ArrayList([]const u8)) error{OutOfMemory}![]const u8 {
    const text = std.mem.trim(u8, getenv(try gpa.dupeSentinel(u8, name, 0)) orelse "", " \t\r\n");
    if (text.len == 0) {
        try bad.append(gpa, try std.fmt.allocPrint(gpa, "{s} is not set: service {s} needs it", .{ name, service }));
    } else if (!validHeaderValue(text)) {
        try bad.append(gpa, try std.fmt.allocPrint(gpa, "{s} holds control characters: service {s} cannot send it in a header", .{ name, service }));
    }
    return text;
}

/// `mail.send` -> `GALDR_SERVICE_MAIL_SEND_URL`.
fn urlVariable(gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}![:0]const u8 {
    const out = try std.fmt.allocPrintSentinel(gpa, "GALDR_SERVICE_{s}_URL", .{name}, 0);
    for (out) |*c| c.* = if (c.* == '.') '_' else std.ascii.toUpper(c.*);
    return out;
}

fn validUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return false;
    const rest = url[std.mem.indexOf(u8, url, "://").? + 3 ..];
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    // `{field}` belongs in the path or query: a request must not choose the host.
    if (authority.len == 0 or std.mem.indexOfAny(u8, authority, "{}@") != null) return false;
    for (url) |c| if (c <= ' ' or c == 0x7f) return false;
    return std.mem.indexOfScalar(u8, url, '#') == null;
}

fn validHeaderName(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return name.len > 0;
}

fn validHeaderValue(value: []const u8) bool {
    for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
    return true;
}

/// A name `decide` can read from `loaded.external`: a Roc record field.
pub fn validKey(key: []const u8) bool {
    if (key.len == 0 or !std.ascii.isLower(key[0])) return false;
    for (key) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
    return true;
}

pub const ParseError = error{ InvalidDescribe, OutOfMemory };

/// Parse one op's `services`. Contract problems (rule service-*) go to `problems`.
pub fn parse(gpa: std.mem.Allocator, op: []const u8, list: std.json.Value, problems: *std.ArrayList([]const u8)) ParseError![]const Http {
    if (list != .array) return error.InvalidDescribe;
    const out = try gpa.alloc(Http, list.array.items.len);
    for (list.array.items, out, 0..) |v, *s, i| {
        const planned = galdr.field(v, "planned") orelse return error.InvalidDescribe;
        const headers_v = galdr.field(v, "headers") orelse return error.InvalidDescribe;
        const timeout = galdr.field(v, "timeout_ms") orelse return error.InvalidDescribe;
        const failures = galdr.field(v, "answers_failures") orelse return error.InvalidDescribe;
        if (headers_v != .array or timeout != .integer or failures != .bool) return error.InvalidDescribe;
        const headers = try gpa.alloc(Http.Header, headers_v.array.items.len);
        for (headers_v.array.items, headers) |hv, *h| h.* = .{
            .name = galdr.strField(hv, "name") orelse return error.InvalidDescribe,
            .kind = std.meta.stringToEnum(Http.Header.Kind, galdr.strField(hv, "kind") orelse "") orelse return error.InvalidDescribe,
            .value = galdr.strField(hv, "value") orelse return error.InvalidDescribe,
            .password = galdr.strField(hv, "password") orelse return error.InvalidDescribe,
        };
        s.* = .{
            .name = galdr.strField(v, "name") orelse return error.InvalidDescribe,
            .method = std.meta.stringToEnum(std.http.Method, galdr.strField(v, "method") orelse "") orelse return error.InvalidDescribe,
            .url = galdr.strField(v, "url") orelse return error.InvalidDescribe,
            .planned = try std.fmt.allocPrint(gpa, "{{\"Ok\":{f}}}", .{std.json.fmt(planned, .{})}),
            .headers = headers,
            .encoding = std.meta.stringToEnum(Http.Encoding, galdr.strField(v, "encoding") orelse "") orelse return error.InvalidDescribe,
            .answers_failures = failures.bool,
            .key_header = galdr.strField(v, "key_header") orelse return error.InvalidDescribe,
            .timeout_ms = if (timeout.integer >= 1 and timeout.integer <= max_timeout_ms) @intCast(timeout.integer) else 0,
        };
        var bad_rename: ?[]const u8 = null;
        if (galdr.field(v, "renames")) |r| s.renames = try rename.parse(gpa, r, &bad_rename);
        const key = try gpa.dupe(u8, s.name);
        std.mem.replaceScalar(u8, key, '.', '_');
        const why: ?[]const u8 = why: {
            if (!validKey(key) or std.mem.indexOfScalar(u8, s.name, '.') == null) break :why "its name must be dotted lowercase, e.g. mail.send";
            if (std.mem.eql(u8, s.name, "credential.issue")) break :why "the host keeps that name for Effect.issue_credential";
            if (std.mem.eql(u8, s.name, "geoip.country") != s.isGeoip()) break :why "the host keeps that name for Service.geoip";
            if (s.isGeoip()) break :why if (s.headers.len > 0 or s.renames.len > 0) "it takes no settings" else null;
            if (!validUrl(s.url)) break :why "its url must be an absolute http or https URL, with {field} only in the path or query";
            if (!placeholdersClose(s.url)) break :why "its url has an unmatched { or }";
            if (bad_rename) |b| break :why b;
            if (s.timeout_ms == 0) break :why "timeout_ms must be 1 to 60000";
            if (s.encoding != .json and !s.method.requestHasBody()) break :why "form and multipart need a body: Post, Put or Patch";
            if (!validHeaderName(s.key_header)) break :why "key_header is not a header name";
            for (headers) |h| {
                if (h.kind == .query) {
                    if (h.name.len == 0 or h.value.len == 0) break :why "a secret parameter needs a name and an environment variable's name";
                    continue;
                }
                if (!validHeaderName(h.name)) break :why "a header name is not valid";
                if (h.kind == .text and !validHeaderValue(h.value)) break :why "a header value holds control characters";
                if (h.kind != .text and h.value.len == 0 or h.kind == .basic and h.password.len == 0) break :why "a secret needs an environment variable's name";
                for ([_][]const u8{ s.key_header, "host", "content-length", "content-type", "transfer-encoding", "connection", "accept-encoding" }) |own|
                    if (std.ascii.eqlIgnoreCase(h.name, own)) break :why "it sets a header the host sets itself";
            }
            for (out[0..i]) |prev| if (std.mem.eql(u8, prev.name, s.name)) break :why "the op lists it twice";
            break :why null;
        };
        if (why) |w| try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: service {s}: {s} (rule service-http)", .{ op, s.name, w }));
    }
    return out;
}

/// Whether two ops' declarations of one service name agree (rule service-one-meaning).
pub fn same(a: Http, b: Http) bool {
    if (a.headers.len != b.headers.len) return false;
    for (a.headers, b.headers) |x, y| if (x.kind != y.kind or !std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.value, y.value) or !std.mem.eql(u8, x.password, y.password)) return false;
    if (a.renames.len != b.renames.len) return false;
    for (a.renames, b.renames) |x, y| if (!std.mem.eql(u8, x.roc, y.roc) or !std.mem.eql(u8, x.json, y.json)) return false;
    return a.method == b.method and a.encoding == b.encoding and a.answers_failures == b.answers_failures and a.timeout_ms == b.timeout_ms and
        std.mem.eql(u8, a.url, b.url) and std.mem.eql(u8, a.planned, b.planned) and std.mem.eql(u8, a.key_header, b.key_header);
}

fn placeholdersClose(url: []const u8) bool {
    var open = false;
    for (url, 0..) |c, i| switch (c) {
        '{' => if (open or i + 1 == url.len or url[i + 1] == '}') return false else {
            open = true;
        },
        '}' => if (!open) return false else {
            open = false;
        },
        else => {},
    };
    return !open;
}

const Prepared = struct { url: []const u8, body: ?[]const u8, content_type: []const u8 = "application/json" };

/// Fill `url`'s `{field}`s from the request and put its other members in the body or
/// the query string.
fn prepare(arena: std.mem.Allocator, s: Http, url: []const u8, request: []const u8) !Prepared {
    var members = try std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{});
    if (members != .object) return error.RequestNotAnObject;
    var used: std.ArrayList([]const u8) = .empty;
    var out: Io.Writer.Allocating = .init(arena);
    var rest = url;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return error.BadUrl;
        const name = rest[open + 1 .. close];
        const text = try scalar(arena, members.object.get(name) orelse return error.MissingUrlField);
        // `.` and `..` would name another path once a server normalises it.
        if (text.len == 0 or std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "..")) return error.BadUrlField;
        try out.writer.writeAll(rest[0..open]);
        try percent(&out.writer, text);
        try used.append(arena, name);
        rest = rest[close + 1 ..];
    }
    try out.writer.writeAll(rest);
    for (used.items) |name| _ = members.object.orderedRemove(name);
    if (s.renames.len > 0) {
        var path: []const u8 = "";
        const wire = (try rename.rewrite(arena, s.renames, null, try std.json.Stringify.valueAlloc(arena, members, .{}), .to_json, &path)).?;
        members = try std.json.parseFromSliceLeaky(std.json.Value, arena, wire, .{ .parse_numbers = false });
    }
    if (s.method.requestHasBody()) return switch (s.encoding) {
        .json => .{ .url = out.written(), .body = try std.json.Stringify.valueAlloc(arena, members, .{}) },
        .form => .{ .url = out.written(), .body = try urlEncode(arena, members), .content_type = "application/x-www-form-urlencoded" },
        .multipart => blk: {
            const parts = try multipart(arena, members);
            break :blk .{ .url = out.written(), .body = parts.body, .content_type = try std.fmt.allocPrint(arena, "multipart/form-data; boundary={s}", .{parts.boundary}) };
        },
    };
    if (members.object.count() > 0) {
        try out.writer.writeByte(if (std.mem.indexOfScalar(u8, out.written(), '?') == null) '?' else '&');
        try out.writer.writeAll(try urlEncode(arena, members));
    }
    return .{ .url = out.written(), .body = null };
}

/// One part a member: a `{file_name, content_type, base64}` is a file, a scalar a field.
fn multipart(arena: std.mem.Allocator, members: std.json.Value) !struct { boundary: []const u8, body: []const u8 } {
    const Part = struct { head: []const u8, bytes: []const u8 };
    const parts = try arena.alloc(Part, members.object.count());
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var it = members.object.iterator();
    for (parts) |*p| {
        const e = it.next().?;
        const name = try quoted(arena, e.key_ptr.*);
        const v = e.value_ptr.*;
        if (v == .object) {
            const base64 = galdr.strField(v, "base64") orelse return error.NotAFile;
            const mime = galdr.strField(v, "content_type") orelse return error.NotAFile;
            if (mime.len == 0 or !validHeaderValue(mime)) return error.NotAFile;
            const D = std.base64.standard.Decoder;
            const bytes = try arena.alloc(u8, try D.calcSizeForSlice(base64));
            try D.decode(bytes, base64);
            p.* = .{ .bytes = bytes, .head = try std.fmt.allocPrint(arena, "Content-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n", .{ name, try quoted(arena, galdr.strField(v, "file_name") orelse return error.NotAFile), mime }) };
        } else p.* = .{ .bytes = try scalar(arena, v), .head = try std.fmt.allocPrint(arena, "Content-Disposition: form-data; name=\"{s}\"\r\n\r\n", .{name}) };
        hash.update(p.head);
        hash.update(p.bytes);
    }
    // A hash of the parts, so that none can hold it.
    const boundary = try std.fmt.allocPrint(arena, "galdr-{x}", .{hash.finalResult()[0..16]});
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        for ([_][]const u8{ "--", boundary, "\r\n", p.head, p.bytes, "\r\n" }) |text| try out.appendSlice(arena, text);
    }
    for ([_][]const u8{ "--", boundary, "--\r\n" }) |text| try out.appendSlice(arena, text);
    return .{ .boundary = boundary, .body = out.items };
}

/// `text` inside the quotes of a part's header, escaped as browsers do.
fn quoted(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '"' => try out.appendSlice(arena, "%22"),
        '\r' => try out.appendSlice(arena, "%0D"),
        '\n' => try out.appendSlice(arena, "%0A"),
        else => try out.append(arena, c),
    };
    return out.items;
}

fn urlEncode(arena: std.mem.Allocator, members: std.json.Value) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    var it = members.object.iterator();
    while (it.next()) |e| {
        if (out.written().len > 0) try out.writer.writeByte('&');
        try percent(&out.writer, e.key_ptr.*);
        try out.writer.writeByte('=');
        try percent(&out.writer, try scalar(arena, e.value_ptr.*));
    }
    return out.written();
}

fn scalar(arena: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer, .float, .number_string, .bool => std.json.Stringify.valueAlloc(arena, v, .{}),
        .null, .array, .object => error.NotAScalar,
    };
}

fn percent(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
}

/// The `Err` a failure is for a service with `answer_failures`.
fn refusal(arena: std.mem.Allocator, status: u16, body: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"Err\":{f}}}", .{std.json.fmt(.{ .status = status, .body = body }, .{})});
}

/// Make one HTTP call and answer what `decide` reads (see the top of the file).
fn callHttp(live: *Live, i: usize, req: host.ExternalRequest) anyerror![]const u8 {
    const s = g_http[i];
    if (s.isGeoip()) {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, req.arena, req.request, .{});
        const cc = live.ranges.country(galdr.strField(v, "ip") orelse return error.MissingAddress);
        return std.fmt.allocPrint(req.arena, "{{\"Ok\":{{\"country\":\"{s}\"}}}}", .{if (cc) |*c| c else ""});
    }
    const call = try prepare(req.arena, s, live.targets[i].url, req.request);
    try live.mutex.lock(req.io);
    defer live.mutex.unlock(req.io);
    const now = Io.Clock.real.now(req.io);
    if (live.certs_at == null or live.certs_at.?.durationTo(now).toSeconds() >= std.time.s_per_hour) {
        live.client.now = null;
        live.certs_at = now;
    }
    const answer = within(req.io, .fromMilliseconds(s.timeout_ms), .{ &live.client, req.arena, s, call, live.targets[i].headers, req.key }) catch |err| {
        if (!s.answers_failures or err == error.Canceled or err == error.OutOfMemory) return err;
        log.warn("service {s} gave no answer: {s}", .{ s.name, @errorName(err) });
        return refusal(req.arena, 0, if (err == error.Timeout) "timeout" else "no answer");
    };
    const status = @backingInt(answer.status);
    if (answer.status.class() == .success) {
        const body = std.mem.trim(u8, answer.body, " \t\r\n");
        if (body.len == 0) return "{\"Ok\":{}}";
        if (std.json.validate(req.arena, body) catch return error.OutOfMemory) {
            var path: []const u8 = "";
            if (s.renames.len > 0) return std.fmt.allocPrint(req.arena, "{{\"Ok\":{s}}}", .{(try rename.rewrite(req.arena, s.renames, null, body, .to_roc, &path)).?});
            return std.fmt.allocPrint(req.arena, "{{\"Ok\":{s}}}", .{body});
        }
        return std.fmt.allocPrint(req.arena, "{{\"Ok\":{f}}}", .{std.json.fmt(readable(answer.body), .{})});
    }
    if (!s.answers_failures and (status == 408 or status == 425 or status == 429 or status >= 500)) {
        log.warn("service {s} answered {d}; the call rolls back and can be retried", .{ s.name, status });
        return error.ServiceUnavailable;
    }
    log.info("service {s} refused a call with {d}", .{ s.name, status });
    return refusal(req.arena, status, readable(answer.body));
}

fn readable(body: []const u8) []const u8 {
    return if (std.unicode.utf8ValidateSlice(body)) body else "(not text)";
}

const Answer = struct { status: std.http.Status, body: []const u8 };

fn exchange(client: *std.http.Client, arena: std.mem.Allocator, s: Http, call: Prepared, own: []const std.http.Header, key: []const u8) anyerror!Answer {
    const headers = try arena.alloc(std.http.Header, own.len + 1);
    @memcpy(headers[0..own.len], own);
    headers[own.len] = .{ .name = s.key_header, .value = key };
    var req = try client.request(s.method, try std.Uri.parse(call.url), .{
        // A redirect is a refusal: following one could send the secrets elsewhere.
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .user_agent = .{ .override = "galdr" },
            .accept_encoding = .omit,
            .authorization = .omit,
            .content_type = if (call.body == null) .omit else .{ .override = call.content_type },
        },
        .extra_headers = headers,
    });
    defer req.deinit();
    if (call.body) |b| {
        req.transfer_encoding = .{ .content_length = b.len };
        var w = try req.sendBodyUnflushed(&.{});
        try w.writer.writeAll(b);
        try w.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    const status = response.head.status;
    if (response.head.content_encoding != .identity) return error.CompressedAnswer;
    var buf: [4096]u8 = undefined;
    const body = response.reader(&buf).allocRemaining(arena, .limited(max_response)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse err,
        else => return err,
    };
    return .{ .status = status, .body = body };
}

/// `exchange(args...)`, or `error.Timeout` (the exchange is canceled).
fn within(io: Io, timeout: Io.Duration, args: std.meta.ArgsTuple(@TypeOf(exchange))) !Answer {
    const U = union(enum) { answer: anyerror!Answer, timeout: Io.Cancelable!void };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    defer sel.cancelDiscard();
    try sel.concurrent(.answer, exchange, args);
    try sel.concurrent(.timeout, Io.sleep, .{ io, timeout, .awake });
    return switch (try sel.await()) {
        .answer => |a| a,
        .timeout => |slept| {
            try slept;
            return error.Timeout;
        },
    };
}

// ---- which country an address is in ----

/// Address ranges and their countries, IPv4 mapped into IPv6 so that one table holds both.
const Ranges = struct {
    list: []const Range = &.{},

    const Range = struct { first: u128, last: u128, country: [2]u8 };

    /// Read `first,last,CC` lines (db-ip.com's "IP to Country Lite" is in this shape). A line
    /// that is no range is skipped, and so are the codes for "unknown", ZZ and XX.
    fn parse(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Ranges {
        var out: std.ArrayList(Range) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var cols = std.mem.splitScalar(u8, line, ',');
            const first = number(column(&cols)) orelse continue;
            const last = number(column(&cols)) orelse continue;
            const cc = column(&cols);
            if (cc.len != 2 or !std.ascii.isAlphabetic(cc[0]) or !std.ascii.isAlphabetic(cc[1])) continue;
            const up: [2]u8 = .{ std.ascii.toUpper(cc[0]), std.ascii.toUpper(cc[1]) };
            if (std.mem.eql(u8, &up, "ZZ") or std.mem.eql(u8, &up, "XX")) continue;
            try out.append(gpa, .{ .first = first, .last = last, .country = up });
        }
        std.mem.sortUnstable(Range, out.items, {}, struct {
            fn before(_: void, a: Range, b: Range) bool {
                return a.first < b.first;
            }
        }.before);
        return .{ .list = out.items };
    }

    fn column(cols: *std.mem.SplitIterator(u8, .scalar)) []const u8 {
        return std.mem.trim(u8, cols.next() orelse "", " \t\r\"");
    }

    fn number(text: []const u8) ?u128 {
        return switch (Io.net.IpAddress.parse(text, 0) catch return null) {
            .ip4 => |a| 0xffff_0000_0000 | @as(u128, std.mem.readInt(u32, &a.bytes, .big)),
            .ip6 => |a| std.mem.readInt(u128, &a.bytes, .big),
        };
    }

    fn country(r: Ranges, ip: []const u8) ?[2]u8 {
        const n = number(ip) orelse return null;
        // The last range that starts at or before the address.
        var lo: usize = 0;
        var hi: usize = r.list.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (r.list[mid].first <= n) lo = mid + 1 else hi = mid;
        }
        if (lo == 0 or n > r.list[lo - 1].last) return null;
        return r.list[lo - 1].country;
    }
};

// ---- dispatch ----

/// `App.externals`: routes each call to its service.
pub const externals: host.Externals = .{ .call = dispatch };

fn dispatch(_: ?*const anyopaque, req: host.ExternalRequest) anyerror![]const u8 {
    for (g_http, 0..) |s, i| if (std.mem.eql(u8, s.name, req.service)) return switch (g_mode) {
        .stand_in => s.planned,
        .off => error.ServicesNotStarted,
        .live => |*live| callHttp(live, i, req) catch |err| {
            log.warn("the call to service {s} failed: {s}", .{ s.name, @errorName(err) });
            return err;
        },
    };
    const s = find(req.service) orelse return error.UnknownService;
    return s.call(req);
}

/// `mail.send`: `{to, subject, body}` -> `{message_id}`. Sends nothing; the id is
/// `msg_` and 16 hex digits of the key's Wyhash, as bifrost's reference fake answers.
fn fakeMailSend(req: host.ExternalRequest) anyerror![]const u8 {
    const hash = std.hash.Wyhash.hash(0, req.key);
    return std.fmt.allocPrint(req.arena, "{{\"message_id\":\"msg_{x:0>16}\"}}", .{hash});
}

/// `payments.transfer`: `{amount_cents, currency, to}` -> `{payment_id}`. Moves nothing;
/// the id is `pay_` and 16 hex digits of the key's Wyhash.
fn fakePaymentsTransfer(req: host.ExternalRequest) anyerror![]const u8 {
    const hash = std.hash.Wyhash.hash(0, req.key);
    return std.fmt.allocPrint(req.arena, "{{\"payment_id\":\"pay_{x:0>16}\"}}", .{hash});
}

test "mail.send answers the same msg_ id for the same key" {
    const a = std.testing.allocator;
    const req: host.ExternalRequest = .{ .io = undefined, .arena = a, .service = "mail.send", .request = "{}", .key = "ext_1" };
    const one = try externals.call(null, req);
    defer a.free(one);
    const two = try externals.call(null, req);
    defer a.free(two);
    try std.testing.expectEqualStrings(one, two);
    try std.testing.expect(std.mem.startsWith(u8, one, "{\"message_id\":\"msg_"));
    try std.testing.expectEqual(@as(usize, "{\"message_id\":\"msg_\"}".len + 16), one.len);
    try std.testing.expectError(error.UnknownService, externals.call(null, .{ .io = undefined, .arena = a, .service = "sms.send", .request = "{}", .key = "k" }));
}

const testing = std.testing;

const test_service: Http = .{ .name = "pay.charge", .method = .POST, .url = "https://pay.example/c/{customer}/charges", .planned = "{\"Ok\":{}}", .headers = &.{.{ .name = "Authorization", .kind = .basic, .value = "USER", .password = "PASS" }}, .key_header = "Idempotency-Key", .timeout_ms = 1000 };

test "prepare: placeholders are escaped, the rest is the body or the query" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = test_service;
    const post = try prepare(a, s, s.url, "{\"customer\":\"a/../b?c\",\"amount\":5,\"meta\":{\"x\":[1]}}");
    try testing.expectEqualStrings("https://pay.example/c/a%2F..%2Fb%3Fc/charges", post.url);
    try testing.expectEqualStrings("{\"amount\":5,\"meta\":{\"x\":[1]}}", post.body.?);
    for ([_][]const u8{ "\"..\"", "\".\"", "\"\"" }) |v|
        try testing.expectError(error.BadUrlField, prepare(a, s, s.url, try std.fmt.allocPrint(a, "{{\"customer\":{s}}}", .{v})));
    try testing.expectError(error.MissingUrlField, prepare(a, s, s.url, "{}"));
    s.renames = &.{.{ .roc = "amount", .json = "Amount-Due" }};
    try testing.expectEqualStrings("{\"Amount-Due\":5}", (try prepare(a, s, s.url, "{\"customer\":\"c\",\"amount\":5}")).body.?);
    s.renames = &.{};
    s.encoding = .form;
    try testing.expectEqualStrings("a=x%26y%3D1&ok=true", (try prepare(a, s, s.url, "{\"customer\":\"c\",\"a\":\"x&y=1\",\"ok\":true}")).body.?);
    try testing.expectError(error.NotAScalar, prepare(a, s, s.url, "{\"customer\":\"c\",\"a\":[1]}"));
    s.method = .GET;
    s.encoding = .json;
    const get = try prepare(a, s, "http://h/x?v=1", "{\"q\":\"a b\"}");
    try testing.expectEqualStrings("http://h/x?v=1&q=a%20b", get.url);
    try testing.expect(get.body == null);
}

test "multipart: files and fields; what is neither is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = test_service;
    s.encoding = .multipart;
    const p = try prepare(a, s, "http://h/", "{\"images\":{\"file_name\":\"a\\\"\\r\\n.jpg\",\"content_type\":\"image/jpeg\",\"base64\":\"/9gK\"},\"organs\":\"auto\"}");
    const boundary = p.content_type["multipart/form-data; boundary=".len..];
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "--{0s}\r\nContent-Disposition: form-data; name=\"images\"; filename=\"a%22%0D%0A.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n\xff\xd8\n\r\n--{0s}\r\nContent-Disposition: form-data; name=\"organs\"\r\n\r\nauto\r\n--{0s}--\r\n", .{boundary}), p.body.?);
    try testing.expectError(error.NotAFile, prepare(a, s, "http://h/", "{\"x\":{\"base64\":\"\"}}"));
    try testing.expectError(error.NotAFile, prepare(a, s, "http://h/", "{\"x\":{\"file_name\":\"a\",\"content_type\":\"a\\r\\nb\",\"base64\":\"\"}}"));
    try testing.expectError(error.NotAScalar, prepare(a, s, "http://h/", "{\"x\":[1]}"));
}

test "geoip: IPv4, IPv6, quotes, lines that are no ranges; a file that is missing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try Ranges.parse(a, "2.0.0.0,2.0.0.255,AU\n\"1.0.0.0\",\"1.0.255.255\",\"fi\"\r\nno range\n2001:db8::,2001:db8::ffff,BR\n3.0.0.0,3.0.0.9,ZZ\n");
    try testing.expectEqual(@as(usize, 3), r.list.len);
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "2.0.0.7", "AU" }, .{ "1.0.10.1", "FI" }, .{ "2001:db8::42", "BR" }, .{ "::ffff:2.0.0.7", "AU" },
        .{ "2.0.1.0", "" },   .{ "0.0.0.1", "" },    .{ "3.0.0.1", "" },        .{ "", "" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], if (r.country(c[0])) |*cc| cc else "");

    install(&.{.{ .name = "geoip.country", .method = .GET, .url = geoip_url, .planned = "{\"Ok\":{\"country\":\"\"}}", .headers = &.{}, .key_header = "k", .timeout_ms = 1 }});
    defer install(&.{});
    defer stop();
    const env = struct {
        fn none(_: [*:0]const u8) ?[]const u8 {
            return null;
        }
        fn missing(_: [*:0]const u8) ?[]const u8 {
            return "/no/such/file.csv";
        }
    };
    try testing.expectEqual(@as(usize, 1), (try goLive(testing.io, testing.allocator, a, env.missing)).len);
    try testing.expectEqual(@as(usize, 0), (try goLive(testing.io, testing.allocator, a, env.none)).len);
    const req: host.ExternalRequest = .{ .io = testing.io, .arena = a, .service = "geoip.country", .request = "{\"ip\":\"2.0.0.7\"}", .key = "k" };
    try testing.expectEqualStrings("{\"Ok\":{\"country\":\"\"}}", try dispatch(null, req));
    g_mode.live.ranges = r;
    try testing.expectEqualStrings("{\"Ok\":{\"country\":\"AU\"}}", try dispatch(null, req));
}

test "a secret in the query is escaped, and its value never named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = test_service;
    s.url = "http://h/x?v=1";
    s.headers = &.{ .{ .name = "api-key", .kind = .query, .value = "USER", .password = "" }, .{ .name = "X-Pass", .kind = .env, .value = "PASS", .password = "" } };
    install(&.{s});
    defer install(&.{});
    defer stop();
    const env = struct {
        fn all(name: [*:0]const u8) ?[]const u8 {
            const n = std.mem.span(name);
            return if (std.mem.eql(u8, n, "USER")) "a&{b}" else if (std.mem.eql(u8, n, "PASS")) "p" else null;
        }
    };
    try testing.expectEqual(@as(usize, 0), (try goLive(testing.io, testing.allocator, a, env.all)).len);
    const t = g_mode.live.targets[0];
    try testing.expectEqualStrings("http://h/x?v=1&api-key=a%26%7Bb%7D", t.url);
    try testing.expectEqual(@as(usize, 1), t.headers.len);
    try testing.expectEqualStrings("http://h/x?v=1&api-key=a%26%7Bb%7D", (try prepare(a, s, t.url, "{}")).url);
}

test "goLive names what is missing and keeps calls off" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    install(&.{test_service});
    defer install(&.{});
    defer stop();
    const env = struct {
        fn none(_: [*:0]const u8) ?[]const u8 {
            return null;
        }
        fn split(name: [*:0]const u8) ?[]const u8 {
            return if (std.mem.eql(u8, std.mem.span(name), "USER")) "user\n" else if (std.mem.eql(u8, std.mem.span(name), "PASS")) "a\nb" else null;
        }
        fn good(name: [*:0]const u8) ?[]const u8 {
            const n = std.mem.span(name);
            return if (std.mem.eql(u8, n, "USER")) "user\n" else if (std.mem.eql(u8, n, "PASS")) "pass" else if (std.mem.eql(u8, n, "GALDR_SERVICE_PAY_CHARGE_URL")) "http://localhost/x" else null;
        }
    };
    const missing = try goLive(testing.io, testing.allocator, a, env.none);
    try testing.expectEqual(@as(usize, 2), missing.len);
    try testing.expectEqualStrings("USER is not set: service pay.charge needs it", missing[0]);
    const broken = try goLive(testing.io, testing.allocator, a, env.split);
    try testing.expectEqual(@as(usize, 1), broken.len);
    try testing.expect(std.mem.indexOf(u8, broken[0], "a\nb") == null);
    const req: host.ExternalRequest = .{ .io = testing.io, .arena = a, .service = "pay.charge", .request = "{}", .key = "k" };
    try testing.expectError(error.ServicesNotStarted, dispatch(null, req));
    try testing.expectEqual(@as(usize, 0), (try goLive(testing.io, testing.allocator, a, env.good)).len);
    try testing.expectEqualStrings("Basic dXNlcjpwYXNz", g_mode.live.targets[0].headers[0].value);
    try testing.expectEqualStrings("http://localhost/x", g_mode.live.targets[0].url);
    stop();
    standIn();
    try testing.expectEqualStrings("{\"Ok\":{}}", try dispatch(null, req));
}

test "bad service declarations are contract problems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "mail.send", "https://m.example/a/{id}?v={v}", "", true },
        .{ "Mail.send", "https://m.example/", "", false },
        .{ "mail", "https://m.example/", "", false },
        .{ "mail.send", "https://{host}/", "", false },
        .{ "mail.send", "https://user:pw@m.example/", "", false },
        .{ "mail.send", "ftp://m.example/", "", false },
        .{ "mail.send", "https://m.example/{id", "", false },
        .{ "mail.send", "https://m.example/", "{\"name\":\"X-A\",\"kind\":\"text\",\"value\":\"a\\r\\nb\",\"password\":\"\"}", false },
        .{ "mail.send", "https://m.example/", "{\"name\":\"Content-Length\",\"kind\":\"text\",\"value\":\"1\",\"password\":\"\"}", false },
    };
    for (cases) |c| {
        const json = try std.fmt.allocPrint(a, "[{{\"name\":\"{s}\",\"method\":\"POST\",\"url\":\"{s}\",\"planned\":{{}},\"headers\":[{s}],\"encoding\":\"json\",\"answers_failures\":false,\"key_header\":\"Idempotency-Key\",\"timeout_ms\":1000}}]", .{ c[0], c[1], c[2] });
        var problems: std.ArrayList([]const u8) = .empty;
        _ = try parse(a, "t.op", try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}), &problems);
        try testing.expectEqual(c[3], problems.items.len == 0);
    }
}
