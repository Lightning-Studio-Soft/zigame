const std = @import("std");
const expect = std.testing.expect;
const scene_mod = @import("scene.zig");
const Scene = scene_mod.Scene;
const camera_mod = @import("camera/camera.zig");
const perspective_mod = @import("camera/perspective.zig");
const light_mod = @import("light/light.zig");
const orthographic_mod = @import("camera/orthographic.zig");
const directional_mod = @import("light/directional.zig");
const point_mod = @import("light/point.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");

test "Scene build returns null without camera" {
    var s = Scene.init(std.testing.allocator);
    defer s.deinit();
    const data = try s.build(std.testing.allocator);
    try expect(data == null);
}

test "Scene build succeeds with camera" {
    var cam = perspective_mod.PerspectiveCamera{
        .pos = math.vec3(0, 5, 10),
        .target = math.vec3_zero,
        .up = math.vec3_up,
        .fov_y = 60.0,
        .near = 0.1,
        .far = 100.0,
    };
    const camera = camera_mod.Camera.init(&cam, &perspective_mod.PerspectiveCamera.vtable);

    var s = Scene.init(std.testing.allocator);
    defer s.deinit();
    _ = s.setCamera(camera);
    var data = (try s.build(std.testing.allocator)).?;
    defer data.deinit();
    try expect(data.light_count == 0);
}

test "Scene builder accumulates lights" {
    var cam = perspective_mod.PerspectiveCamera{
        .pos = math.vec3(0, 5, 10),
        .target = math.vec3_zero,
        .up = math.vec3_up,
        .fov_y = 60.0,
        .near = 0.1,
        .far = 100.0,
    };
    const camera = camera_mod.Camera.init(&cam, &perspective_mod.PerspectiveCamera.vtable);

    var sun = directional_mod.DirectionalLight{
        .direction = math.vec3(-0.5, -1.0, -0.3),
        .color = math.vec3(1, 1, 1),
        .intensity = 1.0,
    };
    const sun_light = light_mod.Light.init(&sun, &directional_mod.DirectionalLight.vtable);

    var s = Scene.init(std.testing.allocator);
    defer s.deinit();
    _ = s.setCamera(camera);
    try s.addLight(sun_light);
    _ = s.setAmbient(0.2);
    _ = s.setTime(1.5);
    _ = s.setScreen(1920, 1080);

    var data = (try s.build(std.testing.allocator)).?;
    defer data.deinit();
    try expect(data.light_count == 1);
    try expect(data.uniforms.ambient == 0.2);
    try expect(data.uniforms.time == 1.5);
    try expect(data.uniforms.screen_width == 1920.0);
}

test "Scene lightBytes returns correct size" {
    var cam = perspective_mod.PerspectiveCamera{
        .pos = math.vec3(0, 5, 10),
        .target = math.vec3_zero,
        .up = math.vec3_up,
        .fov_y = 60.0,
        .near = 0.1,
        .far = 100.0,
    };
    const camera = camera_mod.Camera.init(&cam, &perspective_mod.PerspectiveCamera.vtable);

    var sun = directional_mod.DirectionalLight{
        .direction = math.vec3(-0.5, -1.0, -0.3),
        .color = math.vec3(1, 1, 1),
        .intensity = 1.0,
    };
    const sun_light = light_mod.Light.init(&sun, &directional_mod.DirectionalLight.vtable);

    var s = Scene.init(std.testing.allocator);
    defer s.deinit();
    _ = s.setCamera(camera);
    try s.addLight(sun_light);
    try s.addLight(sun_light);

    var data = (try s.build(std.testing.allocator)).?;
    defer data.deinit();
    try expect(data.lightBytes().len == 2 * @sizeOf(light_mod.GpuLight));
}

test "Scene supports many lights without limit" {
    var cam = perspective_mod.PerspectiveCamera{
        .pos = math.vec3(0, 5, 10),
        .target = math.vec3_zero,
        .up = math.vec3_up,
        .fov_y = 60.0,
        .near = 0.1,
        .far = 100.0,
    };
    const camera = camera_mod.Camera.init(&cam, &perspective_mod.PerspectiveCamera.vtable);

    var sun = directional_mod.DirectionalLight{
        .direction = math.vec3(-0.5, -1.0, -0.3),
        .color = math.vec3(1, 1, 1),
        .intensity = 1.0,
    };
    const sun_light = light_mod.Light.init(&sun, &directional_mod.DirectionalLight.vtable);

    var s = Scene.init(std.testing.allocator);
    defer s.deinit();
    _ = s.setCamera(camera);

    // Add 200 lights — no limit
    for (0..200) |_| {
        try s.addLight(sun_light);
    }

    var data = (try s.build(std.testing.allocator)).?;
    defer data.deinit();
    try expect(data.light_count == 200);
    try expect(data.lightBytes().len == 200 * @sizeOf(light_mod.GpuLight));
}

