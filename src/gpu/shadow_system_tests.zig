/// Tests for the shadow system: the sun's cascade fit, the point-light cubemap
/// encoding and the per-frame shadow budget.
///
/// The fit tests are the regression net for the bug that made shadows invisible:
/// `buildSunShadow` used to hand the light-view-space z bounds (negative, in a
/// right-handed basis) straight to `orthographicRh`, which wants positive near/far
/// distances. Every caster then projected to an NDC depth well past 1, the rasteriser
/// clipped it, the map stayed at its 1.0 clear and every receiver read "lit".
const std = @import("std");
const expect = std.testing.expect;
const shadow = @import("shadow_system.zig");
const constants = @import("constants.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const light_mod = @import("../scene/light/light.zig");

const GpuLight = light_mod.GpuLight;
const Vec = math.Vec;

/// A camera looking at the origin from `eye`, as `world_renderer` builds it.
fn testCamera(eye: Vec, target: Vec) shadow.CameraView {
    const view = math.lookAtRh(eye, target, math.vec3_up);
    const proj = math.perspectiveFovRh(math.toRadians(50.0), 16.0 / 10.0, 0.1, 1000.0);
    const view_proj = zm.mul(view, proj);
    return .{
        .position = eye,
        .forward = shadow.viewForward(view),
        .view_proj = view_proj,
        .inv_view_proj = zm.inverse(view_proj),
    };
}

/// Where `point` lands in the sun's clip space: NDC xyz.
fn projectIntoSun(sun: shadow.SunShadow, point: Vec) Vec {
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), sun.view_proj);
    return math.vec4(clip[0] / clip[3], clip[1] / clip[3], clip[2] / clip[3], 1.0);
}

/// The sun of the sandbox scene: 45° down towards -Z.
const sandbox_sun_dir = math.vec3(0, -0.7071, -0.7071);

test "viewForward recovers the direction the camera looks along" {
    const view = math.lookAtRh(math.vec3(3, 4, 5), math.vec3(0, 0, 0), math.vec3_up);
    const forward = shadow.viewForward(view);
    const expected = math.normalize3(math.vec3(-3, -4, -5));
    try std.testing.expectApproxEqAbs(expected[0], forward[0], 0.001);
    try std.testing.expectApproxEqAbs(expected[1], forward[1], 0.001);
    try std.testing.expectApproxEqAbs(expected[2], forward[2], 0.001);
}

test "splitDepthNdc stays inside the depth range and grows with distance" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const near_split = shadow.splitDepthNdc(camera, 5.0);
    const far_split = shadow.splitDepthNdc(camera, 40.0);
    try expect(near_split > 0.0 and near_split <= 1.0);
    try expect(far_split > near_split);
    // Past the camera's own far plane the split saturates instead of running away.
    try expect(shadow.splitDepthNdc(camera, 100_000.0) <= 1.0);
}

test "frustumSphere keeps its radius while the camera turns" {
    const distance: f32 = 40.0;
    const first = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1, 0));
    const second = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(6, 3, -2));
    const sphere_a = shadow.frustumSphere(first.inv_view_proj, shadow.splitDepthNdc(first, distance));
    const sphere_b = shadow.frustumSphere(second.inv_view_proj, shadow.splitDepthNdc(second, distance));
    try expect(sphere_a.radius > 1.0);
    // A stable radius is what stops the shadow edges crawling when the player turns.
    try std.testing.expectApproxEqRel(sphere_a.radius, sphere_b.radius, 0.02);
}

test "the sun's cascade projects scene geometry inside the depth clip range" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const sphere = shadow.frustumSphere(camera.inv_view_proj, shadow.splitDepthNdc(camera, constants.SUN_SHADOW_DISTANCE));
    const sun = shadow.buildSunShadow(sandbox_sun_dir, sphere, constants.CSM_CASCADE_SIZE);

    // The sandbox: ground at y=0, a 1 m cube on it, a sphere floating at y=3.
    const points = [_]Vec{
        math.vec3(0, 0, 0),
        math.vec3(0, 1, 0),
        math.vec3(1.9, 3, -0.9),
        math.vec3(-4, 0, 4),
        math.vec3(4, 0, -4),
    };
    for (points) |point| {
        const ndc = projectIntoSun(sun, point);
        try expect(ndc[2] >= 0.0);
        try expect(ndc[2] <= 1.0);
        try expect(ndc[0] >= -1.0 and ndc[0] <= 1.0);
        try expect(ndc[1] >= -1.0 and ndc[1] <= 1.0);
    }
}

test "a caster above the shadowed volume still lands in the map" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const sphere = shadow.frustumSphere(camera.inv_view_proj, shadow.splitDepthNdc(camera, constants.SUN_SHADOW_DISTANCE));
    const sun = shadow.buildSunShadow(math.vec3(0, -1, 0), sphere, constants.CSM_CASCADE_SIZE);

    // Straight up from the origin, just under the documented caster extent.
    const high = projectIntoSun(sun, math.vec3(0, sphere.radius + constants.SUN_CASTER_EXTENT * 0.9, 0));
    try expect(high[2] >= 0.0 and high[2] <= 1.0);
}

