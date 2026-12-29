//! **Frustum culling on a real device** (docs/RENDERING.md → "Culling"):
//! what the camera cannot see is not drawn — counted in `frameStats` — and a
//! culled frame is still the picture of the same frame drawn whole, shadows
//! of the unseen included.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;

fn addMesh(world: *World, mesh: []const u8, material: []const u8, position: math.Vec, cast_shadows: bool) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    var renderer = components.MeshRenderer{ .cast_shadows = cast_shadows };
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// Looking down -Z from 6 m up the Z axis, 1.5 m above the ground.
const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 1.5, 6, 0 },
    .forward = .{ 0, 0, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

const width: u32 = 96;
const height: u32 = 64;

fn render(renderer: *world_renderer.WorldRenderer, world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    return headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// The same world rendered with culling on and off, both frames returned
/// (culled first) and the culled render's stats.
const Pair = struct {
    culled: []u8,
    whole: []u8,
    stats: world_renderer.FrameStats,

    fn deinit(self: Pair) void {
        allocator.free(self.culled);
        allocator.free(self.whole);
    }
};

fn renderBoth(world: *const World) !Pair {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const culled = try render(&renderer, world);
    errdefer allocator.free(culled);
    const stats = renderer.frameStats();
    renderer.culling_enabled = false;
    const whole = try render(&renderer, world);
    return .{ .culled = culled, .whole = whole, .stats = stats };
}

/// Mean luma of the pixel rectangle `[x0, x1) x [y0, y1)`.
fn meanLuma(pixels: []const u8, x0: u32, x1: u32, y0: u32, y1: u32) f64 {
    var sum: f64 = 0;
    var count: f64 = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const index = (y * width + x) * 4;
            sum += 0.299 * @as(f64, @floatFromInt(pixels[index])) + 0.587 * @as(f64, @floatFromInt(pixels[index + 1])) + 0.114 * @as(f64, @floatFromInt(pixels[index + 2]));
            count += 1;
        }
    }
    return sum / count;
}

test "ten cubes behind the camera draw no triangle; the ten in front draw all of theirs" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    // In front, and behind the camera (z = 6): no shadow, no light to cast
    // one from anyway — nothing about them can reach the picture.
    for (0..10) |index| {
        const x: f32 = @as(f32, @floatFromInt(index)) - 4.5;
        _ = try addMesh(&world, "cube", "blue", math.vec3(x * 0.6, 0.5, -2), false);
        _ = try addMesh(&world, "cube", "red", math.vec3(x * 0.6, 0.5, 12), false);
    }
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const pixels = try render(&renderer, &world);
    defer allocator.free(pixels);
    const stats = renderer.frameStats();
    try std.testing.expectEqual(@as(u64, 10 * 12), stats.triangles);
    try std.testing.expectEqual(@as(u64, 10), stats.instances);
    try std.testing.expectEqual(@as(u32, 10), stats.culled.meshes);
    try std.testing.expectEqual(@as(u32, 0), stats.culled.shadow_only);
}

test "a culled frame is the picture of the same frame drawn whole" {
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-40)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
    _ = try addMesh(&world, "plane", "ground", math.vec3(0, 0, 0), true);
    // Every primitive, some in view, some beside it, some behind.
    const meshes = [_][]const u8{ "cube", "sphere", "cylinder", "cone", "torus" };
    for (meshes, 0..) |mesh, index| {
        const x: f32 = @as(f32, @floatFromInt(index)) * 1.3 - 2.6;
        _ = try addMesh(&world, mesh, "orange", math.vec3(x, 0.5, 0), true);
        _ = try addMesh(&world, mesh, "green", math.vec3(x * 6, 0.5, -1), true);
        _ = try addMesh(&world, mesh, "white", math.vec3(x, 0.5, 20), true);
    }
    const pair = try renderBoth(&world);
    defer pair.deinit();
    try std.testing.expect(pair.stats.culled.meshes > 0);
    try reference_picture.expectSame(pair.whole, pair.culled);
}

