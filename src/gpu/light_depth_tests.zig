//! The depth before the light (docs/RENDERING.md → "The picture of the light", `light_depth.zig`)
//! is of the very pixels the scene shows. Where it isn't, a pixel finds no light of its own
//! surface in the picture, or has that of a wall one can't see. And the way each pixel is said to
//! face is the one that this depth itself shows, or the pixel has another side's light.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const png = @import("../image/png.zig");
const scenes = @import("motion_scenes.zig");
const shadow_contact = @import("shadow_contact.zig");
const submit = @import("submit.zig");
const support = @import("trace_test_support.zig");
const trace_pass = @import("trace_pass.zig");
const world_renderer = @import("world_renderer.zig");
const places = @import("../assets/places.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const dense_models = @import("../harness/dense_models.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;

const counting_shader = @embedFile("../shaders/contact_view.wgsl") ++ @embedFile("../shaders/light_faces.wgsl") ++
    \\@group(0) @binding(0) var contact_depth: texture_depth_2d;
    \\@group(0) @binding(1) var shown: texture_depth_2d;
    \\@group(0) @binding(2) var<storage, read_write> counts: array<atomic<u32>, 6>;
    \\@group(0) @binding(3) var contact_faces: texture_2d<u32>;
    \\@group(0) @binding(4) var<uniform> contact: ContactFrame;
    \\fn place_at(pixel: vec2<i32>) -> vec3<f32> {
    \\    return contact_place(pixel, contact_depth_at(pixel));
    \\}
    \\// Whether the pixels before and after go on evenly, as they do inside one triangle.
    \\fn even(pixel: vec2<i32>, by: vec2<i32>) -> bool {
    \\    let here = 1.0 / contact_metres(contact_depth_at(pixel));
    \\    let around = 1.0 / contact_metres(contact_depth_at(pixel + by)) + 1.0 / contact_metres(contact_depth_at(pixel - by));
    \\    return abs(around - 2.0 * here) < 2.0e-5 * here;
    \\}
    \\@compute @workgroup_size(8, 8)
    \\fn cs_count(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    if (any(id.xy >= textureDimensions(contact_depth))) { return; }
    \\    let one = textureLoad(contact_depth, id.xy, 0);
    \\    let other = textureLoad(shown, id.xy, 0);
    \\    if (min(one, other) < 1.0) { atomicAdd(&counts[0], 1u); }
    \\    if (abs(one - other) > 1.0e-5) { atomicAdd(&counts[1], 1u); }
    \\    if (one < 1.0 && (textureLoad(contact_faces, id.xy, 0).x & PROBE_FACES_DULL) != 0u) { atomicAdd(&counts[5], 1u); }
    \\    let pixel = vec2<i32>(id.xy);
    \\    if (one >= 1.0 || !even(pixel, vec2<i32>(1, 0)) || !even(pixel, vec2<i32>(0, 1))) { return; }
    \\    let across = place_at(pixel + vec2<i32>(1, 0)) - place_at(pixel - vec2<i32>(1, 0));
    \\    let along = place_at(pixel + vec2<i32>(0, 1)) - place_at(pixel - vec2<i32>(0, 1));
    \\    let faces = normalize(cross(across, along));
    \\    let said = probe_faces_read(textureLoad(contact_faces, pixel, 0).x);
    \\    atomicAdd(&counts[2], 1u);
    \\    // Three degrees, and what the corners of one triangle may say.
    \\    if (abs(dot(said.triangle, faces)) < 0.9986) { atomicAdd(&counts[3], 1u); }
    \\    if (abs(dot(said.around, faces)) < 0.7) { atomicAdd(&counts[4], 1u); }
    \\}
;

const Counts = extern struct {
    covered: u32,
    apart: u32,
    /// Pixels inside one triangle, by the depths around them, and in how many of those the triangle
    /// is said to face another way, and in how many the surface is.
    inside: u32,
    turned: u32,
    around: u32,
    /// Pixels of what mirrors so little that nobody looks what stands before that.
    dull: u32,
};

/// How many pixels something solid covers in the last picture of `renderer` or in the depth
/// before its light, and in how many those two are apart. And how many are said to face another way.
fn compare(renderer: *WorldRenderer) !Counts {
    return compareWith(renderer, renderer.pipeline.depth_view);
}

/// The same with `shown`, another depth of that size, in place of the picture's.
fn compareWith(renderer: *WorldRenderer, shown: wgpu.WGPUTextureView) !Counts {
    const device = try headless.sharedDevice();
    const flat = wgpu.WGPUTextureViewDimension_2D;
    const room = renderer.light_picture.?.held[0].room.?;
    try testing.expectEqual([2]u32{ renderer.pipeline.width, renderer.pipeline.height }, [2]u32{ room.width, room.height });
    const layout = trace_pass.bindGroupLayout(device.device, "light_depth_counts", &.{
        trace_pass.textureEntry(0, flat, wgpu.WGPUTextureSampleType_Depth),
        trace_pass.textureEntry(1, flat, wgpu.WGPUTextureSampleType_Depth),
        compute.storageBufferEntry(2, false),
        trace_pass.textureEntry(3, flat, wgpu.WGPUTextureSampleType_Uint),
        compute.uniformBufferEntry(4),
    });
    defer @import("pipeline_share.zig").releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "light_depth_counts", counting_shader, "cs_count", &.{layout}, &.{});
    defer @import("pipeline_share.zig").releaseComputePipeline(pipeline);
    const counts = compute.createStorageBuffer(device.device, "light_depth_counts", @sizeOf(Counts));
    defer wgpu.wgpuBufferRelease(counts);
    const picture = &renderer.light_picture.?;
    const group = trace_pass.bindGroup(device.device, "light_depth_counts", layout, &.{
        trace_pass.viewEntry(0, picture.held[0].depth.?.view),
        trace_pass.viewEntry(1, shown),
        trace_pass.bufferEntry(2, counts, 0, @sizeOf(Counts)),
        trace_pass.viewEntry(3, picture.held[0].faces.?.view),
        trace_pass.bufferEntry(4, picture.camera, 0, @sizeOf(shadow_contact.Frame)),
    });
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .label = trace_pass.text("light_depth_counts") });
    const pass = trace_pass.begin(encoder, "light_depth_counts");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (room.width + 7) / 8, (room.height + 7) / 8, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "light_depth_counts");
    const read = try support.readBuffer(allocator, Counts, device, counts, 1);
    defer allocator.free(read);
    return read[0];
}

