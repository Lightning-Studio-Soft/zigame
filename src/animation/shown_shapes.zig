//! **Shapes one machine alone sees** (docs/SCRIPTING.md → "Shapes for the picture
//! only"): what a script wears a character with for the picture this machine
//! draws, over everything the game itself has it wear.
//!
//! A correction that follows the camera is another on every machine of a match. In
//! a `BlendShapes` it would be part of the game's state, and two machines that look
//! from two sides would no longer hold the same. So it is kept in a store that the
//! registry does not know: no digest, scene, save or packet has it, and nothing the
//! simulation does reads it. An entity has one set for the machine: both halves of
//! a split screen draw the same.
const std = @import("std");
const components = @import("../components/mod.zig");
const ErasedStore = @import("../ecs/erased_store.zig").ErasedStore;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;

/// An entity's shapes for the picture, as its `BlendShapes` has them.
pub const ShownShapes = struct {
    worn: components.BlendShapes = .{},
};

/// The store, or null while nobody has any.
pub fn storeOf(world: *const World) ?*ErasedStore {
    return world.getStore(components.typeId(ShownShapes));
}

pub fn of(world: *const World, entity: Entity) ?*const components.BlendShapes {
    const shown = world.getComponent(entity, ShownShapes) orelse return null;
    return &shown.worn;
}

test {
    _ = @import("shown_shapes_tests.zig");
}