test "a caster behind the camera still throws its shadow into the picture" {
    var world = World.init(allocator);
    defer world.deinit();
    // The sun shines FORWARD (along -Z) and down, so a wall behind the camera
    // shades the ground in front of it.
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-35)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    _ = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), false);
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, .{ .position = math.vec3(0, 2, 8), .scale = math.vec3(12, 4, 0.5) });
    var wall_mesh = components.MeshRenderer{};
    wall_mesh.setMesh("cube");
    try world.setComponent(wall, components.MeshRenderer, wall_mesh);

    const pair = try renderBoth(&world);
    defer pair.deinit();
    // The wall is out of view but casts: kept for the shadow pass only.
    try std.testing.expectEqual(@as(u32, 1), pair.stats.culled.shadow_only);
    try std.testing.expectEqual(@as(u32, 1), pair.stats.culled.meshes);
    try reference_picture.expectSame(pair.whole, pair.culled);

    // And the shadow is really there: without the wall casting, the ground
    // at the bottom of the frame is brighter.
    const shaded = meanLuma(pair.culled, 0, width, height - 12, height);
    const wall_renderer = world.getComponentMut(wall, components.MeshRenderer) orelse return error.NoWall;
    wall_renderer.cast_shadows = false;
    const lit = try renderBoth(&world);
    defer lit.deinit();
    const unshaded = meanLuma(lit.culled, 0, width, height - 12, height);
    try std.testing.expect(unshaded > shaded + 20);
    try std.testing.expectEqual(@as(u32, 0), lit.stats.culled.shadow_only);
}

test "sprites and particles behind the camera are culled, and the frame does not change" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try addMesh(&world, "plane", "ground", math.vec3(0, 0, 0), true);
    for (0..5) |index| {
        const x: f32 = @as(f32, @floatFromInt(index)) - 2;
        for ([_]f32{ -1, 14 }) |z| {
            const entity = try world.createEntity();
            try world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(x, 1, z)));
            try world.setComponent(entity, components.Sprite, .{ .size = .{ 0.6, 0.6, 0, 0 }, .color = .{ 1, 0.8, 0.2, 1 }, .billboard = index % 2 == 0 });
        }
    }
    for ([_]f32{ -1, 14 }) |z| {
        const fountain = try world.createEntity();
        try world.setComponent(fountain, Transform, Transform.ident.translate(math.vec3(0, 0.5, z)));
        try world.setComponent(fountain, components.ParticleEmitter, .{ .burst = 40, .rate = 0, .seed = 3 });
    }
    for (0..5) |_| particles.tick(&world, 1.0 / 60.0);

    const pair = try renderBoth(&world);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u32, 5), pair.stats.culled.sprites);
    try std.testing.expectEqual(@as(u32, 40), pair.stats.culled.particles);
    try reference_picture.expectSame(pair.whole, pair.culled);
}

/// Where a light shines `along`.
fn aimed(along: math.Vec) Transform {
    const way = math.normalize3(along);
    const axis = math.cross3(math.vec3(0, 0, -1), way);
    if (math.length3(axis)[0] < 1e-4) return Transform.ident;
    return Transform.ident.withRotation(math.normalize3(axis), std.math.acos(std.math.clamp(-way[2], -1, 1)));
}