fn expectAlike(renderer: *WorldRenderer, name: []const u8) !void {
    const found = try compare(renderer);
    support.lab.say("depth before the light, {s}: {}\n", .{ name, found });
    errdefer std.debug.print("\n[{s}] {}\n", .{ name, found });
    try testing.expect(found.covered > 500);
    // At a rim the two may round a pixel to one side and the other.
    try testing.expect(found.apart * 500 <= found.covered);
    // A crowd's figures are of triangles a pixel or two wide.
    try testing.expect(found.inside >= 100);
    try testing.expect(found.turned * 100 <= found.inside);
    try testing.expect(found.around * 100 <= found.inside);
}

fn letLightBounce(world: *World) !void {
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.4, 0.5, 0.6, 1 }, .bounced_light = .low });
}

test "the depth before the light is the scene's, for all that moves or bends" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    for ([_]scenes.Mover{ .body, .limb, .morph, .face, .cloth, .crowd, .crowd_walk, .particles }) |mover| {
        var scene = try scenes.Scene.init(mover, .{ .enabled = false });
        defer scene.deinit();
        try letLightBounce(&scene.world);
        var renderer = scene.renderer(device);
        defer renderer.deinit();
        renderer.bounced.rounds = 1;
        allocator.free(try scene.draw(&renderer, device, scene.camera()));
        try expectAlike(&renderer, @tagName(mover));
    }
}

test "far out in a world too the depth before the light is the scene's, for what bends and for a crowd" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    // Where a place has no digits left for less than a millimetre, two passes have to round it the same way.
    const middle = math.vec3(9000, 0, 9000);
    for ([_]scenes.Mover{ .limb, .crowd, .crowd_walk }) |mover| {
        var scene = try scenes.Scene.init(mover, .{ .enabled = false });
        defer scene.deinit();
        try letLightBounce(&scene.world);
        scene.world.getComponentMut(scene.thing, Transform).?.position += middle;
        if (scene.crowds) |*crowds| {
            const units = &crowds.instanceOf(scene.thing).?.sim.units;
            for (units.x[0..units.count], units.z[0..units.count]) |*x, *z| {
                x.* += middle[0];
                z.* += middle[2];
            }
        }
        var view = scene.camera();
        view.pos += middle;
        var renderer = scene.renderer(device);
        defer renderer.deinit();
        renderer.bounced.rounds = 1;
        allocator.free(try scene.draw(&renderer, device, view));
        const found = try compare(&renderer);
        support.lab.say("depth before the light, far out, {t}: {}\n", .{ mover, found });
        errdefer std.debug.print("\n[far out, {t}] {}\n", .{ mover, found });
        try testing.expect(found.covered > 500);
        try testing.expect(found.apart * 500 <= found.covered);
    }
}

