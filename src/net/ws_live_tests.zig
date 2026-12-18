//! The live driver over the WebSocket transport: a host taking a joiner on
//! `ws://` (what a browser page does) starts, ticks and stays in sync under
//! each sync model, and one host takes a UDP joiner and a WebSocket joiner
//! into the same match — under state sync too, where each joiner's keys move
//! its own body on the host. Real sockets on this machine's loopback only.
const std = @import("std");
const live_mod = @import("live.zig");
const ws = @import("ws.zig");
const test_project = @import("test_project.zig");
const sync_project = @import("state_sync_test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Transform = components.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// A Session on the test project's default scene, playing.
fn openPlaying(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

/// Every session advances one display frame, then a short sleep for the
/// sockets' threads, until `until.done()`. Never a number of frames: those
/// threads take what a busy machine gives them, so a frame budget fails a
/// slow machine, not a bug (CI's hang stop names a wait that never ends).
fn pump(sessions: []const *Session, until: anytype) !void {
    while (!try until.done()) {
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        try std.Io.sleep(std.testing.io, .fromMilliseconds(4), .awake);
    }
}

/// Every session runs its match and has played more than `frames` frames.
const Playing = struct {
    sessions: []const *Session,
    frames: u64 = 60,

    fn done(self: Playing) !bool {
        for (self.sessions) |session| {
            const live = session.net_live orelse return false;
            if (!live.isRunning() or session.frame <= self.frames) return false;
        }
        return true;
    }
};

/// Every session was turned away and stopped.
const Refused = struct {
    sessions: []const *Session,

    fn done(self: Refused) !bool {
        for (self.sessions) |session| {
            const live = session.net_live orelse return false;
            if (!live.refused or !live.stopped) return false;
        }
        return true;
    }
};

/// On the host, each named body has gone more than `metres` its own way
/// (`+` right, `-` left) from where it was, and each joiner has read more
/// than `snapshots` of the host's snapshots.
const Moved = struct {
    host: *Session,
    bodies: []const Body,
    joiners: []const *Session,
    snapshots: u64 = 30,

    const Body = struct { name: []const u8, from: f32, by: f32 };

    fn done(self: Moved) !bool {
        for (self.bodies) |body| {
            const now = bodyX(self.host, body.name);
            if (!(if (body.by > 0) now > body.from + body.by else now < body.from + body.by)) return false;
        }
        for (self.joiners) |joiner| {
            const said = try joiner.ops().netStatus(allocator);
            defer Session.freeNetStatus(allocator, said);
            if (said.snapshots <= self.snapshots) return false;
        }
        return true;
    }
};

/// The host's `ws://127.0.0.1:<port>`, which a joiner on this machine joins.
fn wsUrl(buffer: []u8, host: *Session) ![]const u8 {
    const at = host.net_live.?.wsAddress() orelse return error.NoWebSocketListener;
    return std.fmt.bufPrint(buffer, "ws://127.0.0.1:{d}", .{at.getPort()});
}

test "WebSocket live: a joiner on ws:// starts with the host and ticks in sync, under lockstep and under rollback" {
    if (!ws.available) return error.SkipZigTest;
    var project = try test_project.create();
    defer project.deinit();
    for ([_]live_mod.Model{ .lockstep, .rollback }) |model| {
        const host = try openPlaying(project.root);
        defer host.deinit();
        const joiner = try openPlaying(project.root);
        defer joiner.deinit();
        const options: live_mod.Options = .{ .model = model, .expected_players = 2, .input_delay = 3, .digest_interval = 30 };
        var with_ws = options;
        with_ws.ws_port = 0;
        host.netHost(0, with_ws) catch |err| switch (err) {
            error.IoFailed, error.NotSupported => return error.SkipZigTest,
            else => return err,
        };
        var url: [64]u8 = undefined;
        try joiner.netJoin(try wsUrl(&url, host), options);
        const both = [_]*Session{ host, joiner };
        try pump(&both, Playing{ .sessions = &both });
        try expect(host.net_live.?.isRunning());
        try expect(joiner.net_live.?.isRunning());
        try expect(host.frame > 60);
        const shared = @min(host.frame, joiner.frame);
        try expect(shared > 60);
        try expect(host.net_live.?.driver.?.desync() == null);
        try expect(joiner.net_live.?.driver.?.desync() == null);

        // The host names its joiner's transport in its address.
        const status = try host.ops().netStatus(allocator);
        defer Session.freeNetStatus(allocator, status);
        try expectEqual(@as(usize, 1), status.peers.len);
        try expect(std.mem.startsWith(u8, status.peers[0].address, "ws://127.0.0.1:"));
        const joined = try joiner.ops().netStatus(allocator);
        defer Session.freeNetStatus(allocator, joined);
        try expect(std.mem.startsWith(u8, joined.address, "ws://"));
    }
}

test "one host takes a UDP joiner and a WebSocket joiner into the same match, and all three tick in sync" {
    if (!ws.available) return error.SkipZigTest;
    var project = try test_project.create();
    defer project.deinit();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const by_udp = try openPlaying(project.root);
    defer by_udp.deinit();
    const by_ws = try openPlaying(project.root);
    defer by_ws.deinit();

    const options: live_mod.Options = .{ .model = .lockstep, .expected_players = 3, .input_delay = 3, .digest_interval = 30 };
    var with_ws = options;
    with_ws.ws_port = 0;
    host.netHost(0, with_ws) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    // The UDP address is the one `net_status` gives, as before.
    try by_udp.netJoin(status.address, options);
    var url: [64]u8 = undefined;
    try by_ws.netJoin(try wsUrl(&url, host), options);

    const all = [_]*Session{ host, by_udp, by_ws };
    try pump(&all, Playing{ .sessions = &all });
    for ([_]*Session{ host, by_udp, by_ws }) |session| {
        try expect(session.net_live.?.isRunning());
        try expect(session.frame > 60);
        try expect(session.net_live.?.driver.?.desync() == null);
    }
    const now = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, now);
    try expectEqual(@as(usize, 2), now.peers.len);
    var over_ws: u32 = 0;
    for (now.peers) |peer| over_ws += @intFromBool(std.mem.startsWith(u8, peer.address, "ws://"));
    try expectEqual(@as(u32, 1), over_ws);

    // `net_status` names the address a page joins, and how each peer came.
    try std.testing.expectEqualStrings(try wsUrl(&url, host), now.ws_address);
    for (now.peers) |peer| {
        const want: []const u8 = if (std.mem.startsWith(u8, peer.address, "ws://")) "ws" else "udp";
        try std.testing.expectEqualStrings(want, peer.transport);
    }
    // A joiner has no listener of its own; its one peer is the host, over its own transport.
    for ([_]*Session{ by_udp, by_ws }, [_][]const u8{ "udp", "ws" }) |joiner, want| {
        const said = try joiner.ops().netStatus(allocator);
        defer Session.freeNetStatus(allocator, said);
        try std.testing.expectEqualStrings("", said.ws_address);
        try expectEqual(@as(usize, 1), said.peers.len);
        try std.testing.expectEqualStrings(want, said.peers[0].transport);
    }
}

/// The state-sync body of `slot` (the test project names slots 1 … 3).
fn bodyOf(slot: u8) []const u8 {
    return switch (slot) {
        1 => "One",
        2 => "Two",
        else => "Three",
    };
}

fn bodyX(session: *Session, name: []const u8) f32 {
    const entity = session.findEntityByName(name) orelse return std.math.nan(f32);
    return (session.world.getComponent(entity, Transform) orelse return std.math.nan(f32)).position[0];
}

test "WebSocket live: state sync over ws:// — the joiner's keys move its own body on the host, and its corrections stay small" {
    if (!ws.available) return error.SkipZigTest;
    var project = try sync_project.create();
    defer project.deinit();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const joiner = try openPlaying(project.root);
    defer joiner.deinit();
    const options: live_mod.Options = .{ .model = .state_sync, .expected_players = 2 };
    var with_ws = options;
    with_ws.ws_port = 0;
    host.netHost(0, with_ws) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    var url: [64]u8 = undefined;
    try joiner.netJoin(try wsUrl(&url, host), options);
    const both = [_]*Session{ host, joiner };
    try pump(&both, Playing{ .sessions = &both, .frames = 0 });
    try expect(host.net_live.?.isRunning());
    try expect(joiner.net_live.?.isRunning());
    const mine = bodyOf(joiner.net_live.?.net.local_slot);
    const started = bodyX(host, mine);

    try joiner.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    // 3 m/s on the host's authority, until it has gone 2 m.
    try pump(&both, Moved{ .host = host, .bodies = &.{.{ .name = mine, .from = started, .by = 2 }}, .joiners = &.{joiner} });
    try expect(bodyX(host, mine) > started + 2);
    const status = try joiner.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    try std.testing.expectEqualStrings("state_sync", status.model);
    try expect(status.snapshots > 30);
    try expect(status.corrections > 0);
    try expect(status.correction_max_cm < 10);
}

test "one state-sync host takes a UDP joiner and a WebSocket joiner; each one's keys move its own body on the host" {
    if (!ws.available) return error.SkipZigTest;
    var project = try sync_project.create();
    defer project.deinit();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const by_udp = try openPlaying(project.root);
    defer by_udp.deinit();
    const by_ws = try openPlaying(project.root);
    defer by_ws.deinit();

    const options: live_mod.Options = .{ .model = .state_sync, .expected_players = 3 };
    var with_ws = options;
    with_ws.ws_port = 0;
    host.netHost(0, with_ws) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    try by_udp.netJoin(status.address, options);
    var url: [64]u8 = undefined;
    try by_ws.netJoin(try wsUrl(&url, host), options);
    const all = [_]*Session{ host, by_udp, by_ws };
    try pump(&all, Playing{ .sessions = &all, .frames = 0 });
    for ([_]*Session{ host, by_udp, by_ws }) |session| try expect(session.net_live.?.isRunning());
    const udp_body = bodyOf(by_udp.net_live.?.net.local_slot);
    const ws_body = bodyOf(by_ws.net_live.?.net.local_slot);
    try expect(!std.mem.eql(u8, udp_body, ws_body));
    const udp_from = bodyX(host, udp_body);
    const ws_from = bodyX(host, ws_body);

    try by_udp.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try by_ws.ops().injectInput(.{ .kind = .action, .name = "left", .phase = .hold });
    try pump(&all, Moved{ .host = host, .bodies = &.{ .{ .name = udp_body, .from = udp_from, .by = 2 }, .{ .name = ws_body, .from = ws_from, .by = -2 } }, .joiners = &.{ by_udp, by_ws } });
    try expect(bodyX(host, udp_body) > udp_from + 2);
    try expect(bodyX(host, ws_body) < ws_from - 2);
    for ([_]*Session{ by_udp, by_ws }) |client| {
        const said = try client.ops().netStatus(allocator);
        defer Session.freeNetStatus(allocator, said);
        try expect(said.snapshots > 30);
        try expect(said.correction_max_cm < 10);
    }
}

test "a joiner on another sync model is refused over UDP and over ws://, each side says which, and the host plays on with one that matches" {
    if (!ws.available) return error.SkipZigTest;
    var project = try sync_project.create();
    defer project.deinit();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const by_udp = try openPlaying(project.root);
    defer by_udp.deinit();
    const by_ws = try openPlaying(project.root);
    defer by_ws.deinit();
    const matching = try openPlaying(project.root);
    defer matching.deinit();

    host.netHost(0, .{ .model = .state_sync, .expected_players = 2, .ws_port = 0 }) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    var url: [64]u8 = undefined;
    const ws_url = try wsUrl(&url, host);
    try by_udp.netJoin(status.address, .{ .model = .lockstep });
    try by_ws.netJoin(ws_url, .{ .model = .rollback });
    try pump(&.{ host, by_udp, by_ws }, Refused{ .sessions = &.{ by_udp, by_ws } });
    for ([_]*Session{ by_udp, by_ws }) |refused| {
        const live = refused.net_live.?;
        try expect(live.refused and live.stopped and !live.isRunning());
        try expectEqual(@as(u64, 0), refused.frame);
    }
    try std.testing.expectEqualStrings("the host plays state_sync, and this joined as lockstep", by_udp.net_live.?.noteText());
    try std.testing.expectEqualStrings("the host plays state_sync, and this joined as rollback", by_ws.net_live.?.noteText());
    try expect(!host.net_live.?.net.started);
    try expectEqual(@as(u8, 1), host.net_live.?.net.playerCount());

    try matching.netJoin(ws_url, .{ .model = .state_sync });
    try pump(&.{ host, matching }, Playing{ .sessions = &.{ host, matching }, .frames = 0 });
    try expect(host.net_live.?.isRunning());
    try expect(matching.net_live.?.isRunning());
    try expect(!matching.net_live.?.refused);
}
