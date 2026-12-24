//! Agents in a rollback match (docs/NAVIGATION.md → "Over a network"): their ways,
//! their turns at a door and the ground under them go back with the bodies, and
//! two machines that guess each other's keys see the same ones walk the same way.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const state_snapshot = @import("state_snapshot.zig");
const sim_harness = @import("sim_harness.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;
const support = @import("../ops/nav_test_support.zig");
const Session = @import("../ops/ops.zig").Session;
const Transform = @import("../math/transform.zig").Transform;
const null_entity = @import("../ecs/world.zig").null_entity;

const testing = std.testing;
const allocator = std.testing.allocator;
const StateSnapshot = state_snapshot.StateSnapshot;
const NavAgent = components.NavAgent;
const Level = support.Level;

const walkers = [_][]const u8{ "Ann", "Ben", "Cyd", "Dov", "Eve" };

/// Two rooms with a door between them, five who go to and fro through it, a
/// crate that is pushed about, and one who is after somebody.
fn rooms(level: *Level) !void {
    try level.block(.{ -14, -1, -10 }, .{ 14, 0, 10 });
    try level.block(.{ -14, 0, -0.1 }, .{ -0.6, 3, 0.1 });
    try level.block(.{ 0.6, 0, -0.1 }, .{ 14, 3, 0.1 });
    try level.box("Leaf", .{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 }, "kinematic", ",\"Door\":{}");
    try level.box("Crate", .{ 2, 0, -5 }, .{ 3, 1, -4 }, "dynamic", "");
    inline for (walkers, 0..) |name, index| {
        const across = @as(f32, index) * 2 - 4;
        const side: f32 = if (index % 2 == 0) 6 else -6;
        try level.person(name, .{ across, 0, side }, std.fmt.comptimePrint("\"points\":[{{\"position\":[{d},0,{d}]}},{{\"position\":[{d},0,{d}]}}],\"loop\":\"ping_pong\"", .{ -across, -side, across, side }));
    }
    try level.person("Hunter", .{ -10, 0, -6 }, "\"stop_distance\":1.2");
}

/// Send the hunter after `name`.
fn hunt(session: *Session, name: []const u8) void {
    const hunter = session.findEntityByName("Hunter") orelse return;
    session.world.getComponentMut(hunter, NavAgent).?.target = session.findEntityByName(name) orelse return;
}

/// What a guess that is wrong brings.
fn mislead(session: *Session, random: std.Random) !void {
    const world = &session.world;
    const place = math.vec3(random.float(f32) * 24 - 12, 0, random.float(f32) * 16 - 8);
    const name = walkers[random.uintLessThan(usize, walkers.len)];
    switch (random.uintLessThan(u32, 5)) {
        0 => if (session.findEntityByName(name)) |entity| world.getComponentMut(entity, NavAgent).?.goTo(.{ place[0], place[1], place[2] }),
        1 => if (session.findEntityByName(name)) |entity| world.destroyEntity(entity),
        2 => _ = session.physics.?.setVelocity(session.findEntityByName("Crate").?, math.vec3(place[0], 3, place[2])),
        3 => hunt(session, name),
        else => {
            const block = try world.createNamedEntity("Block");
            try world.setComponent(block, Transform, .{ .position = place });
            try world.setComponent(block, components.Collider, .{ .size = math.vec3(1, 1, 1) });
            try world.setComponent(block, components.RigidBody, .{ .motion = .static });
        },
    }
}

/// What does happen, the same for both.
fn go(session: *Session, tick: usize) void {
    if (tick % 50 == 20) hunt(session, walkers[tick / 50 % walkers.len]);
    if (tick % 70 == 35) _ = session.physics.?.setVelocity(session.findEntityByName("Crate").?, math.vec3(if (tick % 140 == 35) -4 else 4, 2, 3));
    session.tick(1.0 / 60.0);
}

test "a guess that sent, struck down and walled in the agents is as if it never was, tick by tick" {
    var levels: [2]Level = .{ .{}, .{} };
    for (&levels) |*level| try rooms(level);
    var honest = try levels[0].play(1);
    defer honest.deinit();
    var misled = try levels[1].play(3);
    defer misled.deinit();
    const one = misled.session;
    const twin = honest.session;
    var generator = std.Random.DefaultPrng.init(5);
    const random = generator.random();
    var undone: usize = 0;
    for (0..360) |tick| {
        errdefer std.debug.print("tick {d}, after {d} guesses\n", .{ tick, undone });
        // Both are saved, as in every tick of a match.
        const saves = [_]*StateSnapshot{ try StateSnapshot.capture(allocator, one), try StateSnapshot.capture(allocator, twin) };
        defer for (saves, [_]*Session{ one, twin }) |save, session| save.destroy(session);
        if (tick % 6 == 5) {
            undone += 1;
            for (0..random.intRangeAtMost(usize, 1, 7)) |_| {
                try mislead(one, random);
                one.tick(1.0 / 60.0);
            }
            try saves[0].restore(one);
            try testing.expectEqual(saves[0].digest, one.stateDigest());
        }
        for ([_]*Session{ one, twin }) |session| go(session, tick);
        try testing.expectEqual(twin.stateDigest(), one.stateDigest());
    }
    try testing.expectEqual(60, undone);
    // They did walk, on ground that was there.
    for (twin.nav.agents.walkers.items) |*walker| try testing.expect(walker.state != .stuck);
    try testing.expect(twin.nav.grounds.stats().tiles > 4);
}

test "who comes on the id of whom an agent follows, right before a match is saved, is not followed after it" {
    for ([_]bool{ false, true }) |goes_back| {
        errdefer std.debug.print("went back: {}\n", .{goes_back});
        var level: Level = .{};
        try rooms(&level);
        var fixture = try level.play(1);
        defer fixture.deinit();
        const session = fixture.session;
        const world = &session.world;
        for (0..60) |tick| {
            const save = try StateSnapshot.capture(allocator, session);
            defer save.destroy(session);
            if (tick == 5) hunt(session, "Ann");
            session.tick(1.0 / 60.0);
        }
        const hunter = fixture.named("Hunter");
        const ann = fixture.named("Ann");
        try testing.expectEqual(ann, world.getComponent(hunter, NavAgent).?.target);
        world.destroyEntity(ann);
        try testing.expectEqual(ann, try world.createNamedEntity("Stranger"));
        try world.setComponent(ann, Transform, .{ .position = math.vec3(8, 0, 6) });
        const save = try StateSnapshot.capture(allocator, session);
        defer save.destroy(session);
        if (goes_back) {
            for (0..3) |_| session.tick(1.0 / 60.0);
            try save.restore(session);
        }
        session.tick(1.0 / 60.0);
        try testing.expectEqual(null_entity, world.getComponent(hunter, NavAgent).?.target);
    }
}

/// Who watches a match: how far the agents got on each machine.
const Watch = struct {
    first: [2][3]f32 = undefined,
    most: [2]f32 = @splat(0),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const button = InputFrame.buttonIndex(&session.input_map, if (tick / 40 % 2 == 0) "right" else "left") orelse return null;
        return .{ .buttons = @as(u64, @intFromBool((tick + 5 * slot) % 13 < 9)) << button };
    }

    fn look(context: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Watch = @ptrCast(@alignCast(context));
        const hunter = session.findEntityByName("Hunter") orelse return;
        const at = session.world.getComponent(hunter, Transform).?.position;
        if (tick < 2) self.first[slot - 1] = .{ at[0], at[1], at[2] };
        const from = self.first[slot - 1];
        self.most[slot - 1] = @max(self.most[slot - 1], @abs(at[0] - from[0]) + @abs(at[2] - from[2]));
    }
};

