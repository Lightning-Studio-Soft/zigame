//! Turned and scaled things, ground that is closed or comes later, tiles that
//! wait their turn, and questions that look far. No physics engine.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const test_stage = @import("test_stage.zig");
const questions = @import("questions.zig");
const search = @import("search.zig");
const sources_mod = @import("sources.zig");
const walker_mod = @import("walker.zig");

const Stage = test_stage.Stage;
const Entity = test_stage.Entity;
const NavAgent = components.NavAgent;
const Questions = questions.Questions;
const sentTo = test_stage.sentTo;
const dt = test_stage.dt;

/// What a test measured, for whoever changes one: set `loud` to read it.
const loud = false;
fn say(comptime text: []const u8, args: anytype) void {
    if (loud) std.debug.print(text ++ "\n", args);
}

fn clock() i96 {
    return std.Io.Timestamp.now(testing.io, .awake).nanoseconds;
}

fn since(begun: i96) f64 {
    return @as(f64, @floatFromInt(clock() - begun)) / 1e6;
}

fn askOf(stage: *Stage) !Questions {
    return .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
}

/// What an agent is about, in words; one that navigation does not know has none.
fn stateOf(stage: *const Stage, entity: Entity) []const u8 {
    const own = stage.navigation.agents.walkerOf(entity) orelse return "unknown";
    return @tagName(own.state);
}

fn holdupOf(stage: *const Stage, entity: Entity) []const u8 {
    const own = stage.navigation.agents.walkerOf(entity) orelse return "unknown";
    return @tagName(own.holdup);
}

fn isThere(stage: *const Stage, entity: Entity) bool {
    const own = stage.navigation.agents.walkerOf(entity) orelse return false;
    return own.state == .arrived;
}

fn rulesOf(stage: *Stage, own: components.NavMesh) !Entity {
    const world = &stage.fixture.world;
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.NavMesh, own);
    return entity;
}

fn turnAbout(axis: math.Vec, degrees: f32) math.Vec {
    return math.quatFromAxisAngle(axis, degrees * std.math.pi / 180.0);
}

// ─── What the level says ─────────────────────────────────────────────────────

test "navmesh cell: whatever a NavMesh says a cell is, an agent walks" {
    var walked = true;
    for ([_]f32{ 0, -1, 1e-9, 0.02, 1, 1e9, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) }) |cell| {
        var stage = try Stage.init(2);
        defer stage.deinit();
        _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
        _ = try rulesOf(&stage, .{ .cell = cell });
        const entity = try stage.agent(.{ -4, 0, 0 }, sentTo(.{ 4, 0, 0 }));
        const begun = clock();
        try stage.run(4);
        const stats = stage.navigation.grounds.stats();
        say("cell {d}: {s} ({s}) at x {d:.2}, {d} tiles, {d} built, {d:.0} ms", .{ cell, stateOf(&stage, entity), holdupOf(&stage, entity), stage.at(entity)[0], stats.tiles, stats.built, since(begun) });
        if (!isThere(&stage, entity)) walked = false;
    }
    try testing.expect(walked);
}

test "navmesh pebble: a crate is as big as its scale makes it" {
    // Two metres across by its scale, and five centimetres.
    var right = true;
    for ([_][2]f32{ .{ 0.05, 20 }, .{ 0.5, 0.05 } }, [_]bool{ true, false }) |sizes, is_there| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
        const world = &stage.fixture.world;
        const crate = try world.createEntity();
        try world.setComponent(crate, Transform, .{ .position = math.vec3(0, sizes[0] * sizes[1], 0), .scale = math.vec4(sizes[1], sizes[1], sizes[1], 0) });
        try world.setComponent(crate, components.Collider, .{ .size = math.vec3(sizes[0], sizes[0], sizes[0]), .scaled = true });
        try world.setComponent(crate, components.RigidBody, .{ .motion = .dynamic });
        const entity = try stage.agent(.{ -4, 0, 0 }, sentTo(.{ 4, 0, 0 }));
        var nearest = std.math.inf(f32);
        for (0..60 * 5) |_| {
            try stage.tick();
            nearest = @min(nearest, search.flatDistance(stage.at(entity), .{ 0, 0, 0 }));
        }
        const count = stage.navigation.sources.count();
        say("a dynamic crate {d:.2} m across by its scale: {d} solids with the floor, the agent came to {d:.2} m from its middle", .{ 2 * sizes[0] * sizes[1], count, nearest });
        if ((count == 2) != is_there) right = false;
    }
    try testing.expect(right);
}

