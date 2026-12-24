//! The pre-release review's networking findings (N1-N9), one fail-first test
//! each: who may open the network, and the wire since the last review.
//! Nothing here touches a real network: the doors that would open a socket
//! are asked to and must refuse, and every wire is the simulated one.
const std = @import("std");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const test_project = @import("test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const net_ops = @import("../ops/net_ops.zig");
const components = @import("../components/mod.zig");
const api_mod = @import("../ops/api.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");

const Live = live_mod.Live;
const Session = ops_mod.Session;
const NetRequest = components.reactions.NetRequest;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

fn writeTestFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

// ─── N1: a game opens the network only in the person's own play ────────────

test "review_net_n1_reaction: a join_game row in a headless session opens no socket" {
    var project = try test_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    // A stranger's row, `{"do":"join_game","target":"127.0.0.1:9"}`, fired in
    // a headless session (a test, `zigame mcp`, a play test): loopback here,
    // any host:port in the wild.
    net_ops.performNetRequest(session, NetRequest.init(.join, "127.0.0.1:9", ""));
    try expect(session.net_live == null);
    net_ops.performNetRequest(session, NetRequest.init(.host, "0", ""));
    try expect(session.net_live == null);
}

test "review_net_n1_script: zigame.net.join in a headless session answers false and opens nothing" {
    var project = try test_project.create();
    defer project.deinit();
    try writeTestFile(project.root, "scripts/net_open.lua",
        \\function on_start(self)
        \\  zigame.vars.set("joined", tostring(zigame.net.join("127.0.0.1:9")))
        \\end
    );
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const opener = try session.world.createNamedEntity("Opener");
    var script = components.ScriptComponent{};
    script.setPath("scripts/net_open.lua");
    try session.world.setComponent(opener, components.ScriptComponent, script);
    var vars = components.Variables{};
    vars.declare("joined").?.kind = .text;
    try session.world.setComponent(opener, components.Variables, vars);
    try session.ops().setPlayState(.playing);
    _ = session.advance(1.0 / 60.0);
    try expect(session.net_live == null);
    const answer = try session.ops().eval(allocator, .{ .source = "vars.joined" });
    defer Session.freeEvalResult(allocator, answer);
    try expectEqualStrings("\"false\"", answer.value);
}

test "review_net_n1_host_model: a join_game row and zigame.net.join that name no model ask for none, and play the host's" {
    var project = try test_project.create();
    defer project.deinit();
    try writeTestFile(project.root, "scripts/net_join.lua",
        \\function on_start(self)
        \\  zigame.net.join("127.0.0.1:9")
        \\end
    );
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    // The agent's run: a request is kept for the person's yes, opening nothing,
    // so what it would open can be read.
    session.agent_run = true;
    net_ops.performNetRequest(session, NetRequest.init(.join, "127.0.0.1:9", ""));
    try expect(session.net_ask.?.options.model == null);
    net_ops.performNetRequest(session, NetRequest.init(.join, "127.0.0.1:9", "rollback"));
    try expectEqual(live_mod.Model.rollback, session.net_ask.?.options.model.?);
    // A name this build does not know: the host's too, never a guess.
    net_ops.performNetRequest(session, NetRequest.init(.join, "127.0.0.1:9", "turns"));
    try expect(session.net_ask.?.options.model == null);
    _ = net_ops.scriptNetJoin(session, "127.0.0.1:9", "state_sync");
    try expectEqual(live_mod.Model.state_sync, session.net_ask.?.options.model.?);
    // `zigame.net.join(address)` with no options.
    const joiner = try session.world.createNamedEntity("Joiner");
    var script = components.ScriptComponent{};
    script.setPath("scripts/net_join.lua");
    try session.world.setComponent(joiner, components.ScriptComponent, script);
    try session.ops().setPlayState(.playing);
    // A play the person begins is theirs (`beginRun`); this one stands in
    // for the agent's.
    session.agent_run = true;
    session.net_ask = null;
    _ = session.advance(1.0 / 60.0);
    try expect(session.net_live == null);
    try expectEqualStrings("127.0.0.1:9", session.net_ask.?.address());
    try expect(session.net_ask.?.options.model == null);
}

test "review_net_n1_gate: only the person's play of a trusted project, never a play test, may open the network" {
    var project = try test_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    // A headless host (a test, `zigame mcp`, a replay, `net_simulate`'s peers).
    try expect(net_ops.gameNetworkRefusal(session) != null);
    // The person's window on a trusted project: allowed (asked only, so no
    // socket opens here).
    session.interactive_play = true;
    try expect(net_ops.gameNetworkRefusal(session) == null);
    // A play test borrowing that same session (`play_test` on the editor's).
    const kept = @import("../ops/gameflow_ops.zig").beginScratch(session);
    try expect(net_ops.gameNetworkRefusal(session) != null);
    @import("../ops/gameflow_ops.zig").endScratch(session, kept);
    try expect(net_ops.gameNetworkRefusal(session) == null);
    // The person's window on a project opened without trusting it: the row
    // and the script are refused, nothing opens.
    session.trusted = false;
    try expect(net_ops.gameNetworkRefusal(session) != null);
    net_ops.performNetRequest(session, NetRequest.init(.join, "127.0.0.1:9", ""));
    try expect(session.net_live == null);
    try expect(!net_ops.scriptNetJoin(session, "127.0.0.1:9", ""));
    try expect(!net_ops.scriptNetHost(session, 0, "", 2, 0));
    try expect(session.net_live == null);
}

// ─── N2: leaving from inside the match's own tick ──────────────────────────

test "review_net_n2_leave_mid_tick: zigame.net.leave() in on_update leaves after the frame, not under it" {
    var project = try test_project.create();
    defer project.deinit();
    try writeTestFile(project.root, "scripts/net_leave.lua",
        \\function on_update(self, dt)
        \\  if zigame.net.is_networked() then zigame.net.leave() end
        \\end
    );
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 4);
    defer network.destroy();
    const options = live_mod.Options{ .model = .lockstep, .expected_players = 2, .digest_interval = 30 };
    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    try host_session.ops().setPlayState(.playing);
    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    const leaver = try client_session.world.createNamedEntity("Leaver");
    var script = components.ScriptComponent{};
    script.setPath("scripts/net_leave.lua");
    try client_session.world.setComponent(leaver, components.ScriptComponent, script);
    try client_session.ops().setPlayState(.playing);
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);
    var frame: u32 = 0;
    while (client_session.net_live != null and frame < 600) : (frame += 1) {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    // The client's script ran inside the match's tick and asked to leave: the
    // session is off the network after that frame, and the game goes on.
    try expect(client_session.net_live == null);
    try expect(client_session.frame > 0);
    _ = client_session.advance(1.0 / 60.0);
}

