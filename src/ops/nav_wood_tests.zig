//! A wood that is dug, felled and grown over while people walk in it: the same
//! ground and the same steps on any number of threads and wherever a camera is,
//! and in the end what a level that is loaded like this would have.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const nav_ops = @import("nav_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const support = @import("nav_test_support.zig");
const Session = @import("ops.zig").Session;
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const Fixture = support.Fixture;
const NavAgent = components.NavAgent;
const ScatterSolid = components.terrain_scatter_mod.ScatterSolid;
const TerrainScatter = components.TerrainScatter;

const rules = ",\"TerrainScatter\":{\"rules\":[" ++
    "{\"mesh\":\"cone\",\"density\":0.03,\"spacing\":4,\"scale\":[2.5,7,2.5],\"solid\":\"trunk\",\"trunk_width\":0.8}," ++
    "{\"mesh\":\"sphere\",\"density\":0.01,\"spacing\":6,\"scale\":[1.8,1.6,1.8],\"solid\":\"whole\",\"seed\":1}," ++
    "{\"mesh\":\"cube\",\"density\":0.004,\"spacing\":9,\"scale\":[3,1.2,5],\"solid\":\"whole\",\"seed\":2}]}";

/// Where the two pieces that can be dug lie.
const pits = [_][2]f32{ .{ 0, 0 }, .{ -24, 24 } };
const pit_names = [_][]const u8{ "Cave", "Pit" };

fn openWood(threads: u32, eye: [3]f32) !Fixture {
    var level: support.Level = .{};
    var writer = try level.begin("Hills", .{ 0, -4, 0 });
    try writer.writeAll(support.hills ++ rules);
    for (pit_names, pits) |name, place| {
        writer = try level.begin(name, .{ place[0], 0, place[1] });
        try writer.writeAll(",\"TerrainVolume\":{\"size\":[15,16,15],\"resolution\":16,\"detail\":2,\"cuts_terrain\":true}");
    }
    writer = try level.begin("Eye", eye);
    try writer.writeAll(",\"Camera\":{}");
    var fixture = try level.open(threads);
    errdefer fixture.deinit();
    try support.writeHills(&fixture);
    return fixture;
}

const walkers = [_][]const u8{ "Ann", "Ben", "Cyd", "Dov", "Eve", "Fay" };

/// Six who cross the wood to and fro, every other one without a body.
fn addWalkers(session: *Session) !void {
    const world = &session.world;
    for (walkers, 0..) |name, number| {
        const angle = @as(f32, @floatFromInt(number)) * std.math.tau / @as(f32, walkers.len);
        const side = math.vec3(24 * @cos(angle), 0, 24 * @sin(angle));
        var ask = try nav_ops.ask(session, true);
        const start = try ask.nearest(&.{}, .{ .point = .{ side[0], 0, side[2] } }, 5) orelse return error.NoRoom;
        const end = try ask.nearest(&.{}, .{ .point = .{ -side[0], 0, -side[2] } }, 5) orelse return error.NoRoom;
        const entity = try world.createNamedEntity(name);
        const has_body = number % 2 == 0;
        try world.setComponent(entity, Transform, .{ .position = math.vec3(start[0], start[1] + @as(f32, if (has_body) 1 else 0), start[2]) });
        if (has_body) try world.setComponent(entity, components.CharacterBody, .{});
        var agent: NavAgent = .{ .loop = .ping_pong, .point_count = 2 };
        agent.points[0] = .{ .position = math.vec3(end[0], end[1], end[2]) };
        agent.points[1] = .{ .position = math.vec3(start[0], start[1], start[2]) };
        try world.setComponent(entity, NavAgent, agent);
    }
}

const Upset = enum { dig, fill, seed, density, solid, size, lean, sink, unseen, all_or_nothing, land_moves, ask, send };

