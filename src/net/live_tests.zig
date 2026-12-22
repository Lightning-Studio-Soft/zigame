//! The live driver on two real Sessions: a host and a client over the
//! simulated network start when both are in, tick from their own keyboards
//! (slot 1's snapshot on each machine, sent as the assigned slot's frame),
//! stay in sync, and stop when one leaves; the same over real UDP sockets.
const std = @import("std");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const test_project = @import("test_project.zig");
const sync_project = @import("state_sync_test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Live = live_mod.Live;
const Session = ops_mod.Session;
const Transform = components.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;

const Pair = struct {
    project: test_project.Created,
    network: *sim_network.SimNetwork,
    host_session: *Session,
    client_session: *Session,
    host: *Live,
    client: *Live,

    fn init(model: live_mod.Model, conditions: sim_network.Conditions) !Pair {
        const options = live_mod.Options{ .model = model, .expected_players = 2, .digest_interval = 30 };
        return initWith(conditions, options, options);
    }

    /// Each side with its own options (a person on each machine).
    fn initWith(conditions: sim_network.Conditions, host_options: live_mod.Options, client_options: live_mod.Options) !Pair {
        return initIn(try test_project.create(), conditions, host_options, client_options);
    }

    /// Two machines whose game has the `empty` template's pause menu, on its
    /// key. State sync is a match of the physics game's.
    fn withMenus(model: live_mod.Model, conditions: sim_network.Conditions) !Pair {
        var made: test_project.Created = if (model == .state_sync) game: {
            const physics = try sync_project.create();
            break :game .{ .tmp = physics.tmp, .root = physics.root };
        } else try test_project.create();
        {
            errdefer made.deinit();
            const session = try Session.open(allocator, std.testing.io, made.root);
            defer session.deinit();
            try session.loadDefaultScene();
            _ = try session.ops().spawn(.{ .name = "Menus", .components_json = "{\"Screens\":{\"pause_screen\":\"pause\",\"pause_action\":\"pause\",\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\",\"show_on_start\":false}]}}" });
            try session.ops().saveScene(session.project.defaultScenePath());
        }
        const options = live_mod.Options{ .model = model, .expected_players = 2, .digest_interval = 30 };
        return initIn(made, conditions, options, options);
    }

    /// The project is the pair's from here on.
    fn initIn(made: test_project.Created, conditions: sim_network.Conditions, host_options: live_mod.Options, client_options: live_mod.Options) !Pair {
        var project = made;
        errdefer project.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, conditions, 4);
        errdefer network.destroy();
        const host_session = try Session.open(allocator, std.testing.io, project.root);
        errdefer host_session.deinit();
        try host_session.loadDefaultScene();
        try host_session.ops().setPlayState(.playing);
        const client_session = try Session.open(allocator, std.testing.io, project.root);
        errdefer client_session.deinit();
        try client_session.loadDefaultScene();
        try client_session.ops().setPlayState(.playing);
        const host = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, host_options);
        errdefer host.destroy(host_session);
        const client = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, client_options);
        host_session.net_live = host;
        client_session.net_live = client;
        return .{ .project = project, .network = network, .host_session = host_session, .client_session = client_session, .host = host, .client = client };
    }

    fn deinit(self: *Pair) void {
        self.host_session.deinit();
        self.client_session.deinit();
        self.network.destroy();
        self.project.deinit();
    }

    /// One 60 Hz display frame on both machines, then the wire moves.
    fn frame(self: *Pair) void {
        _ = self.host_session.advance(1.0 / 60.0);
        _ = self.client_session.advance(1.0 / 60.0);
        self.network.advanceMicros(16_667);
    }

    fn frames(self: *Pair, count: u32) void {
        var left = count;
        while (left > 0) : (left -= 1) self.frame();
    }

    /// Frames in which the host goes the other way every third one.
    fn turnAbout(self: *Pair, count: u32) !void {
        for (0..count) |_| {
            const turn = self.host_session.frame / 3 % 2 == 0;
            try self.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = if (turn) .hold else .release });
            try self.host_session.ops().injectInput(.{ .kind = .action, .name = "left", .phase = if (turn) .release else .hold });
            self.frame();
        }
    }

    /// Bring both machines to the same frame with every frame in flight
    /// taken: the one behind runs alone until it catches up, then both pump
    /// the wire (and any rollback it brings) without running a tick.
    fn settle(self: *Pair) !void {
        var rounds: u32 = 0;
        while (rounds < 2000) : (rounds += 1) {
            if (self.host_session.frame < self.client_session.frame) {
                _ = self.host_session.advance(1.0 / 60.0);
            } else if (self.client_session.frame < self.host_session.frame) {
                _ = self.client_session.advance(1.0 / 60.0);
            } else break;
            self.network.advanceMicros(16_667);
        } else return error.NeverSettled;
        rounds = 0;
        while (rounds < 60) : (rounds += 1) {
            _ = self.host_session.advance(0);
            _ = self.client_session.advance(0);
            self.network.advanceMicros(16_667);
        }
        try expectEqual(self.host_session.frame, self.client_session.frame);
    }

    fn entityX(session: *Session, name: []const u8) f32 {
        const entity = session.findEntityByName(name).?;
        return session.world.getComponent(entity, Transform).?.position[0];
    }

    fn entityY(session: *Session, name: []const u8) f32 {
        const entity = session.findEntityByName(name).?;
        return session.world.getComponent(entity, Transform).?.position[1];
    }

    /// How high `name` comes on the host in `count` frames.
    fn highest(self: *Pair, name: []const u8, count: u32) f32 {
        var most = entityY(self.host_session, name);
        for (0..count) |_| {
            self.frame();
            most = @max(most, entityY(self.host_session, name));
        }
        return most;
    }
};

