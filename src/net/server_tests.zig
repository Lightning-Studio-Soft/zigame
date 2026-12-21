//! A dedicated server (`server.zig`, docs/NETWORKING.md → "A dedicated
//! server"): no player of its own, players who come and go, a world that
//! runs on with nobody in it.
const std = @import("std");
const live_mod = @import("live.zig");
const server = @import("server.zig");
const sim_network = @import("sim_network.zig");
const state_sync = @import("state_sync.zig");
const bot_mod = @import("bot.zig");
const sync_project = @import("state_sync_test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Live = live_mod.Live;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// The state-sync test project with a fourth player body (slot 4).
fn fourPlayers() !sync_project.Created {
    var project = try sync_project.create();
    errdefer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    _ = try session.ops().spawn(.{ .name = "Four", .components_json = "{\"Transform\":{\"position\":[6,0.4,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"},\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":2,\"friction\":0.4,\"restitution\":0.1,\"lock_rotation\":true},\"Collider\":{\"shape\":\"box\",\"size\":[0.4,0.4,0.4],\"layer\":\"players\"},\"PlayerSlot\":{\"slot\":4},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{}}" });
    try session.ops().saveScene(session.project.defaultScenePath());
    return project;
}

fn open(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

fn named(session: *Session, name: []const u8) usize {
    var count: usize = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        if (std.mem.eql(u8, session.world.getName(entity) orelse "", name)) count += 1;
    }
    return count;
}

/// Every snapshot a client read whole against what the server kept of what
/// it sent that client (the stream check `net simulate` runs).
const Streams = struct {
    checked: u64 = 0,
    mismatched: u64 = 0,

    fn check(self: *Streams, host: *Session, clients: []const ?*Session) void {
        const host_driver = &(host.net_live.?.driver orelse return);
        const sync_host = host_driver.syncHost() orelse return;
        for (clients) |maybe| {
            const client = maybe orelse continue;
            const live = client.net_live orelse continue;
            const driver = &(live.driver orelse continue);
            const sync_client = driver.syncClient() orelse continue;
            sync_client.log_decoded = true;
            const link = sync_host.linkFor(sync_client.local_slot) orelse continue;
            for (sync_client.decoded_log.items) |decoded| {
                const sent = link.sentDigest(decoded.seq) orelse continue;
                self.checked += 1;
                if (sent != decoded.digest) self.mismatched += 1;
            }
            sync_client.decoded_log.clearRetainingCapacity();
        }
    }
};

fn run(network: *sim_network.SimNetwork, host: *Session, clients: []const ?*Session, streams: *Streams, count: usize) void {
    for (0..count) |_| {
        _ = host.advance(1.0 / 60.0);
        for (clients) |maybe| {
            if (maybe) |client| _ = client.advance(1.0 / 60.0);
        }
        network.advanceMicros(16_667);
        streams.check(host, clients);
    }
}

