//! `http_fetch.fetch` against a real loopback socket.
const std = @import("std");
const builtin = @import("builtin");
const http_fetch = @import("http_fetch.zig");

const testing = std.testing;
const io = testing.io;

/// What a server says, once, and what comes of it.
const Case = struct {
    says: []const u8,
    status: ?std.http.Status = null,
    body: []const u8 = "",
};

const cases = [_]Case{
    .{ .says = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok", .status = .ok, .body = "ok" },
    .{ .says = "HTTP/1.1 404 Not Found\r\ncontent-length: 4\r\n\r\ngone", .status = .not_found, .body = "gone" },
    // A body that stops for a reason only its reader knows: `std.http.Client.fetch`
    // ends the program with it.
    .{ .says = "HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\ncontent-length: 10\r\n\r\nnot a gzip" },
    .{ .says = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\nno number\r\n" },
};

fn serve(listener: *std.Io.net.Server, says: []const u8) void {
    answer(listener, says) catch {};
}

fn answer(listener: *std.Io.net.Server, says: []const u8) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in_buffer: [4 * 1024]u8 = undefined;
    var out_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);
    while (!std.mem.eql(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
    try writer.interface.writeAll(says);
    try writer.interface.flush();
}

test "a request answers with its status and body, or with an error, whatever the server says" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}\n", .{case.says});
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        const server = try std.Thread.spawn(.{}, serve, .{ &listener, case.says });
        defer {
            // Had no request come as far as this server, it would still wait.
            if (listener.socket.address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
            server.join();
        }
        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
        var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(testing.allocator);
        defer body.deinit();
        const result = http_fetch.fetch(&client, .{ .location = .{ .url = url }, .keep_alive = false, .response_writer = &body.writer });
        if (case.status) |status| {
            try testing.expectEqual(status, (try result).status);
            try testing.expectEqualStrings(case.body, body.written());
        } else if (result) |_| return error.NoError else |_| {}
    }
}