test "a host and a client over the simulated network start together, tick from their own keyboards and agree" {
    var pair = try Pair.init(.rollback, .{ .latency_ms = 40, .jitter_ms = 10, .loss_percent = 2 });
    defer pair.deinit();
    // The handshake needs a few frames of real time (pings at 250 ms).
    pair.frames(60);
    try expect(pair.host.isRunning());
    try expect(pair.client.isRunning());
    try expectEqual(@as(u8, 1), pair.host.net.local_slot);
    try expectEqual(@as(u8, 2), pair.client.net.local_slot);

    // The host holds right; the client holds left. Each is slot 1's keyboard
    // on its own machine, sent as its assigned slot.
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try pair.client_session.ops().injectInput(.{ .kind = .action, .name = "left", .phase = .hold });
    pair.frames(180);
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    try pair.client_session.ops().injectInput(.{ .kind = .action, .name = "left", .phase = .release });
    pair.frames(120);
    try pair.settle();
    // Both worlds moved One right and Two left, and agree on everything.
    try expect(Pair.entityX(pair.host_session, "One") > -1.5);
    try expect(Pair.entityX(pair.host_session, "Two") < 1.5);
    try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    try expect(pair.host.driver.?.desync() == null);
    try expect(pair.client.driver.?.desync() == null);
    try expect(pair.host_session.frame > 200);

    const status = try pair.client.status(allocator);
    defer Session.freeNetStatus(allocator, status);
    try std.testing.expectEqualStrings("client", status.role);
    try std.testing.expectEqualStrings("rollback", status.model);
    try expect(status.started);
    try expectEqual(@as(u8, 2), status.local_slot);
    try expectEqual(@as(u8, 2), status.players);
    try expectEqual(@as(usize, 1), status.peers.len);
    try expect(status.rtt_ms > 60);
    try expect(status.bytes_sent > 0);
    try expect(status.desync_tick == null);

    // The client leaves: the host stops ticking and says why.
    pair.client_session.netLeave();
    pair.frames(30);
    try expect(!pair.host.isRunning());
    try expect(std.mem.indexOf(u8, pair.host.noteText(), "left") != null);
    const host_frame = pair.host_session.frame;
    pair.frames(10);
    try expectEqual(host_frame, pair.host_session.frame);
    // What went over the wire is still counted once the peer is gone.
    const after = try pair.host.status(allocator);
    defer Session.freeNetStatus(allocator, after);
    try expect(after.stopped);
    try expect(after.bytes_sent > 0);
    try expectEqual(@as(usize, 0), after.peers.len);
}

