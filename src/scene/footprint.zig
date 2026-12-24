//! **Where a thing's feet are** — the lowest point an entity and everything
//! under it occupy, in world space.
//!
//! A prefab dropped on the floor has to STAND there, the way a dropped model
//! does (`ops.importModel` lifts a model by its measured bottom): a player
//! whose origin is the middle of its capsule, put with that origin on the
//! ground, is half in the floor. `instantiate` with `standing` asks this for
//! the instance's lowest point and lifts the root by the difference.
//!
//! What counts, entity by entity (each needs a `Transform`, as physics and the
//! renderer do):
//!
//! - a visible `MeshRenderer`: a primitive's box (`primitiveHalfExtent`, the
//!   table the editor's picking uses — `inspect_drawer.meshExtent`, checked
//!   equal by a test), or a glTF model's MEASURED box (`model_bounds`, else the
//!   host's `Lookup`), under the entity's composed transform;
//! - an enabled `Collider`: a box of half-extents `size`, a sphere, a capsule
//!   standing on its local Y axis, each around `offset` and multiplied by the
//!   scale only when `scaled` is on (docs/PHYSICS.md: colliders are authored at
//!   their true size). A `plane` has no bottom and a `mesh`/`convex` collider is
//!   its mesh, already counted;
//! - a `CharacterBody`: an upright capsule CENTRED on the entity's position,
//!   never rotated or scaled (docs/PHYSICS.md → `CharacterBody`).
//!
//! Core tier: no GPU and no file access; a glTF model nobody measured, with no
//! lookup, simply does not count.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("hierarchy.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const World = world_mod.World;
pub const Entity = world_mod.Entity;
const Vec = math.Vec;

/// The side of the `plane` primitive, metres (`gpu/world_renderer.plane_size`).
pub const plane_size: f32 = 10;

/// Half-extents of a primitive mesh in its own frame, or null for a name that
/// is not a primitive (a glTF file, or nothing). Every primitive is centred on
/// its origin.
pub fn primitiveHalfExtent(mesh: []const u8) ?Vec {
    const Primitive = enum { cube, sphere, plane, cylinder, cone, torus };
    const primitive = std.meta.stringToEnum(Primitive, mesh) orelse return null;
    return switch (primitive) {
        .cube, .sphere, .cylinder, .cone => math.vec3(0.5, 0.5, 0.5),
        .plane => math.vec3(plane_size / 2, 0, plane_size / 2),
        // Major radius plus the tube across, the tube alone vertically.
        .torus => math.vec3(0.65, 0.15, 0.65),
    };
}

/// **The lowest world-space y `root` and every entity under it occupy**, or
/// null when none of them has a size (see the file's list). `models` measures
/// a glTF reference no `MeshBounds` has measured yet.
pub fn lowestPoint(world: *const World, root: Entity, models: ?model_bounds.Lookup) ?f32 {
    if (!world.isAlive(root)) return null;
    var lowest: ?f32 = null;
    visit(world, root, models, &lowest, 0);
    return lowest;
}

/// Deepest subtree walked (a `World` holds no cycle; this bounds a broken one).
const max_depth: usize = 64;

fn visit(world: *const World, entity: Entity, models: ?model_bounds.Lookup, lowest: *?f32, depth: usize) void {
    if (depth > max_depth) return;
    if (entityLowest(world, entity, models)) |low| {
        lowest.* = if (lowest.*) |known| @min(known, low) else low;
    }
    for (world.getChildren(entity) orelse &.{}) |child| visit(world, child, models, lowest, depth + 1);
}

/// One entity's own lowest point: its mesh, its collider and its capsule.
fn entityLowest(world: *const World, entity: Entity, models: ?model_bounds.Lookup) ?f32 {
    if (!world.hasComponent(entity, Transform)) return null;
    const composed = hierarchy.worldTransform(world, entity);
    var lowest: ?f32 = null;
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        if (renderer.visible) {
            if (meshBox(world, entity, renderer.getMesh(), models)) |box| {
                lower(&lowest, boxBottom(composed, box.center, box.half, true));
            }
        }
    }
    if (world.getComponent(entity, components.Collider)) |collider| {
        if (collider.enabled) {
            if (colliderBottom(composed, collider)) |low| lower(&lowest, low);
        }
    }
    if (world.getComponent(entity, components.CharacterBody)) |body| {
        // Upright, centred on the position, never scaled (docs/PHYSICS.md).
        lower(&lowest, composed.position[1] - body.height / 2);
    }
    return lowest;
}

fn lower(lowest: *?f32, value: f32) void {
    lowest.* = if (lowest.*) |known| @min(known, value) else value;
}

/// A ball around something in the world, metres.
pub const Sphere = struct { center: Vec, radius: f32 };

/// **The ball around everything `root` and what is under it draw** — meshes and
/// sprites, in world space — or null when none of it has a size (a light, a
/// camera, an empty). `models` as for `lowestPoint`.
pub fn drawnSphere(world: *const World, root: Entity, models: ?model_bounds.Lookup) ?Sphere {
    var box: ?[2]Vec = null;
    grow(world, root, models, &box, 0);
    const found = box orelse return null;
    const center = (found[0] + found[1]) * math.splat3(0.5);
    return .{ .center = center, .radius = @max(math.length3(found[1] - center)[0], 0.05) };
}

/// The ball around two of them.
pub fn around(first: Sphere, second: Sphere) Sphere {
    const low = @min(first.center - math.splat3(first.radius), second.center - math.splat3(second.radius));
    const high = @max(first.center + math.splat3(first.radius), second.center + math.splat3(second.radius));
    const center = (low + high) * math.splat3(0.5);
    const apart = math.length3(first.center - second.center)[0];
    return .{ .center = center, .radius = @max(@max(first.radius, second.radius), (apart + first.radius + second.radius) / 2) };
}

