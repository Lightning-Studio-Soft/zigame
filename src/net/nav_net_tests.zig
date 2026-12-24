//! Agents over a network (docs/NAVIGATION.md → "Over a network"), on a wire of
//! 150 ms and 5 % loss: the host walks them and a client draws them where the
//! host had them; a client that was changed moves nothing but its own picture;
//! who joins late sees them where they stand; a player who walks by pointing is
//! predicted by the same walker. In lockstep every peer walks the same crowd on
//! any number of threads, and nothing of it crosses the wire.
const std = @import("std");
const components = @import("../components/mod.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const sync_project = @import("state_sync_test_project.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;
const Live = @import("live.zig").Live;
const Level = @import("../ops/nav_test_support.zig").Level;
const Session = @import("../ops/ops.zig").Session;
const nav_ops = @import("../ops/nav_ops.zig");
const navmesh = @import("../nav/navmesh.zig");

const testing = std.testing;
const allocator = std.testing.allocator;
const Extra = sync_project.Extra;

const wire: sim_network.Conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 };

fn solid(comptime name: []const u8, comptime low: [3]f32, comptime high: [3]f32, comptime motion: []const u8, comptime more: []const u8) Extra {
    return .{ .name = name, .json = std.fmt.comptimePrint("{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"{s}\"}},\"Collider\":{{\"size\":[{d},{d},{d}]}}{s}}}", .{
        (low[0] + high[0]) / 2,
        (low[1] + high[1]) / 2,
        (low[2] + high[2]) / 2,
        motion,
        (high[0] - low[0]) / 2,
        (high[1] - low[1]) / 2,
        (high[2] - low[2]) / 2,
        more,
    }) };
}

/// Somebody with a body and a `NavAgent` who stands at `place`.
fn person(comptime name: []const u8, comptime place: [3]f32, comptime told: []const u8, comptime more: []const u8) Extra {
    return .{ .name = name, .json = std.fmt.comptimePrint("{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"MeshRenderer\":{{\"mesh\":\"capsule\",\"material\":\"gold\"}},\"CharacterBody\":{{}},\"Replicated\":{{}},\"NavAgent\":{{{s}}}{s}}}", .{ place[0], place[1] + 0.95, place[2], told, more }) };
}

/// A wall with a door in it behind where the players start, and two roofs.
const house = [_]Extra{
    solid("WallLeft", .{ -12, 0, 4.9 }, .{ -0.6, 3, 5.1 }, "static", ""),
    solid("WallRight", .{ 0.6, 0, 4.9 }, .{ 12, 3, 5.1 }, "static", ""),
    solid("Leaf", .{ -0.6, 0, 4.95 }, .{ 0.6, 2.2, 5.05 }, "kinematic", ",\"Door\":{},\"Replicated\":{}"),
    solid("RoofLeft", .{ 4, 0, 7 }, .{ 7, 1.5, 10 }, "static", ""),
    solid("RoofRight", .{ 9, 0, 7 }, .{ 12, 1.5, 10 }, "static", ""),
};

const names = [_][]const u8{ "Patrol", "Hunter", "Leaper" };

/// One goes through the door and back, one follows a player, one leaps from
/// roof to roof.
const guards = [_]Extra{
    person("Patrol", .{ -3, 0, 2 }, "\"points\":[{\"position\":[-3,0,2]},{\"position\":[-3,0,9]}],\"wait\":0.5", ""),
    person("Hunter", .{ -6, 0, 9 }, "\"stop_distance\":1.5", ",\"Script\":{\"path\":\"scripts/hunter.lua\"}"),
    person("Leaper", .{ 5.5, 1.5, 8.5 }, "\"points\":[{\"position\":[5.5,1.5,8.5]},{\"position\":[10.5,1.5,8.5]}],\"jump_far\":2.5,\"wait\":0.2", ""),
};

const hunter_script =
    \\function on_start(self)
    \\  zigame.nav.go_to(self, zigame.world.find("Two"))
    \\end
;

fn placeOf(session: *Session, name: []const u8) ?[3]f32 {
    const entity = session.findEntityByName(name) orelse return null;
    const position = (session.world.getComponent(entity, components.Transform) orelse return null).position;
    return .{ position[0], position[1], position[2] };
}

/// How far a place is from the straight line between two others.
fn fromLine(place: [3]f32, start: [3]f32, end: [3]f32) f32 {
    var along: f32 = 0;
    var length: f32 = 0;
    for (place, start, end) |at, from, to| {
        along += (at - from) * (to - from);
        length += (to - from) * (to - from);
    }
    const share = if (length > 0) std.math.clamp(along / length, 0, 1) else 0;
    var apart: f32 = 0;
    for (place, start, end) |at, from, to| {
        const off = at - (from + (to - from) * share);
        apart += off * off;
    }
    return @sqrt(apart);
}