test "server_sim: a server with no player of its own takes four at 150 ms and 5 % loss; one leaves, a late one takes the freed slot, and every snapshot read is the one sent" {
    var project = try fourPlayers();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 6, .{ .latency_ms = 150, .loss_percent = 5 }, 28);
    defer network.destroy();

    const host = try open(project.root);
    defer host.deinit();
    host.net_live = try Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .server = true, .max_players = 4 });
    var streams = Streams{};

    // Nobody there: it runs, and no slot has a body.
    run(network, host, &.{}, &streams, 60);
    try expect(host.net_live.?.isRunning());
    try expectEqual(@as(u8, 0), host.net_live.?.net.playerCount());
    for ([_][]const u8{ "One", "Two", "Three", "Four" }) |name| try expectEqual(@as(usize, 0), named(host, name));
    try expect(host.findEntityByName("CrateA") != null);

    var clients: [5]?*Session = @splat(null);
    defer for (&clients) |*maybe| {
        const client = maybe.* orelse continue;
        if (client.net_live) |live| live.destroy(client);
        client.net_live = null;
        client.deinit();
    };
    for (clients[0..4], 1..) |*slot, index| {
        const client = try open(project.root);
        slot.* = client;
        client.net_live = try Live.join(allocator, std.testing.io, client, network.transport(@intCast(index)), null, .{ .hub = 0 }, .{ .model = .state_sync });
    }
    run(network, host, &clients, &streams, 360);
    try expectEqual(@as(u8, 4), host.net_live.?.net.playerCount());
    var seen: [5]bool = @splat(false);
    var leaver: usize = 0;
    for (clients[0..4], 0..) |maybe, index| {
        const live = maybe.?.net_live.?;
        try expect(live.isRunning());
        const slot = live.net.local_slot;
        try expect(slot >= 1 and slot <= 4 and !seen[slot]);
        seen[slot] = true;
        if (slot == 2) leaver = index;
    }
    for ([_][]const u8{ "One", "Two", "Three", "Four" }) |name| try expectEqual(@as(usize, 1), named(host, name));

    // Slot 2's player leaves: its body goes, on the server and on the others.
    const gone = clients[leaver].?;
    gone.net_live.?.destroy(gone);
    gone.net_live = null;
    gone.deinit();
    clients[leaver] = null;
    run(network, host, &clients, &streams, 240);
    try expectEqual(@as(u8, 3), host.net_live.?.net.playerCount());
    try expectEqual(@as(usize, 0), named(host, "Two"));
    for (clients[0..4]) |maybe| {
        const client = maybe orelse continue;
        try expect(client.net_live.?.isRunning());
        try expectEqual(@as(usize, 0), named(client, "Two"));
    }

    // A late one takes slot 2 again and gets a body that moves at its keys.
    const late = try open(project.root);
    clients[4] = late;
    late.net_live = try Live.join(allocator, std.testing.io, late, network.transport(5), null, .{ .hub = 0 }, .{ .model = .state_sync });
    run(network, host, &clients, &streams, 300);
    try expectEqual(@as(u8, 2), late.net_live.?.net.local_slot);
    try expectEqual(@as(usize, 1), named(host, "Two"));
    try expectEqual(@as(usize, 1), named(late, "Two"));
    for (clients[0..4]) |maybe| {
        if (maybe) |client| try expectEqual(@as(usize, 1), named(client, "Two"));
    }
    const two = host.findEntityByName("Two").?;
    const before = host.world.getComponent(two, components.Transform).?.position;
    try late.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    run(network, host, &clients, &streams, 120);
    const after = host.world.getComponent(two, components.Transform).?.position;
    try expect(after[0] - before[0] > 4.0);

    try expect(streams.checked > 1000);
    try expectEqual(@as(u64, 0), streams.mismatched);
    for (clients) |maybe| {
        const client = maybe orelse continue;
        try expect(client.net_live.?.driver.?.desync() == null);
    }
}

test "server_slots: a slot's copy is what the scene gives it, cleared and filled again whole" {
    var project = try fourPlayers();
    defer project.deinit();
    const session = try open(project.root);
    defer session.deinit();
    var slots = try server.Slots.capture(allocator, session);
    defer slots.deinit();
    try expectEqual(@as(usize, 1), slots.partsOf(1));
    try expectEqual(@as(usize, 1), slots.partsOf(4));
    try expectEqual(@as(usize, 0), slots.partsOf(5));
    try expectEqual(@as(u32, 1), slots.clear(session, 3));
    try expectEqual(@as(usize, 0), named(session, "Three"));
    try slots.fill(session, 3);
    try slots.fill(session, 3); // already there: not twice
    try expectEqual(@as(usize, 1), named(session, "Three"));
    const three = session.findEntityByName("Three").?;
    try expectEqual(@as(u8, 3), session.world.getComponent(three, components.PlayerSlot).?.slot);
    try expect(session.world.getComponent(three, components.Replicated) != null);
}

test "server_tick_times: p50 and p99 of the kept ticks" {
    var times = server.TickTimes{};
    try expectEqual(@as(u32, 0), times.percentile(50));
    for (1..101) |micros| times.record(micros);
    try expectEqual(@as(u32, 50), times.percentile(50));
    try expectEqual(@as(u32, 99), times.percentile(99));
    try expectEqual(@as(u32, 100), times.max_us);
}