test "a caster out of view keeps its shadow in the sun's far maps, and under a spot light" {
    for ([_]components.LightKind{ .directional, .spot }) |kind| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), false);
        world.getComponentMut(floor, Transform).?.scale = math.vec3(300, 1, 300);
        const light = try world.createNamedEntity("Light");
        const caster = try addMesh(&world, "cube", "white", math.vec3(0, 0, 0), true);
        if (kind == .directional) {
            // Four maps over 120 m, the nearest over by 15 m ahead. A block far to
            // the left of the picture throws its shadow on the middle of a wall
            // 50 m ahead.
            const wall = try addMesh(&world, "cube", "white", math.vec3(0, 20, -45), false);
            world.getComponentMut(wall, Transform).?.scale = math.vec3(200, 40, 1);
            const along = math.vec3(1, -0.2, -0.6);
            try world.setComponent(light, Transform, aimed(along));
            try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = 3, .shadow_cascades = 4, .shadow_distance = 120 });
            try world.setComponent(caster, Transform, .{ .position = math.vec3(0, 5, -44.5) - along * math.splat3(55), .scale = math.splat3(10) });
        } else {
            // Over the camera's shoulder, on the ground ahead of it.
            try world.setComponent(light, Transform, aimed(math.vec3(0, -0.3, -1)).translate(math.vec3(0, 5, 16)));
            try world.setComponent(light, components.LightComponent, .{ .kind = .spot, .intensity = 900, .range = 60, .outer_cone = 40 });
            try world.setComponent(caster, Transform, .{ .position = math.vec3(0, 3, 9), .scale = math.vec3(1, 1, 0.3) });
        }
        const pair = try renderBoth(&world);
        defer pair.deinit();
        var apart: usize = 0;
        for (0..width * height) |index| apart += @intFromBool(!std.mem.eql(u8, pair.whole[index * 4 ..][0..4], pair.culled[index * 4 ..][0..4]));
        std.debug.print("\n[culling] {s}: out of view {d}, for its shadow {d}, which is missing from {d} pixels\n", .{ @tagName(kind), pair.stats.culled.meshes, pair.stats.culled.shadow_only, apart });
        try std.testing.expectEqual(@as(u32, 1), pair.stats.culled.meshes);
        try std.testing.expectEqual(@as(usize, 0), apart);
        try std.testing.expectEqual(@as(u32, 1), pair.stats.culled.shadow_only);

        // And it is really there.
        world.getComponentMut(caster, components.MeshRenderer).?.cast_shadows = false;
        const lit = try renderBoth(&world);
        defer lit.deinit();
        var shaded: usize = 0;
        for (0..width * height) |index| shaded += @intFromBool(pair.culled[index * 4] + 20 < @as(u16, lit.culled[index * 4]));
        try std.testing.expect(shaded > 60);
    }
}

test "where shadows are soft, a caster further out of view still darkens the picture's edge" {
    // Straight down on a floor, from three metres to the left of the middle to
    // three to the right.
    var over: world_renderer.EntityCamera = .{ .pos = .{ 0, 3, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 1, .near = 0.1, .far = 100, .mode = .orthographic, .ortho_size = 2 };
    const device = try headless.sharedDevice();
    for ([_]components.LightKind{ .directional, .spot }, [_][3]f32{ .{ 0.05, 0.1, 0.15 }, .{ 0.7, 0.8, 0.9 } }) |kind, outs| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), false);
        world.getComponentMut(floor, Transform).?.scale = math.vec3(60, 1, 60);
        const light = try world.createEntity();
        const caster = try addMesh(&world, "cube", "white", math.vec3(0, 0, 0), true);
        world.getComponentMut(caster, Transform).?.scale = math.vec3(2, 0.02, 2);
        // The lamp hangs further to the left than the plate does. Its light goes
        // on under the floor, into the picture, where the view does not end there.
        if (kind == .spot) over.far = 3.2;
        try world.setComponent(light, Transform, aimed(math.vec3(0, -1, 0)).translate(math.vec3(-10, 16, 0)));
        try world.setComponent(light, components.LightComponent, if (kind == .directional)
            .{ .kind = .directional, .intensity = 1, .shadow_distance = 40, .shadow_softness = 4 }
        else
            .{ .kind = .spot, .intensity = 400, .range = 24, .outer_cone = 40, .shadow_softness = 1.4 });
        for (outs) |out| {
            // Eight metres up, the middle of its shadow's right edge `out` metres
            // to the left of the picture: the lamp throws it twice as far as the
            // plate is from under it.
            const right = if (kind == .directional) -3 - out else -10 + (7 - out) / 2;
            world.getComponentMut(caster, Transform).?.position = math.vec3(right - 1, 8, 0);
            var pictures: [3][]u8 = undefined;
            var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
            defer renderer.deinit();
            for (&pictures, 0..) |*picture, index| {
                renderer.culling_enabled = index == 0;
                world.getComponentMut(caster, components.MeshRenderer).?.cast_shadows = index != 2;
                picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, over.camera(), width, height, 0, null);
                if (index != 0) continue;
                try std.testing.expectEqual(@as(u32, 1), renderer.frameStats().culled.meshes);
                try std.testing.expectEqual(@as(u32, 1), renderer.frameStats().culled.shadow_only);
            }
            defer for (pictures) |picture| allocator.free(picture);
            try reference_picture.expectSame(pictures[1], pictures[0]);
            // And the edge is darker than with nothing there.
            const edge = [2]f64{ meanLuma(pictures[1], 0, 1, 24, 40), meanLuma(pictures[2], 0, 1, 24, 40) };
            std.debug.print("\n[culling] {s}, {d:.2} m out: the edge {d:.1}, with nothing there {d:.1}\n", .{ @tagName(kind), out, edge[0], edge[1] });
            try std.testing.expect(edge[0] + 2 < edge[1]);
        }
    }
}

