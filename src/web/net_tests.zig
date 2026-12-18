//! A page joining a match (`net.zig`), natively: a Session joined through
//! the page's side of the bridge plays in sync with a real host taking
//! WebSocket joiners — the page's socket stood in for by a native WebSocket
//! connection on this machine's loopback — and says "host gone" when the host
//! leaves; a socket that never opens is an unreachable host; what the session
//! sends waits for the socket; a message longer than a datagram is dropped.
const std = @import("std");
const net = @import("net.zig");
const ws = @import("../net/ws.zig");
const live_mod = @import("../net/live.zig");
const transport_mod = @import("../net/transport.zig");
const test_project = @import("../net/test_project.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

fn openPlaying(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

/// What a page does between frames, with a native WebSocket connection as
/// its socket: the session's datagrams out, the host's in.
const Page = struct {
    browser: *net.Browser,
    socket: *ws.Ws,
    host: transport_mod.Address,

    fn pump(self: *Page) !void {
        var block: [transport_mod.max_datagram]u8 = undefined;
        while (self.browser.takeOutgoing(&block)) |length| try self.socket.transport().send(self.host, block[0..length]);
        while (self.socket.transport().receive(&block)) |datagram| self.browser.deliver(datagram.bytes);
        if (self.socket.failed()) self.browser.setSocket(.closed);
    }

    /// The host (while it plays) and the page advance a display frame each,
    /// the socket pumped around the page's, then a short sleep for the
    /// sockets' threads, until the page's status is `want` and, with a host
    /// and `frames` over 0, both have played more than `frames` frames.
    /// Never a number of frames: those threads take what a busy machine gives
    /// them, so a frame budget fails a slow machine, not a bug (CI's hang stop
    /// names a wait that never ends).
    fn until(self: *Page, tab: *Session, host: ?*Session, want: net.Status, frames: u64) !void {
        while (self.browser.status(tab) != want or (if (host) |playing| frames > 0 and @min(playing.frame, tab.frame) <= frames else false)) {
            if (host) |playing| _ = playing.advance(1.0 / 60.0);
            try self.pump();
            _ = tab.advance(1.0 / 60.0);
            try self.pump();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(4), .awake);
        }
    }
};

test "a page whose link names no model joins a native host's WebSocket port, plays the host's model in sync, and says the host is gone when it leaves" {
    if (!ws.available) return error.SkipZigTest;
    var project = try test_project.create();
    defer project.deinit();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const tab = try openPlaying(project.root);
    defer tab.deinit();

    host.netHost(0, .{ .model = .rollback, .expected_players = 2, .input_delay = 3, .digest_interval = 30, .ws_port = 0 }) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const at = host.net_live.?.wsAddress().?;
    var url: [64]u8 = undefined;
    const browser = try net.Browser.join(allocator, tab, try std.fmt.bufPrint(&url, "ws://127.0.0.1:{d}", .{at.getPort()}), null);
    // A link without &model= names none: the page plays the host's.
    try expect(tab.net_live.?.syncModel() == null);
    // Freed after the tab's Session, which sends its leaving through it.
    defer browser.destroy(allocator);
    defer tab.netLeave();
    try expectEqual(net.Status.connecting, browser.status(tab));

    const socket = try ws.Ws.connect(allocator, at, "127.0.0.1", "/");
    defer socket.destroy();
    var page: Page = .{ .browser = browser, .socket = socket, .host = .{ .ws = at } };
    // A page's first animation frame is 0 s long, and a frame or two pass
    // while its socket opens (until 2026-12-06 the 0 s frame sent a second
    // hello, which the host refused as already joined).
    _ = tab.advance(0);
    _ = tab.advance(1.0 / 60.0);
    browser.setSocket(.open);
    try page.until(tab, host, .playing, 60);
    try expectEqual(net.Status.playing, browser.status(tab));
    try expectEqual(@as(?live_mod.Model, .rollback), tab.net_live.?.syncModel());
    try expect(host.net_live.?.isRunning());
    try expect(@min(host.frame, tab.frame) > 60);
    try expect(host.net_live.?.driver.?.desync() == null);
    try expect(tab.net_live.?.driver.?.desync() == null);
    try expectEqual(@as(u64, 0), browser.dropped());

    // The host leaves: the page's socket closes, and the page says so.
    host.netLeave();
    try page.until(tab, null, .host_gone, 0);
    try expectEqual(net.Status.host_gone, browser.status(tab));
}

test "the page's side: a socket that never opens is an unreachable host, sends wait for the socket, and a host's oversized message is dropped" {
    var project = try test_project.create();
    defer project.deinit();
    const tab = try openPlaying(project.root);
    defer tab.deinit();

    try expectError(error.BadUrl, net.Browser.join(allocator, tab, "http://127.0.0.1:4243", .lockstep));
    try expectError(error.BadUrl, net.Browser.join(allocator, tab, "ws://", .lockstep));
    try expect(tab.net_live == null);

    const browser = try net.Browser.join(allocator, tab, "ws://127.0.0.1:9", .rollback);
    defer browser.destroy(allocator);
    defer tab.netLeave();
    try expectError(error.AlreadyLive, net.Browser.join(allocator, tab, "ws://127.0.0.1:9", .lockstep));

    // The session says hello at once; it waits until the socket opens.
    for (0..10) |_| _ = tab.advance(1.0 / 60.0);
    var block: [transport_mod.max_datagram]u8 = undefined;
    try expect(browser.takeOutgoing(&block) == null);
    try expectEqual(net.Status.connecting, browser.status(tab));
    browser.setSocket(.open);
    try expect(browser.takeOutgoing(&block) != null);
    try expectEqual(net.Status.waiting, browser.status(tab));

    // A message no zigame host sends is dropped whole; a datagram is kept.
    const too_long: [transport_mod.max_datagram + 1]u8 = @splat(7);
    browser.deliver(&too_long);
    try expectEqual(@as(u64, 1), browser.dropped());
    browser.deliver("x");
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    const got = browser.transport().receive(&buffer).?;
    try std.testing.expectEqualStrings("x", got.bytes);
    try expect(got.from.eql(.{ .ws = .{ .ip4 = .loopback(9) } }));

    // Closed after opening is a host gone; a socket that never opened is unreachable.
    browser.setSocket(.failed);
    try expectEqual(net.Status.host_gone, browser.status(tab));
    var never: net.Browser = .{ .host = .{ .ip4 = .loopback(9) } };
    never.setSocket(.failed);
    try expectEqual(net.Status.unreachable_host, never.status(tab));
    never.setSocket(@fromBackingInt(@intCast(99)));
    try expectEqual(net.Socket.failed, never.socket);
}

test "a page whose link names another sync model than the host plays is refused, and both sides say which" {
    if (!ws.available) return error.SkipZigTest;
    var project = try test_project.create();
    defer project.deinit();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const tab = try openPlaying(project.root);
    defer tab.deinit();

    host.netHost(0, .{ .model = .rollback, .expected_players = 2, .ws_port = 0 }) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const at = host.net_live.?.wsAddress().?;
    var url: [64]u8 = undefined;
    // A link with &model=lockstep names it, and a host on another refuses it.
    const browser = try net.Browser.join(allocator, tab, try std.fmt.bufPrint(&url, "ws://127.0.0.1:{d}", .{at.getPort()}), .lockstep);
    defer browser.destroy(allocator);
    defer tab.netLeave();
    const socket = try ws.Ws.connect(allocator, at, "127.0.0.1", "/");
    defer socket.destroy();
    var page: Page = .{ .browser = browser, .socket = socket, .host = .{ .ws = at } };
    _ = tab.advance(0);
    browser.setSocket(.open);
    // Until the refusal arrives: the sockets live on threads of their own,
    // which a busy machine may run late.
    try page.until(tab, host, .refused, 0);
    try expectEqual(net.Status.refused, browser.status(tab));
    try std.testing.expectEqualStrings("the host plays rollback, and this joined as lockstep", tab.net_live.?.noteText());
    // The host plays on without it, and says whom it turned away.
    try expect(!host.net_live.?.net.started);
    try expectEqual(@as(u8, 1), host.net_live.?.net.playerCount());
    try std.testing.expectEqualStrings("turned away a lockstep joiner", host.net_live.?.noteText());
}

test "a page's host goes by the URL's address, or by its port alone for a name; the page's model numbers" {
    const literal = net.hostAddress(try @import("../net/ws_handshake.zig").parseUrl("ws://192.168.1.20:4243/play"));
    try expect(literal.eql(&.{ .ip4 = .{ .bytes = .{ 192, 168, 1, 20 }, .port = 4243 } }));
    const named = net.hostAddress(try @import("../net/ws_handshake.zig").parseUrl("wss://play.example.com"));
    try expect(named.eql(&.{ .ip4 = .unspecified(443) }));
    try expectEqual(@as(?live_mod.Model, .lockstep), try net.modelFor(0));
    try expectEqual(@as(?live_mod.Model, .state_sync), try net.modelFor(2));
    // 3: a link without &model=, which plays the host's.
    try expectEqual(@as(?live_mod.Model, null), try net.modelFor(net.host_model));
    try expectEqual(@as(u32, 3), net.host_model);
    try expectError(error.UnknownModel, net.modelFor(4));
}
