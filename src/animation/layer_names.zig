//! **The names a layer is written with** (`AnimationLayers`), asked of the
//! model that has to have them: `zigame check` and a script's `set_layer` both
//! say which name is wrong and the nearest real one, from here.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const animation_layers = @import("../components/animation_layers.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Nearest = @import("../util/nearest_name.zig").Nearest;

const layers = @import("layers.zig");

/// Whether `name` is something a layer of `entity` plays: a clip of its model
/// or a `BlendTree` it finds.
pub fn plays(world: *const World, entity: Entity, model: *const gltf.Model, name: []const u8) bool {
    return model.findAnimation(name) != null or layers.treeEntity(world, entity, name) != null;
}

/// Whether the model has a bone (any node) called `name`.
pub fn hasBone(model: *const gltf.Model, name: []const u8) bool {
    for (model.nodes) |node| {
        if (std.mem.eql(u8, node.name, name)) return true;
    }
    return false;
}

/// The first name of a `bones` list that the model has no bone for.
pub fn unknownBone(model: *const gltf.Model, text: []const u8) ?[]const u8 {
    var names = animation_layers.BoneNames.init(text);
    while (names.next()) |named| {
        if (!hasBone(model, named.name)) return named.name;
    }
    return null;
}

/// The bone `name` was probably meant to be, or null when none is close.
pub fn nearestBone(model: *const gltf.Model, name: []const u8) ?[]const u8 {
    var nearest = Nearest.init(name);
    for (model.nodes) |node| nearest.consider(node.name);
    return nearest.best;
}

/// The shape `name` was probably meant to be, or null when none is close.
pub fn nearestShape(model: *const gltf.Model, name: []const u8) ?[]const u8 {
    var nearest = Nearest.init(name);
    for (model.shapes.list) |shape| nearest.consider(shape);
    return nearest.best;
}

/// The clip `name` was probably meant to be, or null when none is close.
pub fn nearestClip(model: *const gltf.Model, name: []const u8) ?[]const u8 {
    var nearest = Nearest.init(name);
    for (model.animations) |clip| nearest.consider(clip.name);
    return nearest.best;
}