/// What a test sees of a match while it runs.
const Onlooker = struct {
    /// Where the host had each guard after every tick.
    been: [names.len]std.ArrayList([3]f32) = @splat(.empty),
    /// How far a client drew a guard from every place the host had it at lately.
    off: f32 = 0,
    /// The same at the end of the match.
    off_at_last: f32 = 0,
    looked: u32 = 0,
    /// Frames in which a client had an agent to walk, or ground for one.
    walked_here: u32 = 0,
    /// Up to this tick the second player's game is a changed one.
    cheats_until: u64 = 0,
    failed: ?anyerror = null,

    fn deinit(self: *Onlooker) void {
        for (&self.been) |*list| list.deinit(allocator);
    }

    fn call(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Onlooker = @ptrCast(@alignCast(ctx));
        self.look(slot, tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn look(self: *Onlooker, slot: u8, tick: u64, session: *Session) !void {
        for (names, &self.been) |name, *list| {
            const place = placeOf(session, name) orelse continue;
            if (slot == 1) {
                try list.append(allocator, place);
                continue;
            }
            // Until the first snapshots are in, a client has the scene as its file has it.
            if (tick < 180 or list.items.len < 2) continue;
            const recent = list.items[list.items.len -| 90..];
            var nearest = std.math.inf(f32);
            for (recent[0 .. recent.len - 1], recent[1..]) |from, to| nearest = @min(nearest, fromLine(place, from, to));
            self.looked += 1;
            self.off = @max(self.off, nearest);
            self.off_at_last = if (tick < 590) 0 else @max(self.off_at_last, nearest);
        }
        if (slot == 1) return;
        if (session.nav.agents.walkers.items.len > 0 or session.nav.grounds.stats().tiles > 0) self.walked_here += 1;
        if (slot != 2 or tick >= self.cheats_until) return;
        // A changed game walks everybody somewhere else.
        for (names) |name| {
            const entity = session.findEntityByName(name) orelse continue;
            var agent: components.NavAgent = .{ .speed = 20 };
            agent.goTo(.{ -9, 0, -9 });
            try session.world.setComponent(entity, components.NavAgent, agent);
        }
    }
};

fn play(extras: []const Extra, onlooker: *Onlooker, verify: bool) !sim_harness.Report {
    var project = try sync_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .extra = extras,
        .files = &.{.{ "scripts/hunter.lua", hunter_script }},
    });
    defer project.deinit();
    const report = try sim_harness.run(allocator, testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = 600,
        .conditions = wire,
        .seed = 41,
        .verify_replay = verify,
        .watch = .{ .ctx = onlooker, .call = Onlooker.call },
    });
    if (onlooker.failed) |err| return err;
    return report;
}

fn tell(what: []const u8, report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("\n{s}: {s}", .{ what, out.written() });
}

/// What the busiest client hears of the host, bytes a second.
fn heard(report: *const sim_harness.Report) f64 {
    var most: f64 = 0;
    for (report.peers[1..]) |*client| most = @max(most, client.bytes_received_per_second);
    return most;
}

test "navmesh net: the host walks the guards, and a client draws them where the host had them, at 150 ms and 5 % loss" {
    var onlooker: Onlooker = .{};
    defer onlooker.deinit();
    var report = try play(&(house ++ guards), &onlooker, true);
    defer report.deinit(allocator);
    errdefer {
        tell("guards", &report) catch {};
        std.debug.print("drawn at most {d:.3} m from where they had been, over {d} looks\n", .{ onlooker.off, onlooker.looked });
    }
    try testing.expect(report.in_sync);
    try testing.expectEqual(null, report.replay_first_mismatch);
    for (report.peers[1..]) |*client| {
        try testing.expect(client.snapshots_checked > 200);
        try testing.expectEqual(0, client.entries_mismatched);
    }
    // They got about: through the door, after the player, over the gap.
    for (onlooker.been, [_][2]f32{ .{ 2, 5.5 }, .{ 2, 3 }, .{ 0, 4 } }) |list, least| {
        var low: [3]f32 = @splat(std.math.inf(f32));
        var high: [3]f32 = @splat(-std.math.inf(f32));
        for (list.items) |place| for (place, &low, &high) |at, *lowest, *highest| {
            lowest.* = @min(lowest.*, at);
            highest.* = @max(highest.*, at);
        };
        try testing.expect(high[2] - low[2] > least[0] or high[0] - low[0] > least[1]);
    }
    try testing.expect(onlooker.looked > 2000);
    try testing.expect(onlooker.off < 0.1);
    try testing.expectEqual(0, onlooker.walked_here);

    // What a guard costs the wire.
    var nobody: Onlooker = .{};
    defer nobody.deinit();
    var empty = try play(&house, &nobody, false);
    defer empty.deinit(allocator);
    const each = (heard(&report) - heard(&empty)) / names.len;
    std.debug.print("\nnavmesh net: {d:.0} bytes a second to a client with three guards, {d:.0} with none: {d:.0} a guard\n", .{ heard(&report), heard(&empty), each });
    try testing.expect(each < 450);
}