// ─── N3: a joined peer's flood is held to a bound ───────────────────────────

const session_mod = @import("session.zig");

/// A host and one client on the simulated wire, joined.
const Joined = struct {
    network: *sim_network.SimNetwork,
    host: session_mod.NetSession,
    client: session_mod.NetSession,
    now_ms: u64 = 1,

    fn init(self: *Joined) !void {
        self.now_ms = 1;
        self.network = try sim_network.SimNetwork.create(allocator, 2, .{}, 5);
        self.host = session_mod.NetSession.host(allocator, self.network.transport(0), 77, 4);
        self.client = try session_mod.NetSession.join(allocator, self.network.transport(1), 77, .{ .hub = 0 });
        while (!self.client.isJoined() and self.now_ms < 500) try self.pump();
        try expect(self.client.isJoined());
    }

    fn deinit(self: *Joined) void {
        self.client.deinit();
        self.host.deinit();
        self.network.destroy();
    }

    fn pump(self: *Joined) !void {
        try self.client.update(self.now_ms);
        self.network.advance(1);
        try self.host.update(self.now_ms);
        self.network.advance(1);
        self.now_ms += 1;
    }
};

test "review_net_n3_inbox_cap: a joined peer's flood of custom and edit messages is held to a bound" {
    var pair: Joined = undefined;
    try pair.init();
    defer pair.deinit();
    // 3,000 of each, unreliable, while the host's game never drains them (a
    // lobby with no scripts yet, a scene with no Planet).
    const edit_body: [30]u8 = @splat(0);
    for (0..100) |_| {
        for (0..30) |_| {
            try pair.client.send(1, .custom, &.{ 0, 0, 0 }, false);
            try pair.client.send(1, .edit_world, &edit_body, false);
        }
        try pair.pump();
    }
    const custom_waiting = pair.host.custom_inbox.items.len - pair.host.custom_head;
    const edit_waiting = pair.host.edit_inbox.items.len - pair.host.edit_head;
    std.debug.print("\nN3: custom waiting {d}, edits waiting {d}\n", .{ custom_waiting, edit_waiting });
    try expect(custom_waiting > 0);
    try expect(custom_waiting <= 1024);
    try expect(edit_waiting <= 1024);
}

