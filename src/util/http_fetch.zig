//! **One HTTP request and its answer**, for whoever would call
//! `std.http.Client.fetch`: that ends the program when a body stops in the
//! middle, given up here or cut off by the line. It asks for the reason, and
//! only a chunked body has one.
const std = @import("std");

const http = std.http;

/// What `std.http.Client.fetch` does with these `options`, and an error where
/// that would end the program. The buffers in `options` are not used.
pub fn fetch(client: *http.Client, options: http.Client.FetchOptions) !http.Client.FetchResult {
    const uri = switch (options.location) {
        .url => |url| try std.Uri.parse(url),
        .uri => |uri| uri,
    };
    const method: http.Method = options.method orelse if (options.payload != null) .POST else .GET;
    var request = try client.request(method, uri, .{
        .redirect_behavior = options.redirect_behavior orelse if (options.payload == null) .init(3) else .unhandled,
        .headers = options.headers,
        .extra_headers = options.extra_headers,
        .privileged_headers = options.privileged_headers,
        .keep_alive = options.keep_alive,
    });
    defer request.deinit();
    if (options.payload) |payload| {
        request.transfer_encoding = .{ .content_length = payload.len };
        var body = try request.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try request.connection.?.flush();
    } else try request.sendBodiless();

    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try request.receiveHead(&redirect_buffer);
    const window = try client.allocator.alloc(u8, switch (response.head.content_encoding) {
        .identity => 0,
        .zstd => std.compress.zstd.default_window_len,
        .deflate, .gzip => std.compress.flate.max_window_len,
        .compress => return error.UnsupportedCompressionMethod,
    });
    defer client.allocator.free(window);
    var transfer_buffer: [64]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const body = response.readerDecompressing(&transfer_buffer, &decompress, window);
    var nowhere_buffer: [64]u8 = undefined;
    var nowhere: std.Io.Writer.Discarding = .init(&nowhere_buffer);
    _ = body.streamRemaining(options.response_writer orelse &nowhere.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        error.WriteFailed => return error.WriteFailed,
    };
    return .{ .status = response.head.status };
}

test {
    _ = @import("http_fetch_tests.zig");
}
