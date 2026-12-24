//! Navigation through a real `Session` (docs/NAVIGATION.md): agents that drive
//! physics bodies, on the ground physics has.
const std = @import("std");
const nav_ops = @import("nav_ops.zig");
const support = @import("nav_test_support.zig");
const digest_mod = @import("../harness/digest.zig");
const state_snapshot = @import("../net/state_snapshot.zig");
const components = @import("../components/mod.zig");

const Fixture = support.Fixture;
const Level = support.Level;
const testing = std.testing;
const allocator = std.testing.allocator;

/// A floor, a wall with an open end, eight steps up to a platform behind it.
const steps_scene = scene: {
    @setEvalBranchQuota(20000);
    var text: []const u8 =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Floor","parent":null,"components":{"Transform":{"position":[0,-0.5,0]},"RigidBody":{"motion":"static"},"Collider":{"size":[15,0.5,15]}}},
        \\{"id":1,"name":"Wall","parent":null,"components":{"Transform":{"position":[-2,1,0]},"RigidBody":{"motion":"static"},"Collider":{"size":[5,1,0.2]}}},
        \\{"id":2,"name":"Platform","parent":null,"components":{"Transform":{"position":[-6,1,-6]},"RigidBody":{"motion":"static"},"Collider":{"size":[2,1,2]}}},
        \\{"id":3,"name":"Guard","parent":null,"components":{"Transform":{"position":[-4,0.95,4]},"CharacterBody":{},"NavAgent":{"points":[{"position":[-6,2,-6]}]}}},
        \\{"id":4,"name":"Ghost","parent":null,"components":{"Transform":{"position":[4,0,6]},"NavAgent":{"points":[{"position":[-5,2,-6]}],"speed":5}}}
    ;
    for (0..8) |step| {
        const high = @as(f32, @floatFromInt(step + 1)) * 0.25;
        text = text ++ std.fmt.comptimePrint(",\n{{\"id\":{d},\"name\":\"Step{d}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d},{d},-6]}},\"RigidBody\":{{\"motion\":\"static\"}},\"Collider\":{{\"size\":[0.2,{d},1]}}}}}}", .{ 5 + step, step, -0.6 - @as(f32, @floatFromInt(step)) * 0.4 - 0.4, high * 0.5, high * 0.5 });
    }
    break :scene text ++ "\n]}\n";
};

test "navmesh session: a character walks round a wall and up the steps to where it was sent" {
    var fixture = try Fixture.init(steps_scene, 2);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    const seconds = try fixture.arrive("Guard", 20);
    const place = fixture.at("Guard");
    errdefer std.debug.print("after {d:.2} s at {d:.2} {d:.2} {d:.2}\n", .{ seconds, place[0], place[1], place[2] });
    // On the platform, 2 m up, round whoever stands there already.
    try testing.expectApproxEqAbs(@as(f32, 2.9), place[1], 0.12);
    try testing.expect(@abs(place[0] + 6) < 0.4 and @abs(place[2] + 6) < 0.4);
    // It keeps its 3.5 m/s over the 19.5 m: a step that takes the body's speed
    // for a tick does not make it start again from rest.
    try testing.expect(seconds < 7.5);
}

test "navmesh session: who starts high up falls, lands and walks, and is never called stuck" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    try level.person("Guard", .{ -4, 7, 0 }, "\"points\":[{\"position\":[4,0,0]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    for (0..6 * 60) |_| {
        fixture.session.tick(1.0 / 60.0);
        const own = fixture.walker("Guard");
        if (own.state == .arrived) break;
        if (own.state != .stuck) continue;
        fixture.tell();
        return error.CalledStuck;
    } else {
        fixture.tell();
        return error.NeverArrived;
    }
}

test "navmesh session: a character jumps a gap, drops off a roof and gets up on a ledge" {
    var level: Level = .{};
    try level.block(.{ -16, -1, -8 }, .{ 16, 0, 8 });
    // Two roofs 2 m apart, and a ledge 1.1 m high beside the second.
    try level.block(.{ -6, 0, -3 }, .{ -1, 3, 3 });
    try level.block(.{ 1, 0, -3 }, .{ 5, 3, 3 });
    try level.block(.{ 8, 0, -3 }, .{ 12, 1.1, 3 });
    try level.person("Runner", .{ -4, 3, 0 }, "\"points\":[{\"position\":[3,3,0]}],\"jump_far\":2.4,\"jump_up\":1.2,\"drop\":3.5");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const jumped = try fixture.arrive("Runner", 10);
    try testing.expectApproxEqAbs(@as(f32, 3.9), fixture.at("Runner")[1], 0.12);
    try testing.expect(jumped < 3.2);

    const agent = fixture.session.world.getComponentMut(fixture.named("Runner"), components.NavAgent).?;
    agent.goTo(.{ 6.5, 0, 0 });
    const dropped = try fixture.arrive("Runner", 10);
    try testing.expectApproxEqAbs(@as(f32, 0.9), fixture.at("Runner")[1], 0.12);
    try testing.expect(dropped < 3);

    agent.goTo(.{ 10, 1.1, 0 });
    const climbed = try fixture.arrive("Runner", 10);
    try testing.expectApproxEqAbs(@as(f32, 2), fixture.at("Runner")[1], 0.12);
    try testing.expect(climbed < 3);
}