test "the cascade orders depth from the light: a caster is nearer than its receiver" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const sphere = shadow.frustumSphere(camera.inv_view_proj, shadow.splitDepthNdc(camera, constants.SUN_SHADOW_DISTANCE));
    const sun = shadow.buildSunShadow(sandbox_sun_dir, sphere, constants.CSM_CASCADE_SIZE);

    const cube_top = projectIntoSun(sun, math.vec3(0, 1, 0));
    const ground_under = projectIntoSun(sun, math.vec3(0, 0, -1));
    // Both project to (nearly) the same texel, because the sun rakes 45° down -Z.
    try std.testing.expectApproxEqAbs(cube_top[0], ground_under[0], 0.01);
    try std.testing.expectApproxEqAbs(cube_top[1], ground_under[1], 0.01);
    // And the caster is closer to the light, so its depth is smaller: the comparison
    // sampler then reports the ground as occluded.
    try expect(cube_top[2] < ground_under[2]);
}

test "the cascade reports a usable texel size and depth range" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const sphere = shadow.frustumSphere(camera.inv_view_proj, shadow.splitDepthNdc(camera, constants.SUN_SHADOW_DISTANCE));
    const sun = shadow.buildSunShadow(sandbox_sun_dir, sphere, constants.CSM_CASCADE_SIZE);

    // 2 * radius spread over the map, so a 2048² map over ~50 m is centimetres.
    const expected_texel = 2.0 * sphere.radius / @as(f32, @floatFromInt(constants.CSM_CASCADE_SIZE));
    try std.testing.expectApproxEqRel(expected_texel, sun.texel_world, 0.001);
    try expect(sun.texel_world > 0.0 and sun.texel_world < 1.0);
    try std.testing.expectApproxEqRel(2.0 * sphere.radius + constants.SUN_CASTER_EXTENT - 0.05, sun.depth_range, 0.001);
}

test "the cascade window is snapped to whole texels" {
    const camera = testCamera(math.vec3(0.0137, 2.6, 6.5), math.vec3(0.0137, 1.0, 0));
    const sphere = shadow.frustumSphere(camera.inv_view_proj, shadow.splitDepthNdc(camera, constants.SUN_SHADOW_DISTANCE));
    const sun = shadow.buildSunShadow(sandbox_sun_dir, sphere, constants.CSM_CASCADE_SIZE);

    // The window's centre is every second texel in light space, so the sphere centre
    // is a texel from it at the most. Without the
    // snap that offset would be an arbitrary fraction that changes every frame, and
    // every shadow edge would shimmer as the camera moves.
    const radius = sun.texel_world * @as(f32, @floatFromInt(constants.CSM_CASCADE_SIZE)) / 2.0;
    const center_ndc = projectIntoSun(sun, sphere.center);
    for ([2]f32{ center_ndc[0], center_ndc[1] }) |axis_ndc| {
        const texels_off = @abs(axis_ndc) * radius / sun.texel_world;
        try expect(texels_off <= 1.0001);
    }
}

test "visual quality: sun shadow texels stay anchored to world space as the camera moves" {
    const first = shadow.buildSunShadow(sandbox_sun_dir, .{ .center = math.vec3(0, 0, 0), .radius = 20 }, 2048);
    const next = shadow.buildSunShadow(sandbox_sun_dir, .{ .center = math.vec3(first.texel_world * 0.37, 0, 0), .radius = 20 }, 2048);
    const point = math.vec3(1, 0, -1);
    const before = projectIntoSun(first, point);
    const after = projectIntoSun(next, point);
    inline for (0..2) |axis| {
        const pixels = (after[axis] - before[axis]) * 1024;
        try std.testing.expectApproxEqAbs(@round(pixels), pixels, 0.001);
    }
}

test "the texels of a map half as wide stay anchored too, wherever the window is" {
    const first = shadow.buildSunShadow(sandbox_sun_dir, .{ .center = math.vec3(0, 0, 0), .radius = 20 }, 4096);
    const point = math.vec3(1, 0, -1);
    const before = projectIntoSun(first, point);
    for (1..40) |step| {
        const away = first.texel_world * 0.61 * @as(f32, @floatFromInt(step));
        const next = shadow.buildSunShadow(sandbox_sun_dir, .{ .center = math.vec3(away, 0, -0.7 * away), .radius = 20 }, 4096);
        const after = projectIntoSun(next, point);
        inline for (0..2) |axis| {
            const pixels = (after[axis] - before[axis]) * 1024;
            try std.testing.expectApproxEqAbs(@round(pixels), pixels, 0.01);
        }
    }
}

test "a directional light that does not cast gets no cascade" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const lights = [_]GpuLight{.{ .dir_y = -1, .dir_w = 0, .col_w = 2.0, .param_z = 0.0 }};
    const frame = shadow.buildShadowFrame(&lights, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE);
    try expect(!frame.has_directional);
    try expect(shadow.toGpuShadowData(&frame).sun_enabled == 0);
}

test "a casting directional light fills the frame and the upload" {
    const camera = testCamera(math.vec3(0, 2.6, 6.5), math.vec3(0, 1.0, 0));
    const lights = [_]GpuLight{.{ .dir_y = -1, .dir_z = -1, .dir_w = 0, .col_w = 2.0, .param_z = 1.0 }};
    const frame = shadow.buildShadowFrame(&lights, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE);
    try expect(frame.has_directional);

    const uploaded = shadow.toGpuShadowData(&frame);
    try expect(uploaded.sun_enabled == 1);
    // Whether shadows meet their casters stands in a number that 1.0 left at 0.
    var as_ever = frame;
    as_ever.meets = false;
    try expect(uploaded.cascade_offsets[0][2] == 1);
    try expect(shadow.toGpuShadowData(&as_ever).cascade_offsets[0][2] == 0);
    try expect(uploaded.sun_texel_world > 0.0);
    try expect(uploaded.sun_depth_range > 1.0);
    // zmath rows upload as the GPU's columns, so the matrix goes out untransposed.
    try std.testing.expectEqual(frame.sun.view_proj[3][3], uploaded.sun_view_proj[3][3]);
}