/// Every session advances one display frame, then a pause of `pause_ms` for
/// the sockets' threads, until `until.done()`. Never a number of frames:
/// those threads take what a busy machine gives them, so a frame budget
/// fails a slow machine, not a bug (CI's hang stop names a wait that never
/// ends, and each minute of it prints `until.what`). No peer times out
/// either (`neverTimeOut`), and a match that stops fails here at once rather
/// than being waited for. The sessions' clock is these frames, so what
/// crosses a socket takes more of them on a busy machine, or with a shorter
/// pause.
fn pumpUdp(sessions: []const *Session, until: anytype, pause_ms: u32) !void {
    for (sessions) |session| neverTimeOut(session);
    var patience: Patience = .start(std.testing.io, until.what);
    while (!try until.done()) {
        _ = patience.due();
        for (sessions) |session| if (session.net_live) |live| if (live.stopped) return error.MatchStopped;
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        try std.Io.sleep(std.testing.io, .fromMilliseconds(pause_ms), .awake);
    }
}

/// A peer `session` does not hear from is never taken for gone. Its clock is
/// the frames the test pumps, faster than real time, so its 5 s
/// (`NetSession.timeout_ms`) can pass while a busy machine holds a socket's
/// thread back for less than that: the match would stop over a thread, not a
/// lost peer. These tests are about joining and walking, not leaving.
fn neverTimeOut(session: *Session) void {
    if (session.net_live) |live| live.net.timeout_ms = std.math.maxInt(u64);
}

/// Every joiner runs its match, each body in `bodies` is on every side once
/// and each in `gone` on none (a joiner's own scene has every slot's body
/// until the server's snapshots take the empty ones away); with
/// `slot_names`, each joiner's own body (named by its slot) is on the host;
/// with `numbers`, the server counts every joiner and has sent, received and
/// timed its ticks.
const Joined = struct {
    what: []const u8 = "the joiners to run their match",
    host: *Session,
    joiners: []const *Session,
    bodies: []const []const u8 = &.{},
    gone: []const []const u8 = &.{},
    slot_names: []const []const u8 = &.{},
    numbers: bool = false,

    fn done(self: Joined) !bool {
        for (self.joiners) |joiner| {
            const live = joiner.net_live orelse return false;
            if (!live.isRunning()) return false;
            if (self.slot_names.len == 0) continue;
            const slot = live.net.local_slot;
            if (slot == 0 or named(self.host, self.slot_names[slot - 1]) != 1) return false;
        }
        for (self.bodies) |name| {
            if (named(self.host, name) != 1) return false;
            for (self.joiners) |joiner| if (named(joiner, name) != 1) return false;
        }
        for (self.gone) |name| {
            if (named(self.host, name) != 0) return false;
            for (self.joiners) |joiner| if (named(joiner, name) != 0) return false;
        }
        if (!self.numbers) return true;
        const status = try self.host.ops().netStatus(allocator);
        defer Session.freeNetStatus(allocator, status);
        return status.players == self.joiners.len and status.sent_per_second > 0 and
            status.received_per_second > 0 and status.tick_max_us > 0;
    }
};

test "server_udp: the serve op on 127.0.0.1 takes two joiners over real sockets, gives each a body, and says its numbers" {
    if (!@import("udp.zig").available) return error.SkipZigTest;
    var project = try sync_project.create();
    defer project.deinit();
    const host = try open(project.root);
    defer host.deinit();
    host.netServe("127.0.0.1", 0, null, 4) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    try expect(status.server);
    try expectEqual(@as(u8, 4), status.max_players);
    try expectEqual(@as(u8, 0), status.local_slot);
    try expect(std.mem.startsWith(u8, status.address, "127.0.0.1:"));

    const first = try open(project.root);
    defer first.deinit();
    const second = try open(project.root);
    defer second.deinit();
    try first.netJoin(status.address, .{ .model = .state_sync });
    try second.netJoin(status.address, .{ .model = .state_sync });
    try pumpUdp(&.{ host, first, second }, Joined{
        .what = "both joiners in, their bodies on every side, the third slot's on none, and the server's numbers",
        .host = host,
        .joiners = &.{ first, second },
        .bodies = &.{ "One", "Two" },
        .gone = &.{"Three"},
        .numbers = true,
    }, 4);
    try expect(first.net_live.?.isRunning());
    try expect(second.net_live.?.isRunning());
    const slots = [_]u8{ first.net_live.?.net.local_slot, second.net_live.?.net.local_slot };
    try expect(slots[0] != slots[1] and slots[0] >= 1 and slots[0] <= 2 and slots[1] >= 1 and slots[1] <= 2);
    for ([_]*Session{ host, first, second }) |session| {
        try expectEqual(@as(usize, 1), named(session, "One"));
        try expectEqual(@as(usize, 1), named(session, "Two"));
        try expectEqual(@as(usize, 0), named(session, "Three"));
    }
    const after = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, after);
    try expectEqual(@as(u8, 2), after.players);
    try expect(after.sent_per_second > 0 and after.received_per_second > 0);
    try expect(after.tick_max_us > 0 and after.tick_p99_us >= after.tick_p50_us);
}