test "navmesh net: a changed client sends the guards nowhere, and sees them where they are once it stops" {
    var digests: [2]u64 = undefined;
    for (&digests, [_]u64{ 0, 480 }) |*digest, until| {
        var onlooker: Onlooker = .{ .cheats_until = until };
        defer onlooker.deinit();
        var report = try play(&(house ++ guards), &onlooker, false);
        defer report.deinit(allocator);
        digest.* = report.peers[0].final_digest;
        try testing.expect(report.in_sync);
        try testing.expect(onlooker.off_at_last < 0.1);
        // It did walk them, on its own screen.
        try testing.expectEqual(until > 0, onlooker.walked_here > 0);
    }
    try testing.expectEqual(digests[0], digests[1]);
}

fn frames(network: *sim_network.SimNetwork, sessions: []const *Session, count: usize) void {
    for (0..count) |_| {
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
}

fn opened(root: []const u8) !*Session {
    const session = try Session.open(allocator, testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

test "navmesh net: who joins late sees the guards where they stand and where they walk" {
    const sentry = [_]Extra{person("Sentry", .{ 3, 0, 2 }, "\"points\":[{\"position\":[3,0,6.5]}]", "")};
    var project = try sync_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .extra = &(house ++ guards ++ sentry),
        .files = &.{.{ "scripts/hunter.lua", hunter_script }},
    });
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, wire, 43);
    defer network.destroy();

    const host = try opened(project.root);
    defer host.deinit();
    host.net_live = try Live.host(allocator, testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
    frames(network, &.{host}, 480);
    // It went through the door to its post, long before anybody else came.
    const post = placeOf(host, "Sentry").?;
    try testing.expect(post[2] > 6);

    const client = try opened(project.root);
    defer client.deinit();
    client.net_live = try Live.join(allocator, testing.io, client, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
    frames(network, &.{ host, client }, 150);
    try testing.expect(client.net_live.?.isRunning());
    const stands = placeOf(host, "Sentry").?;
    const drawn = placeOf(client, "Sentry").?;
    errdefer std.debug.print("the sentry stands at {any}, and is drawn at {any}\n", .{ stands, drawn });
    // Who stands still is drawn up to 4 cm into the floor: the tick of gravity
    // that holds them there is their last velocity, and is carried on.
    for (stands, drawn, [_]f32{ 0.01, 0.05, 0.01 }) |there, here, off| try testing.expectApproxEqAbs(there, here, off);
    // The others as far behind as the wire and the drawing are: half a second.
    for (names) |name| {
        const behind = fromLine(placeOf(client, name).?, placeOf(host, name).?, placeOf(host, name).?);
        try testing.expect(behind < 2);
        try testing.expectEqual(null, client.world.getComponent(client.findEntityByName(name).?, components.NavAgent));
    }
    try testing.expectEqual(0, client.nav.agents.walkers.items.len);
}

/// The way from before the gap in the wall to behind it, in a client's own game.
fn throughGap(client: *Session) !navmesh.questions.Route {
    var questions = try nav_ops.ask(client, false);
    var turns: [32]navmesh.questions.Turn = undefined;
    var route = try questions.route(&.{}, .{ .point = .{ 0, 0, 2 } }, .{ .point = .{ 0, 0, 7 } }, 1, &turns);
    route.turns = &.{};
    return route;
}

test "navmesh net: a door the host makes during a match is a way in a client's game too, and a wall on its number is not" {
    var project = try sync_project.createWith(.{ .crates = 0, .dropper = false, .extra = &.{ house[0], house[1] } });
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 47);
    defer network.destroy();
    const host = try opened(project.root);
    defer host.deinit();
    host.net_live = try Live.host(allocator, testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
    const client = try opened(project.root);
    defer client.deinit();
    client.net_live = try Live.join(allocator, testing.io, client, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
    frames(network, &.{ host, client }, 120);
    try testing.expect(client.net_live.?.isRunning());
    try testing.expect((try throughGap(client)).metres < 5.5);

    const Made = enum { door, part, wall };
    var numbers: [3]u32 = undefined;
    for ([_]Made{ .door, .part, .wall }, &numbers) |made, *number| {
        errdefer std.debug.print("made: {t}\n", .{made});
        const world = &host.world;
        // A door by itself, one that came with a house, and a wall.
        const whole = try world.createNamedEntity("Gate");
        const leaf = if (made == .part) try world.createNamedEntity("GateLeaf") else whole;
        number.* = leaf;
        if (made == .part) {
            try world.setComponent(whole, components.Transform, .{});
            try world.setParent(leaf, whole);
        }
        try world.setComponent(leaf, components.Transform, .{ .position = .{ 0, 1.1, 5, 0 } });
        try world.setComponent(leaf, components.Collider, .{ .size = .{ 0.6, 1.1, 0.05, 0 } });
        try world.setComponent(leaf, components.RigidBody, .{ .motion = .kinematic });
        if (made != .wall) try world.setComponent(leaf, components.Door, .{});
        try world.setComponent(whole, components.Replicated, .{});
        frames(network, &.{ host, client }, 60);
        const here = client.findEntityByName(if (made == .part) "GateLeaf" else "Gate") orelse return error.NotTold;
        // The host moves it, so it has no `Door` here.
        try testing.expectEqual(null, client.world.getComponent(here, components.Door));
        _ = try throughGap(client);
        frames(network, &.{ host, client }, 30);
        const route = try throughGap(client);
        errdefer std.debug.print("a way of {d:.2} m, {t}\n", .{ route.metres, route.outcome });
        try testing.expectEqual(made != .wall, route.outcome == .found and route.metres < 6.5);
        world.destroyEntity(leaf);
        if (made == .part) world.destroyEntity(whole);
        frames(network, &.{ host, client }, 90);
        try testing.expectEqual(null, client.findEntityByName("Gate"));
        try testing.expect((try throughGap(client)).metres < 5.5);
    }
}

/// Player 2 goes where they point: each press names the next of three places,
/// the last one behind the door.
const pointer_script =
    \\local places = { { x = 5, y = 0, z = 2 }, { x = -5, y = 0, z = 1 }, { x = 2, y = 0, z = 7 } }
    \\function on_start(self) self.state.next = 0 end
    \\function on_update(self, dt)
    \\  if zigame.input.player(2).pressed("fire") then
    \\    self.state.next = self.state.next % 3 + 1
    \\    zigame.nav.go_to(self, places[self.state.next])
    \\  end
    \\end
;

const Pointer = struct {
    /// Where they were after each tick: on the host, and in their own game.
    places: [2][ticks + 1][3]f32 = @splat(@splat(@splat(0))),

    const ticks = 900;
    const presses = [_]u64{ 60, 260, 460 };

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        if (slot == 2) for (presses) |at| if (tick == at) {
            const bit = InputFrame.buttonIndex(&session.input_map, "fire") orelse return .{};
            return .{ .buttons = @as(u64, 1) << bit };
        };
        return .{};
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Pointer = @ptrCast(@alignCast(ctx));
        if (tick <= ticks) self.places[slot - 1][@intCast(tick)] = placeOf(session, "Pointer") orelse return;
    }

    /// How far apart the two were at most, after a tick of the same number.
    fn apart(self: *const Pointer, from: u64, to: u64) f32 {
        var most: f32 = 0;
        for (self.places[0][@intCast(from)..@intCast(to)], self.places[1][@intCast(from)..@intCast(to)]) |there, here| most = @max(most, fromLine(there, here, here));
        return most;
    }
};

test "navmesh net: a player who walks by pointing goes at once on their own screen, and where the host has them" {
    const pointing = [_]Extra{person("Pointer", .{ 0, 0, 1 }, "", ",\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/pointer.lua\"}")};
    var project = try sync_project.createWith(.{
        .players = 1,
        .crates = 0,
        .dropper = false,
        .extra = &(house ++ pointing),
        .files = &.{.{ "scripts/pointer.lua", pointer_script }},
    });
    defer project.deinit();
    var pointer: Pointer = .{};
    var report = try sim_harness.run(allocator, testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = Pointer.ticks,
        .conditions = wire,
        .seed = 45,
        .drive = .{ .ctx = &pointer, .call = Pointer.drive },
        .watch = .{ .ctx = &pointer, .call = Pointer.watch },
    });
    defer report.deinit(allocator);
    const client = &report.peers[1];
    errdefer {
        std.debug.print("corrected by {d:.2} cm at most (tick {d}), {d:.2} cm on average; apart by {d:.3}, {d:.3} and {d:.3} m\n", .{ client.correction_max_cm, client.correction_max_tick, client.correction_mean_cm, pointer.apart(60, 260), pointer.apart(260, 460), pointer.apart(460, Pointer.ticks) });
        for (0..23) |index| {
            const tick = 460 + index * 20;
            const there = pointer.places[0][tick];
            const here = pointer.places[1][tick];
            std.debug.print("tick {d}: the host has them at {d:.2} {d:.2}, their own game at {d:.2} {d:.2}\n", .{ tick, there[0], there[2], here[0], here[2] });
        }
    }
    try testing.expect(report.in_sync);
    // Over open ground it is the same walk, tick for tick.
    try testing.expect(pointer.apart(60, 460) < 0.02);
    // The door opens on the host, and is seen open a little later. Player 1
    // stands about on the way there, and only the host walks round them.
    try testing.expect(pointer.apart(460, Pointer.ticks) < 1);
    try testing.expect(client.correction_mean_cm < 1);
    try testing.expect(pointer.apart(Pointer.ticks - 60, Pointer.ticks) < 0.02);
    try testing.expect(pointer.places[0][Pointer.ticks][2] > 6.5);
}

/// Every peer on threads of its own: 1, 3 and 8.
fn spread(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
    if (tick == 0) session.crowds.threads = switch (slot) {
        1 => 1,
        2 => 3,
        else => 8,
    };
    return null;
}

/// Where the crowd is at the start and at the end, on the first peer.
const Crowd = struct {
    first: [crowded][3]f32 = undefined,
    last: [crowded][3]f32 = undefined,
    count: usize = 0,

    const crowded = 16;

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Crowd = @ptrCast(@alignCast(ctx));
        const walkers = session.nav.agents.walkers.items;
        if (slot != 1 or walkers.len > crowded) return;
        self.count = walkers.len;
        for (walkers, 0..) |*walker, index| {
            if (tick == 2) self.first[index] = walker.place;
            self.last[index] = walker.place;
        }
    }
};

