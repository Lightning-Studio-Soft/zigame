//! **Where the surface of a `Water` is at a moment**: its place, its tide and its
//! large waves, as metres of the world. What floats in it, what a script asks and
//! what is heard under it all ask this one, and `shaders/water_waves.wgsl` draws the
//! same (docs/RENDERING.md → "How high it is"). A function of the world and the
//! scene's clock and of nothing else.
//!
//! A project's own `fn water_height` runs on the graphics card alone: nothing here
//! knows of it.
const std = @import("std");
const zm = @import("zmath");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const water_component = @import("../components/water.zig");
const Plane = @import("plane.zig").Plane;

/// The water straight over or under a place.
pub const Here = struct {
    entity: Entity,
    /// How high its surface is there, in the world.
    height: f32,
    /// Metres of water over the place; less than 0 for one over the surface.
    depth: f32,
    /// The way the surface faces.
    normal: [3]f32,
    /// Where what drifts on it is carried, metres a second.
    current: [3]f32,
};

/// What a body lies on: a plane through the waves under it, and how the water moves.
pub const Bed = struct {
    point: [3]f32,
    normal: [3]f32,
    flow: [3]f32,
};

/// The middle half of a length has this share of it on either side: two samples there
/// give the mean of a wave over the whole, and its slope, as many would.
const gauss = 0.57735027;

pub const Surface = struct {
    entity: Entity,
    plane: Plane,
    waves: [3]water_component.Wave,
    time: f32,
    /// Metres from its rest down to its floor.
    depth: f32,
    current: [3]f32,
    /// How fast the tide lifts it, metres a second.
    rising: f32,

    /// The surface of `entity`'s water at `time`; null for one that is flat, stands
    /// like a wall, or is somewhere no number says.
    pub fn of(world: *const World, entity: Entity, time: f32) ?Surface {
        const water = world.getComponent(entity, components.Water) orelse return null;
        const plane = Plane.of(world_matrices.worldOf(world, entity), water, time) orelse return null;
        if (!(plane.up[1] > 0.05)) return null;
        const drifts = plane.turnedBack(.{ water.current[0], 0, water.current[1] });
        for (drifts) |lane| if (!std.math.isFinite(lane)) return null;
        return .{
            .entity = entity,
            .plane = plane,
            .waves = water_component.waves(.steady, water),
            .time = time,
            .depth = if (water.depth > 0) water.depth else 0,
            .current = drifts,
            .rising = water.tideSpeed(time),
        };
    }

    /// Metres it may be over its rest at most.
    pub fn crest(self: *const Surface) f32 {
        var most: f32 = 0;
        for (self.waves) |wave| most += wave.amplitude;
        return most * self.plane.scale[1];
    }

    /// The box in the world that holds all of the water, from its floor to its crests.
    pub fn box(self: *const Surface) [2][3]f32 {
        var out: [2][3]f32 = undefined;
        for (&out[0], &out[1], self.plane.middle, self.plane.right, self.plane.up, self.plane.ahead) |*low, *high, middle, right, up, ahead| {
            const wide = @abs(right) * self.plane.half[0] + @abs(ahead) * self.plane.half[1];
            const down = -self.depth * up;
            const over = self.crest() * up;
            low.* = middle - wide + @min(down, over);
            high.* = middle + wide + @max(down, over);
        }
        return out;
    }

    /// The water over or under `(x, z)` of the world: its height, and whether it
    /// reaches there at all, or within `margin` metres.
    fn heightAt(self: *const Surface, x: f32, z: f32, margin: f32) ?struct { height: f32, at: [2]f32 } {
        const plane = &self.plane;
        const rest = plane.middle[1] - (plane.up[0] * (x - plane.middle[0]) + plane.up[2] * (z - plane.middle[2])) / plane.up[1];
        const place = plane.within(.{ x, rest, z });
        if (!plane.holds(place[0], place[2], margin)) return null;
        return .{ .height = rest + plane.lift(&self.waves, place[0], place[2], self.time) / plane.up[1], .at = .{ place[0], place[2] } };
    }

    /// The water straight over or under `place`; null where it does not reach.
    pub fn at(self: *const Surface, place: [3]f32) ?Here {
        const found = self.heightAt(place[0], place[2], 0) orelse return null;
        const scale = self.plane.scale;
        const leans = water_component.surfaceAt(.steady, &self.waves, found.at[0] / scale[0], found.at[1] / scale[2], self.time).normal;
        // A normal goes by one over the scale.
        var normal = self.plane.turnedBack(.{ leans[0] / scale[0], leans[1] / scale[1], leans[2] / scale[2] });
        const long = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
        for (&normal) |*lane| lane.* /= long;
        return .{ .entity = self.entity, .height = found.height, .depth = found.height - place[1], .normal = normal, .current = self.current };
    }

    /// What a body in the box `low`..`high` lies on: the waves under all of it, not
    /// only under its middle, so a ship goes over the small ones and with the large.
    pub fn under(self: *const Surface, low: [3]f32, high: [3]f32) ?Bed {
        const x = 0.5 * (low[0] + high[0]);
        const z = 0.5 * (low[2] + high[2]);
        const wide = @max(0.5 * (high[0] - low[0]), 0.02) * gauss;
        const long = @max(0.5 * (high[2] - low[2]), 0.02) * gauss;
        // Whoever hangs over its edge is still in it.
        const margin = (wide + long) / gauss;
        var heights: [2][2]f32 = undefined;
        var swells: f32 = 0;
        for (&heights, [2]f32{ -wide, wide }) |*row, east| for (row, [2]f32{ -long, long }) |*height, south| {
            const found = self.heightAt(x + east, z + south, margin + wide + long) orelse return null;
            height.* = found.height;
            swells += self.swellSpeed(found.at) * 0.25;
        };
        const along = (heights[1][0] + heights[1][1] - heights[0][0] - heights[0][1]) / (4 * wide);
        const across = (heights[0][1] + heights[1][1] - heights[0][0] - heights[1][0]) / (4 * long);
        const length = @sqrt(along * along + 1 + across * across);
        return .{
            .point = .{ x, 0.25 * (heights[0][0] + heights[0][1] + heights[1][0] + heights[1][1]), z },
            .normal = .{ -along / length, 1 / length, -across / length },
            .flow = .{ self.current[0], self.current[1] + self.rising + swells, self.current[2] },
        };
    }

    /// How fast the waves lift it at a place of its own frame, metres a second.
    fn swellSpeed(self: *const Surface, place: [2]f32) f32 {
        const scale = self.plane.scale;
        var speed: f32 = 0;
        for (self.waves) |wave| {
            const phase = wave.number * (wave.direction[0] * place[0] / scale[0] + wave.direction[1] * place[1] / scale[2]) - wave.frequency * self.time;
            speed -= wave.amplitude * wave.frequency * zm.cos(phase);
        }
        return speed * scale[1];
    }
};

