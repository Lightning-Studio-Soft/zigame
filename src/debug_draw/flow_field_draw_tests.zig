//! The `flow_field` debug-draw layer (docs/SCALE.md): a crowd's
//! region and its field on vertices, with no device — the same instrument
//! `builder_tests.zig` measures the other layers with.
const std = @import("std");
const math = @import("../math/vec.zig");
const builder_mod = @import("builder.zig");
const pen_mod = @import("pen.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const components = @import("../components/mod.zig");
const crowd = @import("../crowd/crowd.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const Builder = builder_mod.Builder;
const Toggles = builder_mod.Toggles;
const View = pen_mod.View;
const Batch = overlay_batch.Batch;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Looking straight down -Y from y = 50: x and z are exact.
fn topView() View {
    const view = math.lookToRh(math.vec3(0, 50, 0), math.vec3(0, -1, 0), math.vec3(0, 0, -1));
    const proj = math.orthographicOffCenterRh(-30 * 800.0 / 600.0, 30 * 800.0 / 600.0, 30, -30, 0.1, 200);
    return View.init(view, proj, 800, 600);
}

const Scene = struct {
    world: World,
    batch: Batch,
    builder: Builder,
    crowds: crowd.Crowds,

    fn init() Scene {
        var crowds = crowd.Crowds.init(allocator, std.testing.io);
        crowds.threads = 1;
        return .{ .world = World.init(allocator), .batch = Batch.init(allocator), .builder = Builder.init(allocator), .crowds = crowds };
    }

    fn deinit(self: *Scene) void {
        self.crowds.deinit();
        self.builder.deinit();
        self.batch.deinit();
        self.world.deinit();
    }

    fn draw(self: *Scene, toggles: Toggles) !builder_mod.Stats {
        self.batch.reset();
        return self.builder.build(&self.batch, .{ .world = &self.world, .physics = null, .toggles = toggles, .view = topView() });
    }

    /// Whether any vertex of the batch lies within `radius` of `(x, z)` on the ground plane.
    fn anyVertexNear(self: *const Scene, px: f32, pz: f32, radius: f32) bool {
        for (self.batch.lines.items) |vertex| {
            const dx = vertex.position[0] - px;
            const dz = vertex.position[2] - pz;
            if (dx * dx + dz * dz <= radius * radius) return true;
        }
        return false;
    }
};

fn crowdWorld(scene: *Scene) !u32 {
    const swarm = try scene.world.createNamedEntity("Swarm");
    try scene.world.setComponent(swarm, Transform, .{ .position = math.vec3(0, 0, 0) });
    var settings = components.Crowd{ .capacity = 100, .region_size = 20, .cell_size = 1 };
    settings.setTargetTag("base");
    try scene.world.setComponent(swarm, components.Crowd, settings);
    const base = try scene.world.createNamedEntity("Base");
    try scene.world.setComponent(base, Transform, .{ .position = math.vec3(8, 0, 0) });
    try scene.world.setComponent(base, components.Tag, components.Tag.init("base"));
    const wall = try scene.world.createNamedEntity("Wall");
    try scene.world.setComponent(wall, Transform, .{ .position = math.vec3(3, 1, 0) });
    try scene.world.setComponent(wall, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 1, 3) });
    try scene.world.setComponent(wall, components.RigidBody, .{ .motion = .static });
    return swarm;
}

test "the flow_field layer draws the region, a direction per cell, the wall's cells crossed and the target ringed" {
    var scene = Scene.init();
    defer scene.deinit();
    _ = try crowdWorld(&scene);
    try scene.crowds.sync(&scene.world);
    // The field is integrated at sync; a step on top changes nothing drawn.
    try scene.crowds.tick(&scene.world, 1.0 / 30.0);

    const off = try scene.draw(.{});
    try expectEqual(@as(usize, 0), off.vertices);
    const on = try scene.draw(.{ .flow_field = true });
    try expectEqual(@as(u32, 1), on.shapes);
    // The region's corner, a cell against the wall, the target cell: all drawn.
    try expect(scene.anyVertexNear(-10, -10, 0.6));
    try expect(scene.anyVertexNear(3.5, 0.5, 0.7));
    try expect(scene.anyVertexNear(8.5, 0.5, 0.7));
    // 400 cells, most with a direction: a line each, two vertices a line.
    try expect(on.vertices > 400);
    try expect(!on.truncated);

    // The other layers do not draw it, and a crowd the table has not made
    // yet draws nothing at all (no handle, nothing to read).
    const others = try scene.draw(Toggles.all.without(.{ .flow_field = true }));
    try expect(others.vertices < on.vertices);
    var bare = Scene.init();
    defer bare.deinit();
    _ = try crowdWorld(&bare);
    const nothing = try bare.draw(.{ .flow_field = true });
    try expectEqual(@as(usize, 0), nothing.vertices);
}

test "a big field is sampled, never truncated" {
    var scene = Scene.init();
    defer scene.deinit();
    const swarm = try scene.world.createNamedEntity("Swarm");
    try scene.world.setComponent(swarm, Transform, .{ .position = math.vec3(0, 0, 0) });
    var settings = components.Crowd{ .capacity = 10, .region_size = 512, .cell_size = 1 };
    settings.setTargetTag("base");
    try scene.world.setComponent(swarm, components.Crowd, settings);
    const base = try scene.world.createNamedEntity("Base");
    try scene.world.setComponent(base, Transform, .{ .position = math.vec3(100, 0, 100) });
    try scene.world.setComponent(base, components.Tag, components.Tag.init("base"));
    try scene.crowds.sync(&scene.world);
    try scene.crowds.tick(&scene.world, 1.0 / 30.0);
    const on = try scene.draw(.{ .flow_field = true });
    try expect(!on.truncated);
    // 262,144 cells sampled to at most `max_flow_cells` lines (plus the region).
    try expect(on.vertices <= builder_mod.max_flow_cells * 2 + 8);
    try expect(on.vertices > 1000);
}
