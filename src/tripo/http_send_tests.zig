//! `HttpFetcher.send` against a real loopback socket: what a Tripo call puts
//! on the wire (docs/ASSETS.md → "Tripo"). The fake-server tests
//! (`tripo_ops_tests.zig`) stand in for the fetcher itself; these check the
//! real `std.http.Client` path the fake replaces — the method, ONE
//! `authorization` header carrying the bearer, the content type, the body —
//! and that an error status still hands back its body (Tripo explains a
//! refusal in it), never only "failed".
const std = @import("std");
const builtin = @import("builtin");
const update = @import("../package/update.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

/// One request as the server saw it.
const Recorded = struct {
    method: [8]u8 = undefined,
    method_len: usize = 0,
    authorizations: usize = 0,
    authorization: [96]u8 = undefined,
    authorization_len: usize = 0,
    content_type: [96]u8 = undefined,
    content_type_len: usize = 0,
    body: [256]u8 = undefined,
    body_len: usize = 0,
    failed: ?anyerror = null,
    /// What the server answers.
    reply: []const u8,
};

fn copyInto(buffer: []u8, text: []const u8) usize {
    const length = @min(text.len, buffer.len);
    @memcpy(buffer[0..length], text[0..length]);
    return length;
}

fn serveOnce(listener: *std.Io.net.Server, recorded: *Recorded) void {
    serve(listener, recorded) catch |err| {
        recorded.failed = err;
    };
}

fn serve(listener: *std.Io.net.Server, recorded: *Recorded) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in_buffer: [16 * 1024]u8 = undefined;
    var out_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);
    const first = try reader.interface.takeDelimiterInclusive('\n');
    const space = std.mem.indexOfScalar(u8, first, ' ') orelse return error.BadRequestLine;
    recorded.method_len = copyInto(&recorded.method, first[0..space]);
    var content_length: usize = 0;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \r\n");
        if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            recorded.authorizations += 1;
            recorded.authorization_len = copyInto(&recorded.authorization, value);
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            recorded.content_type_len = copyInto(&recorded.content_type, value);
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = try std.fmt.parseInt(usize, value, 10);
        }
    }
    if (content_length > 0) {
        const body = try reader.interface.take(content_length);
        recorded.body_len = copyInto(&recorded.body, body);
    }
    try writer.interface.writeAll(recorded.reply);
    try writer.interface.flush();
}

const Served = struct {
    listener: std.Io.net.Server,
    url_buffer: [64]u8 = undefined,

    fn url(self: *Served, path: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.url_buffer, "http://127.0.0.1:{d}{s}", .{ self.listener.socket.address.getPort(), path });
    }
};

fn listen() !Served {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    return .{ .listener = try address.listen(io, .{}) };
}

test "tripo send POSTs its body with one bearer authorization and its content type" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    var served = try listen();
    defer served.listener.deinit(io);
    const answer = "{\"code\":0,\"data\":{\"a\":1}}\r\n";
    var recorded: Recorded = .{ .reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{answer.len}) ++ answer };
    const server = try std.Thread.spawn(.{}, serveOnce, .{ &served.listener, &recorded });

    const url = try served.url("/v3/generation/image-to-model");
    var fetcher: update.HttpFetcher = .{ .allocator = allocator, .io = io, .budget_ms = 0 };
    var body_buffer: [64]u8 = undefined;
    var body: std.Io.Writer = .fixed(&body_buffer);
    const sent = fetcher.fetcher().send(.{
        .method = .POST,
        .url = url,
        .bearer = "tsk_test_key",
        .content_type = "application/json",
        .body = "{\"input\":\"file_1\"}",
    }, &body);
    server.join();

    try std.testing.expectEqual(@as(?anyerror, null), recorded.failed);
    try std.testing.expectEqual(@as(u16, 200), try sent);
    try std.testing.expectEqualStrings("POST", recorded.method[0..recorded.method_len]);
    try std.testing.expectEqual(@as(usize, 1), recorded.authorizations);
    try std.testing.expectEqualStrings("Bearer tsk_test_key", recorded.authorization[0..recorded.authorization_len]);
    try std.testing.expectEqualStrings("application/json", recorded.content_type[0..recorded.content_type_len]);
    try std.testing.expectEqualStrings("{\"input\":\"file_1\"}", recorded.body[0..recorded.body_len]);
    try std.testing.expectEqualStrings(answer, body.buffered());
}

test "tripo send hands back an error status with its body: Tripo says why in it" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    var served = try listen();
    defer served.listener.deinit(io);
    const refusal = "{\"code\":1002,\"message\":\"bad key\"}";
    var recorded: Recorded = .{ .reply = std.fmt.comptimePrint("HTTP/1.1 401 Unauthorized\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{refusal.len}) ++ refusal };
    const server = try std.Thread.spawn(.{}, serveOnce, .{ &served.listener, &recorded });

    const url = try served.url("/v3/account/balance");
    var fetcher: update.HttpFetcher = .{ .allocator = allocator, .io = io, .budget_ms = 0 };
    var body_buffer: [64]u8 = undefined;
    var body: std.Io.Writer = .fixed(&body_buffer);
    const sent = fetcher.fetcher().send(.{ .url = url, .bearer = "tsk_wrong" }, &body);
    server.join();

    try std.testing.expectEqual(@as(?anyerror, null), recorded.failed);
    try std.testing.expectEqual(@as(u16, 401), try sent);
    try std.testing.expectEqualStrings("GET", recorded.method[0..recorded.method_len]);
    try std.testing.expectEqualStrings(refusal, body.buffered());
}

test "tripo send from a fetcher made without it refuses one rather than sending a GET instead" {
    const Plain = struct {
        fn fetch(_: *anyopaque, _: []const u8, _: *std.Io.Writer) update.FetchError!void {}
    };
    var context: u8 = 0;
    const fetcher: update.Fetcher = .{ .context = &context, .vtable = &.{ .fetch = Plain.fetch } };
    var body_buffer: [8]u8 = undefined;
    var body: std.Io.Writer = .fixed(&body_buffer);
    try std.testing.expectError(update.FetchError.FetchFailed, fetcher.send(.{ .method = .POST, .url = "https://example.org/" }, &body));
}
