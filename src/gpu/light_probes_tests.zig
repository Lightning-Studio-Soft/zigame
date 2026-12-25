//! The light probes (`gpu/light_probes.zig`) against the path tracer: the same
//! surfaces, once with the light the probes have for them and once with the
//! light that really gets there.
const std = @import("std");
const zm = @import("zmath");
const wgpu = @import("wgpu");

const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const support = @import("trace_test_support.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_pass = @import("trace_pass.zig");
const trace_scene = @import("trace_scene.zig");
const light_probes = @import("light_probes.zig");
const gpu_types = @import("gpu_types.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const light_mod = @import("../scene/light/light.zig");

const testing = std.testing;
const allocator = testing.allocator;
const Stage = support.Stage;
const LightProbes = light_probes.LightProbes;
const matte = support.matte;
const lab = support.lab;
const say = lab.say;
const save = lab.show;

/// Every pixel's surface with the light its probes have for it.
const looking_source = light_probes.shader ++
    \\
    \\struct Looking { to_world: mat4x4<f32>, eye: vec3<f32>, side: u32 };
    \\@group(0) @binding(20) var<uniform> looking: Looking;
    \\@group(0) @binding(21) var<storage, read_write> looked: array<vec4<f32>>;
    \\@compute @workgroup_size(8, 8)
    \\fn cs_look(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    if (any(id.xy >= vec2<u32>(looking.side))) { return; }
    \\    let across = (vec2<f32>(id.xy) + 0.5) / f32(looking.side) * 2.0 - 1.0;
    \\    let near = looking.to_world * vec4<f32>(across.x, -across.y, 0.0, 1.0);
    \\    let far = looking.to_world * vec4<f32>(across.x, -across.y, 1.0, 1.0);
    \\    let start = looking.eye + near.xyz / near.w;
    \\    let along = normalize(far.xyz / far.w - near.xyz / near.w);
    \\    let hit = trace_seen(start, along, 1000.0);
    \\    var light = vec3<f32>(0.0);
    \\    if (hit.instance != TRACE_NOTHING) {
    \\        let surface = trace_surface(hit, start, along);
    \\        light = surface.base * probe_around(surface, start - surface.position);
    \\    }
    \\    looked[id.y * looking.side + id.x] = vec4<f32>(light, 1.0);
    \\}
;

/// The bounced light of a `side` x `side` picture, as the probes have it.
fn probeLook(stage: *Stage, probes: *LightProbes, eye: [3]f32, target: [3]f32, narrow: f32, side: u32) ![][4]f32 {
    const device = try headless.sharedDevice();
    const layout = trace_pass.bindGroupLayout(device.device, "probe_look", &.{
        compute.uniformBufferEntry(0),
        compute.uniformBufferEntry(8),
        trace_pass.textureEntry(11, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
        trace_pass.samplerEntry(12),
        compute.uniformBufferEntry(20),
        compute.storageBufferEntry(21, false),
    });
    defer pipeline_share.releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "probe_look", looking_source, "cs_look", &.{ layout, stage.scene.layout }, &.{});
    defer pipeline_share.releaseComputePipeline(pipeline);
    const Looking = extern struct { to_world: [16]f32, eye: [3]f32, side: u32 };
    const looking = Looking{ .to_world = @bitCast(Stage.toWorld(eye, target, narrow)), .eye = eye, .side = side };
    const looking_buffer = compute.createUniformBuffer(device.device, "probe_look", std.mem.asBytes(&looking));
    defer trace_pass.dropBuffer(looking_buffer);
    const looked = compute.createStorageBuffer(device.device, "probe_look", @as(u64, side) * side * 16);
    defer trace_pass.dropBuffer(looked);
    const group = trace_pass.bindGroup(device.device, "probe_look", layout, &.{
        trace_pass.bufferEntry(0, stage.camera, 0, @sizeOf(gpu_types.SceneUniforms)),
        trace_pass.bufferEntry(8, stage.environment, 0, @sizeOf(env_uniforms.EnvUniforms)),
        trace_pass.viewEntry(11, probes.view),
        trace_pass.samplerBinding(12, stage.sampler),
        trace_pass.bufferEntry(20, looking_buffer, 0, @sizeOf(Looking)),
        trace_pass.bufferEntry(21, looked, 0, @as(u64, side) * side * 16),
    });
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("probe_look") });
    const pass = trace_pass.begin(encoder, "probe_look");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, try stage.scene.bindGroup(), 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (side + 7) / 8, (side + 7) / 8, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "probe_look");
    return support.readBuffer(allocator, [4]f32, device, looked, @as(usize, side) * side);
}

/// The bounced light that really gets there: with every bounce, less what comes straight.
fn tracedLook(stage: *Stage, eye: [3]f32, target: [3]f32, narrow: f32, side: u32, samples: u32) ![][4]f32 {
    const whole = try stage.sumsOf(eye, target, narrow, side, .{ .samples = samples, .bounces = 24, .matte = true, .jitter = false });
    errdefer allocator.free(whole);
    const straight = try stage.sumsOf(eye, target, narrow, side, .{ .samples = 64, .bounces = 0, .matte = true, .jitter = false });
    defer allocator.free(straight);
    for (whole, straight) |*pixel, less| {
        for (pixel[0..3], less[0..3]) |*lane, value| lane.* = lane.* / @as(f32, @floatFromInt(samples)) - value / 64;
    }
    return whole;
}

const Difference = struct {
    /// The mean of what is right.
    light: f64,
    /// How far off a pixel is on average, and all of them together, over that mean.
    off: f64,
    bias: f64,
};

fn compare(probed: []const [4]f32, traced: []const [4]f32) Difference {
    var light: f64 = 0;
    var off: f64 = 0;
    var bias: f64 = 0;
    for (probed, traced) |ours, theirs| for (ours[0..3], theirs[0..3]) |value, right| {
        light += right;
        off += @abs(value - right);
        bias += value - right;
    };
    const lanes: f64 = @floatFromInt(probed.len * 3);
    return .{ .light = light / lanes, .off = off / light, .bias = bias / light };
}

fn sunFrom(toward: [3]f32, light: [3]f32) light_mod.GpuLight {
    var sun = std.mem.zeroes(light_mod.GpuLight);
    const long = @sqrt(toward[0] * toward[0] + toward[1] * toward[1] + toward[2] * toward[2]);
    sun.dir_x = -toward[0] / long;
    sun.dir_y = -toward[1] / long;
    sun.dir_z = -toward[2] / long;
    sun.col_r = light[0];
    sun.col_g = light[1];
    sun.col_b = light[2];
    sun.col_w = 1;
    sun.param_z = 1;
    return sun;
}