test "navmesh session: a character drops off a balcony it can walk under, and gets back up on it" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -8 }, .{ 12, 0, 8 });
    try level.block(.{ -2, 2.1, -3 }, .{ 4, 2.4, 3 });
    try level.person("Guard", .{ 0, 2.4, 0 }, "\"points\":[{\"position\":[1,0,0]}],\"jump_up\":2.5,\"drop\":2.5");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const dropped = try fixture.arrive("Guard", 12);
    try testing.expectApproxEqAbs(@as(f32, 0.9), fixture.at("Guard")[1], 0.12);
    try testing.expect(dropped < 5);
    fixture.session.world.getComponentMut(fixture.named("Guard"), components.NavAgent).?.goTo(.{ 1, 2.4, 0 });
    const climbed = try fixture.arrive("Guard", 12);
    try testing.expectApproxEqAbs(@as(f32, 3.3), fixture.at("Guard")[1], 0.12);
    try testing.expect(climbed < 5);
}

test "navmesh session: a character that crouches goes under the beam, and round it once it stands" {
    var level: Level = .{};
    try level.block(.{ -14, -1, -10 }, .{ 14, 0, 10 });
    // A wall with a beam to stoop under in the middle, and a door at its end.
    try level.block(.{ -14, 0, -0.2 }, .{ -1, 3, 0.2 });
    try level.block(.{ -1, 1.2, -0.2 }, .{ 1, 3, 0.2 });
    try level.block(.{ 1, 0, -0.2 }, .{ 8, 3, 0.2 });
    try level.block(.{ 10, 0, -0.2 }, .{ 14, 3, 0.2 });
    try level.person("Guard", .{ 0, 0, -5 }, "\"points\":[{\"position\":[0,0,5]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const world = &fixture.session.world;
    world.getComponentMut(fixture.named("Guard"), components.CharacterBody).?.crouch = true;
    // Told to stand up while it is under the beam, it stays down until it is out.
    while (fixture.at("Guard")[2] < -0.1) fixture.session.tick(1.0 / 60.0);
    try testing.expect(@abs(fixture.at("Guard")[0]) < 1);
    world.getComponentMut(fixture.named("Guard"), components.CharacterBody).?.crouch = false;
    const stooped = try fixture.arrive("Guard", 12);
    try testing.expect(!world.getComponent(fixture.named("Guard"), components.CharacterBody).?.isCrouched());
    world.getComponentMut(fixture.named("Guard"), components.NavAgent).?.goTo(.{ 0, 0, -5 });
    const upright = try fixture.arrive("Guard", 12);
    errdefer std.debug.print("under it {d:.2} s, round it {d:.2} s\n", .{ stooped, upright });
    try testing.expect(stooped < 3 and upright > 5);
    try testing.expectApproxEqAbs(@as(f32, 0.9), fixture.at("Guard")[1], 0.12);
}

test "navmesh session: a character climbs a ladder up and down" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -8 }, .{ 10, 0, 8 });
    try level.block(.{ 2, 0, -3 }, .{ 8, 4, 3 });
    try level.box("Ladder", .{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 }, "static", ",\"NavLink\":{\"kind\":\"ladder\",\"start\":[-0.7,-2,0],\"end\":[0.8,2,0]}");
    try level.person("Climber", .{ -4, 0, 2 }, "\"points\":[{\"position\":[6,4,0]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const up = try fixture.arrive("Climber", 12);
    try testing.expectApproxEqAbs(@as(f32, 4.9), fixture.at("Climber")[1], 0.12);
    try testing.expect(up < 6.5);
    fixture.session.world.getComponentMut(fixture.named("Climber"), components.NavAgent).?.goTo(.{ -4, 0, -2 });
    const down = try fixture.arrive("Climber", 12);
    try testing.expectApproxEqAbs(@as(f32, 0.9), fixture.at("Climber")[1], 0.12);
    try testing.expect(down < 6.5);
}

test "navmesh session: three characters share a ladder, and nobody blocks anybody on it" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -8 }, .{ 10, 0, 8 });
    try level.block(.{ 2, 0, -5 }, .{ 10, 4, 5 });
    try level.box("Ladder", .{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 }, "static", ",\"NavLink\":{\"kind\":\"ladder\",\"start\":[-0.7,-2,0],\"end\":[0.8,2,0]}");
    // Two go up, the slower one ahead, and one comes to the top a moment later.
    const names = [_][]const u8{ "Slow", "Fast", "Down" };
    try level.person("Slow", .{ 0, 0, 0 }, "\"points\":[{\"position\":[7,4,3]}],\"speed\":1.2");
    try level.person("Fast", .{ -3, 0, 0 }, "\"points\":[{\"position\":[7,4,-3]}]");
    try level.person("Down", .{ 7, 4, 0 }, "\"points\":[{\"position\":[-6,0,0]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    var there: usize = 0;
    var ticks: u32 = 0;
    while (there < names.len) : (ticks += 1) {
        errdefer fixture.tell();
        if (ticks > 60 * 18) return error.NeverArrived;
        fixture.session.tick(1.0 / 60.0);
        there = 0;
        var ways = [2]usize{ 0, 0 };
        for (names) |name| {
            const own = fixture.walker(name);
            try testing.expect(!own.told_stuck);
            there += @intFromBool(own.state == .arrived);
            if (own.crossing) |*crossing| ways[@intFromBool(crossing.to[1] > crossing.start[1])] += 1;
        }
        // Never up and down at one time.
        try testing.expect(ways[0] == 0 or ways[1] == 0);
    }
}

