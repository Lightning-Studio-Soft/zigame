const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

test "a submitted encoder gives its encoder and its command buffer back" {
    const device = try headless.sharedDevice();
    // Warm: whatever the first submit of a process builds is not a leak.
    submit.submitEncoder(device.queue, wgpu.wgpuDeviceCreateCommandEncoder(device.device, null), "warm");
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    const guard = headless.CensusGuard.take(device.instance);
    for (0..16) |_| {
        submit.submitEncoder(device.queue, wgpu.wgpuDeviceCreateCommandEncoder(device.device, null), "cycle");
    }
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    try guard.expectFlat("sixteen submitted encoders");
}

test "a rendered frame gives its command buffers back" {
    // The editor's preview renders the world every display frame, and the
    // forward pipeline finished and submitted its encoder without releasing
    // either handle: two wgpu objects a frame, for as long as the editor ran
    // (found measuring the idle editor, 2026-09-26).
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;
    var world = World.init(allocator);
    defer world.deinit();
    const cube = try world.createEntity();
    try world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    mesh.setMaterial("orange");
    try world.setComponent(cube, components.MeshRenderer, mesh);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.EntityCamera.fallback();
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 48, 0, null));
    const guard = headless.CensusGuard.take(device.instance);
    for (0..8) |_| {
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 48, 0, null));
    }
    try guard.expectFlat("eight rendered frames");
}
