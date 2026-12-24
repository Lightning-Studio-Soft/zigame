//! Tests for `footprint.lowestPoint`: what a prefab dropped on the floor stands
//! on.
const std = @import("std");
const footprint = @import("footprint.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expectApprox = std.testing.expectApproxEqAbs;
const expectEqual = std.testing.expectEqual;

fn place(world: *World, position: [3]f32, scale: [3]f32) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{
        .position = math.vec3(position[0], position[1], position[2]),
        .scale = math.vec3(scale[0], scale[1], scale[2]),
    });
    return entity;
}

fn mesh(world: *World, entity: Entity, name: []const u8) !void {
    var renderer = components.MeshRenderer{};
    renderer.setMesh(name);
    try world.setComponent(entity, components.MeshRenderer, renderer);
}

test "a primitive's bottom is its box under the entity's scale" {
    var world = World.init(allocator);
    defer world.deinit();
    const cube = try place(&world, .{ 1, 3, 0 }, .{ 2, 4, 2 });
    try mesh(&world, cube, "cube");
    try expectApprox(@as(f32, 1), footprint.lowestPoint(&world, cube, null).?, 1e-5);
    // A flat plane's bottom is its own height.
    const floor = try place(&world, .{ 0, -2, 0 }, .{ 1, 1, 1 });
    try mesh(&world, floor, "plane");
    try expectApprox(@as(f32, -2), footprint.lowestPoint(&world, floor, null).?, 1e-5);
    // A hidden mesh does not stand on anything.
    world.getComponentMut(cube, components.MeshRenderer).?.visible = false;
    try expectEqual(@as(?f32, null), footprint.lowestPoint(&world, cube, null));
}

test "how high and how low somebody is drawn is their mesh in the world, whatever carries it" {
    var world = World.init(allocator);
    defer world.deinit();
    const cube = try place(&world, .{ 1, 3, 0 }, .{ 2, 4, 2 });
    try expectEqual(@as(?[2]f32, null), footprint.drawnSpan(&world, cube, null));
    try mesh(&world, cube, "cube");
    var span = footprint.drawnSpan(&world, cube, null).?;
    try expectApprox(@as(f32, 1), span[0], 1e-5);
    try expectApprox(@as(f32, 5), span[1], 1e-5);
    // A parent's place and scale count.
    const lift = try place(&world, .{ 0, 10, 0 }, .{ 1, 0.5, 1 });
    try world.setParent(cube, lift);
    span = footprint.drawnSpan(&world, cube, null).?;
    try expectApprox(@as(f32, 10.5), span[0], 1e-4);
    try expectApprox(@as(f32, 12.5), span[1], 1e-4);
    // Hidden is not drawn.
    world.getComponentMut(cube, components.MeshRenderer).?.visible = false;
    try expectEqual(@as(?[2]f32, null), footprint.drawnSpan(&world, cube, null));
}

test "a character's capsule is centred on it, upright and unscaled; the lower of mesh and capsule wins" {
    // The platformer's player: a 1 m cube scaled [0.8, 1, 0.8] and a 1 m
    // capsule, both centred at y 0.6 — its feet are at 0.1.
    var world = World.init(allocator);
    defer world.deinit();
    const player = try place(&world, .{ 0, 0.6, 2 }, .{ 0.8, 1, 0.8 });
    try mesh(&world, player, "cube");
    try world.setComponent(player, components.CharacterBody, .{ .radius = 0.35, .height = 1 });
    try expectApprox(@as(f32, 0.1), footprint.lowestPoint(&world, player, null).?, 1e-5);
    // A taller capsule reaches lower than the mesh.
    world.getComponentMut(player, components.CharacterBody).?.height = 1.8;
    try expectApprox(@as(f32, -0.3), footprint.lowestPoint(&world, player, null).?, 1e-5);
    // Scale is the mesh's business, never the capsule's.
    world.getComponentMut(player, Transform).?.scale = math.vec3(1, 3, 1);
    try expectApprox(@as(f32, -0.9), footprint.lowestPoint(&world, player, null).?, 1e-5);
}

