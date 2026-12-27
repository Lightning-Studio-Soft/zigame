//! **A test listens on the loopback only** (`util/listen_address.zig`). A game's
//! match listens on every interface, and Windows asks the person about each new
//! program that does; every build of the tests is a new one. So in a test build
//! a host and a joiner bind the loopback, and a bind to more is refused.
const std = @import("std");
const udp = @import("udp.zig");
const ws = @import("ws.zig");
const listen_address = @import("../util/listen_address.zig");
const log = @import("../util/log.zig");
const test_project = @import("test_project.zig");
const Session = @import("../ops/ops.zig").Session;

const IpAddress = std.Io.net.IpAddress;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// `bound` is what the system says of the socket. Never `Udp.localAddress` or
/// `Ws.address`: they are for a joiner on this machine, and name the loopback
/// for a socket on every interface too.
fn expectLoopback(whose: []const u8, bound: IpAddress) !void {
    errdefer std.debug.print("{s} is bound to {f}\n", .{ whose, bound });
    try expect(listen_address.isLoopback(bound));
    try expect(bound.getPort() != 0);
}

test "in a test a host, its WebSocket port and a joiner are bound to the loopback, by the socket's own word" {
    if (!udp.available) return error.SkipZigTest;
    // Skipped only where this machine has no loopback to bind: after that a
    // host that can't be opened is a fault.
    (udp.Udp.bind(allocator, .{ .ip4 = .loopback(0) }) catch return error.SkipZigTest).destroy();
    var project = try test_project.create();
    defer project.deinit();
    const host = try Session.open(allocator, std.testing.io, project.root);
    defer host.deinit();
    const host_with_ws = try Session.open(allocator, std.testing.io, project.root);
    defer host_with_ws.deinit();
    const joiner = try Session.open(allocator, std.testing.io, project.root);
    defer joiner.deinit();

    try host.netHost(0, .{ .model = .lockstep, .expected_players = 2 });
    try expectLoopback("a host", host.net_live.?.udp.?.socket.address);

    try host_with_ws.netHost(0, .{ .model = .lockstep, .expected_players = 2, .ws_port = 0 });
    try expectLoopback("a host with a WebSocket port", host_with_ws.net_live.?.udp.?.socket.address);
    try expectLoopback("its WebSocket port", host_with_ws.net_live.?.ws.?.listener.socket.address);

    const status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    try joiner.netJoin(status.address, .{ .model = .lockstep });
    try expectLoopback("a joiner", joiner.net_live.?.udp.?.socket.address);
}

test "a test that would listen to the network is refused, over UDP and over WebSocket, and told why" {
    if (!udp.available) return error.SkipZigTest;
    listen_address.test_expects_refusal = true;
    defer listen_address.test_expects_refusal = false;
    for ([_]IpAddress{ .{ .ip4 = .unspecified(0) }, .{ .ip6 = .unspecified(0) } }) |every_interface| {
        errdefer std.debug.print("asked for {f}\n", .{every_interface});
        if (udp.Udp.bind(allocator, every_interface)) |socket| {
            socket.destroy();
            return error.UdpListensToTheNetwork;
        } else |err| try expectEqual(error.BindFailed, err);
        try expectToldWhy();
        if (ws.Ws.listen(allocator, every_interface)) |listener| {
            listener.destroy();
            return error.WebSocketListensToTheNetwork;
        } else |err| try expectEqual(error.BindFailed, err);
        try expectToldWhy();
    }
}

fn expectToldWhy() !void {
    var words: [512]u8 = undefined;
    try expect(std.mem.startsWith(u8, log.last.take(&words), "a test may listen on the loopback only"));
}

test "a game's match listens on every interface, a test's on the loopback" {
    const in_a_game = listen_address.forMatch(4242, false);
    try expect(in_a_game.eql(&.{ .ip4 = .unspecified(4242) }));
    try expect(!listen_address.isLoopback(in_a_game));
    const in_a_test = listen_address.forMatch(4242, true);
    try expect(in_a_test.eql(&.{ .ip4 = .loopback(4242) }));
    try expect(listen_address.isLoopback(in_a_test));

    for ([_][]const u8{ "127.0.0.1", "127.8.9.10", "::1" }) |here| try expect(listen_address.isLoopback(try .parse(here, 1)));
    for ([_][]const u8{ "0.0.0.0", "::", "192.0.2.127", "2001:db8::1" }) |wider| try expect(!listen_address.isLoopback(try .parse(wider, 1)));
}