/// A room 6 x 3 x 5 metres with walls 20 cm thick, white but for a red wall at
/// x = 0, lit through a window in the wall at z = 5.
fn furnishRoom(stage: *Stage) !void {
    const white = matte(.{ 0.8, 0.8, 0.8 });
    try stage.stand(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, matte(.{ 0.5, 0.4, 0.3 }));
    try stage.stand(.{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, white);
    try stage.stand(.{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, matte(.{ 0.75, 0.08, 0.06 }));
    try stage.stand(.{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, white);
    try stage.stand(.{ 0, 0, -0.2 }, .{ 6, 3, 0 }, white);
    // The window is 2 metres wide and 1.4 high.
    try stage.stand(.{ 0, 0, 5 }, .{ 2, 3, 5.2 }, white);
    try stage.stand(.{ 4, 0, 5 }, .{ 6, 3, 5.2 }, white);
    try stage.stand(.{ 2, 0, 5 }, .{ 4, 0.9, 5.2 }, white);
    try stage.stand(.{ 2, 2.3, 5 }, .{ 4, 3, 5.2 }, white);
    // The street outside, and a table.
    try stage.stand(.{ -40, -0.4, -40 }, .{ 40, -0.2, 40 }, matte(.{ 0.4, 0.4, 0.4 }));
    try stage.stand(.{ 3.6, 0, 1 }, .{ 4.8, 0.8, 2.2 }, matte(.{ 0.3, 0.5, 0.7 }));
}

const View = struct { name: []const u8, eye: [3]f32, target: [3]f32, narrow: f32 = 1.4 };

/// Settle the probes and hold `view` against the path tracer: on average no
/// pixel may be off by more than `most` of the light there.
fn measure(stage: *Stage, view: View, bright: f32, most: f64) !void {
    const device = try headless.sharedDevice();
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, fine, true);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(stage, &probes, view.eye);
    const side: u32 = 96;
    const probed = try probeLook(stage, &probes, view.eye, view.target, view.narrow, side);
    defer allocator.free(probed);
    const traced = try keptLook(stage, view, side, 768);
    defer allocator.free(traced);
    const difference = compare(probed, traced);
    say("probe {s}: light {d:.4} off {d:.4} bias {d:.4}\n", .{ view.name, difference.light, difference.off, difference.bias });
    try save(view.name, side, &.{ probed, traced }, bright);
    try testing.expect(difference.off < most);
}

/// Put the probes around `eye` and have them learn until they rest.
fn learnAll(stage: *Stage, probes: *LightProbes, eye: [3]f32) !void {
    probes.follow(eye);
    probes.describe(&stage.uniforms);
    try stage.upload();
    if (probes.still) return probes.settle(stage.inputs());
    for (0..1000) |_| {
        try probes.update(stage.inputs());
        if (probes.atRest()) return;
    }
    return error.TestUnexpectedResult;
}

/// `tracedLook`, or what the lab kept of it.
fn keptLook(stage: *Stage, view: View, side: u32, samples: u32) ![][4]f32 {
    const name = try std.fmt.allocPrint(allocator, "kept {s} {d} {d}.bin", .{ view.name, side, samples });
    defer allocator.free(name);
    if (try lab.recall(name, side * side)) |picture| return picture;
    const traced = try tracedLook(stage, view.eye, view.target, view.narrow, side, samples);
    errdefer allocator.free(traced);
    try lab.keep(name, traced);
    return traced;
}

const in_room = View{ .name = "room", .eye = .{ 5.4, 1.7, 4.4 }, .target = .{ 0.8, 1.1, 0.6 } };

test "light_probes: a room lit through its window" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var stage = try Stage.init();
    defer stage.deinit();
    try furnishRoom(&stage);
    var view = in_room;
    view.name = "room sky";
    try stage.lightUp(1);
    try measure(&stage, view, 2, 0.15);
    view.name = "room sun";
    try stage.lightUp(0);
    try stage.scene.setLights(&.{sunFrom(.{ 0.3, 0.7, 0.8 }, .{ 6, 5.6, 5 })});
    try measure(&stage, view, 2, 0.1);
    try measure(&stage, .{ .name = "room window", .eye = .{ 0.6, 1.7, 0.6 }, .target = .{ 4, 1.3, 5 } }, 2, 0.11);
    try stage.lightUp(1);
    view.name = "room both";
    try measure(&stage, view, 2, 0.12);
}

test "light_probes: a closed room under a glowing panel" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var stage = try Stage.init();
    defer stage.deinit();
    const white = matte(.{ 0.8, 0.8, 0.8 });
    try stage.stand(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, matte(.{ 0.5, 0.4, 0.3 }));
    try stage.stand(.{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, white);
    try stage.stand(.{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, matte(.{ 0.75, 0.08, 0.06 }));
    try stage.stand(.{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, white);
    try stage.stand(.{ 0, 0, -0.2 }, .{ 6, 3, 0 }, white);
    try stage.stand(.{ 0, 0, 5 }, .{ 6, 3, 5.2 }, white);
    var panel = matte(.{ 0, 0, 0 });
    panel.glow = .{ 1, 1, 1 };
    try stage.stand(.{ 2, 2.9, 1.5 }, .{ 4, 2.95, 3.5 }, panel);
    var view = in_room;
    view.name = "room panel";
    try measure(&stage, view, 1, 0.2);
}

test "light_probes: a lamp lights a room by way of its walls, whatever stands right around it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const black = matte(.{ 0, 0, 0 });
    var glass = black;
    glass.glow = .{ 2000, 2000, 2000 };
    glass.casts = false;
    // What stands around the lamp: how far to each side, and how far beside the lamp.
    const Around = struct { half: f32 = 0, aside: f32 = 0, surface: trace_scene.Surface = .{}, size: f32 = 0 };
    const tried = [_]Around{
        .{},
        .{ .half = 0.06, .surface = black },
        .{ .half = 0.06, .surface = black, .size = 0.05 },
        .{ .half = 0.15, .surface = glass },
        .{ .half = 0.15, .surface = glass, .aside = 1 },
        .{ .half = 0.2, .surface = black },
    };
    const device = try headless.sharedDevice();
    var light: [tried.len]f64 = undefined;
    for (&light, tried) |*mean, around| {
        var stage = try Stage.init();
        defer stage.deinit();
        const white = matte(.{ 0.8, 0.8, 0.8 });
        try stage.stand(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, matte(.{ 0.5, 0.4, 0.3 }));
        try stage.stand(.{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, white);
        try stage.stand(.{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, white);
        try stage.stand(.{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, white);
        try stage.stand(.{ 0, 0, -0.2 }, .{ 6, 3, 0 }, white);
        try stage.stand(.{ 0, 0, 5 }, .{ 6, 3, 5.2 }, white);
        const at = [3]f32{ 3 + around.aside, 1.9, 2.5 };
        const half = around.half;
        if (half > 0) try stage.stand(.{ at[0] - half, at[1] - half, at[2] - half }, .{ at[0] + half, at[1] + half, at[2] + half }, around.surface);
        try stage.scene.setLights(&.{.{ .dir_w = 1, .col_w = 10, .pos_x = 3, .pos_y = 1.9, .pos_z = 2.5, .pos_w = 12, .param_z = 1, .param_w = around.size }});
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.medium.shape(), true);
        defer probes.deinit();
        probes.matte = true;
        try learnAll(&stage, &probes, in_room.eye);
        const looked = try probeLook(&stage, &probes, in_room.eye, in_room.target, in_room.narrow, 64);
        defer allocator.free(looked);
        mean.* = 0;
        for (looked) |pixel| mean.* += (pixel[0] + pixel[1] + pixel[2]) / 3;
        mean.* /= 64 * 64;
        say("a lamp and what is {d:.2} around it, {d:.0} beside, half a size {d:.2}: light {d:.4}\n", .{ half, around.aside, around.size, mean.* });
    }
    try testing.expect(light[0] > 0.05);
    for (light[1..4]) |around| try testing.expectApproxEqRel(light[0], around, 0.05);
    try testing.expect(light[4] > 2 * light[0]);
    try testing.expect(light[5] < 0.02 * light[0]);
}

test "light_probes: a closed box that glows" {
    var stage = try Stage.init();
    defer stage.deinit();
    var glowing = matte(.{ 0.6, 0.6, 0.6 });
    glowing.glow = .{ 0.5, 0.5, 0.5 };
    glowing.two_sided = true;
    try stage.stand(.{ -3, -1.5, -3 }, .{ 3, 1.5, 3 }, glowing);
    try measure(&stage, .{ .name = "box", .eye = .{ 1, 0, 1 }, .target = .{ -2, -0.4, -1 } }, 0.5, 0.08);
}

test "light_probes: the levels lie where a camera far from everything looks" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -200, -1, -200 }, .{ 200, 0, 200 }, matte(.{ 0.5, 0.5, 0.5 }));
    try stage.scene.commit();
    const device = try headless.sharedDevice();
    var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), false);
    defer probes.deinit();
    // The ground in the middle of the picture, and on along with the camera.
    const slant = [3]f32{ 0.6, -0.8, 0 };
    probes.place(&stage.scene, .{ 0, 60, 0 }, slant);
    const middle = probes.middle;
    try testing.expectApproxEqAbs(45, middle[0], 4);
    try testing.expectApproxEqAbs(0, middle[1], 4);
    probes.place(&stage.scene, .{ 2, 60, 0.5 }, slant);
    try testing.expectApproxEqAbs(middle[0] + 2, probes.middle[0], 0.01);
    try testing.expectApproxEqAbs(middle[1], probes.middle[1], 0.01);
    // Over a hollow it sinks bit by bit: what is known moves out of it that way.
    probes.place(&stage.scene, .{ 2, 64, 0.5 }, slant);
    const sinking = middle[1] + 4 - probes.middle[1];
    try testing.expect(sinking >= 0 and sinking < 1);
    // Around the camera where something is near it, and where nothing is to be seen.
    for ([_][2][3]f32{ .{ .{ 5, 1.7, 5 }, slant }, .{ .{ 5, 60, 5 }, .{ 0, 1, 0 } } }) |view| {
        probes.place(&stage.scene, view[0], view[1]);
        try testing.expectEqual(view[0], probes.middle);
    }
}

