//! What an entity wears of its model's shapes (docs/RENDERING.md → "Animation" →
//! "Morph targets"), looked up once for all of the model's parts.
const std = @import("std");
const animation = @import("../animation/animation.zig");
const asset_cache = @import("../assets/cache.zig");
const components = @import("../components/mod.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const World = @import("../ecs/world.zig").World;
const world_instances = @import("world_instances.zig");

const Worn = animation.morph.Worn;

/// `entity`'s `Morph`, its `BlendShapes` and what is worn for this picture alone
/// (`animation.shown_shapes`), with their names looked up in `asset`'s model.
/// `plan` is what the model plays.
pub fn wornBy(arena: std.mem.Allocator, world: *const World, stores: *const world_instances.Stores, entity: Entity, asset: *const asset_cache.MeshAsset, plan: ?*const animation.Plan) error{OutOfMemory}!Worn {
    const model = &asset.model;
    const has_shapes = for (model.primitives) |*primitive| {
        if (primitive.morph != null) break true;
    } else false;
    if (!has_shapes) return .{ .clips = false };
    var worn = Worn{
        .morph = world.getComponent(entity, components.Morph),
        .reach = if (world.wears_every_shape) std.math.maxInt(usize) else animation.morph.first_shapes,
        .clips = if (plan) |playing| animation.morph.playsShapes(model, &playing.base, playing.layers) else false,
    };
    const own = world_instances.Stores.get(components.BlendShapes, stores.shapes, entity);
    const shown = world_instances.Stores.get(animation.shown_shapes.ShownShapes, stores.shown_shapes, entity);
    if (own == null and shown == null) return worn;
    var resolved: std.ArrayList(animation.morph.Resolved) = try .initCapacity(arena, 2);
    for ([_]?*const components.BlendShapes{ own, if (shown) |there| &there.worn else null }) |one| {
        const shapes = one orelse continue;
        if (try animation.morph.Resolved.of(arena, model, shapes.list(), shapes.replace)) |found| resolved.appendAssumeCapacity(found);
    }
    worn.shapes = resolved.items;
    return worn;
}

test {
    _ = @import("world_shapes_tests.zig");
}
