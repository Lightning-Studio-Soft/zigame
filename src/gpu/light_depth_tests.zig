//! The depth before the light (docs/RENDERING.md → "The picture of the light", `light_depth.zig`)
//! is of the very pixels the scene shows. Where it isn't, a pixel finds no light of its own
//! surface in the picture, or has that of a wall one can't see.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const png = @import("../image/png.zig");
const scenes = @import("motion_scenes.zig");
const submit = @import("submit.zig");
const support = @import("trace_test_support.zig");
const trace_pass = @import("trace_pass.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;

const counting_shader =
    \\@group(0) @binding(0) var ours: texture_depth_2d;
    \\@group(0) @binding(1) var shown: texture_depth_2d;
    \\@group(0) @binding(2) var<storage, read_write> counts: array<atomic<u32>, 2>;
    \\@compute @workgroup_size(8, 8)
    \\fn cs_count(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    if (any(id.xy >= textureDimensions(ours))) { return; }
    \\    let one = textureLoad(ours, id.xy, 0);
    \\    let other = textureLoad(shown, id.xy, 0);
    \\    if (min(one, other) < 1.0) { atomicAdd(&counts[0], 1u); }
    \\    if (abs(one - other) > 1.0e-5) { atomicAdd(&counts[1], 1u); }
    \\}
;

const Counts = struct { covered: u32, apart: u32 };

/// How many pixels something solid covers in the last picture of `renderer` or in the depth
/// before its light, and in how many those two are apart.
fn compare(renderer: *WorldRenderer) !Counts {
    const device = try headless.sharedDevice();
    const flat = wgpu.WGPUTextureViewDimension_2D;
    const room = renderer.light_picture.?.held[0].room.?;
    try testing.expectEqual([2]u32{ renderer.pipeline.width, renderer.pipeline.height }, [2]u32{ room.width, room.height });
    const layout = trace_pass.bindGroupLayout(device.device, "light_depth_counts", &.{
        trace_pass.textureEntry(0, flat, wgpu.WGPUTextureSampleType_Depth),
        trace_pass.textureEntry(1, flat, wgpu.WGPUTextureSampleType_Depth),
        compute.storageBufferEntry(2, false),
    });
    defer @import("pipeline_share.zig").releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "light_depth_counts", counting_shader, "cs_count", &.{layout}, &.{});
    defer @import("pipeline_share.zig").releaseComputePipeline(pipeline);
    const counts = compute.createStorageBuffer(device.device, "light_depth_counts", 8);
    defer wgpu.wgpuBufferRelease(counts);
    const group = trace_pass.bindGroup(device.device, "light_depth_counts", layout, &.{
        trace_pass.viewEntry(0, renderer.light_picture.?.held[0].depth.?.view),
        trace_pass.viewEntry(1, renderer.pipeline.depth_view),
        trace_pass.bufferEntry(2, counts, 0, 8),
    });
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .label = trace_pass.text("light_depth_counts") });
    const pass = trace_pass.begin(encoder, "light_depth_counts");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (room.width + 7) / 8, (room.height + 7) / 8, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "light_depth_counts");
    const read = try support.readBuffer(allocator, u32, device, counts, 2);
    defer allocator.free(read);
    return .{ .covered = read[0], .apart = read[1] };
}

fn expectAlike(renderer: *WorldRenderer, name: []const u8) !void {
    const found = try compare(renderer);
    support.lab.say("depth before the light, {s}: {d} pixels covered, {d} apart\n", .{ name, found.covered, found.apart });
    errdefer std.debug.print("\n[{s}] {d} pixels covered, {d} apart\n", .{ name, found.covered, found.apart });
    try testing.expect(found.covered > 500);
    // At a rim the two may round a pixel to one side and the other.
    try testing.expect(found.apart * 500 <= found.covered);
}

fn letLightBounce(world: *World) !void {
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.4, 0.5, 0.6, 1 }, .bounced_light = .low });
}

test "the depth before the light is the scene's, for all that moves or bends" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    for ([_]scenes.Mover{ .body, .limb, .morph, .cloth, .crowd, .crowd_walk, .particles }) |mover| {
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
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];

    const upright = math.quatFromAxisAngle(math.vec3_right, math.toRadians(-90));
    const Case = enum { back, both_sides, holes, own_shader, fades, glass };
    for (std.enums.values(Case)) |case| {
        var world = World.init(allocator);
        defer world.deinit();
        try letLightBounce(&world);
        try stand(&world, "cube", "white", .{ .position = math.vec3(0, -0.5, 0), .scale = math.vec3(20, 1, 20) }, .{});
        const player = try world.createEntity();
        try world.setComponent(player, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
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
            .fades => try stand(&world, "cube", "white", .{ .position = before, .scale = math.vec3(3, 2, 0.1) }, .{}),
            .glass => try stand(&world, "cube", "white", .{ .position = before, .scale = math.vec3(3, 2, 0.1) }, .{ .alpha = 0.4 }),
        }
        const eye = try world.createEntity();
        const pitch = std.math.atan2(@as(f32, 0.5 - 2), @as(f32, 6));
        try world.setComponent(eye, Transform, .{ .position = math.vec3(0, 2, 6), .rotation = math.quatFromAxisAngle(math.vec3_right, pitch) });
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
            support.lab.say("depth before the light, a shader that cuts: {d} pixels covered, {d} apart\n", .{ found.covered, found.apart });
            try testing.expect(found.apart > 1000);
            continue;
        }
        try expectAlike(&renderer, @tagName(case));
    }
}
