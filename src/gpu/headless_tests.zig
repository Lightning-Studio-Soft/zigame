const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const device_mod = @import("device.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");

fn sandboxWorld(allocator: std.mem.Allocator) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, Transform.ident.withScaleVec(math.vec3(14, 1, 14)));
    var ground_mesh = components.MeshRenderer{};
    ground_mesh.setMesh("plane");
    ground_mesh.setMaterial("ground");
    try world.setComponent(ground, components.MeshRenderer, ground_mesh);

    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    var cube_mesh = components.MeshRenderer{};
    cube_mesh.setMesh("cube");
    cube_mesh.setMaterial("blue");
    try world.setComponent(cube, components.MeshRenderer, cube_mesh);

    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-60)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.0 });
    return world;
}

test "the tests' device asks Mesa for the waits it leaves out, and what somebody set stays" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    _ = try headless.sharedDevice();
    try std.testing.expect(std.c.getenv("ACO_DEBUG") != null);
    const driver_waits = @import("driver_waits.zig");
    driver_waits.setUnlessSet("ZIGAME_TEST_WAITS", "first");
    driver_waits.setUnlessSet("ZIGAME_TEST_WAITS", "second");
    try std.testing.expectEqualStrings("first", std.mem.span(std.c.getenv("ZIGAME_TEST_WAITS").?));
}

test "headless render of a lit cube on a ground reads back a non-uniform image" {
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;
    var world = try sandboxWorld(allocator);
    defer world.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    const camera = world_renderer.EntityCamera.fallback();
    const width: u32 = 96;
    const height: u32 = 64;
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    try std.testing.expectEqual(@as(usize, width * height * 4), pixels.len);

    // Something was drawn: not every pixel is the clear colour, alpha is opaque, and
    // the blue cube shows up as pixels where blue dominates red.
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    var differs: usize = 0;
    var blueish: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (pixels[index] != clear_r) differs += 1;
        if (pixels[index + 2] > pixels[index] + 40) blueish += 1;
        try std.testing.expectEqual(@as(u8, 255), pixels[index + 3]);
    }
    try std.testing.expect(differs > width * height / 4);
    try std.testing.expect(blueish > 20);

    // And the PNG codec round-trips a real frame.
    const encoded = try png.encodeRgba(allocator, width, height, pixels);
    defer allocator.free(encoded);
    var decoded = try png.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, pixels, decoded.rgba);
}

test "the renderer gives the device back: eight open/close cycles leak no GPU objects" {
    // **The defect that took `zig build test:all` down** (2026-09-06). Every
    // `WorldRenderer` builds a `ForwardPipeline`, and that pipeline's teardown
    // called `wgpuTextureDestroy` on its three depth textures without the
    // matching `wgpuTextureRelease` — which frees the memory but keeps the
    // OBJECT, and on wgpu-native keeps the allocation's bookkeeping with it.
    // A 2048x2048 cascade map plus a 512x512x48 cube array plus the main depth
    // buffer is ~67 MB a cycle; the suite made hundreds of renderers, the
    // shared device's live-texture count climbed 4 -> 579 over one run, and
    // the glass benchmark's 2450x1505 backdrop was the first allocation big
    // enough to be refused. Nothing else could see it: dvui's own maps were
    // flat, the allocators reported no leak, and there was still free VRAM by
    // any measure that counts BYTES.
    //
    // The claim is not "nothing is cached" — a renderer is free to keep a
    // process-wide shader module — it is that a cycle is FLAT: what one opens,
    // the same one gives back.
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;

    // One whole cycle first, so anything built once per process is already in
    // the baseline. That growth is not a leak; what follows it must be flat.
    {
        var warm = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        warm.deinit();
    }
    const settled = headless.census(device.instance);

    const cycles: usize = 8;
    for (0..cycles) |_| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        renderer.deinit();
    }
    const after = headless.census(device.instance);
    if (after.textures > settled.textures) {
        std.debug.print(
            "{d} renderer cycles: {d} live textures, was {d} — {d} leaked per cycle\n",
            .{ cycles, after.textures, settled.textures, (after.textures - settled.textures) / cycles },
        );
    }
    try std.testing.expectEqual(settled.textures, after.textures);
    try std.testing.expectEqual(settled.texture_views, after.texture_views);
    try std.testing.expectEqual(settled.buffers, after.buffers);
    try std.testing.expectEqual(settled.bind_groups, after.bind_groups);
    try std.testing.expectEqual(settled.render_pipelines, after.render_pipelines);
}

test "resizing the depth buffer leaks no texture objects (a window drag is thousands of resizes)" {
    // `ForwardPipeline.resize` destroys the depth texture and makes a new one,
    // and it had the same missing release. A person dragging a window edge
    // pays one leaked depth buffer per pixel of drag.
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    renderer.pipeline.resize(128, 128);
    const settled = headless.census(device.instance);
    for (0..40) |step| {
        const side: u32 = 64 + @as(u32, @intCast(step)) * 4;
        renderer.pipeline.resize(side, side);
    }
    const after = headless.census(device.instance);
    if (after.textures > settled.textures) {
        std.debug.print(
            "40 resizes: {d} live textures, was {d}\n",
            .{ after.textures, settled.textures },
        );
    }
    try std.testing.expectEqual(settled.textures, after.textures);
}