test "review_net_n3_live_drain: a match with no Planet drops a peer's edits instead of keeping them" {
    var project = try test_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 5);
    defer network.destroy();
    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    try host_session.ops().setPlayState(.playing);
    // A lobby that waits for a third player: nothing would ever read edits.
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 3 });
    var client = try session_mod.NetSession.join(allocator, network.transport(1), host_session.net_live.?.net.game_id, .{ .hub = 0 });
    defer client.deinit();
    var now_ms: u64 = 1;
    while (!client.isJoined() and now_ms < 500) : (now_ms += 1) {
        try client.update(now_ms);
        network.advanceMicros(1000);
        _ = host_session.advance(0.001);
        network.advanceMicros(1000);
    }
    try expect(client.isJoined());
    const edit_body: [30]u8 = @splat(0);
    for (0..20) |_| {
        for (0..30) |_| try client.send(1, .edit_world, &edit_body, false);
        try client.update(now_ms);
        network.advanceMicros(1000);
        _ = host_session.advance(1.0 / 60.0);
        now_ms += 17;
    }
    const net = &host_session.net_live.?.net;
    try expectEqual(@as(usize, 0), net.edit_inbox.items.len - net.edit_head);
}

// ─── N4: one player leaving a drop-in match stops nobody else ──────────────

const sync_project = @import("state_sync_test_project.zig");