/// The highest water over or under `(x, z)` of the world at `time`, of `only` or of
/// all there are; its `depth` is 0.
pub fn highest(world: *const World, x: f32, z: f32, only: ?Entity, time: f32) ?Here {
    var out: ?Here = null;
    for (world.entitiesWith(components.Water)) |entity| {
        if (only) |wanted| if (entity != wanted) continue;
        const surface = Surface.of(world, entity, time) orelse continue;
        var here = surface.at(.{ x, 0, z }) orelse continue;
        here.depth = 0;
        if (out == null or here.height > out.?.height) out = here;
    }
    return out;
}

/// The water `place` is in at `time`, the deepest over it where there are more; null
/// in the dry, and under the floor of all there are.
pub fn holding(world: *const World, place: [3]f32, only: ?Entity, time: f32) ?Here {
    var out: ?Here = null;
    for (world.entitiesWith(components.Water)) |entity| {
        if (only) |wanted| if (entity != wanted) continue;
        const surface = Surface.of(world, entity, time) orelse continue;
        const here = surface.at(place) orelse continue;
        if (!(here.depth > 0) or !(surface.plane.within(place)[1] > -surface.depth)) continue;
        if (out == null or here.depth > out.?.depth) out = here;
    }
    return out;
}

const testing = std.testing;
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

