//! The live driver on two real Sessions: a host and a client over the
//! simulated network start when both are in, tick from their own keyboards
//! (slot 1's snapshot on each machine, sent as the assigned slot's frame),
//! stay in sync, and stop when one leaves; the same over real UDP sockets.
const std = @import("std");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const test_project = @import("test_project.zig");
const sync_project = @import("state_sync_test_project.zig");
const udp_mod = @import("udp.zig");
const ops_mod = @import("../ops/ops.zig");
const net_ops = @import("../ops/net_ops.zig");
const manifest_mod = @import("../project/manifest.zig");
const components = @import("../components/mod.zig");
const session_mod = @import("session.zig");
const channel_mod = @import("channel.zig");
const transport_mod = @import("transport.zig");
const about_mod = @import("about.zig");
const About = about_mod.About;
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

    /// Bring both machines to the same tick of the match with every frame in
    /// flight taken: the one behind runs alone until it catches up, then both
    /// pump the wire (and any rollback it brings) without running a tick.
    fn settle(self: *Pair) !void {
        const host = &self.host.driver.?;
        const client = &self.client.driver.?;
        var rounds: u32 = 0;
        while (rounds < 2000) : (rounds += 1) {
            if (host.nextTick() < client.nextTick()) {
                _ = self.host_session.advance(1.0 / 60.0);
            } else if (client.nextTick() < host.nextTick()) {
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
        try expectEqual(host.nextTick(), client.nextTick());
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

test "a rollback match that comes to a tick it cannot save plays on, and its status says why until it ends" {
    var pair = try Pair.init(.rollback, .{ .latency_ms = 20 });
    defer pair.deinit();
    pair.frames(60);
    try expect(pair.host.isRunning() and pair.client.isRunning());
    try expect(std.mem.indexOf(u8, pair.host.noteText(), "playing") != null);

    // More bodies than the memory they go back in has room for.
    for ([_]*Session{ pair.host_session, pair.client_session }) |session| session.physics.?.rewind.?.block.spilled = true;
    const frame = pair.host_session.frame;
    pair.frames(60);
    try expect(pair.host_session.frame > frame + 40);
    for ([_]*Live{ pair.host, pair.client }) |live| {
        const status = try live.status(allocator);
        defer Session.freeNetStatus(allocator, status);
        try expect(std.mem.indexOf(u8, status.note, "the physics simulation outgrew") != null);
        try expect(std.mem.indexOf(u8, status.note, "state_sync") != null);
    }
    // That is for whoever makes the game: its own screen says what a player can use.
    for ([_]*Session{ pair.host_session, pair.client_session }) |session| {
        try expect(std.mem.startsWith(u8, net_ops.scriptNetInfo(session).note, "playing"));
    }

    pair.client_session.netLeave();
    pair.frames(30);
    try expect(std.mem.indexOf(u8, pair.host.noteText(), "left") != null);
}

test "a match with more rooms than the host keeps apart plays on, and its status says so for as long as it is so" {
    var pair = try Pair.init(.state_sync, .{ .latency_ms = 20 });
    defer pair.deinit();
    pair.frames(60);
    try expect(std.mem.indexOf(u8, pair.host.noteText(), "playing") != null);

    // A dungeon the game makes while it plays, which no check has seen.
    const world = &pair.host_session.world;
    const first = try world.createEntity();
    try world.setComponent(first, components.Room, .{});
    for (1..@import("rooms.zig").max_rooms + 1) |index| {
        const room = try world.createEntity();
        try world.setComponent(room, Transform, .{ .position = .{ @floatFromInt(index * 20), 0, 0, 0 } });
        try world.setComponent(room, components.Room, .{});
    }
    const frame = pair.host_session.frame;
    pair.frames(30);
    try expect(pair.host_session.frame > frame + 20);
    {
        const status = try pair.host.status(allocator);
        defer Session.freeNetStatus(allocator, status);
        try expect(std.mem.indexOf(u8, status.note, "more than 256 Rooms") != null);
    }
    world.destroyEntity(first);
    pair.frames(30);
    const status = try pair.host.status(allocator);
    defer Session.freeNetStatus(allocator, status);
    try expect(std.mem.indexOf(u8, status.note, "playing") != null);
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

test "in a rollback match a screen that follows what the scripts keep is up where it belongs, whatever was guessed" {
    for ([_]bool{ false, true }) |over| {
        var pair = try Pair.withMenus(.rollback, .{ .latency_ms = 80 });
        defer pair.deinit();
        const root = std.Io.Dir.cwd().openDir(std.testing.io, pair.project.root, .{}) catch return error.TestUnexpectedResult;
        defer root.close(std.testing.io);
        // It stops nothing and takes no keys (docs/NETWORKING.md → "A menu in a match").
        try root.writeFile(std.testing.io, .{ .sub_path = "ui/pause.json", .data =
            \\{ "zigame_scene": 1, "entities": [
            \\  { "id": 0, "name": "Result", "parent": null, "components": { "Screen": { "pauses_world": false, "captures_input": false } } } ] }
        });
        // The round is over once the host has held `right` for eight ticks.
        try root.writeFile(std.testing.io, .{ .sub_path = "scripts/round.lua", .data =
            \\local held, over = 0, false
            \\function on_update(self)
            \\  held = zigame.input.player(1).action("right") and held + 1 or 0
            \\  if held == 8 then over = true end
            \\  if over then zigame.ui.show("pause") else zigame.ui.hide("pause") end
            \\end
        });
        const both = [_]*Session{ pair.host_session, pair.client_session };
        for (both) |session| {
            const entity = try session.world.createNamedEntity("Round");
            var script: components.ScriptComponent = .{};
            script.setPath("scripts/round.lua");
            try session.world.setComponent(entity, components.ScriptComponent, script);
        }
        pair.frames(90);
        try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
        pair.frames(7);
        if (!over) try pair.host_session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
        // The client guesses that it is held on: the round is over there, for a while at least.
        var guessed = false;
        for (0..120) |_| {
            pair.frame();
            guessed = guessed or pair.client_session.screens.isShown("pause");
        }
        try expect(guessed and pair.client.driver.?.stats().rollbacks > 0);
        for (both) |session| try expectEqual(over, session.screens.isShown("pause"));
        try expect(pair.host.driver.?.desync() == null and pair.client.driver.?.desync() == null);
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

test "the live log's digest line has no guess in it: both sides of a rollback match show the same one at the same tick" {
    const options = live_mod.Options{ .model = .rollback, .expected_players = 2, .digest_interval = 60, .input_delay = 1 };
    var pair = try Pair.initWith(.{ .latency_ms = 80 }, options, options);
    defer pair.deinit();
    // The host turns about all the time: the client's newest ticks stand on a wrong guess, that of the line too.
    var frame: u32 = 0;
    while (pair.host.last_logged == 0 or pair.client.last_logged == 0) : (frame += 1) {
        if (frame > 2_000) return error.NeverGotThere;
        try pair.turnAbout(1);
    }
    const stats = pair.client.driver.?.stats();
    std.debug.print("\nlive log in rollback: {x:0>16} and {x:0>16} at tick {d}, {d} rollbacks\n", .{ pair.host.logged_digest, pair.client.logged_digest, pair.client.last_logged, stats.rollbacks });
    try expect(stats.rollbacks > 50 and pair.client.driver.?.desync() == null);
    try expectEqual(live_mod.digest_log_ticks, pair.host.last_logged);
    try expectEqual(live_mod.digest_log_ticks, pair.client.last_logged);
    try expectEqual(pair.host.logged_digest, pair.client.logged_digest);
}

test "Stop in the middle of a match leaves it: what still arrives does not touch the scene that is open again" {
    for ([_]live_mod.Model{ .lockstep, .rollback, .state_sync }) |model| {
        var pair = try Pair.init(model, .{ .latency_ms = 80 });
        defer pair.deinit();
        pair.frames(60);
        try expect(pair.host.isRunning() and pair.client.isRunning());
        // The host turns about all the time: the client's newest ticks stand on wrong guesses.
        try pair.turnAbout(60);
        const client = pair.client_session;
        try expectEqual(model == .rollback, client.physics.?.canGoBack());
        try client.ops().setPlayState(.stopped);
        const opened = client.stateDigest();
        try pair.turnAbout(30);
        errdefer std.debug.print("{s}: the client is {s}\n", .{ @tagName(model), @tagName(client.play_state) });
        try expectEqual(opened, client.stateDigest());
        try expect(client.play_state == .stopped and client.net_live == null);
        try expectEqual(@as(u64, 0), client.physics.?.rewindBytes());
        try expect(std.mem.indexOf(u8, pair.host.noteText(), "left") != null);
    }
}

test "Stop closes a match that still waits for its players" {
    var pair = try Pair.init(.lockstep, .{ .latency_ms = 20 });
    defer pair.deinit();
    const host = pair.host_session;
    _ = host.advance(1.0 / 60.0);
    try expect(host.net_live != null and !pair.host.isRunning());
    try host.ops().setPlayState(.stopped);
    _ = host.advance(1.0 / 60.0);
    try expect(host.net_live == null);
}

test "a level the match loads is no Stop: in the editor it waits there until Play is pressed, and goes on" {
    for ([_]live_mod.Model{ .lockstep, .rollback }) |model| {
        var made = try test_project.create();
        {
            errdefer made.deinit();
            const path = try std.fs.path.join(allocator, &.{ made.root, "scripts/door.lua" });
            defer allocator.free(path);
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data =
                \\local ticks = 0
                \\function on_update(self)
                \\  ticks = ticks + 1
                \\  if ticks == 40 then zigame.scene.load("scenes/next.json") end
                \\end
            });
            const session = try Session.open(allocator, std.testing.io, made.root);
            defer session.deinit();
            try session.loadDefaultScene();
            const ops = session.ops();
            try ops.saveScene("scenes/next.json");
            _ = try ops.spawn(.{ .name = "Door", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/door.lua\"}}" });
            try ops.saveScene(session.project.defaultScenePath());
        }
        const options = live_mod.Options{ .model = model, .expected_players = 2, .digest_interval = 30 };
        // Its machines only tick, as the editor does: nobody starts the game again after a load.
        var pair = try Pair.initIn(made, .{ .latency_ms = 40 }, options, options);
        defer pair.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(model)});
        const both = [_]*Session{ pair.host_session, pair.client_session };
        try pair.turnAbout(120);
        for (both) |session| {
            try std.testing.expectEqualStrings("scenes/next.json", session.scene_path.?);
            try expect(session.play_state == .stopped and session.net_live != null);
        }
        const waited = pair.host.driver.?.nextTick();
        for (both) |session| try session.ops().setPlayState(.playing);
        try pair.turnAbout(60);
        try pair.settle();
        try expect(pair.host.driver.?.nextTick() > waited + 30);
        try expect(pair.host.driver.?.desync() == null and pair.client.driver.?.desync() == null);
        try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    }
}

test "a join nobody answers says so after ten seconds, and that the host's copy may be the older one" {
    var project = try test_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 4);
    defer network.destroy();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    // Nobody hosts at the other end, which is what a host made with 1.0.0
    // looks like to another version of its game: it answers nothing.
    const client = try Live.join(allocator, std.testing.io, session, network.transport(1), null, .{ .hub = 0 }, .{});
    session.net_live = client;
    var frame: u32 = 0;
    while (frame < 60 * 9) : (frame += 1) {
        _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expectEqual(@as(usize, 0), client.noteText().len);
    while (frame < 60 * 11) : (frame += 1) {
        _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(!client.net.isJoined());
    try std.testing.expectEqualStrings("no answer from the host: it is off, out of reach, or has an older version of the game (ask them to update it)", client.noteText());
}

/// Two copies of one game, each its own project, that meet on a network: what
/// each side's note says once the joiner had its answer.
const TwoCopies = struct {
    host_project: test_project.Created,
    joiner_project: test_project.Created,
    network: *sim_network.SimNetwork,
    host_session: *Session,
    joiner_session: *Session,
    /// Each side as its own game opened it, on today's behaviour.
    keeps_menus: bool = false,

    /// `host_change` and `joiner_change` go over each side's `project.json`.
    fn init(host_change: []const u8, joiner_change: []const u8) !TwoCopies {
        var host_project = try test_project.create();
        errdefer host_project.deinit();
        var joiner_project = try test_project.create();
        errdefer joiner_project.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 4);
        errdefer network.destroy();
        const host_session = try open(host_project.root, host_change);
        errdefer host_session.deinit();
        const joiner_session = try open(joiner_project.root, joiner_change);
        return .{ .host_project = host_project, .joiner_project = joiner_project, .network = network, .host_session = host_session, .joiner_session = joiner_session };
    }

    fn open(root: []const u8, change: []const u8) !*Session {
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const changed = try session.project.manifestWithPatch(allocator, change);
        defer allocator.free(changed);
        try session.project.replaceManifest(changed);
        return session;
    }

    /// Host and join, and play a second of it: long before the no-answer line.
    fn meet(self: *TwoCopies) !void {
        const options = live_mod.Options{ .expected_players = 2 };
        self.host_session.net_live = try Live.host(allocator, std.testing.io, self.host_session, self.network.transport(0), null, options);
        self.joiner_session.net_live = try Live.join(allocator, std.testing.io, self.joiner_session, self.network.transport(1), null, .{ .hub = 0 }, options);
        for ([_]*Session{ self.host_session, self.joiner_session }) |session| session.net_live.?.keeps_menus = self.keeps_menus;
        for (0..60) |_| {
            _ = self.host_session.advance(1.0 / 60.0);
            _ = self.joiner_session.advance(1.0 / 60.0);
            self.network.advanceMicros(16_667);
        }
    }

    fn expectWords(self: *TwoCopies, joiner: []const u8, host: []const u8) !void {
        const live = self.joiner_session.net_live.?;
        try std.testing.expectEqualStrings(joiner, live.noteText());
        try expect(live.refused and live.stopped and !live.net.isJoined());
        try std.testing.expectEqualStrings(host, self.host_session.net_live.?.noteText());
        // The host goes on waiting for the players it expects.
        try expect(!self.host_session.net_live.?.stopped);
        try expectEqual(@as(u8, 1), self.host_session.net_live.?.net.playerCount());
    }

    fn deinit(self: *TwoCopies) void {
        self.host_session.deinit();
        self.joiner_session.deinit();
        self.network.destroy();
        self.host_project.deinit();
        self.joiner_project.deinit();
    }
};

test "two versions of a game that meet: the older one reads update the game, the newer one whom to ask" {
    var copies = try TwoCopies.init("{\"version\":\"1.2.0\"}", "{\"version\":\"1.1.0\"}");
    defer copies.deinit();
    try copies.meet();
    try copies.expectWords(
        "update the game: the host has a newer version (1.2.0; this is 1.1.0)",
        "a player with an older version of the game (1.1.0; this is 1.2.0) could not join: ask them to update it",
    );
}

/// What a script reads: `call` of `zigame.net`, which the console has too.
fn expectScriptReads(session: *Session, call: []const u8, expected: []const u8) !void {
    for ([_][]const u8{ "zigame.net", "net" }) |api_name| {
        const line = try std.fmt.allocPrint(allocator, "{s}.{s}()", .{ api_name, call });
        defer allocator.free(line);
        const answer = try session.ops().eval(allocator, .{ .source = line, .allow_writes = api_name.len > 3 });
        defer Session.freeEvalResult(allocator, answer);
        try std.testing.expectEqualStrings("", answer.err);
        try std.testing.expectEqualStrings(expected, answer.value);
    }
}

test "a script reads how a refused join stands and the words for its player, on both sides, and leaves it" {
    var copies = try TwoCopies.init("{\"version\":\"1.2.0\"}", "{\"version\":\"1.1.0\"}");
    defer copies.deinit();
    try expectScriptReads(copies.joiner_session, "state", "\"offline\"");
    try expectScriptReads(copies.joiner_session, "note", "nil");
    try copies.meet();
    try expectScriptReads(copies.joiner_session, "state", "\"refused\"");
    try expectScriptReads(copies.joiner_session, "note", "\"update the game: the host has a newer version (1.2.0; this is 1.1.0)\"");
    // The host still waits for the player it expects, and knows whom to tell.
    try expectScriptReads(copies.host_session, "state", "\"waiting\"");
    try expectScriptReads(copies.host_session, "note", "\"a player with an older version of the game (1.1.0; this is 1.2.0) could not join: ask them to update it\"");
    // Until it leaves, another join is refused as one is live already.
    const left = try copies.joiner_session.ops().eval(allocator, .{ .source = "zigame.net.leave()", .allow_writes = true });
    defer Session.freeEvalResult(allocator, left);
    try std.testing.expectEqualStrings("", left.err);
    _ = copies.joiner_session.advance(1.0 / 60.0);
    try expectScriptReads(copies.joiner_session, "state", "\"offline\"");
    try expectScriptReads(copies.joiner_session, "note", "nil");
}

test "a script reads a match from the join to its end" {
    var pair = try Pair.init(.lockstep, .{ .latency_ms = 100 });
    defer pair.deinit();
    try expectScriptReads(pair.client_session, "state", "\"joining\"");
    try expectScriptReads(pair.host_session, "state", "\"waiting\"");
    var frames: usize = 0;
    while (!pair.client.net.isJoined()) : (frames += 1) {
        try expect(frames < 600);
        pair.frame();
    }
    // In, and the host has not said start yet.
    if (!pair.client.running) try expectScriptReads(pair.client_session, "state", "\"waiting\"");
    pair.frames(120);
    try expectScriptReads(pair.client_session, "state", "\"playing\"");
    try expectScriptReads(pair.host_session, "state", "\"playing\"");
    pair.client_session.netLeave();
    pair.frames(30);
    try expectScriptReads(pair.client_session, "state", "\"offline\"");
    try expectScriptReads(pair.host_session, "state", "\"stopped\"");
    try expectScriptReads(pair.host_session, "note", "\"player 2 left\"");
}

/// A menu's script and one of the world's in the scene of `session`: each
/// counts its updates in a variable, and the menu's leaves the match once
/// `leave` is 1, or leaves it and joins again in one go at 2.
const Counters = struct {
    session: *Session,

    fn add(session: *Session) !Counters {
        try writeFile(session.project.root, "scripts/menu.lua",
            \\function on_update(self, dt)
            \\  zigame.vars.set("menu", zigame.vars.get("menu") + 1)
            \\  zigame.vars.set("state", zigame.net.state())
            \\  local leave = zigame.vars.get("leave")
            \\  if leave >= 1 then zigame.net.leave() end
            \\  if leave == 2 then zigame.vars.set("again", tostring(zigame.net.join("127.0.0.1:9"))) end
            \\  zigame.vars.set("leave", 0)
            \\end
        );
        try writeFile(session.project.root, "scripts/world.lua",
            \\function on_update(self, dt)
            \\  zigame.vars.set("world", zigame.vars.get("world") + 1)
            \\end
        );
        var vars: components.Variables = .{};
        for ([_][]const u8{ "menu", "world", "leave" }) |name| _ = vars.declare(name).?;
        for ([_][]const u8{ "state", "again" }) |name| vars.declare(name).?.kind = .text;
        for ([_][]const u8{ "scripts/menu.lua", "scripts/world.lua" }, 0..) |path, index| {
            const entity = try session.world.createNamedEntity(std.fs.path.basename(path));
            var script: components.ScriptComponent = .{ .runs_while_paused = index == 0 };
            script.setPath(path);
            try session.world.setComponent(entity, components.ScriptComponent, script);
            if (index == 0) try session.world.setComponent(entity, components.Variables, vars);
        }
        return .{ .session = session };
    }

    fn writeFile(root: []const u8, relative: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ root, relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |folder| try std.Io.Dir.cwd().createDirPath(std.testing.io, folder);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
    }

    fn read(self: Counters, name: []const u8) !f64 {
        const answer = try self.session.ops().eval(allocator, .{ .source = name });
        defer Session.freeEvalResult(allocator, answer);
        return std.fmt.parseFloat(f64, answer.value);
    }

    fn expectText(self: Counters, name: []const u8, expected: []const u8) !void {
        const answer = try self.session.ops().eval(allocator, .{ .source = name });
        defer Session.freeEvalResult(allocator, answer);
        try std.testing.expectEqualStrings(expected, answer.value);
    }

    fn leave(self: Counters, how: enum { @"1", @"2" }) !void {
        const source = switch (how) {
            inline else => |number| "zigame.vars.set(\"leave\", " ++ @tagName(number) ++ ")",
        };
        const answer = try self.session.ops().eval(allocator, .{ .source = source, .allow_writes = true });
        Session.freeEvalResult(allocator, answer);
    }
};

test "a game that opened its own match keeps its menus while it does not run: the world waits, and goes on once it is left" {
    var copies = try TwoCopies.init("{\"version\":\"1.2.0\"}", "{\"version\":\"1.1.0\"}");
    defer copies.deinit();
    copies.keeps_menus = true;
    const host = try Counters.add(copies.host_session);
    const joiner = try Counters.add(copies.joiner_session);
    for ([_]*Session{ copies.host_session, copies.joiner_session }) |session| {
        try session.ops().setPlayState(.playing);
        for (0..10) |_| _ = session.advance(1.0 / 60.0);
    }
    const before = Pair.entityX(copies.joiner_session, "One");
    try expectEqual(10, try joiner.read("vars.world"));
    try copies.meet();
    for ([_]Counters{ host, joiner }, [_][]const u8{ "\"waiting\"", "\"refused\"" }) |side, state| {
        try expectEqual(10, try side.read("vars.world"));
        try expectEqual(70, try side.read("vars.menu"));
        try side.expectText("vars.state", state);
    }
    try expectEqual(before, Pair.entityX(copies.joiner_session, "One"));

    // The menu leaves it, and the game goes on where it was.
    try joiner.leave(.@"1");
    for (0..11) |_| _ = copies.joiner_session.advance(1.0 / 60.0);
    try expect(copies.joiner_session.net_live == null);
    try expectEqual(20, try joiner.read("vars.world"));
}

test "behaviour online_menus: a game of 1.0.0 stands still while its own match does not run, as it did, and its menus go on once that is on" {
    if (!udp_mod.available) return error.SkipZigTest;
    for ([_][]const u8{
        "{\"engine\":\"1.0.0\"}",
        "{\"engine\":\"1.0.0\",\"behaviour\":{\"online_menus\":true}}",
        "{\"engine\":\"" ++ manifest_mod.engine_version ++ "\"}",
    }, [_]bool{ false, true, true }) |manifest, goes_on| {
        var project = try test_project.create();
        defer project.deinit();
        const session = try TwoCopies.open(project.root, manifest);
        defer session.deinit();
        const counters = try Counters.add(session);
        // The person's own play: only there may a game open the network. The
        // address is this machine's, and nobody answers there.
        session.interactive_play = true;
        try session.ops().setPlayState(.playing);
        _ = session.advance(1.0 / 60.0);
        try expect(net_ops.scriptNetJoin(session, "127.0.0.1:9", ""));
        const first = session.net_live.?;
        // A menu answers at the person's speed, whatever the game's is.
        session.time_scale = 0.25;
        for (0..20) |_| _ = session.advance(1.0 / 60.0);
        try expect(!first.isRunning());
        try expectEqual(@as(f64, if (goes_on) 21 else 1), try counters.read("vars.menu"));
        try expectEqual(1, try counters.read("vars.world"));
        try expectEqual(@as(u64, if (goes_on) 21 else 1), session.frame);
        if (!goes_on) continue;

        // "Try again" leaves the match and joins again in one go.
        try counters.leave(.@"2");
        for (0..5) |_| _ = session.advance(1.0 / 60.0);
        try counters.expectText("vars.again", "\"true\"");
        try expect(session.net_live != null and !session.net_live.?.isRunning());
        try expectEqual(26, try counters.read("vars.menu"));
        try expectEqual(1, try counters.read("vars.world"));
    }
}

test "a match that a command opened holds the whole game until it runs, as it always did" {
    var copies = try TwoCopies.init("{\"version\":\"1.2.0\"}", "{\"version\":\"1.1.0\"}");
    defer copies.deinit();
    const joiner = try Counters.add(copies.joiner_session);
    try copies.joiner_session.ops().setPlayState(.playing);
    _ = copies.joiner_session.advance(1.0 / 60.0);
    const frame = copies.joiner_session.frame;
    try copies.meet();
    try expect(copies.joiner_session.net_live.?.refused);
    try expectEqual(frame, copies.joiner_session.frame);
    try expectEqual(1, try joiner.read("vars.menu"));
}

test "a match the game opened starts in step although its menus went on while it waited, and one that is over lets them answer" {
    for ([_]live_mod.Model{ .lockstep, .rollback }) |model| {
        var pair = try Pair.init(model, .{ .latency_ms = 100 });
        defer pair.deinit();
        pair.host.keeps_menus = true;
        pair.client.keeps_menus = true;
        // The host waited longer than the one who joins.
        for (0..30) |_| _ = pair.host_session.advance(1.0 / 60.0);
        pair.frames(240);
        try expect(pair.host.isRunning() and pair.client.isRunning());
        try expect(pair.host_session.frame > pair.client_session.frame + 20);
        try pair.settle();
        try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
        try expect(pair.host.driver.?.desync() == null);

        // The other player leaves: this world stays as it was, and the keyboard is the menu's.
        pair.client_session.netLeave();
        pair.frames(30);
        try expect(pair.host.stopped);
        const digest = pair.host_session.stateDigest();
        const frame = pair.host_session.frame;
        pair.frames(10);
        try expectEqual(frame + 10, pair.host_session.frame);
        try expectEqual(digest, pair.host_session.stateDigest());
        try expect(pair.host_session.input_source == .local);
    }
}

test "the same the other way round: a newer copy joins an older host" {
    var copies = try TwoCopies.init("{\"version\":\"1.1.0\"}", "{\"version\":\"1.2.0\"}");
    defer copies.deinit();
    try copies.meet();
    try copies.expectWords(
        "the host has an older version of the game (1.1.0; this is 1.2.0): ask them to update it",
        "update the game: a player with a newer version (1.2.0; this is 1.1.0) could not join",
    );
}

test "two copies of the same version that are not the same are told so at once, and another name is another game" {
    var copies = try TwoCopies.init("{}", "{}");
    defer copies.deinit();
    // The other copy's scene has one more entity.
    _ = try copies.joiner_session.ops().spawn(.{ .name = "Extra", .components_json = "{}" });
    try copies.joiner_session.ops().saveScene(copies.joiner_session.project.defaultScenePath());
    try copies.meet();
    try copies.expectWords(
        "the host's copy of the game is not the same as this one: update the game on both sides",
        "a player whose copy of the game is not the same as this one could not join: update the game on both sides",
    );

    var named = try TwoCopies.init("{\"version\":\"1.2.0\"}", "{\"version\":\"1.1.0\",\"name\":\"Farm\"}");
    defer named.deinit();
    try named.meet();
    try named.expectWords(
        "the host plays another game, or a newer version of this one (1.2.0; this is 1.1.0)",
        "a player of another game, or of an older version of this one (1.1.0; this is 1.2.0), could not join",
    );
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

/// The first packet of a joiner on another protocol: a hello, with what its
/// copy says of itself at the end.
fn helloOn(out: *[34 + about_mod.max_len]u8, protocol: u16, game_id: u64, said: *const About) []const u8 {
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], channel_mod.magic, .little);
    std.mem.writeInt(u16, out[4..6], protocol, .little);
    std.mem.writeInt(u64, out[8..16], game_id, .little);
    out[24] = 1;
    out[25] = @backingInt(session_mod.Kind.hello);
    var room: [about_mod.max_len]u8 = undefined;
    const text = said.write(&room);
    std.mem.writeInt(u16, out[30..32], @intCast(2 + text.len), .little);
    out[32] = 1;
    @memcpy(out[34..][0..text.len], text);
    return out[0 .. 34 + text.len];
}

test "a host hears of a joiner it turned away once an address, and of no two within seconds" {
    var project = try test_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 40, .{}, 4);
    defer network.destroy();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    session.net_live = try Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .expected_players = 2 });
    const host = session.net_live.?;
    const Stranger = struct {
        /// Say hello from endpoint `from` on zigame `9.<minor>.<patch>`.
        fn hello(wire: *sim_network.SimNetwork, game_id: u64, from: u16, minor: u16, patch: usize) !void {
            var version: [16]u8 = undefined;
            const said: About = .{ .engine = .of(try std.fmt.bufPrint(&version, "9.{d}.{d}", .{ minor, patch })) };
            var room: [34 + about_mod.max_len]u8 = undefined;
            try wire.transport(from).send(.{ .hub = 0 }, helloOn(&room, channel_mod.protocol_version + 1, game_id, &said));
        }

        fn words(comptime version: []const u8) []const u8 {
            return "update the game: a player with a newer version (made with zigame " ++ version ++ "; this one with " ++ @import("../version.zig").engine ++ ") could not join";
        }
    };
    const game_id = host.net.game_id;
    // Hundreds from one address, each with a version of its own: the first.
    for (0..300) |count| {
        try Stranger.hello(network, game_id, 1, 0, count);
        if (count % 10 == 9) _ = session.advance(1.0 / 60.0);
    }
    try std.testing.expectEqualStrings(Stranger.words("9.0.0"), host.noteText());
    // As many addresses as there are, in the same second.
    for (2..40) |from| try Stranger.hello(network, game_id, @intCast(from), 1, 0);
    _ = session.advance(1.0 / 60.0);
    try std.testing.expectEqualStrings(Stranger.words("9.0.0"), host.noteText());
    // Seconds later one of them comes again, and is heard of…
    _ = session.advance(6);
    try Stranger.hello(network, game_id, 2, 2, 0);
    _ = session.advance(1.0 / 60.0);
    try std.testing.expectEqualStrings(Stranger.words("9.2.0"), host.noteText());
    // …and the first one is not, until it has been away for a while.
    _ = session.advance(6);
    try Stranger.hello(network, game_id, 1, 3, 0);
    _ = session.advance(1.0 / 60.0);
    try std.testing.expectEqualStrings(Stranger.words("9.2.0"), host.noteText());
    _ = session.advance(10 * 60);
    try Stranger.hello(network, game_id, 1, 4, 0);
    _ = session.advance(1.0 / 60.0);
    try std.testing.expectEqualStrings(Stranger.words("9.4.0"), host.noteText());
    // Every hello had its answer all the same.
    try expectEqual(@as(u64, 300 + 38 + 3), host.net.stats.packets_sent);
}