test "navmesh session: a character rides a lift to the floor above, and walks on from where that stops" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -6 }, .{ 12, 0, 6 });
    try level.block(.{ 1.1, 3.6, -6 }, .{ 12, 4, 6 });
    // A plate that stops beside the floor above, three seconds at either end.
    try level.box("Lift", .{ -1, 0, -1 }, .{ 1, 0.1, 1 }, "kinematic", ",\"Mover\":{\"points\":[{\"position\":[0,0.05,0]},{\"position\":[0,3.95,0]}],\"speed\":2,\"wait\":3,\"loop\":\"ping_pong\"}");
    const shaft = try level.begin("Shaft", .{ 0, 0, 0 });
    try shaft.writeAll(",\"NavLink\":{\"kind\":\"custom\",\"start\":[0,0,0],\"end\":[1.6,4,0]}");
    try level.person("Rider", .{ -5, 0, 0 }, "\"points\":[{\"position\":[8,4,2]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    var ticks: u32 = 0;
    while (true) : (ticks += 1) {
        errdefer fixture.tell();
        if (ticks > 60 * 14) return error.NeverArrived;
        fixture.session.tick(1.0 / 60.0);
        const own = fixture.walker("Rider");
        try testing.expect(own.state != .stuck);
        if (own.state == .arrived) break;
    }
    const seconds = @as(f32, @floatFromInt(ticks)) / 60;
    errdefer std.debug.print("up there after {d:.2} s, at {any}\n", .{ seconds, fixture.at("Rider") });
    try testing.expectApproxEqAbs(@as(f32, 4.9), fixture.at("Rider")[1], 0.12);
    // Three seconds until it goes, two on the way up, and eight metres on foot.
    try testing.expect(seconds > 6.5 and seconds < 9);
}

test "navmesh session: a body rides a slow lift all the way up, and a slow ferry all the way across" {
    for ([_]bool{ true, false }) |is_lift| for ([_]f32{ 0.12, 0.25, 1 }) |speed| {
        var level: Level = .{};
        // The ferry begins over the near bank and stops beside the far one.
        try level.block(.{ -12, -1, -6 }, .{ if (is_lift) 12 else 1, 0, 6 });
        if (is_lift) try level.block(.{ 1.1, 7.6, -6 }, .{ 12, 8, 6 }) else try level.block(.{ 9.1, -1, -6 }, .{ 20, 0, 6 });
        const stop: [2]f32 = if (is_lift) .{ 0, 7.95 } else .{ 8, 0.05 };
        const metres = @max(stop[0], stop[1] - 0.05);
        var buffer: [200]u8 = undefined;
        try level.box("Ride", .{ -1, 0, -1 }, .{ 1, 0.1, 1 }, "kinematic", try std.fmt.bufPrint(&buffer, ",\"Mover\":{{\"points\":[{{\"position\":[0,0.05,0]}},{{\"position\":[{d},{d},0]}}],\"speed\":{d},\"wait\":3,\"loop\":\"ping_pong\"}}", .{ stop[0], stop[1], speed }));
        const link = try level.begin("Link", .{ 0, 0, 0 });
        try link.writeAll(if (is_lift) ",\"NavLink\":{\"kind\":\"custom\",\"start\":[0,0,0],\"end\":[1.6,8,0]}" else ",\"NavLink\":{\"kind\":\"custom\",\"start\":[0,0,0],\"end\":[9.7,0,0]}");
        try level.person("Rider", .{ -5, 0, 0 }, if (is_lift) "\"points\":[{\"position\":[8,8,2]}]" else "\"points\":[{\"position\":[15,0,2]}]");
        var fixture = try level.play(1);
        defer fixture.deinit();
        var highest: f32 = 0;
        var ticks: u32 = 0;
        errdefer std.debug.print("{s} at {d:.2} m/s, after {d:.1} s, the ride at {any}\n", .{ if (is_lift) "a lift" else "a ferry", speed, @as(f32, @floatFromInt(ticks)) / 60, fixture.at("Ride") });
        while (true) : (ticks += 1) {
            errdefer fixture.tell();
            // Three seconds until it goes, the ride, and the way on foot.
            if (@as(f32, @floatFromInt(ticks)) / 60 > 3 + metres / speed + 5) return error.NeverArrived;
            fixture.session.tick(1.0 / 60.0);
            const own = fixture.walker("Rider");
            try testing.expect(own.state != .stuck);
            // It never falls: not off the lift, and not into the water.
            const height = fixture.at("Rider")[1];
            highest = @max(highest, height);
            try testing.expect(height > highest - 0.25);
            if (own.state == .arrived) break;
        }
    };
}

test "navmesh session: a character opens a door and goes through, and one behind it follows" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -6 }, .{ 10, 0, 6 });
    try level.block(.{ -10, 0, -0.1 }, .{ -0.6, 3, 0.1 });
    try level.block(.{ 0.6, 0, -0.1 }, .{ 10, 3, 0.1 });
    try level.box("Leaf", .{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 }, "kinematic", ",\"Door\":{}");
    try level.person("First", .{ 3, 0, -4 }, "\"points\":[{\"position\":[-3,0,4]}]");
    try level.person("Second", .{ 4, 0, -5 }, "\"points\":[{\"position\":[2,0,4]}]");
    var fixture = try level.play(2);
    defer fixture.deinit();
    const first = try fixture.arrive("First", 14);
    _ = try fixture.arrive("Second", 6);
    try testing.expect(fixture.session.world.getComponent(fixture.named("Leaf"), components.Door).?.open);
    try testing.expect(first < 7);
}