test "a menu on one machine is no part of the match: everybody plays on, and what is pressed in it stays there" {
    for ([_]live_mod.Model{ .lockstep, .rollback, .state_sync }) |model| {
        errdefer std.debug.print("{s}\n", .{@tagName(model)});
        var pair = try Pair.withMenus(model, .{ .latency_ms = 20 });
        defer pair.deinit();
        pair.frames(60);
        try expect(pair.host.isRunning() and pair.client.isRunning());
        // The physics game walks whoever has pressed nothing yet.
        const both = [_]*Session{ pair.host_session, pair.client_session };
        for (both) |session| try session.ops().injectInput(.{ .kind = .action, .name = "jump", .frames = 3 });
        pair.frames(90);
        const one, const two = .{ Pair.entityX(pair.host_session, "One"), Pair.entityX(pair.host_session, "Two") };
        const floor = Pair.entityY(pair.host_session, "Two");

        // Player two pauses and looks at the controls: two screens that stop a
        // game of one.
        const player_two = pair.client_session.ops();
        try player_two.injectInput(.{ .kind = .action, .name = "pause", .frames = 3 });
        pair.frames(20);
        try expect(pair.client_session.screens.isShown("pause") and !pair.host_session.screens.isShown("pause"));
        try player_two.showScreen(.{ .name = "controls" });
        try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
        try player_two.injectInput(.{ .kind = .action, .name = "left", .phase = .hold });
        try player_two.injectInput(.{ .kind = .action, .name = "jump", .phase = .hold });
        try expectApproxEqAbs(floor, pair.highest("Two", 90), 0.02);
        try expectApproxEqAbs(two, Pair.entityX(pair.host_session, "Two"), 0.02);
        for (both) |session| try expect(Pair.entityX(session, "One") > one + 2);

        // The menus go. The key still held from before is no jump of the
        // game's until it is let go.
        try player_two.injectInput(.{ .kind = .action, .name = "left", .phase = .release });
        pair.frames(10);
        for ([_][]const u8{ "controls", "pause" }) |name| try player_two.hideScreen(.{ .name = name });
        try expectApproxEqAbs(floor, pair.highest("Two", 60), 0.02);
        try player_two.injectInput(.{ .kind = .action, .name = "jump", .phase = .release });
        pair.frames(10);
        try player_two.injectInput(.{ .kind = .action, .name = "jump", .frames = 3 });
        try expect(pair.highest("Two", 60) > floor + 0.5);
        try expectApproxEqAbs(two, Pair.entityX(pair.host_session, "Two"), 0.02);

        if (model == .state_sync) continue;
        try pair.settle();
        try expect(pair.host.driver.?.desync() == null and pair.client.driver.?.desync() == null);
        try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    }
}

test "a screen the game shows stops everybody in the same tick, in a match as in a game of one" {
    var pair = try Pair.withMenus(.lockstep, .{ .latency_ms = 20 });
    defer pair.deinit();
    pair.frames(60);
    try pair.settle();
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    // What `zigame.ui.show("pause")` in a script does, on both.
    for ([_]*Session{ pair.host_session, pair.client_session }) |session| try session.showScreenNamed("pause", false);
    const one = Pair.entityX(pair.host_session, "One");
    pair.frames(60);
    for ([_]*Session{ pair.host_session, pair.client_session }) |session| try expectEqual(one, Pair.entityX(session, "One"));
    try pair.settle();
    try expect(pair.host.driver.?.desync() == null and pair.client.driver.?.desync() == null);
    try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
}

test "a menu one person has open is everybody's from the tick the game shows it in" {
    for ([_]live_mod.Model{ .lockstep, .rollback }) |model| {
        // `zigame.ui.show`, and `zigame.ui.toggle`: for the game it was not up.
        for ([_]bool{ false, true }) |toggle| {
            var pair = try Pair.withMenus(model, .{ .latency_ms = 20 });
            defer pair.deinit();
            pair.frames(60);
            const both = [_]*Session{ pair.host_session, pair.client_session };
            try pair.client_session.ops().injectInput(.{ .kind = .action, .name = "pause", .frames = 3 });
            pair.frames(20);
            try expect(pair.client_session.screens.isShown("pause") and !pair.host_session.screens.isShown("pause"));
            try pair.settle();
            for (both) |session| try session.showScreenNamed("pause", toggle);
            const before = Pair.entityX(pair.host_session, "One");
            try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
            pair.frames(90);
            for (both) |session| {
                try expect(session.screens.isShown("pause"));
                try expectEqual(before, Pair.entityX(session, "One"));
            }
            try pair.settle();
        }
    }
}