test "light_probes: open ground is lit evenly at any height" {
    var stage = try Stage.init();
    defer stage.deinit();
    const device = try headless.sharedDevice();
    try stage.lightUp(1);
    // The lowest probes over it are ever closer: 0.3, 0.19 and 0.08 steps away.
    for ([_]f32{ 0.1, 0.21, 0.32 }) |height| {
        try stage.stand(.{ -60, height - 0.11, -60 }, .{ 60, height, 60 }, matte(.{ 0.8, 0.8, 0.8 }));
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), true);
        defer probes.deinit();
        probes.matte = true;
        // Every ray up here brings the same light: a few of them do.
        probes.rounds = 8;
        try learnAll(&stage, &probes, .{ 0, 2, 0 });
        const looked = try probeLook(&stage, &probes, .{ 0, 3, 1.5 }, .{ 0, 0, 0 }, 1.4, 64);
        defer allocator.free(looked);
        var least = looked[0][0];
        var most = looked[0][0];
        for (looked) |light| {
            least = @min(least, light[0]);
            most = @max(most, light[0]);
        }
        say("ground at {d:.2}: light {d:.4} to {d:.4}\n", .{ height, least, most });
        try testing.expect(most < 1.06 * least);
    }
}

/// A probe of the finest level: its point of the grid, how far off that it stands, in
/// steps, whether that is inside something, and how much it says beside others.
const Standing = struct { point: [3]f32, offset: [3]f32, inside: bool, says: f32 };

/// Where every probe of the finest level stands that knows anything. Freed by the caller.
fn standings(stage: *const Stage, probes: *const LightProbes) ![]Standing {
    const size = probes.shape.size;
    const kept = try support.readBuffer(allocator, [44]f32, try headless.sharedDevice(), probes.places, size[0] * size[1] * size[2]);
    defer allocator.free(kept);
    const low = stage.uniforms.probe_levels[0];
    var known: std.ArrayList(Standing) = .empty;
    errdefer known.deinit(allocator);
    for (kept, 0..) |place, index| {
        if (place[3] == 0) continue;
        const slots = [3]usize{ index % size[0], index / size[0] % size[1], index / size[0] / size[1] };
        var point: [3]f32 = undefined;
        for (&point, slots, size, low[0..3], stage.uniforms.probe_origin[0..3], light_probes.shift) |*at, slot, side, first, origin, shift| {
            const number = first + @mod(@as(f32, @floatFromInt(slot)) - first, @as(f32, @floatFromInt(side)));
            at.* = (number + shift) * low[3] + origin;
        }
        try known.append(allocator, .{ .point = point, .offset = place[0..3].*, .inside = place[3] < 0, .says = place[35] });
    }
    return known.toOwnedSlice(allocator);
}

test "light_probes: one in a floor comes out on top, and one in a wall where it is nearest" {
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // Probes stand a metre apart, a layer of them at 0.4. The second floor is a slab
    // in the air: its lower side is nearer to them than its top.
    const Case = struct { low: [3]f32, high: [3]f32, axis: usize, least: f32, most: f32 };
    for ([_]Case{
        .{ .low = .{ -60, -3, -60 }, .high = .{ 60, 0.7, 60 }, .axis = 1, .least = 0.4, .most = 0.6 },
        .{ .low = .{ -60, -0.1, -60 }, .high = .{ 60, 0.95, 60 }, .axis = 1, .least = 0.65, .most = 0.85 },
        .{ .low = .{ 0, -60, -60 }, .high = .{ 1.2, 60, 60 }, .axis = 0, .least = -0.68, .most = -0.48 },
    }) |case| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        try stage.stand(case.low, case.high, grey);
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), true);
        defer probes.deinit();
        probes.matte = true;
        probes.rounds = 8;
        try learnAll(&stage, &probes, .{ 0, 2, 0 });
        const all = try standings(&stage, &probes);
        defer allocator.free(all);
        var within: usize = 0;
        for (all) |probe| {
            const at = probe.point[case.axis];
            if (@abs(at - @as(f32, if (case.axis == 1) 0.4 else 0.38)) > 0.01) continue;
            within += 1;
            errdefer std.debug.print("a probe at {any} stands {any} off, inside: {}\n", .{ probe.point, probe.offset, probe.inside });
            try testing.expect(!probe.inside);
            try testing.expect(probe.offset[case.axis] > case.least and probe.offset[case.axis] < case.most);
        }
        try testing.expect(within > 100);
    }
}