/// Two rooms with a door between them, a roof to jump from and people who all
/// want to be somewhere else.
fn busyLevel(level: *Level) !void {
    try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
    try level.block(.{ -12, 0, -0.1 }, .{ -0.6, 3, 0.1 });
    try level.block(.{ 0.6, 0, -0.1 }, .{ 12, 3, 0.1 });
    try level.box("Leaf", .{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 }, "kinematic", ",\"Door\":{}");
    try level.block(.{ 6, 0, 3 }, .{ 9, 1, 6 });
    try level.block(.{ 2.5, 0, 3 }, .{ 4.5, 1, 6 });
    for (0..4) |row| for (0..3) |column| {
        const x = -4 + @as(f32, @floatFromInt(column)) * 1.5;
        const z = 2.5 + @as(f32, @floatFromInt(row)) * 1.2;
        const side: f32 = if ((row + column) % 2 == 0) 1 else -1;
        var buffer: [120]u8 = undefined;
        try level.person("Walker", .{ x, 0, z * side }, try std.fmt.bufPrint(&buffer, "\"points\":[{{\"position\":[{d},0,{d}]}}],\"priority\":{d}", .{ -x, -z * side, column }));
    };
    try level.person("Jumper", .{ 7, 1, 4 }, "\"points\":[{\"position\":[3.5,1,5]},{\"position\":[8,1,4]}],\"jump_far\":2,\"loop\":\"ping_pong\"");
}

test "navmesh session: a character walks round the walls of a tile map, and through a hole cut in them" {
    var level: Level = .{};
    try level.block(.{ -6.5, -1, -5 }, .{ 6.5, 0, 6 });
    // A map that lies on the floor, as in a game seen from above: ten cells of
    // wall from x = -5 to 5.
    const map = try level.begin("Walls", .{ -5, 0.5, 0 });
    try map.writeAll(",\"Tilemap\":{\"map\":\"assets/walls.csv\",\"solid\":\"filled\",\"width\":10,\"height\":1}");
    try level.person("Guard", .{ 0, 0, -3 }, "\"points\":[{\"position\":[0,0,4]}]");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    session.world.getComponentMut(fixture.named("Walls"), @import("../math/transform.zig").Transform).?.rotation = .{ -@sqrt(0.5), 0, 0, @sqrt(0.5) };
    try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/walls.csv", .data = "1,1,1,1,1,1,1,1,1,1\n" });
    try session.ops().setPlayState(.playing);
    // Seven metres as the crow flies, thirteen round the end of the wall.
    const round = try fixture.arrive("Guard", 12);
    try testing.expect(round > 3.4 and round < 5);

    var result = try session.ops().runLua(allocator, .{ .source =
        \\local walls = zigame.world.find("Walls")
        \\assert(zigame.tilemap.set(walls, 4, 0, -1) and zigame.tilemap.set(walls, 5, 0, -1))
        \\zigame.nav.go_to(zigame.world.find("Guard"), { x = 0, y = 0, z = -3 })
    });
    defer result.deinit();
    try testing.expectEqualStrings("", result.err);
    for (0..30) |_| session.tick(1.0 / 60.0);
    const through = try fixture.arrive("Guard", 12);
    try testing.expect(through < 2.6);
}

/// A project with 2D physics, which is a side view.
const side_view = "{\"name\":\"proj\",\"physics\":\"2d\"}";

test "navmesh side view session: a character follows somebody over platforms, and stays in its own picture plane" {
    var level: Level = .{};
    // Platforms of any depth, as pictures need them.
    try level.box("Left", .{ -12, -1, -0.1 }, .{ 0, 0, 0.1 }, "static", "");
    try level.box("Right", .{ 2, -1, -4 }, .{ 14, 0, -3.8 }, "static", "");
    try level.box("High", .{ 6, 1, 2 }, .{ 11, 1.4, 2.1 }, "static", "");
    const player = try level.begin("Player", .{ 9, 2.35, 0 });
    try player.writeAll(",\"CharacterBody\":{}");
    try level.person("Guard", .{ -9, 0, 1.5 }, "\"target\":3,\"stop_distance\":1.2,\"jump_far\":2.5,\"jump_up\":1.6,\"drop\":3");
    var fixture = try level.openWith(1, side_view);
    defer fixture.deinit();
    const session = fixture.session;
    try testing.expect(session.physics.?.engine() == .two_d);
    try session.ops().setPlayState(.playing);
    const seconds = try fixture.arrive("Guard", 14);
    // 17 m of way at 3.5 m a second, a jump over the gap and one up.
    try testing.expect(seconds > 4 and seconds < 9);
    const guard = fixture.at("Guard");
    try testing.expect(@abs(guard[0] - 9) < 1.3);
    try testing.expectApproxEqAbs(@as(f32, 2.35), guard[1], 0.06);
    try testing.expectApproxEqAbs(@as(f32, 1.5), guard[2], 1e-5);

    // What a script asks is answered in the plane everybody stands on.
    var result = try session.ops().runLua(allocator, .{ .source =
        \\local guard = zigame.world.find("Guard")
        \\local place = zigame.nav.nearest({ x = -5, y = 1, z = 7 })
        \\assert(math.abs(place.x + 5) < 0.01 and math.abs(place.y) < 0.03 and place.z == 0)
        \\local way, all, metres = zigame.nav.route(guard, { x = -11, y = 0 })
        \\assert(all and metres > 19 and metres < 23, metres)
        \\zigame.nav.go_to(guard, { x = -11, y = 0 })
    });
    defer result.deinit();
    try testing.expectEqualStrings("", result.err);
    for (0..30) |_| session.tick(1.0 / 60.0);
    _ = try fixture.arrive("Guard", 14);
    try testing.expectApproxEqAbs(@as(f32, 0.95), fixture.at("Guard")[1], 0.06);
}