test "review_net_n4_drop_in: in a late-join match one client leaving does not stop the others" {
    var project = try sync_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 10 }, 11);
    defer network.destroy();
    var sessions: [3]*Session = undefined;
    var opened: usize = 0;
    defer for (sessions[0..opened]) |session| session.deinit();
    for (&sessions) |*slot| {
        slot.* = try Session.open(allocator, std.testing.io, project.root);
        opened += 1;
        try slot.*.loadDefaultScene();
        try slot.*.ops().setPlayState(.playing);
    }
    // A drop-in host: starts with two, admits a third later, plays on when
    // one leaves (`max_players > expected_players`).
    sessions[0].net_live = try Live.host(allocator, std.testing.io, sessions[0], network.transport(0), null, .{ .model = .state_sync, .expected_players = 2, .max_players = 3 });
    sessions[1].net_live = try Live.join(allocator, std.testing.io, sessions[1], network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
    sessions[2].net_live = try Live.join(allocator, std.testing.io, sessions[2], network.transport(2), null, .{ .hub = 0 }, .{ .model = .state_sync });
    for (0..120) |_| {
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    for (sessions) |session| try expect(session.net_live.?.isRunning());
    // The third player leaves (a clean bye).
    net_ops.leave(sessions[2]);
    for (0..60) |_| {
        _ = sessions[0].advance(1.0 / 60.0);
        _ = sessions[1].advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(sessions[0].net_live.?.isRunning());
    try expect(sessions[1].net_live.?.isRunning());
}

test "review_net_n4_host_game_cap: a host_game row hosts exactly the players it names, no drop-in" {
    const options = net_ops.hostGameOptions("state_sync,2");
    try expectEqual(live_mod.Model.state_sync, options.model.?);
    try expectEqual(@as(u8, 2), options.expected_players);
    try expect(options.max_players <= options.expected_players);
    // No value: state sync for two, still no drop-in.
    const plain = net_ops.hostGameOptions("");
    try expectEqual(@as(u8, 2), plain.expected_players);
    try expect(plain.max_players <= plain.expected_players);
}

// ─── N5: lockstep and rollback edit the world on their own tick ────────────

/// Open `root`'s default scene with a terrain volume and a script that digs
/// it once the match runs, and play.
fn openDigger(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    _ = try session.ops().spawn(.{ .name = "WorldVol", .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"TerrainVolume\":{\"size\":[32,16,32],\"resolution\":8,\"max_height\":4}}" });
    _ = try session.ops().spawn(.{ .name = "Digger", .components_json = "{\"Script\":{\"path\":\"scripts/dig_once.lua\"}}" });
    try session.ops().setPlayState(.playing);
    return session;
}

fn editCount(session: *Session) usize {
    var it = session.procgen.registry.iterator();
    var total: usize = 0;
    while (it.next()) |instance| total += instance.*.world.edits.count();
    return total;
}

test "review_net_n5_lockstep_dig: a dig in a lockstep match is made once on every side, not once per player" {
    var project = try test_project.create();
    defer project.deinit();
    try writeTestFile(project.root, "scripts/dig_once.lua",
        \\local dug = false
        \\function on_update(self, dt)
        \\  if not dug and zigame.net.is_networked() then
        \\    dug = true
        \\    zigame.planet.dig(0, 0, 0, 3)
        \\  end
        \\end
    );
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 5);
    defer network.destroy();
    const options = live_mod.Options{ .model = .lockstep, .expected_players = 2, .digest_interval = 30 };
    const host_session = try openDigger(project.root);
    defer host_session.deinit();
    const client_session = try openDigger(project.root);
    defer client_session.deinit();
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);
    for (0..300) |_| {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(host_session.net_live.?.isRunning());
    // Each side's script dug once, on the same tick: one edit each.
    try expectEqual(@as(usize, 1), editCount(host_session));
    try expectEqual(@as(usize, 1), editCount(client_session));
    try expectEqual(@as(usize, 0), host_session.net_live.?.edits.items.len);
}

test "a dig a script asks for in the frame the other player was heard in throws nobody out of the match" {
    var project = try test_project.create();
    defer project.deinit();
    try writeTestFile(project.root, "scripts/dig_once.lua", "-- Here the test digs.");
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 5);
    defer network.destroy();
    const options = live_mod.Options{ .model = .state_sync, .expected_players = 2 };
    const host_session = try openDigger(project.root);
    defer host_session.deinit();
    const client_session = try openDigger(project.root);
    defer client_session.deinit();
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);
    const sessions = [_]*Session{ host_session, client_session };
    for (0..120) |_| {
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    for (sessions, 1..) |digger, digs| {
        try expect(digger.net_live.?.isRunning());
        const x: f32 = if (digger == host_session) -6 else 6;
        try expect(procgen_ops.scriptEdit(digger, .dig, .{ x, 0, 0 }, 3) != null);
        for (0..60) |_| {
            for (sessions) |session| _ = session.advance(1.0 / 60.0);
            network.advanceMicros(16_667);
        }
        for (sessions) |session| {
            try expect(session.net_live.?.isRunning());
            try expectEqual(digs, editCount(session));
        }
    }
}

// ─── N7, N9a: the edits follow the world that is there now ─────────────────

test "review_net_n7_rebuilt_world: a world rebuilt mid-match gets its edits, not the freed one" {
    var project = try test_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 1, .{}, 13);
    defer network.destroy();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const volume = try session.ops().spawn(.{ .name = "WorldVol", .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"TerrainVolume\":{\"size\":[32,16,32],\"resolution\":8,\"max_height\":4}}" });
    try session.ops().setPlayState(.playing);
    session.net_live = try Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1 });
    for (0..5) |_| _ = session.advance(1.0 / 60.0);
    const live = session.net_live.?;
    try expect(live.editsOf(volume) != null);
    // A new spec: the registry makes a new instance and frees the old one.
    try session.ops().setComponent(.{ .entity = volume, .component = "TerrainVolume", .fields_json = "{\"max_height\":6}" });
    for (0..5) |_| _ = session.advance(1.0 / 60.0);
    const instance = session.procgen.registry.get(volume) orelse return error.TestUnexpectedResult;
    const edits = live.editsOf(volume) orelse return error.TestUnexpectedResult;
    try expect(edits.sink.ctx == @as(*anyopaque, @ptrCast(&instance.world)));
}