/// Shows, wherever it is worn, the sun's shadow nine metres to the right.
const far_shader =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    let lit = sample_sun_shadow(vec3<f32>(9.0, 0.0, 2.0), vec3<f32>(0.0, 1.0, 0.0), 1.0);
    \\    return vec4<f32>(vec3<f32>(lit), 1.0);
    \\}
    \\
;

test "a shader of a person's own may show the shadow of a place out of view" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets/shaders");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shaders/far.wgsl", .data = far_shader });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, aimed(math.vec3(0, -1, 0)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .shadow_distance = 30 });
    const floor = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), false);
    world.getComponentMut(floor, Transform).?.scale = math.vec3(60, 1, 60);
    var material = components.MaterialComponent{};
    material.setShader("assets/shaders/far.wgsl");
    try world.setComponent(floor, components.MaterialComponent, material);
    // Beside the camera, nowhere near anything it sees.
    const caster = try addMesh(&world, "cube", "white", math.vec3(9, 4, 2), true);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    renderer.setInstance(device.instance);
    // The first frame, which builds the shader: a screenshot has no other.
    const culled = try render(&renderer, &world);
    defer allocator.free(culled);
    try std.testing.expectEqual(@as(u32, 1), renderer.frameStats().culled.shadow_only);
    const second = try render(&renderer, &world);
    defer allocator.free(second);
    try reference_picture.expectSame(culled, second);
    renderer.culling_enabled = false;
    const whole = try render(&renderer, &world);
    defer allocator.free(whole);
    try reference_picture.expectSame(whole, culled);
    world.getComponentMut(caster, components.MeshRenderer).?.cast_shadows = false;
    const lit = try render(&renderer, &world);
    defer allocator.free(lit);
    try std.testing.expect(meanLuma(culled, 0, width, height - 8, height) + 60 < meanLuma(lit, 0, width, height - 8, height));
    try std.testing.expectEqual(@as(u32, 0), renderer.custom_failures);
}