fn upset(fixture: *Fixture, random: std.Random, what: Upset, felled: *?TerrainScatter) !void {
    const session = fixture.session;
    const world = &session.world;
    const pit = random.uintLessThan(usize, pits.len);
    const x = random.float(f32) * 15 - 7.5 + pits[pit][0];
    const z = random.float(f32) * 15 - 7.5 + pits[pit][1];
    const y = random.float(f32) * 3 - 2;
    const share = random.float(f32);
    const land = fixture.named("Hills");
    const which = random.uintLessThan(usize, 3);
    var nothing: components.ScatterRule = .{};
    const rule = if (world.getComponentMut(land, TerrainScatter)) |set| &set.rules[which] else &nothing;
    switch (what) {
        .dig, .fill => _ = try procgen_ops.edit(session, .{ .entity = fixture.named(pit_names[pit]), .op = if (what == .dig) .dig else .fill, .space = .world, .center = .{ x, y, z }, .radius = 0.8 + share * 1.8 }),
        .seed => rule.seed +%= 7,
        .density => rule.density = 0.03 * share,
        .solid => rule.solid = random.enumValue(ScatterSolid),
        .size => {
            rule.scale = math.vec3(0.4 + 4 * share, 0.4 + 6 * random.float(f32), 0.4 + 4 * random.float(f32));
            rule.scale_jitter = random.float(f32);
        },
        .lean => rule.tilt = share,
        .sink => rule.sink = share,
        .unseen => rule.draw_distance = if (rule.draw_distance > 0) 0 else 100,
        .all_or_nothing => if (felled.*) |set| {
            try world.setComponent(land, TerrainScatter, set);
            felled.* = null;
        } else {
            felled.* = world.getComponent(land, TerrainScatter).?.*;
            world.removeComponent(land, TerrainScatter);
        },
        // The pieces set into it are made anew with it.
        .land_moves => world.getComponentMut(land, Transform).?.position[1] = if (share < 0.5) -4 else -3.6,
        .ask => {
            var questions = try nav_ops.ask(session, false);
            _ = try questions.reaches(&.{}, .{ .point = .{ x, 0, z } }, .{ .point = .{ z, 0, x } }, 3);
        },
        .send => world.getComponentMut(fixture.named(walkers[random.uintLessThan(usize, walkers.len)]), NavAgent).?.points[0].position = math.vec3(x, 0, z),
    }
}

/// The game's ground, tile by tile, is what somebody sees who comes now.
fn expectFresh(session: *Session) !void {
    var game = try nav_ops.ask(session, false);
    const kept = try game.viewFor(&.{});
    session.nav_asking.reset();
    var onlooker = try nav_ops.ask(session, true);
    const fresh = try onlooker.viewFor(&.{});
    _ = try onlooker.cover(&fresh, .{ -31, -31 }, .{ 31, 31 });
    var same: u32 = 0;
    for (fresh.mesh.places.keys(), fresh.mesh.places.values()) |place, slot| {
        const own = kept.mesh.places.get(place) orelse continue;
        errdefer std.debug.print("the tile at {any} is not what a new one is\n", .{place});
        try testing.expectEqual(fresh.mesh.slots.items[slot].tile.digest(), kept.mesh.slots.items[own].tile.digest());
        same += 1;
    }
    try testing.expect(same > 12);
}

test "navmesh wood: dug, felled and grown over it is the same on 1, 3 and 8 threads, whoever looks, and as one made new" {
    var woods: [3]Fixture = undefined;
    var open: usize = 0;
    defer for (woods[0..open]) |*wood| wood.deinit();
    for (&woods, [_]u32{ 1, 3, 8 }, [_][3]f32{ .{ 900, 60, 0 }, .{ 0, 6, 0 }, .{ -24, 8, 24 } }) |*wood, threads, eye| {
        wood.* = try openWood(threads, eye);
        open += 1;
        wood.session.flushProcgen(null);
        try wood.session.ops().setPlayState(.playing);
        for (0..3) |_| wood.session.tick(1.0 / 60.0);
        try addWalkers(wood.session);
    }
    for ([_]u64{ 3, 8 }) |seed| {
        var felled: [woods.len]?TerrainScatter = @splat(null);
        for (0..260) |tick| {
            errdefer std.debug.print("seed {d}, tick {d}\n", .{ seed, tick });
            for (&woods, &felled, 0..) |*wood, *set, number| {
                const session = wood.session;
                // Each host looks somewhere else, and one draws between the ticks.
                session.procgen.focus = .{ @as(f32, @floatFromInt((tick * (number + 3)) % 50)) - 25, 5, 0 };
                if (number == 1) _ = session.pump();
                var same = std.Random.DefaultPrng.init(seed * 100_000 + tick);
                const random = same.random();
                if (tick < 170 and tick % 7 == 4) try upset(wood, random, random.enumValue(Upset), set);
                // Then it is left alone, with something growing there.
                if (tick == 170 and set.* != null) try upset(wood, random, .all_or_nothing, set);
                session.tick(1.0 / 60.0);
            }
            for (woods[1..], 1..) |*wood, number| {
                errdefer std.debug.print("wood {d} is another one\n", .{number});
                try testing.expectEqual(woods[0].session.nav.grounds.digest(), wood.session.nav.grounds.digest());
                try testing.expectEqual(woods[0].session.nav.digest(), wood.session.nav.digest());
            }
        }
        try expectFresh(woods[0].session);
    }
}