test "review_net_n9_primary_world: of several worlds the lowest entity id is the first on every side" {
    var project = try test_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 1, .{}, 14);
    defer network.destroy();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    // Worlds until the hash map's first is not the lowest id: the order two
    // machines with different histories need not share.
    var lowest: ?api_mod.Entity = null;
    var spawned: usize = 0;
    for (0..40) |index| {
        var json: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&json, "{{\"Transform\":{{\"position\":[{d},0,0]}},\"TerrainVolume\":{{\"size\":[16,8,16],\"resolution\":8,\"max_height\":2}}}}", .{@as(i32, @intCast(index)) * 40});
        const entity = try session.ops().spawn(.{ .name = "Vol", .components_json = text });
        if (lowest == null or entity < lowest.?) lowest = entity;
        spawned += 1;
        procgen_ops.syncInstancesForNet(session);
        var it = session.procgen.registry.iterator();
        if (it.next().?.*.entity != lowest.?) break;
    }
    try session.ops().setPlayState(.playing);
    session.net_live = try Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1 });
    for (0..3) |_| _ = session.advance(1.0 / 60.0);
    try expectEqual(spawned, session.procgen.registry.count());
    try expect(spawned < 40);
    const worlds = session.net_live.?.edits.items;
    try expectEqual(spawned, worlds.len);
    try expectEqual(lowest, worlds[0].entity);
    for (worlds[0 .. worlds.len - 1], worlds[1..]) |world, next| try expect(world.entity < next.entity);
}

// ─── Every world of a scene ────────────────────────────────────────────────

/// A side of a match whose scene holds two terrain volumes, a hundred metres apart.
const TwoWorlds = struct {
    session: *Session,
    volumes: [2]api_mod.Entity,

    const places = [2]f32{ 0, 100 };

    fn open(root: []const u8) !TwoWorlds {
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var volumes: [2]api_mod.Entity = undefined;
        for (&volumes, places) |*volume, x| {
            var json: [256]u8 = undefined;
            volume.* = try session.ops().spawn(.{ .name = "Vol", .components_json = try std.fmt.bufPrint(&json, "{{\"Transform\":{{\"position\":[{d},0,0]}},\"TerrainVolume\":{{\"size\":[32,16,32],\"resolution\":8,\"max_height\":4}}}}", .{x}) });
        }
        try session.ops().setPlayState(.playing);
        return .{ .session = session, .volumes = volumes };
    }

    /// What a script's `zigame.planet.dig` in world `index` does.
    fn dig(self: TwoWorlds, index: usize, beside: f32) !void {
        _ = procgen_ops.scriptEdit(self.session, .dig, .{ places[index] + beside, 0, 0 }, 2) orelse return error.NoSuchWorld;
    }

    fn log(self: TwoWorlds, index: usize) ![]const edits_mod.Edit {
        const instance = self.session.procgen.registry.get(self.volumes[index]) orelse return error.NoSuchWorld;
        return instance.world.edits.slice();
    }

    fn expectLogs(self: TwoWorlds, like: TwoWorlds, lengths: [2]usize) !void {
        for (lengths, 0..) |length, index| {
            try expectEqual(length, (try self.log(index)).len);
            try std.testing.expectEqualSlices(edits_mod.Edit, try like.log(index), try self.log(index));
        }
    }

    fn run(network: *sim_network.SimNetwork, sides: []const TwoWorlds, frames: usize) void {
        for (0..frames) |_| {
            for (sides) |side| _ = side.session.advance(1.0 / 60.0);
            network.advanceMicros(16_667);
        }
    }
};