test "a crowd without bounced light has no pipeline for the depth before it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    for ([_]scenes.Mover{ .crowd, .crowd_walk }) |mover| {
        var scene = try scenes.Scene.init(mover, .{ .enabled = false });
        defer scene.deinit();
        var renderer = scene.renderer(device);
        defer renderer.deinit();
        renderer.bounced.rounds = 1;
        const crowds = &renderer.crowd_draw;
        for ([_]bool{ false, true }) |bounces| {
            if (bounces) try letLightBounce(&scene.world);
            allocator.free(try scene.draw(&renderer, device, scene.camera()));
            try testing.expectEqual(bounces, renderer.light_picture != null);
            try testing.expectEqual(bounces and mover == .crowd, crowds.seen != null);
            try testing.expectEqual(bounces and mover == .crowd_walk, crowds.seen_vat != null);
        }
    }
}

/// Blocks that are there, with holes between them. Caller frees.
fn leafPng() ![]u8 {
    const side = 32;
    var pixels: [side * side * 4]u8 = undefined;
    for (0..side) |row| for (0..side) |column| {
        pixels[(row * side + column) * 4 ..][0..4].* = .{ 255, 255, 255, if ((row / 8 + column / 8) % 2 == 0) 255 else 0 };
    };
    return png.encodeRgba(allocator, side, side, &pixels);
}

fn stand(world: *World, mesh: []const u8, texture: []const u8, place: Transform, material: components.MaterialComponent) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, place);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(texture);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, material);
}

/// Throws half of itself away, as only it knows.
const cutting_shader =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    if (fract(in.world_position.y * 2.0) < 0.5) { discard; }
    \\    return vec4<f32>(ambient_light(in), 1.0);
    \\}
;

