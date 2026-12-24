//! A whole `Session`: a height map that is saved in play, a script that says
//! stop, scenes that follow each other, and somebody to whom something happens
//! in the middle of a leap or on a ladder.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const height_terrain_ops = @import("height_terrain_ops.zig");
const scene_ops = @import("scene_ops.zig");
const support = @import("nav_test_support.zig");
const Session = @import("ops.zig").Session;

const testing = std.testing;
const allocator = std.testing.allocator;
const Fixture = support.Fixture;
const Level = support.Level;
const NavAgent = components.NavAgent;
const dt: f32 = 1.0 / 60.0;

/// What a test measured, for whoever changes one: set `loud` to read it.
const loud = false;
fn say(comptime text: []const u8, args: anytype) void {
    if (loud) std.debug.print(text ++ "\n", args);
}

fn run(session: *Session, seconds: f32) void {
    const ticks: usize = @intFromFloat(@round(seconds * 60));
    for (0..ticks) |_| session.tick(dt);
}

fn stateOf(fixture: *Fixture, name: []const u8) []const u8 {
    const entity = fixture.session.findEntityByName(name) orelse return "gone";
    const own = fixture.session.nav.agents.walkerOf(entity) orelse return "unknown";
    return @tagName(own.state);
}

fn holdupOf(fixture: *Fixture, name: []const u8) []const u8 {
    const entity = fixture.session.findEntityByName(name) orelse return "gone";
    const own = fixture.session.nav.agents.walkerOf(entity) orelse return "unknown";
    return @tagName(own.holdup);
}

// ─── Ground on a height map ──────────────────────────────────────────────────

const side = 129;

/// Gentle hills of 400 by 400 m, `phase` along.
fn writeHills(fixture: *Fixture, phase: f32) !void {
    const bytes = try allocator.alloc(u8, side * side * 2);
    defer allocator.free(bytes);
    for (0..side * side) |index| {
        const column: f32 = @floatFromInt(index % side);
        const row: f32 = @floatFromInt(index / side);
        const height = 0.5 + 0.2 * @sin(column * 0.2 + phase) * @cos(row * 0.15);
        std.mem.writeInt(u16, bytes[index * 2 ..][0..2], @intFromFloat(height * 65535), .little);
    }
    try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/land.r16", .data = bytes });
}

/// Somebody on hills made from a file, and `stones` things high up in the air.
fn onHills(told: []const u8, stones: usize) !Fixture {
    var level: Level = .{};
    const writer = try level.begin("Land", .{ 0, 0, 0 });
    try writer.writeAll(",\"Terrain\":{\"size\":400,\"height\":6,\"heightmap\":\"assets/land.r16\"}");
    try level.person("Walker", .{ 0, 5, 0 }, told);
    var fixture = try level.open(2);
    errdefer fixture.deinit();
    try writeHills(&fixture, 0);
    const world = &fixture.session.world;
    for (0..stones) |number| {
        const stone = try world.createEntity();
        try world.setComponent(stone, Transform, .{ .position = math.vec3(@floatFromInt(number % 80), 60, @floatFromInt(number / 80)) });
        try world.setComponent(stone, components.Collider, .{ .size = math.vec3(0.2, 0.2, 0.2) });
        try world.setComponent(stone, components.RigidBody, .{ .motion = .static });
    }
    try fixture.session.ops().setPlayState(.playing);
    return fixture;
}

/// Height maps the ground of navigation points to that the Session no longer has.
fn deadMaps(session: *Session) usize {
    var dead: usize = 0;
    for (session.nav.sources.list.items) |*source| {
        if (!source.used) continue;
        const ground = source.ground orelse continue;
        for (session.procgen.height_maps.maps.items) |map| {
            if (map.value) |*value| if (@intFromPtr(value) == @intFromPtr(ground.map)) break;
        } else dead += 1;
    }
    return dead;
}

test "navmesh map: a height map that is saved again is not read where the old one was" {
    var fixture = try onHills("\"points\":[{\"position\":[3,3,0]}]", 0);
    defer fixture.deinit();
    const session = fixture.session;
    _ = try fixture.arrive("Walker", 8);
    run(session, 1);
    try testing.expectEqual(@as(usize, 0), deadMaps(session));
    // The person saves the file while they play.
    try writeHills(&fixture, 0.6);
    height_terrain_ops.onAssetChanged(session, "assets/land.r16");
    var dead: usize = 0;
    for (0..90) |_| {
        session.tick(dt);
        dead += @intFromBool(deadMaps(session) > 0);
    }
    say("the file of a height map is saved in play: for {d} ticks the ground points to a map that was freed", .{dead});
    try testing.expectEqual(@as(usize, 0), dead);
}