test "another network protocol on either side is said in words, never by its number" {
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
    var answer: [session_mod.other_answer_len]u8 = undefined;
    const next_zigame: About = .{ .engine = .of("9.0.0") };
    var frame: u32 = 0;
    var room: [34 + about_mod.max_len]u8 = undefined;
    var answered = false;
    while (frame < 30) : (frame += 1) {
        // An older zigame's hello to the host.
        if (frame == 1) try other.send(.{ .hub = 0 }, helloOn(&room, channel_mod.protocol_version - 1, host.net.game_id, &.{}));
        // The peer at 1 answers the joiner as a newer zigame's host would.
        while (other.receive(&buffer)) |datagram| {
            if (!datagram.from.eql(.{ .hub = 2 })) continue;
            const reply = session_mod.answerOther(&answer, datagram.bytes, client.net.game_id, channel_mod.protocol_version + 1, &next_zigame) orelse continue;
            try other.send(.{ .hub = 2 }, reply.bytes);
            answered = true;
        }
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(answered);
    try std.testing.expectEqualStrings("update the game: the host has a newer version (made with zigame 9.0.0; this one with " ++ @import("../version.zig").engine ++ ")", client.noteText());
    try expect(client.refused and client.stopped);
    try std.testing.expectEqualStrings("a player with an older version of the game could not join: ask them to update it", host.noteText());
    try expectEqual(@as(u8, 1), host.net.playerCount());
}

test "two that play on two zigames play together, and a desync then says so" {
    var pair = try Pair.init(.lockstep, .{ .latency_ms = 10 });
    defer pair.deinit();
    // The joiner's program is an older one: the same game, another zigame.
    pair.client.net.about.engine = .of("1.0.9");
    pair.frames(120);
    try expect(pair.host.isRunning() and pair.client.isRunning());
    try expect(pair.host.driver.?.desync() == null);
    // Something plays out differently on it.
    const mover = pair.client_session.findEntityByName("One") orelse return error.NoPlayer;
    pair.client_session.world.getComponentMut(mover, Transform).?.position[0] += 5;
    pair.frames(240);
    try expect(pair.host.driver.?.desync() != null);
    const ends = ": this side runs zigame " ++ @import("../version.zig").engine ++ " and another one 1.0.9: update the older one";
    try expect(std.mem.startsWith(u8, pair.host.noteText(), "desync at tick "));
    try expect(std.mem.endsWith(u8, pair.host.noteText(), ends));
}

/// Ten seconds in which `halted` waits for its graphics driver, by a clock of its
/// own, and the other machine plays on.
fn halt(pair: *Pair, halted: *Session) void {
    const other = if (halted == pair.host_session) pair.client_session else pair.host_session;
    var real_ms: u64 = 5_000_000;
    for (0..600) |_| {
        _ = other.advance(1.0 / 60.0);
        for (0..3) |_| {
            real_ms += 5;
            halted.net_live.?.stillHere(real_ms);
        }
        pair.network.advanceMicros(16_667);
    }
}

test "a frame that waits ten seconds for its driver throws nobody out of the match, on the host's machine or another's" {
    for ([_]live_mod.Model{ .lockstep, .rollback, .state_sync }) |model| for ([_]bool{ true, false }) |host_halts| {
        errdefer std.debug.print("{s}, the {s} halts\n", .{ @tagName(model), if (host_halts) "host" else "client" });
        var pair = try Pair.init(model, .{ .latency_ms = 40, .jitter_ms = 5, .loss_percent = 2 });
        defer pair.deinit();
        pair.frames(120);
        try expect(pair.host.isRunning() and pair.client.isRunning());
        const halted = if (host_halts) pair.host_session else pair.client_session;
        const live = halted.net_live.?;
        const frame, const clock, const digest = .{ halted.frame, live.netNow(), halted.stateDigest() };
        const packets, const rtt = .{ live.net.peers.items[0].channel.stats.packets_sent, live.net.worstRttMs() };
        halt(&pair, halted);
        // It said so four times a second, and did nothing else.
        const said = live.net.peers.items[0].channel.stats.packets_sent - packets;
        try expect(said >= 30 and said <= 40);
        try expectEqual(frame, halted.frame);
        try expectEqual(clock, live.netNow());
        try expectEqual(digest, halted.stateDigest());

        // The frame after it is told of a quarter second, the most that a game's
        // window tells any. The line is no slower for that.
        _ = halted.advance(0.25);
        pair.frames(6);
        const after = live.net.worstRttMs();
        std.debug.print("{s}, the {s} halts: {d} signs, a round trip of {d:.0} ms before and {d:.0} ms after\n", .{ @tagName(model), if (host_halts) "host" else "client", said, rtt, after });
        try expect(after < rtt + 60);
        pair.frames(120);
        for ([_]*Live{ pair.host, pair.client }) |side| {
            try expect(side.isRunning());
            try expectEqual(@as(usize, 1), side.net.peers.items.len);
        }
        try expect(halted.frame > frame + 60);
        if (model == .state_sync) continue;
        try pair.settle();
        try expect(pair.host.driver.?.desync() == null and pair.client.driver.?.desync() == null);
        try expectEqual(pair.host_session.stateDigest(), pair.client_session.stateDigest());
    };
}

test "who joins and waits ten seconds for its driver before it has read the welcome is in the match after" {
    var pair = try Pair.init(.state_sync, .{ .latency_ms = 40 });
    defer pair.deinit();
    pair.frames(1);
    try expect(pair.client.net.joining and !pair.client.net.isJoined());
    halt(&pair, pair.client_session);
    pair.frames(60);
    try expect(pair.host.isRunning() and pair.client.isRunning());
    try expectEqual(@as(u8, 2), pair.client.net.local_slot);
}

test "a driver that is never done holds nobody for ever: after a minute the others drop that player" {
    for ([_]live_mod.Model{ .lockstep, .state_sync }) |model| {
        errdefer std.debug.print("{s}\n", .{@tagName(model)});
        var pair = try Pair.init(model, .{ .latency_ms = 40 });
        defer pair.deinit();
        pair.frames(120);
        try expect(pair.host.isRunning() and pair.client.isRunning());
        const live = pair.client_session.net_live.?;
        // Three quarters of a minute are no reason to, and a halt after a frame
        // counts from its own beginning.
        var real_ms: u64 = 5_000_000;
        var seconds: usize = 0;
        for ([_]usize{ 45, 45, 120 }) |waits| {
            _ = pair.client_session.advance(0.05);
            for (0..waits) |_| {
                for (0..60) |step| {
                    _ = pair.host_session.advance(1.0 / 60.0);
                    if (step % 4 == 0) live.stillHere(real_ms + step * 16);
                    pair.network.advanceMicros(16_667);
                }
                real_ms += 1000;
                seconds += 1;
                if (pair.host.net.peers.items.len == 0) break;
            }
        }
        std.debug.print("{s}: dropped after {d} s in all\n", .{ @tagName(model), seconds });
        try expect(seconds >= 90 + 60 and seconds <= 90 + 70);
        try expectEqual(@as(usize, 0), pair.host.net.peers.items.len);
    }
}