test "review_net_every_world: a dig in any world of a scene reaches every side of a match, and whoever joins later" {
    var project = try test_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 20 }, 17);
    defer network.destroy();
    const options = live_mod.Options{ .model = .state_sync, .expected_players = 2, .max_players = 3 };
    const host = try TwoWorlds.open(project.root);
    defer host.session.deinit();
    const client = try TwoWorlds.open(project.root);
    defer client.session.deinit();
    host.session.net_live = try Live.host(allocator, std.testing.io, host.session, network.transport(0), null, options);
    client.session.net_live = try Live.join(allocator, std.testing.io, client.session, network.transport(1), null, .{ .hub = 0 }, options);
    TwoWorlds.run(network, &.{ host, client }, 120);
    try expect(host.session.net_live.?.isRunning() and client.session.net_live.?.isRunning());

    // Each digs in both. A client's hole is there once the host has ordered it.
    try host.dig(0, 1);
    try host.dig(1, 2);
    try client.dig(0, 3);
    try client.dig(1, 4);
    try client.dig(1, 5);
    try expectEqual(@as(usize, 0), (try client.log(1)).len);
    TwoWorlds.run(network, &.{ host, client }, 60);
    try host.expectLogs(host, .{ 2, 3 });
    try client.expectLogs(host, .{ 2, 3 });

    const late = try TwoWorlds.open(project.root);
    defer late.session.deinit();
    late.session.net_live = try Live.join(allocator, std.testing.io, late.session, network.transport(2), null, .{ .hub = 0 }, options);
    TwoWorlds.run(network, &.{ host, client, late }, 120);
    try late.expectLogs(host, .{ 2, 3 });
    try late.dig(1, 6);
    TwoWorlds.run(network, &.{ host, client, late }, 60);
    for ([_]TwoWorlds{ host, client, late }) |side| try side.expectLogs(host, .{ 2, 4 });
}

// ─── N6: one peer's full window costs no one else an edit or a message ─────

const edit_sync = @import("../procgen/edit_sync.zig");
const edits_mod = @import("../procgen/edits.zig");

/// A world that is only its log (as in `procgen/edit_sync_tests.zig`).
const LogSink = struct {
    log: std.ArrayList(edits_mod.Edit) = .empty,

    fn sink(self: *LogSink) edit_sync.Sink {
        return .{ .ctx = self, .apply = apply, .count = count, .at = at, .cut = cut };
    }
    fn cut(ctx: *anyopaque, left: usize) void {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        self.log.shrinkRetainingCapacity(left);
    }
    fn apply(ctx: *anyopaque, edit: edits_mod.Edit) void {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        self.log.append(allocator, edit) catch {};
    }
    fn count(ctx: *anyopaque) usize {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        return self.log.items.len;
    }
    fn at(ctx: *anyopaque, index: usize) edits_mod.Edit {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        return self.log.items[index];
    }
};

const EditPeer = struct {
    net: session_mod.NetSession,
    world: LogSink = .{},
    sync: edit_sync.EditSync = undefined,

    fn deinit(self: *EditPeer) void {
        self.sync.deinit();
        self.net.deinit();
        self.world.log.deinit(allocator);
    }
};

fn runEdits(network: *sim_network.SimNetwork, peers: []const *EditPeer, now_ms: *u64, milliseconds: u64) !void {
    for (0..milliseconds) |_| {
        now_ms.* += 1;
        network.advance(1);
        for (peers) |peer| try peer.sync.update(now_ms.*);
    }
}

test "review_net_n6_edit_burst: a burst of edits past one window still reaches every client, in order" {
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 20 }, 9);
    defer network.destroy();
    var host = EditPeer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    var first = EditPeer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    first.sync = edit_sync.EditSync.init(allocator, &first.net, 1234, first.world.sink());
    defer first.deinit();
    var second = EditPeer{ .net = try session_mod.NetSession.join(allocator, network.transport(2), 99, network.transport(0).address()) };
    second.sync = edit_sync.EditSync.init(allocator, &second.net, 1234, second.world.sink());
    defer second.deinit();
    const everyone = [_]*EditPeer{ &host, &first, &second };
    var now_ms: u64 = 0;
    while (now_ms < 3000 and !(first.net.isJoined() and second.net.isJoined() and host.net.playerCount() == 3)) {
        try runEdits(network, &everyone, &now_ms, 1);
    }
    try runEdits(network, &everyone, &now_ms, 200);
    // 100 digs in one frame: more than one reliable window (64) per client.
    for (0..100) |index| {
        try host.sync.request(.{ .op = .dig, .shape = .sphere, .center = .{ @floatFromInt(index), 10, 0 }, .radius = 1.5 }, now_ms);
    }
    try runEdits(network, &everyone, &now_ms, 3000);
    try expectEqual(@as(usize, 100), host.world.log.items.len);
    for ([_]*EditPeer{ &first, &second }) |client| {
        try expectEqual(@as(usize, 100), client.world.log.items.len);
        for (client.world.log.items, host.world.log.items) |mine, theirs| try expectEqual(mine.center, theirs.center);
    }
}

