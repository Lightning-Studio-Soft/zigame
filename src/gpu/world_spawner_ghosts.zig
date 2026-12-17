//! **What a Spawner will make, drawn before it starts** (docs/EDITOR.md →
//! "Spawners"): while a Spawner has not ticked yet (the editor is stopped,
//! or Stop just put the scene back), every copy of its burst is drawn where
//! Play will put it, in the size and colour its `Transform` and `Material`
//! variation rows give it. Nothing is in the world: the scene holds one
//! spawner and its template, and the preview picks the spawner for a click on
//! a copy (`editor/drawer_picking.pickGhost`). A template drawn from a model
//! file shows no copies until Play; a primitive one (sphere, cube, ...) does.
//! Called by `world_instances.collectInstances` once a frame.
const std = @import("std");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const gpu_types = @import("gpu_types.zig");
const world_renderer = @import("world_renderer.zig");

const spawner_mod = components.spawner_mod;
const layout = spawner_mod.layout;
const Transform = components.Transform;
const Material = components.MaterialComponent;
const Primitive = world_renderer.Primitive;
const WorldRenderer = world_renderer.WorldRenderer;
const Vec = math.Vec;

/// Most copies of one spawner drawn before Play: past this the preview
/// shows the first ones, and Play makes them all.
pub const max_ghosts: u32 = 20_000;

/// Draw every not-yet-started Spawner's burst where it will start.
pub fn collect(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    for (world.entitiesWith(components.Spawner)) |entity| {
        const settings = world.getComponent(entity, components.Spawner) orelse continue;
        if (settings.started) continue;
        const shown = @min(spawner_mod.shownCopies(world, entity), max_ghosts);
        if (shown == 0 or !world.isAlive(settings.prefab)) continue;
        const renderer = world.getComponent(settings.prefab, components.MeshRenderer) orelse continue;
        if (!renderer.visible) continue;
        const primitive = Primitive.fromName(renderer.getMesh()) orelse continue;
        const here = world.getComponent(entity, Transform) orelse continue;
        const shape = world.getComponent(settings.prefab, Transform) orelse continue;
        const mesh = try self.meshBuffer(primitive);
        const choice = self.materialChoice(renderer.getMaterial());
        const worn: ?*const Material = world.getComponent(settings.prefab, Material) orelse self.materialFileFor(renderer.getMaterial());
        const flags = gpu_types.InstanceData.Flags{ .receive_shadows = renderer.receive_shadows };
        const seed = settings.seedFor(entity);
        const placement = settings.layoutSettings();
        for (0..shown) |slot| {
            const index: u32 = @intCast(slot);
            var transform = shape.*;
            const start = layout.startPosition(here.position, placement, seed, index);
            transform.position = .{ start[0], start[1], start[2], transform.position[3] };
            var surface: Material = if (worn) |material| material.* else .{};
            const tinted = vary(settings, seed, index, &transform, &surface);
            const overrides: ?*const Material = if (tinted or worn != null) &surface else null;
            const model = transform.toMat4();
            const material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
            _ = try self.pushDraw(mesh, model, model, material, flags, renderer.cast_shadows, camera_pos, null, 0, self.mesh_bounds[@backingInt(primitive)]);
        }
    }
}

/// Copy `index`'s own value of each row that names a `Transform` or a
/// `Material` field, as Play will give it (`spawner.vary`); whether one
/// changed the material.
fn vary(settings: *const components.Spawner, seed: u64, index: u32, transform: *Transform, surface: *Material) bool {
    var tinted = false;
    for (settings.variationRows(), 0..) |*row, row_index| {
        const text = row.getField();
        const dot = std.mem.indexOfScalar(u8, text, '.') orelse continue;
        const component = text[0..dot];
        const field = text[dot + 1 ..];
        const lanes = layout.draw(seed, index, row_index, row);
        if (std.mem.eql(u8, component, "Transform")) {
            const descriptor = find(components.transform_mod.meta.fields, field) orelse continue;
            layout.write(@ptrCast(transform), descriptor, lanes);
        } else if (std.mem.eql(u8, component, "Material")) {
            const descriptor = find(components.material_mod.meta.fields, field) orelse continue;
            layout.write(@ptrCast(surface), descriptor, lanes);
            tinted = true;
        }
    }
    return tinted;
}

fn find(fields: []const component_meta.FieldDescriptor, name: []const u8) ?*const component_meta.FieldDescriptor {
    for (fields) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, name)) return descriptor;
    }
    return null;
}