test "and it does in the first frame that shows the shader, however that comes about" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "assets/shaders", "assets/materials" }) |path| try tmp.dir.createDirPath(std.testing.io, path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shaders/far.wgsl", .data = far_shader });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/materials/far.json", .data = "{\"shader\": \"assets/shaders/far.wgsl\"}" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const Change = enum { put_on, put_on_an_outlined_one, by_a_material_file, its_file_edited, turned_to, come_near };
    for (std.enums.values(Change)) |change| {
        var world = World.init(allocator);
        defer world.deinit();
        const sun = try world.createEntity();
        try world.setComponent(sun, Transform, aimed(math.vec3(0, -1, 0)));
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .shadow_distance = 30 });
        _ = try addMesh(&world, "cube", "white", math.vec3(9, 4, 2), true);
        const plate = try addMesh(&world, "cube", "white", math.vec3(0, 0, 0), false);
        world.getComponentMut(plate, Transform).?.scale = math.vec3(4, 0.2, 4);
        var worn = components.MaterialComponent{};
        worn.setShader("assets/shaders/far.wgsl");
        switch (change) {
            .put_on, .by_a_material_file => {},
            .put_on_an_outlined_one => try world.setComponent(plate, components.Outline, .{}),
            .its_file_edited, .turned_to => try world.setComponent(plate, components.MaterialComponent, worn),
            .come_near => {
                try world.setComponent(plate, components.MaterialComponent, worn);
                try world.setComponent(plate, components.Lod, .{ .cull_distance = 20 });
            },
        }
        // What an outline is on is drawn, and its shader built, only in view.
        if (change == .turned_to) try world.setComponent(plate, components.Outline, .{});
        var renderers: [2]world_renderer.WorldRenderer = undefined;
        for (&renderers, 0..) |*renderer, index| {
            renderer.* = .init(allocator, device.device, device.queue);
            renderer.setAssetRoot(root);
            renderer.setInstance(device.instance);
            renderer.culling_enabled = index == 0;
        }
        defer for (&renderers) |*renderer| renderer.deinit();
        for (0..6) |step| {
            var view = camera;
            if (step < 2 and change == .turned_to) view.forward = .{ 0, 0, 1, 0 };
            if (step < 2 and change == .come_near) view.pos[2] = 46;
            if (step == 2) switch (change) {
                .put_on, .put_on_an_outlined_one => try world.setComponent(plate, components.MaterialComponent, worn),
                .by_a_material_file => world.getComponentMut(plate, components.MeshRenderer).?.setMaterial("assets/materials/far.json"),
                .its_file_edited => for (&renderers) |*renderer| renderer.invalidateAsset("assets/shaders/far.wgsl"),
                .turned_to, .come_near => {},
            };
            // Once nothing shows it, the shadow is of no more use than any out of view.
            if (step == 4) world.getComponentMut(plate, components.MeshRenderer).?.visible = false;
            if (step == 5) world.getComponentMut(plate, components.MeshRenderer).?.visible = true;
            var pictures: [2][]u8 = undefined;
            for (&pictures, &renderers) |*picture, *renderer| picture.* = try headless.renderToPixels(allocator, renderer, device.instance, &world, view.camera(), width, height, 0, null);
            defer for (pictures) |picture| allocator.free(picture);
            errdefer std.debug.print("\n[far shadow] {s}: frame {d} is not the one with nothing left out\n", .{ @tagName(change), step });
            try reference_picture.expectSame(pictures[1], pictures[0]);
            if (step > 2) try std.testing.expectEqual(@intFromBool(step != 4), renderers[0].frameStats().culled.shadow_only);
        }
    }
}

test "and it does in a mirror whose picture is taken again under many lamps" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets/shaders");
    // Nine metres to the left: the first of the mirror's six pictures looks to the right.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shaders/left.wgsl", .data =
        \\fn surface(in: Surface) -> vec4<f32> {
        \\    let lit = sample_sun_shadow(vec3<f32>(-9.0, 0.0, 2.0), vec3<f32>(0.0, 1.0, 0.0), 1.0);
        \\    return vec4<f32>(vec3<f32>(lit), 1.0);
        \\}
        \\
    });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, aimed(math.vec3(0, -1, 0)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .shadow_distance = 30 });
    const floor = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), false);
    world.getComponentMut(floor, Transform).?.scale = math.vec3(60, 1, 60);
    var material = components.MaterialComponent{};
    material.setShader("assets/shaders/left.wgsl");
    try world.setComponent(floor, components.MaterialComponent, material);
    const caster = try addMesh(&world, "cube", "white", math.vec3(-9, 4, 2), true);
    const ball = try addMesh(&world, "sphere", "white", math.vec3(0, 1.5, 0), false);
    world.getComponentMut(ball, Transform).?.scale = math.vec3(2.4, 2.4, 2.4);
    try world.setComponent(ball, components.MaterialComponent, .{ .metallic = 1, .roughness = 0 });
    const probe = try world.createEntity();
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 60, 60, 60, 0 }, .resolution = 64 });
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.3, 0.3, 0.3, 1 }, .shadow_lights = 40 });
    for (0..20) |index| {
        const lamp = try world.createEntity();
        const angle = @as(f32, @floatFromInt(index)) * 0.7;
        try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(@sin(angle) * 5, 2, @cos(angle) * 5)));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 2, .range = 3 });
    }
    var view = camera;
    view.pos = .{ 0, 1.5, 4.5, 0 };
    const side = 128;
    var pictures: [3][]u8 = .{ &.{}, &.{}, &.{} };
    defer for (pictures) |picture| allocator.free(picture);
    for (&pictures, 0..) |*picture, index| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(root);
        renderer.setInstance(device.instance);
        renderer.culling_enabled = index == 0;
        world.getComponentMut(caster, components.MeshRenderer).?.cast_shadows = index != 2;
        var target = try world_renderer.ColorTarget.create(device.device, side, side);
        defer target.deinit();
        for ([_]f32{ 0, 0, 0, 0.1, 0.1 }) |across| {
            // It moves, and its picture is taken again while the lamps' maps are in use.
            try world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(across, 1.5, 0)));
            try renderer.render(&world, view.camera(), &target, 0);
        }
        picture.* = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    }
    try reference_picture.expectSame(pictures[1], pictures[0]);
    // And the mirror shows it.
    try reference_picture.expectNotSame(pictures[1], pictures[2]);
}