test "navmesh side view session: a character gets about in a level made of tiles" {
    var level: Level = .{};
    // Its rows go down from the entity: a floor 12 cells wide with a step of a
    // cell on it, a ceiling over the right half and a shaft at the end.
    const map = try level.begin("Tiles", .{ -6, 5, 0 });
    try map.writeAll(",\"Tilemap\":{\"map\":\"assets/level.csv\",\"solid\":\"filled\",\"width\":12,\"height\":6}");
    try level.person("Guard", .{ -5, 0, 0 }, "\"points\":[{\"position\":[4.5,0,0]},{\"position\":[-5,0,0]}],\"jump_up\":1.2,\"drop\":1.2,\"wait\":0.2");
    var fixture = try level.openWith(1, side_view);
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/level.csv", .data =
        \\-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
        \\-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
        \\-1,-1,-1,-1,-1,-1,-1,1,1,1,1,1
        \\-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
        \\-1,-1,-1,-1,1,1,-1,-1,-1,-1,-1,-1
        \\1,1,1,1,1,1,1,1,1,1,1,1
        \\
    });
    try session.ops().setPlayState(.playing);
    const there = try fixture.arrive("Guard", 12);
    try testing.expect(there > 2.6 and there < 6);
    try testing.expect(@abs(fixture.at("Guard")[0] - 4.5) < 0.35);
    // And back over the step: a patrol goes on by itself.
    var highest: f32 = 0;
    for (0..60 * 6) |_| {
        session.tick(1.0 / 60.0);
        highest = @max(highest, fixture.at("Guard")[1]);
        if (fixture.at("Guard")[0] < -4.6) break;
    } else return error.NeverCameBack;
    try testing.expect(highest > 1.9 and highest < 2.6);
}

test "navmesh side view session: two who meet go through each other, and who follows somebody does not shove them" {
    var level: Level = .{};
    try level.block(.{ -14, -1, -2 }, .{ 14, 0, 2 });
    const player = try level.begin("Player", .{ 8, 0.95, 0 });
    try player.writeAll(",\"CharacterBody\":{}");
    try level.person("Right", .{ -9, 0, 0 }, "\"points\":[{\"position\":[4,0,0]}]");
    try level.person("Left", .{ 4, 0, 0 }, "\"points\":[{\"position\":[-9,0,0]}]");
    try level.person("Guard", .{ -2, 0, 0 }, "\"target\":1");
    var fixture = try level.openWith(1, side_view);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    // 13 m at 3.5 m a second, straight through whoever comes the other way.
    try testing.expect(try fixture.arrive("Right", 6) < 4.5);
    _ = try fixture.arrive("Left", 0.5);
    _ = try fixture.arrive("Guard", 0.5);
    for (0..120) |_| fixture.session.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 8), fixture.at("Player")[0], 0.001);
    const apart = 8 - fixture.at("Guard")[0];
    if (apart < 0.7 or apart > 1.0) {
        std.debug.print("the guard stands {d:.3} m from the player\n", .{apart});
        return error.NotBesideThem;
    }
}

test "navmesh session: who follows somebody stops beside them, and a patrol goes on from a point they stand on" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    const player = try level.begin("Player", .{ 4, 0.95, 0 });
    try player.writeAll(",\"CharacterBody\":{}");
    for (0..4) |number| {
        var name: [16]u8 = undefined;
        const side: f32 = @floatFromInt(number);
        try level.person(try std.fmt.bufPrint(&name, "Friend{d}", .{number}), .{ -8, 0, side * 2 }, "\"target\":1");
    }
    try level.person("Guard", .{ -6, 0, -6 }, "\"loop\":\"loop\",\"points\":[{\"position\":[4,0,0]},{\"position\":[-6,0,-6]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    var turns: u32 = 0;
    var before: u16 = 0;
    for (0..25 * 60) |_| {
        fixture.session.tick(1.0 / 60.0);
        const next = fixture.walker("Guard").trip.stop.index;
        if (next != before) turns += 1;
        before = next;
    }
    errdefer fixture.tell();
    const stood = fixture.at("Player");
    try testing.expectApproxEqAbs(@as(f32, 4), stood[0], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0), stood[2], 0.02);
    for (0..4) |number| {
        var name: [16]u8 = undefined;
        const friend = fixture.walker(try std.fmt.bufPrint(&name, "Friend{d}", .{number}));
        try testing.expectEqual(.arrived, friend.state);
    }
    // 12 m there and 12 m back.
    try testing.expect(turns >= 5);
}

test "navmesh session: a script sends a guard after who was made in the tick the last one fell" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    _ = try level.begin("Prey", .{ 10, 0, 0 });
    try level.person("Guard", .{ 0, 0, 0 }, "\"target\":1");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    const world = &session.world;
    for (0..60) |_| session.tick(1.0 / 60.0);
    const prey = fixture.named("Prey");
    world.destroyEntity(prey);
    const next = try world.createNamedEntity("Next");
    try testing.expectEqual(prey, next);
    try world.setComponent(next, @import("../math/transform.zig").Transform, .{ .position = .{ -8, 0, -8, 0 } });
    var result = try session.ops().runLua(allocator, .{ .source = "zigame.nav.go_to(zigame.world.find('Guard'), zigame.world.find('Next'))" });
    defer result.deinit();
    try testing.expectEqualStrings("", result.err);
    for (0..60 * 6) |_| session.tick(1.0 / 60.0);
    errdefer fixture.tell();
    try testing.expectEqual(next, world.getComponent(fixture.named("Guard"), components.NavAgent).?.target);
    try testing.expectApproxEqAbs(@as(f32, -8), fixture.at("Guard")[0], 1);
    try testing.expectApproxEqAbs(@as(f32, -8), fixture.at("Guard")[2], 1);
}

