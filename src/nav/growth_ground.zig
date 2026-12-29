//! What grows solid on a height map, as a tile meets it (docs/NAVIGATION.md →
//! "What counts as ground"): the trunks and the rocks of a `TerrainScatter`
//! where a body of theirs would stand. Which of them have a body at the moment
//! follows from what moves near them (`ops/solid_growth_ops.zig`), and is never
//! asked here: a tile is the same wherever anybody is.
//!
//! What stands somewhere follows from its number on its rule's grid alone, so a
//! tile works out the few that reach into it, and nothing is kept.
const std = @import("std");
const components = @import("../components/mod.zig");
const growth = @import("../physics/growth.zig");
const scatter = @import("../terrain/scatter.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const planet = @import("../procgen/planet.zig");
const window_ground = @import("../procgen/window_ground.zig");
const world_mod = @import("../ecs/world.zig");
const shapes_mod = @import("shapes.zig");
const voxels = @import("voxels.zig");
const MeshIndex = @import("mesh_index.zig").MeshIndex;

const Allocator = std.mem.Allocator;
const Shape = shapes_mod.Shape;
const Placement = shapes_mod.Placement;
const Bounds = shapes_mod.Bounds;
const max_rules = components.terrain_scatter_mod.max_rules;

/// Half of a form a metre each way.
const half: f32 = 0.5;

pub const Growth = struct {
    /// The terrain it grows on.
    entity: world_mod.Entity,
    ground: scatter.Ground,
    rules: []const components.ScatterRule,
    /// What each rule grows, or null where nothing of it stops a body.
    kinds: [max_rules]?growth.Kind,
    /// The triangles of a rule that grows whole models.
    models: [max_rules]?*const MeshIndex = @splat(null),
    masks: ?*const ground_rules.Masks = null,
    /// How many times its own size the terrain is along x, y and z.
    stretch: [3]f32 = .{ 1, 1, 1 },
    /// Another when any of this is.
    signature: u64,
    /// The volumes that may be set into the terrain: what stood on ground that
    /// was dug since is gone.
    volumes: *const planet.Registry,

    /// How far any of it goes past the place it stands on, in metres: sideways,
    /// and up or down.
    pub const Overhang = struct { aside: f32 = 0, up: f32 = 0 };

    /// `placement` has the terrain's own space in the level, its size with it.
    pub fn overhang(self: *const Growth, placement: *const Placement) Overhang {
        const up = self.unstretched(placement).axes[1];
        var most: Overhang = .{};
        for (self.rules, self.kinds[0..self.rules.len]) |*rule, given| {
            const kind = given orelse continue;
            const one = self.overhangOf(kind, rule, up);
            most = .{ .aside = @max(most.aside, one.aside), .up = @max(most.up, one.up) };
        }
        return most;
    }

    /// `up` is the terrain's own y axis in the level, a metre long.
    fn overhangOf(self: *const Growth, kind: growth.Kind, rule: *const components.ScatterRule, up: [3]f32) Overhang {
        const wide = kind.reachOf(rule) * @max(self.stretch[0], self.stretch[2]);
        const tall = (kind.tallOf(rule) + @abs(finiteOr(rule.sink, 0))) * self.stretch[1];
        // What stands on land that leans leans with it.
        const leaning = @sqrt(up[0] * up[0] + up[2] * up[2]);
        return .{ .aside = wide + tall * leaning + 0.01, .up = wide + tall };
    }

    /// Cut what reaches into the rasterizer's grid into its cells. `placement`
    /// has the terrain's own space in the level, its size with it, and `bounds`
    /// are the terrain's. Reads only, on any thread.
    pub fn emit(self: *const Growth, scratch: Allocator, rasterizer: *voxels.Rasterizer, placement: *const Placement, bounds: *const Bounds, area: u8) Allocator.Error!void {
        const stands = self.unstretched(placement);
        const limits = rasterizer.grid.bounds();
        const grid: Bounds = .{ .min = .{ limits[0], bounds.min[1], limits[1] }, .max = .{ limits[2], bounds.max[1], limits[3] } };
        var placed: std.ArrayList(scatter.Placed) = .empty;
        defer placed.deinit(scratch);
        for (self.rules, self.kinds[0..self.rules.len], 0..) |*rule, given, index| {
            const kind = given orelse continue;
            const reach = self.overhangOf(kind, rule, stands.axes[1]).aside;
            var inside = grid;
            for ([_]usize{ 0, 2 }) |axis| {
                inside.min[axis] -= reach;
                inside.max[axis] += reach;
            }
            const own = placement.ownBounds(&inside) orelse return;
            placed.clearRetainingCapacity();
            const mask = if (self.masks) |held| held.rules[index] else null;
            try scatter.placeBetween(scratch, self.ground, rule, mask, @intCast(index), .{ own.min[0], own.min[2] }, .{ own.max[0], own.max[2] }, &placed);
            try window_ground.keepRooted(scratch, self.volumes, self.entity, self.ground.scale, &placed);
            for (placed.items) |*place| {
                var size: growth.Bounds = .{};
                const thing = kind.thingAt(place, self.stretch, .{ 0, 0, 0 }, &size) orelse continue;
                var points: [2 * shapes_mod.drum_sides][3]f32 = undefined;
                var shape = shapeOf(&thing, &stands, self.models[index], &points) orelse continue;
                // Nobody stands on top of a trunk: that would be a bit of ground up in every crown.
                shape.area = if (kind.trunk) 0 else area;
                if (shape.bounds.touches(&grid)) try shape.emit(scratch, rasterizer);
            }
        }
    }

    /// Where a body of what grows stands: as the terrain is turned, and never sized.
    fn unstretched(self: *const Growth, placement: *const Placement) Placement {
        return withoutSize(placement, self.stretch);
    }
};

/// `placement` as far as it turns and moves, `stretch` being its size.
pub fn withoutSize(placement: *const Placement, stretch: [3]f32) Placement {
    var stands = placement.*;
    for (&stands.axes, stretch) |*axis, size| for (axis) |*lane| {
        lane.* /= size;
    };
    return stands;
}

/// Where a thing's form lies, a metre each way before.
pub fn placementOf(thing: *const growth.Thing, stands: *const Placement) Placement {
    var placement: Placement = .{ .origin = stands.apply(thing.position) };
    const turn: Placement = .{ .axes = stands.axes };
    for (&placement.axes, shapes_mod.rotationAxes(thing.rotation), thing.scale) |*out, axis, size| {
        out.* = turn.apply(.{ axis[0] * size, axis[1] * size, axis[2] * size });
    }
    return placement;
}

/// One thing as physics makes it (`physics/jolt_growth.zig`), and what is round
/// as near as a mesh of flat faces gets. `points` are its corners, `model` its triangles where it has some of its own.
fn shapeOf(thing: *const growth.Thing, stands: *const Placement, model: ?*const MeshIndex, points: *[2 * shapes_mod.drum_sides][3]f32) ?Shape {
    const placement = placementOf(thing, stands);
    return switch (thing.form) {
        .box, .sheet => .ofBlock(placement, .{ half, half, half }),
        .ball, .pebble, .boulder => .ofPill(placement, half, 0),
        .drum, .post => .ofHull(shapes_mod.drumHull(&placement, half, half, half, points)),
        .cone => .ofHull(shapes_mod.drumHull(&placement, half, 0, half, points)),
        // The hole in a ring that lies on the ground is no place to stand.
        .ring => .ofHull(shapes_mod.drumHull(&placement, 0.65, 0.65, 0.15, points)),
        _ => .ofSurface(model orelse return null, placement),
    };
}

fn finiteOr(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

test {
    _ = @import("growth_ground_tests.zig");
}