// ─── What a script says ──────────────────────────────────────────────────────

fn lua(session: *Session, source: []const u8) !void {
    var result = try session.ops().runLua(allocator, .{ .source = source });
    defer result.deinit();
    if (result.err.len == 0) return;
    std.debug.print("{s}\n", .{result.err});
    return error.LuaError;
}

test "navmesh stop: who walks the waypoints of a Mover stands still when a script says so" {
    var level: Level = .{};
    try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
    try level.person("Guard", .{ -6, 0, 0 }, "");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    var mover: components.Mover = .{ .speed = 3 };
    mover.points[0].position = math.vec3(6, 0, 0);
    mover.points[1].position = math.vec3(-6, 0, 0);
    mover.point_count = 2;
    try session.world.setComponent(fixture.named("Guard"), components.Mover, mover);
    try session.ops().setPlayState(.playing);
    run(session, 1.5);
    try lua(session, "zigame.nav.stop(zigame.world.find('Guard'))");
    run(session, 0.5);
    const before = fixture.at("Guard");
    run(session, 2);
    const after = fixture.at("Guard");
    say("told to stop, a guard on the waypoints of its Mover went on for {d:.1} m in the two seconds after that; {s}", .{ @abs(after[0] - before[0]), stateOf(&fixture, "Guard") });
    try testing.expect(@abs(after[0] - before[0]) < 0.1);
}

// ─── In the middle of something ──────────────────────────────────────────────

const What = enum { nothing, switched_off, put_elsewhere, body_gone, agent_gone, sent_back, killed, thrown, sped_up };

fn inMidLeap(what: What) !bool {
    var level: Level = .{};
    try level.block(.{ -16, -1, -8 }, .{ 16, 0, 8 });
    try level.block(.{ -6, 0, -3 }, .{ -1, 3, 3 });
    try level.block(.{ 1, 0, -3 }, .{ 5, 3, 3 });
    try level.person("Runner", .{ -4, 3, 0 }, "\"points\":[{\"position\":[3,3,0]}],\"jump_far\":2.4,\"jump_up\":3.2,\"drop\":3.5");
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    const world = &session.world;
    var ticks: u32 = 0;
    while (fixture.at("Runner")[0] < -0.4) : (ticks += 1) {
        if (ticks > 300) return error.NeverLeapt;
        session.tick(dt);
    }
    const runner = fixture.named("Runner");
    var end = [3]f32{ 3, 3, 0 };
    switch (what) {
        .nothing => {},
        .switched_off => {
            world.getComponentMut(runner, NavAgent).?.enabled = false;
            run(session, 1);
            world.getComponentMut(runner, NavAgent).?.enabled = true;
        },
        .put_elsewhere => world.getComponentMut(runner, Transform).?.position = math.vec3(-10, 0.95, 4),
        .body_gone => world.removeComponent(runner, components.CharacterBody),
        .agent_gone => {
            const told = world.getComponent(runner, NavAgent).?.*;
            world.removeComponent(runner, NavAgent);
            run(session, 1);
            try world.setComponent(runner, NavAgent, told);
        },
        .sent_back => {
            world.getComponentMut(runner, NavAgent).?.goTo(.{ -4, 3, 0 });
            end = .{ -4, 3, 0 };
        },
        .killed => {
            const told = world.getComponent(runner, NavAgent).?.*;
            world.destroyEntity(runner);
            const other = try world.createNamedEntity("Runner");
            try world.setComponent(other, Transform, .{ .position = math.vec3(-4, 3.95, 1) });
            try world.setComponent(other, components.CharacterBody, .{});
            try world.setComponent(other, NavAgent, told);
        },
        .thrown => try lua(session, "zigame.physics.set_velocity(zigame.world.find('Runner'), { x = 0, y = 6, z = 9 })"),
        .sped_up => world.getComponentMut(runner, NavAgent).?.speed = 40,
    }
    run(session, 12);
    const place = fixture.at("Runner");
    const off = @sqrt((place[0] - end[0]) * (place[0] - end[0]) + (place[2] - end[2]) * (place[2] - end[2]));
    const state = stateOf(&fixture, "Runner");
    const fine = std.mem.eql(u8, state, "arrived") and off < 0.6 and @abs(place[1] - (if (what == .body_gone) place[1] else 3.9)) < 0.2 and place[1] > 2.5;
    say("in mid leap {t}: {s} ({s}) at {d:.2} {d:.2} {d:.2}, {d:.2} m from where it was sent{s}", .{ what, state, holdupOf(&fixture, "Runner"), place[0], place[1], place[2], off, if (fine) "" else "  <- LOOK" });
    return fine;
}