test "the depth before the light leaves out what one doesn't see: backs, holes, what fades" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const leaf = try leafPng();
    defer allocator.free(leaf);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/leaf.png", .data = leaf });
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/cuts.wgsl", .data = cutting_shader });
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/whole.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(ambient_light(in), 1.0); }" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];

    const upright = math.quatFromAxisAngle(math.vec3_right, math.toRadians(-90));
    const leans = math.quatFromAxisAngle(math.normalize3(math.vec3(0.3, 1, 0.5)), 0.9);
    const Case = enum { back, both_sides, holes, own_shader, own_both_sides, own_one_side, fades, glass, squeezed, mirrored, hills, far_out };
    for (std.enums.values(Case)) |case| {
        var world = World.init(allocator);
        defer world.deinit();
        try letLightBounce(&world);
        // Far from zero the places of two pixels beside each other have the same digits.
        const middle = if (case == .far_out) math.vec3(9000, 0, 9000) else math.vec3(0, 0, 0);
        try stand(&world, "cube", "white", .{ .position = middle + math.vec3(0, -0.5, 0), .scale = math.vec3(20, 1, 20) }, .{});
        const player = try world.createEntity();
        try world.setComponent(player, Transform, Transform.ident.translate(middle + math.vec3(0, 0.5, 0)));
        var body = components.MeshRenderer{};
        body.setMesh("cube");
        try world.setComponent(player, components.MeshRenderer, body);
        const before = math.vec3(0, 1.2, 2.5);
        switch (case) {
            // A plane faces up, and this one away from the camera.
            .back => try stand(&world, "plane", "white", .{ .position = before, .rotation = upright, .scale = math.vec3(0.25, 1, 0.25) }, .{}),
            .both_sides => try stand(&world, "plane", "white", .{ .position = before, .rotation = upright, .scale = math.vec3(0.25, 1, 0.25) }, .{ .double_sided = true }),
            .holes => try stand(&world, "cube", "assets/leaf.png", .{ .position = before, .scale = math.vec3(3, 2, 0.1) }, .{ .alpha_mode = .cutout, .alpha_cutoff = 0.5 }),
            .own_shader => {
                var material = components.MaterialComponent{};
                material.setShader("assets/cuts.wgsl");
                try stand(&world, "cube", "white", .{ .position = before, .scale = math.vec3(3, 2, 0.1) }, material);
            },
            // Its back is there as well, but in a game of 1.0 (behaviour `shaders_on_every_surface`).
            .own_both_sides, .own_one_side => {
                world.shaders_on_every_surface = case == .own_both_sides;
                var material = components.MaterialComponent{ .double_sided = true };
                material.setShader("assets/whole.wgsl");
                try stand(&world, "plane", "white", .{ .position = before, .rotation = upright, .scale = math.vec3(0.25, 1, 0.25) }, material);
            },
            .fades => try stand(&world, "cube", "white", .{ .position = before, .scale = math.vec3(3, 2, 0.1) }, .{}),
            .glass => try stand(&world, "cube", "white", .{ .position = before, .scale = math.vec3(3, 2, 0.1) }, .{ .alpha = 0.4 }),
            .squeezed => try stand(&world, "sphere", "white", .{ .position = before, .rotation = leans, .scale = math.vec3(3, 0.6, 1.4) }, .{}),
            .mirrored => try stand(&world, "cube", "white", .{ .position = before, .rotation = leans, .scale = math.vec3(-2, 1, 1) }, .{}),
            .hills => {
                const ground = try world.createEntity();
                try world.setComponent(ground, Transform, Transform.ident);
                var hills = components.Terrain{ .size = 18, .resolution = 48, .height = 2, .frequency = 0.3 };
                hills.setMaterial("white");
                try world.setComponent(ground, components.Terrain, hills);
            },
            .far_out => try stand(&world, "cube", "white", .{ .position = middle + before, .rotation = leans, .scale = math.vec3(2, 1, 1) }, .{}),
        }
        const eye = try world.createEntity();
        const pitch = std.math.atan2(@as(f32, 0.5 - 2), @as(f32, 6));
        try world.setComponent(eye, Transform, .{ .position = middle + math.vec3(0, 2, 6), .rotation = math.quatFromAxisAngle(math.vec3_right, pitch) });
        try world.setComponent(eye, components.CameraComponent, .{ .fov = 55, .active = true });
        if (case == .fades) try world.setComponent(eye, components.FollowCamera, .{ .target = player });
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(root);
        renderer.bounced.rounds = 1;
        const game = world_renderer.gameCamera(&world);
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, game.camera(), 256, 192, 0, null));
        if (case == .own_shader) {
            // It asks the light probes itself, and what is behind it has its own light.
            const found = try compare(&renderer);
            support.lab.say("depth before the light, a shader that cuts: {}\n", .{found});
            try testing.expect(found.apart > 1000);
            continue;
        }
        try expectAlike(&renderer, @tagName(case));
    }
}

test "the depth before the light has every copy of a ModelScatter, drawn from what is kept of them and one by one" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const crate = for (dense_models.models) |entry| {
        if (entry.family == .crate) break try dense_models.glb(allocator, entry, 16);
    } else unreachable;
    defer allocator.free(crate);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/crate.glb", .data = crate });
    var spots: [24]Transform = undefined;
    for (&spots, 0..) |*spot, index| {
        const turn: f32 = @floatFromInt(index);
        spot.* = Transform.ident.withScale(0.4 + 0.02 * turn).withRotation(math.vec3_up, turn).translate(.{ 1.6 * @as(f32, @floatFromInt(index % 6)) - 4, 0, 2 - 1.8 * @as(f32, @floatFromInt(index / 6)), 0 });
    }
    const file = try places.encode(allocator, &spots);
    defer allocator.free(file);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/crates.places", .data = file });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];

    var world = World.init(allocator);
    defer world.deinit();
    try letLightBounce(&world);
    try stand(&world, "cube", "white", .{ .position = math.vec3(0, -0.5, 0), .scale = math.vec3(20, 1, 20) }, .{});
    const crates = try world.createEntity();
    try world.setComponent(crates, Transform, .ident);
    const mesh = "assets/crate.glb";
    var set = components.ModelScatter{ .mesh = comptime component_meta.fixedString(256, mesh), .mesh_len = mesh.len };
    set.setPlaces("assets/crates.places");
    try world.setComponent(crates, components.ModelScatter, set);
    const eye = world_renderer.EntityCamera.lookingAt(math.vec3(0, 2, 6), math.vec3(0, 0.3, 0));
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    renderer.bounced.rounds = 1;
    // As a window draws: in a still each copy is a draw of its own.
    renderer.setAssetUse(.measured);
    var target = try world_renderer.ColorTarget.create(device.device, 256, 192);
    defer target.deinit();
    const growth = &renderer.height_scatter.growth;
    for ([_]bool{ true, false }) |kept| {
        if (!kept) growth.most_picks = 1;
        // Longer than a copy fades from one level to the next.
        for (0..24) |_| try renderer.render(&world, eye.camera(), &target, 0);
        errdefer for (renderer.height_scatter.models.apart.list.items) |*told| std.debug.print("one by one: {t}\n", .{told.why});
        try testing.expectEqual(kept, growth.picks.items.len > 0);
        try expectAlike(&renderer, if (kept) "kept copies" else "copies one by one");
    }
}

