//! What a `Decal` with `only_parent` lies on (docs/RENDERING.md → "Decals"),
//! found the same way for the picture and for `zigame check`.
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const hierarchy = @import("hierarchy.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// The components a decal can lie on.
const surfaces = .{ components.MeshRenderer, components.Terrain, components.TerrainVolume, components.Planet, components.Cloth };

/// The nearest over `decal` that has a mesh, its own or anywhere under it, so a
/// badge on an empty holder is still for the arm that holds it. A decal that
/// hangs under nothing is for its own entity. Null: there is no mesh.
pub fn of(world: *const World, decal: Entity) ?Entity {
    var searched: ?Entity = null;
    var next: ?Entity = world.getParent(decal) orelse decal;
    while (next) |entity| : (next = world.getParent(entity)) {
        if (hasMesh(world, entity, searched, 0)) return entity;
        searched = entity;
    }
    return null;
}

/// Whether `entity` or something under it has a mesh; `searched` under it has none.
fn hasMesh(world: *const World, entity: Entity, searched: ?Entity, depth: usize) bool {
    inline for (surfaces) |Surface| if (world.hasComponent(entity, Surface)) return true;
    if (depth == hierarchy.max_depth) return false;
    for (world.getChildren(entity) orelse &.{}) |child| {
        if (child != searched and hasMesh(world, child, null, depth + 1)) return true;
    }
    return false;
}