test "what is pressed in a menu counts once, however often a rollback plays its tick again" {
    var pair = try Pair.withMenus(.rollback, .{ .latency_ms = 70, .jitter_ms = 20 });
    defer pair.deinit();
    pair.frames(60);
    try expect(pair.host.isRunning() and pair.client.isRunning());
    const session = pair.client_session;
    // Player two pauses and goes on, four times; the host turns about all the
    // time, and every turn is a wrong guess on this side.
    for (0..8) |round| {
        errdefer std.debug.print("round {d}, {d} ticks played again\n", .{ round, pair.client.driver.?.stats().resimulated });
        try session.ops().injectInput(.{ .kind = .action, .name = "pause", .phase = .press, .frames = 5 });
        try pair.turnAbout(30);
        try expectEqual(round % 2 == 0, session.screens.isShown("pause"));
        try expect(!pair.host_session.screens.isShown("pause"));
    }
    try expect(pair.client.driver.?.stats().resimulated > 60);

    // A click on a control waits for its new key, and the same click is not
    // that key; the key is held for a moment as well.
    try session.ops().showScreen(.{ .name = "controls" });
    try pair.turnAbout(5);
    const mouse = session.playerInput(1).?;
    const layout = try session.ops().screenLayout(allocator, .{ .width = session.ui_width, .height = session.ui_height });
    defer Session.freeScreenLayout(allocator, layout);
    const row = for (layout.widgets) |widget| {
        if (std.mem.eql(u8, widget.name, "Settings.row1.first")) break widget;
    } else return error.TestUnexpectedResult;
    try mouse.setAxis("MouseX", row.x + row.w / 2);
    try mouse.setAxis("MouseY", row.y + row.h / 2);
    try mouse.setAxis("MouseInside", 1);
    for ([_]struct { key: []const u8, waits: bool }{ .{ .key = "Mouse1", .waits = true }, .{ .key = "K", .waits = false } }) |press| {
        errdefer std.debug.print("{s}\n", .{press.key});
        // A window says what is down every frame.
        for (0..12) |frame| {
            try mouse.setKey(press.key, frame < 7);
            try pair.turnAbout(1);
        }
        try expectEqual(press.waits, session.settings_page.talk == .listening);
    }
    try expect(session.settings_page.talk == .none);
}

test "lockstep live: the game waits at frame 0 until the second player is in, then runs" {
    var pair = try Pair.init(.lockstep, .{ .latency_ms = 20 });
    defer pair.deinit();
    // A host alone ticks nothing.
    _ = pair.host_session.advance(1.0 / 60.0);
    _ = pair.host_session.advance(1.0 / 60.0);
    try expectEqual(@as(u64, 0), pair.host_session.frame);
    pair.frames(120);
    try expect(pair.host.isRunning());
    try expect(pair.host_session.frame > 60);
    try pair.settle();
    try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    const status = try pair.host.status(allocator);
    defer Session.freeNetStatus(allocator, status);
    try std.testing.expectEqualStrings("host", status.role);
    try std.testing.expectEqualStrings("lockstep", status.model);
    try expect(status.delay >= 2);
}

test "lockstep live: every side runs on the host's delay, so a press in the first ticks is no desync" {
    // Two people asked for different delays; the host's is the match's.
    var pair = try Pair.initWith(
        .{ .latency_ms = 20 },
        .{ .model = .lockstep, .expected_players = 2, .digest_interval = 30, .input_delay = 2 },
        .{ .model = .lockstep, .expected_players = 2, .digest_interval = 30, .input_delay = 6 },
    );
    defer pair.deinit();
    // The host holds right from before the start, so its very first frames
    // carry it — frames a side that started with more empty ones ignored.
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    pair.frames(120);
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    pair.frames(60);
    try pair.settle();
    const host_stats = pair.host.driver.?.stats();
    const client_stats = pair.client.driver.?.stats();
    std.debug.print("\nlive lockstep delays: host {d}, client {d}; digests {x:0>16} / {x:0>16}\n", .{ host_stats.delay, client_stats.delay, pair.host_session.stateDigest(), pair.client_session.stateDigest() });
    try expectEqual(@as(u32, 2), host_stats.delay);
    try expectEqual(host_stats.delay, client_stats.delay);
    try expect(pair.host.driver.?.desync() == null);
    try expect(pair.client.driver.?.desync() == null);
    try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    try expect(Pair.entityX(pair.host_session, "One") > -1.5);
}