test "the owning path still works: one device, taken and given back" {
    // **The one place in the suite that makes its own device**, and the reason
    // it is allowed to (`shared_device_scan_tests.zig` allow-lists exactly this
    // file, exactly once). Production takes this path — `SessionRenderer.init`
    // behind `zigame screenshot` and `zigame mcp` — while every test draws on
    // `sharedDevice`, which is deliberately never released. So without this
    // test, `HeadlessDevice.init` and `deinit` would have no coverage at all:
    // an adapter left unreleased, or a release in the wrong order, would ship.
    //
    // What is NOT allowed is a device per test. The crash inside the vendor DLL
    // (`nvoglv64.dll`, from `wgpuAdapterRequestDevice`) needs dozens of them,
    // and it lands on a different, innocent test each run (docs/TESTING.md).
    var device = headless.HeadlessDevice.init() catch |err| {
        std.debug.print("no headless GPU ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    // It is a real device with its own registries: a renderer built on it shows
    // up in ITS census, not in the shared one's.
    const empty = headless.census(device.instance);
    try std.testing.expectEqual(@as(usize, 1), empty.devices);
    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    const built = headless.census(device.instance);
    try std.testing.expect(built.textures > empty.textures);
    try std.testing.expect(built.render_pipelines > empty.render_pipelines);
    renderer.deinit();
    // …and it is handed back: queue, device, adapter, instance, in that order.
    device.deinit();
}

test "ZIGAME_ADAPTER=software puts the shared device on the software adapter, even beside a GPU" {
    // CI's GPU tier runs on lavapipe (Linux) and WARP (Windows) and asks for them
    // by name, so a run on a machine with a GPU draws on the same kind of
    // adapter. Without the variable this test has nothing to hold.
    const asked = std.c.getenv("ZIGAME_ADAPTER") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.sliceTo(asked, 0), "software")) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var info: wgpu.WGPUAdapterInfo = .{};
    try std.testing.expect(wgpu.wgpuAdapterGetInfo(device.adapter, &info) == wgpu.WGPUStatus_Success);
    defer wgpu.wgpuAdapterInfoFreeMembers(info);
    try std.testing.expectEqual(@as(u32, wgpu.WGPUAdapterType_CPU), @as(u32, @intCast(info.adapterType)));
    try std.testing.expect(device.software);
}

test "a headless device asks for the drivers the window asks for, Vulkan by name first" {
    // Asked for "any", wgpu takes a graphics card's OpenGL before Mesa's software Vulkan, and OpenGL
    // cannot run the 3D shaders: on a PC whose card has no Vulkan driver a screenshot or a
    // recording's video had the texts and a black world, while the editor's own window was right.
    const vulkan: wgpu.WGPUBackendType = wgpu.WGPUBackendType_Vulkan;
    const any: wgpu.WGPUBackendType = wgpu.WGPUBackendType_Undefined;
    var buffer: [4]headless.Ask = undefined;
    try std.testing.expectEqualSlices(headless.Ask, &.{
        .{ .backend = vulkan, .fallback = false },
        .{ .backend = any, .fallback = false },
        .{ .backend = vulkan, .fallback = true },
        .{ .backend = any, .fallback = true },
    }, headless.asks(.any, device_mod.adapterPreference(.linux, null), &buffer));
    try std.testing.expectEqualSlices(headless.Ask, &.{
        .{ .backend = vulkan, .fallback = true },
    }, headless.asks(.software, device_mod.adapterPreference(.linux, "vulkan"), &buffer));
}

test "drawing with OpenGL is said, because it cannot draw a 3D scene" {
    try std.testing.expect(device_mod.backendWarning(wgpu.WGPUBackendType_OpenGL) != null);
    try std.testing.expect(device_mod.backendWarning(wgpu.WGPUBackendType_OpenGLES) != null);
    for ([_]wgpu.WGPUBackendType{ wgpu.WGPUBackendType_Vulkan, wgpu.WGPUBackendType_D3D12, wgpu.WGPUBackendType_Metal }) |backend| {
        try std.testing.expectEqual(@as(?[]const u8, null), device_mod.backendWarning(backend));
    }
}

test "ZIGAME_ADAPTER: unset is any adapter, a GPU first; low-power prefers integrated; software is the fallback alone" {
    try std.testing.expectEqual(headless.AdapterChoice.any, headless.AdapterChoice.parse(null).?);
    try std.testing.expectEqualSlices(bool, &.{ false, true }, headless.AdapterChoice.any.fallbacks());
    try std.testing.expectEqual(headless.AdapterChoice.software, headless.AdapterChoice.parse("software").?);
    try std.testing.expectEqualSlices(bool, &.{true}, headless.AdapterChoice.software.fallbacks());
    const low = headless.AdapterChoice.parse("low-power").?;
    try std.testing.expectEqual(headless.AdapterChoice.low_power, low);
    try std.testing.expectEqualSlices(bool, &.{false}, low.fallbacks());
    // A misspelt name must not quietly run on the GPU the machine has.
    try std.testing.expectEqual(@as(?headless.AdapterChoice, null), headless.AdapterChoice.parse("lavapipe"));
    try std.testing.expectEqual(@as(?headless.AdapterChoice, null), headless.AdapterChoice.parse(""));
}
