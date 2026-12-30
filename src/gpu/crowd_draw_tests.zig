//! The CPU half of the GPU-driven crowd (docs/SCALE.md → "Drawing"): the
//! parameters one crowd's cull pass and draws read, and the cull volumes of
//! a frame. What the GPU does with them is `crowd/render_tests.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const crowd_draw = @import("crowd_draw.zig");
const forward = @import("forward_pipeline.zig");
const shadow_system = @import("shadow_system.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const cube_box = crowd_draw.Look{
    .mesh = &mesh_stub,
    .bounds = .{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } },
    .material = .{ .albedo = math.vec4(0.9, 0.4, 0.1, 1), .roughness = 0.7 },
    .material_group = null,
    .wide = 0.8,
    .tall = 1.0,
};

const mesh_stub = forward.MeshBuffer{ .vertex_buffer = null, .vertex_count = 24, .index_buffer = null, .index_count = 36 };

test "crowd draw: a unit's parameters are part 1's matrix: width, height, the lift onto its feet, and a sphere around it" {
    const cull = crowd_draw.Cull{};
    const params = crowd_draw.paramsFor(cube_box, &cull, 100, 0, 128, 128);
    try expectEqual([4]u32{ 100, 0, 128, 100 }, params.counts);
    try expectEqual(@as(f32, 0.8), params.size[0]);
    try expectEqual(@as(f32, 1.0), params.size[1]);
    // Lifted by half its height (the primitive is centred), exactly as the
    // CPU path's `tall * 0.5`.
    try expectEqual(@as(f32, 0.5), params.inverse[3]);
    try expectEqual(@as(f32, 1.25), params.inverse[0]);
    // The sphere around a 0.8 × 1 × 0.8 box whose centre is 0.5 m up.
    try expectApproxEqAbs(@sqrt(0.4 * 0.4 * 2 + 0.5 * 0.5), params.size[2], 1e-6);
    try expectEqual(@as(f32, 0.5), params.inverse[2]);
    // No card: impostor distance 0.
    try expectEqual(@as(f32, 0), params.size[3]);
    // The material rides along, receiving shadows.
    try expectEqual([4]f32{ 0.9, 0.4, 0.1, 1 }, params.albedo);
    try expectEqual(@as(f32, 0.7), params.pbr[1]);
    try expectEqual(@as(f32, 1), params.pbr[3]);
}

test "crowd draw: the model's look is on only with a vertex animation, and points at the looks after the frames" {
    const cull = crowd_draw.Cull{};
    var vat = crowd_draw.VatGpu{
        .mesh = &mesh_stub,
        .frames = null,
        .frames_bytes = 0,
        .vertex_count = 597,
        .fps = 30,
        .walk_first = 0,
        .walk_frames = 24,
        .idle_first = 24,
        .idle_frames = 60,
        .bounds = .{ .min = .{ -0.5, 0, -0.6 }, .max = .{ 0.5, 0.7, 0.6 } },
        .look_first = 84 * 597 * 2,
    };
    var look = cube_box;
    look.model_look = true;
    // No model: Material, whatever `look` says.
    try expectEqual([4]u32{ 0, 0, 0, 0 }, crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64).look);
    look.vat = &vat;
    try expectEqual([4]u32{ 1, 84 * 597 * 2, 0, 0 }, crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64).look);
    // A model in Material: off.
    look.model_look = false;
    try expectEqual([4]u32{ 0, 0, 0, 0 }, crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64).look);
}

test "crowd draw: a vertex-animated crowd's followers keep their feet on the ground — no bob, the walk is the motion" {
    const cull = crowd_draw.Cull{};
    var vat = crowd_draw.VatGpu{
        .mesh = &mesh_stub,
        .frames = null,
        .frames_bytes = 0,
        .vertex_count = 8,
        .fps = 30,
        .walk_first = 0,
        .walk_frames = 24,
        .idle_first = 24,
        .idle_frames = 60,
        .bounds = .{ .min = .{ -0.5, 0, -0.6 }, .max = .{ 0.5, 0.7, 0.6 } },
    };
    try expect(crowd_draw.paramsFor(cube_box, &cull, 100, 3, 128, 512).follow[2] > 0);
    var look = cube_box;
    look.vat = &vat;
    const params = crowd_draw.paramsFor(look, &cull, 100, 3, 128, 512);
    try expectEqual(@as(f32, 0), params.follow[2]);
    try expectEqual(@as(u32, 3), params.counts[1]);
}