test "navmesh one-way: a turned platform is ground where it is and nowhere else" {
    var right = true;
    for ([_]bool{ false, true }) |one_way| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        const slab = try stage.box(.{ -2, -0.2, -2 }, .{ 2, 0, 2 });
        const world = &stage.fixture.world;
        world.getComponentMut(slab, Transform).?.rotation = turnAbout(math.vec3(0, 1, 0), 45);
        world.getComponentMut(slab, components.Collider).?.one_way = one_way;
        var ask = try askOf(&stage);
        // Its tips are on the axes, 2.83 m off: there is nothing at 2.2, 2.2.
        const beside = try ask.nearest(&.{}, .{ .point = .{ 2.2, 0, 2.2 } }, 0.4);
        const on = try ask.nearest(&.{}, .{ .point = .{ 0, 0, 0 } }, 0.4);
        say("3D platform turned by 45 degrees, one-way {}: ground in the middle {}, ground in the air beside it {}", .{ one_way, on != null, beside != null });
        if (beside != null or on == null) right = false;
    }
    try testing.expect(right);
}

test "navmesh one-way: a slope in a side view is walked up whether it is one-way or not" {
    var right = true;
    for ([_]bool{ false, true }) |one_way| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        stage.reader = .{ .lay = .{ .flat = true } };
        _ = try stage.box(.{ -10, -0.4, -1 }, .{ 12, 0, 1 });
        _ = try stage.box(.{ 5.64, 1.652, -1 }, .{ 12, 2.052, 1 });
        const world = &stage.fixture.world;
        // Six metres of slope at 20 degrees, from the floor to the platform.
        const slope = try stage.box(.{ -3, -0.1, -1 }, .{ 3, 0.1, 1 });
        const angle = 20.0 * std.math.pi / 180.0;
        const along = [2]f32{ @cos(angle), @sin(angle) };
        world.getComponentMut(slope, Transform).?.position = math.vec3(3 * along[0] + 0.1 * along[1], 3 * along[1] - 0.1 * along[0], 0);
        world.getComponentMut(slope, Transform).?.rotation = turnAbout(math.vec3(0, 0, 1), 20);
        world.getComponentMut(slope, components.Collider).?.one_way = one_way;
        var ask = try askOf(&stage);
        // A quarter up the slope its top is at 0.55 m.
        const middle = try ask.nearest(&.{}, .{ .point = .{ 1.5, 0.55, 0 } }, 0.3);
        const entity = try stage.agent(.{ -6, 0, 0 }, sentTo(.{ 10, 2.05, 0 }));
        try stage.run(9);
        const place = stage.at(entity);
        say("2D slope of 20 degrees, one-way {}: ground at x 1.5 is at {d:.2} (0.55 is right), {s} ({s}) at {d:.2} {d:.2}", .{ one_way, if (middle) |found| found[1] else std.math.nan(f32), stateOf(&stage, entity), holdupOf(&stage, entity), place[0], place[1] });
        if (!isThere(&stage, entity)) right = false;
    }
    try testing.expect(right);
}

test "navmesh ahead: who walks outside of the ground built ahead does not wait for all of it" {
    var longest: f32 = 0;
    for ([_]f32{ 0, 100, 250, 1000 }) |ahead| {
        var stage = try Stage.init(4);
        defer stage.deinit();
        _ = try stage.box(.{ -500, -1, -500 }, .{ 500, 0, 500 });
        _ = try rulesOf(&stage, .{ .ahead = ahead });
        const entity = try stage.agent(.{ 0, 0, 300 }, sentTo(.{ 0, 0, 320 }));
        const begun = clock();
        try stage.tick();
        const first = since(begun);
        const waiting = stage.navigation.grounds.stats().waiting;
        var ticks: u32 = 1;
        while (ticks < 60 * 30 and stage.at(entity)[2] < 300.5) : (ticks += 1) try stage.tick();
        const seconds = @as(f32, @floatFromInt(ticks)) / 60;
        say("ahead {d}: the agent sets out after {d:.2} s, {d} tiles waited after the first tick, which took {d:.0} ms", .{ ahead, seconds, waiting, first });
        longest = @max(longest, seconds);
    }
    try testing.expect(longest < 2);
}