test "what is just out of the picture is out of the one TAA takes from beside it" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, aimed(math.vec3(0.3, -1, -0.4)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
    const eye = try world.createEntity();
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .taa = true });
    // Along each side of the picture 21 flat blocks six metres ahead, the first
    // a pixel inside it, the last a pixel outside.
    const tall = 6 * @tan(camera.fov_y / 2);
    const wide = tall * @as(f32, width) / @as(f32, height);
    const pixel = 2 * tall / @as(f32, height);
    const size = 0.24;
    for (0..4) |side| for (0..21) |index| {
        const out = (@as(f32, @floatFromInt(index)) - 10) / 10 * pixel + size / 2.0;
        const along = (@as(f32, @floatFromInt(index)) - 10) * 0.3;
        const way: f32 = if (side % 2 == 0) 1 else -1;
        const place = if (side < 2) math.vec3(way * (wide + out), 1.5 + along, 0) else math.vec3(along, 1.5 + way * (tall + out), 0);
        const block = try addMesh(&world, "cube", "red", place, true);
        world.getComponentMut(block, Transform).?.scale = math.vec3(size, size, 0.002);
    };
    var renderers: [2]world_renderer.WorldRenderer = undefined;
    for (&renderers, 0..) |*renderer, index| {
        renderer.* = .init(allocator, device.device, device.queue);
        renderer.culling_enabled = index == 0;
    }
    defer for (&renderers) |*renderer| renderer.deinit();
    // The eight looks it takes in turn, twice.
    for (0..16) |_| {
        const culled = try render(&renderers[0], &world);
        defer allocator.free(culled);
        const whole = try render(&renderers[1], &world);
        defer allocator.free(whole);
        try reference_picture.expectSame(whole, culled);
    }
    const left_out = renderers[0].frameStats().culled.meshes;
    try std.testing.expect(left_out >= 36 and left_out <= 44);
}