test "colliders count around their offset, scaled only when they say so; a plane collider has no bottom" {
    var world = World.init(allocator);
    defer world.deinit();
    const crate = try place(&world, .{ 0, 5, 0 }, .{ 1, 2, 1 });
    try world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5), .offset = math.vec3(0, -1, 0) });
    try expectApprox(@as(f32, 3.5), footprint.lowestPoint(&world, crate, null).?, 1e-5);
    world.getComponentMut(crate, components.Collider).?.scaled = true;
    try expectApprox(@as(f32, 2), footprint.lowestPoint(&world, crate, null).?, 1e-5);
    const ball = try place(&world, .{ 0, 2, 0 }, .{ 1, 1, 1 });
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.25 });
    try expectApprox(@as(f32, 1.75), footprint.lowestPoint(&world, ball, null).?, 1e-5);
    const pill = try place(&world, .{ 0, 2, 0 }, .{ 1, 1, 1 });
    try world.setComponent(pill, components.Collider, .{ .shape = .capsule, .radius = 0.3, .height = 2 });
    try expectApprox(@as(f32, 1), footprint.lowestPoint(&world, pill, null).?, 1e-5);
    const ground = try place(&world, .{ 0, 0, 0 }, .{ 1, 1, 1 });
    try world.setComponent(ground, components.Collider, .{ .shape = .plane });
    try expectEqual(@as(?f32, null), footprint.lowestPoint(&world, ground, null));
}

test "a rotated box reports its lowest corner, and a child below the root is the instance's feet" {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try place(&world, .{ 0, 2, 0 }, .{ 1, 1, 1 });
    try mesh(&world, root, "cube");
    // A 45° turn about Z puts a corner √2/2 below the centre.
    world.getComponentMut(root, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), std.math.pi / 4.0);
    try expectApprox(@as(f32, 2 - std.math.sqrt2 / 2.0), footprint.lowestPoint(&world, root, null).?, 1e-4);
    world.getComponentMut(root, Transform).?.rotation = math.qidentity;
    const leg = try place(&world, .{ 0, -1, 0 }, .{ 1, 1, 1 });
    try world.setParent(leg, root);
    try mesh(&world, leg, "cylinder");
    // The leg sits a metre under the root: 2 - 1 - 0.5.
    try expectApprox(@as(f32, 0.5), footprint.lowestPoint(&world, root, null).?, 1e-5);
    // Nothing with a size: no feet.
    const empty = try place(&world, .{ 0, 0, 0 }, .{ 1, 1, 1 });
    try expectEqual(@as(?f32, null), footprint.lowestPoint(&world, empty, null));
}

const Measurer = struct {
    fn bounds(ctx: *anyopaque, reference: []const u8) ?gltf.Bounds {
        _ = ctx;
        if (!std.mem.eql(u8, reference, "assets/tree.glb")) return null;
        // A model whose origin is its foot: it stands on its origin.
        return .{ .min = .{ -1, 0, -1 }, .max = .{ 1, 4, 1 } };
    }
};

test "a glTF model counts by its measured box, from the world or from the host" {
    var world = World.init(allocator);
    defer world.deinit();
    const tree = try place(&world, .{ 0, 1, 0 }, .{ 1, 2, 1 });
    try mesh(&world, tree, "assets/tree.glb");
    // Nobody measured it and there is no host: it does not count.
    try expectEqual(@as(?f32, null), footprint.lowestPoint(&world, tree, null));
    var anything: u8 = 0;
    const lookup = model_bounds.Lookup{ .ctx = &anything, .boundsFn = Measurer.bounds };
    try expectApprox(@as(f32, 1), footprint.lowestPoint(&world, tree, lookup).?, 1e-5);
    // A measurement already on the entity wins over the host.
    try world.setComponent(tree, model_bounds.MeshBounds, .{ .min = .{ -1, -1, -1 }, .max = .{ 1, 1, 1 }, .measured = true });
    try expectApprox(@as(f32, -1), footprint.lowestPoint(&world, tree, lookup).?, 1e-5);
}

test "every primitive the renderer draws has a half extent, and nothing else does" {
    for ([_][]const u8{ "cube", "sphere", "cylinder", "cone" }) |name| {
        const half: [4]f32 = footprint.primitiveHalfExtent(name).?;
        try expectApprox(@as(f32, 0.5), half[1], 1e-6);
    }
    const plane: [4]f32 = footprint.primitiveHalfExtent("plane").?;
    try expectApprox(@as(f32, 0), plane[1], 1e-6);
    try expectApprox(@as(f32, footprint.plane_size / 2), plane[0], 1e-6);
    const torus: [4]f32 = footprint.primitiveHalfExtent("torus").?;
    try expectApprox(@as(f32, 0.15), torus[1], 1e-6);
    try expectEqual(@as(?math.Vec, null), footprint.primitiveHalfExtent("assets/x.glb"));
    try expectEqual(@as(?math.Vec, null), footprint.primitiveHalfExtent(""));
}