test "navmesh net: in lockstep every peer walks the same crowd on 1, 3 and 8 threads, and nothing of it is sent" {
    var sent: [2]f64 = undefined;
    for (&sent, [_]bool{ true, false }) |*bytes, crowded| {
        var level: Level = .{};
        try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
        try level.block(.{ -12, 0, -0.1 }, .{ -0.6, 3, 0.1 });
        try level.block(.{ 0.6, 0, -0.1 }, .{ 12, 3, 0.1 });
        try level.box("Leaf", .{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 }, "kinematic", ",\"Door\":{}");
        if (crowded) for (0..Crowd.crowded) |index| {
            const column: f32 = @floatFromInt(index % 4);
            const row: f32 = @floatFromInt(index / 4);
            const side: f32 = if (index % 2 == 0) 1 else -1;
            var room: [120]u8 = undefined;
            const told = try std.fmt.bufPrint(&room, "\"points\":[{{\"position\":[{d},0,{d}]}}],\"jump_far\":1", .{ 5 - column * 2, -side * (2 + row * 1.2) });
            try level.person("Walker", .{ -4 + column * 2, 0, side * (2 + row * 1.2) }, told);
        };
        var fixture = try level.open(1);
        defer fixture.deinit();
        var crowd: Crowd = .{};
        var report = try sim_harness.run(allocator, testing.io, fixture.root, .{
            .peers = 3,
            .model = .lockstep,
            .conditions = wire,
            .ticks = 600,
            .seed = 44,
            .digest_interval = 30,
            .drive = .{ .ctx = &crowd, .call = spread },
            .watch = .{ .ctx = &crowd, .call = Crowd.watch },
        });
        defer report.deinit(allocator);
        errdefer tell("a crowd in lockstep", &report) catch {};
        try testing.expect(report.in_sync);
        try testing.expect(report.digests_compared >= 40);
        try testing.expectEqual(@as(usize, if (crowded) Crowd.crowded else 0), crowd.count);
        var walked: f32 = 0;
        for (crowd.first[0..crowd.count], crowd.last[0..crowd.count]) |from, to| walked += fromLine(to, from, from);
        try testing.expect(!crowded or walked > 4 * Crowd.crowded);
        bytes.* = report.bytes_per_second;
    }
    errdefer std.debug.print("{d:.0} bytes a second from a peer with a crowd, {d:.0} without\n", .{ sent[0], sent[1] });
    try testing.expectApproxEqRel(sent[1], sent[0], 0.02);
}