const footprint = @import("../crowd/footprint.zig");

/// A vertex animation stub with all four clips baked: walk 0+24, idle 24+60,
/// attack 84+30, climb 114+24, scaled by a 0.68 m walk and culled by a pose
/// that rears to 0.76 m.
fn fourClips() crowd_draw.VatGpu {
    return .{
        .mesh = &mesh_stub,
        .frames = null,
        .frames_bytes = 0,
        .vertex_count = 541,
        .fps = 30,
        .walk_first = 0,
        .walk_frames = 24,
        .idle_first = 24,
        .idle_frames = 60,
        .attack_first = 84,
        .attack_frames = 30,
        .climb_first = 114,
        .climb_frames = 24,
        .bounds = .{ .min = .{ -0.47, 0, -0.63 }, .max = .{ 0.47, 0.68, 0.57 } },
        .reach = .{ .min = .{ -0.47, 0, -0.67 }, .max = .{ 0.47, 0.76, 0.62 } },
    };
}

test "crowd draw: the attack's footprint test on the GPU is the simulation's — a turned box and a disc, point for point" {
    const turned = footprint.Footprint{
        .centre_x = 4,
        .centre_y = 1,
        .centre_z = -2,
        .half_x = 3,
        .half_y = 1,
        .half_z = 1.5,
        .round = false,
        .inverse = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), -0.6),
        .reach = 3.4,
    };
    const disc = footprint.Footprint.disc(math.vec3(-5, 0, 6), 2);
    const attackables = [_]crowd_draw.Attackable{ .{ .entity = 1, .shape = turned }, .{ .entity = 2, .shape = disc } };
    var params = crowd_draw.Params{};
    try expectEqual(@as(u32, 2), crowd_draw.encodeAttackables(&params, &attackables, .{ 0, 10, 0 }));
    // The nearer one first: the camera over the origin is 1.4 m from the
    // box's edge and 5.8 from the disc's.
    var checked: usize = 0;
    var x: f32 = -12;
    while (x <= 12) : (x += 0.37) {
        var z: f32 = -12;
        while (z <= 12) : (z += 0.41) {
            try expectApproxEqAbs(turned.distanceTo(x, z), crowd_draw.encodedDistance(&params, 0, x, z), 1e-4);
            try expectApproxEqAbs(disc.distanceTo(x, z), crowd_draw.encodedDistance(&params, 1, x, z), 1e-4);
            checked += 1;
        }
    }
    try expect(checked > 3000);
}

test "crowd draw: a crowd shows its attack around the 32 attackables nearest the camera" {
    var attackables: [40]crowd_draw.Attackable = undefined;
    // Forty turrets in a row along +X, a metre apart, listed farthest first.
    for (&attackables, 0..) |*slot, index| {
        slot.* = .{ .entity = @intCast(index), .shape = footprint.Footprint.disc(math.vec3(@floatFromInt(40 - index), 0, 0), 0.25) };
    }
    var params = crowd_draw.Params{};
    try expectEqual(crowd_draw.max_attackables, crowd_draw.encodeAttackables(&params, &attackables, .{ 0, 5, 0 }));
    // The nearest (x = 1) first, the 32nd at x = 32; the eight past it left out.
    try expectEqual(@as(f32, 1), params.attackables[0][0]);
    try expectEqual(@as(f32, 32), params.attackables[(crowd_draw.max_attackables - 1) * 2][0]);
    // A disc says so with a half z below 0.
    try expect(params.attackables[0][3] < 0);
}