test "buildPointLightMatrices produces 6 distinct faces" {
    const matrices = shadow.buildPointLightMatrices(math.vec3(5, 3, -2), 20.0);
    for (matrices) |candidate| {
        const is_identity = candidate[0][0] == 1.0 and candidate[1][1] == 1.0 and candidate[2][2] == 1.0 and candidate[3][3] == 1.0 and candidate[0][1] == 0.0;
        try expect(!is_identity);
    }
}

/// Where WebGPU's cube sampler reads a direction: the face of its major axis
/// and (s, t) on it, t = 0 the FIRST row of the face in memory — the table in
/// the WebGPU spec ("cube map face selection"), same as every other API's.
fn cubeSampleCoords(direction: Vec) struct { face: usize, s: f32, t: f32 } {
    const x = direction[0];
    const y = direction[1];
    const z = direction[2];
    const ax = @abs(x);
    const ay = @abs(y);
    const az = @abs(z);
    var face: usize = undefined;
    var sc: f32 = undefined;
    var tc: f32 = undefined;
    var major: f32 = undefined;
    if (ax >= ay and ax >= az) {
        face = if (x > 0) 0 else 1;
        sc = if (x > 0) -z else z;
        tc = -y;
        major = ax;
    } else if (ay >= az) {
        face = if (y > 0) 2 else 3;
        sc = x;
        tc = if (y > 0) z else -z;
        major = ay;
    } else {
        face = if (z > 0) 4 else 5;
        sc = if (z > 0) x else -x;
        tc = -y;
        major = az;
    }
    return .{ .face = face, .s = (sc / major + 1) * 0.5, .t = (tc / major + 1) * 0.5 };
}

test "every point-light cube face is drawn where WebGPU's cube sampler reads it" {
    // A face drawn with the OpenGL recipe (up = -Y on the side faces) comes
    // out upside down on a y-down API: the shader then compares a floor
    // fragment against the depth of the ceiling above it, and a point light's
    // shadow never shows (`local_shadow_render_tests.zig` measured it).
    const position = math.vec3(1, 2, -3);
    const matrices = shadow.buildPointLightMatrices(position, 10.0);
    const directions = [_]Vec{
        math.vec3(1, 0.3, -0.2),   math.vec3(1, -0.4, 0.5),   math.vec3(-1, 0.3, 0.2),
        math.vec3(-1, -0.2, -0.6), math.vec3(0.3, 1, 0.4),    math.vec3(-0.5, 1, -0.2),
        math.vec3(0.2, -1, 0.3),   math.vec3(-0.4, -1, -0.5), math.vec3(0.3, 0.2, 1),
        math.vec3(-0.6, -0.3, 1),  math.vec3(0.4, 0.5, -1),   math.vec3(-0.2, -0.6, -1),
    };
    for (directions) |direction| {
        const expected = cubeSampleCoords(direction);
        const point = position + direction * math.splat3(2.0);
        const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), matrices[expected.face]);
        // NDC to the attachment's texel space: x right, y DOWN from row 0.
        const s = clip[0] / clip[3] * 0.5 + 0.5;
        const t = 0.5 - clip[1] / clip[3] * 0.5;
        try std.testing.expectApproxEqAbs(expected.s, s, 1e-4);
        try std.testing.expectApproxEqAbs(expected.t, t, 1e-4);
    }
}

test "pointShadowDepth matches what the cubemap face actually stores" {
    const position = math.vec3(0, 4, 0);
    const range: f32 = 20.0;
    const matrices = shadow.buildPointLightMatrices(position, range);

    // A point 3 m below the light lands on the -Y face (index 3).
    const sample = math.vec4(0, 1, 0, 1);
    const clip = zm.mul(sample, matrices[3]);
    const stored = clip[2] / clip[3];
    const predicted = shadow.pointShadowDepth(3.0, range);
    // The shader rebuilds `predicted` from the fragment position; if the two drifted
    // apart every point-light shadow would be uniformly on or off.
    try std.testing.expectApproxEqAbs(stored, predicted, 0.0005);
    try expect(predicted > 0.0 and predicted < 1.0);
}

test "shadow priority sorts point lights by importance and keeps spots out of the cube budget" {
    const camera = testCamera(math.vec3(0, 0, 0.001), math.vec3(0, 0, -1));

    const lights = [_]GpuLight{
        // Close bright torch (point light at distance 5, intensity 10).
        .{ .dir_w = 1.0, .col_w = 10.0, .pos_x = 5.0, .pos_w = 15.0, .param_z = 1.0 },
        // Far dim light (point light at distance 100, intensity 1).
        .{ .dir_w = 1.0, .col_w = 1.0, .pos_x = 100.0, .pos_w = 5.0, .param_z = 1.0 },
        // A spot: it gets a spot map (its own budget), never a cube.
        .{ .dir_y = -1, .dir_w = 2.0, .col_w = 5.0, .pos_y = 3.0, .pos_w = 20.0, .param_z = 1.0 },
        // A point light that opted out.
        .{ .dir_w = 1.0, .col_w = 50.0, .pos_x = 1.0, .pos_w = 30.0, .param_z = 0.0 },
    };
    const frame = shadow.buildShadowFrame(&lights, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE);

    try expect(frame.local_shadow_count == 2);
    try expect(frame.local_shadows[0].light_index == 0);
    try expect(frame.local_shadows[1].light_index == 1);
    try expect(frame.local_shadows[0].face_count == 6);
}