test "review_net_n6_broadcast: a full window at one peer does not stop a broadcast to the next" {
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 20 }, 10);
    defer network.destroy();
    var host = session_mod.NetSession.host(allocator, network.transport(0), 99, 4);
    defer host.deinit();
    var first = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address());
    defer first.deinit();
    var second = try session_mod.NetSession.join(allocator, network.transport(2), 99, network.transport(0).address());
    defer second.deinit();
    const nets = [_]*session_mod.NetSession{ &host, &first, &second };
    var now_ms: u64 = 1;
    while (now_ms < 3000 and !(first.isJoined() and second.isJoined())) : (now_ms += 1) {
        network.advance(1);
        for (nets) |net| {
            try net.update(now_ms);
            while (net.nextEvent()) |_| {}
        }
    }
    try expect(first.isJoined() and second.isJoined());
    // Fill the first client's window, then broadcast one custom message.
    const first_id = host.peers.items[0].id;
    var filled: u32 = 0;
    while (true) : (filled += 1) {
        host.send(first_id, .custom, &.{ 0, 0, 1 }, true) catch break;
    }
    try expect(filled > 0);
    host.broadcast(.custom, &.{ 0, 0, 7 }, true) catch {};
    var got = false;
    for (0..200) |_| {
        now_ms += 1;
        network.advance(1);
        for (nets) |net| {
            try net.update(now_ms);
            while (net.nextEvent()) |_| {}
        }
        while (second.nextCustomMessage()) |message| {
            if (message.bytes.len == 3 and message.bytes[2] == 7) got = true;
        }
        while (first.nextCustomMessage()) |_| {}
    }
    try expect(got);
}

// ─── N8: a peer id is never handed out twice at once ───────────────────────

fn pumpNets(network: *sim_network.SimNetwork, nets: []const *session_mod.NetSession, now_ms: *u64) !void {
    now_ms.* += 1;
    network.advance(1);
    for (nets) |net| {
        try net.update(now_ms.*);
        while (net.nextEvent()) |_| {}
    }
}

test "review_net_n8_peer_id: 260 joins and leaves never hand out the id a player still holds" {
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 1 }, 12);
    defer network.destroy();
    var host = session_mod.NetSession.host(allocator, network.transport(0), 99, 4);
    defer host.deinit();
    var keeper = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address());
    defer keeper.deinit();
    var now_ms: u64 = 1;
    while (now_ms < 1000 and !keeper.isJoined()) try pumpNets(network, &.{ &host, &keeper }, &now_ms);
    try expect(keeper.isJoined());
    const kept = keeper.local_id;
    for (0..260) |_| {
        var comer = try session_mod.NetSession.join(allocator, network.transport(2), 99, network.transport(0).address());
        defer comer.deinit();
        var waited: u32 = 0;
        while (waited < 200 and !comer.isJoined()) : (waited += 1) try pumpNets(network, &.{ &host, &keeper, &comer }, &now_ms);
        try expect(comer.isJoined());
        try expect(comer.local_id != kept);
        comer.leave(now_ms);
        waited = 0;
        while (waited < 200 and host.playerCount() > 2) : (waited += 1) try pumpNets(network, &.{ &host, &keeper }, &now_ms);
        try expectEqual(@as(u8, 2), host.playerCount());
    }
    try expect(keeper.isJoined());
}

// ─── N9c: a lobby lists a bounded number of LAN games ──────────────────────

const lan_discovery = @import("lan_discovery.zig");

test "review_net_n9_lobby_cap: a flood of made-up LAN beacons lists a bounded number of games" {
    var table = lan_discovery.LobbyTable.init(allocator);
    defer table.deinit();
    var beacon = lan_discovery.Beacon{ .port = 4242, .players = 1, .max_players = 4 };
    beacon.setName("Flood");
    for (0..5000) |index| {
        beacon.port = @intCast(1000 + index);
        try table.observe("10.0.0.66", beacon, 1_000);
    }
    try expect(table.slice().len <= 64);
    // The flood expires; a real game heard after it is listed.
    beacon.port = 4242;
    try table.observe("192.168.1.10", beacon, 10_000);
    try expectEqual(@as(usize, 1), table.slice().len);
}
