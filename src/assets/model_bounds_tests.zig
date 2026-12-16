//! `assets/model_bounds.zig`: the hidden `MeshBounds` follows the
//! `MeshRenderer`, asks the measurer once per reference and generation, and
//! never outlives the model it describes.
const std = @import("std");
const model_bounds = @import("model_bounds.zig");
const gltf = @import("gltf.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;

/// A measurer that knows two files and counts what it is asked.
const Measurer = struct {
    asks: usize = 0,

    fn lookup(self: *Measurer) model_bounds.Lookup {
        return .{ .ctx = self, .boundsFn = measure };
    }

    fn measure(ctx: *anyopaque, reference: []const u8) ?gltf.Bounds {
        const self: *Measurer = @ptrCast(@alignCast(ctx));
        self.asks += 1;
        if (std.mem.eql(u8, reference, "assets/post.glb")) return .{ .min = .{ -0.1, 0, -0.1 }, .max = .{ 0.1, 2.4, 0.1 } };
        if (std.mem.eql(u8, reference, "assets/post.glb#Top")) return .{ .min = .{ -0.1, 2, -0.1 }, .max = .{ 0.1, 2.4, 0.1 } };
        return null;
    }
};

fn withMesh(world: *World, name: []const u8, mesh: []const u8) !@import("../ecs/world.zig").Entity {
    const entity = try world.createNamedEntity(name);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

test "a model is measured once, and a primitive never" {
    var world = World.init(allocator);
    defer world.deinit();
    const post = try withMesh(&world, "Post", "assets/post.glb");
    const cube = try withMesh(&world, "Cube", "cube");
    var measurer = Measurer{};

    model_bounds.sync(&world, measurer.lookup(), 1);
    const box = model_bounds.of(&world, post) orelse return error.NotMeasured;
    try std.testing.expectEqual(@as(f32, 2.4), box.max[1]);
    try std.testing.expect(model_bounds.of(&world, cube) == null);
    try std.testing.expect(!world.hasComponent(cube, model_bounds.MeshBounds));

    // Nothing changed: nothing is asked again.
    model_bounds.sync(&world, measurer.lookup(), 1);
    model_bounds.sync(&world, measurer.lookup(), 1);
    try std.testing.expectEqual(@as(usize, 1), measurer.asks);

    // A new generation (a file or a sidecar changed) re-measures.
    model_bounds.sync(&world, measurer.lookup(), 2);
    try std.testing.expectEqual(@as(usize, 2), measurer.asks);
}

test "the measurement follows the reference, and leaves with the model" {
    var world = World.init(allocator);
    defer world.deinit();
    const post = try withMesh(&world, "Post", "assets/post.glb");
    var measurer = Measurer{};
    model_bounds.sync(&world, measurer.lookup(), 1);

    // A `#Node` selector is its own measurement.
    world.getComponentMut(post, components.MeshRenderer).?.setMesh("assets/post.glb#Top");
    model_bounds.sync(&world, measurer.lookup(), 1);
    try std.testing.expectEqual(@as(f32, 2), model_bounds.of(&world, post).?.min[1]);

    // Turned into a cube: the model's box is gone, not left behind.
    world.getComponentMut(post, components.MeshRenderer).?.setMesh("cube");
    model_bounds.sync(&world, measurer.lookup(), 1);
    try std.testing.expect(!world.hasComponent(post, model_bounds.MeshBounds));

    // ...and so is one whose MeshRenderer was removed, among several.
    const others = [_]@import("../ecs/world.zig").Entity{
        try withMesh(&world, "A", "assets/post.glb"),
        try withMesh(&world, "B", "assets/post.glb"),
        try withMesh(&world, "C", "assets/post.glb"),
    };
    model_bounds.sync(&world, measurer.lookup(), 1);
    world.removeComponent(others[0], components.MeshRenderer);
    world.removeComponent(others[2], components.MeshRenderer);
    model_bounds.sync(&world, measurer.lookup(), 1);
    try std.testing.expect(!world.hasComponent(others[0], model_bounds.MeshBounds));
    try std.testing.expect(model_bounds.of(&world, others[1]) != null);
    try std.testing.expect(!world.hasComponent(others[2], model_bounds.MeshBounds));
}

test "a file that cannot be measured keeps the stand-in and is not asked about every frame" {
    var world = World.init(allocator);
    defer world.deinit();
    const broken = try withMesh(&world, "Broken", "assets/missing.glb");
    var measurer = Measurer{};
    model_bounds.sync(&world, measurer.lookup(), 1);
    model_bounds.sync(&world, measurer.lookup(), 1);
    try std.testing.expect(model_bounds.of(&world, broken) == null);
    try std.testing.expectEqual(@as(usize, 1), measurer.asks);
}

test "only a model file is a model reference" {
    try std.testing.expect(model_bounds.isModelReference("assets/fox.glb"));
    try std.testing.expect(model_bounds.isModelReference("assets/level.gltf#Floor"));
    try std.testing.expect(!model_bounds.isModelReference("cube"));
    try std.testing.expect(!model_bounds.isModelReference(""));
    try std.testing.expect(!model_bounds.isModelReference("assets/textures/crate.png"));
}