test "navmesh area: ground that is closed later is closed for who does not touch the first layer" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.reader.layers.count = 2;
    stage.reader.layers.names[1][0..5].* = "earth".*;
    stage.reader.layers.name_lens[1] = 5;
    const floor = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    const world = &stage.fixture.world;
    world.getComponentMut(floor, components.Collider).?.layer[0..5].* = "earth".*;
    world.getComponentMut(floor, components.Collider).?.layer_len = 5;
    var own: components.NavMesh = .{};
    own.setIgnoreLayers(stage.reader.layers.nameOf(0));
    _ = try rulesOf(&stage, own);
    const entity = try stage.agent(.{ -8, 0, 0 }, sentTo(.{ -7, 0, 0 }));
    try stage.run(2);
    const before = isThere(&stage, entity);
    const closed = try world.createEntity();
    try world.setComponent(closed, Transform, .{});
    try world.setComponent(closed, components.NavArea, .{ .size = math.vec3(1, 2, 6), .blocked = true });
    try stage.run(2);
    world.getComponentMut(entity, NavAgent).?.goTo(.{ 8, 0, 0 });
    var through = false;
    for (0..60 * 9) |_| {
        try stage.tick();
        const place = stage.at(entity);
        if (@abs(place[0]) < 0.9 and @abs(place[2]) < 5.9) through = true;
    }
    say("ground closed at run time, layer 0 ignored: it stood there before {}, walked through what is closed {}, {s}", .{ before, through, stateOf(&stage, entity) });
    try testing.expect(before and !through);
}

test "navmesh file: a model whose file comes later is taken in when it comes" {
    const Files = struct {
        there: bool = false,

        const positions = [_][3]f32{ .{ -6, 0, -6 }, .{ 6, 0, -6 }, .{ 6, 0, 6 }, .{ -6, 0, 6 } };
        const indices = [_]u32{ 0, 2, 1, 0, 3, 2 };

        fn read(context: *anyopaque, spec: []const u8) ?sources_mod.Geometry {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = spec;
            if (!self.there) return null;
            return .{ .positions = &positions, .indices = &indices };
        }
    };
    var files: Files = .{};
    var world: sources_mod.World = .init(testing.allocator);
    defer world.deinit();
    var sources: sources_mod.Sources = .init(testing.allocator, testing.allocator);
    defer sources.deinit();
    const reader: sources_mod.Reader = .{ .context = &files, .geometry = Files.read };
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    var collider: components.Collider = .{ .shape = .mesh };
    collider.mesh[0..12].* = "assets/a.glb".*;
    collider.mesh_len = 12;
    try world.setComponent(entity, components.Collider, collider);
    try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
    for (0..5) |_| try sources.update(&world, &reader);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const everything: sources_mod.Bounds = .{ .min = .{ -40, -40, -40 }, .max = .{ 40, 40, 40 } };
    const box = (try sources.near(arena.allocator(), &everything, 0xffff)).shapes[0].bounds;
    files.there = true;
    try sources.invalidateFile("assets/a.glb");
    for (0..120) |_| try sources.update(&world, &reader);
    const model = (try sources.near(arena.allocator(), &everything, 0xffff)).shapes[0].bounds;
    say("a mesh whose file was missing is {d:.1} m wide; two seconds after the file came {d:.1} m (12 is right)", .{ box.max[0] - box.min[0], model.max[0] - model.min[0] });
    try testing.expectApproxEqAbs(@as(f32, 12), model.max[0] - model.min[0], 0.01);
}

test "navmesh body: a collider without a Transform has no body and is no ground" {
    var world: sources_mod.World = .init(testing.allocator);
    defer world.deinit();
    var sources: sources_mod.Sources = .init(testing.allocator, testing.allocator);
    defer sources.deinit();
    const reader: sources_mod.Reader = .{};
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Collider, .{});
    try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
    try sources.update(&world, &reader);
    say("a body without a Transform: {d} solids (physics makes none of it)", .{sources.count()});
    try testing.expectEqual(@as(usize, 0), sources.count());
}

// ─── Questions ───────────────────────────────────────────────────────────────

test "navmesh nearest: the ground under a place is found however far it may look" {
    var right = true;
    for ([_]f32{ 0.4, 0.3, 0.2, 0.15 }) |radius| for ([_]f32{ 4, 20, 40, 60, 200 }) |within| {
        var stage = try Stage.init(4);
        defer stage.deinit();
        _ = try stage.box(.{ -200, -1, -200 }, .{ 200, 0, 200 });
        var ask = try askOf(&stage);
        const begun = clock();
        const found = try ask.nearest(&.{ .radius = radius }, .{ .point = .{ 3, 0, 5 } }, within);
        const off = if (found) |place| search.flatDistance(place, .{ 3, 0, 5 }) else std.math.inf(f32);
        const fine = off < 0.1;
        if (!fine) right = false;
        say("nearest, radius {d}, within {d}: {s}, {d:.2} m from the place, {d:.0} ms", .{ radius, within, if (fine) "right" else "WRONG", off, since(begun) });
    };
    try testing.expect(right);
}