/// Where a body stands on `session`.
fn bodyAt(session: *Session, name: []const u8) ?@Vector(4, f32) {
    const entity = session.findEntityByName(name) orelse return null;
    return (session.world.getComponent(entity, components.Transform) orelse return null).position;
}

/// How far apart two places are on the ground (m).
fn groundDistance(a: @Vector(4, f32), b: @Vector(4, f32)) f32 {
    return std.math.hypot(a[0] - b[0], a[2] - b[2]);
}

/// A bot's state-sync client.
fn syncClient(bot: *Session) *state_sync.Client {
    return bot.net_live.?.driver.?.syncClient().?;
}

/// Each bot plays the server's copy of its own body, and the newest snapshot
/// it held its body against is `ticks` past the bot's tick when the server
/// heard it has the copy. A server fills a slot with a copy of the scene's
/// body when a player takes it, and the joiner's own scene body goes: the
/// copy starts where the server made it, the client's lead and the spawn's
/// trip behind the present, so its first correction is how far the body
/// went meanwhile (docs/NETWORKING.md -> "What is not here yet"). That
/// correction comes a lead after the copy does: a snapshot is held against
/// what the client predicted for the same tick, and for the ticks before the
/// copy came that was the scene's body.
const Settled = struct {
    what: []const u8 = "each bot to play the server's copy of its own body, and the server's word on it",
    host: *Session,
    bots: [2]*Session,
    bodies: [2][]const u8,
    ticks: u64 = 10,
    /// A bot's tick when the server heard it has the copy.
    acknowledged: [2]?u64 = .{ null, null },

    fn done(self: *Settled) !bool {
        const sync_host = self.host.net_live.?.driver.?.syncHost().?;
        var all = true;
        for (&self.acknowledged, self.bots, self.bodies) |*acknowledged, bot, body| {
            const client = syncClient(bot);
            if (acknowledged.* == null) {
                const copy = self.host.findEntityByName(body).?;
                const link = sync_host.linkFor(bot.net_live.?.net.local_slot).?;
                if (link.known.get(copy) == true) acknowledged.* = client.tick;
            }
            const since = acknowledged.* orelse {
                all = false;
                continue;
            };
            if ((client.last_reconciled orelse 0) < since + self.ticks) all = false;
        }
        return all;
    }
};

/// Each bot's body has gone more than 20 cm from `from` on the host (the
/// farthest it got is kept in `went`), and each bot has read more than 30
/// snapshots since `before`.
const Walked = struct {
    what: []const u8 = "each bot's body to walk 20 cm on the server, and 30 snapshots on each bot",
    host: *Session,
    bots: [2]*Session,
    bodies: [2][]const u8,
    from: [2]@Vector(4, f32) = undefined,
    before: [2]state_sync.Stats = undefined,
    went: [2]f32 = .{ 0, 0 },

    fn done(self: *Walked) !bool {
        var all = true;
        for (&self.went, self.bodies, self.from) |*went, body, from| {
            went.* = @max(went.*, groundDistance(bodyAt(self.host, body).?, from));
            if (went.* <= 0.2) all = false;
        }
        for (self.bots, self.before) |bot, before| {
            if (syncClient(bot).stats.snapshots_received - before.snapshots_received <= 30) all = false;
        }
        return all;
    }

    /// The corrections a bot had while it walked: how many and their mean (cm).
    fn corrections(self: *const Walked, index: usize) struct { count: u64, mean_cm: f64 } {
        const now = syncClient(self.bots[index]).stats;
        const count = now.corrections - self.before[index].corrections;
        const sum = now.correction_sum_cm - self.before[index].correction_sum_cm;
        return .{ .count = count, .mean_cm = if (count == 0) 0 else sum / @as(f64, @floatFromInt(count)) };
    }
};