test "light_probes: one in a gap says the less the narrower it is" {
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // Between two slabs, a layer of them in the middle: at 0.4, a metre apart.
    for ([_][2]f32{ .{ 0.02, 0.02 }, .{ 0.1, 0.0625 }, .{ 0.24, 0.36 }, .{ 0.8, 1 } }) |case| {
        const gap, const expected = case;
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        try stage.stand(.{ -60, -3, -60 }, .{ 60, 0.4 - gap / 2, 60 }, grey);
        try stage.stand(.{ -60, 0.4 + gap / 2, -60 }, .{ 60, 3, 60 }, grey);
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), true);
        defer probes.deinit();
        probes.matte = true;
        probes.rounds = 8;
        try learnAll(&stage, &probes, .{ 0, 0.4, 0 });
        const all = try standings(&stage, &probes);
        defer allocator.free(all);
        var within: usize = 0;
        for (all) |probe| {
            if (@abs(probe.point[1] - 0.4) > 0.01) continue;
            within += 1;
            errdefer std.debug.print("a gap of {d}: a probe at {any} says {d}, inside: {}\n", .{ gap, probe.point, probe.says, probe.inside });
            try testing.expect(!probe.inside);
            // The nearest of a round's rays is a little aslant: the gap is up to a tenth wider to it.
            try testing.expectApproxEqRel(expected, probe.says, 0.25);
        }
        try testing.expect(within > 100);
    }
}

test "light_probes: one that was pushed off what is gone stands in its own place again, and one that something came to goes out of it" {
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.4, -60 }, .{ 60, -0.2, 60 }, grey);
    // A step so high that the probes at 0.4 are in it, and one that goes past their ends.
    const box = trace_bvh.Box{ .min = .{ -60, -0.2, -3.1 }, .max = .{ 60, 0.7, 3.1 } };
    const matrix = zm.mul(zm.scaling(120, 0.9, 6.2), zm.translation(0, 0.25, 0));
    var step: ?trace_scene.InstanceId = try stage.scene.place(stage.box, matrix, grey);
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 2, .spacing = 1, .groups = 256 }, false);
    defer probes.deinit();
    probes.matte = true;
    const eye = [3]f32{ 0, 1.5, 0 };
    // There, gone, there again and gone in the end: as often as somebody digs and fills.
    for ([_]bool{ true, false, true, false }) |there| {
        if (there and step == null) step = try stage.scene.place(stage.box, matrix, grey);
        if (!there) if (step) |id| {
            stage.scene.remove(id);
            step = null;
        };
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = box, .size = 6.2, .shape = true, .news = true }});
        try learnAll(&stage, &probes, eye);
        const all = try standings(&stage, &probes);
        defer allocator.free(all);
        var within: usize = 0;
        for (all) |probe| {
            if (@abs(probe.point[1] - 0.4) > 0.01 or @abs(probe.point[2]) > 2) continue;
            within += 1;
            errdefer std.debug.print("a probe at {any} stands {any} off, inside: {}, a step there: {}\n", .{ probe.point, probe.offset, probe.inside, there });
            try testing.expect(!probe.inside);
            if (there) {
                try testing.expect(probe.offset[1] > 0.3 and probe.offset[1] < 0.6);
            } else for (probe.offset) |off| try testing.expect(@abs(off) < 0.12);
        }
        try testing.expect(within > 20);
    }
}

test "light_probes: one that was pushed off a thing stays there when something else comes to stand beside it" {
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    // The probes at 0.4 are in the floor, and come out of it on top.
    try stage.stand(.{ -60, -0.4, -60 }, .{ 60, 0.6, 60 }, grey);
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 2, .spacing = 1, .groups = 256 }, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1.5, 0 });
    const before = try standings(&stage, &probes);
    defer allocator.free(before);
    // Halfway between four of them, near enough for them to ask whether they still have to
    // stand there, and none has to move for it.
    const box = trace_bvh.Box{ .min = .{ 0.68, 0.6, 0.68 }, .max = .{ 1.08, 1.6, 1.08 } };
    try stage.stand(box.min, box.max, grey);
    try stage.scene.commit();
    _ = probes.disturb(&.{.{ .box = box, .size = 1, .shape = true, .news = false }});
    for (0..12) |update| {
        try probes.update(stage.inputs());
        const now = try standings(&stage, &probes);
        defer allocator.free(now);
        var within: usize = 0;
        for (before) |was| {
            if (@abs(was.point[1] - 0.4) > 0.01) continue;
            // More of them know something than before.
            const is = for (now) |one| {
                if (std.mem.eql(f32, &one.point, &was.point)) break one;
            } else return error.TestUnexpectedResult;
            within += 1;
            errdefer std.debug.print("after {d} updates a probe at {any} stands {any} off, and stood {any}\n", .{ update + 1, is.point, is.offset, was.offset });
            for (is.offset, was.offset) |off, stood| try testing.expectApproxEqAbs(stood, off, 0.02);
        }
        try testing.expect(within > 100);
    }
}

const fine = light_probes.Quality.high.shape();

test "light_probes: a dark room beside a bright one stays dark" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var stage = try Stage.init();
    defer stage.deinit();
    const white = matte(.{ 0.8, 0.8, 0.8 });
    // Two rooms of 5 x 3 x 5 metres side by side and two below, with 10 cm
    // between them. In one a panel glows.
    for ([_]f32{ -3.1, 0, 3.1 }) |height| try stage.stand(.{ -5.2, height - 0.1, -0.1 }, .{ 5.2, height, 5.1 }, white);
    for ([_]f32{ -5.1, 0, 5.1 }) |side| try stage.stand(.{ side - 0.05, -3.1, -0.1 }, .{ side + 0.05, 3.1, 5.1 }, white);
    for ([_]f32{ 0, 5.1 }) |end| try stage.stand(.{ -5.2, -3.1, end - 0.1 }, .{ 5.2, 3.1, end }, white);
    var panel = matte(.{ 0, 0, 0 });
    panel.glow = .{ 1, 1, 1 };
    try stage.stand(.{ -4, 2.8, 1 }, .{ -1, 2.85, 4 }, panel);
    // In the dark ones a cupboard, 5 cm from the wall or the ceiling that the bright
    // one is behind: where it hides them from their own room is no light either.
    try stage.stand(.{ 0.1, 0.05, 1 }, .{ 0.7, 2, 4 }, white);
    try stage.stand(.{ -4, -0.75, 1 }, .{ -1, -0.15, 4 }, white);
    try stage.scene.commit();
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .high }) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), true);
        defer probes.deinit();
        probes.matte = true;
        var light: [3]f64 = undefined;
        // The bright room, the one beside it and the one below it.
        for (&light, [_][3]f32{ .{ -2.5, 1.6, 2.5 }, .{ 2.5, 1.6, 2.5 }, .{ -2.5, -1.4, 2.5 } }) |*mean, eye| {
            probes.forget();
            try learnAll(&stage, &probes, eye);
            mean.* = 0;
            for ([_][3]f32{ .{ -2, 0, -2 }, .{ 2, 0.5, 2 }, .{ -2, 0.9, 1 }, .{ 1, -1.2, -2 } }) |toward| {
                const seen = try probeLook(&stage, &probes, eye, .{ eye[0] + toward[0], eye[1] + toward[1], eye[2] + toward[2] }, 1, 64);
                defer allocator.free(seen);
                for (seen) |pixel| mean.* += (pixel[0] + pixel[1] + pixel[2]) / 3;
            }
            mean.* /= 4 * 64 * 64;
        }
        say("leak {s}: bright {d:.4} beside {d:.6} below {d:.6}\n", .{ @tagName(quality), light[0], light[1], light[2] });
        try testing.expect(light[0] > 0.05 and @max(light[1], light[2]) < light[0] * 0.01);
        // Into the gaps behind the cupboards. A cupboard is thinner than the coarser
        // probes are apart, and lets light through there.
        if (quality != .high) continue;
        const Look = struct { from: [3]f32, eye: [3]f32, target: [3]f32 };
        for ([_]Look{
            .{ .from = .{ 2.5, 1.6, 2.5 }, .eye = .{ 0.075, 1, 2.5 }, .target = .{ 0.075, 1.2, 4 } },
            .{ .from = .{ -2.5, -1.4, 2.5 }, .eye = .{ -2.5, -0.125, 2.5 }, .target = .{ -1, -0.125, 2.7 } },
        }) |look| {
            probes.forget();
            try learnAll(&stage, &probes, look.from);
            const seen = try probeLook(&stage, &probes, look.eye, look.target, 1, 64);
            defer allocator.free(seen);
            var most: f64 = 0;
            for (seen) |pixel| most = @max(most, (pixel[0] + pixel[1] + pixel[2]) / 3);
            say("leak {s}: in a gap {d:.6} at most\n", .{ @tagName(quality), most });
            try testing.expect(most < light[0] * 0.01);
        }
    }
}