fn grow(world: *const World, entity: Entity, models: ?model_bounds.Lookup, box: *?[2]Vec, depth: usize) void {
    if (depth > max_depth) return;
    if (drawnBox(world, entity, models)) |own| {
        const composed = hierarchy.worldTransform(world, entity);
        for (0..8) |corner| {
            const sign = math.vec3(
                if (corner & 1 == 0) -1 else 1,
                if (corner & 2 == 0) -1 else 1,
                if (corner & 4 == 0) -1 else 1,
            );
            const point = composed.position + math.rotate(composed.rotation, (own.center + own.half * sign) * composed.scale);
            box.* = if (box.*) |known| .{ @min(known[0], point), @max(known[1], point) } else .{ point, point };
        }
    }
    for (world.getChildren(entity) orelse &.{}) |child| grow(world, child, models, box, depth + 1);
}

/// What the entity itself draws, in its own frame.
fn drawnBox(world: *const World, entity: Entity, models: ?model_bounds.Lookup) ?LocalBox {
    if (!world.hasComponent(entity, Transform)) return null;
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        if (renderer.visible) if (meshBox(world, entity, renderer.getMesh(), models)) |box| return box;
    }
    if (world.getComponent(entity, components.Sprite)) |sprite| {
        const half = math.vec3(@abs(sprite.size[0]) / 2, @abs(sprite.size[1]) / 2, 0);
        return .{ .center = .{ (0.5 - sprite.pivot[0]) * sprite.size[0], (0.5 - sprite.pivot[1]) * sprite.size[1], 0, 0 }, .half = half };
    }
    return null;
}

const LocalBox = struct { center: Vec, half: Vec };

/// A mesh's box in the entity's own frame: a primitive's, or a glTF model's
/// measured one (the world's `MeshBounds` first, the host's lookup second).
fn meshBox(world: *const World, entity: Entity, mesh: []const u8, models: ?model_bounds.Lookup) ?LocalBox {
    if (primitiveHalfExtent(mesh)) |half| return .{ .center = math.vec3(0, 0, 0), .half = half };
    if (!model_bounds.isModelReference(mesh)) return null;
    const measured: [2][3]f32 = blk: {
        if (model_bounds.of(world, entity)) |known| break :blk .{ known.min, known.max };
        const lookup = models orelse return null;
        const bounds = lookup.bounds(mesh) orelse return null;
        break :blk .{ bounds.min, bounds.max };
    };
    const low = math.vec3(measured[0][0], measured[0][1], measured[0][2]);
    const high = math.vec3(measured[1][0], measured[1][1], measured[1][2]);
    return .{ .center = (low + high) * math.splat(0.5), .half = (high - low) * math.splat(0.5) };
}

/// From how low to how high what `entity` itself draws reaches in the world, or
/// null when it draws nothing with a size: how tall somebody is, for a camera
/// that frames them (`story/timeline_cast.zig`).
pub fn drawnSpan(world: *const World, entity: Entity, models: ?model_bounds.Lookup) ?[2]f32 {
    if (!world.hasComponent(entity, Transform)) return null;
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    if (!renderer.visible) return null;
    const box = meshBox(world, entity, renderer.getMesh(), models) orelse return null;
    return boxSpan(hierarchy.worldTransform(world, entity), box.center, box.half, true);
}

/// The lowest of the eight corners of `center ± half` in the entity's frame,
/// scaled by the composed scale when `scaled`.
fn boxBottom(composed: Transform, center: Vec, half: Vec, scaled: bool) f32 {
    return boxSpan(composed, center, half, scaled)[0];
}

/// The lowest and the highest of those corners.
fn boxSpan(composed: Transform, center: Vec, half: Vec, scaled: bool) [2]f32 {
    var lowest = std.math.inf(f32);
    var highest = -std.math.inf(f32);
    for (0..8) |corner| {
        var local = center + math.vec3(
            if (corner & 1 != 0) half[0] else -half[0],
            if (corner & 2 != 0) half[1] else -half[1],
            if (corner & 4 != 0) half[2] else -half[2],
        );
        if (scaled) local *= composed.scale;
        const point = composed.position + math.rotate(composed.rotation, local);
        lowest = @min(lowest, point[1]);
        highest = @max(highest, point[1]);
    }
    return .{ lowest, highest };
}

/// A collider's lowest point, or null for the shapes that have none of their
/// own (an infinite plane; a mesh or hull, which is its mesh).
fn colliderBottom(composed: Transform, collider: *const components.Collider) ?f32 {
    const scale = if (collider.scaled) composed.scale else math.vec3(1, 1, 1);
    const center = composed.position + math.rotate(composed.rotation, collider.offset * scale);
    const widest = @max(@abs(scale[0]), @max(@abs(scale[1]), @abs(scale[2])));
    return switch (collider.shape) {
        .box => boxBottom(composed, collider.offset, collider.size, collider.scaled),
        .sphere => center[1] - collider.radius * widest,
        .capsule => blk: {
            // Two hemispheres on the local Y axis, `height` tip to tip.
            const segment = @max(collider.height / 2 - collider.radius, 0) * @abs(scale[1]);
            const axis = math.rotate(composed.rotation, math.vec3(0, segment, 0));
            const across = collider.radius * @max(@abs(scale[0]), @abs(scale[2]));
            break :blk @min(center[1] + axis[1], center[1] - axis[1]) - across;
        },
        .plane, .mesh, .convex => null,
    };
}

test {
    _ = @import("footprint_tests.zig");
}
