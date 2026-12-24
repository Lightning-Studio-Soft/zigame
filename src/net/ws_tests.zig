//! The native WebSocket transport (`ws.zig`) against a client written by hand
//! from the RFC — what a browser does on the wire: its masked frames and a
//! fragmented message arrive as datagrams, a ping is answered, and a peer
//! that breaks the protocol (an oversized or malformed frame, a request that
//! is not an upgrade) is dropped while the host goes on with everyone else. A
//! joiner that never reads cannot stall the host's sends, and the host still
//! closes while it hangs on.
const std = @import("std");
const builtin = @import("builtin");
const transport = @import("transport.zig");
const ws = @import("ws.zig");
const ws_frame = @import("ws_frame.zig");
const handshake = @import("ws_handshake.zig");
const bench = @import("../harness/bench.zig");
const Patience = @import("../harness/patience.zig").Patience;

const IpAddress = std.Io.net.IpAddress;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// A WebSocket client written by hand, over a plain stream. A read waits for
/// the host with no deadline: the host's threads take what a busy machine
/// gives them, and a broken host that never answers is a hang CI's hang stop
/// names (each minute of it says what it waits for).
const RawClient = struct {
    threaded: std.Io.Threaded,
    io: std.Io,
    stream: std.Io.net.Stream,
    decoder: ws_frame.Decoder,
    /// The host's answer head, copied out of the decoder's buffer.
    head: [handshake.max_head]u8 = undefined,

    fn open(at: IpAddress) !*RawClient {
        const self = try allocator.create(RawClient);
        errdefer allocator.destroy(self);
        self.* = .{ .threaded = .init(std.heap.page_allocator, .{}), .io = undefined, .stream = undefined, .decoder = .init(.client) };
        errdefer self.threaded.deinit();
        self.io = self.threaded.io();
        self.stream = try at.connect(self.io, .{ .mode = .stream });
        return self;
    }

    fn close(self: *RawClient) void {
        self.stream.close(self.io);
        self.threaded.deinit();
        allocator.destroy(self);
    }

    fn write(self: *RawClient, bytes: []const u8) !void {
        var writer = self.stream.writer(self.io, &.{});
        try writer.interface.writeAll(bytes);
    }

    const Race = union(enum) { read: anyerror!usize, report: void };

    fn readTask(self: *RawClient, buffer: []u8) anyerror!usize {
        var parts = [_][]u8{buffer};
        return self.stream.read(self.io, &parts);
    }

    fn reportTask(io: std.Io) void {
        std.Io.sleep(io, .fromMilliseconds(Patience.report_ms), .awake) catch {};
    }

    /// One read, however long the host takes; 0 is the host closing. The
    /// read is never cancelled to say it still waits: a timer beside it,
    /// started again each time it fires, prints the line.
    fn read(self: *RawClient, buffer: []u8, what: []const u8) !usize {
        var results: [2]Race = undefined;
        var select: std.Io.Select(Race) = .init(self.io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.read, readTask, .{ self, buffer });
        var patience: Patience = .start(self.io, what);
        while (true) {
            try select.concurrent(.report, reportTask, .{self.io});
            switch (try select.await()) {
                .read => |result| return result,
                .report => _ = patience.due(),
            }
        }
    }

    /// The upgrade, as a browser asks for it; leftover bytes go to the decoder.
    fn upgrade(self: *RawClient) !void {
        const key = "AQIDBAUGBwgJCgsMDQ4PEA==";
        var request: [512]u8 = undefined;
        try self.write(try handshake.writeRequest(&request, "127.0.0.1", "/", key));
        const head = try self.readHead();
        try handshake.checkResponse(head, key);
    }

    /// The host's answer head (the rest stays in the decoder).
    fn readHead(self: *RawClient) ![]const u8 {
        var got: usize = 0;
        const room = self.decoder.writable();
        while (true) {
            const count = try self.read(room[got..], "the host's answer to the upgrade");
            if (count == 0) return error.Closed;
            got += count;
            if (try handshake.headEnd(room[0..got])) |end| {
                // The head is copied out before the decoder takes the rest.
                @memcpy(self.head[0..end], room[0..end]);
                std.mem.copyForwards(u8, room[0 .. got - end], room[end..got]);
                self.decoder.commit(got - end);
                return self.head[0..end];
            }
        }
    }

    /// The next event from the host, or `error.Closed`.
    fn nextEvent(self: *RawClient) !ws_frame.Event {
        while (true) {
            if (try self.decoder.next()) |event| return event;
            const count = try self.read(self.decoder.writable(), "a frame from the host");
            if (count == 0) return error.Closed;
            self.decoder.commit(count);
        }
    }

    /// Read until the host closes the connection: its close frame's code.
    fn closedWith(self: *RawClient) !?u16 {
        var code: ?u16 = null;
        while (true) {
            const event = self.nextEvent() catch |err| switch (err) {
                error.Closed, error.ConnectionResetByPeer => return code,
                else => return err,
            };
            if (event == .close) code = event.close;
        }
    }
};