test "a coat adds nothing to the depth before the light, and one sees through it where its body fades" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    for ([_]bool{ false, true }) |fades| {
        var worlds: [2]World = undefined;
        var renderers: [2]WorldRenderer = undefined;
        var made: usize = 0;
        defer for (worlds[0..made], renderers[0..made]) |*world, *renderer| {
            renderer.deinit();
            world.deinit();
        };
        for (&worlds, &renderers, [_]bool{ false, true }) |*world, *renderer, coated| {
            world.* = World.init(allocator);
            renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
            renderer.bounced.rounds = 1;
            made += 1;
            try letLightBounce(world);
            try stand(world, "cube", "white", .{ .position = math.vec3(0, -0.5, 0), .scale = math.vec3(20, 1, 20) }, .{});
            const player = try world.createEntity();
            try world.setComponent(player, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
            // Between the player and the camera, which fades what stands there.
            try stand(world, "sphere", "white", .{ .position = math.vec3(0, 1.2, 2.5), .scale = math.vec3(2, 2, 2) }, .{});
            const meshes = world.entitiesWith(components.MeshRenderer);
            if (coated) try world.setComponent(meshes[meshes.len - 1], components.Fur, .{ .length = 0.06 });
            const eye = try world.createEntity();
            const pitch = std.math.atan2(@as(f32, 0.5 - 2), @as(f32, 6));
            try world.setComponent(eye, Transform, .{ .position = math.vec3(0, 2, 6), .rotation = math.quatFromAxisAngle(math.vec3_right, pitch) });
            try world.setComponent(eye, components.CameraComponent, .{ .fov = 55, .active = true });
            if (fades) try world.setComponent(eye, components.FollowCamera, .{ .target = player });
            const game = world_renderer.gameCamera(world);
            allocator.free(try headless.renderToPixels(allocator, renderer, device.instance, world, game.camera(), 256, 192, 0, null));
            try testing.expectEqual(@as(usize, @intFromBool(coated)), renderer.fur_draws.items.len);
        }
        const found = try compareWith(&renderers[0], renderers[1].light_picture.?.held[0].depth.?.view);
        support.lab.say("depth before the light, a coat, fades {}: {}\n", .{ fades, found });
        errdefer std.debug.print("\n[a coat, fades {}] {}\n", .{ fades, found });
        try testing.expect(found.covered > 500);
        try testing.expectEqual(0, found.apart);
    }
}

test "only what is rough, is no metal and wears nothing smoother is marked as dull" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const leaf = try leafPng();
    defer allocator.free(leaf);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/leaf.png", .data = leaf });
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/own.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(ambient_light(in), 1.0);\n}\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];

    const Case = enum { rough, half_rough, varnished, smooth, metal, by_a_map, under_a_coat, wet, own_shader };
    for (std.enums.values(Case)) |case| {
        var world = World.init(allocator);
        defer world.deinit();
        try letLightBounce(&world);
        var material = components.MaterialComponent{ .roughness = 0.85 };
        switch (case) {
            .rough, .wet => {},
            // A wooden floor along a wall: if that didn't look, it would shine with the sky behind the wall.
            .half_rough => material.roughness = 0.7,
            .varnished => material.roughness = 0.42,
            .smooth => material.roughness = 0.3,
            .metal => material.metallic = 1,
            .by_a_map => material.setMetallicRoughnessTexture("assets/leaf.png"),
            .under_a_coat => material.clearcoat = 1,
            .own_shader => material.setShader("assets/own.wgsl"),
        }
        try stand(&world, "cube", "white", .{ .position = math.vec3(0, -0.5, 0), .scale = math.vec3(20, 1, 20) }, material);
        if (case == .wet) {
            const floor = for (world.entitiesWith(components.MeshRenderer)) |entity| break entity else unreachable;
            try world.setComponent(floor, components.SurfaceWear, .{ .wetness = 1 });
        }
        const eye = try world.createEntity();
        try world.setComponent(eye, Transform, .{ .position = math.vec3(0, 2, 6), .rotation = math.quatFromAxisAngle(math.vec3_right, -0.24) });
        try world.setComponent(eye, components.CameraComponent, .{ .fov = 55, .active = true });
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(root);
        renderer.bounced.rounds = 1;
        const game = world_renderer.gameCamera(&world);
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, game.camera(), 256, 192, 0, null));
        const found = try compare(&renderer);
        errdefer std.debug.print("\n[{s}] {}\n", .{ @tagName(case), found });
        try testing.expect(found.covered > 500);
        try testing.expectEqual(if (case == .rough) found.covered else 0, found.dull);
    }
}