/// Sight in a level of upright boxes.
const Boxes = struct {
    world: *const world_mod.World,
    lines: u32 = 0,

    fn clear(context: *anyopaque, from: [3]f32, to: [3]f32, ignore: []const Entity) bool {
        const self: *Boxes = @ptrCast(@alignCast(context));
        self.lines += 1;
        for (self.world.entitiesWith(components.Collider)) |entity| {
            if (std.mem.indexOfScalar(Entity, ignore, entity) != null) continue;
            const box = self.world.getComponent(entity, components.Collider).?;
            const middle = self.world.getComponent(entity, Transform).?.position;
            var enters: f32 = 0;
            var leaves: f32 = 1;
            inline for (0..3) |lane| {
                const way = to[lane] - from[lane];
                const low = middle[lane] - box.size[lane] - from[lane];
                const high = middle[lane] + box.size[lane] - from[lane];
                if (@abs(way) < 1e-6) {
                    if (low > 0 or high < 0) leaves = -1;
                } else {
                    enters = @max(enters, @min(low / way, high / way));
                    leaves = @min(leaves, @max(low / way, high / way));
                }
            }
            if (enters < leaves) return false;
        }
        return true;
    }
};

test "navmesh cover: a spot to hide is found as far off as it may be" {
    var right = true;
    for ([_]f32{ 3, 5, 8, 11 }) |off| {
        var stage = try Stage.init(2);
        defer stage.deinit();
        _ = try stage.box(.{ -40, -1, -40 }, .{ 40, 0, 40 });
        // A wall ten metres long and three high.
        _ = try stage.box(.{ off, 0, -5 }, .{ off + 0.5, 3, 5 });
        var boxes: Boxes = .{ .world = &stage.fixture.world };
        var ask = try askOf(&stage);
        // Somebody at 0, 0 who is seen by an enemy six metres to the other side; 15 as in the doc's own example.
        const spot = try ask.bestSpot(&.{}, .{ .point = .{ 0, 0, 0 } }, &.{ .radius = 20, .hidden_from = &.{.{ .point = .{ -6, 1.6, 0 } }} }, .{ .context = &boxes, .clear = Boxes.clear });
        const way = off + 6;
        if (spot) |found| {
            say("a wall {d} m off: a spot at {d:.1} {d:.1}, {d:.1} m of way, {d} lines of sight", .{ off, found.place[0], found.place[2], found.metres, boxes.lines });
        } else {
            say("a wall {d} m off, about {d:.0} m to walk round it: NO SPOT within 20 m, {d} lines of sight", .{ off, way, boxes.lines });
            right = false;
        }
    }
    // The farthest from somebody within twenty metres is about twenty metres off.
    var stage = try Stage.init(2);
    defer stage.deinit();
    _ = try stage.box(.{ -40, -1, -40 }, .{ 40, 0, 40 });
    var ask = try askOf(&stage);
    const flee = (try ask.bestSpot(&.{}, .{ .point = .{ 0, 0, 0 } }, &.{ .radius = 20, .prefer = .far, .hidden_from = &.{} }, null)).?;
    say("the farthest spot within 20 m of way is {d:.1} m off", .{flee.metres});
    try testing.expect(right);
    try testing.expect(flee.metres > 15);
}

// ─── Agents ──────────────────────────────────────────────────────────────────

test "navmesh patrol: one that is over does not wait for anything" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    var told: NavAgent = .{ .loop = .once, .wait = 0.5 };
    told.points[0].position = math.vec3(2, 0, 0);
    told.points[1].position = math.vec3(2, 0, 3);
    told.point_count = 2;
    const entity = try stage.agent(.{ 0, 0, 0 }, told);
    try stage.run(12);
    say("a patrol of two points, once: {s} ({s}) long after its end, arrived {d} times", .{ stateOf(&stage, entity), holdupOf(&stage, entity), stage.fixture.recorder.countAbout(.arrived, entity) });
    try testing.expectEqual(@as(usize, 2), stage.fixture.recorder.countAbout(.arrived, entity));
    try testing.expectEqual(walker_mod.Holdup.none, stage.walker(entity).holdup);
}

// ─── What changes ────────────────────────────────────────────────────────────