test "the shadow budget caps how many local lights get a map" {
    const camera = testCamera(math.vec3(0, 0, 0.001), math.vec3(0, 0, -1));
    var lights: [constants.MAX_SHADOW_CASTING_LIGHTS + 4]GpuLight = undefined;
    for (&lights, 0..) |*light, index| {
        light.* = .{
            .dir_w = 1.0,
            .col_w = 1.0,
            .pos_x = @floatFromInt(index),
            .pos_w = 10.0,
            .param_z = 1.0,
        };
    }
    const frame = shadow.buildShadowFrame(&lights, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE);
    try expect(frame.local_shadow_count == constants.MAX_SHADOW_CASTING_LIGHTS);
}

test "GpuShadowData matches the WGSL uniform layout" {
    try expect(@sizeOf(shadow.GpuShadowData) % 16 == 0);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(shadow.GpuShadowData, "sun_view_proj"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(shadow.GpuShadowData, "sun_texel_world"));
    try std.testing.expectEqual(@as(usize, 68), @offsetOf(shadow.GpuShadowData, "sun_depth_range"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(shadow.GpuShadowData, "sun_enabled"));
    try std.testing.expectEqual(@as(usize, 76), @offsetOf(shadow.GpuShadowData, "local_shadow_count"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(shadow.GpuShadowData, "light_indices"));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(shadow.GpuShadowData, "spot_count"));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(shadow.GpuShadowData, "spot_indices"));
    try std.testing.expectEqual(@as(usize, 160), @offsetOf(shadow.GpuShadowData, "spot_view_proj"));
    try std.testing.expectEqual(@as(usize, 672), @offsetOf(shadow.GpuShadowData, "spot_params"));
    try std.testing.expectEqual(@as(usize, 116), @offsetOf(shadow.GpuShadowData, "cascade_count"));
    try std.testing.expectEqual(@as(usize, 120), @offsetOf(shadow.GpuShadowData, "cascade_blend"));
    try std.testing.expectEqual(@as(usize, 124), @offsetOf(shadow.GpuShadowData, "sun_penumbra"));
    try std.testing.expectEqual(@as(usize, 800), @offsetOf(shadow.GpuShadowData, "cascade_splits"));
    try std.testing.expectEqual(@as(usize, 816), @offsetOf(shadow.GpuShadowData, "camera_forward"));
    try std.testing.expectEqual(@as(usize, 832), @offsetOf(shadow.GpuShadowData, "cascade_view_proj"));
    try std.testing.expectEqual(@as(usize, 1088), @offsetOf(shadow.GpuShadowData, "cascade_params"));
    try std.testing.expectEqual(@as(usize, 1152), @offsetOf(shadow.GpuShadowData, "cascade_offsets"));
    try std.testing.expectEqual(@as(usize, 1536), @sizeOf(shadow.GpuShadowData));
}

test "a spot's shadow projection holds its whole outer cone, just inside the edge" {
    const position = math.vec3(1, 4, -2);
    const direction = math.normalize3(math.vec3(0.3, -1, 0.2));
    const outer_degrees: f32 = 35;
    const spot = shadow.buildSpotShadow(position, direction, @cos(math.toRadians(outer_degrees)), 12, constants.SPOT_SHADOW_SIZE);
    // A ring of points on the outer cone, 5 m out.
    const side = math.normalize3(math.cross3(direction, math.vec3(0, 0, 1)));
    const other = math.cross3(direction, side);
    var widest: f32 = 0;
    for (0..16) |step| {
        const angle = @as(f32, @floatFromInt(step)) * std.math.pi / 8.0;
        const around = side * math.splat3(@cos(angle)) + other * math.splat3(@sin(angle));
        const ray = direction * math.splat3(@cos(math.toRadians(outer_degrees))) + around * math.splat3(@sin(math.toRadians(outer_degrees)));
        const point = position + ray * math.splat3(5.0);
        const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), spot.view_proj);
        const ndc_x = clip[0] / clip[3];
        const ndc_y = clip[1] / clip[3];
        const depth = clip[2] / clip[3];
        try expect(@abs(ndc_x) <= 1.0 and @abs(ndc_y) <= 1.0);
        try expect(depth > 0.0 and depth < 1.0);
        // The cone's edge is the circle inscribed in the map, one texel in.
        const radius = @sqrt(ndc_x * ndc_x + ndc_y * ndc_y);
        try expect(radius < 1.0);
        widest = @max(widest, radius);
    }
    try expect(widest > 0.99);
    try std.testing.expectApproxEqAbs(@as(f32, 12), spot.far, 1e-4);
}

test "spots get their own shadow budget, the most important first" {
    const camera = testCamera(math.vec3(0, 0, 0.001), math.vec3(0, 0, -1));
    var lights: [constants.MAX_SPOT_SHADOWS + 3]GpuLight = undefined;
    for (&lights, 0..) |*light, index| {
        light.* = .{
            .dir_y = -1,
            .dir_w = 2.0,
            // The farther down the list, the closer to the camera.
            .col_w = 1.0,
            .pos_x = @floatFromInt(40 - index),
            .pos_w = 10.0,
            .param_x = 0.9,
            .param_y = 0.8,
            .param_z = 1.0,
        };
    }
    // One that asked for no shadow, right at the camera.
    lights[0].param_z = 0;
    lights[0].pos_x = 0;
    const frame = shadow.buildShadowFrame(&lights, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE);
    try expect(frame.spot_shadow_count == constants.MAX_SPOT_SHADOWS);
    try expect(frame.local_shadow_count == 0);
    // The nearest casting spot (the last) first; the opted-out one nowhere.
    try expect(frame.spot_shadows[0].light_index == lights.len - 1);
    for (frame.spot_shadows[0..frame.spot_shadow_count]) |spot| try expect(spot.light_index != 0);
    const uploaded = shadow.toGpuShadowData(&frame);
    try expect(uploaded.spot_count == constants.MAX_SPOT_SHADOWS);
    try expect(uploaded.spot_indices[0] == lights.len - 1);
    try std.testing.expectApproxEqAbs(@as(f32, 10), uploaded.spot_params[0][2], 1e-4);
}