test "navmesh leap: whatever happens to somebody in mid leap, they get there in the end" {
    var fine = true;
    for (std.enums.values(What)) |what| {
        if (!try inMidLeap(what)) fine = false;
    }
    try testing.expect(fine);
}

test "navmesh ladder: whatever happens to somebody on a ladder, they get there in the end" {
    var fine = true;
    for ([_]What{ .nothing, .switched_off, .put_elsewhere, .agent_gone, .sent_back, .killed }) |what| {
        var level: Level = .{};
        try level.block(.{ -12, -1, -6 }, .{ 12, 0, 6 });
        try level.block(.{ 2, 0, -4 }, .{ 9, 4, 4 });
        const writer = try level.begin("Ladder", .{ 2, 0, 0 });
        try writer.writeAll(",\"NavLink\":{\"kind\":\"ladder\",\"start\":[-0.6,0,0],\"end\":[0.7,4,0]}");
        try level.person("Climber", .{ -6, 0, 0 }, "\"points\":[{\"position\":[6,4,0]}]");
        var fixture = try level.play(1);
        defer fixture.deinit();
        const session = fixture.session;
        const world = &session.world;
        var ticks: u32 = 0;
        while (fixture.at("Climber")[1] < 2.6) : (ticks += 1) {
            if (ticks > 600) return error.NeverClimbed;
            session.tick(dt);
        }
        const climber = fixture.named("Climber");
        var end = [3]f32{ 6, 4, 0 };
        switch (what) {
            .switched_off => {
                world.getComponentMut(climber, NavAgent).?.enabled = false;
                run(session, 1);
                world.getComponentMut(climber, NavAgent).?.enabled = true;
            },
            .put_elsewhere => world.getComponentMut(climber, Transform).?.position = math.vec3(-10, 0.95, 4),
            .agent_gone => {
                const told = world.getComponent(climber, NavAgent).?.*;
                world.removeComponent(climber, NavAgent);
                run(session, 1);
                try world.setComponent(climber, NavAgent, told);
            },
            .sent_back => {
                world.getComponentMut(climber, NavAgent).?.goTo(.{ -6, 0, 0 });
                end = .{ -6, 0, 0 };
            },
            .killed => {
                const told = world.getComponent(climber, NavAgent).?.*;
                world.destroyEntity(climber);
                const other = try world.createNamedEntity("Climber");
                try world.setComponent(other, Transform, .{ .position = math.vec3(-6, 0.95, 1) });
                try world.setComponent(other, components.CharacterBody, .{});
                try world.setComponent(other, NavAgent, told);
            },
            else => {},
        }
        run(session, 14);
        const place = fixture.at("Climber");
        const state = stateOf(&fixture, "Climber");
        const there = std.mem.eql(u8, state, "arrived") and @abs(place[0] - end[0]) < 0.6 and @abs(place[1] - 0.9 - end[1]) < 0.2;
        say("on a ladder {t}: {s} ({s}) at {d:.2} {d:.2} {d:.2}{s}", .{ what, state, holdupOf(&fixture, "Climber"), place[0], place[1], place[2], if (there) "" else "  <- LOOK" });
        if (!there) fine = false;
    }
    try testing.expect(fine);
}

// ─── Scenes, saves and other hosts ───────────────────────────────────────────

/// A level with something to do for everybody, as its text.
fn busy(shift: f32) !Level {
    var level: Level = .{};
    try level.block(.{ -30 + shift, -1, -20 }, .{ 30 + shift, 0, 20 });
    for (0..6) |number| {
        const x = @as(f32, @floatFromInt(number)) * 9 - 26 + shift;
        try level.block(.{ x, 0, -14 }, .{ x + 1, 3, @as(f32, @floatFromInt(number % 3)) * 6 });
    }
    for (0..10) |number| {
        var name: [16]u8 = undefined;
        var told: [120]u8 = undefined;
        const z = @as(f32, @floatFromInt(number)) * 3 - 14;
        try level.person(try std.fmt.bufPrint(&name, "Walker{d}", .{number}), .{ -28 + shift, 0, z }, try std.fmt.bufPrint(&told, "\"points\":[{{\"position\":[{d},0,{d}]}},{{\"position\":[{d},0,{d}]}}]", .{ 27 + shift, -z, -27 + shift, z }));
    }
    return level;
}

/// Writes a level as a scene file of the project.
fn writeLevel(fixture: *Fixture, path: []const u8, shift: f32) !void {
    var level = try busy(shift);
    defer level.text.deinit();
    try level.text.writer.writeAll("}}\n]}\n");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = level.text.written() });
}

