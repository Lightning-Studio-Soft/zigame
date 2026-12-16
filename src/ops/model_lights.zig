//! **A model's lights, stood in the scene with it** (docs/ASSETS.md → "Lights
//! in a model"): each lamp a glTF holds becomes a `Light` entity under the
//! model's own, where the file has it.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const gltf_lights = @import("../assets/gltf_lights.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Session = ops_mod.Session;

/// What came of it, for the import's answer.
pub const Placed = struct {
    count: usize = 0,
    /// Suns left out: the scene has one.
    suns: usize = 0,
    /// Lamps left out: an entity has no room for more.
    over: usize = 0,
};

/// Make the lights of the model in `bytes` under `parent`. `root` is what the
/// file's import settings do to the model.
pub fn place(session: *Session, parent: Entity, bytes: []const u8, root: math.Mat) api.Error!Placed {
    var arena = std.heap.ArenaAllocator.init(session.allocator);
    defer arena.deinit();
    const lights = try gltf_lights.read(arena.allocator(), bytes);
    var placed = Placed{};
    for (lights) |*light| {
        if (light.kind == .directional and hasSun(session)) {
            placed.suns += 1;
            continue;
        }
        if (placed.count == world_mod.Children.max_children) {
            placed.over += 1;
            continue;
        }
        const made = session.world.createNamedEntity(light.name) catch return error.OutOfMemory;
        errdefer session.world.destroyEntity(made);
        session.world.setParent(made, parent) catch return error.OutOfMemory;
        session.world.setComponent(made, components.Transform, .{
            .position = light.position(root),
            .rotation = light.rotation(root),
        }) catch return error.OutOfMemory;
        session.world.setComponent(made, components.LightComponent, .{
            .kind = switch (light.kind) {
                .directional => .directional,
                .point => .point,
                .spot => .spot,
            },
            .color = .{ light.color[0], light.color[1], light.color[2], 1 },
            .intensity = light.intensity,
            .range = light.range,
            .inner_cone = light.inner_cone,
            .outer_cone = light.outer_cone,
        }) catch return error.OutOfMemory;
        session.recordEvent(.spawn, made, "{}");
        placed.count += 1;
    }
    return placed;
}

/// How many lights the model in `bytes` holds.
pub fn count(allocator: Allocator, bytes: []const u8) error{OutOfMemory}!usize {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return (try gltf_lights.read(arena.allocator(), bytes)).len;
}

fn hasSun(session: *const Session) bool {
    for (session.world.entitiesWith(components.LightComponent)) |entity| {
        const light = session.world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.kind == .directional) return true;
    }
    return false;
}