test "a rollback match with agents stays in sync, one of them after a player, on a bad wire" {
    var level: Level = .{};
    try rooms(&level);
    for ([_][]const u8{ "One", "Two" }, 1..) |name, slot| {
        const writer = try level.begin(name, .{ 6, 0.95, 5 - @as(f32, @floatFromInt(slot)) * 2 });
        try writer.print(",\"CharacterBody\":{{}},\"PlayerSlot\":{{\"slot\":{d}}},\"Script\":{{\"path\":\"scripts/run.lua\"}}", .{slot});
    }
    const writer = try level.begin("Dog", .{ -8, 0.95, 5 });
    try writer.writeAll(",\"CharacterBody\":{},\"NavAgent\":{\"stop_distance\":1.2},\"Script\":{\"path\":\"scripts/dog.lua\"}");
    var fixture = try level.open(1);
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "proj/scripts");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/scripts/run.lua", .data =
        \\function on_update(self)
        \\  local keys = zigame.input.player(self:get("PlayerSlot").slot)
        \\  local x = (keys.action("right") and 4 or 0) - (keys.action("left") and 4 or 0)
        \\  zigame.physics.move(self.id, { x = x, y = 0, z = 0 })
        \\end
    });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/scripts/dog.lua", .data =
        \\function on_start(self)
        \\  zigame.nav.go_to(self, zigame.world.find("One"))
        \\end
    });
    var watch: Watch = .{};
    var report = try sim_harness.run(allocator, testing.io, fixture.root, .{
        .model = .rollback,
        .ticks = 480,
        .digest_interval = 5,
        .input_delay = 1,
        .conditions = .{ .latency_ms = 90, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 9,
        .drive = .{ .ctx = &watch, .call = Watch.drive },
        .watch = .{ .ctx = &watch, .call = Watch.look },
    });
    defer report.deinit(allocator);
    errdefer std.debug.print("in sync {}, {d} rollbacks, {d} ticks run again, a save of {d} bytes\n", .{ report.in_sync, report.peers[0].rollbacks, report.peers[0].resimulated, report.peers[0].snapshot_bytes });
    try testing.expect(report.refusal == null);
    try testing.expect(report.in_sync);
    try testing.expect(report.peers[0].rollbacks > 20 and report.peers[0].resimulated > 60);
    try testing.expect(report.digests_compared > 100);
}