test "navmesh scene: a level that comes after another is walked in as if it were the first" {
    const ticks = 240;
    var digests: [3][ticks]u64 = undefined;
    for (0..3) |round| {
        var first = try busy(0);
        var fixture = try first.open(@intCast(round * 2 + 1));
        defer fixture.deinit();
        try writeLevel(&fixture, "proj/scenes/two.json", 13);
        const session = fixture.session;
        try session.ops().setPlayState(.playing);
        // In the middle of the first level's builds, after them, and at once.
        run(session, ([3]f32{ 0.1, 2.5, 0.05 })[round]);
        try session.ops().loadScene("scenes/two.json");
        try session.ops().setPlayState(.playing);
        for (&digests[round]) |*digest| {
            session.tick(dt);
            digest.* = session.nav.digest() orelse 0;
        }
        say("scene, round {d}: {x} in its first tick, {x} after {d}", .{ round, digests[round][0], digests[round][ticks - 1], ticks });
    }
    for (0..ticks) |tick| for (1..3) |round| if (digests[0][tick] != digests[round][tick]) {
        say("scene: round {d} parts from the first at tick {d}", .{ round, tick });
        return error.NotTheSame;
    };
}

test "navmesh scene: levels that are swapped under a scene that stays go alike on any number of threads" {
    const ticks = 900;
    const paths = [2][]const u8{ "scenes/one.json", "scenes/two.json" };
    var digests: [2][ticks]u64 = undefined;
    for (&digests, [_]u32{ 1, 5 }) |*list, threads| {
        var stays: Level = .{};
        try stays.block(.{ 200, -1, 200 }, .{ 201, 0, 201 });
        var fixture = try stays.open(threads);
        defer fixture.deinit();
        try writeLevel(&fixture, "proj/scenes/one.json", 0);
        try writeLevel(&fixture, "proj/scenes/two.json", 13);
        const session = fixture.session;
        _ = try scene_ops.loadAdditive(session, paths[0]);
        try session.ops().setPlayState(.playing);
        var now: usize = 0;
        var swaps: u32 = 0;
        for (list, 0..) |*digest, tick| {
            // Once in the middle of the first builds, later every two seconds.
            if (tick == 3 or tick % 120 == 119) {
                _ = try scene_ops.loadAdditive(session, paths[1 - now]);
                try scene_ops.unload(session, paths[now]);
                now = 1 - now;
                swaps += 1;
            }
            session.tick(dt);
            digest.* = session.nav.digest() orelse 0;
        }
        run(session, 14);
        const stats = session.nav.grounds.stats();
        var arrived: u32 = 0;
        for (session.nav.agents.walkers.items) |*own| arrived += @intFromBool(own.state == .walking or own.state == .arrived);
        say("{d} swaps on {d} threads: {d} solids known, {d} walkers of whom {d} walk or are there, {d} tiles, {d} wait", .{ swaps, threads, session.nav.sources.count(), session.nav.agents.walkers.items.len, arrived, stats.tiles, stats.waiting });
        try testing.expectEqual(@as(usize, 8), session.nav.sources.count());
    }
    for (digests[0], digests[1], 0..) |one, other, tick| if (one != other) {
        say("swaps: 1 and 5 threads part at tick {d}", .{tick});
        return error.NotTheSame;
    };
}

test "navmesh scene: a level that is loaded again in play, by its file and by a save, goes on alike in two games" {
    var digests: [2][300]u64 = undefined;
    for (&digests, 0..) |*list, round| {
        var level: Level = .{};
        try level.block(.{ -30, -1, -10 }, .{ 30, 0, 10 });
        try level.block(.{ -1, 0, -10 }, .{ 1, 3, 6 });
        try level.person("Guard", .{ -20, 0, -5 }, "\"points\":[{\"position\":[20,0,-5]},{\"position\":[-20,0,-5]}]");
        try level.text.writer.writeAll(",\"Persist\":{}");
        var fixture = try level.play(if (round == 0) 1 else 4);
        defer fixture.deinit();
        const session = fixture.session;
        run(session, 3);
        try session.ops().saveGame(.{ .slot = "half" });
        // One of them plays on for a while, and looks about.
        if (round == 1) {
            run(session, 4);
            const report = try session.ops().navReport(allocator, .{});
            report.deinit();
        }
        try session.ops().loadGame("half");
        for (list) |*digest| {
            session.tick(dt);
            digest.* = session.nav.digest() orelse 0;
        }
    }
    for (digests[0], digests[1], 0..) |one, other, tick| if (one != other) {
        say("save: two games that load one save part at tick {d}", .{tick});
        return error.NotTheSame;
    };
    say("save: two games that load one save are the same for 300 ticks", .{});
}