test "light_probes: at rest they trace nothing, and a step of the camera only for who is new" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var stage = try Stage.init();
    defer stage.deinit();
    try furnishRoom(&stage);
    try stage.lightUp(1);
    try stage.scene.commit();
    const device = try headless.sharedDevice();
    var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), false);
    defer probes.deinit();
    try learnAll(&stage, &probes, in_room.eye);
    const whole = probes.groups_traced;
    const before = try probeLook(&stage, &probes, in_room.eye, in_room.target, 1.4, 64);
    defer allocator.free(before);
    for (0..10) |_| try probes.update(stage.inputs());
    try testing.expectEqual(whole, probes.groups_traced);

    // One step to the side: most of what the camera sees is lit as it was.
    var eye = in_room.eye;
    eye[2] -= 1;
    try learnAll(&stage, &probes, eye);
    const step = probes.groups_traced - whole;
    const after = try probeLook(&stage, &probes, in_room.eye, in_room.target, 1.4, 64);
    defer allocator.free(after);
    const difference = compare(after, before);
    say("step: {d} groups of {d}, off {d:.4}\n", .{ step, whole, difference.off });
    try testing.expect(step > 0 and step < whole / 5);
    try testing.expect(difference.off < 0.01);

    // Something small changed at one end: who is far away goes on resting.
    try testing.expect(probes.disturb(&.{.{ .box = .{ .min = .{ 3.6, 0, 1 }, .max = .{ 3.8, 0.2, 1.2 } }, .size = 0.2, .shape = false }}));
    var waiting: usize = 0;
    var needed: usize = 0;
    for (probes.pairs) |pair| {
        if (pair.needed == 0) continue;
        needed += 1;
        waiting += @intFromBool(pair.rounds < probes.rounds);
    }
    say("change: {d} of {d} pairs learn again\n", .{ waiting, needed });
    try testing.expect(waiting > 0 and waiting < needed);

    // A lamp a hundred metres away: they look again, but no light is another one here.
    for (probes.pairs) |*pair| pair.rounds = light_probes.all_rounds;
    try testing.expect(!probes.disturb(&.{.{ .box = .{ .min = .{ 100, 1, 0 }, .max = .{ 100, 1, 0 } }, .size = 4, .shape = false }}));
    try testing.expect(!probes.atRest());
}

test "light_probes: a round that a GPU error had dropped comes again" {
    const device = try headless.sharedDevice();
    gpu_errors.test_expects_errors = true;
    defer gpu_errors.resetForTest();
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -4, -0.2, -4 }, .{ 4, 0, 4 }, matte(.{ 0.5, 0.5, 0.5 }));
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), false);
    defer probes.deinit();
    probes.follow(.{ 0, 1, 0 });
    probes.describe(&stage.uniforms);
    try stage.upload();
    const before = try allocator.alloc([2]u16, probes.pairs.len);
    defer allocator.free(before);
    for (0..3) |number| {
        for (before, probes.pairs) |*kept, pair| kept.* = .{ pair.rounds, pair.sights };
        gpu_errors.report("validation", "one a test makes");
        try probes.update(stage.inputs());
        for (before, probes.pairs) |kept, pair| try testing.expectEqual(kept, [2]u16{ pair.rounds, pair.sights });
        // Where the levels are is told with the first round that gets there.
        try testing.expectEqual(number > 0, probes.levels[0].there_placed);
        try probes.update(stage.inputs());
        try testing.expect(probes.levels[0].there_placed);
        var taught: usize = 0;
        for (before, probes.pairs) |kept, pair| taught += @intFromBool(pair.rounds == kept[0] + 1);
        try testing.expect(taught > 0);
    }
}

test "light_probes: where the light goes on changing all learn by turns, none before the others" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    // So wide that a frame hasn't rays for everybody.
    try stage.stand(.{ -150, -0.2, -150 }, .{ 150, 0, 150 }, matte(.{ 0.5, 0.5, 0.5 }));
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), false);
    defer probes.deinit();
    probes.follow(.{ 0, 1, 0 });
    probes.describe(&stage.uniforms);
    try stage.upload();
    for (0..200) |_| {
        try probes.update(stage.inputs());
        if (probes.hasLearned(4)) break;
    }
    const before = try allocator.alloc(u16, probes.pairs.len);
    defer allocator.free(before);
    for (before, probes.pairs) |*had, pair| had.* = pair.sights;
    // A sun that races, or a lamp that flickers: in every picture it is another one.
    const pictures = 48;
    for (0..pictures) |_| {
        probes.unsettle(4, false);
        try probes.update(stage.inputs());
    }
    var least: u16 = std.math.maxInt(u16);
    var most: u16 = 0;
    for (before, probes.pairs) |had, pair| {
        if (pair.needed == 0) continue;
        least = @min(least, pair.sights - had);
        most = @max(most, pair.sights - had);
    }
    say("turns: {d} to {d} rounds in {d} pictures\n", .{ least, most, pictures });
    try testing.expect(most < pictures);
    try testing.expect(most <= 2 * least);
}