const packing_shader = @embedFile("../shaders/light_faces.wgsl") ++
    \\@group(0) @binding(0) var<storage, read_write> worst: array<atomic<u32>, 3>;
    \\// As a ceiling's and a wall's come out of two sums: the last bit of a zero says nothing.
    \\fn way_of(number: vec2<f32>) -> vec3<f32> {
    \\    let around = floor(number.x * 48.0) / 48.0 * 6.2831853;
    \\    let up = floor(number.y * 24.0) / 12.0 - 1.0;
    \\    return vec3<f32>(vec2<f32>(cos(around), sin(around)) * sqrt(max(1.0 - up * up, 0.0)), up).xzy;
    \\}
    \\fn off(one: vec3<f32>, other: vec3<f32>) -> u32 {
    \\    return u32(1000.0 * degrees(asin(saturate(length(cross(normalize(one), normalize(other)))))));
    \\}
    \\@compute @workgroup_size(8, 8)
    \\fn cs_pack(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    let smooth_way = way_of(vec2<f32>(id.xy) / 256.0);
    \\    let aside = normalize(cross(smooth_way, select(vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0), abs(smooth_way.y) > 0.7)));
    \\    for (var turn = 0; turn < 12; turn++) {
    \\        let leans = f32(turn / 4) * 0.35;
    \\        let to = aside * f32((turn & 1) * 2 - 1) + cross(smooth_way, aside) * f32((turn & 2) - 1);
    \\        let triangle = smooth_way + normalize(to) * max(leans, 1.0e-7);
    \\        let read = probe_faces_read(probe_faces_pack(smooth_way, select(triangle, triangle * -7.0, turn > 5)));
    \\        atomicMax(&worst[0], off(read.around, smooth_way));
    \\        atomicMax(&worst[select(2, 1, leans == 0.0)], off(read.triangle, triangle));
    \\    }
    \\}
;

test "the way a surface faces survives its four bytes, and a flat one's on a ceiling as well" {
    const device = try headless.sharedDevice();
    const layout = trace_pass.bindGroupLayout(device.device, "light_faces_worst", &.{compute.storageBufferEntry(0, false)});
    defer @import("pipeline_share.zig").releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "light_faces_worst", packing_shader, "cs_pack", &.{layout}, &.{});
    defer @import("pipeline_share.zig").releaseComputePipeline(pipeline);
    const worst = compute.createStorageBuffer(device.device, "light_faces_worst", 12);
    defer wgpu.wgpuBufferRelease(worst);
    const group = trace_pass.bindGroup(device.device, "light_faces_worst", layout, &.{trace_pass.bufferEntry(0, worst, 0, 12)});
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .label = trace_pass.text("light_faces_worst") });
    const pass = trace_pass.begin(encoder, "light_faces_worst");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 32, 32, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "light_faces_worst");
    const read = try support.readBuffer(allocator, u32, device, worst, 3);
    defer allocator.free(read);
    support.lab.say("the way a surface faces, thousandths of a degree off: {any}\n", .{read});
    errdefer std.debug.print("\nthousandths of a degree off: {any}\n", .{read});
    // Smoothly; the plane of what is flat; and of a triangle up to 35 degrees beside the smooth way.
    try testing.expect(read[0] < 350 and read[1] < 350 and read[2] < 4000);
}
