//! `HttpFetcher` against a real socket: what the updater (and every runtime
//! download) actually puts on the wire.
//!
//! `update_tests.zig` never opens a socket — it hands the updater bytes through
//! a fake `Fetcher`. These tests serve the real `std.http.Client` path from a
//! loopback listener instead, and read the request head it sent byte for byte.
//!
//! Found by the Phase 14 live gate (2026-09-27): a 1.0.0 game fetched its 1.0.1
//! manifest from GitHub Releases and then got **HTTP 400 "Invalid Header"** for
//! the artefact. `std.http.Client` sends its own `user-agent`, and the fetcher
//! passed ours as an *extra* header — two `user-agent` fields, which RFC 9110
//! does not allow for a singleton field. The small manifest's backend tolerated
//! it; the release-asset host serving the 36 MB executable refused it, so no
//! game published with a GitHub update URL could ever update.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

/// One request, recorded: how many `user-agent` fields its head carried and
/// the last one's value.
const Recorded = struct {
    user_agents: usize = 0,
    user_agent: [64]u8 = undefined,
    user_agent_len: usize = 0,
    failed: ?anyerror = null,

    fn value(self: *const Recorded) []const u8 {
        return self.user_agent[0..self.user_agent_len];
    }
};

/// Accept one connection, read its head line by line, answer `200 ok`.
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
    const field = "user-agent:";
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (line.len >= field.len and std.ascii.eqlIgnoreCase(line[0..field.len], field)) {
            recorded.user_agents += 1;
            const text = std.mem.trim(u8, line[field.len..], " \r\n");
            const length = @min(text.len, recorded.user_agent.len);
            @memcpy(recorded.user_agent[0..length], text[0..length]);
            recorded.user_agent_len = length;
        }
    }
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok");
    try writer.interface.flush();
}

/// A server that takes one connection and says nothing on it, for ten
/// seconds at most.
const Silent = struct {
    listener: std.Io.net.Server,
    /// Told to stop once the connection is there.
    stops: ?*update.Watch,
    let_go: std.atomic.Value(bool) = .init(false),
    /// It ended by itself: the client was still waiting.
    gave_up: std.atomic.Value(bool) = .init(false),

    fn serve(self: *Silent) void {
        const stream = self.listener.accept(io) catch return;
        defer stream.close(io);
        for (0..1000) |looks| {
            if (self.let_go.load(.acquire)) return;
            if (looks == 5) if (self.stops) |watch| watch.cancel();
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return;
        }
        self.gave_up.store(true, .release);
    }
};

test "a request is left at the limit it was given, and at once when it is told to stop" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    for ([_]bool{ false, true }) |told| {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var watch: update.Watch = .{};
        var silent: Silent = .{ .listener = try address.listen(io, .{}), .stops = if (told) &watch else null };
        defer silent.listener.deinit(io);
        const server = try std.Thread.spawn(.{}, Silent.serve, .{&silent});

        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/list.json", .{silent.listener.socket.address.getPort()});
        var http: update.HttpFetcher = .{ .allocator = allocator, .io = io, .budget_ms = 30 * 60 * 1000 };
        var body_buffer: [16]u8 = undefined;
        var body: std.Io.Writer = .fixed(&body_buffer);
        const fetched = http.fetcher().fetchWithin(url, &body, .{ .budget_ms = if (told) null else 100, .watch = &watch });
        silent.let_go.store(true, .release);
        server.join();
        try std.testing.expectError(if (told) error.FetchFailed else error.Timeout, fetched);
        try std.testing.expect(!silent.gave_up.load(.acquire));
    }
}

test "the updater's request carries exactly one user-agent, its own" {
    if (builtin.os.tag == .wasi) return error.SkipZigTest;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var recorded: Recorded = .{};
    const server = try std.Thread.spawn(.{}, serveOnce, .{ &listener, &recorded });

    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/latest.json", .{listener.socket.address.getPort()});
    var fetcher: update.HttpFetcher = .{ .allocator = allocator, .io = io, .budget_ms = 0 };
    var body_buffer: [16]u8 = undefined;
    var body: std.Io.Writer = .fixed(&body_buffer);
    const fetched = fetcher.fetcher().fetch(url, &body);
    server.join();

    try std.testing.expectEqual(@as(?anyerror, null), recorded.failed);
    try fetched;
    try std.testing.expectEqualStrings("ok", body.buffered());
    // Two would be std's default plus ours: what GitHub's release-asset host
    // answers with 400.
    try std.testing.expectEqual(@as(usize, 1), recorded.user_agents);
    try std.testing.expectEqualStrings("zigame-updater/1", recorded.value());
}
