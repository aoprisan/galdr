//! The outside services an app's ops may call (`Effect.external`), outside Roc.
//!
//! Each service has a `planned` response, which a plan answers without calling
//! anything, and a `call`, which `Tx.external` makes in a live call. The only service
//! so far is a fake `mail.send` for the reference app: it sends nothing and answers a
//! message id derived from the call's retry-stable key, so a retry answers the same id.
const std = @import("std");
const host = @import("bifrost_host");

pub const Service = struct {
    name: []const u8,
    /// The response a plan gets: the shape of a real one, with placeholder values.
    planned: []const u8,
    call: *const fn (req: host.ExternalRequest) anyerror![]const u8,
};

pub const services = [_]Service{
    .{ .name = "mail.send", .planned = "{\"message_id\":\"msg_planned\"}", .call = fakeMailSend },
};

pub fn find(name: []const u8) ?*const Service {
    for (&services) |*s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// `App.externals`: routes each call to its service.
pub const externals: host.Externals = .{ .call = dispatch };

fn dispatch(_: ?*const anyopaque, req: host.ExternalRequest) anyerror![]const u8 {
    const s = find(req.service) orelse return error.UnknownService;
    return s.call(req);
}

/// `mail.send`: `{to, subject, body}` -> `{message_id}`. Sends nothing; the id is
/// `msg_` and 16 hex digits of the key's Wyhash, as bifrost's reference fake answers.
fn fakeMailSend(req: host.ExternalRequest) anyerror![]const u8 {
    const hash = std.hash.Wyhash.hash(0, req.key);
    return std.fmt.allocPrint(req.arena, "{{\"message_id\":\"msg_{x:0>16}\"}}", .{hash});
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