test "navmesh change: a door that opens and shuts, and five hundred crates that fall" {
    var stage = try Stage.init(4);
    defer stage.deinit();
    _ = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
    _ = try stage.box(.{ -30, 0, -0.2 }, .{ -0.6, 3, 0.2 });
    _ = try stage.box(.{ 0.6, 0, -0.2 }, .{ 30, 3, 0.2 });
    const world = &stage.fixture.world;
    const leaf = try stage.box(.{ -0.6, 0, -0.1 }, .{ 0.6, 3, 0.1 });
    world.getComponentMut(leaf, components.RigidBody).?.motion = .kinematic;
    const entity = try stage.agent(.{ 0, 0, -6 }, sentTo(.{ 0, 0, 6 }));
    var crates: [500]Entity = undefined;
    for (&crates, 0..) |*crate, number| {
        const x: f32 = @floatFromInt(number % 25);
        const z: f32 = @floatFromInt(number / 25);
        crate.* = try stage.box(.{ x * 2 - 25, 20, z * 1.05 + 8 }, .{ x * 2 - 24.2, 20.8, z * 1.05 + 8.8 });
        world.getComponentMut(crate.*, components.RigidBody).?.motion = .dynamic;
    }
    try stage.tick();
    const first = stage.navigation.grounds.built;
    var most_built: u64 = 0;
    var most_waiting: usize = 0;
    var toggled: u64 = 0;
    for (0..60 * 20) |tick| {
        const seconds = @as(f32, @floatFromInt(tick)) * dt;
        // The leaf is somewhere else in every tick for the first ten seconds.
        if (seconds < 10) world.getComponentMut(leaf, Transform).?.position[0] = if (tick % 2 == 0) 0 else 1.2;
        for (crates, 0..) |crate, number| {
            // One lands every hundredth of a second.
            const fallen = @max(0, seconds - @as(f32, @floatFromInt(number)) * 0.01);
            const height = @max(0.4, 20.4 - 5 * fallen * fallen);
            world.getComponentMut(crate, Transform).?.position[1] = height;
        }
        const before = stage.navigation.grounds.built;
        try stage.tick();
        most_built = @max(most_built, stage.navigation.grounds.built - before);
        most_waiting = @max(most_waiting, stage.navigation.grounds.stats().waiting);
        if (seconds < 1) toggled = stage.navigation.grounds.built - first;
    }
    const stats = stage.navigation.grounds.stats();
    say("a door in two places by turns and 500 crates: {d} tiles built at most in a tick, {d} waiting at most, {d} in the first second, {d} in 20 s, {d} wait at the end; the agent is {s} ({s}) at {d:.2} {d:.2}", .{ most_built, most_waiting, toggled, stats.built - first, stats.waiting, stateOf(&stage, entity), holdupOf(&stage, entity), stage.at(entity)[0], stage.at(entity)[2] });
    try testing.expect(most_built <= 4);
    try testing.expectEqual(@as(usize, 0), stats.waiting);
}

test "navmesh grow: a wall is taken in as fast when somebody who leaps farther has just come" {
    var longest: u32 = 0;
    for ([_]bool{ false, true }) |leaper| {
        var stage = try Stage.init(4);
        defer stage.deinit();
        _ = try stage.box(.{ -110, -1, -110 }, .{ 110, 0, 110 });
        _ = try rulesOf(&stage, .{ .ahead = 100 });
        _ = try stage.agent(.{ 0, 0, 90 }, .{});
        try stage.run(4);
        const grounds = &stage.navigation.grounds;
        const tiles = grounds.stats().tiles;
        if (leaper) _ = try stage.agent(.{ -90, 0, -90 }, .{ .jump_far = 3 });
        // A wall that is there from one tick to the next, and still: in the first tick after this one it is known.
        _ = try stage.box(.{ 40, 0, 88 }, .{ 44, 3, 92 });
        try stage.tick();
        const mesh = &grounds.at(0).mesh;
        const place = [2]i32{ mesh.settings.tileOf(42), mesh.settings.tileOf(90) };
        var ticks: u32 = 1;
        while (ticks < 60 * 20 and (ticks < 3 or grounds.at(0).due.contains(place))) : (ticks += 1) try stage.tick();
        say("{d} tiles built, a wall comes{s}: its tile is built again after {d} ticks, {d} still wait", .{ tiles, if (leaper) " in the tick somebody who leaps farther does" else "", ticks, grounds.stats().waiting });
        longest = @max(longest, ticks);
    }
    try testing.expect(longest < 60);
}