test "cascade splits grow from the camera out to the shadow distance" {
    const splits = shadow.cascadeSplits(0.1, 120, 4);
    try std.testing.expectApproxEqAbs(@as(f32, 120), splits[3], 1e-4);
    for (1..4) |index| try expect(splits[index] > splits[index - 1]);
    // The near cascade is the small one: well under an even quarter.
    try expect(splits[0] < 30);
    const two = shadow.cascadeSplits(0.1, 50, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 50), two[1], 1e-4);
    try expect(two[0] > 0.1 and two[0] < 50);
}

test "one cascade builds exactly the frame it always did" {
    const camera = testCamera(math.vec3(3, 4, 9), math.vec3(0, 0, 0));
    const lights = [_]GpuLight{.{ .dir_x = 0.3, .dir_y = -1, .dir_z = -0.4, .dir_w = 0, .col_w = 2.0, .param_z = 1.0 }};
    const before = shadow.buildShadowFrame(&lights, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE);
    const one = shadow.buildShadowFrameWith(&lights, camera, .{ .cascades = 1, .blend = 0.3 }, constants.CSM_CASCADE_SIZE);
    try std.testing.expectEqual(@as(u32, 1), one.cascade_count);
    try expect(std.meta.eql(before.sun.view_proj, one.sun.view_proj));
    try std.testing.expectEqual(before.sun.texel_world, one.sun.texel_world);
    try std.testing.expectEqual(before.sun.depth_range, one.sun.depth_range);
    const uploaded_before = shadow.toGpuShadowData(&before);
    const uploaded_one = shadow.toGpuShadowData(&one);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&uploaded_before)[0..80], std.mem.asBytes(&uploaded_one)[0..80]);
}

test "each cascade holds its slice of the view, and the next holds its blend band" {
    const camera = testCamera(math.vec3(0, 6, 10), math.vec3(0, 0, -20));
    const lights = [_]GpuLight{.{ .dir_x = 0.5, .dir_y = -1, .dir_z = 0.2, .dir_w = 0, .col_w = 2.0, .param_z = 1.0 }};
    const settings = shadow.SunSettings{ .cascades = 4, .distance = 100, .blend = 0.2 };
    const frame = shadow.buildShadowFrameWith(&lights, camera, settings, 2048);
    try std.testing.expectEqual(@as(u32, 4), frame.cascade_count);
    var previous_end: f32 = 0.2;
    for (0..4) |cascade| {
        const end = frame.cascade_splits[cascade];
        const band_start = end - settings.blend * (end - previous_end);
        // Frustum corners at the slice's far end, and at the band's start, land
        // inside this cascade's box; the band's start also lands inside the next.
        for ([_]f32{ end, band_start }) |distance| {
            const ndc = shadow.splitDepthNdc(camera, distance);
            for ([_]f32{ -1, 1 }) |x| for ([_]f32{ -1, 1 }) |y| {
                const homogeneous = zm.mul(math.vec4(x, y, ndc, 1), camera.inv_view_proj);
                const corner = math.vec4(homogeneous[0] / homogeneous[3], homogeneous[1] / homogeneous[3], homogeneous[2] / homogeneous[3], 1);
                const targets: []const usize = if (distance == band_start and cascade + 1 < 4) &.{ cascade, cascade + 1 } else &.{cascade};
                for (targets) |index| {
                    const clip = zm.mul(corner, frame.cascades[index].view_proj);
                    try expect(@abs(clip[0] / clip[3]) <= 1.001 and @abs(clip[1] / clip[3]) <= 1.001);
                    try expect(clip[2] / clip[3] >= 0 and clip[2] / clip[3] <= 1);
                }
            };
        }
        // Near cascades are finer.
        if (cascade > 0) try expect(frame.cascades[cascade].texel_world > frame.cascades[cascade - 1].texel_world);
        previous_end = end;
    }
    const uploaded = shadow.toGpuShadowData(&frame);
    try std.testing.expectEqual(@as(u32, 4), uploaded.cascade_count);
    try std.testing.expectApproxEqAbs(@as(f32, 100), uploaded.cascade_splits[3], 1e-4);
}

test "cascade settings a file could hold are made usable" {
    const wild = (shadow.SunSettings{ .cascades = 99, .distance = std.math.nan(f32), .blend = 7 }).sanitized();
    try std.testing.expectEqual(@as(u32, 4), wild.cascades);
    try std.testing.expectEqual(constants.SUN_SHADOW_DISTANCE, wild.distance);
    try std.testing.expectEqual(@as(f32, 0.5), wild.blend);
    try std.testing.expectEqual(@as(u32, 1), (shadow.SunSettings{ .cascades = 0 }).sanitized().cascades);
}