/// **A server with a WebSocket port takes a bot over UDP and a bot over
/// ws://**, the frames pumped `pause_ms` apart: each one's walk moves its
/// own body on the server, and on average the bot's body stays where it
/// predicted while it walks.
fn twoBotsWalk(pause_ms: u32) !void {
    if (!@import("udp.zig").available or !@import("ws.zig").available) return error.SkipZigTest;
    var project = try sync_project.create();
    defer project.deinit();
    const host = try open(project.root);
    defer host.deinit();
    host.netServe("127.0.0.1", 0, 0, 4) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    try expect(std.mem.startsWith(u8, status.address, "127.0.0.1:"));
    // The WebSocket listener is on the interface the server was bound to;
    // `net_status` names it.
    const url = status.ws_address;
    try expect(std.mem.startsWith(u8, url, "ws://127.0.0.1:"));

    const by_udp = try open(project.root);
    defer by_udp.deinit();
    const by_ws = try open(project.root);
    defer by_ws.deinit();
    try by_udp.netJoin(status.address, .{ .model = .state_sync, .bot_seed = 1 });
    try by_ws.netJoin(url, .{ .model = .state_sync, .bot_seed = 2 });
    const bots = [_]*Session{ by_udp, by_ws };
    // Each bot's hands are held until it plays the server's copy of its own
    // body (`Settled`): until then its body is the join's, not the walk's. A
    // body that walked meanwhile, jumps and all, is corrected by however far
    // it went, and a large correction up or down on a body that lands
    // meanwhile can keep it bobbing for a second and more (docs/NETWORKING.md
    // -> "What is not here yet"). Then its walk starts from its first frame.
    var walks: [2]bot_mod.Walk = undefined;
    for (&walks, bots) |*walk, bot| {
        walk.* = bot.net_live.?.bot.?;
        bot.net_live.?.bot = null;
    }
    const names = [_][]const u8{ "One", "Two", "Three" };
    const all = [_]*Session{ host, by_udp, by_ws };
    try pumpUdp(&all, Joined{ .what = "both bots in, each one's body on the server", .host = host, .joiners = &bots, .slot_names = &names }, pause_ms);
    try expect(by_udp.net_live.?.isRunning());
    try expect(by_ws.net_live.?.isRunning());
    const udp_body = names[by_udp.net_live.?.net.local_slot - 1];
    const ws_body = names[by_ws.net_live.?.net.local_slot - 1];
    try expect(!std.mem.eql(u8, udp_body, ws_body));
    const bodies = [_][]const u8{ udp_body, ws_body };
    var settled = Settled{ .host = host, .bots = bots, .bodies = bodies };
    try pumpUdp(&all, &settled, pause_ms);

    // Each bot's random walk moves its own body on the server, and each bot
    // reads the server's snapshots.
    var walked = Walked{ .host = host, .bots = bots, .bodies = bodies };
    for (&walked.from, &walked.before, walks, bots, bodies) |*from, *before, walk, bot, body| {
        from.* = bodyAt(host, body).?;
        before.* = syncClient(bot).stats;
        bot.net_live.?.bot = walk;
    }
    try pumpUdp(&all, &walked, pause_ms);
    try expect(walked.went[0] > 0.2);
    try expect(walked.went[1] > 0.2);

    const now = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, now);
    try expectEqual(@as(u8, 2), now.players);
    var over_ws: u32 = 0;
    for (now.peers) |peer| over_ws += @intFromBool(std.mem.eql(u8, peer.transport, "ws"));
    try expectEqual(@as(u32, 1), over_ws);
    // A bot that bumps a body drawn in the past (a crate) is corrected by
    // tens of cm now and then, over UDP as over ws:// (docs/NETWORKING.md ->
    // "What is not here yet"); on average its body stays where it predicted
    // while it walks. Its join is not in that mean: how far its body went
    // before the server's copy came is how many frames the copy's trip took,
    // and a busy machine, or a shorter pause, makes those more.
    const sync_host = host.net_live.?.driver.?.syncHost().?;
    for (bots, [_][]const u8{ "udp", "ws" }, 0..) |bot, transport, index| {
        const walk = walked.corrections(index);
        const steady = walk.count > 0 and walk.mean_cm < 5;
        if (!steady) {
            const stats = syncClient(bot).stats;
            const slot = bot.net_live.?.net.local_slot;
            const late = if (sync_host.linkFor(slot)) |link| link.late else 0;
            std.debug.print("the bot over {s} (slot {d}): {d} corrections while it walked, mean {d:.2} cm; {d} in all, mean {d:.2} cm, the largest {d:.2} cm at tick {d}; {d} snapshots; its tick {d}, the server's {d}; the server holds its frames {d} ticks and had {d} of them late\n", .{
                transport,                slot,                        walk.count,                walk.mean_cm,             stats.corrections,
                stats.correctionMeanCm(), stats.correction_max_cm,     stats.correction_max_tick, stats.snapshots_received, syncClient(bot).tick,
                sync_host.tick,           sync_host.stats.input_delay, late,
            });
        }
        try expect(steady);
    }
}