test "navmesh session: a mob below a roof nobody gets up on comes to rest, and says that there is no way" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    try level.block(.{ 2, 0, -2 }, .{ 6, 3, 2 });
    for (0..12) |number| {
        var name: [16]u8 = undefined;
        const row: f32 = @floatFromInt(number / 4);
        const column: f32 = @floatFromInt(number % 4);
        try level.person(try std.fmt.bufPrint(&name, "Rat{d}", .{number}), .{ -9 + row, 0, column - 1.5 }, "\"points\":[{\"position\":[4,3,0]}]");
    }
    var fixture = try level.play(1);
    defer fixture.deinit();
    for (0..12 * 60) |_| fixture.session.tick(1.0 / 60.0);
    errdefer fixture.tell();
    var stood: [12][3]f32 = undefined;
    for (&stood, 0..) |*place, number| place.* = fixture.session.nav.agents.walkers.items[number].place;
    for (0..3 * 60) |_| fixture.session.tick(1.0 / 60.0);
    for (&stood, 0..) |place, number| {
        const walker = &fixture.session.nav.agents.walkers.items[number];
        try testing.expectEqual(.stuck, walker.state);
        try testing.expectEqual(.no_way, walker.holdup);
        try testing.expect(@abs(walker.place[0] - place[0]) + @abs(walker.place[2] - place[2]) < 0.1);
    }
}

test "navmesh session: a drive through the game waits until somebody arrives" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -6 }, .{ 12, 0, 6 });
    try level.person("Guard", .{ -6, 0, 0 }, "\"points\":[{\"position\":[0,0,0]},{\"position\":[6,0,0]}],\"loop\":\"once\"");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const drive = try fixture.session.ops().playLook(allocator, .{
        .moments = &.{
            .{ .name = "half way", .until = "arrived", .look = &.{}, .read = &.{"Guard.NavAgent.next_point"} },
            .{ .name = "there", .until = "arrived", .look = &.{} },
            .{ .name = "at rest", .until = "stuck", .frames = 60, .look = &.{} },
        },
        .out = "look",
    });
    defer drive.deinit();
    errdefer for (drive.rows) |row| {
        std.debug.print("{s}: {d} frames, {any};", .{ row.name, row.stepped, row.until_met });
        for (row.events) |event| std.debug.print(" {s} x{d}", .{ event.what, event.count });
        std.debug.print("\n", .{});
    };
    try testing.expectEqualStrings("", drive.problem);
    // Six metres each, at 3.5 m/s.
    for (drive.rows[0..2]) |row| {
        try testing.expect(row.until_met.?);
        try testing.expect(row.stepped > 90 and row.stepped < 150);
        const came = for (row.events) |event| {
            if (std.mem.eql(u8, event.what, "arrived")) break event.count;
        } else 0;
        try testing.expectEqual(1, came);
    }
    try testing.expectEqualStrings("1", drive.rows[0].reads[0].value);
    try testing.expectEqual(false, drive.rows[2].until_met.?);
    try testing.expectEqual(0, drive.rows[2].events.len);
}

test "navmesh session: reactions and scripts hear when somebody arrives, leaves the ground and is stuck" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -6 }, .{ -1, 0, 6 });
    try level.block(.{ 1, -1, -6 }, .{ 12, 0, 6 });
    const game = try level.begin("Game", .{ 0, 0, 0 });
    try game.writeAll(
        \\,"Script":{"path":"scripts/hear.lua"},"Variables":{"vars":[{"name":"came","number":0},{"name":"leapt","number":0},{"name":"lost","number":0},{"name":"heard","number":0}]}
    );
    const rows =
        \\"reactions":[{"on":"arrived","do":"add_to_variable","target":"came","value":"1"},
        \\{"on":"custom","event":"link","do":"add_to_variable","target":"leapt","value":"1"},
        \\{"on":"custom","event":"stuck","do":"add_to_variable","target":"lost","value":"1"}]
    ;
    // One leaps over the gap of two metres, the other can't.
    try level.person("Leaper", .{ -4, 0, -2 }, "\"jump_far\":3,\"loop\":\"once\",\"points\":[{\"position\":[4,0,-2]}]," ++ rows);
    try level.person("Walker", .{ -4, 0, 2 }, "\"loop\":\"once\",\"points\":[{\"position\":[4,0,2]}]," ++ rows);
    try level.person("Pacer", .{ -10, 0, 4 }, "\"points\":[{\"position\":[-10,0,2]},{\"position\":[-10,0,4]}]");
    var fixture = try level.open(1);
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/hear.lua",
        \\local heard = {}
        \\function on_start(self)
        \\  for _, name in ipairs({ "arrived", "loop", "link", "stuck" }) do
        \\    zigame.on(name, function(event)
        \\      if not heard[name] then heard[name] = true; zigame.vars.add("heard", 1) end
        \\    end)
        \\  end
        \\end
    );
    const drive = try fixture.session.ops().playLook(allocator, .{
        .moments = &.{.{ .frames = 400, .look = &.{}, .read = &.{ "vars.came", "vars.leapt", "vars.lost", "vars.heard" } }},
        .out = "look",
    });
    defer drive.deinit();
    errdefer fixture.tell();
    try testing.expectEqualStrings("", drive.problem);
    for (drive.rows[0].reads, [_]f64{ 1, 1, 1, 4 }) |read, times| {
        errdefer std.debug.print("{s} is {s}\n", .{ read.what, read.value });
        try testing.expectEqual(times, try std.fmt.parseFloat(f64, read.value));
    }
}