test "crowd draw: the attack, the climb and the mid-distance mesh ride in the parameters, and the unit is culled by every pose it may show" {
    const cull = crowd_draw.Cull{};
    var vat = fourClips();
    var mid = fourClips();
    mid.vertex_count = 168;
    mid.look_first = 4000;
    const base = [_]crowd_draw.Attackable{.{ .entity = 9, .shape = footprint.Footprint.disc(math.vec3(3, 0, 0), 1) }};
    var look = cube_box;
    look.vat = &vat;
    look.tall = 0.7;
    // A model alone: no attack, no climb, no mid level.
    const plain = crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64);
    try expectEqual([4]u32{ 84, 30, 114, 24 }, plain.clips);
    try expectEqual([4]u32{ 0, 0, 0, 0 }, plain.act);
    try expectEqual([4]f32{ 0, 0, 0, 0 }, plain.act_more);
    // Scaled by the walk and the idle (0.7 / 0.68), not the reared attack.
    try expectApproxEqAbs(@as(f32, 0.7 / 0.68), plain.size[0], 1e-5);
    look.attackables = &base;
    look.attack_range = 0.8;
    look.climb_threshold = 0.175;
    look.lod = &mid;
    look.lod_distance = 20;
    const full = crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64);
    try expectEqual([4]u32{ 1, 168, 4000, 1 }, full.act);
    // A mid-level unit casts its mesh's shadow to twice its distance.
    try expectEqual([4]f32{ 0.8, 0.175, 20, 40 }, full.act_more);
    try expectEqual([4]f32{ 3, 0, 1, -1 }, full.attackables[0]);
    // The same scale, but a sphere around the attack's 0.76 m too.
    try expectEqual(plain.size[0], full.size[0]);
    var walk_only = vat;
    walk_only.reach = null;
    var narrow_look = look;
    narrow_look.vat = &walk_only;
    const narrow = crowd_draw.paramsFor(narrow_look, &cull, 10, 0, 16, 64);
    try expect(full.size[2] > narrow.size[2]);
    try expect(full.inverse[2] > narrow.inverse[2]);
    // The card keeps the walk's box: the reared pose widens only the cull.
    try expectEqual(narrow.atlas, full.atlas);
    try expectEqual(narrow.box, full.box);
    // A clip not baked shows nothing, whatever the crowd asks.
    var no_attack = vat;
    no_attack.attack_frames = 0;
    no_attack.climb_frames = 0;
    look.vat = &no_attack;
    const bare = crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64);
    try expectEqual(@as(u32, 0), bare.act[0]);
    try expectEqual(@as(f32, 0), bare.act_more[0]);
    try expectEqual(@as(f32, 0), bare.act_more[1]);
    // A mid level with no distance is off.
    look.vat = &vat;
    look.lod_distance = 0;
    try expectEqual(@as(u32, 0), crowd_draw.paramsFor(look, &cull, 10, 0, 16, 64).act[3]);
}

test "crowd draw: a mid-distance mesh draws from the model's frame numbers or not at all" {
    const vat = fourClips();
    var mid = fourClips();
    mid.vertex_count = 168;
    try expect(vat.sameFrames(&mid));
    mid.climb_frames = 23;
    try expect(!vat.sameFrames(&mid));
    mid = fourClips();
    mid.fps = 24;
    try expect(!vat.sameFrames(&mid));
}

test "crowd draw: a unit's walk offset is its own, from its stable id, spread over the cycle" {
    // Every tenth of the cycle holds about a tenth of a thousand units.
    var tenths: [10]u32 = @splat(0);
    for (0..1000) |id| {
        const offset = crowd_draw.leaderPhaseOffset(@intCast(id), 25);
        try expect(offset >= 0 and offset < 1);
        tenths[@min(@as(usize, @intFromFloat(offset * 10)), 9)] += 1;
    }
    for (tenths) |count| try expect(count > 60 and count < 140);
    // The same unit, the same offset; another seed, another spread.
    try expectEqual(crowd_draw.leaderPhaseOffset(7, 25), crowd_draw.leaderPhaseOffset(7, 25));
    try expect(crowd_draw.leaderPhaseOffset(7, 25) != crowd_draw.leaderPhaseOffset(7, 26));
    // The shader's hash, word for word: lowbias32 of 1.
    try expectEqual(@as(u32, 0x688990C0), crowd_draw.crowdHash(1));
}