test "server_ws: serve with a WebSocket port takes a bot over UDP and a bot over ws://, and each one's body walks on the server" {
    try twoBotsWalk(4);
}

test "server_ws_lag: with a 1 ms pause between frames, what crosses the sockets takes more frames, as on a busy machine, and each bot still walks where it predicted" {
    try twoBotsWalk(1);
}

test "server_refuses: no slots, too many, or an address that is not this machine's" {
    var project = try sync_project.create();
    defer project.deinit();
    const session = try open(project.root);
    defer session.deinit();
    try std.testing.expectError(error.InvalidField, session.netServe("127.0.0.1", 0, null, 0));
    try std.testing.expectError(error.InvalidField, session.netServe("127.0.0.1", 0, null, 17));
    try std.testing.expectError(error.IoFailed, session.netServe("not-an-address", 0, null, 4));
    try std.testing.expectError(error.IoFailed, session.netServe("not-an-address", 0, 0, 4));
    try expect(session.net_live == null);
}

test "server_line: serve names every interface when bound to it, and the address to type when bound to one" {
    var buffer: [512]u8 = undefined;
    var every: std.Io.Writer = .fixed(&buffer);
    // Bound to 0.0.0.0, the socket's own address reads as the loopback; the
    // line must not tell the person that only this machine can join.
    try server.writeServing(&every, "soak", "0.0.0.0", "127.0.0.1:4242", null, 16);
    try expect(std.mem.indexOf(u8, every.buffered(), "on every interface (0.0.0.0), port 4242") != null);
    try expect(std.mem.indexOf(u8, every.buffered(), "<this machine's address>:4242\n") != null);
    try expect(std.mem.indexOf(u8, every.buffered(), "127.0.0.1") == null);
    // No line names the model: a joiner plays the host's, so a line copied
    // into a chat can never carry the wrong one.
    try expect(std.mem.indexOf(u8, every.buffered(), "model") == null);

    var one_buffer: [512]u8 = undefined;
    var one: std.Io.Writer = .fixed(&one_buffer);
    try server.writeServing(&one, "soak", "127.0.0.1", "127.0.0.1:50123", null, 4);
    try std.testing.expectEqualStrings("serving soak on 127.0.0.1:50123 (state sync, up to 4 players); join: zigame net join <dir> 127.0.0.1:50123\n", one.buffered());

    // With a WebSocket port, the line names it and the link a page joins from.
    var ws_buffer: [512]u8 = undefined;
    var with_ws: std.Io.Writer = .fixed(&ws_buffer);
    try server.writeServing(&with_ws, "soak", "127.0.0.1", "127.0.0.1:50123", "127.0.0.1:50124", 4);
    try std.testing.expectEqualStrings("serving soak on 127.0.0.1:50123 and ws://127.0.0.1:50124 (state sync, up to 4 players); join: zigame net join <dir> 127.0.0.1:50123, or from a page ?join=ws://127.0.0.1:50124\n", with_ws.buffered());
    var every_ws_buffer: [512]u8 = undefined;
    var every_ws: std.Io.Writer = .fixed(&every_ws_buffer);
    try server.writeServing(&every_ws, "soak", "0.0.0.0", "127.0.0.1:4242", "127.0.0.1:4243", 16);
    try std.testing.expectEqualStrings("serving soak on every interface (0.0.0.0), port 4242 and WebSocket port 4243 (state sync, up to 16 players); join: zigame net join <dir> <this machine's address>:4242, or from a page ?join=ws://<this machine's address>:4243\n", every_ws.buffered());
}