test "light_probes: while sun and sky race on, who lights what the camera sees learns sooner, and what is old counts little" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -150, -0.2, -150 }, .{ 150, 0, 150 }, matte(.{ 0.5, 0.5, 0.5 }));
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), false);
    defer probes.deinit();
    // Along +x.
    probes.place(&stage.scene, .{ 0, 1, 0 }, .{ 1, 0, 0 });
    probes.describe(&stage.uniforms);
    try stage.upload();
    for (0..200) |_| {
        try probes.update(stage.inputs());
        if (probes.hasLearned(4)) break;
    }
    const before = try allocator.alloc(u16, probes.pairs.len);
    defer allocator.free(before);
    for (before, probes.pairs) |*had, pair| had.* = pair.sights;
    // A step of the light with every picture.
    probes.pace = 1;
    const pictures = 48;
    for (0..pictures) |_| {
        probes.unsettle(4, false);
        try probes.update(stage.inputs());
        for (probes.batch.items) |*work| try testing.expect(work.rounds < 24);
    }
    // Behind the camera, and ahead of it.
    var gained = [2]f64{ 0, 0 };
    var counts = [2]f64{ 0, 0 };
    var least: u16 = std.math.maxInt(u16);
    for (0..probes.shape.levels) |level| for (0..probes.pairs.len / probes.shape.levels) |index| {
        const at = pairAt(&probes, level, index);
        const pair = probes.pairs[at.kept];
        if (pair.needed == 0) continue;
        const rounds = pair.sights - before[at.kept];
        least = @min(least, rounds);
        const across = @as(f32, @floatFromInt(at.number[0])) + light_probes.shift[0];
        const aside = @abs(@as(f32, @floatFromInt(at.number[2])) + light_probes.shift[2]);
        const side: usize = if (across > 2 and aside < across / 2) 1 else if (across < -3) 0 else continue;
        gained[side] += @floatFromInt(rounds);
        counts[side] += 1;
    };
    for (&gained, counts) |*rounds, count| rounds.* /= count;
    say("racing: {d:.1} rounds in {d} pictures ahead, {d:.1} behind, no fewer than {d}\n", .{ gained[1], pictures, gained[0], least });
    try testing.expect(gained[1] > 2 * gained[0]);
    try testing.expect(least >= pictures / 10);

    // It stands: everything they learned from now on counts.
    probes.pace = 0;
    try probes.update(stage.inputs());
    for (probes.batch.items) |*work| try testing.expect(work.rounds > light_probes.all_rounds);
}

test "light_probes: after a cut who is new learns at once, most near the camera, and the others know what they knew" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -300, -0.2, -300 }, .{ 300, 0, 300 }, matte(.{ 0.5, 0.5, 0.5 }));
    try stage.scene.commit();
    const shape = light_probes.Quality.low.shape();
    var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
    defer probes.deinit();
    const across = shape.spacing * @as(f32, @floatFromInt(shape.size[0]));
    const nearest = probes.pairs.len / shape.levels;
    for ([_]bool{ false, true }) |changed| {
        probes.follow(.{ 0, 1, 0 });
        probes.describe(&stage.uniforms);
        try stage.upload();
        for (0..shape.levels) |_| try probes.update(stage.inputs());
        for (probes.pairs) |*pair| {
            pair.rounds = light_probes.all_rounds;
            pair.wary = @intFromBool(changed);
        }
        probes.follow(.{ 0.6 * across, 1, 0 });
        probes.describe(&stage.uniforms);
        try stage.upload();
        const traced = probes.groups_traced;
        try probes.catchUp(stage.inputs(), 8, true);
        var known: usize = 0;
        for (probes.pairs, 0..) |pair, index| {
            if (pair.needed == 0) continue;
            known += @intFromBool(pair.rounds == light_probes.all_rounds);
            const least: u16 = if (index < nearest) light_probes.near_rounds else 8;
            try testing.expect(pair.rounds >= least);
        }
        say("cut: {d} knew the place, {d} groups of rays\n", .{ known, probes.groups_traced - traced });
        try testing.expect(if (changed) known == 0 else known > nearest / 2);
    }
}

test "light_probes: the first picture after a cut has light where the camera looks, and no more rays than a game has time for" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -300, -0.2, -300 }, .{ 300, 0, 300 }, matte(.{ 0.5, 0.5, 0.5 }));
    try stage.scene.commit();
    var shape = light_probes.Quality.low.shape();
    shape.cut = 4096;
    var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
    defer probes.deinit();
    probes.place(&stage.scene, .{ 0, 1, 0 }, .{ 1, 0, 0 });
    probes.describe(&stage.uniforms);
    try stage.upload();
    try probes.catchUp(stage.inputs(), 8, false);
    try testing.expect(probes.groups_traced <= shape.cut + probes.room);
    const nearest = probes.pairs.len / shape.levels;
    var seen: usize = 0;
    var unseen: usize = 0;
    for (probes.pairs, 0..) |pair, index| {
        if (pair.needed == 0) continue;
        if (pair.seen) seen += pair.rounds else if (index < nearest) unseen += pair.rounds else try testing.expect(pair.rounds > 0);
        if (pair.seen) try testing.expect(pair.rounds >= 3);
    }
    say("cut: {d} rounds for what is seen, {d} for what is close by and isn't\n", .{ seen, unseen });
    // The next pictures have the rest.
    for (0..40) |_| {
        const traced = probes.groups_traced;
        try probes.update(stage.inputs());
        try testing.expect(probes.groups_traced - traced <= shape.cut + probes.room);
    }
    for (probes.pairs, 0..) |pair, index| {
        if (pair.needed != 0) try testing.expect(pair.rounds >= @as(u16, if (index < nearest) light_probes.near_rounds else 8));
    }
}

/// So few rays that a round of all takes more than one update.
const few_rays = light_probes.Shape{ .size = .{ 12, 6, 12 }, .levels = 2, .spacing = 1, .groups = 256, .rush = 1024 };

/// Ground under the open sky, and a wall on it.
fn standWall(stage: *Stage) !void {
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, grey);
    try stage.stand(.{ -2, 0, -2.2 }, .{ 2, 2, -2 }, grey);
    try stage.lightUp(1);
    try stage.scene.commit();
}

test "light_probes: the light of something large that swings comes once it stands, evenly, and waits no longer than it may" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    const eye = [3]f32{ 0, 1, 2 };
    const target = [3]f32{ 0, 0.3, -2 };
    const side = 16;
    const narrow = 0.5;
    const box = trace_bvh.Box{ .min = .{ -4, 0, -4 }, .max = .{ 4, 2, 4 } };
    // For a quarter of a second, and for longer than the light may wait.
    for ([_]usize{ 15, 60 }) |length| {
        try stage.lightUp(4);
        probes.forget();
        try learnAll(&stage, &probes, eye);
        const after = try probeLook(&stage, &probes, eye, target, narrow, side);
        defer allocator.free(after);
        try stage.lightUp(1);
        probes.forget();
        try learnAll(&stage, &probes, eye);
        const before = try probeLook(&stage, &probes, eye, target, narrow, side);
        defer allocator.free(before);

        var shown: usize = 0;
        var held_again: usize = 0;
        var widest: f32 = 0;
        for (0..length + 40) |at| {
            if (at < length) try stage.lightUp(1 + 3 * @as(f32, @floatFromInt(at + 1)) / @as(f32, @floatFromInt(length)));
            const change = [_]light_probes.Disturbance{.{ .box = box, .size = 8, .shape = at == 0 or at == length + 9 }};
            // As a scene says it: it began, it goes on, and some pictures later it stands.
            const changes = change[0..@intFromBool(at < length or at == length + 9)];
            _ = probes.disturb(changes);
            probes.followSwing(changes);
            try probes.update(stage.inputs());
            const look = try probeLook(&stage, &probes, eye, target, narrow, side);
            defer allocator.free(look);
            var least: f32 = 2;
            var most: f32 = -1;
            for (look, before, after) |now, old, new| {
                const come = (now[1] - old[1]) / (new[1] - old[1]);
                least = @min(least, come);
                most = @max(most, come);
            }
            widest = @max(widest, most - least);
            if (shown == 0 and most > 0.01) shown = at;
            if (shown > 0 and at > length) held_again += @intFromBool(probes.held > 0);
        }
        say("swing of {d}: nothing new before picture {d}, no further apart than {d:.3}, and it waited again for {d}\n", .{ length, shown, widest, held_again });
        try testing.expect(widest < 0.2);
        if (length == 15) {
            try testing.expect(shown > length and shown <= length + 1 + light_probes.most_held);
            try testing.expectEqual(@as(usize, 0), held_again);
        } else try testing.expect(shown <= light_probes.longest_swing + light_probes.most_held);
    }
}