test "crowd draw: followers multiply the instances and widen the sphere by their bob" {
    const cull = crowd_draw.Cull{};
    const alone = crowd_draw.paramsFor(cube_box, &cull, 100, 0, 128, 512);
    const followed = crowd_draw.paramsFor(cube_box, &cull, 100, 3, 128, 512);
    try expectEqual(@as(u32, 400), followed.counts[3]);
    try expectEqual(@as(u32, 3), followed.counts[1]);
    try expect(followed.follow[2] > 0);
    try expectApproxEqAbs(alone.size[2] + followed.follow[2], followed.size[2], 1e-6);
    try expectEqual(@as(f32, 0), alone.follow[2]);
}

test "crowd draw: the frame's cull volumes: unit-length camera planes, the sun's cascades, and the reach of a casting point light" {
    const view = zm.lookAtRh(math.vec4(0, 10, 10, 1), math.vec4(0, 0, 0, 1), math.vec4(0, 1, 0, 0));
    const projection = zm.perspectiveFovRh(1.0, 16.0 / 9.0, 0.1, 100);
    const view_proj = zm.mul(view, projection);
    var frame = std.mem.zeroes(shadow_system.ShadowFrameData);
    frame.has_directional = true;
    frame.cascade_count = 2;
    frame.cascades[0] = .{ .view_proj = zm.orthographicRh(20, 20, -50, 50), .texel_world = 0.01, .depth_range = 100 };
    frame.cascades[1] = .{ .view_proj = zm.orthographicRh(80, 80, -50, 50), .texel_world = 0.02, .depth_range = 100 };
    frame.local_shadow_count = 1;
    frame.local_shadows[0].light_index = 0;
    frame.local_shadows[0].range = 7;
    const lights = [_]@import("../scene/light/light.zig").GpuLight{.{ .pos_x = 3, .pos_y = 2, .pos_z = 1 }};
    const cull = crowd_draw.cullFor(view_proj, math.vec3(0, 10, 10), &frame, &lights, 4.5, true);
    for (cull.planes) |plane| try expectApproxEqAbs(@as(f32, 1), @sqrt(plane[0] * plane[0] + plane[1] * plane[1] + plane[2] * plane[2]), 1e-5);
    try expectEqual(@as(u32, 2), cull.cascade_count);
    try expectEqual(@as(u32, 1), cull.sphere_count);
    try expectEqual([4]f32{ 3, 2, 1, 7 }, cull.spheres[0]);
    try expectEqual(@as(f32, 4.5), cull.time);
    // The origin is in view: in front of every camera plane.
    for (cull.planes) |plane| try expect(plane[3] > -1e-4);
}

test "crowd draw: each sun cascade's receivers are the view depths the shader samples it at, widened by its lookup" {
    var frame = std.mem.zeroes(shadow_system.ShadowFrameData);
    frame.has_directional = true;
    frame.cascade_count = 3;
    frame.cascade_splits = .{ 10, 25, 60, 60 };
    frame.cascade_blend = 0.1;
    for (&frame.cascades, 0..) |*cascade, index| cascade.* = .{ .view_proj = zm.identity(), .texel_world = 0.01 * @as(f32, @floatFromInt(index + 1)), .depth_range = 100 };
    const slabs = crowd_draw.cascadeSlabs(&frame);
    // The first cascade from the camera to its split.
    try expectEqual(-crowd_draw.unbounded, slabs[0][0]);
    try expectApproxEqAbs(@as(f32, 10), slabs[0][1], 0.06);
    try expect(slabs[0][1] > 10);
    // The second from where the first fades into it (`pbr.wgsl`: a tenth of
    // 0..10, so 9) to its own split.
    try expectApproxEqAbs(@as(f32, 9), slabs[1][0], 0.06);
    try expect(slabs[1][0] < 9);
    try expectApproxEqAbs(@as(f32, 25), slabs[1][1], 0.06);
    // The third from 25 - 0.1 × (25 - 10) = 23.5 to the shadow's reach.
    try expectApproxEqAbs(@as(f32, 23.5), slabs[2][0], 0.06);
    try expectApproxEqAbs(@as(f32, 60), slabs[2][1], 0.07);
    // A tent lookup reads five of the cascade's own texels around it.
    try expectApproxEqAbs(@as(f32, 0.05 + 0.01), slabs[0][2], 1e-5);
    try expectApproxEqAbs(@as(f32, 0.15 + 0.01), slabs[2][2], 1e-5);
    // Contact-hardening shadows search much further.
    frame.sun_penumbra = 0.01;
    try expectApproxEqAbs(@as(f32, 0.95 + 0.01), crowd_draw.cascadeSlabs(&frame)[0][2], 1e-5);

    // One cascade is read at every depth.
    frame.cascade_count = 1;
    const single = crowd_draw.cascadeSlabs(&frame);
    try expectEqual(-crowd_draw.unbounded, single[0][0]);
    try expectEqual(crowd_draw.unbounded, single[0][1]);
}