test "the live log's digest line falls on a whole multiple of 300 steps, even when a frame runs several" {
    const options = live_mod.Options{ .model = .lockstep, .expected_players = 2, .digest_interval = 30, .input_delay = 8 };
    var pair = try Pair.initWith(.{ .latency_ms = 10 }, options, options);
    defer pair.deinit();
    // Up to just short of the first line…
    var frame: u32 = 0;
    while (pair.host.driver == null or pair.host.driver.?.nextTick() < 298) : (frame += 1) {
        if (frame > 2_000) return error.NeverGotThere;
        pair.frame();
    }
    // …then a frame that owes four steps (a slow display frame) crosses 300.
    _ = pair.host_session.advance(4.0 / 60.0);
    pair.frames(30);
    std.debug.print("\nlive log: the host's last digest line at step {d}\n", .{pair.host.last_logged});
    try expect(pair.host.last_logged > 0);
    try expectEqual(@as(u64, 0), pair.host.last_logged % live_mod.digest_log_ticks);
    try expectEqual(@as(u64, 0), pair.client.last_logged % live_mod.digest_log_ticks);
}

test "a join nobody answers says so after ten seconds: another game's host is not a silent wait" {
    var host_project = try test_project.create();
    defer host_project.deinit();
    var other_project = try test_project.create();
    defer other_project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 4);
    defer network.destroy();
    const host_session = try Session.open(allocator, std.testing.io, host_project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    const client_session = try Session.open(allocator, std.testing.io, other_project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    // The other copy's scene has one more entity: another game.
    _ = try client_session.ops().spawn(.{ .name = "Extra", .components_json = "{}" });
    try client_session.ops().saveScene(client_session.project.defaultScenePath());
    const options = live_mod.Options{ .expected_players = 2 };
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    const client = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);
    client_session.net_live = client;
    var frame: u32 = 0;
    while (frame < 60 * 9) : (frame += 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expectEqual(@as(usize, 0), client.noteText().len);
    while (frame < 60 * 11) : (frame += 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(!client.net.isJoined());
    try std.testing.expectEqualStrings("no answer from the host", client.noteText());
    try expectEqual(@as(u8, 1), host_session.net_live.?.net.playerCount());
}

/// Both sides advance one display frame, then a short sleep for the sockets'
/// threads, until both run their match past frame `frames`. Never a number
/// of frames: those threads take what a busy machine gives them, so a frame
/// budget fails a slow machine, not a bug (CI's hang stop names a wait that
/// never ends). Neither side takes the other for gone when it hears nothing:
/// the sessions' clock is these frames, faster than real time, so their 5 s
/// (`NetSession.timeout_ms`) can pass while a busy machine holds a socket's
/// thread back for less; a match that stops fails here at once.
fn pumpUdp(host_session: *Session, client_session: *Session, frames: u64) !void {
    for ([_]*Session{ host_session, client_session }) |session| {
        if (session.net_live) |live| live.net.timeout_ms = std.math.maxInt(u64);
    }
    var patience: Patience = .start(std.testing.io, "both sides to run their match over UDP");
    while (!playingPast(host_session, frames) or !playingPast(client_session, frames)) {
        if (patience.due()) std.debug.print("  host at frame {d}, client at frame {d} of {d}\n", .{ host_session.frame, client_session.frame, frames });
        for ([_]*Session{ host_session, client_session }) |session| {
            if (session.net_live) |live| if (live.stopped) return error.MatchStopped;
        }
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        try std.Io.sleep(std.testing.io, .fromMilliseconds(4), .awake);
    }
}

/// `session` runs its live match and has played more than `frames` frames.
fn playingPast(session: *Session, frames: u64) bool {
    const live = session.net_live orelse return false;
    return live.isRunning() and session.frame > frames;
}

test "UDP live: a host and a client on this machine join over a real socket and tick in sync" {
    if (!@import("udp.zig").available) return error.SkipZigTest;
    var project = try test_project.create();
    defer project.deinit();
    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    try host_session.ops().setPlayState(.playing);
    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    try client_session.ops().setPlayState(.playing);

    host_session.netHost(0, .{ .model = .lockstep, .expected_players = 2, .input_delay = 3, .digest_interval = 30 }) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const host_status = try host_session.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, host_status);
    try client_session.netJoin(host_status.address, .{ .model = .lockstep, .expected_players = 2, .input_delay = 3, .digest_interval = 30 });
    try pumpUdp(host_session, client_session, 60);
    try expect(host_session.net_live.?.isRunning());
    try expect(client_session.net_live.?.isRunning());
    try expect(host_session.frame > 60);
    // Same tick, same world — over a wire this machine really has: thirty
    // frames more on both sides, a digest exchanged on the way.
    try pumpUdp(host_session, client_session, @max(host_session.frame, client_session.frame) + 30);
    const shared = @min(host_session.frame, client_session.frame);
    try expect(shared > 60);
    try expect(host_session.net_live.?.driver.?.desync() == null);
    try expect(client_session.net_live.?.driver.?.desync() == null);
    // A session without a live driver refuses the status.
    const other = try Session.open(allocator, std.testing.io, project.root);
    defer other.deinit();
    try std.testing.expectError(error.NotSupported, other.ops().netStatus(allocator));
}

test "state sync live: the client's own player moves at once from its keys, the host's follows, and the client reports its corrections" {
    var project = try sync_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 2 }, 5);
    defer network.destroy();
    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    try host_session.ops().setPlayState(.playing);
    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    try client_session.ops().setPlayState(.playing);
    const options = live_mod.Options{ .model = .state_sync, .expected_players = 2 };
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);
    var left: u32 = 90;
    while (left > 0) : (left -= 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(host_session.net_live.?.isRunning());
    try expect(client_session.net_live.?.isRunning());
    const client_start = Pair.entityX(client_session, "Two");
    const host_start = Pair.entityX(host_session, "Two");

    // The client's keyboard presses right: its own player (slot 2, "Two").
    try client_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    var ticks: u32 = 0;
    while (ticks < 6) : (ticks += 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    // Predicted: the client's copy moved within a few ticks, the host's has
    // not heard of it yet (60 ms each way and a few ticks of buffer).
    try expect(Pair.entityX(client_session, "Two") > client_start + 0.1);
    try expect(Pair.entityX(host_session, "Two") < host_start + 0.05);
    left = 120;
    while (left > 0) : (left -= 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(Pair.entityX(host_session, "Two") > host_start + 2);

    const status = try client_session.net_live.?.status(allocator);
    defer Session.freeNetStatus(allocator, status);
    try std.testing.expectEqualStrings("state_sync", status.model);
    try expect(status.snapshots > 30);
    try expect(status.corrections > 30);
    try expect(status.correction_max_cm < 10);
    try expect(status.interpolation_ms > 50);
}

test "a joiner that names no sync model plays the host's: rollback, on the host's digest interval, in sync" {
    var pair = try Pair.initWith(
        .{ .latency_ms = 20 },
        .{ .model = .rollback, .expected_players = 2, .digest_interval = 30 },
        .{ .expected_players = 2 },
    );
    defer pair.deinit();
    try expect(pair.client.syncModel() == null);
    try std.testing.expectEqualStrings("the host's model", pair.client.modelText());
    try pair.client_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    pair.frames(120);
    try pair.client_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    pair.frames(30);
    try expect(pair.client.isRunning());
    try expectEqual(@as(?live_mod.Model, .rollback), pair.client.syncModel());
    try expectEqual(live_mod.Model.rollback, pair.client.driver.?.syncModel());
    try expectEqual(@as(u32, 30), pair.client.driver.?.which.rollback.digest_interval);
    try pair.settle();
    try expect(pair.host.driver.?.desync() == null);
    try expect(pair.client.driver.?.desync() == null);
    try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    const status = try pair.client.status(allocator);
    defer Session.freeNetStatus(allocator, status);
    try std.testing.expectEqualStrings("rollback", status.model);
}

test "a joiner that names no sync model plays the host's lockstep, on the host's delay and digest interval" {
    // The joiner asked for its own delay and kept the default digest
    // interval (60): the host's 5 and 30 are the match's.
    var pair = try Pair.initWith(
        .{ .latency_ms = 20 },
        .{ .model = .lockstep, .expected_players = 2, .digest_interval = 30, .input_delay = 5 },
        .{ .expected_players = 2, .input_delay = 2 },
    );
    defer pair.deinit();
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    pair.frames(120);
    try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    pair.frames(30);
    try pair.settle();
    try expectEqual(@as(?live_mod.Model, .lockstep), pair.client.syncModel());
    try expectEqual(@as(u32, 5), pair.client.driver.?.stats().delay);
    try expectEqual(@as(u32, 30), pair.client.driver.?.which.lockstep.digest_interval);
    try expect(pair.client.driver.?.desync() == null);
    try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
}

test "a joiner that names no sync model plays the host's state sync: its keys move its own body on the host" {
    var project = try sync_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 30 }, 5);
    defer network.destroy();
    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    try host_session.ops().setPlayState(.playing);
    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    try client_session.ops().setPlayState(.playing);
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 2 });
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, .{ .expected_players = 2 });
    var left: u32 = 90;
    while (left > 0) : (left -= 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    const client = client_session.net_live.?;
    try expect(client.isRunning());
    try expectEqual(@as(?live_mod.Model, .state_sync), client.syncModel());
    try expectEqual(live_mod.Model.state_sync, client.driver.?.syncModel());
    const host_start = Pair.entityX(host_session, "Two");
    try client_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    left = 120;
    while (left > 0) : (left -= 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(Pair.entityX(host_session, "Two") > host_start + 2);
    const status = try client.status(allocator);
    defer Session.freeNetStatus(allocator, status);
    try std.testing.expectEqualStrings("state_sync", status.model);
}

test "another zigame version on either side is said in words: a host turns an older joiner away, a joiner hears the host's version" {
    const session_mod = @import("session.zig");
    const channel_mod = @import("channel.zig");
    const transport_mod = @import("transport.zig");
    var project = try test_project.create();
    defer project.deinit();
    // 0 a host, 1 a peer on another protocol, 2 a joiner.
    const network = try sim_network.SimNetwork.create(allocator, 3, .{}, 4);
    defer network.destroy();
    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, .{ .model = .rollback, .expected_players = 2 });
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(2), null, .{ .hub = 1 }, .{ .expected_players = 2 });
    const host = host_session.net_live.?;
    const client = client_session.net_live.?;
    const other = network.transport(1);
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    var answer: [session_mod.other_version_answer_len]u8 = undefined;
    var frame: u32 = 0;
    var hello_from_older: [34]u8 = @splat(0);
    var answered = false;
    while (frame < 30) : (frame += 1) {
        if (frame == 1) {
            // An older zigame's hello to the host.
            std.mem.writeInt(u32, hello_from_older[0..4], channel_mod.magic, .little);
            std.mem.writeInt(u16, hello_from_older[4..6], channel_mod.protocol_version - 1, .little);
            std.mem.writeInt(u64, hello_from_older[8..16], host.net.game_id, .little);
            hello_from_older[24] = 1;
            hello_from_older[25] = @backingInt(session_mod.Kind.hello);
            std.mem.writeInt(u16, hello_from_older[30..32], 2, .little);
            hello_from_older[32] = 1;
            try other.send(.{ .hub = 0 }, &hello_from_older);
        }
        // The peer at 1 answers the joiner as a newer zigame's host would.
        while (other.receive(&buffer)) |datagram| {
            if (!datagram.from.eql(.{ .hub = 2 })) continue;
            const reply = session_mod.answerOtherVersion(&answer, datagram.bytes, client.net.game_id, channel_mod.protocol_version + 1) orelse continue;
            try other.send(.{ .hub = 2 }, reply);
            answered = true;
        }
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(answered);
    var expected: [96]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "the host runs another version of zigame (network protocol {d}, this one {d})", .{ channel_mod.protocol_version + 1, channel_mod.protocol_version }), client.noteText());
    try expect(client.refused and client.stopped);
    try std.testing.expectEqualStrings("turned away a joiner on another zigame version", host.noteText());
    try expectEqual(@as(u8, 1), host.net.playerCount());
}