test "light_probes: the light waits for a door that starts to move, and not for somebody who walks by" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    const eye = [3]f32{ 0, 1, 2 };
    const Thing = struct { name: []const u8, sides: [3]f32, lets: bool };
    for ([_]Thing{
        .{ .name = "a door", .sides = .{ 0.9, 2, 0.06 }, .lets = true },
        .{ .name = "somebody", .sides = .{ 0.6, 1.8, 0.4 }, .lets = false },
        .{ .name = "a barrier", .sides = .{ 4, 0.2, 0.1 }, .lets = false },
    }) |thing| {
        probes.forget();
        try learnAll(&stage, &probes, eye);
        try testing.expectEqual(@as(u32, 0), probes.held);
        const changes = [_]light_probes.Disturbance{.{
            .box = .{ .min = .{ 0, 0, -1 }, .max = .{ thing.sides[0], thing.sides[1], thing.sides[2] - 1 } },
            .size = @max(thing.sides[0], thing.sides[1]),
            .shape = true,
        }};
        _ = probes.disturb(&changes);
        probes.followSwing(&changes);
        try probes.update(stage.inputs());
        say("{s} starts to move: the light waits {d}\n", .{ thing.name, probes.held });
        try testing.expectEqual(thing.lets, probes.held > 0);
    }
}

test "light_probes: a row of doors that open one after another never keeps the light back for long" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    const eye = [3]f32{ 0, 1, 2 };
    const target = [3]f32{ 0, 0.3, -2 };
    const side = 16;
    const narrow = 0.5;
    const doors = 8;
    const opens = 15;
    // Half a second from one to the next, and while the one before still moves.
    for ([_]usize{ 30, 12 }) |apart| {
        const last = (doors - 1) * apart;
        try stage.lightUp(4);
        probes.forget();
        try learnAll(&stage, &probes, eye);
        const after = try probeLook(&stage, &probes, eye, target, narrow, side);
        defer allocator.free(after);
        try stage.lightUp(1);
        probes.forget();
        try learnAll(&stage, &probes, eye);
        const before = try probeLook(&stage, &probes, eye, target, narrow, side);
        defer allocator.free(before);

        var stretch: usize = 0;
        var longest: usize = 0;
        var held: usize = 0;
        var arrives: ?usize = null;
        for (0..last + 60) |at| {
            var changes: std.ArrayList(light_probes.Disturbance) = .empty;
            defer changes.deinit(allocator);
            var open: f32 = 0;
            for (0..doors) |door| {
                const begins = door * apart;
                if (at < begins) continue;
                open += @min(@as(f32, @floatFromInt(at - begins + 1)) / opens, 1);
                // As a scene says it: it began, it goes on, and some pictures later it stands.
                const stands = at == begins + opens + 9;
                if (at >= begins + opens and !stands) continue;
                const along = @as(f32, @floatFromInt(door)) * 1.5 - 5;
                try changes.append(allocator, .{ .box = .{ .min = .{ along, 0, -1 }, .max = .{ along + 1, 2, 0 } }, .size = 2, .shape = at == begins or stands });
            }
            try stage.lightUp(1 + 3 * open / doors);
            _ = probes.disturb(changes.items);
            probes.followSwing(changes.items);
            try probes.update(stage.inputs());
            const waits = probes.held > 0;
            stretch = if (waits) stretch + 1 else 0;
            longest = @max(longest, stretch);
            held += @intFromBool(waits);
            const look = try probeLook(&stage, &probes, eye, target, narrow, side);
            defer allocator.free(look);
            var least: f32 = 2;
            for (look, before, after) |now, old, new| least = @min(least, (now[1] - old[1]) / (new[1] - old[1]));
            if (least < 0.9) arrives = null else if (arrives == null) arrives = at;
        }
        const late = (arrives orelse last + 60) - last;
        say("{d} doors {d} pictures apart: the light waited for {d} of {d} pictures, {d} at once, and was there {d} after the last began\n", .{ doors, apart, held, last + 60, longest, late });
        try testing.expect(longest <= light_probes.longest_swing + light_probes.most_waited);
        try testing.expect(late <= 45);
    }
}

test "light_probes: light that is new all of a sudden is shown when all near it know it, and evenly from then on" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    const eye = [3]f32{ 0, 1, 2 };
    const target = [3]f32{ 0, 0.3, -2 };
    const side = 16;
    // Nothing farther than the wall: past the last probe the sky's light is there at once.
    const narrow = 0.5;
    try learnAll(&stage, &probes, eye);
    const before = try probeLook(&stage, &probes, eye, target, narrow, side);
    defer allocator.free(before);

    try stage.lightUp(4);
    try stage.upload();
    probes.unsettle(20, true);
    var looks: std.ArrayList([][4]f32) = .empty;
    defer {
        for (looks.items) |look| allocator.free(look);
        looks.deinit(allocator);
    }
    var waited: usize = 0;
    for (0..60) |_| {
        try probes.update(stage.inputs());
        const look = try probeLook(&stage, &probes, eye, target, narrow, side);
        try looks.append(allocator, look);
        const same = for (look, before) |now, old| {
            if (@abs(now[1] - old[1]) > 0.01 * old[1]) break false;
        } else true;
        if (waited + 1 == looks.items.len and same) {
            waited += 1;
            continue;
        }
        if (looks.items.len == waited + 1) for (probes.pairs) |pair| {
            if (pair.needed != 0) try testing.expect(pair.turn > light_probes.all_rounds);
        };
    }
    try learnAll(&stage, &probes, eye);
    const after = try probeLook(&stage, &probes, eye, target, narrow, side);
    defer allocator.free(after);
    var widest: f32 = 0;
    for (looks.items) |look| {
        var least: f32 = 2;
        var most: f32 = -1;
        for (look, before, after) |now, old, new| {
            const come = (now[1] - old[1]) / (new[1] - old[1]);
            least = @min(least, come);
            most = @max(most, come);
        }
        widest = @max(widest, most - least);
    }
    say("news: nothing new for {d} updates, then no further apart than {d:.3}\n", .{ waited, widest });
    try testing.expect(waited >= 2 and waited <= light_probes.most_held);
    try testing.expect(widest < 0.2);

    // Where every picture has news the light doesn't stand still for them.
    try stage.lightUp(1);
    try stage.upload();
    var stood: usize = 0;
    for (0..90) |_| {
        probes.unsettle(20, true);
        try probes.update(stage.inputs());
        stood += @intFromBool(probes.held > 0);
    }
    const last = try probeLook(&stage, &probes, eye, target, narrow, side);
    defer allocator.free(last);
    var farthest: f32 = 0;
    for (last, before, after) |now, old, new| farthest = @max(farthest, @abs(now[1] - old[1]) / (new[1] - old[1]));
    say("news without end: the light waited for {d} of 90 updates and is {d:.3} off\n", .{ stood, farthest });
    try testing.expect(stood > 0 and stood <= 12);
    try testing.expect(farthest < 0.1);
}