test "crowd draw: the frame's cull carries the sun's direction, the camera's axis and the slabs into the crowd's parameters" {
    const view = zm.lookAtRh(math.vec4(0, 10, 10, 1), math.vec4(0, 0, 0, 1), math.vec4(0, 1, 0, 0));
    const projection = zm.perspectiveFovRh(1.0, 16.0 / 9.0, 0.1, 100);
    var frame = std.mem.zeroes(shadow_system.ShadowFrameData);
    frame.has_directional = true;
    frame.cascade_count = 2;
    frame.cascade_splits = .{ 20, 50, 50, 50 };
    frame.camera_forward = math.normalize3(math.vec3(0, -1, -1));
    // A sun straight down: its orthographic depth grows along -Y.
    const sun = shadow_system.buildSunShadow(math.vec3(0, -1, 0), .{ .center = math.vec3(0, 0, 0), .radius = 30 }, 1024);
    frame.cascades[0] = sun;
    frame.cascades[1] = sun;
    var cull = crowd_draw.cullFor(zm.mul(view, projection), math.vec3(0, 10, 10), &frame, &.{}, 0, true);
    try expectApproxEqAbs(@as(f32, -1), cull.light[1], 1e-5);
    try expectApproxEqAbs(@as(f32, 0), cull.light[0], 1e-5);
    cull.floor = -2;
    const params = crowd_draw.paramsFor(cube_box, &cull, 10, 0, 16, 64);
    try expectEqual(@as(f32, 1), params.slices[3]);
    try expectApproxEqAbs(frame.camera_forward[2], params.slices[2], 1e-6);
    // Its cards face the camera, and without perspective all of them the same way.
    try expectEqual([4]f32{ 0, 10, 10, 1 }, params.eye);
    const flat = crowd_draw.cullFor(zm.mul(view, zm.orthographicRh(20, 20, 0.1, 100)), math.vec3(0, 10, 10), &frame, &.{}, 0, true);
    for (crowd_draw.paramsFor(cube_box, &flat, 10, 0, 16, 64).eye, [4]f32{ 0, @sqrt(0.5), @sqrt(0.5), 0 }) |lane, wanted| try expectApproxEqAbs(wanted, lane, 1e-6);
    try expectEqual(@as(f32, -2), params.sun[3]);
    try expectApproxEqAbs(@as(f32, 50), params.cascade_slabs[1][1], 0.06);
    // Switched off, the shader keeps every caster in each cascade's volume.
    cull.slices = false;
    try expectEqual(@as(f32, 0), crowd_draw.paramsFor(cube_box, &cull, 10, 0, 16, 64).slices[3]);
    // No sun: nothing to slice.
    const dark = crowd_draw.cullFor(zm.mul(view, projection), math.vec3(0, 10, 10), &std.mem.zeroes(shadow_system.ShadowFrameData), &.{}, 0, true);
    try expectEqual(@as(f32, 0), crowd_draw.paramsFor(cube_box, &dark, 10, 0, 16, 64).slices[3]);
}