test "a light's size becomes the penumbra the shader widens by" {
    // The real sun, half a degree across: 8.7 mm of penumbra per metre, so 4.4 to either side. 1.0 took all of it for one.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0043633), (shadow.SunSettings{ .softness = 0.5 }).penumbraPerMetre(), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0087266), (shadow.SunSettings{ .softness = 0.5, .meets = false }).penumbraPerMetre(), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), (shadow.SunSettings{}).penumbraPerMetre());
    const camera = testCamera(math.vec3(0, 3, 6), math.vec3(0, 0, 0));
    const lights = [_]GpuLight{
        .{ .dir_y = -1, .dir_w = 0, .col_w = 2.0, .param_z = 1.0 },
        .{ .dir_y = -1, .dir_w = 2.0, .col_w = 5.0, .pos_y = 3.0, .pos_w = 20.0, .param_x = 0.9, .param_y = 0.8, .param_z = 1.0, .param_w = 0.25 },
    };
    const frame = shadow.buildShadowFrameWith(&lights, camera, .{ .softness = 2 }, 2048);
    const uploaded = shadow.toGpuShadowData(&frame);
    try std.testing.expectApproxEqAbs(@tan(std.math.degreesToRadians(@as(f32, 1.0))), uploaded.sun_penumbra, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), uploaded.spot_params[0][0], 1e-6);
    // A hard sun and a hard spot upload zeros: the shader's old paths.
    const hard = shadow.toGpuShadowData(&shadow.buildShadowFrameWith(&lights[0..1].*, camera, .{}, 2048));
    try std.testing.expectEqual(@as(f32, 0), hard.sun_penumbra);
    try std.testing.expectEqual(@as(f32, 0), (shadow.SunSettings{ .softness = std.math.inf(f32) }).sanitized().softness);
}

test "the sun's shadow meets what throws it, but a wide sun's in coarse maps keeps 1.0's bias" {
    const camera = testCamera(math.vec3(0, 3, 6), math.vec3(0, 0, 0));
    const lights = [_]GpuLight{.{ .dir_y = -1, .dir_w = 0, .col_w = 2.0, .param_z = 1.0 }};
    const Case = struct { sun: shadow.SunSettings, size: u32 = 4096, lamps: f32 = 1, own: f32 };
    for ([_]Case{
        .{ .sun = .{}, .own = 1 },
        .{ .sun = .{ .softness = 3 }, .own = 1 },
        // As it comes out of a sum.
        .{ .sun = .{ .softness = 3.0001 }, .own = 1 },
        .{ .sun = .{ .softness = 3.01 }, .own = 0 },
        .{ .sun = .{ .cascades = 0, .softness = 10 }, .own = 0 },
        .{ .sun = .{ .cascades = 2, .softness = 3.01 }, .own = 0 },
        .{ .sun = .{ .cascades = 3, .softness = 10 }, .own = 1 },
        .{ .sun = .{ .cascades = 4, .softness = 3.01 }, .own = 1 },
        .{ .sun = .{ .cascades = 1, .softness = 3 }, .size = 2048, .own = 1 },
        .{ .sun = .{ .cascades = 3, .softness = 3.01 }, .size = 2048, .own = 0 },
        .{ .sun = .{ .cascades = 1, .softness = 1.4 }, .size = 1024, .own = 1 },
        .{ .sun = .{ .cascades = 3, .softness = 1.41 }, .size = 1024, .own = 0 },
        .{ .sun = .{}, .size = 1024, .own = 1 },
        .{ .sun = .{ .softness = std.math.nan(f32) }, .own = 1 },
        .{ .sun = .{ .cascades = 3, .softness = 4, .meets = false }, .lamps = 0, .own = 0 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        const told = shadow.toGpuShadowData(&shadow.buildShadowFrameWith(&lights, camera, case.sun, case.size)).cascade_offsets[0];
        // The lamps' shadows meet what throws them whatever the sun's do.
        try std.testing.expectEqual(case.lamps, told[2]);
        try std.testing.expectEqual(case.own, told[3]);
    }
}

test "what a lit pixel costs: one copy of the sun's filter, and no loop a driver can unroll" {
    // The lit shader was 8,700 instructions with 496 texture reads on a Radeon:
    // the soft shadow's 16 and 32 taps, unrolled at every cascade, spot and
    // toon call, and every pixel paid for their registers with no soft light in
    // the scene (docs/RENDERING.md -> "What a lit pixel costs").
    const pbr = @embedFile("../shaders/pbr.wgsl");
    const count = std.mem.count;
    // One call each, and one definition.
    try std.testing.expectEqual(@as(usize, 1), count(u8, pbr, "sun_pcss("));
    try std.testing.expectEqual(@as(usize, 1), count(u8, @embedFile("../shaders/sun_soft.wgsl"), "sun_pcss("));
    try std.testing.expectEqual(@as(usize, 2), count(u8, pbr, "sun_tent("));
    try std.testing.expectEqual(@as(usize, 2), count(u8, pbr, "sample_cascade("));
    // The tap count is the uniform's, so it is known to no compiler.
    try std.testing.expectEqual(@as(usize, 0), count(u8, pbr, "PCSS_FILTER_TAPS"));
    // What few surfaces wear is not in it: the layers are a module of their own,
    // each one off until a pipeline turns it on, and a picture of baked shading
    // or a second UV layout is a constant the plain pipelines leave off.
    const layers = @embedFile("../shaders/pbr_layers.wgsl");
    for (std.enums.values(@import("../assets/surface_layers.zig").Layer)) |layer| {
        var upper: [32]u8 = undefined;
        const name = std.ascii.upperString(&upper, @tagName(layer));
        try std.testing.expectEqual(@as(usize, 0), count(u8, pbr, "LAYER_"));
        var line: [96]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), count(u8, layers, try std.fmt.bufPrint(&line, "override LAYER_{s}: bool = false;", .{name})));
    }
    // Nor is what is more than the maps: depth, wear and the like.
    const surface_pipeline = @import("surface_pipeline.zig");
    const surface = surface_pipeline.surface_src;
    for (std.enums.values(surface_pipeline.Part)) |part| {
        try std.testing.expectEqual(@as(usize, 0), count(u8, pbr, part.constant()));
        var line: [96]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), count(u8, surface, try std.fmt.bufPrint(&line, "override {s}: bool = false;", .{part.constant()})));
    }
    try std.testing.expectEqual(@as(usize, 1), count(u8, pbr, "override LIT_UV1: bool = false;"));
    try std.testing.expectEqual(@as(usize, 1), count(u8, pbr, "override LIT_OCCLUSION_MAP: bool = false;"));
    const camera = testCamera(math.vec3(0, 5, 10), math.vec3(0, 0, 0));
    const uploaded = shadow.toGpuShadowData(&shadow.buildShadowFrame(&.{}, camera, constants.SUN_SHADOW_DISTANCE, constants.CSM_CASCADE_SIZE));
    try std.testing.expectEqual(shadow.soft_filter_taps, uploaded.camera_forward[3]);
}

