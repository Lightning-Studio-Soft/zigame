//! `harness/dense_scene.zig`: the town and forest that mesh order, detail
//! levels, compressed textures and occlusion are measured on is the scene its
//! doc names, and the same bytes every time.
const std = @import("std");
const dense_scene = @import("dense_scene.zig");
const dense_models = @import("dense_models.zig");
const gltf = @import("../assets/gltf.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;

test "dense_scene: a few thousand models, thirty-six of them distinct, in a scene that loads" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const json = try dense_scene.sceneJson(allocator, .street);
    defer allocator.free(json);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, json);
    try std.testing.expectEqual(try dense_scene.entityCount(allocator), world.entityCount());
    try std.testing.expect(world.entityCount() > 3500);

    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(allocator);
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        const name = world.getComponent(entity, components.MeshRenderer).?.getMesh();
        if (std.mem.startsWith(u8, name, dense_scene.asset_dir)) try used.put(allocator, name, {});
    }
    try std.testing.expectEqual(@as(usize, 36), dense_models.models.len);
    try std.testing.expectEqual(dense_models.models.len, used.count());
}

test "dense_scene: every corner of a house faces the way its side does, the leaned tiles of its roof too" {
    const house = for (dense_models.models) |entry| {
        if (entry.family == .house) break entry;
    } else unreachable;
    const bytes = try dense_models.glb(allocator, house, 16);
    defer allocator.free(bytes);
    var diag = gltf.Diag{};
    var model = try gltf.parse(allocator, bytes, null, &diag);
    defer model.deinit();
    var leaned: usize = 0;
    for (model.primitives) |primitive| {
        var index: usize = 0;
        while (index < primitive.mesh.indices.len) : (index += 3) {
            const corners = primitive.mesh.indices[index..][0..3];
            const a = primitive.mesh.vertices[corners[0]];
            const b = primitive.mesh.vertices[corners[1]];
            const c = primitive.mesh.vertices[corners[2]];
            const u = [3]f32{ b.px - a.px, b.py - a.py, b.pz - a.pz };
            const v = [3]f32{ c.px - a.px, c.py - a.py, c.pz - a.pz };
            const face = [3]f32{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] };
            const long = @sqrt(face[0] * face[0] + face[1] * face[1] + face[2] * face[2]);
            for (corners) |corner| {
                const at = primitive.mesh.vertices[corner];
                errdefer std.debug.print("a side that faces {d:.3} {d:.3} {d:.3} has a corner that faces {d:.3} {d:.3} {d:.3}\n", .{ face[0] / long, face[1] / long, face[2] / long, at.nx, at.ny, at.nz });
                try std.testing.expectApproxEqAbs(@as(f32, 1), (face[0] * at.nx + face[1] * at.ny + face[2] * at.nz) / long, 2e-3);
                try std.testing.expectApproxEqAbs(@as(f32, 1), at.nx * at.nx + at.ny * at.ny + at.nz * at.nz, 2e-3);
                leaned += @intFromBool(@abs(at.nx) > 0.1 and @abs(at.ny) > 0.1);
            }
        }
    }
    try std.testing.expect(leaned > 1000);
}

test "dense_scene: a model faces outward everywhere and is, the same bytes twice" {
    const crate = for (dense_models.models) |entry| {
        if (entry.family == .crate) break entry;
    } else unreachable;
    const bytes = try dense_models.glb(allocator, crate, 16);
    defer allocator.free(bytes);
    const again = try dense_models.glb(allocator, crate, 16);
    defer allocator.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
    var diag = gltf.Diag{};
    var model = try gltf.parse(allocator, bytes, null, &diag);
    defer model.deinit();
    for (model.primitives) |primitive| {
        var index: usize = 0;
        while (index < primitive.mesh.indices.len) : (index += 3) {
            const corners = primitive.mesh.indices[index..][0..3];
            const a = primitive.mesh.vertices[corners[0]];
            const b = primitive.mesh.vertices[corners[1]];
            const c = primitive.mesh.vertices[corners[2]];
            const u = [3]f32{ b.px - a.px, b.py - a.py, b.pz - a.pz };
            const v = [3]f32{ c.px - a.px, c.py - a.py, c.pz - a.pz };
            const face = [3]f32{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] };
            try std.testing.expect(face[0] * a.nx + face[1] * a.ny + face[2] * a.nz > 0);
        }
    }
}