/// The cluster `pbr.wgsl`'s `get_cluster_index` looks a pixel up in, from the
/// uniforms it is given and the depth the projection wrote.
fn shaderCluster(uniforms: anytype, ndc: math.Vec) u32 {
    const near = uniforms.cluster_z_near;
    const far = uniforms.cluster_z_far;
    const depth = if (uniforms.orthographic == 1) near + ndc[2] * (far - near) else near * far / (far - ndc[2] * (far - near));
    const effective_near = @max(near, 0) + 9.5;
    const slices: f32 = @floatFromInt(uniforms.cluster_z);
    const slice = @min(@as(u32, @intFromFloat(slices * @log(@max(depth, effective_near) / effective_near) / uniforms.cluster_log_ratio)), uniforms.cluster_z - 1);
    const across: f32 = @floatFromInt(uniforms.cluster_x);
    const down: f32 = @floatFromInt(uniforms.cluster_y);
    const x = @min(@as(u32, @intFromFloat((ndc[0] * 0.5 + 0.5) * across)), uniforms.cluster_x - 1);
    const y = @min(@as(u32, @intFromFloat((0.5 - ndc[1] * 0.5) * down)), uniforms.cluster_y - 1);
    return x + y * uniforms.cluster_x + slice * uniforms.cluster_x * uniforms.cluster_y;
}

/// Every pixel within `range` of a lamp finds that lamp in the cluster the
/// shader looks it up in. Returns how many points were on screen.
fn expectLampReachesItsPixels(camera: camera_mod.Camera, distances: []const f32, range: f32) !usize {
    const aspect: f32 = 16.0 / 9.0;
    const view_proj = zm.mul(camera.vtable.viewMatrix(camera.ptr), camera.vtable.projectionMatrix(camera.ptr, aspect));
    var seen: usize = 0;
    for (distances) |distance| {
        const lamp: point_mod.PointLight = .{ .position = math.vec3(1.5, -1, -distance), .range = range };
        var s = Scene.init(std.testing.allocator);
        defer s.deinit();
        _ = s.setCamera(camera).setScreen(1920, 1080);
        try s.addLight(lamp.light());
        var data = (try s.build(std.testing.allocator)).?;
        defer data.deinit();
        for (0..9) |ix| for (0..9) |iy| for (0..9) |iz| {
            const offset = math.vec3(@floatFromInt(ix), @floatFromInt(iy), @floatFromInt(iz)) * math.splat3(0.25) - math.vec3(1, 1, 1);
            if (math.length3(offset)[0] > 0.95) continue;
            const point = lamp.position + offset * math.splat3(range);
            const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
            if (clip[3] <= 0) continue;
            const ndc = math.vec3(clip[0] / clip[3], clip[1] / clip[3], clip[2] / clip[3]);
            if (@abs(ndc[0]) >= 1 or @abs(ndc[1]) >= 1 or ndc[2] <= 0 or ndc[2] >= 1) continue;
            seen += 1;
            const cluster = data.cluster_data.offsets[shaderCluster(data.uniforms, ndc)];
            if (std.mem.indexOfScalar(u32, data.cluster_data.light_indices[cluster.offset..][0..cluster.count], 0) == null) {
                std.debug.print("the lamp {d} m away is missing at {d}\n", .{ distance, point });
                return error.LampMissing;
            }
        };
    }
    return seen;
}

test "a lamp lights every pixel in its range, wherever the camera's far plane is" {
    for ([_]f32{ 8, 12 }) |range| {
        for ([_]f32{ 5, 60, 100, 200, 1000, 20000 }) |far| {
            const cam: perspective_mod.PerspectiveCamera = .{ .pos = math.vec3_zero, .target = math.vec3(0, 0, -1), .fov_y = math.toRadians(50), .near = 0.1, .far = far };
            errdefer std.debug.print("far plane {d}, range {d}\n", .{ far, range });
            try expect(try expectLampReachesItsPixels(cam.camera(), &.{ 4, 10, 14, 22, 35, 55, 90, 150 }, range) > 0);
        }
        const flat: orthographic_mod.OrthographicCamera = .{ .pos = math.vec3_zero, .target = math.vec3(0, 0, -1), .up = math.vec3_up, .size = 24, .near = 0.1, .far = 1000 };
        errdefer std.debug.print("orthographic, range {d}\n", .{range});
        try expect(try expectLampReachesItsPixels(flat.camera(), &.{ 4, 10, 14, 22, 35, 55, 90, 150 }, range) > 0);
    }
}