test "what a toon pixel costs: a light's shadow is looked up only where the picture can show it" {
    // The lookup is most of what a light costs, and the toon loop did it for
    // every light of the cluster at every pixel: the shadow side, where the
    // band is 0 already, and lights that stop short of it. A fifth of
    // Lamplighter's main pass (docs/RENDERING.md -> "What a lit pixel costs").
    const pbr = @embedFile("../shaders/pbr.wgsl");
    const start = std.mem.find(u8, pbr, "fn shade_lights(").?;
    const toon = pbr[start..std.mem.findPos(u8, pbr, start, "\n}\n").?];
    const reach = std.mem.find(u8, toon, "all(radiance == vec3<f32>(0.0))") orelse return error.LightOutOfReachIsLookedUp;
    const reads = std.mem.find(u8, toon, "reads = use_ramp || tells > 0.0 ||") orelse return error.ShadowSideIsLookedUp;
    const lookup = std.mem.find(u8, toon, "light_shadow_tent(").?;
    try std.testing.expect(reach < reads and reads < lookup);
    // Nor is the 128-byte style copied into every pixel's registers.
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, pbr, "style: StyleParams"));
}

test "what a lit pixel costs: what a light's own numbers say is worked out before its shadow is looked up" {
    // Whatever is read of a light after the lookup the lookup keeps, and there a pixel needs the most registers. A GPU runs the fewer
    // pixels side by side the more they need: with all of the light kept, a toon game's main pass took a tenth longer.
    const count = std.mem.count;
    const pbr = @embedFile("../shaders/pbr.wgsl");
    const start = std.mem.find(u8, pbr, "fn shade_lights(").?;
    const loop = pbr[start..std.mem.findPos(u8, pbr, start, "\n}\n").?];
    const lookup = std.mem.find(u8, loop, "light_shadow_tent(").?;
    for ([_][]const u8{ "calculate_light_pbr(", "light_direction(", "light_radiance(", "light_shadow_texel(", "toon_level(", "styles[style_index].rim.w * 0.5" }) |name| {
        errdefer std.debug.print("\n[lit shader] {s}) is asked after the shadow\n", .{name});
        try std.testing.expectEqual(@as(usize, 1), count(u8, loop[0..lookup], name));
        try std.testing.expectEqual(@as(usize, 0), count(u8, loop[lookup..], name));
    }
    // And the clouds before the sun's map.
    const tent = std.mem.find(u8, pbr, "fn light_shadow_tent(").?;
    const inside = pbr[tent..std.mem.findPos(u8, pbr, tent, "\n}\n").?];
    try std.testing.expect(std.mem.find(u8, inside, "env_cloud_shade(").? < std.mem.find(u8, inside, "sample_sun_shadow_tent(").?);
}

test "what a lit shader costs to compile: one copy of the shadow lookup, and one of the atlas in it" {
    // Every call is a copy, and Direct3D 12's FXC pays more than in proportion:
    // with a lookup each for toon and plain, a copy of the atlas for each size of
    // a light's maps and a `switch` over the cube's faces, it took more than twice
    // as long over every lit pipeline (docs/RENDERING.md -> "What a lit pixel costs").
    const count = std.mem.count;
    const pbr = @embedFile("../shaders/pbr.wgsl");
    // Its definition alone: it is there for the modules after this one.
    try std.testing.expectEqual(@as(usize, 1), count(u8, pbr, "light_shadow("));
    const start = std.mem.find(u8, pbr, "fn shade_maps(").?;
    try std.testing.expectEqual(@as(usize, 2), count(u8, pbr[start..], "light_shadow_tent(") + count(u8, pbr[start..], " shade_lights(in, LIT_TOON"));
    // One definition and one call each.
    for ([_][]const u8{ "shadow_atlas_lit(", "shadow_atlas_map(", "shadow_atlas_soft(" }) |name| {
        errdefer std.debug.print("\n[lit shader] more than one copy of {s})\n", .{name});
        try std.testing.expectEqual(@as(usize, 2), count(u8, pbr, name));
    }
    // Where a map lies is chosen, not branched to.
    const scene = @embedFile("../shaders/scene_uniforms.wgsl");
    const at = std.mem.find(u8, scene, "fn shadow_atlas_at(").?;
    const place = scene[at..std.mem.findPos(u8, scene, at, "\n}\n").?];
    try std.testing.expectEqual(@as(usize, 1), count(u8, place, "return "));
    try std.testing.expectEqual(@as(usize, 0), count(u8, scene, "switch (face)"));
}