test "navmesh session: one and eight threads play the same game to the bit" {
    var fixtures: [2]Fixture = undefined;
    var made: usize = 0;
    defer for (fixtures[0..made]) |*fixture| fixture.deinit();
    for (&fixtures, [_]u32{ 1, 8 }) |*fixture, threads| {
        var level: Level = .{};
        try busyLevel(&level);
        fixture.* = try level.play(threads);
        made += 1;
    }
    for (0..60 * 10) |number| {
        for (&fixtures) |*fixture| fixture.session.tick(1.0 / 60.0);
        const digests = [2]u64{ fixtures[0].session.stateDigest(), fixtures[1].session.stateDigest() };
        if (digests[0] == digests[1]) continue;
        std.debug.print("apart in tick {d}\n", .{number});
        return error.TestUnexpectedResult;
    }
    // Something happened: people came through the door, and the gap was jumped.
    errdefer fixtures[0].tell();
    var through: usize = 0;
    for (fixtures[0].session.nav.agents.walkers.items) |*walker| {
        const goal = walker.goal orelse continue;
        through += @intFromBool(goal.place[1] < 0.5 and goal.place[2] * walker.place[2] > 0);
    }
    try testing.expect(through > 0);
    try testing.expect(fixtures[0].session.world.getComponent(fixtures[0].named("Leaf"), components.Door).?.open);
    try testing.expect(fixtures[0].at("Jumper")[1] > 1.8);
    // And the digest knows more than the world does: what they are about to do.
    try testing.expect(fixtures[0].session.nav.digest() != null);
    try testing.expect(fixtures[0].session.stateDigest() != digest_mod.worldDigest(&fixtures[0].session.world, &fixtures[0].session.registry));
}

test "navmesh session: a level nobody walks in digests as before, and none of it is looked at" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
    try level.box("Crate", .{ 0, 1, 0 }, .{ 1, 2, 1 }, "dynamic", "");
    var fixture = try level.play(1);
    defer fixture.deinit();
    for (0..60) |_| fixture.session.tick(1.0 / 60.0);
    const session = fixture.session;
    try testing.expectEqual(digest_mod.worldDigest(&session.world, &session.registry), session.stateDigest());
    try testing.expectEqual(0, session.nav.sources.list.items.len);
    try testing.expectEqual(0, session.nav.grounds.list.items.len);
    try testing.expectEqual(0, session.nav.time.ticks);
}

test "navmesh session: an origin that moves with a traveller changes nothing about the way" {
    var level: Level = .{};
    try level.block(.{ -40, -1, -5 }, .{ 40, 0, 5 });
    try level.block(.{ -20.2, 0, -5 }, .{ -19.8, 3, 3 });
    try level.block(.{ 9.8, 0, -3 }, .{ 10.2, 3, 5 });
    try level.person("Traveller", .{ -36, 0, 0 }, "\"points\":[{\"position\":[24,0,3]},{\"position\":[36,0,0]}],\"loop\":\"once\",\"speed\":9");
    const writer = try level.begin("Origin", .{ 0, 0, 0 });
    try writer.writeAll(",\"FloatingOrigin\":{\"threshold\":16,\"cell\":16,\"focus\":3}");
    var fixture = try level.play(2);
    defer fixture.deinit();
    const session = fixture.session;
    session.tick(1.0 / 60.0);
    for (0..30) |_| session.tick(1.0 / 60.0);
    const built = session.nav.grounds.built;
    const seconds = try fixture.arrive("Traveller", 14);
    const origin = nav_ops.layOf(session).origin;
    try testing.expect(session.world.getComponent(fixture.named("Origin"), components.FloatingOrigin).?.shifts >= 3);
    // It is where it was sent, by the shortest way: 74 m at 9 m a second.
    const place = fixture.at("Traveller");
    try testing.expect(@abs(place[0] + origin[0] - 36) < 0.4 and @abs(place[2] + origin[2]) < 0.4);
    try testing.expect(seconds < 9.3);
    try testing.expectEqual(1, fixture.walker("Traveller").goal.?.number);
    // The ground it had was not made again.
    const stats = session.nav.grounds.stats();
    try testing.expectEqual(stats.tiles, session.nav.grounds.built);
    try testing.expect(stats.tiles >= built);
}

test "navmesh session: 500 km out under a floating origin a body gets there as fast as at home" {
    var seconds: [2]f32 = undefined;
    for (&seconds, [_]i32{ 0, 1000 }) |*took, cells| {
        var level: Level = .{};
        try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
        try level.block(.{ -0.2, 0, -8 }, .{ 0.2, 3, 3 });
        try level.person("Guard", .{ -8, 0, -4 }, "\"points\":[{\"position\":[8,0,-4]}],\"speed\":1.5");
        const writer = try level.begin("Origin", .{ 0, 0, 0 });
        try writer.print(",\"FloatingOrigin\":{{\"cell\":512,\"focus\":2,\"origin_x\":{d},\"origin_z\":{d}}}", .{ cells, -cells });
        var fixture = try level.play(1);
        defer fixture.deinit();
        took.* = try fixture.arrive("Guard", 30);
        try testing.expectEqual(@as(f32, 512) * @as(f32, @floatFromInt(cells)), nav_ops.layOf(fixture.session).origin[0]);
        try testing.expect(@abs(fixture.at("Guard")[0] - 8) < 0.4 and @abs(fixture.at("Guard")[2] + 4) < 0.4);
    }
    errdefer std.debug.print("{any} s\n", .{seconds});
    try testing.expectApproxEqAbs(seconds[0], seconds[1], 0.5);
}