test "whatever casts and in whatever light, the picture is the one with nothing left out" {
    const device = try headless.sharedDevice();
    // What the renderer keeps, what it collects anew every frame, and everything.
    var renderers: [3]world_renderer.WorldRenderer = undefined;
    for (&renderers, 0..) |*renderer, index| {
        renderer.* = .init(allocator, device.device, device.queue);
        renderer.keep_draws = index != 1;
        renderer.culling_enabled = index != 2;
    }
    defer for (&renderers) |*renderer| renderer.deinit();
    var prng = std.Random.DefaultPrng.init(0x5ade);
    const random = prng.random();
    const between = struct {
        fn of(source: std.Random, low: f32, high: f32) f32 {
            return low + (high - low) * source.float(f32);
        }
    }.of;
    var shadows: usize = 0;
    var casters: usize = 0;
    for (0..24) |round| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try addMesh(&world, "plane", "white", math.vec3(0, 0, 0), true);
        world.getComponentMut(floor, Transform).?.scale = math.vec3(200, 1, 200);
        for (0..160) |index| {
            const turn = random.float(f32) * std.math.tau;
            const away = 3 + 45 * random.float(f32);
            const entity = try addMesh(&world, if (index % 3 == 0) "sphere" else "cube", if (index % 2 == 0) "orange" else "blue", math.vec3(0, 0, 0), true);
            try world.setComponent(entity, Transform, (Transform{
                .position = math.vec3(@sin(turn) * away, between(random, 0, 8), @cos(turn) * away),
                .scale = math.vec3(between(random, 0.2, 3), between(random, 0.2, 5), between(random, 0.2, 3)),
            }).withRotation(math.vec3(0, 1, 0), turn));
            // Some read their shadow a little wider.
            if (index % 5 == 0) try world.setComponent(entity, components.MaterialComponent, .{ .model = .toon });
        }
        if (round % 4 != 3) {
            const sun = try world.createEntity();
            try world.setComponent(sun, Transform, aimed(math.vec3(between(random, -1, 1), between(random, -1.5, -0.15), between(random, -1, 1))));
            try world.setComponent(sun, components.LightComponent, .{
                .kind = .directional,
                .intensity = 2,
                .shadow_cascades = 1 + random.uintLessThan(u32, 4),
                .shadow_distance = between(random, 15, 150),
                .shadow_softness = if (round % 3 == 0) between(random, 0.5, 4) else 0,
            });
        }
        if (round % 2 == 1) for (0..3) |lamp| {
            const light = try world.createEntity();
            try world.setComponent(light, Transform, aimed(math.vec3(between(random, -1, 1), -1, between(random, -1, 1))).translate(math.vec3(between(random, -15, 15), between(random, 2, 12), between(random, -15, 15))));
            try world.setComponent(light, components.LightComponent, .{
                .kind = if (lamp == 0) .point else .spot,
                .intensity = 200,
                .range = between(random, 8, 40),
                .outer_cone = between(random, 20, 75),
                .shadow_softness = if (lamp == 2) 0.4 else 0,
            });
        };
        if (round % 5 == 4) {
            const eye = try world.createEntity();
            try world.setComponent(eye, components.CameraComponent, .{ .active = true });
            try world.setComponent(eye, components.PostProcess, .{ .taa = true });
        }
        const turn = random.float(f32) * std.math.tau;
        var view = world_renderer.EntityCamera.lookingAt(math.vec3(between(random, -5, 5), between(random, 0.5, 6), between(random, -5, 5)), math.vec3(0, 0, 0));
        view.forward = math.normalize3(math.vec3(@sin(turn), between(random, -0.7, 0.2), @cos(turn)));
        view.fov_y = between(random, 0.5, 1.3);
        if (round % 9 == 8) view.mode = .orthographic;
        for (0..@as(usize, if (round % 5 == 4) 3 else 1)) |look| {
            var pictures: [3][]u8 = undefined;
            for (&renderers, &pictures) |*renderer, *picture| picture.* = try headless.renderToPixels(allocator, renderer, device.instance, &world, view.camera(), 160, 90, 0, null);
            defer for (pictures) |picture| allocator.free(picture);
            for (pictures[0..2], [_][]const u8{ "kept", "collected" }) |picture, how| {
                errdefer std.debug.print("\n[culling] round {d}, look {d}, {s}, 160 pixels wide\n", .{ round, look, how });
                try reference_picture.expectExact(device.repeats, picture, pictures[2]);
            }
        }
        try std.testing.expectEqual(renderers[1].frameStats().culled.shadow_only, renderers[0].frameStats().culled.shadow_only);
        shadows += renderers[0].frameStats().culled.shadow_only;
        casters += renderers[0].frameStats().culled.meshes;
    }
    std.debug.print("\n[culling] of {d} casters out of view, {d} are drawn into a shadow map\n", .{ casters, shadows });
}