test "the tent's taps weigh every texel as the comparisons they stand for" {
    // `tent_axis` in `shaders/pbr.wgsl`: two bilinear taps for the three
    // comparisons of radius 1, three for the five of radius 2. The same sum
    // texel by texel, so the filter is the one a picture always had.
    for ([_]usize{ 1, 2 }) |radius| {
        var step: f32 = 0;
        while (step < 1) : (step += 0.125) {
            const s = step;
            var wanted: [6]f32 = @splat(0);
            for (0..2 * radius + 1) |tap| {
                const weight: f32 = @floatFromInt(radius + 1 - @as(usize, @intCast(@abs(@as(i64, @intCast(tap)) - @as(i64, @intCast(radius))))));
                wanted[tap] += weight * (1 - s);
                wanted[tap + 1] += weight * s;
            }
            const first = 3 - 2 * s;
            const last = 1 + 2 * s;
            const taps: []const [2]f32 = if (radius == 1)
                &.{ .{ (2 - s) / first, first }, .{ 2 + s / last, last } }
            else
                &.{ .{ (2 - s) / first, first }, .{ 2 + (2 + s) / 5, 5 }, .{ 4 + s / last, last } };
            var read: [6]f32 = @splat(0);
            for (taps) |tap| {
                const texel: usize = @intFromFloat(@floor(tap[0]));
                const between = tap[0] - @floor(tap[0]);
                read[texel] += tap[1] * (1 - between);
                if (texel + 1 < read.len) read[texel + 1] += tap[1] * between;
            }
            for (wanted, read) |expected, found| try std.testing.expectApproxEqAbs(expected, found, 1e-5);
        }
    }
}

test "gridshadow keeps each receiver's clipping height while the eye climbs" {
    const lights = [_]GpuLight{.{ .dir_y = -1, .dir_w = 0, .col_w = 2, .param_z = 1 }};
    for (0..90) |i| {
        const y = 1.6 + @as(f32, @floatFromInt(i)) * 3 / 89;
        const eye = math.vec3(0, y, 5);
        const camera = testCamera(eye, math.vec3(0, 0, 0));
        const frame = shadow.buildShadowFrameWith(&lights, camera, .{ .softness = 1 }, 4096);
        const bands = frame.underProjection(eye, 4096) orelse return error.NoUnder;
        try expect(frame.underProjection(eye, 1024) == null);
        const floor = bands.matrices[0];
        try std.testing.expectEqual(@as(f32, 3.5 / 8.0), floor[3][2]);
        try std.testing.expectEqual(@as(f32, -1.0 / 8.0), floor[1][2]);
        try expect(bands.fade[0][2] == 1);
        // Every translation is a whole number of texels.
        for (bands.matrices) |matrix| inline for (0..2) |axis| {
            const texels = matrix[3][axis] * 256;
            try std.testing.expectEqual(@round(texels), texels);
        };
    }
}

test "gridshadow the subtexel position of a post follows its height when the sun turns" {
    const eye = math.vec3(20.6, 3.2, -1.6);
    const camera = testCamera(eye, math.vec3(20, 0, -6.2));
    var reference: [2]f32 = undefined;
    for ([_]f32{ 22.0, 22.04 }, 0..) |way, i| {
        const angle = math.toRadians(way);
        const lights = [_]GpuLight{.{ .dir_x = -@sin(angle) * 0.74314, .dir_y = -0.66913, .dir_z = -@cos(angle) * 0.74314, .dir_w = 0, .col_w = 2, .param_z = 1 }};
        const frame = shadow.buildShadowFrameWith(&lights, camera, .{ .softness = 1 }, 4096);
        const under = frame.underProjection(eye, 4096) orelse return error.NoUnder;
        const matrix = under.matrices[0];
        // The two directions differ by just enough to redraw a kept map. At
        // a height of 25 cm that is about 0.01 texel of actual movement.
        const post = zm.mul(math.vec4(19.8, 0.25, -4.65, 1), matrix);
        inline for (0..2) |axis| {
            const at = post[axis] * 256;
            if (i == 0) {
                reference[axis] = at;
            } else {
                const shift = at - reference[axis];
                // A whole texel shift is fine. Only the fractional part moves the coverage.
                try expect(@abs(shift - @round(shift)) < 0.025);
            }
        }
    }
}

test "gridshadow keeps the floor on the view axis through a sixteen metre approach" {
    const lights = [_]GpuLight{.{ .dir_x = -0.3, .dir_y = -0.669, .dir_z = -0.68, .dir_w = 0, .col_w = 2, .param_z = 1 }};
    const floor = math.vec3(21, 0, -5.7);
    // Zoom to keep a point 3.2 m below the eye in the middle of the
    // picture as the view gets shallower. It should still be inside
    // the page's fade at the far end of the approach.
    for (0..12) |step| {
        const distance = 5 + @as(f32, @floatFromInt(step));
        const along = @sqrt(distance * distance - 3.2 * 3.2);
        const eye = floor + math.vec3(0.228 * along, 3.2, 0.974 * along);
        const frame = shadow.buildShadowFrameWith(&lights, testCamera(eye, floor), .{ .softness = 1 }, 4096);
        const under = frame.underProjection(eye, 4096) orelse return error.NoUnder;
        const clip = zm.mul(math.vec4(floor[0], floor[1], floor[2], 1), under.matrices[0]);
        inline for (0..2) |axis| {
            try expect(@abs(clip[axis] + under.fade[0][axis]) < 0.85);
        }
    }
}