test "navmesh session: a saved game goes on with the patrol where it was" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
    try level.person("Guard", .{ -6, 0, -4 }, "\"points\":[{\"position\":[6,0,-4]},{\"position\":[6,0,4]},{\"position\":[-6,0,4]}]");
    try level.text.writer.writeAll(",\"Persist\":{}");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    // Past the second point, on the way to the third.
    while (session.world.getComponent(fixture.named("Guard"), components.NavAgent).?.next_point != 2) session.tick(1.0 / 60.0);
    for (0..45) |_| session.tick(1.0 / 60.0);
    const saved = fixture.at("Guard");
    try session.ops().saveGame(.{ .slot = "patrol" });
    for (0..240) |_| session.tick(1.0 / 60.0);
    try testing.expectEqual(0, session.world.getComponent(fixture.named("Guard"), components.NavAgent).?.next_point);
    try session.ops().loadGame("patrol");
    for (0..30) |_| session.tick(1.0 / 60.0);
    const place = fixture.at("Guard");
    // Straight on from where it was saved, not back to the first point.
    try testing.expectEqual(2, fixture.walker("Guard").goal.?.number);
    try testing.expect(place[0] < saved[0] - 0.8 and @abs(place[2] - 4) < 0.3);
}

test "navmesh rollback: agents are part of what goes back, and are refused in a sentence only when they outgrow its memory" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    try level.person("Guard", .{ -4, 0, 0 }, "\"points\":[{\"position\":[4,0,0]}]");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    try state_snapshot.begin(session);
    var sentence: [state_snapshot.refusal_len]u8 = undefined;
    session.tick(1.0 / 60.0);
    try testing.expectEqual(null, state_snapshot.physicsRefusal(session, &sentence));

    // As a list it had no room for leaves it.
    session.nav.standing.?.block.spilled = true;
    const refusal = state_snapshot.physicsRefusal(session, &sentence) orelse return error.ExpectedARefusal;
    try testing.expect(std.mem.startsWith(u8, refusal, "what the agents and their ground change"));
    try testing.expect(std.mem.indexOf(u8, refusal, "state_sync") != null);
    try testing.expectError(error.PhysicsInTheScene, state_snapshot.StateSnapshot.capture(allocator, session));
    // Until the level is a new one, and none of it is left once the match is over.
    session.nav.reset();
    try testing.expectEqual(null, state_snapshot.physicsRefusal(session, &sentence));
    session.tick(1.0 / 60.0);
    state_snapshot.end(session);
    try testing.expect(session.nav.standing != null);
    session.nav.reset();
    try testing.expectEqual(null, session.nav.standing);
}

test "navmesh session: whoever is saved on its way down a ladder stands on the ground after it is loaded" {
    for ([_][]const u8{ "Ghost", "Body" }) |name| for ([_]f32{ 2.5, 1.7, 1.2, 0.5 }) |height| {
        const has_body = name[0] == 'B';
        const feet: f32 = if (has_body) 0.95 else 0;
        var level: Level = .{};
        try level.block(.{ -12, -1, -8 }, .{ 10, 0, 8 });
        try level.block(.{ 2, 0, -5 }, .{ 10, 4, 5 });
        try level.box("Ladder", .{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 }, "static", ",\"NavLink\":{\"kind\":\"ladder\",\"start\":[-0.7,-2,0],\"end\":[0.8,2,0]}");
        const writer = try level.begin(name, .{ 6, 4 + feet, 0 });
        if (has_body) try writer.writeAll(",\"CharacterBody\":{}");
        try writer.writeAll(",\"Persist\":{},\"NavAgent\":{\"points\":[{\"position\":[-8,0,3]}]}");
        var fixture = try level.play(1);
        defer fixture.deinit();
        var ticks: u32 = 0;
        while (fixture.at(name)[1] - feet > height) : (ticks += 1) {
            if (ticks > 60 * 10) return error.NeverClimbed;
            fixture.session.tick(1.0 / 60.0);
        }
        try fixture.session.ops().saveGame(.{ .slot = "ladder" });
        for (0..30) |_| fixture.session.tick(1.0 / 60.0);
        try fixture.session.ops().loadGame("ladder");
        const loaded = fixture.at(name)[1] - feet;
        ticks = 0;
        while (ticks < 60 * 20) : (ticks += 1) {
            fixture.session.tick(1.0 / 60.0);
            if (fixture.walker(name).state == .arrived) break;
        }
        const ends = fixture.at(name);
        errdefer std.debug.print("{s}, saved on its way down and loaded at {d:.2} m: after {d:.1} s it is {t} at {d:.2} {d:.2} {d:.2}, the floor is at 0\n", .{ name, loaded, @as(f32, @floatFromInt(ticks)) / 60, fixture.walker(name).state, ends[0], ends[1] - feet, ends[2] });
        try testing.expectApproxEqAbs(@as(f32, 0), ends[1] - feet, 0.15);
    };
}