test "water surface: a place is told how high the water is there, how it leans and where it goes" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const lake = try world.createEntity();
    // A quarter turn about Y: its X is the world's -Z.
    try world.setComponent(lake, Transform, .{ .position = math.vec3(10, 2, 0), .rotation = .{ 0, @sin(@as(f32, std.math.pi) / 4), 0, @cos(@as(f32, std.math.pi) / 4) } });
    try world.setComponent(lake, components.Water, .{ .size = .{ 40, 8, 0, 0 }, .wave_height = 0, .depth = 3, .current = .{ 1.5, 0, 0, 0 } });
    const here = holding(&world, .{ 11, 0.5, 15 }, null, 0).?;
    try testing.expectEqual(lake, here.entity);
    try testing.expectApproxEqAbs(@as(f32, 2), here.height, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), here.depth, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), here.normal[1], 1e-6);
    for (here.current, [3]f32{ 0, 0, -1.5 }) |got, wanted| try testing.expectApproxEqAbs(wanted, got, 1e-5);
    // Beside it, over it, under its floor.
    try testing.expect(holding(&world, .{ 15, 0.5, 0 }, null, 0) == null);
    try testing.expect(holding(&world, .{ 11, 2.5, 0 }, null, 0) == null);
    try testing.expect(holding(&world, .{ 11, -1.5, 0 }, null, 0) == null);
    try testing.expectApproxEqAbs(@as(f32, 2), highest(&world, 11, 15, null, 0).?.height, 1e-5);
    try testing.expect(highest(&world, 11, 25, null, 0) == null);
    // Of two, the higher; of one that is asked for, that.
    const pond = try world.createEntity();
    try world.setComponent(pond, Transform, .{ .position = math.vec3(10, 5, 0) });
    try world.setComponent(pond, components.Water, .{ .size = .{ 4, 4, 0, 0 }, .wave_height = 0, .tide = 2, .tide_time = 40 });
    try testing.expectApproxEqAbs(@as(f32, 6), highest(&world, 10, 0, null, 10).?.height, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), highest(&world, 10, 0, lake, 10).?.height, 1e-5);
    try testing.expect(highest(&world, 10, 0, 99, 10) == null);
}

test "water surface: on a slope it is as high as the slope has it, and its waves are the ones that are drawn" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const stream = try world.createEntity();
    const turn: f32 = std.math.degreesToRadians(20);
    try world.setComponent(stream, Transform, .{ .position = math.vec3(0, 1, 0), .rotation = .{ 0, 0, @sin(turn / 2), @cos(turn / 2) } });
    try world.setComponent(stream, components.Water, .{ .size = .{ 40, 8, 0, 0 }, .wave_height = 0 });
    try testing.expectApproxEqAbs(1 + 3 * @tan(turn), highest(&world, 3, 1, null, 0).?.height, 1e-4);
    // A wall of water is over nothing.
    world.getComponentMut(stream, Transform).?.rotation = .{ 0, 0, @sin(@as(f32, std.math.pi) / 4), @cos(@as(f32, std.math.pi) / 4) };
    try testing.expect(highest(&world, 0, 0, null, 0) == null);
    world.getComponentMut(stream, Transform).?.rotation = .{ 0, 0, 0, 1 };
    const water = world.getComponentMut(stream, components.Water).?;
    water.wave_height = 1;
    water.wave_length = 9;
    const waves = water_component.waves(.steady, water);
    for ([_][2]f32{ .{ 0, 0 }, .{ 3, -2 }, .{ -7, 1 } }) |place| {
        const drawn = water_component.surfaceAt(.steady, &waves, place[0], place[1], 4.3);
        const here = highest(&world, place[0], place[1], null, 4.3).?;
        try testing.expectApproxEqAbs(1 + drawn.height, here.height, 1e-5);
        for (here.normal, drawn.normal) |got, wanted| try testing.expectApproxEqAbs(wanted, got, 1e-5);
    }
}

test "water surface: a raft lies on the waves under all of it" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const sea = try world.createEntity();
    try world.setComponent(sea, Transform, .{ .position = math.vec3(0, 3, 0) });
    try world.setComponent(sea, components.Water, .{ .size = .{ 400, 400, 0, 0 }, .wave_height = 2, .wave_length = 30, .wave_speed = 6 });
    const surface = Surface.of(&world, sea, 2).?;
    // A cork leans as the water does, and goes up with it.
    const cork = surface.under(.{ 4.99, 0, 6.99 }, .{ 5.01, 0, 7.01 }).?;
    const here = surface.at(.{ 5, 0, 7 }).?;
    try testing.expectApproxEqAbs(here.height, cork.point[1], 1e-3);
    for (cork.normal, here.normal) |got, wanted| try testing.expectApproxEqAbs(wanted, got, 2e-3);
    const later = Surface.of(&world, sea, 2.01).?;
    try testing.expectApproxEqAbs((later.at(.{ 5, 0, 7 }).?.height - here.height) / 0.01, cork.flow[1], 0.03);
    // What is longer than the waves hardly leans, and lies near the rest.
    var most: f32 = 0;
    for (0..20) |step| {
        const place = @as(f32, @floatFromInt(step)) * 3.1;
        const ship = surface.under(.{ place - 60, 0, -40 }, .{ place + 60, 0, 40 }).?;
        most = @max(most, @abs(ship.normal[0]));
    }
    try testing.expect(most < 0.05);
    const box = surface.box();
    try testing.expectApproxEqAbs(@as(f32, 4), box[1][1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 3 - 50), box[0][1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 200), box[1][0], 1e-3);
}