test "light_probes: many changes at once reach whom each of them reaches, and nobody else" {
    const device = try headless.sharedDevice();
    var source = std.Random.DefaultPrng.init(11);
    const random = source.random();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        const shape = quality.shape();
        var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
        defer probes.deinit();
        const across = shape.spacing * @as(f32, @floatFromInt(shape.size[0]));
        for (0..8) |place| {
            // Somewhere, on either side of zero.
            var middle: [3]f32 = undefined;
            for (&middle) |*at| at.* = (random.float(f32) - 0.5) * 40 * across;
            probes.follow(middle);
            for (probes.pairs) |*pair| pair.* = .{ .rounds = light_probes.all_rounds, .sights = 99, .needed = if (random.uintLessThan(u32, 300) == 0) std.math.maxInt(u32) else 0 };
            var changes: [12]light_probes.Disturbance = undefined;
            for (&changes, 0..) |*change, number| {
                change.* = .{ .box = undefined, .size = 0.02 + random.float(f32) * 0.3 * across, .shape = number % 3 == 0 };
                for (&change.box.min, &change.box.max, middle) |*least, *most, at| {
                    least.* = at + (random.float(f32) - 0.5) * 6 * across;
                    most.* = least.* + random.float(f32) * 0.5 * across;
                }
            }
            const several = changes[0 .. 1 + place];
            const matters = probes.disturb(several);
            try testing.expectEqual(try expectReached(&probes, several), matters);
        }
    }
}

/// Every pair has forgotten what the strongest wave that reaches one of its two
/// probes makes it forget. The long way round: each pair by each change. Whether the
/// first wave reached one that is needed.
fn expectReached(probes: *const LightProbes, changes: []const light_probes.Disturbance) !bool {
    var reached: usize = 0;
    var matters = false;
    for (0..probes.shape.levels) |level| {
        const spacing = probes.spacingOf(level);
        for (0..probes.pairs.len / probes.shape.levels) |index| {
            const at = pairAt(probes, level, index);
            var rounds: u16 = light_probes.all_rounds;
            var sights: u16 = 99;
            for (changes) |*change| {
                for (light_probes.waves) |wave| {
                    if (isNear(at.number, spacing, &change.box, wave.reach * change.size + spacing)) rounds = @min(rounds, wave.rounds);
                }
                if (!change.shape or !isNear(at.number, spacing, &change.box, 2.5 * spacing)) continue;
                sights = 0;
                rounds = @min(rounds, light_probes.waves[light_probes.waves.len - 1].rounds);
            }
            const pair = probes.pairs[at.kept];
            try testing.expectEqual(rounds, pair.rounds);
            try testing.expectEqual(sights, pair.sights);
            try testing.expectEqual(rounds < light_probes.all_rounds, pair.wary > 0);
            reached += @intFromBool(rounds < light_probes.all_rounds);
            matters = matters or (pair.needed != 0 and rounds == light_probes.waves[0].rounds);
        }
    }
    try testing.expect(reached > 0);
    return matters;
}

/// The first probe of a level's pair number `index`, from the level's corner on, and where
/// the pair is kept: every number has its place, wherever the level is.
fn pairAt(probes: *const LightProbes, level: usize, index: usize) struct { number: [3]i32, kept: usize } {
    const size: [3]i32 = @bitCast(probes.shape.size);
    const low = probes.levels[level].low;
    const pairs = @divExact(size[0], 2);
    const step: i32 = @intCast(index);
    const number = [3]i32{ low[0] + 2 * @mod(step, pairs), low[1] + @mod(@divFloor(step, pairs), size[1]), low[2] + @divFloor(step, pairs * size[1]) };
    const back = @mod(number[2], size[2]) + size[2] * @as(i32, @intCast(level));
    return .{ .number = number, .kept = @intCast(@divExact(@mod(number[0], size[0]), 2) + pairs * (@mod(number[1], size[1]) + size[1] * back)) };
}

/// Whether one of the two probes from `number` on is no farther than `far` from `box`.
fn isNear(number: [3]i32, spacing: f32, box: *const trace_bvh.Box, far: f32) bool {
    for ([_]i32{ 0, 1 }) |other| {
        const near = for (number, light_probes.shift, box.min, box.max, 0..) |step, shift, least, most, axis| {
            const at = (@as(f32, @floatFromInt(step + if (axis == 0) other else 0)) + shift) * spacing;
            if (at < least - far or at > most + far) break false;
        } else true;
        if (near) return true;
    }
    return false;
}

test "light_probes: when the world's origin moves they go along, and none learns anew" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    // Neither is a whole number of steps of every level.
    for ([_]light_probes.Quality{ .low, .medium }, [_][3]f64{ .{ -1000, 0, 1500 }, .{ 512, -512, -2048 } }) |quality, by| {
        var stage = try Stage.init();
        defer stage.deinit();
        try furnishRoom(&stage);
        try stage.lightUp(1);
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer probes.deinit();
        try learnAll(&stage, &probes, in_room.eye);
        const whole = probes.groups_traced;
        // Not `in_room.narrow`: there a column of pixels lies just in a corner.
        const before = try probeLook(&stage, &probes, in_room.eye, in_room.target, 1.3, 64);
        defer allocator.free(before);

        try testing.expect(probes.elsewhere);
        probes.elsewhere = false;
        // What changed beside a pair of each level goes along as well: it tells what is in the way.
        const count = probes.pairs.len / probes.shape.levels;
        for (probes.levels[0..probes.shape.levels], 0..) |*level, number| for (0..3) |axis| {
            const low: f32 = @floatFromInt(level.low[axis]);
            probes.pairs[number * count].changed.min[axis] = low + 1.5;
            probes.pairs[number * count].changed.max[axis] = low + 2.25;
        };
        stage.scene.shiftOrigin(by);
        try stage.scene.commit();
        probes.shiftOrigin(by);
        for (probes.levels[0..probes.shape.levels], 0..) |*level, number| for (0..3) |axis| {
            const low: f32 = @floatFromInt(level.low[axis]);
            try testing.expectEqual(low + 1.5, probes.pairs[number * count].changed.min[axis]);
            try testing.expectEqual(low + 2.25, probes.pairs[number * count].changed.max[axis]);
        };
        var eye = in_room.eye;
        var target = in_room.target;
        for (&eye, &target, by) |*from, *to, metres| {
            from.* += @floatCast(metres);
            to.* += @floatCast(metres);
        }
        try learnAll(&stage, &probes, eye);
        const after = try probeLook(&stage, &probes, eye, target, 1.3, 64);
        defer allocator.free(after);
        const difference = compare(after, before);
        say("origin {s}: {d} groups, off {d:.5}\n", .{ @tagName(quality), probes.groups_traced - whole, difference.off });
        try testing.expect(!probes.elsewhere);
        try testing.expectEqual(whole, probes.groups_traced);
        try testing.expect(difference.off < 0.001);

        // What is new to the levels there is learned as anywhere.
        eye[2] -= 1;
        try learnAll(&stage, &probes, eye);
        const step = probes.groups_traced - whole;
        try testing.expect(step > 0 and step < whole / 5);
    }
}