/// Poll `endpoint` until a datagram arrives. No deadline: the transport's
/// threads take what a busy machine gives them (CI's hang stop names a wait
/// that never ends).
fn waitFor(endpoint: transport.Transport, buffer: []u8) transport.Datagram {
    var patience: Patience = .start(std.testing.io, "a datagram on the transport");
    while (true) {
        if (endpoint.receive(buffer)) |datagram| return datagram;
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
}

/// Wait until `host` has dropped `count` peers for breaking the protocol.
fn waitDropped(host: *ws.Ws, count: u64) void {
    var patience: Patience = .start(std.testing.io, "the host to drop a peer");
    while (host.peersDropped() < count) {
        if (patience.due()) std.debug.print("  {d} of {d} dropped\n", .{ host.peersDropped(), count });
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
}

fn listenOrSkip() !*ws.Ws {
    if (!ws.available) return error.SkipZigTest;
    return ws.Ws.listen(allocator, .{ .ip4 = .loopback(0) }) catch |err| switch (err) {
        error.BindFailed => return error.SkipZigTest,
        else => return err,
    };
}

test "a hand-written client's masked frames and a fragmented message arrive as datagrams, and its ping is answered" {
    const host = try listenOrSkip();
    defer host.destroy();
    const client = try RawClient.open(host.localAddress());
    defer client.close();
    try client.upgrade();

    var out: [256]u8 = undefined;
    const mask = [4]u8{ 0x11, 0x22, 0x33, 0x44 };
    try client.write(try ws_frame.encode(&out, .binary, "one datagram", mask));
    try client.write(try ws_frame.encodeFragment(&out, .binary, false, "in ", mask));
    try client.write(try ws_frame.encode(&out, .ping, "still there?", mask));
    try client.write(try ws_frame.encodeFragment(&out, .continuation, true, "two parts", mask));

    var buffer: [transport.max_datagram]u8 = undefined;
    const first = waitFor(host.transport(), &buffer);
    try expectEqualStrings("one datagram", first.bytes);
    const second = waitFor(host.transport(), &buffer);
    try expectEqualStrings("in two parts", second.bytes);
    try expect(second.from.eql(first.from));

    const pong = try client.nextEvent();
    try expectEqualStrings("still there?", pong.pong);
    // The host's frames are not masked, and come whole.
    try host.transport().send(first.from, "from the host");
    const reply = try client.nextEvent();
    try expectEqualStrings("from the host", reply.message);
}

test "adversarial: an oversized frame drops that peer with 1009, and the host goes on with the others" {
    const host = try listenOrSkip();
    defer host.destroy();
    const good = try RawClient.open(host.localAddress());
    defer good.close();
    try good.upgrade();
    const bad = try RawClient.open(host.localAddress());
    defer bad.close();
    try bad.upgrade();

    // 5000 bytes announced, none sent: refused from the header alone.
    try bad.write(&.{ 0x82, 0xfe, 0x13, 0x88, 1, 2, 3, 4 });
    try expectEqual(@as(?u16, ws_frame.close_too_big), try bad.closedWith());
    waitDropped(host, 1);

    var out: [64]u8 = undefined;
    try good.write(try ws_frame.encode(&out, .binary, "still here", .{ 9, 9, 9, 9 }));
    var buffer: [transport.max_datagram]u8 = undefined;
    const got = waitFor(host.transport(), &buffer);
    try expectEqualStrings("still here", got.bytes);
}

test "adversarial: an unmasked frame, a text message and a request that is not an upgrade are each refused" {
    const host = try listenOrSkip();
    defer host.destroy();

    const unmasked = try RawClient.open(host.localAddress());
    defer unmasked.close();
    try unmasked.upgrade();
    try unmasked.write(&.{ 0x82, 0x01, 'x' });
    try expectEqual(@as(?u16, ws_frame.close_protocol_error), try unmasked.closedWith());

    const text = try RawClient.open(host.localAddress());
    defer text.close();
    try text.upgrade();
    var out: [64]u8 = undefined;
    try text.write(try ws_frame.encode(&out, .text, "{\"hello\":1}", .{ 1, 2, 3, 4 }));
    try expectEqual(@as(?u16, ws_frame.close_unsupported), try text.closedWith());

    const http = try RawClient.open(host.localAddress());
    defer http.close();
    try http.write("GET /index.html HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    const head = try http.readHead();
    try expect(std.mem.startsWith(u8, head, "HTTP/1.1 400 "));
    waitDropped(host, 3);

    // The host still upgrades the next one.
    const next = try RawClient.open(host.localAddress());
    defer next.close();
    try next.upgrade();
}

test "a slow reader: a joiner that never reads cannot stall the host's sends, and the host closes all the same" {
    const host = try listenOrSkip();
    var host_open = true;
    defer if (host_open) host.destroy();
    const stalled = try RawClient.open(host.localAddress());
    defer stalled.close();
    try stalled.upgrade();
    const reader = try RawClient.open(host.localAddress());
    defer reader.close();
    try reader.upgrade();

    var out: [64]u8 = undefined;
    try stalled.write(try ws_frame.encode(&out, .binary, "stalled", .{ 1, 1, 1, 1 }));
    try reader.write(try ws_frame.encode(&out, .binary, "reader", .{ 2, 2, 2, 2 }));
    var buffer: [transport.max_datagram]u8 = undefined;
    var stalled_at: ?transport.Address = null;
    var reader_at: ?transport.Address = null;
    for (0..2) |_| {
        const got = waitFor(host.transport(), &buffer);
        if (std.mem.eql(u8, got.bytes, "stalled")) stalled_at = got.from else reader_at = got.from;
    }

    // Twenty megabytes at a peer that reads nothing: far past any socket
    // buffer, so a blocking send would hang here.
    const datagram: [transport.max_datagram]u8 = @splat(0x77);
    const started = std.Io.Clock.awake.now(std.testing.io);
    for (0..16_000) |_| try host.transport().send(stalled_at.?, &datagram);
    const took_ms = started.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds();
    std.debug.print("ws: 16000 sends at a peer that reads nothing took {d} ms\n", .{took_ms});
    // A send that waited for the stalled peer would hang here, which no clock
    // needs to see; this bound is for one that waits a little each time, far
    // past what any machine takes to queue them (tens of milliseconds). Held
    // only on a clock `bench.clockVerdict` trusts: a busy runner can stall
    // the test that long on its own.
    if (bench.clockVerdict().trusted) try expect(took_ms < 20_000);
    try expect(host.sendsDropped() > 0);

    // Everyone else is still served.
    try host.transport().send(reader_at.?, "for the reader");
    const event = try reader.nextEvent();
    try expectEqualStrings("for the reader", event.message);

    // The host closes while the stalled peer still holds its connection open,
    // its writer blocked on a full socket: closing cancels it.
    host_open = false;
    host.destroy();
}

/// A transport's own `Io`, but once `deaf` is set, a cancel tells nobody: it waits
/// for the tasks to end by themselves. On arm64 a cancel can pass by a task
/// that has only just begun; here each one does. On Windows only the
/// transport's own: a cancel is all that ends a read there.
const DeafCancel = struct {
    vtable: std.Io.VTable,

    var real: *const std.Io.VTable = undefined;
    var connections: *std.Io.Group = undefined;
    var deaf: std.atomic.Value(bool) = .init(false);

    /// Before any peer is there: the listener takes it up with the first.
    fn put(self: *DeafCancel, into: *ws.Ws) void {
        real = into.io.vtable;
        connections = &into.tasks;
        self.vtable = real.*;
        self.vtable.groupCancel = groupCancel;
        into.io.vtable = &self.vtable;
    }

    fn groupCancel(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) void {
        const reaches = builtin.os.tag == .windows and group != connections;
        if (reaches or !deaf.load(.acquire)) return real.groupCancel(userdata, group, token);
        real.groupAwait(userdata, group, token) catch {};
    }
};

test "a host closes while one client says nothing and another never hangs up, though no cancel reaches either" {
    const host = try listenOrSkip();
    var deaf: DeafCancel = undefined;
    deaf.put(host);
    defer DeafCancel.deaf.store(false, .release);
    var host_open = true;
    defer if (host_open) host.destroy();

    const playing = try RawClient.open(host.localAddress());
    defer playing.close();
    try playing.upgrade();
    // It has the host's answer a moment before the host has it among its joiners.
    var out: [64]u8 = undefined;
    try playing.write(try ws_frame.encode(&out, .binary, "in", [4]u8{ 1, 2, 3, 4 }));
    var buffer: [transport.max_datagram]u8 = undefined;
    _ = waitFor(host.transport(), &buffer);
    const silent = try RawClient.open(host.localAddress());
    defer silent.close();
    var patience: Patience = .start(std.testing.io, "the host to take the client that says nothing");
    while (host.active.load(.acquire) < 2) {
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }

    DeafCancel.deaf.store(true, .release);
    host_open = false;
    host.destroy();
    // The one that played was told so, and neither is left hanging.
    try expectEqual(@as(?u16, ws_frame.close_going_away), try playing.closedWith());
    try expectEqual(@as(?u16, null), try silent.closedWith());
}

test "a host that takes no more joiners closes its door, so closing it never waits there behind the others" {
    const host = try listenOrSkip();
    defer host.destroy();
    host.stopping.store(true, .release);
    // It ends with the next one that comes, whoever that is, or has not begun
    // yet and ends at once, and then a Mac resets who stands at the door.
    if (host.own.connect(std.testing.io, .{ .mode = .stream })) |last| last.close(std.testing.io) else |err| switch (err) {
        error.ConnectionRefused, error.ConnectionResetByPeer => {},
        else => return err,
    }
    host.thread.?.join();
    host.thread = null;
    try std.testing.expectError(error.ConnectionRefused, host.own.connect(std.testing.io, .{ .mode = .stream }));
}

test "the joiner's own frames are masked and the host's answer is checked: a joiner to something that is not a WebSocket host gives up" {
    if (!ws.available) return error.SkipZigTest;
    // A plain TCP listener that answers like a web server.
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const at: IpAddress = .{ .ip4 = .loopback(0) };
    var server = at.listen(io, .{}) catch return error.SkipZigTest;
    defer server.deinit(io);
    const joiner = try ws.Ws.connect(allocator, server.socket.address, "127.0.0.1", "/");
    defer joiner.destroy();
    try joiner.transport().send(.{ .ws = server.socket.address }, "hello?");
    const stream = try server.accept(io);
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    var patience: Patience = .start(std.testing.io, "the joiner to give up on an answer that is not an upgrade");
    while (!joiner.failed()) {
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    var buffer: [transport.max_datagram]u8 = undefined;
    try expect(joiner.transport().receive(&buffer) == null);
}
