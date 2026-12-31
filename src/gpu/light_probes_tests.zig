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
const environment_maps = @import("environment_maps.zig");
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

/// The end of probes that a test has only moved. ⚠ With a submit of its own: until the next one wgpu keeps what was written into a new buffer, and
/// the buffer with it. A test that made 240 of them left ten gigabytes to whoever drew after it.
fn letGo(probes: *LightProbes, device: anytype) void {
    probes.deinit();
    submit.submitEncoder(device.queue, wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("probes_gone") }), "probes_gone");
    _ = wgpu.wgpuDevicePoll(device.device, @intFromBool(true), null);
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    const kept = try support.readBuffer(allocator, [light_probes.place_bytes / 4]f32, try headless.sharedDevice(), probes.places, size[0] * size[1] * size[2]);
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

/// How far off `probe_at` puts a probe, in steps, at its worst: of those from three steps below a place to four above
/// it on every axis, which is as far as the looks nearer to a ray's probe go.
const standing_source = light_probes.shader ++
    \\
    \\@group(0) @binding(21) var<storage, read_write> looked: array<f32>;
    \\@compute @workgroup_size(1)
    \\fn cs_stand(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    let number = vec3<f32>(vec3<i32>(i32(id.x)) - vec3<i32>(9, 20, 31));
    \\    let spacing = env.probe_levels[id.y].w;
    \\    let place = (number + 0.5 + PROBE_SHIFT) * spacing + env.probe_origin.xyz;
    \\    var off = 0.0;
    \\    for (var steps = -3; steps <= 4; steps++) {
    \\        let there = number + f32(steps);
    \\        let probe = probe_index(probe_slot(there), id.y);
    \\        off = max(off, length((probe_at(probe, place) - env.probe_origin.xyz) / spacing - there - PROBE_SHIFT - probe_stands(probe, false)));
    \\    }
    \\    looked[id.y * 64u + id.x] = off;
    \\}
;

test "light_probes: a probe that a look goes to is found where it stands, up to four steps above a place" {
    var stage = try Stage.init();
    defer stage.deinit();
    const device = try headless.sharedDevice();
    const layout = trace_pass.bindGroupLayout(device.device, "probe_stand", &.{
        compute.uniformBufferEntry(8),
        compute.storageBufferEntry(24, false),
        compute.storageBufferEntry(21, false),
    });
    defer pipeline_share.releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "probe_stand", standing_source, "cs_stand", &.{layout}, &.{});
    defer pipeline_share.releaseComputePipeline(pipeline);
    for (std.enums.values(light_probes.Quality)) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer probes.deinit();
        probes.follow(.{ 3, 1.2, -5 });
        probes.describe(&stage.uniforms);
        try stage.upload();
        const count = 64 * @as(usize, probes.shape.levels);
        const looked = compute.createStorageBuffer(device.device, "probe_stand", count * 4);
        defer trace_pass.dropBuffer(looked);
        const group = trace_pass.bindGroup(device.device, "probe_stand", layout, &.{
            trace_pass.bufferEntry(8, stage.environment, 0, @sizeOf(env_uniforms.EnvUniforms)),
            trace_pass.bufferEntry(24, probes.places, 0, wgpu.wgpuBufferGetSize(probes.places)),
            trace_pass.bufferEntry(21, looked, 0, count * 4),
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("probe_stand") });
        const pass = trace_pass.begin(encoder, "probe_stand");
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 64, @intCast(probes.shape.levels), 1);
        trace_pass.end(pass);
        submit.submitEncoder(device.queue, encoder, "probe_stand");
        const off = try support.readBuffer(allocator, f32, device, looked, count);
        defer allocator.free(off);
        const worst = std.mem.max(f32, off);
        say("a probe found again, {t}: at most {d:.3} steps off\n", .{ quality, worst });
        try testing.expect(worst < 0.01);
    }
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

test "light_probes: one that begins in the ceiling over a lamp comes clear of both, whichever rays it has first" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    // Three quarters of a metre apart, a layer of them at 2.55: just up in the ceiling. Along each of their rows
    // hangs a tube, a little to the side of it, and out of the ceiling they are in the tube.
    try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, grey);
    try stage.stand(.{ -60, 2.5, -60 }, .{ 60, 2.75, 60 }, grey);
    for (0..24) |row| {
        const x = (@as(f32, @floatFromInt(row)) - 12 + light_probes.shift[0]) * 0.75;
        try stage.stand(.{ x + 0.01, 2.435, -60 }, .{ x + 0.13, 2.485, 60 }, grey);
    }
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.medium.shape(), true);
    defer probes.deinit();
    probes.matte = true;
    probes.rounds = 24;
    try learnAll(&stage, &probes, .{ 0, 1.2, 0 });
    const all = try standings(&stage, &probes);
    defer allocator.free(all);
    var within: f32 = 0;
    var stuck: f32 = 0;
    for (all) |probe| {
        if (@abs(probe.point[1] - 2.55) > 0.01) continue;
        within += 1;
        // Clear of it is a fifth of a step under it, or beside it. Half of that will do.
        const under = 2.435 - (probe.point[1] + probe.offset[1] * 0.75);
        const beside = @abs(probe.offset[0] * 0.75 - 0.07) - 0.06;
        if (probe.inside or (under < 0.07 and beside < 0.07)) stuck += 1;
    }
    say("in the ceiling over a lamp: {d} of {d} probes stay near it\n", .{ stuck, within });
    try testing.expect(within > 300);
    try testing.expect(stuck < 0.02 * within);
}

/// How far apart in metres a probe of the finest level around `eye` comes to stand by the rays it has first: the most of all of them, which one
/// that is, how many are more than two centimetres off, and how many there are.
fn apartByRays(stage: *Stage, shape: light_probes.Shape, eye: [3]f32, all_of: *[seeds.len][]Standing) !struct { most: f32, at: [3]f32, off: usize, known: usize } {
    const device = try headless.sharedDevice();
    for (seeds, all_of) |start, *stood| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
        defer probes.deinit();
        probes.matte = true;
        probes.rounds = 24;
        probes.follow(eye);
        for (probes.pairs) |*pair| pair.turn = start;
        try learnAll(stage, &probes, eye);
        stood.* = try standings(stage, &probes);
    }
    var most: f32 = 0;
    var at: [3]f32 = @splat(0);
    var off: usize = 0;
    for (all_of[0], 0..) |first, index| {
        var widest: f32 = 0;
        for (all_of[1..]) |other| widest = @max(widest, shape.spacing * apartOf(first.offset, other[index].offset));
        off += @intFromBool(widest > 0.02);
        if (widest > most) {
            most = widest;
            at = first.point;
        }
    }
    return .{ .most = most, .at = at, .off = off, .known = all_of[0].len };
}

test "light_probes: one goes out of a thing to the same place whichever rays it has first" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var stage = try Stage.init();
    defer stage.deinit();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    try stage.lightUp(1);
    // Half a metre apart, the probes of one layer lie right on the underside of this floor, and one of those over it begins in the right arm of
    // the sofa: out of that it comes into the seat, and there it is as far to the top as to the gap below, if that counts for more.
    try stage.stand(.{ -60, -0.3, -60 }, .{ 60, 0, 60 }, grey);
    try stage.stand(.{ -0.1, 0.1, -3.15 }, .{ 2.1, 0.4, -2.25 }, grey);
    try stage.stand(.{ -0.1, 0.2, -3.3 }, .{ 2.1, 0.9, -3.1 }, grey);
    try stage.stand(.{ -0.3, 0.05, -3.25 }, .{ -0.1, 0.65, -2.25 }, grey);
    try stage.stand(.{ 2.1, 0.05, -3.25 }, .{ 2.3, 0.65, -2.25 }, grey);
    try stage.scene.commit();
    var all: [seeds.len][]Standing = @splat(&.{});
    defer for (all) |stood| allocator.free(stood);
    const found = try apartByRays(&stage, .{ .size = .{ 12, 8, 12 }, .levels = 2, .spacing = 0.5, .groups = 256 }, .{ 1, 0.7, -2 }, &all);
    say("out of a sofa: {d:.3} m apart at most, at {any}; {d} of {d} more than 2 cm\n", .{ found.most, found.at, found.off, found.known });
    errdefer std.debug.print("by the rays it had first a probe at {any} stands up to {d:.3} m elsewhere; {d} of {d} more than 2 cm\n", .{ found.at, found.most, found.off, found.known });
    try testing.expect(found.known > 300);
    try testing.expect(found.most < 0.1);
    try testing.expect(found.off < found.known / 50);
    // All of the floor's come out on top, those under the seat into the gap there.
    for (all) |stood| for (stood) |probe| {
        if (@abs(probe.point[1] + 0.3) > 0.01) continue;
        errdefer std.debug.print("a probe in the floor at {any} stands {any} steps off, inside: {}\n", .{ probe.point, probe.offset, probe.inside });
        try testing.expect(!probe.inside and probe.offset[1] > 0.6);
    };
}

/// A stair of one piece that goes up along x: `size` is a step's run, its rise and how wide it is.
fn stairOf(comptime steps: usize, size: [3]f32) !trace_scene.Triangles {
    const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
    const Sheet = struct { corners: [4][3]f32, faces: [3]f32 };
    const sheets = 4 * steps + 2;
    const length = size[0] * steps;
    const height = size[1] * steps;
    const wide = size[2];
    const vertices = try allocator.alloc(Vertex, 4 * sheets);
    errdefer allocator.free(vertices);
    const indices = try allocator.alloc(u32, 6 * sheets);
    for (0..sheets) |number| {
        const step: f32 = @floatFromInt(number / 4);
        const from = step * size[0];
        const to = from + size[0];
        const top = (step + 1) * size[1];
        const sheet: Sheet = if (number == 4 * steps)
            .{ .corners = .{ .{ 0, 0, 0 }, .{ length, 0, 0 }, .{ length, 0, wide }, .{ 0, 0, wide } }, .faces = .{ 0, -1, 0 } }
        else if (number == 4 * steps + 1)
            .{ .corners = .{ .{ length, 0, 0 }, .{ length, height, 0 }, .{ length, height, wide }, .{ length, 0, wide } }, .faces = .{ 1, 0, 0 } }
        else switch (number % 4) {
            0 => .{ .corners = .{ .{ from, top, 0 }, .{ from, top, wide }, .{ to, top, wide }, .{ to, top, 0 } }, .faces = .{ 0, 1, 0 } },
            1 => .{ .corners = .{ .{ from, top - size[1], 0 }, .{ from, top - size[1], wide }, .{ from, top, wide }, .{ from, top, 0 } }, .faces = .{ -1, 0, 0 } },
            2 => .{ .corners = .{ .{ from, 0, 0 }, .{ from, top, 0 }, .{ to, top, 0 }, .{ to, 0, 0 } }, .faces = .{ 0, 0, -1 } },
            else => .{ .corners = .{ .{ from, 0, wide }, .{ to, 0, wide }, .{ to, top, wide }, .{ from, top, wide } }, .faces = .{ 0, 0, 1 } },
        };
        for (sheet.corners, vertices[4 * number ..][0..4]) |corner, *vertex| {
            vertex.* = .new(zm.f32x4(corner[0], corner[1], corner[2], 1), zm.f32x4(sheet.faces[0], sheet.faces[1], sheet.faces[2], 0), zm.f32x4(0, 0, 0, 0));
        }
        for ([_]u32{ 0, 1, 2, 0, 2, 3 }, indices[6 * number ..][0..6]) |corner, *index| index.* = @intCast(4 * number + corner);
    }
    return .{ .vertices = vertices, .indices = indices };
}

test "light_probes: none goes back into a stair when something beside it is another shape" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // Under a step the plane of the next one down is the nearest there is, and the stair goes on where that would be: out of there
    // it isn't the way. Moved by a part of a step, the stair has its probes in other places.
    var begun: usize = 0;
    var stuck: usize = 0;
    var back: usize = 0;
    for ([_][2]f32{ .{ 0, 0 }, .{ 0.11, 0.06 }, .{ 0.23, 0.13 }, .{ 0.4, 0.02 } }) |moved| for (seeds[0..5]) |start| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        const stair = try stage.scene.addMesh(.{ .source = 2 }, try stairOf(14, .{ 0.28, 0.17, 2 }));
        _ = try stage.scene.place(stair, zm.translation(moved[0], moved[1], 0), grey);
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 8, 12 }, .levels = 2, .spacing = 0.75, .groups = 256 }, false);
        defer probes.deinit();
        probes.matte = true;
        probes.rounds = 24;
        const eye = [3]f32{ 2, 1.2, 1 };
        probes.follow(eye);
        for (probes.pairs) |*pair| pair.turn = start;
        try learnAll(&stage, &probes, eye);
        const before = try placesOf(&probes);
        defer allocator.free(before);
        // A long box is put down beside it.
        const box = trace_bvh.Box{ .min = .{ 0, 0, 2.2 }, .max = .{ 3.9, 0.4, 2.5 } };
        try stage.stand(box.min, box.max, grey);
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = box, .size = 3.9, .shape = true }});
        const was = try allocator.alloc(bool, before.len);
        defer allocator.free(was);
        @memset(was, false);
        for (0..16) |_| {
            try probes.update(stage.inputs());
            const now = try placesOf(&probes);
            defer allocator.free(now);
            for (now, was) |place, *ever| ever.* = ever.* or place.sights < 0;
        }
        for (before, was, 0..) |place, ever, index| {
            const point = standsAt(&probes, index, .{ 0, 0, 0 });
            const begins = [3]f32{ point[0] - moved[0], point[1] - moved[1], point[2] };
            const step = @floor(begins[0] / 0.28);
            if (step < 0 or step >= 14 or begins[1] < 0 or begins[1] > (step + 1) * 0.17 or begins[2] < 0 or begins[2] > 2) continue;
            if (place.sights == 0) continue;
            begun += 1;
            stuck += @intFromBool(place.sights < 0);
            back += @intFromBool(place.sights > 0 and ever);
        }
    };
    say("a stair of one piece: {d} probes begin in it, {d} stay inside, {d} of those outside go back in\n", .{ begun, stuck, back });
    errdefer std.debug.print("a stair: of {d} probes {d} stay inside and {d} go back in\n", .{ begun, stuck, back });
    try testing.expect(begun > 200);
    try testing.expect(stuck * 50 < begun);
    try testing.expectEqual(@as(usize, 0), back);
}

test "light_probes: one in the corner of two walls that touch comes out into the room" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // Three and a half centimetres inside the right wall, and as far behind the front wall's inner side, whose end goes a hair into the right
    // one. No ray that goes straight at the near side of the right wall gets there: it meets that end. By those alone the probe went the long
    // way out, and beside a shelf the corner of the room had the light of the day outside.
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.3, -60 }, .{ 60, 0, 60 }, grey);
    try stage.stand(.{ 2.5, 0, -4.2 }, .{ 2.7, 2.6, 2.7 }, grey);
    try stage.stand(.{ -2.5, 0, 2.5 }, .{ 2.502, 2.6, 2.7 }, grey);
    try stage.scene.commit();
    for (seeds) |start| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 8, 12 }, .levels = 2, .spacing = 0.75, .groups = 256 }, false);
        defer probes.deinit();
        probes.matte = true;
        probes.rounds = 24;
        const eye = [3]f32{ 1.2, 1.4, 1.2 };
        probes.follow(eye);
        for (probes.pairs) |*pair| pair.turn = start;
        try learnAll(&stage, &probes, eye);
        const all = try standings(&stage, &probes);
        defer allocator.free(all);
        var found: usize = 0;
        for (all) |probe| {
            const height = probe.point[1];
            if (@abs(probe.point[0] - 2.535) > 0.01 or @abs(probe.point[2] - 2.535) > 0.01 or height < 0.1 or height > 2.4) continue;
            const stands = [2]f32{ probe.point[0] + 0.75 * probe.offset[0], probe.point[2] + 0.75 * probe.offset[2] };
            errdefer std.debug.print("round {d}: a probe in the corner at height {d:.2} stands at {any}, inside: {}\n", .{ start, height, stands, probe.inside });
            try testing.expect(!probe.inside and stands[0] < 2.5 and stands[1] < 2.5);
            found += 1;
        }
        try testing.expectEqual(@as(usize, 3), found);
    }
}

test "light_probes: where two things overlap one comes out of both, and doesn't go to and fro between them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // The lower slab reaches fifteen centimetres up into the upper one. Out through its top a probe stands in the upper one still, over a face
    // that has nothing but backs above it: as it is right under a ceiling, but there the way back leads into the wall it came from.
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.9, -60 }, .{ 60, -0.2, 60 }, grey);
    try stage.stand(.{ -60, -0.35, -60 }, .{ 60, 0, 60 }, grey);
    try stage.scene.commit();
    var found: usize = 0;
    var under: usize = 0;
    for (seeds[0..3]) |start| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 8, 12 }, .levels = 2, .spacing = 0.5, .groups = 256 }, false);
        defer probes.deinit();
        probes.matte = true;
        probes.rounds = 24;
        const eye = [3]f32{ 0.4, 0.7, 0.3 };
        probes.follow(eye);
        for (probes.pairs) |*pair| pair.turn = start;
        try learnAll(&stage, &probes, eye);
        const all = try standings(&stage, &probes);
        defer allocator.free(all);
        for (all) |probe| {
            if (@abs(probe.point[1] + 0.3) > 0.01) continue;
            found += 1;
            under += @intFromBool(probe.inside or probe.point[1] + 0.5 * probe.offset[1] < 0);
        }
    }
    const said = "out of two slabs that overlap: {d} of {d} are in them still\n";
    say(said, .{ under, found });
    errdefer std.debug.print(said, .{ under, found });
    try testing.expect(found > 200);
    try testing.expectEqual(@as(usize, 0), under);
}

test "light_probes: one in a thin wall, as high as the ceiling, comes out under it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // Two corridors side by side under a roof, and a layer of probes exactly where the wall between them meets the ceiling. Straight out of the
    // wall they stayed at that height, and some went on up through the roof, into the light of the day. Rounding says whether one there
    // stands a hair inside the wall, inside the roof, or in both.
    const hair = 1.0e-6;
    var good = true;
    for ([_][2]f32{ .{ 0, 0 }, .{ 0, hair }, .{ hair, 0 }, .{ hair, hair } }) |by| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        try stage.stand(.{ -5, -0.3, -5 }, .{ 5, 0, 5 }, grey);
        try stage.stand(.{ -5, 2.7 - by[0], -5 }, .{ 5, 2.9, 5 }, grey);
        try stage.stand(.{ 1.1, 0, -4 }, .{ 1.2, 2.7 + by[1], 4 }, grey);
        try stage.scene.commit();
        var found: usize = 0;
        var over: usize = 0;
        var stuck: usize = 0;
        for (seeds[0..3]) |start| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 16, 10, 16 }, .levels = 2, .spacing = 0.5, .groups = 512 }, false);
            defer probes.deinit();
            probes.matte = true;
            probes.rounds = 24;
            const eye = [3]f32{ 0.4, 1.4, 0 };
            probes.follow(eye);
            for (probes.pairs) |*pair| pair.turn = start;
            try learnAll(&stage, &probes, eye);
            const all = try standings(&stage, &probes);
            defer allocator.free(all);
            for (all) |probe| {
                if (@abs(probe.point[0] - 1.19) > 0.01 or @abs(probe.point[1] - 2.7) > 0.01 or @abs(probe.point[2]) > 3) continue;
                const height = probe.point[1] + 0.5 * probe.offset[1];
                if (found % 6 == 0) say("  from {d:.2} it goes to {d:.3} {d:.3}, inside: {}\n", .{ probe.point[2], probe.point[0] + 0.5 * probe.offset[0], height, probe.inside });
                found += 1;
                over += @intFromBool(height > 2.68);
                stuck += @intFromBool(probe.inside);
            }
        }
        const said = "as high as the ceiling, {any} deep in it: {d} in the wall, {d} not under it, {d} are in something still\n";
        const values = .{ by, found, over, stuck };
        say(said, values);
        if (found > 30 and over == 0 and stuck == 0) continue;
        std.debug.print(said, values);
        good = false;
    }
    try testing.expect(good);
}

test "light_probes: in a room with thin walls and in a cave none goes outside, and it is dark" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const white = matte(.{ 0.86, 0.84, 0.8 });
    // Walls, a floor and a roof with a layer of probes halfway through each: both their sides are as near. And a cave, in rock so thick that no
    // probe in it finds a way out.
    for ([_]f32{ 0.05, 0.1, 1.2 }) |thick| {
        var stage = try Stage.init();
        defer stage.deinit();
        const rock = thick > 1;
        const half: f32 = if (rock) 0.025 else thick / 2;
        const near = [3]f32{ 0.19 + half, 0.2 + half, 0.19 + half };
        const far = [3]f32{ 4.19 - half, 2.7 - half, 4.19 - half };
        for (0..3) |axis| for ([_]bool{ false, true }) |high| {
            var low: [3]f32 = undefined;
            var top: [3]f32 = undefined;
            for (&low, &top, near, far) |*least, *most, one, other| {
                least.* = one - thick;
                most.* = other + thick;
            }
            if (high) low[axis] = far[axis] else top[axis] = near[axis];
            try stage.stand(low, top, white);
        };
        try stage.lightUp(1);
        try stage.scene.commit();
        const shape = light_probes.Shape{ .size = .{ 16, 10, 16 }, .levels = 2, .spacing = 0.5, .groups = 512 };
        var kept: ?[]Place = null;
        defer if (kept) |one| allocator.free(one);
        for (seeds) |start| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
            defer probes.deinit();
            const eye = [3]f32{ 2.2, 1.3, 2.2 };
            probes.follow(eye);
            for (probes.pairs) |*pair| pair.turn = start;
            try learnAll(&stage, &probes, eye);
            const all = try placesOf(&probes);
            defer if (kept.?.ptr != all.ptr) allocator.free(all);
            if (kept == null) kept = all;
            var indoors: usize = 0;
            var brightest: f32 = 0;
            var walled: usize = 0;
            var off: usize = 0;
            for (all, kept.?, 0..) |place, before, index| {
                const point = standsAt(&probes, index, .{ 0, 0, 0 });
                const stands = standsAt(&probes, index, place.offset);
                const begins = for (point, near, far) |at, least, most| {
                    if (at < least or at > most) break false;
                } else true;
                const around = for (point, near, far) |at, least, most| {
                    if (at < least - thick or at > most + thick) break false;
                } else true;
                if (place.sights == 0 or !around) continue;
                if (!begins) {
                    walled += 1;
                    // The other side is a wall's thickness and twice PROBE_SQUEEZE away. In the edge of two walls the way out may be a little aslant.
                    off += @intFromBool(shape.spacing * apartOf(place.offset, before.offset) > thick + 0.02);
                    // Out of a wall it comes, on whichever side.
                    if (!rock) try testing.expect(place.sights > 0);
                    continue;
                }
                indoors += 1;
                errdefer std.debug.print("walls {d:.2} thick, round {d}: a probe at {any} stands at {any}, {d:.6} bright\n", .{ thick, start, point, stands, place.color[1] });
                for (stands, near, far) |at, least, most| try testing.expect(at > least and at < most);
                try testing.expect(place.sights > 0);
                try testing.expect(shape.spacing * apartOf(place.offset, before.offset) < 0.02);
                brightest = @max(brightest, place.color[1]);
            }
            say("walls {d:.2} thick, round {d}: {d} probes indoors, the brightest {d:.6}; {d} in the walls, {d} of them elsewhere than from round 0 on\n", .{ thick, start, indoors, brightest, walled, off });
            // Seven by four by seven of them begin in the room; those in its middle have nothing near to light and are never asked.
            try testing.expect(indoors > 100);
            try testing.expect(brightest < 4.0e-3);
            if (!rock) try testing.expect(off * 50 < walled);
        }
    }
}

test "light_probes: one in a gap says the less the narrower it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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

test "light_probes: where one goes to another place, as something large has gone from beside it, is told in time" {
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.4, -60 }, .{ 60, -0.2, 60 }, grey);
    // The probes at 0.4 are in it, and those beside its ends are not.
    const box = trace_bvh.Box{ .min = .{ -3.2, -0.2, -3.1 }, .max = .{ 3.2, 0.7, 3.1 } };
    const step = try stage.scene.place(stage.box, zm.mul(zm.scaling(6.4, 0.9, 6.2), zm.translation(0, 0.25, 0)), grey);
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 2, .spacing = 1, .groups = 256 }, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1.5, 0 });
    for (probes.placedAnew()) |none| try testing.expect(none.min[0] > none.max[0]);
    var before = try standings(&stage, &probes);
    defer allocator.free(before);
    stage.scene.remove(step);
    try stage.scene.commit();
    _ = probes.disturb(&.{.{ .box = box, .size = 6.4, .shape = true, .news = true }});
    var moved: usize = 0;
    var told: usize = 0;
    for (0..60) |update| {
        try probes.update(stage.inputs());
        const now = try standings(&stage, &probes);
        const around = probes.placedAnew()[0];
        told += @intFromBool(around.min[0] <= around.max[0]);
        for (now) |is| for (before) |was| {
            if (!std.mem.eql(f32, &is.point, &was.point) or std.mem.eql(f32, &is.offset, &was.offset)) continue;
            moved += 1;
            errdefer std.debug.print("in update {d} the probe at {any} went from {any} to {any}, and what was told is {any}\n", .{ update, is.point, was.offset, is.offset, around });
            // It lights what is up to a step away.
            for (is.point, around.min, around.max) |at, least, most| try testing.expect(at - 0.99 >= least and at + 0.99 <= most);
        };
        allocator.free(before);
        before = now;
    }
    try testing.expect(moved > 10);
    // And only then: all around ask in those pictures.
    try testing.expect(told < 30);
    // Beside one that came bit by bit and has stopped they take it in a little at a time: that is told from the first update on, and
    // no longer than it lasts.
    _ = try stage.scene.place(stage.box, zm.mul(zm.scaling(6.4, 0.9, 6.2), zm.translation(0, 0.25, 0)), grey);
    try stage.scene.commit();
    _ = probes.disturb(&.{.{ .box = box, .size = 6.4, .shape = true, .news = true, .stops = true }});
    var first: usize = 0;
    var last: usize = 0;
    for (1..200) |update| {
        try probes.update(stage.inputs());
        const around = probes.placedAnew()[0];
        if (around.min[0] > around.max[0]) continue;
        if (first == 0) first = update;
        last = update;
    }
    lab.say("placed anew beside what has stopped: told from update {d} to {d}\n", .{ first, last });
    try testing.expect(first > 0 and first <= 3 and last >= 20 and last < 150);
}

test "light_probes: one that was pushed off a thing stays there when something else comes to stand beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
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

test "light_probes: how near things are to a probe is a number in every direction, straight along an axis too" {
    var stage = try Stage.init();
    defer stage.deinit();
    try furnishRoom(&stage);
    try stage.scene.commit();
    const device = try headless.sharedDevice();
    for (std.enums.values(light_probes.Quality)) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer probes.deinit();
        probes.follow(.{ 0, 1.2, 0 });
        probes.describe(&stage.uniforms);
        try stage.upload();
        // Only from its third round on a probe looks for how flat what it sees is.
        var oldest: u16 = 0;
        for (0..400) |_| {
            try probes.update(stage.inputs());
            for (probes.pairs) |pair| oldest = @max(oldest, pair.sights);
            if (oldest >= 5) break;
        }
        try testing.expect(oldest >= 5);
        const sides = probes.shape.texels();
        const bytes = try headless.readbackTexture(allocator, device.instance, device.device, device.queue, probes.texture, sides[0], sides[1], 8);
        defer allocator.free(bytes);
        // They are the last rows of the texture, fifteen for each row of probes.
        const distances = std.mem.bytesAsSlice(f16, bytes)[(sides[1] - probes.shape.size[2] * probes.shape.levels * 15) * sides[0] * 4 ..];
        var none: usize = 0;
        var known: usize = 0;
        for (distances) |one| {
            none += @intFromBool(!std.math.isFinite(one));
            known += @intFromBool(one != 0);
        }
        say("distances {t}: {d} known, {d} are no number\n", .{ quality, known, none });
        try testing.expect(known > 10_000);
        try testing.expectEqual(0, none);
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

    // One step to the side: most of what the camera sees is lit as it was. ⚠ As another shot: for who walks there the finest level stays where
    // it is for three steps longer (`stays`), and nobody is new.
    var eye = in_room.eye;
    eye[2] -= 1;
    try learnAll(&stage, &probes, eye);
    try testing.expectEqual(whole, probes.groups_traced);
    probes.cut = true;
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
    const before = try allocator.dupe(@TypeOf(probes.pairs[0]), probes.pairs);
    defer allocator.free(before);
    for (0..12) |number| {
        // A wall that comes: its news isn't lost with the round that was to take it up.
        if (number == 3) _ = probes.disturb(&.{.{ .box = .{ .min = .{ 0, 0, -1 }, .max = .{ 0.2, 2, 1 } }, .size = 2, .shape = true }});
        @memcpy(before, probes.pairs);
        gpu_errors.report("validation", "one a test makes");
        try probes.update(stage.inputs());
        for (before, probes.pairs) |*kept, pair| {
            // What needs it isn't the round's to tell.
            kept.needed = pair.needed;
            try testing.expectEqual(kept.*, pair);
        }
        // Where the levels are is told with the first round that gets there.
        try testing.expectEqual(number > 0, probes.levels[0].there_placed);
        try probes.update(stage.inputs());
        try testing.expect(probes.levels[0].there_placed);
        var taught: usize = 0;
        for (before, probes.pairs) |kept, pair| taught += @intFromBool(pair.rounds == kept.rounds + 1);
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    for (0..20) |_| try probes.update(stage.inputs());
    var least: u16 = light_probes.all_rounds;
    var had: usize = 0;
    var needed: usize = 0;
    for (probes.pairs) |pair| if (pair.needed != 0) {
        least = @min(least, pair.rounds);
        had += pair.rounds;
        needed += 1;
    };
    say("cut: a second later all have {d} rounds or more, {d} on average\n", .{ least, had / needed });
    // With the rays of any other frame it would be 36, and the light went on moving for seconds.
    try testing.expect(least >= 48);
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    const eye = [3]f32{ 0, 1, 2 };
    const Thing = struct { name: []const u8, sides: [3]f32, body: bool = false, lets: bool };
    for ([_]Thing{
        .{ .name = "a door", .sides = .{ 0.9, 2, 0.06 }, .lets = true },
        .{ .name = "somebody as broad as a door", .sides = .{ 0.9, 2, 0.6 }, .body = true, .lets = false },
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
            .body = thing.body,
        }};
        _ = probes.disturb(&changes);
        probes.followSwing(&changes);
        try probes.update(stage.inputs());
        say("{s} starts to move: the light waits {d}\n", .{ thing.name, probes.held });
        try testing.expectEqual(thing.lets, probes.held > 0);
    }
}

test "light_probes: a row of doors that open one after another never keeps the light back for long" {
    if (!try support.tracesFast()) return error.SkipZigTest;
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
    if (!try support.tracesFast()) return error.SkipZigTest;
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

test "light_probes: who walks sees no level give way to the next at once" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        const shape = quality.shape();
        for (0..3) |axis| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
            defer probes.deinit();
            var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
            // A third of a second at 60 pictures.
            const third = 20;
            const walked = 1.4 / 60.0;
            var ends: [third][light_probes.most_levels]f32 = undefined;
            var leap: f32 = 0;
            for (0..1500) |picture| {
                var eye = [3]f32{ 0.3, 1.2, 0.7 };
                eye[axis] += walked * @as(f32, @floatFromInt(picture));
                probes.follow(eye);
                probes.describe(&uniforms);
                const kept = &ends[picture % third];
                for (kept[0..shape.levels], uniforms.probe_bands[0..shape.levels], 0..) |*end, band, level| {
                    // How far ahead the level answers (`probe_within`), in its steps.
                    const spacing = probes.spacingOf(level);
                    const reach = @as(f32, @floatFromInt(shape.size[axis])) / 2 - light_probes.sway[axis] * band[3];
                    const now = band[axis] / spacing + reach;
                    if (picture >= third) leap = @max(leap, now - end.* - walked * third / spacing);
                    end.* = now;
                }
            }
            say("{s}, walking along {d}: a level's end gains {d:.2} steps on who walks in a third of a second at most\n", .{ @tagName(quality), axis, leap });
            // Over one step a level gives way to the next: that is a wall's light from one to the other.
            try testing.expect(leap < 0.5);
        }
    }
}

/// How much of the finest level surfaces have so far along an axis, as `probe_within` tells it.
fn finestThere(uniforms: *const env_uniforms.EnvUniforms, axis: usize, at: f32) f32 {
    const low = (at - uniforms.probe_ends_low[axis]) * uniforms.probe_rises_low[axis];
    const high = (uniforms.probe_ends_high[axis] - at) * uniforms.probe_rises_high[axis];
    return std.math.clamp(@min(low, high), 0, 1);
}

test "light_probes: who goes backwards keeps the finest level on what they look at, and no end of it comes nearer once they stand" {
    const device = try headless.sharedDevice();
    const step = 1.4 / 60.0;
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]usize{ 0, 2 }) |axis| {
        // How far away all of it ends at least, in its steps: from any place they stood at, and on the way.
        var stood_with: f32 = 100;
        var goes_with: f32 = 100;
        for (0..16) |start| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
            defer letGo(&probes, device);
            var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
            const looks: f32 = if (start < 8) 1 else -1;
            probes.looks[axis] = looks;
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            eye[axis] += @as(f32, @floatFromInt(start % 8)) / 8 * light_probes.strides[axis] * probes.spacingOf(0);
            var stood: [4][4]f32 = undefined;
            // A second at rest, five of walking, two at rest.
            for (0..480) |picture| {
                if (picture >= 60 and picture < 360) eye[axis] -= step * looks;
                probes.follow(eye);
                probes.describe(&uniforms);
                const ends = if (looks > 0) uniforms.probe_ends_high else uniforms.probe_ends_low;
                const rises = if (looks > 0) uniforms.probe_rises_high else uniforms.probe_rises_low;
                const all = (@abs(ends[axis] - eye[axis]) - 1 / rises[axis]) / probes.spacingOf(0);
                if (picture < 60) stood_with = @min(stood_with, all) else goes_with = @min(goes_with, all);
                const has = [_][4]f32{ uniforms.probe_ends_low, uniforms.probe_ends_high, uniforms.probe_rises_low, uniforms.probe_rises_high };
                if (picture > 360) {
                    // How far off an end is on each side, and all of it.
                    for ([2]usize{ 0, 1 }) |side| {
                        const were = @abs(stood[side][axis] - eye[axis]);
                        const are = @abs(has[side][axis] - eye[axis]);
                        try testing.expect(are > were - 0.0001);
                        // Behind their back all of it is there at once.
                        if ((side == 1) == (looks > 0)) try testing.expect(are < were + 0.01);
                        try testing.expect(are - 1 / has[side + 2][axis] > were - 1 / stood[side + 2][axis] - 0.0001);
                    }
                }
                stood = has;
            }
        }
        say("{t}, along {d}: all of the finest level ends {d:.2} steps away at least for who stands, {d:.2} for who goes backwards\n", .{ quality, axis, stood_with, goes_with });
        // They had but 4 metres of it at `low`, and 6 again once they stood.
        try testing.expect(goes_with > stood_with - 0.1);
    };
}

test "light_probes: who leaps has the finest level like who comes from nowhere, and the world's origin moves without anybody going" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]usize{ 0, 2 }) |axis| {
        // How near the finest level ends after a leap, and how far an end is off once the origin has moved, in its steps.
        var nearest: f32 = 100;
        var off: f32 = 0;
        for ([_]f32{ -6, -4, -3.2, 3.2, 4, 5, 6 }) |leap| for ([_]f32{ -1, 0, 1 }) |looks| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
            defer letGo(&probes, device);
            var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
            probes.looks[axis] = looks;
            // No time goes by, or the ends would go out while they stand.
            probes.passes = 0;
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            for (0..40) |_| probes.follow(eye);
            // Another one right before it: a picture on the way there is none somebody walks through.
            if (looks == 0) {
                eye[axis] -= 3.5;
                probes.follow(eye);
            }
            eye[axis] += leap;
            for (0..40) |_| probes.follow(eye);
            const spacing = probes.spacingOf(0);
            probes.describe(&uniforms);
            nearest = @min(nearest, (eye[axis] - uniforms.probe_ends_low[axis]) / spacing, (uniforms.probe_ends_high[axis] - eye[axis]) / spacing);

            // Two metres on their feet: the ends lie where that has left them.
            for (0..80) |_| {
                eye[axis] += 0.025;
                probes.follow(eye);
            }
            probes.describe(&uniforms);
            // Nobody sees the end behind their back, and it goes as it likes.
            const seen = [2]bool{ looks <= 0, looks >= 0 };
            const had = [2]f32{ eye[axis] - uniforms.probe_ends_low[axis], uniforms.probe_ends_high[axis] - eye[axis] };
            const by = [3]f64{ -1000, 512, 1500 };
            probes.shiftOrigin(by);
            for (&eye, by) |*at, metres| at.* += @floatCast(metres);
            for (0..2) |_| probes.follow(eye);
            probes.describe(&uniforms);
            const has = [2]f32{ eye[axis] - uniforms.probe_ends_low[axis], uniforms.probe_ends_high[axis] - eye[axis] };
            for (seen, had, has) |is_seen, before, after| if (is_seen) {
                off = @max(off, @abs(after - before) / spacing);
            };
        };
        const half = @as(f32, @floatFromInt(quality.shape().size[axis])) / 2 - 0.75 - light_probes.sway[axis];
        const said = "{t}, along {d}: after a leap the finest level ends {d:.2} steps away, {d:.2} it has to; an end is {d:.3} steps off once the origin has moved\n";
        say(said, .{ quality, axis, nearest, half, off });
        errdefer std.debug.print(said, .{ quality, axis, nearest, half, off });
        try testing.expect(nearest > half - 0.01);
        try testing.expect(off < 0.01);
    };
}

test "light_probes: the finest level ends where a walk the same way leaves it, however fast somebody goes, however they stop and at every picture rate" {
    const device = try headless.sharedDevice();
    const Stop = enum { hard, glides, brakes };
    const metres: f32 = 5;
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        // No time goes by, or the ends would go out while they stand.
        probes.passes = 0;
        const spacing = probes.spacingOf(0);
        // Where all of it ends, down an axis and up it, for who has gone those metres from a standstill and stands again.
        const Way = struct {
            /// Metres gone after so many seconds, at so many metres a second at most: the last third slows down.
            fn gone(speed: f32, stop: Stop, seconds: f32) f32 {
                const fast = if (stop == .hard) metres else metres * 2.0 / 3.0;
                const rest = metres - fast;
                const late = seconds * speed - fast;
                if (late <= 0) return seconds * speed;
                return switch (stop) {
                    .hard => metres,
                    .glides => metres - rest * @exp(-late / rest),
                    .brakes => if (late < 2 * rest) fast + late - late * late / (4 * rest) else metres,
                };
            }

            fn ends(lights: *LightProbes, axis: usize, start: f32, speed: f32, stop: Stop, rate: f32, hitch: f32) [2]f32 {
                var eye = [3]f32{ 0.3, 1.2, 0.7 };
                const from = eye[axis] + start;
                eye[axis] = from;
                lights.cut = true;
                for (0..40) |_| lights.follow(eye);
                const pictures: usize = @intFromFloat((metres / speed * 4 + 0.5) * rate);
                var seconds: f32 = 0;
                for (0..pictures) |_| {
                    // One picture in the middle of it takes longer.
                    const middle = seconds * speed <= metres / 2.0 and (seconds + 1 / rate) * speed > metres / 2.0;
                    seconds += if (middle) @max(hitch, 1 / rate) else 1 / rate;
                    eye[axis] = from + gone(speed, stop, seconds);
                    lights.follow(eye);
                }
                var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                lights.describe(&uniforms);
                return allEnds(&uniforms, eye, axis);
            }
        };
        var nearer: f32 = 0;
        var farther: f32 = 0;
        for ([_]usize{ 0, 2 }) |axis| for ([_]f32{ -1, 0, 1 }) |looks| for (0..3) |third| {
            probes.looks = @splat(0);
            probes.looks[axis] = looks;
            const start = @as(f32, @floatFromInt(third)) / 3 * light_probes.strides[axis] * spacing;
            const walks = Way.ends(&probes, axis, start, 1.5, .hard, 60, 0);
            for ([_][2]f32{ .{ 1.5, 0 }, .{ 6, 0 }, .{ 6, 0.1 }, .{ 25, 0 }, .{ 25, 0.1 }, .{ 50, 0 } }) |pace| for (std.enums.values(Stop)) |stop| for ([_]f32{ 30, 60, 120, 144, 240 }) |rate| {
                const goes = Way.ends(&probes, axis, start, pace[0], stop, rate, pace[1]);
                // Nobody sees the end behind their back.
                for (walks, goes, [2]bool{ looks <= 0, looks >= 0 }) |walked, went, seen| if (seen) {
                    nearer = @max(nearer, walked - went);
                    farther = @max(farther, went - walked);
                };
            };
        };
        const said = "{t}: after {d} metres at 1.5 to 50 a second, at 30 to 240 pictures a second, the finest level ends {d:.2} metres nearer than after a walk at most and {d:.2} farther\n";
        say(said, .{ quality, metres, nearer, farther });
        errdefer std.debug.print(said, .{ quality, metres, nearer, farther });
        try testing.expect(nearer < 0.25);
        try testing.expect(farther < 0.25);
    }
}

test "light_probes: the finest level comes along with a slow camera, and with one that a network match moves in some pictures only" {
    const device = try headless.sharedDevice();
    const Way = struct {
        pictures: f32 = 60,
        /// In so many steps a second they go on; in the pictures between two they are where they were, and the scene's clock stands.
        steps: f32 = 60,
        /// Metres a second, or if there are none: so many times as fast as the end of the finest level goes for who stands.
        pace: f32 = 0,
        slow: f32 = 0,
    };
    const ways = [_]Way{
        // The walk that all others are held against.
        .{ .pace = 1.4 },
        .{ .pace = 1.4, .steps = 30 },
        .{ .pace = 1.4, .pictures = 144 },
        .{ .pace = 1.4, .pictures = 480 },
        .{ .pace = 1.4, .pictures = 240, .steps = 30 },
        .{ .pace = 5, .pictures = 120 },
        .{ .pace = 5, .pictures = 144 },
        .{ .slow = 0.45 },
        .{ .slow = 0.55 },
        .{ .slow = 0.9 },
        .{ .slow = 1.02 },
        .{ .slow = 1.15 },
    };
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        const spacing = probes.spacingOf(0);
        // Backwards, and aside.
        for ([_]f32{ 0.95, 0 }) |looks| {
            var walk_lags: f32 = 0;
            var walk_reaches: f32 = 0;
            for (ways, 0..) |way, number| {
                const pace = if (way.pace != 0) way.pace else way.slow * 0.3 * 0.8 * spacing;
                probes.passes = if (way.steps < way.pictures) light_probes.usual_passes else @intFromFloat(@round(1000 / way.pictures));
                // How many steps the level lies behind them at most, and how near all of it ends where they go, in metres.
                var lags: f32 = 0;
                var reaches: f32 = 100;
                for ([_]usize{ 0, 2 }) |axis| for ([_]f32{ -1, 1 }) |sign| for (0..4) |start| {
                    probes.looks = @splat(0);
                    probes.looks[axis] = -sign * looks;
                    probes.looks[2 - axis] = @sqrt(1 - looks * looks);
                    probes.cut = true;
                    var eye = [3]f32{ 0.3, 1.2, 0.7 };
                    eye[axis] += @as(f32, @floatFromInt(start)) / 4 * light_probes.strides[0] * spacing;
                    for (0..@intFromFloat(way.pictures)) |_| probes.follow(eye);
                    var steps: f32 = 0;
                    for (0..@intFromFloat(@min(12 / pace, 60) * way.pictures)) |_| {
                        steps += way.steps / way.pictures;
                        if (steps >= 1) {
                            steps -= 1;
                            eye[axis] += sign * pace / way.steps;
                        }
                        probes.follow(eye);
                        const lies = @as(f32, @floatFromInt(probes.levels[0].low[axis])) - probes.wantedLow(0)[axis];
                        lags = @max(lags, @abs(lies));
                        var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                        probes.describe(&uniforms);
                        reaches = @min(reaches, allEnds(&uniforms, eye, axis)[@intFromBool(sign > 0)]);
                    }
                };
                if (number == 0) {
                    walk_lags = lags;
                    walk_reaches = reaches;
                }
                const said = "{t}, {d:.2} metres a second in {d} steps and {d} pictures, looking {d} back: the finest level lies {d:.1} steps behind and ends {d:.2} metres away; for a walk {d:.1} and {d:.2}\n";
                const with = .{ quality, pace, way.steps, way.pictures, looks, lags, reaches, walk_lags, walk_reaches };
                say(said, with);
                errdefer std.debug.print(said, with);
                try testing.expect(lags < walk_lags + 1.25);
                try testing.expect(reaches > walk_reaches - 1.25);
            }
        }
    }
}

test "light_probes: the finest level never goes back for who runs and looks over the shoulder, half round, or turns round and round" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]?f32{ 2.8, 2, null }) |turned| for ([_]f32{ 30, 144, 240 }) |rate| {
        var moves: usize = 0;
        var back: usize = 0;
        // Across the way, where nobody goes: it may come to lie better once.
        var across: usize = 0;
        for (0..4) |start| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
            defer letGo(&probes, device);
            probes.passes = @intFromFloat(@round(1000 / rate));
            const first = 0.3 + @as(f32, @floatFromInt(start)) / 4 * light_probes.strides[0] * probes.spacingOf(0);
            var was: ?[3]i32 = null;
            for (0..@intFromFloat(6 * rate)) |picture| {
                const time = @as(f32, @floatFromInt(picture)) / rate;
                // Once a second for a third of it. ⚠ At 115 degrees they see that side and it may lie less than a stride ahead there.
                const angle: f32 = if (turned) |far| (if (@mod(time, 1) > 0.7) far else 0) else time * 2 * std.math.pi;
                probes.looks = .{ @cos(angle), 0, @sin(angle) };
                // A match goes on 60 times a second, however often it is drawn, and the view turns in every picture.
                const goes = if (rate == 240) @divFloor(time + 0.001, 1.0 / 60.0) / 60 else time;
                probes.follow(.{ first + 5 * goes, 1.2, 0.7 });
                const low = probes.levels[0].low;
                if (was) |had| {
                    moves += @intFromBool(low[0] != had[0]);
                    back += @intFromBool(low[0] < had[0]);
                    across += @intFromBool(low[2] != had[2]);
                }
                was = low;
            }
        }
        errdefer std.debug.print("{t}, looks {?d} round at a run, {d} pictures a second: the finest level goes back {d} times in {d} moves, and {d} times aside\n", .{ quality, turned, rate, back, moves, across });
        try testing.expect(moves > 40);
        try testing.expectEqual(0, back);
        try testing.expect(across <= 4);
    };
}

test "light_probes: the finest level stays for who runs and turns between two steps of the game, and goes back once for who stops and turns on the spot" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]bool{ true, false }) |runs| for ([_]f32{ 30, 60 }) |steps| for ([_]f32{ 144, 480 }) |rate| {
        var moves: usize = 0;
        // At a run, and the most of one that stands, along one axis.
        var back: usize = 0;
        var most: usize = 0;
        for (0..4) |start| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
            defer letGo(&probes, device);
            probes.passes = @intFromFloat(@round(1000 / rate));
            const first = 0.3 + @as(f32, @floatFromInt(start)) / 4 * light_probes.strides[0] * probes.spacingOf(0);
            var was: ?[3]i32 = null;
            var stood: [3]usize = @splat(0);
            for (0..@intFromFloat(5 * rate)) |picture| {
                const time = @as(f32, @floatFromInt(picture)) / rate;
                // To the left and to the right, or round and round. ⚠ The place goes on only with a step, and the view with every picture.
                const angle: f32 = if (runs) (if (@mod(time, 0.7) < 0.35) @as(f32, 1.57) else -1.57) else time * 2 * std.math.pi;
                const step = @floor(time * steps + 0.001) / steps;
                probes.looks = .{ @cos(angle), 0, @sin(angle) };
                // ⚠ Who stands breathes: the camera never stands quite still in a game.
                probes.follow(.{ first + (if (runs) 5 * step else 1.4 * @min(step, 1) + 0.01 * @sin(2 * step)), 1.2, 0.7 });
                const low = probes.levels[0].low;
                if (was) |had| {
                    moves += @intFromBool(low[0] != had[0]);
                    back += @intFromBool(low[0] < had[0]);
                    for (&stood, low, had) |*times, is, before| times.* += @intFromBool(time > 1.02 and is != before);
                }
                was = low;
            }
            most = @max(most, stood[0], stood[2]);
        }
        errdefer std.debug.print("{t}, {s}, {d} steps and {d} pictures a second: the finest level goes back {d} times in {d} moves, and {d} times for who stands\n", .{ quality, if (runs) "looks to and fro at a run" else "stops and turns", steps, rate, back, moves, most });
        if (runs) {
            try testing.expect(moves > 40);
            try testing.expectEqual(0, back);
        } else try testing.expect(most <= 1);
    };
}

test "light_probes: who stops anywhere and turns right round has as much of the finest level before them as somebody who comes from nowhere" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]bool{ false, true }) |aside| {
        const stops = 60;
        const rate = 60;
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        var fresh = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&fresh, device);
        var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
        var lacks: f32 = 0;
        // How often it moves for one that has turned round and goes on looking to and fro.
        var most: usize = 0;
        for (0..stops) |stop| {
            // ⚠ One after the other over two strides: where the level lies just a stride ahead, less than one place in twenty, it has to go back, too.
            const spacing = probes.spacingOf(0);
            const from = [3]f32{ 0.3 + 40 * @as(f32, @floatFromInt(stop)) + 2 * light_probes.strides[0] * spacing * @as(f32, @floatFromInt(stop)) / stops, 1.2, 0.7 };
            var eye = from;
            for (0..5 * rate) |picture| {
                const time = @as(f32, @floatFromInt(picture)) / rate;
                eye[0] = from[0] + 5 * @min(time, 2);
                // Some look aside at a run, and along their way only once they stand.
                const angle: f32 = if (aside and time < 2.4) 1.6 else std.math.pi * std.math.clamp((time - 3) / 0.4, 0, 1);
                probes.looks = .{ @cos(angle), 0, @sin(angle) };
                probes.follow(eye);
            }
            // Far away before, so they come from nowhere.
            fresh.looks = probes.looks;
            fresh.follow(.{ eye[0] - 500, 1.2, 0.7 });
            for (0..rate) |_| fresh.follow(eye);
            fresh.describe(&uniforms);
            const should = allEnds(&uniforms, eye, 0)[0];
            probes.describe(&uniforms);
            lacks = @max(lacks, should - allEnds(&uniforms, eye, 0)[0]);
            // ⚠ A camera never stands quite still in a game: where it lies just a stride off, three centimetres would send it to and fro with every look.
            var moves: usize = 0;
            for (0..4 * rate) |picture| {
                const time = @as(f32, @floatFromInt(picture)) / rate;
                const angle = std.math.pi * (1 + time);
                const low = probes.levels[0].low[0];
                probes.looks = .{ @cos(angle), 0, @sin(angle) };
                probes.follow(.{ eye[0] + 0.03 * @sin(time * 5), eye[1], eye[2] });
                moves += @intFromBool(probes.levels[0].low[0] != low);
            }
            most = @max(most, moves);
        }
        errdefer std.debug.print("{t}, {s}: after half a turn {d:.2} metres of the finest level are missing at the worst of {d} places, and it moves {d} times at most after that\n", .{ quality, if (aside) "looks aside at a run" else "looks along the way", lacks, stops, most });
        try testing.expect(lacks < 0.5);
        try testing.expect(most <= 1);
    };
}

test "light_probes: who dashes aside, stands and walks on never comes to the end of the finest level" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        // How near that end comes, in metres.
        var nearest: f32 = 100;
        // From far away both sides are seen by who dashes backwards, too.
        for ([_]bool{ false, true }) |far_away| for ([_]usize{ 0, 2 }) |axis| for ([_]f32{ 1, -1 }) |sign| for ([_]usize{ 3, 6 }) |pictures| for (0..4) |start| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
            defer letGo(&probes, device);
            var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
            if (far_away) {
                probes.ahead = 40;
                probes.looks[axis] = -sign;
            } else probes.looks[2 - axis] = 1;
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            eye[axis] += @as(f32, @floatFromInt(start)) / 4 * light_probes.strides[axis] * probes.spacingOf(0);
            for (0..40) |_| probes.follow(eye);
            for (0..pictures) |_| {
                eye[axis] += sign;
                probes.follow(eye);
            }
            for (0..20) |_| probes.follow(eye);
            for (0..240) |_| {
                eye[axis] += 0.025 * sign;
                probes.follow(eye);
                probes.describe(&uniforms);
                const end = if (sign > 0) uniforms.probe_ends_high[axis] else uniforms.probe_ends_low[axis];
                nearest = @min(nearest, (end - eye[axis]) * sign);
            }
        };
        say("{t}, a dash aside and on at a walk: the finest level ends {d:.2} metres away at least\n", .{ quality, nearest });
        errdefer std.debug.print("{t}, a dash aside and on at a walk: the finest level ends {d:.2} metres away at least\n", .{ quality, nearest });
        try testing.expect(nearest > 2);
    }
}

test "light_probes: who drives fast has an end of the finest level go along with them, and no picture is a leap" {
    const device = try headless.sharedDevice();
    // So many metres in one picture and in the next: 1.5 is 160 kilometres an hour at 30 pictures a second, and 3.2 is 345.
    // Some games move it in every other picture only.
    const drives = [_][2]f32{ .{ 1.5, 1.5 }, .{ 0.8, 1.9 }, .{ 0, 1.6 }, .{ 3.2, 3.2 }, .{ 2.8, 3.4 }, .{ 0, 3.2 } };
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for (drives) |drive| for ([_]f32{ 1, -1 }) |looks| {
        var fastest: f32 = 0;
        // How far off the end ahead of who looks is, in steps, and how much less that is than for somebody who walks.
        var nearest: f32 = 100;
        var lacks: f32 = -100;
        for ([_]usize{ 0, 2 }) |axis| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
            defer letGo(&probes, device);
            var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
            probes.looks[axis] = looks;
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            const reaches = @as(f32, @floatFromInt(quality.shape().size[axis])) / 2 - 0.75 - light_probes.sway[axis];
            var was: f32 = 0;
            for (0..200) |picture| {
                eye[axis] += drive[picture % 2];
                probes.follow(eye);
                probes.describe(&uniforms);
                const end = if (looks > 0) uniforms.probe_ends_high[axis] else uniforms.probe_ends_low[axis];
                if (picture > 60) {
                    const away = @abs(end - eye[axis]) / probes.spacingOf(0);
                    fastest = @max(fastest, @abs(end - was) / @max(drive[picture % 2], 0.01));
                    nearest = @min(nearest, away);
                    lacks = @max(lacks, reaches - away);
                }
                was = end;
            }
        }
        const said = "{t}, {d} and {d} metres a picture, {s}: an end goes {d:.2} times as fast as the car at most and is {d:.2} steps away at least, {d:.2} less than for who walks\n";
        const there = if (looks > 0) "forwards" else "backwards";
        say(said, .{ quality, drive[0], drive[1], there, fastest, nearest, lacks });
        errdefer std.debug.print(said, .{ quality, drive[0], drive[1], there, fastest, nearest, lacks });
        try testing.expect(fastest < 1.55);
        // The level is there a picture later, so its end lacks as much as the car goes in one, and what it is behind by while it catches up.
        try testing.expect(lacks < @max(drive[0], drive[1]) / quality.shape().spacing + 2);
    };
}

test "light_probes: who stands has all of the finest level that is there in the end, and sees none of it come" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_][2]f32{ .{ 30, 1 }, .{ 240, 1 }, .{ 25, 2 } }) |shown| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        // A film that is written out has several rounds in a picture.
        const rate = shown[0];
        probes.a_picture = @intFromFloat(shown[1]);
        probes.passes = @intFromFloat(@round(1000 / rate / shown[1]));
        const spacing = probes.spacingOf(0);
        // How many metres all of it lacks when they stop, after ten seconds and after half a minute, and how much of its light a place has more a second.
        var lacks: [3]f32 = @splat(-100);
        var comes: f32 = 0;
        for ([_]usize{ 0, 2 }) |axis| for ([_]f32{ -1, 0, 1 }) |looks| for (0..3) |third| {
            probes.looks = @splat(0);
            probes.looks[axis] = looks;
            probes.cut = true;
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            eye[axis] += @as(f32, @floatFromInt(third)) / 3 * light_probes.strides[axis] * spacing;
            for (0..10) |_| probes.follow(eye);
            for (0..@intFromFloat(4 * rate)) |_| {
                eye[axis] += 1.4 / rate;
                probes.follow(eye);
            }
            const has_to = (@as(f32, @floatFromInt(quality.shape().size[axis])) / 2 - 0.75 - light_probes.sway[axis] - 0.8) * spacing;
            var were: [100]f32 = undefined;
            const pictures: usize = @intFromFloat(30 * rate);
            for (0..pictures + 1) |picture| {
                if (picture > 0) probes.follow(eye);
                var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                probes.describe(&uniforms);
                for (&were, 0..) |*was, number| {
                    const side = (@as(f32, @floatFromInt(number)) - 50) * 0.25;
                    const there = finestThere(&uniforms, axis, eye[axis] + side);
                    // Behind their back all of it is there at once.
                    if (picture > 0 and side * looks >= 0) comes = @max(comes, @abs(there - was.*) * rate);
                    was.* = there;
                }
                const after: usize = if (picture == 0) 0 else if (picture == pictures / 3) 1 else if (picture == pictures) 2 else continue;
                // Nobody sees the end behind their back.
                for (allEnds(&uniforms, eye, axis), [2]bool{ looks <= 0, looks >= 0 }) |there, seen| if (seen) {
                    lacks[after] = @max(lacks[after], has_to - there);
                };
            }
        };
        const said = "{t}, {d} pictures a second: all of the finest level ends {d:.2} metres too near when they stop, {d:.2} ten seconds later and {d:.2} after half a minute; a place takes {d:.2} of its light a second\n";
        say(said, .{ quality, rate, lacks[0], lacks[1], lacks[2], comes });
        errdefer std.debug.print(said, .{ quality, rate, lacks[0], lacks[1], lacks[2], comes });
        try testing.expect(lacks[0] > 1);
        try testing.expect(lacks[2] < 0.01);
        try testing.expect(comes < 0.35);
    };
}

test "light_probes: whoever comes by a walk, a run, a glide or a dash and stands has as much of the finest level at every moment after it, and loses none" {
    const device = try headless.sharedDevice();
    const metres: f32 = 5;
    const Way = enum { walk, run, glide, dash };
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        const spacing = probes.spacingOf(0);
        // How much nearer all of it ends than after a walk, on a side they see, and how near it does ten seconds after they have stopped.
        var less: f32 = 0;
        var lacks: f32 = -100;
        // And how much nearer it comes again while they stand.
        var loses: f32 = 0;
        for (0..12) |turn| for ([_]f32{ -1, 1 }) |sign| for (0..4) |start| {
            // Down at a sofa and around.
            const angle = @as(f32, @floatFromInt(turn)) / 12 * std.math.tau;
            probes.looks = .{ @cos(angle) * 0.9, -0.44, @sin(angle) * 0.9 };
            var walked: [6][2][2]f32 = undefined;
            for (std.enums.values(Way)) |way| {
                probes.cut = true;
                var eye = [3]f32{ 0.3, 1.2, 0.7 };
                const from = eye[0] + @as(f32, @floatFromInt(start)) / 4 * light_probes.strides[0] * spacing;
                eye[0] = from;
                for (0..60) |_| probes.follow(eye);
                const pictures: usize = switch (way) {
                    .walk => 200,
                    .run => 38,
                    .glide => 40,
                    .dash => 6,
                };
                var gone: f32 = 0;
                for (0..pictures) |picture| {
                    // Who glides goes a quarter of what is left in every picture.
                    gone = if (picture + 1 == pictures) metres else if (way == .glide) gone + (metres - gone) / 4 else metres * @as(f32, @floatFromInt(picture + 1)) / @as(f32, @floatFromInt(pictures));
                    eye[0] = from + sign * gone;
                    probes.follow(eye);
                }
                // Ten seconds at rest; the walk is held against them every two.
                var most: [2][2]f32 = @splat(@splat(0));
                for (0..601) |picture| {
                    if (picture > 0) probes.follow(eye);
                    var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                    probes.describe(&uniforms);
                    for ([_]usize{ 0, 2 }, &most, 0..) |axis, *had, number| {
                        const has_to = (@as(f32, @floatFromInt(quality.shape().size[axis])) / 2 - 0.75 - light_probes.sway[axis] - 0.8) * spacing;
                        for (allEnds(&uniforms, eye, axis), had, [2]f32{ -1, 1 }, 0..) |end, *far, side, other| {
                            const walk = &walked[picture / 120][number][other];
                            if (way == .walk and picture % 120 == 0) walk.* = end;
                            if (probes.looks[axis] * side <= -0.5) continue;
                            loses = @max(loses, far.* - end);
                            far.* = @max(far.*, end);
                            if (picture % 120 == 0) less = @max(less, walk.* - end);
                            if (picture == 600 and probes.looks[axis] * side >= 0) lacks = @max(lacks, has_to - end);
                        }
                    }
                }
            }
        };
        const said = "{t}: whoever comes five metres by a run, a glide or a dash has the finest level {d:.2} metres less far than after a walk at most, ten seconds later all of it is {d:.2} metres too near, and {d:.2} went away while they stood\n";
        say(said, .{ quality, less, lacks, loses });
        errdefer std.debug.print(said, .{ quality, less, lacks, loses });
        try testing.expect(less < 0.25);
        try testing.expect(lacks < 0.01);
        // Over a metre went away and came again where the end that gives way took all of it along.
        try testing.expect(loses < 0.25);
    }
}

test "light_probes: who sets off loses none of the finest level where they go" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        // How much of it a place loses that lies before them on their way, at the most.
        var loses: f32 = 0;
        for ([_]usize{ 0, 2 }) |axis| for ([_]f32{ 0, 0.45, 1 }) |looks| for (0..4) |start| {
            probes.looks = @splat(0);
            probes.looks[axis] = looks;
            probes.looks[2 - axis] = @sqrt(1 - looks * looks);
            probes.cut = true;
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            eye[axis] += @as(f32, @floatFromInt(start)) / 4 * light_probes.strides[axis] * probes.spacingOf(0);
            for (0..10) |_| probes.follow(eye);
            const from = eye[axis];
            var most: [64]f32 = @splat(0);
            for (0..320) |_| {
                eye[axis] += 0.025;
                probes.follow(eye);
                var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                probes.describe(&uniforms);
                for (&most, 0..) |*had, number| {
                    const at = from + @as(f32, @floatFromInt(number)) * 0.25;
                    if (at < eye[axis]) continue;
                    const there = finestThere(&uniforms, axis, at);
                    loses = @max(loses, had.* - there);
                    had.* = @max(had.*, there);
                }
            }
        };
        say("{t}: a place before who sets off loses {d:.3} of the finest level at most\n", .{ quality, loses });
        errdefer std.debug.print("{t}: a place before who sets off loses {d:.3} of the finest level at most\n", .{ quality, loses });
        try testing.expect(loses < 0.01);
    }
}

test "light_probes: whoever walks, runs, stands and turns as it comes sees no light of the finest level jump, and has all of it in the end" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]bool{ false, true }) |slowly| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
        defer letGo(&probes, device);
        const spacing = probes.spacingOf(0);
        const size = quality.shape().size;
        // Three dozen chains of eight moves each, always the same ones. One in some dozens left the level behind who went back, stood and went back again.
        // And as many of a slow camera's, some faster and some slower than the end of the level goes for who stands.
        const slow = 0.3 * 0.8 * spacing;
        const paces: []const f32 = if (slowly) &.{ 0, slow * 0.3, slow * 0.46, slow * 0.53, slow * 0.9, slow * 1.02, slow * 1.15, slow * 2, 1.4 } else &.{ 0, 0.12, 1.4, 1.4, 5 };
        var random = std.Random.DefaultPrng.init(372);
        const any = random.random();
        // How fast a place comes in or goes out for who goes, against a walk, and how much of its light a second for who stands.
        var goes: f32 = 0;
        var stands: f32 = 0;
        // How near all of it ends on a side they see, in metres, and how much nearer than it has to once they have rested.
        var nearest: f32 = 100;
        var lacks: f32 = -100;
        // How much of it is gone, in metres, where they looked once they have looked elsewhere for a moment.
        var loses: f32 = -100;
        for (0..36) |chain| {
            const rate = ([_]f32{ 30, 60, 144 })[chain % 3];
            probes.passes = @intFromFloat(@round(1000 / rate));
            probes.cut = true;
            var eye = [3]f32{ any.float(f32) * 4, 1.2, any.float(f32) * 4 };
            var looks = any.float(f32) * std.math.tau;
            var from = eye;
            var were: [2][120]f32 = undefined;
            var saw: [3]f32 = @splat(0);
            for (0..9) |move| {
                const rests = move == 8;
                const pace: f32 = if (rests) 0 else paces[any.uintLessThan(usize, paces.len)];
                // Forwards, aside or back, more or less.
                const quarter: f32 = @floatFromInt(any.uintLessThan(u32, 4));
                const to = looks + quarter * std.math.pi / 2 + (any.float(f32) - 0.5) * 0.4;
                const long: f32 = if (slowly and pace < 1) 30 else 4;
                const seconds = if (rests) 25 else if (pace == 0) any.float(f32) * 12 else 0.2 + any.float(f32) * long;
                const turns = if (!rests and any.boolean()) (any.float(f32) - 0.5) * 6 else 0;
                for (0..@intFromFloat(seconds * rate)) |picture| {
                    eye[0] += @cos(to) * pace / rate;
                    eye[2] += @sin(to) * pace / rate;
                    looks += turns / seconds / rate;
                    probes.looks = .{ @cos(looks), 0, @sin(looks) };
                    probes.follow(eye);
                    var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                    probes.describe(&uniforms);
                    // The places that are looked at go along, once in a while.
                    const others = move + picture == 0 or @abs(eye[0] - from[0]) + @abs(eye[2] - from[2]) > 10;
                    if (others) from = eye;
                    for ([_]usize{ 0, 2 }, &were) |axis, *places| {
                        const over = @as(f32, @floatFromInt(size[axis])) / 10 * spacing;
                        for (allEnds(&uniforms, eye, axis), [2]f32{ -1, 1 }) |end, sign| {
                            if (probes.looks[axis] * sign > -0.4) nearest = @min(nearest, end);
                            if (rests and picture == @as(usize, @intFromFloat(seconds * rate)) - 1 and probes.looks[axis] * sign >= 0) {
                                const has_to = (@as(f32, @floatFromInt(size[axis])) / 2 - 0.75 - light_probes.sway[axis] - 0.8) * spacing;
                                lacks = @max(lacks, has_to - end);
                            }
                        }
                        for (places, 0..) |*was, number| {
                            const at = from[axis] + (@as(f32, @floatFromInt(number)) - 60) * 0.25;
                            const there = finestThere(&uniforms, axis, at);
                            defer was.* = there;
                            // Only what they saw in the picture before, too.
                            const side = at - eye[axis];
                            // The rules call a side seen that is a little behind, too.
                            const to_there = std.math.sign(side);
                            if (others or to_there * probes.looks[axis] <= -0.5 or to_there * saw[axis] <= -0.5) continue;
                            // Only for who stands the view's turn moves an end.
                            const may = if (probes.levels[0].stands) goesBy(@abs(turns) / seconds / rate) else 0;
                            const changes = @max(@abs(there - was.*) - may, 0) * rate;
                            // Who hardly moves sees no more than at half a metre a second.
                            if (pace == 0) stands = @max(stands, changes) else goes = @max(goes, changes * over / @max(pace, 0.5));
                        }
                    }
                    saw = probes.looks;
                }
            }
            // Two seconds of looking round, and back, two times. The first may take what somebody who comes from nowhere doesn't have, the second nothing.
            const round = (any.float(f32) - 0.5) * std.math.tau;
            const pictures: usize = @intFromFloat(2 * rate);
            for (0..2) |time| {
                var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                probes.describe(&uniforms);
                const had = [2][2]f32{ allEnds(&uniforms, eye, 0), allEnds(&uniforms, eye, 2) };
                for (0..pictures) |picture| {
                    const share = @as(f32, @floatFromInt(picture + 1)) / @as(f32, @floatFromInt(pictures));
                    const angle = looks + round * @min(4 * @min(share, 1 - share), 1);
                    probes.looks = .{ @cos(angle), 0, @sin(angle) };
                    probes.follow(eye);
                }
                probes.describe(&uniforms);
                for ([_]usize{ 0, 2 }, had) |axis, before| for (before, allEnds(&uniforms, eye, axis), [2]f32{ -1, 1 }) |was, is, sign| {
                    const nowhere = (@as(f32, @floatFromInt(size[axis])) / 2 - 0.75 - light_probes.sway[axis] - 0.8) * spacing;
                    if (probes.looks[axis] * sign > -0.4) loses = @max(loses, (if (time == 0) @min(was, nowhere) else was) - is);
                };
            }
        }
        const said = "{t}, 36 chains of {s} moves: a place changes {d:.2} times as fast as for a walk at most, and by {d:.2} of its light a second for who stands; all of the level ends {d:.2} metres away at least, and {d:.2} too near after a rest; looking round takes {d:.2} of them\n";
        const with = .{ quality, if (slowly) "slow" else "all", goes, stands, nearest, lacks, loses };
        say(said, with);
        errdefer std.debug.print(said, with);
        try testing.expect(goes < 1.55);
        try testing.expect(stands < 0.35);
        try testing.expect(nearest > 0.2);
        try testing.expect(lacks < 0.01);
        try testing.expect(loses < 0.01);
    };
}

/// How much of a place's light may change in a picture in which the view turns by so many radians: twice as much as it turns, and more where the
/// width over which the level goes out shrinks by as much meanwhile.
fn goesBy(turns: f32) f32 {
    return 2 * turns / @max(1 - 2 * turns, 0.01);
}

/// How many metres off all of the finest level ends, down an axis and up it.
fn allEnds(uniforms: *const env_uniforms.EnvUniforms, eye: [3]f32, axis: usize) [2]f32 {
    return .{ eye[axis] - uniforms.probe_ends_low[axis] - 1 / uniforms.probe_rises_low[axis], uniforms.probe_ends_high[axis] - eye[axis] - 1 / uniforms.probe_rises_high[axis] };
}

test "light_probes: no place comes into the finest level or out of it faster than somebody walks, whatever they do" {
    const device = try headless.sharedDevice();
    // Somebody goes for so long, then stands, and looks another way after so many seconds. Each of these but the first two had an end jump by one
    // to four metres in a single picture, when the level moved while surfaces still asked for what it lost.
    const Way = struct { who: []const u8, goes: [3]f32, long: f32, looks: [3]f32 = .{ 1, 0, 0 }, turns: f32 = 100, then: [3]f32 = .{ 1, 0, 0 }, again: f32 = 100 };
    const ways = [_]Way{
        .{ .who = "straight on", .goes = .{ 1.4, 0, 0 }, .long = 12 },
        .{ .who = "back", .goes = .{ -1.4, 0, 0 }, .long = 12 },
        .{ .who = "back, slowly", .goes = .{ -0.12, 0, 0 }, .long = 30 },
        .{ .who = "back at half a metre a second", .goes = .{ -0.5, 0, 0 }, .long = 10 },
        .{ .who = "aside", .goes = .{ -1.4, 0, 0 }, .long = 12, .looks = .{ 0.29, 0, 0.957 } },
        .{ .who = "aside, looking a little to there", .goes = .{ -1.4, 0, 0 }, .long = 5, .looks = .{ -0.29, 0, 0.957 } },
        .{ .who = "back a step and a half, and turns later", .goes = .{ -1.4, 0, 0 }, .long = 1.1, .turns = 3, .then = .{ 0, 0, 1 } },
        .{ .who = "back, and turns round on the way", .goes = .{ -1.4, 0, 0 }, .long = 12, .turns = 5, .then = .{ 0, 0, 1 } },
        .{ .who = "back, and turns to where they go", .goes = .{ -1.4, 0, 0 }, .long = 12, .turns = 5, .then = .{ -1, 0, 0 } },
        .{ .who = "back as fast as somebody runs", .goes = .{ -5, 0, 0 }, .long = 6 },
        .{ .who = "down on their knees", .goes = .{ 0, -0.8, 0 }, .long = 1 },
        // Their ends have gone out by then.
        .{ .who = "straight on, and again after ten seconds", .goes = .{ 1.4, 0, 0 }, .long = 4, .again = 14 },
        .{ .who = "back, and again after ten seconds", .goes = .{ -1.4, 0, 0 }, .long = 4, .again = 14 },
        .{ .who = "aside, and again after ten seconds", .goes = .{ -1.4, 0, 0 }, .long = 4, .looks = .{ 0.29, 0, 0.957 }, .again = 14 },
    };
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| for ([_]f32{ 60, 240 }) |rate| {
        var fastest: f32 = 0;
        var whose: []const u8 = "";
        for (ways) |way| {
            const pace = @sqrt(way.goes[0] * way.goes[0] + way.goes[1] * way.goes[1]);
            // How far ahead of them the level ends once they are on their way, and how far all of it reaches, in its steps.
            var reaches: [2]f32 = .{ 100, 100 };
            for (0..4) |start| {
                var probes = try LightProbes.init(allocator, device.device, device.queue, quality.shape(), false);
                defer letGo(&probes, device);
                probes.passes = @intFromFloat(@round(1000 / rate));
                var uniforms = std.mem.zeroes(env_uniforms.EnvUniforms);
                const spacing = probes.spacingOf(0);
                var eye = [3]f32{ 0.3 + @as(f32, @floatFromInt(start)) / 2 * spacing, 1.2, 0.7 };
                const from = eye;
                var were: [3][200]f32 = undefined;
                var looked = way.looks;
                const pictures: usize = @trunc((way.long + 4 + if (way.again < 100) way.again else 0) * rate);
                for (0..pictures) |picture| {
                    const seconds = @as(f32, @floatFromInt(picture)) / rate;
                    const going = seconds < way.long or seconds > way.again;
                    if (going) for (&eye, way.goes) |*at, goes| {
                        at.* += goes / rate;
                    };
                    // Half a second for the turn.
                    const turned = std.math.clamp((seconds - way.turns) * 2, 0, 1);
                    for (&probes.looks, way.looks, way.then) |*looks, first, last| looks.* = first + (last - first) * turned;
                    var by: f32 = 0;
                    for (probes.looks, looked) |is, was| by += (is - was) * (is - was);
                    by = @sqrt(by);
                    looked = probes.looks;
                    probes.follow(eye);
                    probes.describe(&uniforms);
                    for (&were, 0..) |*places, axis| for (places, 0..) |*was, number| {
                        const at = from[axis] + (@as(f32, @floatFromInt(number)) - 100) * 0.25;
                        const there = finestThere(&uniforms, axis, at);
                        // Half a picture is less than 46 degrees wide, and a wall reaches no farther aside there than the level does.
                        const seen = (at - eye[axis]) * probes.looks[axis] > 0 or @abs(probes.looks[axis]) < 0.02;
                        // Over so many steps it may go from nothing to all of it.
                        const over = if (axis == 1) 1 else @as(f32, @floatFromInt(quality.shape().size[axis])) / 10;
                        // Who stands sees no more of it than who walks, and who hardly moves no more than at half a metre a second.
                        const may = if (probes.levels[0].stands) goesBy(by) else 0;
                        const fast = @max(@abs(there - was.*) - may, 0) * rate * over * spacing / @as(f32, if (going) @max(pace, 0.5) else 1.4);
                        was.* = there;
                        if (picture == 0 or !seen or fast <= fastest) continue;
                        fastest = fast;
                        whose = way.who;
                    };
                    if (seconds > way.long - 2 and seconds < way.long) for (way.goes, 0..) |goes, axis| if (goes != 0) {
                        const end = if (goes > 0) uniforms.probe_ends_high[axis] - eye[axis] else eye[axis] - uniforms.probe_ends_low[axis];
                        const rise = if (goes > 0) uniforms.probe_rises_high[axis] else uniforms.probe_rises_low[axis];
                        reaches = .{ @min(reaches[0], end / spacing), @min(reaches[1], (end - 1 / rise) / spacing) };
                    };
                }
            }
            say("{t}, {d} pictures a second, {s}: where they go the finest level ends {d:.2} steps away at least, all of it {d:.2}\n", .{ quality, rate, way.who, reaches[0], reaches[1] });
        }
        say("{t}, {d} pictures a second: the light of a level takes over {d:.2} times as fast as somebody walks at most, for who goes {s}\n", .{ quality, rate, fastest, whose });
        try testing.expect(fastest < 1.55);
    };
}

test "light_probes: who comes in from a level's rim learns again, and nobody else" {
    const device = try headless.sharedDevice();
    for ([_]light_probes.Quality{ .low, .medium, .high }) |quality| {
        const shape = quality.shape();
        for (0..3) |axis| for ([_]f32{ -1, 1 }) |way| {
            var probes = try LightProbes.init(allocator, device.device, device.queue, shape, false);
            defer probes.deinit();
            var eye = [3]f32{ 0.3, 1.2, 0.7 };
            probes.follow(eye);
            const each = probes.pairs.len / shape.levels;
            for (0..40) |_| {
                for (probes.pairs) |*pair| pair.rounds = light_probes.all_rounds;
                const before = probes.levels;
                eye[axis] += way * shape.spacing * 0.7;
                probes.follow(eye);
                for (0..shape.levels) |level| {
                    var fresh: usize = 0;
                    var again: usize = 0;
                    for (probes.pairs[level * each ..][0..each]) |pair| {
                        fresh += @intFromBool(pair.rounds == 0);
                        again += @intFromBool(pair.rounds != 0 and pair.rounds < light_probes.all_rounds);
                    }
                    // As many slabs of probes are new as the level went on by, and as many have come in behind them. ⚠ The finest one may
                    // catch up by two steps in a picture: it waits for its end on the side somebody sees.
                    const steps = @abs(probes.levels[level].low[axis] - before[level].low[axis]);
                    const slabs = each / shape.size[axis] * steps;
                    try testing.expectEqual(slabs, fresh);
                    try testing.expectEqual(slabs, again);
                    try testing.expect(steps <= @as(u32, @intFromFloat(light_probes.strides[axis])) * @as(u32, if (level == 0) 2 else 1));
                }
            }
        };
    }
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
        probes.cut = true;
        try learnAll(&stage, &probes, eye);
        const step = probes.groups_traced - whole;
        try testing.expect(step > 0 and step < whole / 5);
    }
}

test "light_probes: a wall that came just before the origin moved keeps the light out as anywhere" {
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // A software card follows so many rays for minutes. There it is seen who hears of the wall, and not how dark it gets.
    const whole = !device.software;
    var dark: [2]f64 = undefined;
    var boxes: [2][3]f32 = undefined;
    for (&dark, &boxes, [_][3]f64{ .{ 0, 0, 0 }, .{ -1000, 0, 1500 } }) |*light, *corner, by| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        // A room that is open towards +z.
        try stage.stand(.{ -30, -0.4, -30 }, .{ 30, 0, 30 }, grey);
        try stage.stand(.{ -3, 3, -3 }, .{ 3, 3.2, 3 }, grey);
        try stage.stand(.{ -3.2, 0, -3 }, .{ -3, 3.2, 3 }, grey);
        try stage.stand(.{ 3, 0, -3 }, .{ 3.2, 3.2, 3 }, grey);
        try stage.stand(.{ -3.2, 0, -3.2 }, .{ 3.2, 3.2, -3 }, grey);
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 2, .spacing = 1, .groups = 256 }, false);
        defer probes.deinit();
        probes.matte = true;
        var eye = [3]f32{ 0, 1.5, 0 };
        var target = [3]f32{ 0, 0.8, 2.9 };
        if (whole) try learnAll(&stage, &probes, eye) else {
            probes.follow(eye);
            probes.describe(&stage.uniforms);
            try stage.upload();
            try probes.update(stage.inputs());
        }
        // It is closed.
        const wall = trace_bvh.Box{ .min = .{ -3.2, 0, 3 }, .max = .{ 3.2, 3.2, 3.2 } };
        try stage.stand(wall.min, wall.max, grey);
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = wall, .size = 6.4, .shape = true }});
        // One picture later the world's origin is somewhere else.
        try probes.update(stage.inputs());
        if (by[0] != 0) {
            stage.scene.shiftOrigin(by);
            try stage.scene.commit();
            probes.shiftOrigin(by);
        }
        for (&eye, &target, by) |*from, *to, metres| {
            from.* += @floatCast(metres);
            to.* += @floatCast(metres);
        }
        // Where the pairs that were told of it take it to be now, in metres.
        corner.* = for (probes.pairs[0 .. probes.pairs.len / 2]) |pair| {
            if (!(pair.changed.min[0] < pair.changed.max[0])) continue;
            var at: [3]f32 = undefined;
            for (&at, pair.changed.min, probes.origin, light_probes.shift, by) |*lane, steps, origin, shift, metres| lane.* = (steps + shift) * probes.spacingOf(0) + origin - @as(f32, @floatCast(metres));
            break at;
        } else return error.NobodyHeard;
        if (!whole) continue;
        try learnAll(&stage, &probes, eye);
        const seen = try probeLook(&stage, &probes, eye, target, 1.3, 32);
        defer allocator.free(seen);
        var sum: f64 = 0;
        for (seen) |pixel| sum += pixel[1];
        light.* = sum / @as(f64, @floatFromInt(seen.len));
    }
    for (boxes[0], boxes[1]) |one, other| try testing.expectApproxEqAbs(one, other, 0.01);
    if (whole) try testing.expect(dark[1] < dark[0] * 1.5 + 0.002);
}

test "light_probes: what came or went just before the origin moved lights the place as anywhere" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // A block that is gone, or that came, in a yard: its rim, and the ground where it stood.
    for ([_]bool{ true, false }) |goes| {
        var looks: [3][][4]f32 = undefined;
        for (&looks, [_][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ -1000, 0, 1500 } }, 0..) |*look, by, number| {
            var stage = try Stage.init();
            defer stage.deinit();
            try stage.lightUp(1);
            try stage.stand(.{ -30, -0.4, -30 }, .{ 30, 0, 30 }, grey);
            // The first of the three is what is right: it never saw anything else.
            const there = if (number == 0) !goes else goes;
            const block = trace_bvh.Box{ .min = .{ -2, 0, -2 }, .max = .{ 2, 2.6, 2 } };
            if (there) try stage.stand(block.min, block.max, grey);
            const id: trace_scene.InstanceId = 1;
            try stage.scene.commit();
            var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 2, .spacing = 1, .groups = 256 }, false);
            defer probes.deinit();
            probes.matte = true;
            var eye = [3]f32{ 3.5, 2.2, 3.5 };
            var target = [3]f32{ 0, 0.4, 0 };
            try learnAll(&stage, &probes, eye);
            if (number > 0) {
                if (goes) stage.scene.remove(id) else try stage.stand(block.min, block.max, grey);
                try stage.scene.commit();
                _ = probes.disturb(&.{.{ .box = block, .size = 4, .shape = true }});
                try probes.update(stage.inputs());
                if (by[0] != 0) {
                    stage.scene.shiftOrigin(by);
                    try stage.scene.commit();
                    probes.shiftOrigin(by);
                }
                for (&eye, &target, by) |*from, *to, metres| {
                    from.* += @floatCast(metres);
                    to.* += @floatCast(metres);
                }
                try learnAll(&stage, &probes, eye);
            }
            look.* = try probeLook(&stage, &probes, eye, target, 1.2, 48);
        }
        defer for (looks) |look| allocator.free(look);
        var off: [2]f64 = .{ 0, 0 };
        var worst: [2]f64 = .{ 0, 0 };
        var whole: f64 = 0;
        for (looks[0], looks[1], looks[2]) |right, stayed, moved| {
            whole += right[1];
            for (&off, &worst, [_][4]f32{ stayed, moved }) |*sum, *most, now| {
                sum.* += @abs(now[1] - right[1]);
                most.* = @max(most.*, @abs(now[1] - right[1]));
            }
        }
        try testing.expect(off[1] < off[0] * 1.5 + 0.01 * whole and worst[1] < 3 * worst[0] + 0.03);
    }
}

/// How the light comes in through something that swings for `length` pictures, `by` being where the
/// world's origin goes while it does.
const Swung = struct {
    /// Pictures in which nothing new was shown.
    waited: usize = 0,
    /// How much of its light is there in the first picture that shows some, and eight later.
    come: [2]f32 = .{ 0, 0 },
};

fn swingOpen(stage: *Stage, probes: *LightProbes, length: usize, by: [3]f64) !Swung {
    const narrow = 0.5;
    const side = 16;
    var eye = [3]f32{ 0, 1, 2 };
    var target = [3]f32{ 0, 0.3, -2 };
    var box = trace_bvh.Box{ .min = .{ -4, 0, -4 }, .max = .{ 4, 2, 4 } };
    try stage.lightUp(4);
    probes.forget();
    try learnAll(stage, probes, eye);
    const after = try probeLook(stage, probes, eye, target, narrow, side);
    defer allocator.free(after);
    try stage.lightUp(1);
    probes.forget();
    try learnAll(stage, probes, eye);
    const before = try probeLook(stage, probes, eye, target, narrow, side);
    defer allocator.free(before);
    var swung = Swung{};
    var shown: ?usize = null;
    for (0..length + 40) |at| {
        if (at == 4 and by[0] != 0) {
            stage.scene.shiftOrigin(by);
            try stage.scene.commit();
            probes.shiftOrigin(by);
            for ([_]*[3]f32{ &eye, &target, &box.min, &box.max }) |place| for (place, by) |*lane, metres| {
                lane.* += @floatCast(metres);
            };
            probes.follow(eye);
            probes.describe(&stage.uniforms);
            try stage.upload();
        }
        if (at < length) try stage.lightUp(1 + 3 * @as(f32, @floatFromInt(at + 1)) / @as(f32, @floatFromInt(length)));
        // It began, it goes on, and some pictures later the scene says that it stands.
        const change = [_]light_probes.Disturbance{.{ .box = box, .size = 8, .shape = at == 0 or at == length + 9 }};
        const changes = change[0..@intFromBool(at < length or at == length + 9)];
        _ = probes.disturb(changes);
        probes.followSwing(changes);
        try probes.update(stage.inputs());
        swung.waited += @intFromBool(probes.held > 0);
        const look = try probeLook(stage, probes, eye, target, narrow, side);
        defer allocator.free(look);
        var sums = [3]f32{ 0, 0, 0 };
        for (look, before, after) |now, old, new| {
            for (&sums, [_]f32{ now[1], old[1], new[1] }) |*sum, light| sum.* += light;
        }
        const come = (sums[0] - sums[1]) / (sums[2] - sums[1]);
        if (shown == null and come > 0.01) shown = at;
        if (shown) |first| {
            if (at == first) swung.come[0] = come;
            if (at == first + 8) swung.come[1] = come;
        }
    }
    say("a swing of {d}, the origin {d} m farther on: the light waited {d}, first seen in picture {?d}, {d:.3} of it at once and {d:.3} soon\n", .{ length, by[0], swung.waited, shown, swung.come[0], swung.come[1] });
    return swung;
}

test "light_probes: the light waits as long for a door when the world's origin moves under it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    const stays = try swingOpen(&stage, &probes, 12, .{ 0, 0, 0 });
    const moves = try swingOpen(&stage, &probes, 12, .{ -1000, 0, 1500 });
    try testing.expectEqual(stays.waited, moves.waited);
}

test "light_probes: a door that swung in the last level keeps no light back in the next" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1, 2 });
    const door = [_]light_probes.Disturbance{.{ .box = .{ .min = .{ 0, 0, -1 }, .max = .{ 0.9, 2, -0.94 } }, .size = 2, .shape = true }};
    _ = probes.disturb(&door);
    probes.followSwing(&door);
    try probes.update(stage.inputs());
    try testing.expect(probes.held > 0);
    probes.forget();
    probes.follow(.{ 0, 1, 2 });
    for (0..2 * light_probes.longest_swing) |_| {
        probes.followSwing(&.{});
        try probes.update(stage.inputs());
        try testing.expectEqual(@as(u32, 0), probes.held);
    }
}

/// All a probe is known by (`ProbePlace` in light_probe_update.wgsl).
const Place = extern struct {
    offset: [3]f32,
    sights: f32,
    color: [3]f32,
    age: f32,
    way: [3]f32,
    leaves: f32,
    drift_color: [3]f32,
    began: f32,
    drift_way: [3]f32,
    elsewhere: f32,
    lean: [3]f32,
    part: f32,
    varies: [4]f32,
    old_color: [3]f32,
    old_age: f32,
    old_way: [3]f32,
    says: f32,
    old_varies: [4]f32,
    shown: [3]f32,
    covered: f32,

    comptime {
        std.debug.assert(@sizeOf(Place) == light_probes.place_bytes);
    }
};

/// Every probe of the finest level, as it is kept. Freed by the caller.
pub fn placesOf(probes: *const LightProbes) ![]Place {
    const size = probes.shape.size;
    return support.readBuffer(allocator, Place, try headless.sharedDevice(), probes.places, size[0] * size[1] * size[2]);
}

/// Where the one at `index` among them stands, `offset` steps from its place in the grid.
pub fn standsAt(probes: *const LightProbes, index: usize, offset: [3]f32) [3]f32 {
    const size = probes.shape.size;
    const slot = [3]usize{ index % size[0], index / size[0] % size[1], index / size[0] / size[1] };
    var stands: [3]f32 = undefined;
    for (&stands, slot, size, probes.levels[0].low, offset, light_probes.shift, probes.origin) |*at, one, side, low, off, shift, origin| {
        const first: f32 = @floatFromInt(low + @mod(@as(i32, @intCast(one)) - low, @as(i32, @intCast(side))));
        at.* = (first + shift + off) * probes.spacingOf(0) + origin;
    }
    return stands;
}

/// The place of probe `number` of the finest level among them.
fn placeOf(probes: *const LightProbes, number: [3]i32) usize {
    const size = probes.shape.size;
    var slot: [3]usize = undefined;
    for (&slot, number, size) |*at, one, side| at.* = @intCast(@mod(one, @as(i32, @intCast(side))));
    return slot[0] + size[0] * (slot[1] + size[1] * slot[2]);
}

/// How near things are to probe `number` of the finest level as surfaces are told, for the ways of
/// its little picture. Freed by the caller.
fn reachOf(probes: *const LightProbes, number: [3]i32) ![]f32 {
    return toldOf(probes, number, 0);
}

/// How far off each of those may be, as a part of it. Freed by the caller.
fn doubtsOf(probes: *const LightProbes, number: [3]i32, reach: []const f32) ![]f32 {
    const doubts = try toldOf(probes, number, 1);
    for (doubts, reach) |*doubt, near| doubt.* = @sqrt(@max(doubt.*, 0)) / @max(near, 1.0e-3);
    return doubts;
}

fn toldOf(probes: *const LightProbes, number: [3]i32, lane: usize) ![]f32 {
    const device = try headless.sharedDevice();
    const sides = probes.shape.texels();
    const bytes = try headless.readbackTexture(allocator, device.instance, device.device, device.queue, probes.texture, sides[0], sides[1], 8);
    defer allocator.free(bytes);
    const size = probes.shape.size;
    const at = placeOf(probes, number);
    const slot = [3]usize{ at % size[0], at / size[0] % size[1], at / size[0] / size[1] };
    const wide = 15;
    // They are the last rows of the texture, as many for each row of probes.
    const top = sides[1] - size[2] * probes.shape.levels * wide + slot[2] * wide;
    const left = (slot[0] / 2 + size[0] / 2 * slot[1]) * wide;
    const out = try allocator.alloc(f32, wide * wide);
    const halves = std.mem.bytesAsSlice(f16, bytes);
    for (out, 0..) |*told, index| told.* = halves[((top + index / wide) * sides[0] + left + index % wide) * 4 + 2 * (slot[0] % 2) + lane];
    return out;
}

test "light_probes: one that has to go elsewhere slides there, and is there at once where something large lets light in" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    // What stood around it is gone, and it goes back to its own place from on top of that: a crate,
    // and something as large as a gate.
    for ([_]bool{ false, true }) |opens| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, grey);
        const sides: [3]f32 = if (opens) .{ 4, 0.62, 3 } else .{ 0.9, 0.62, 0.9 };
        const box = trace_bvh.Box{ .min = .{ 0, 0, 0 }, .max = sides };
        const matrix = zm.mul(zm.scaling(sides[0], sides[1], sides[2]), zm.translation(sides[0] / 2, sides[1] / 2, sides[2] / 2));
        const thing = try stage.scene.place(stage.box, matrix, grey);
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
        defer probes.deinit();
        probes.matte = true;
        try learnAll(&stage, &probes, .{ 0, 1, 0 });
        stage.scene.remove(thing);
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = box, .size = sides[0], .shape = true, .news = true }});

        // The one in it, and one beside the crate that always stood where it does.
        const inside = placeOf(&probes, .{ 0, 0, 0 });
        var was = (try firstOf(&probes, inside));
        var reach = try reachOf(&probes, .{ 1, 0, 0 });
        defer allocator.free(reach);
        const before = was;
        var widest: f32 = 0;
        var nearer: f32 = 0;
        var late: usize = 0;
        for (0..90) |_| {
            try probes.update(stage.inputs());
            const now = try firstOf(&probes, inside);
            widest = @max(widest, apartOf(now.shown, was.shown));
            if (apartOf(now.offset, before.offset) > 0.2) late += @intFromBool(apartOf(now.shown, now.offset) > 0.05);
            was = now;
            const next = try reachOf(&probes, .{ 1, 0, 0 });
            for (next, reach) |one, other| nearer = @max(nearer, @abs(one - other));
            allocator.free(reach);
            reach = next;
        }
        say("goes elsewhere, opens {}: {any} to {any}; shown {d:.3} at most in a picture, late for {d}; what is near {d:.3}\n", .{ opens, before.offset, was.offset, widest, late, nearer });
        try testing.expect(apartOf(was.offset, before.offset) > 0.3);
        try testing.expect(apartOf(was.shown, was.offset) < 0.05);
        if (opens) try testing.expectEqual(@as(usize, 0), late) else {
            try testing.expect(widest < 0.1);
            try testing.expect(nearer < 0.6);
        }
    }
}

test "light_probes: distances slide where a door came to a stop or a probe goes back to its place, and leap where a wall is there at once" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    const Case = struct { name: []const u8, box: trace_bvh.Box, kerb: bool = false, stops: bool = false, slides: bool = true };
    const gate = trace_bvh.Box{ .min = .{ 0.9, 0, -2 }, .max = .{ 1, 3, 2 } };
    for ([_]Case{
        // From on top of it the probe saw past the kerb.
        .{ .name = "a crate it stood on is gone", .box = .{ .min = .{ 0, 0, 0 }, .max = .{ 0.55, 0.62, 0.9 } }, .kerb = true },
        .{ .name = "a gate has slid shut", .box = gate, .stops = true },
        .{ .name = "a gate is there at once", .box = gate, .slides = false },
    }) |case| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, grey);
        if (case.kerb) try stage.stand(.{ 0.57, 0, -3 }, .{ 0.67, 0.55, 3 }, grey);
        var sides: [3]f32 = undefined;
        var middle: [3]f32 = undefined;
        for (&sides, &middle, case.box.min, case.box.max) |*side, *between, low, high| {
            side.* = high - low;
            between.* = (low + high) / 2;
        }
        const matrix = zm.mul(zm.scaling(sides[0], sides[1], sides[2]), zm.translation(middle[0], middle[1], middle[2]));
        const crate = if (case.kerb) try stage.scene.place(stage.box, matrix, grey) else null;
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
        defer probes.deinit();
        probes.matte = true;
        try learnAll(&stage, &probes, .{ 0, 1, 0 });
        if (crate) |thing| stage.scene.remove(thing) else _ = try stage.scene.place(stage.box, matrix, grey);
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = case.box, .size = @max(sides[0], sides[2]), .shape = true, .stops = case.stops, .news = !case.stops }});

        var reach = try reachOf(&probes, .{ 0, 0, 0 });
        defer allocator.free(reach);
        const first = try allocator.dupe(f32, reach);
        defer allocator.free(first);
        const sure = try doubtsOf(&probes, .{ 0, 0, 0 }, reach);
        defer allocator.free(sure);
        const doubted = try allocator.alloc(f32, reach.len);
        defer allocator.free(doubted);
        @memset(doubted, 0);
        // All directions together: each by itself may go farther, whenever a ray meets something there.
        var most: f32 = 0;
        for (0..150) |round| {
            try probes.update(stage.inputs());
            const next = try reachOf(&probes, .{ 0, 0, 0 });
            var moved: f32 = 0;
            for (next, reach) |one, other| moved += farOff(one, other);
            most = @max(most, moved);
            allocator.free(reach);
            reach = next;
            if (round >= 30) continue;
            const doubts = try doubtsOf(&probes, .{ 0, 0, 0 }, reach);
            defer allocator.free(doubts);
            for (doubted, doubts) |*greatest, now| greatest.* = @max(greatest.*, now);
        }
        // How much it doubts one on the way there, at most, that it was sure of and is again: at the gate's edge it never is.
        const again = try doubtsOf(&probes, .{ 0, 0, 0 }, reach);
        defer allocator.free(again);
        var worst: f32 = 0;
        for (doubted, sure, again) |greatest, before, after| {
            if (@max(before, after) < 0.2) worst = @max(worst, greatest);
        }
        var all: f32 = 0;
        for (reach, first) |one, other| all += farOff(one, other);
        say("distances, {s}: {d:.2} of {d:.1} steps in one picture at most, {d:.3} of the way; {d:.2} of it in doubt\n", .{ case.name, most, all, most / all, worst });
        try testing.expect(all > 1);
        try testing.expect(if (case.slides) most < 0.15 * all else most > 0.2 * all);
        // With more, one that is at another place would doubt all it sees at once: a dark spot beside a leaf's foot.
        if (case.kerb) try testing.expect(worst < 0.4);
    }
}

/// How many steps lie between two distances that are kept as how near they are. Beyond a step it doesn't matter.
fn farOff(one: f32, other: f32) f32 {
    return @abs(1 / @max(one, 1) - 1 / @max(other, 1));
}

fn firstOf(probes: *const LightProbes, index: usize) !Place {
    const all = try placesOf(probes);
    defer allocator.free(all);
    return all[index];
}

fn apartOf(one: [3]f32, other: [3]f32) f32 {
    var sum: f32 = 0;
    for (one, other) |left, right| sum += (left - right) * (left - right);
    return @sqrt(sum);
}

test "light_probes: one far enough from what is another shape loses no round to it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const grey = matte(.{ 0.5, 0.5, 0.5 });
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    // The probes at 0.4 are in the floor and stand on top of it: none can stand at its own point.
    try stage.stand(.{ -60, -0.4, -60 }, .{ 60, 0.6, 60 }, grey);
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1.5, 0 });
    const box = trace_bvh.Box{ .min = .{ 0.68, 0.6, 0.68 }, .max = .{ 1.08, 1.6, 1.08 } };
    try stage.stand(box.min, box.max, grey);
    try stage.scene.commit();
    _ = probes.disturb(&.{.{ .box = box, .size = 1, .shape = true }});
    var lost: usize = 0;
    var near: usize = 0;
    for (0..3) |_| {
        try probes.update(stage.inputs());
        const all = try placesOf(&probes);
        defer allocator.free(all);
        for ([_]i32{ -2, -1, 0, 1, 2, 3 }) |x| for ([_]i32{ -2, -1, 0, 1, 2, 3 }) |z| {
            const beside = x >= 0 and x <= 1 and z >= 0 and z <= 1;
            const place = all[placeOf(&probes, .{ x, 0, z })];
            if (beside) near += @intFromBool(place.elsewhere != 0) else lost += @intFromBool(place.elsewhere != 0);
        };
    }
    say("another shape: {d} rounds lost far from it, {d} beside it\n", .{ lost, near });
    try testing.expectEqual(@as(usize, 0), lost);
}

test "light_probes: somebody dark who walks past a probe takes neither its light nor its say" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, matte(.{ 0.5, 0.5, 0.5 }));
    // A wall a hand's breadth beside a row of probes, and who walks along on their other side.
    try stage.stand(.{ -0.2, 0, -6 }, .{ 0.17, 3, 6 }, matte(.{ 0.5, 0.5, 0.5 }));
    const size = zm.scaling(0.4, 1.8, 0.8);
    const walker = try stage.scene.place(stage.box, zm.mul(size, zm.translation(0.72, 0.9, 30)), matte(.{ 0, 0, 0 }));
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1, 0 });
    const index = placeOf(&probes, .{ 0, 1, 0 });
    const before = try firstOf(&probes, index);
    // Rays hear of what moves where a scene is built beside the frames.
    stage.scene.options.background = true;
    var least: f32 = 2;
    var says: f32 = 2;
    for (0..30) |step| {
        const at = 0.38 + 0.1 * @sin(@as(f32, @floatFromInt(step)) * 0.5);
        stage.scene.move(walker, zm.mul(size, zm.translation(0.72, 0.9, at)));
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = .{ .min = .{ 0.52, 0, at - 0.4 }, .max = .{ 0.92, 1.8, at + 0.4 } }, .size = 1.8, .shape = step == 0, .usual = true }});
        try probes.update(stage.inputs());
        const now = try firstOf(&probes, index);
        least = @min(least, now.color[1] / before.color[1]);
        says = @min(says, now.says / before.says);
    }
    say("walks past: {d:.3} of the light is left, and {d:.3} of what it says\n", .{ least, says });
    try testing.expect(least > 0.55);
    try testing.expect(says > 0.95);
}

test "light_probes: a crate that is pushed slowly over a probe leaves it as it was" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, matte(.{ 0.5, 0.5, 0.5 }));
    // As tall as somebody, so that it goes over a whole probe, and dark.
    const size = zm.scaling(1.2, 1.8, 1.2);
    const crate = try stage.scene.place(stage.box, zm.mul(size, zm.translation(-1.4, 0.95, 0.38)), matte(.{ 0.05, 0.05, 0.05 }));
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1, 0 });
    const index = placeOf(&probes, .{ 0, 1, 0 });
    const before = try firstOf(&probes, index);
    // Rays hear of what moves where a scene is built beside the frames.
    stage.scene.options.background = true;
    var least: f32 = 2;
    var says: f32 = 2;
    var strayed: f32 = 0;
    // Half a metre a second: it is over the probe for more than two. It stood there from the start, and that it sets
    // off is news.
    for (1..420) |step| {
        const at = -1.4 + 0.0085 * @as(f32, @floatFromInt(step));
        stage.scene.move(crate, zm.mul(size, zm.translation(at, 0.95, 0.38)));
        try stage.scene.commit();
        _ = probes.disturb(&.{.{ .box = .{ .min = .{ at - 0.6, 0.05, -0.22 }, .max = .{ at + 0.6, 1.85, 0.98 } }, .size = 1.8, .shape = step == 1, .news = step == 1, .usual = true, .body = true }});
        try probes.update(stage.inputs());
        const now = try firstOf(&probes, index);
        least = @min(least, now.color[1] / before.color[1]);
        says = @min(says, now.says / before.says);
        strayed = @max(strayed, apartOf(now.offset, before.offset));
    }
    say("pushed over: {d:.3} of the light is left, {d:.3} of what it says, {d:.3} steps from its place\n", .{ least, says, strayed });
    try testing.expect(least > 0.7);
    try testing.expect(says > 0.95);
    try testing.expect(strayed < 0.05);
}

test "light_probes: a shut room under an open sky is dark to the last of its probes" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    const white = matte(.{ 0.86, 0.84, 0.8 });
    // Walls, a floor and a roof 12 cm thick, which is next to nothing beside the metre between two probes: close
    // under the roof none indoors is sure of the wall, and the one above seems to see it past the roof's edge.
    try stage.stand(.{ -0.12, -0.12, -0.12 }, .{ 4.12, 0, 4.12 }, white);
    try stage.stand(.{ -0.12, 2.6, -0.12 }, .{ 4.12, 2.72, 4.12 }, white);
    try stage.stand(.{ -0.12, 0, -0.12 }, .{ 0, 2.6, 4.12 }, white);
    try stage.stand(.{ 4, 0, -0.12 }, .{ 4.12, 2.6, 4.12 }, white);
    try stage.stand(.{ 0, 0, -0.12 }, .{ 4, 2.6, 0 }, white);
    try stage.stand(.{ 0, 0, 4 }, .{ 4, 2.6, 4.12 }, white);
    // A pipe in the corner, and a skirting board.
    try stage.stand(.{ 3.89, 0, 0.05 }, .{ 3.95, 2.6, 0.11 }, white);
    try stage.stand(.{ 0, 0, 0 }, .{ 4, 0.12, 0.02 }, white);
    try stage.lightUp(1);
    try stage.scene.commit();
    var worst: f32 = 0;
    var mean: f32 = 0;
    // One ray in thousands that is told of the day is enough: eight times, from other rounds on.
    for (seeds) |start| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, light_probes.Quality.low.shape(), false);
        defer probes.deinit();
        probes.follow(.{ 2, 1.3, 2 });
        for (probes.pairs) |*pair| pair.turn = start;
        try learnAll(&stage, &probes, .{ 2, 1.3, 2 });
        const all = try placesOf(&probes);
        defer allocator.free(all);
        var known: usize = 0;
        var brightest: f32 = 0;
        var light: f32 = 0;
        for ([_]i32{ 0, 1, 2, 3 }) |x| for ([_]i32{ 0, 1, 2 }) |y| for ([_]i32{ 0, 1, 2, 3 }) |z| {
            const place = all[placeOf(&probes, .{ x, y, z })];
            if (place.sights <= 0) continue;
            known += 1;
            brightest = @max(brightest, place.color[1]);
            light += place.color[1];
        };
        const outside = all[placeOf(&probes, .{ 1, 3, 1 })].color[1];
        say("a shut room from round {d} on: {d} probes, {d:.6} the brightest, {d:.3} on the roof\n", .{ start, known, brightest, outside });
        try testing.expectEqual(@as(usize, 48), known);
        try testing.expect(outside > 0.3);
        worst = @max(worst, brightest / outside);
        mean += light / outside / (seeds.len * 48);
    }
    say("a shut room: {d:.6} on average, {d:.6} the brightest\n", .{ mean, worst });
    // A ten thousandth of the day is 3 of 255 in a picture that is exposed for a dark room. It had four of them.
    // Where such a ray has just come it is more for a while.
    try testing.expect(mean < 1.0e-4);
    try testing.expect(worst < 4.0e-3);
}

/// A closed white room of 6 x 4 metres, and what hangs under its ceiling is all the light there is: a tube, which
/// few of a round's rays meet, or a much smaller one, and a panel beside it.
fn hangLights(stage: *Stage, long: f32, glow: f32, panel: bool) !void {
    const white = matte(.{ 0.8, 0.8, 0.8 });
    try stage.stand(.{ -3.2, -0.2, -2.2 }, .{ 3.2, 0, 2.2 }, white);
    try stage.stand(.{ -3.2, 2.5, -2.2 }, .{ 3.2, 2.7, 2.2 }, white);
    try stage.stand(.{ -3.2, 0, -2.2 }, .{ -3, 2.5, 2.2 }, white);
    try stage.stand(.{ 3, 0, -2.2 }, .{ 3.2, 2.5, 2.2 }, white);
    try stage.stand(.{ -3, 0, -2.2 }, .{ 3, 2.5, -2 }, white);
    try stage.stand(.{ -3, 0, 2 }, .{ 3, 2.5, 2.2 }, white);
    try stage.stand(.{ -long / 2, 2.44, -0.06 }, .{ long / 2, 2.48, 0.06 }, .{ .base = .{ 0, 0, 0 }, .roughness = 1, .glow = @splat(glow) });
    if (panel) try stage.stand(.{ 1, 2.44, -1 }, .{ 2.5, 2.48, 1 }, .{ .base = .{ 0, 0, 0 }, .roughness = 1, .glow = @splat(2) });
    try stage.scene.commit();
}

/// Rounds to start at, for a test that has to hold whatever its rays meet by chance.
const seeds = [_]u16{ 0, 331, 662, 993, 1324, 1655, 1986, 2317 };

/// The probes of that room.
const hung = numbers: {
    var all: [45][3]i32 = undefined;
    for (&all, 0..) |*number, at| number.* = .{ @as(i32, @intCast(at % 5)) - 2, @intCast(at / 5 % 3), @as(i32, @intCast(at / 15)) - 1 };
    break :numbers all;
};

/// What the probes of the finest level show of their light, the green of it on average, in the order of `placesOf`.
/// Freed by the caller.
fn shownOf(probes: *const LightProbes) ![]f32 {
    const device = try headless.sharedDevice();
    const sides = probes.shape.texels();
    const bytes = try headless.readbackTexture(allocator, device.instance, device.device, device.queue, probes.texture, sides[0], sides[1], 8);
    defer allocator.free(bytes);
    const halves = std.mem.bytesAsSlice(f16, bytes);
    const size = probes.shape.size;
    const row = size[0] * size[1];
    const out = try allocator.alloc(f32, row * size[2]);
    // Right of the ambient's table is where they stand, and right of that their light.
    for (out, 0..) |*light, at| light.* = halves[(at / row * sides[0] + environment_maps.brdf_lut_size + row + at % row) * 4 + 1];
    return out;
}

/// The light that is right, the green of it: the mean of what stills from all the `seeds` on know, in the order of
/// `placesOf`. One alone is up to a twentieth off by chance. Freed by the caller.
fn rightLight(stage: *Stage) ![]f32 {
    const device = try headless.sharedDevice();
    var still = try LightProbes.init(allocator, device.device, device.queue, few_rays, true);
    defer still.deinit();
    const right = try allocator.alloc(f32, few_rays.size[0] * few_rays.size[1] * few_rays.size[2]);
    errdefer allocator.free(right);
    @memset(right, 0);
    for (seeds) |turned| {
        still.forget();
        still.follow(.{ 0, 1.2, 0 });
        for (still.pairs) |*pair| pair.turn = turned;
        try learnAll(stage, &still, .{ 0, 1.2, 0 });
        const all = try placesOf(&still);
        defer allocator.free(all);
        for (right, all) |*mean, place| mean.* += place.color[1] / seeds.len;
    }
    return right;
}

const rounding_source = light_probes.shader ++
    \\
    \\@group(0) @binding(20) var<storage, read_write> rounded: array<vec4<f32>>;
    \\@compute @workgroup_size(64)
    \\fn cs_round(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    // A half float, one between two of them, a negative one and one of the smallest.
    \\    let bits = ((113u + id.x % 29u) << 23u) | ((probe_hash(id.x) & 1023u) << 13u);
    \\    let value = vec4<f32>(bitcast<vec3<f32>>(vec3<u32>(bits, bits | 4096u, bits | 0x80000000u)), f32(id.x % 1024u) * 5.9604644775390625e-8);
    \\    rounded[id.x * 2u] = value;
    \\    rounded[id.x * 2u + 1u] = probe_rounded(value, probe_hash(id.x + 7919u));
    \\}
;

test "light_probes: what is kept is a half float to its last bit, or a graphics card rounds it down once more" {
    const device = try headless.sharedDevice();
    const count = 4096;
    var pipeline = compute.ComputePipeline.init(device.device, "probe_round", rounding_source, "cs_round", &.{compute.storageBufferEntry(20, false)});
    defer pipeline.deinit();
    const storage = compute.createStorageBuffer(device.device, "probe_round", count * 32);
    defer wgpu.wgpuBufferRelease(storage);
    const readback = compute.createReadbackBuffer(device.device, "probe_round", count * 32);
    defer wgpu.wgpuBufferRelease(readback);
    const group = pipeline.createBindGroup(&.{compute.bufferBindGroupEntry(20, storage, count * 32)});
    defer wgpu.wgpuBindGroupRelease(group);
    compute.ComputePass.dispatchAndCopy(device.device, device.queue, &pipeline, group, count / 64, 1, 1, storage, readback, count * 32);
    const mapped = compute.mapBufferSync(device.instance, readback, count * 32) orelse return error.NotMapped;
    defer wgpu.wgpuBufferUnmap(readback);
    const pairs = std.mem.bytesAsSlice([2][4]f32, @as([]align(4) const u8, @alignCast(mapped[0 .. count * 32])));
    var up: usize = 0;
    for (pairs, 0..) |pair, index| {
        const value, const kept = pair;
        errdefer std.debug.print("number {d}: of {any} it keeps {any}\n", .{ index, value, kept });
        // What is one already stays as it is, or a light at rest would go down for ever.
        for ([_]usize{ 0, 2, 3 }) |lane| try testing.expectEqual(value[lane], kept[lane]);
        try testing.expectEqual(kept[1], @as(f32, @as(f16, @floatCast(kept[1]))));
        try testing.expect(@abs(kept[1] - value[1]) == value[1] - value[0]);
        up += @intFromBool(kept[1] > value[1]);
    }
    // One in the middle goes up as often as down.
    try testing.expect(@abs(@as(f64, @floatFromInt(up)) / count - 0.5) < 0.03);
}

test "light_probes: of a still's rounds the last 64 count alike, or the few last rays say how light it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    // On black ground in the open: all their light is the sky's.
    try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, matte(.{ 0, 0, 0 }));
    try stage.scene.commit();
    var still = try LightProbes.init(allocator, device.device, device.queue, few_rays, true);
    defer still.deinit();
    var light = [2]f64{ 0, 0 };
    // After 48 of them the sky is twice as bright, and nobody tells it.
    for ([_]f32{ 1, 2 }, [_]u16{ 48, light_probes.all_rounds }, &light) |sky, rounds, *sum| {
        try stage.lightUp(sky);
        still.rounds = rounds;
        try learnAll(&stage, &still, .{ 0, 1.4, 0 });
        const all = try placesOf(&still);
        defer allocator.free(all);
        for (0..16) |index| sum.* += all[placeOf(&still, .{ @as(i32, @intCast(index % 4)) - 2, 0, @as(i32, @intCast(index / 4)) - 2 })].color[1] / 16;
    }
    // Up to the 48th each counts as its number to the power of three, and the others as that one.
    const first = (2 * light[0] - light[1]) / light[0];
    say("a still's first 48 rounds of 112 count {d:.3}: {d:.4} light, {d:.4} at the end\n", .{ first, light[0], light[1] });
    try testing.expect(@abs(first - 0.158) < 0.03);
}

test "light_probes: past the last probe a hall goes on as it is there, and a field behind a house has the sky" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const white = matte(.{ 0.8, 0.8, 0.8 });
    const side = 64;
    // The last place that has probes all around it lies seven to nine metres from the camera.
    {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.lightUp(1);
        try stage.stand(.{ -1.8, -0.2, -5.2 }, .{ 1.8, 0, 40.2 }, white);
        try stage.stand(.{ -1.8, 2.5, -5.2 }, .{ 1.8, 2.7, 40.2 }, white);
        for ([_]f32{ -1.8, 1.6 }) |left| try stage.stand(.{ left, 0, -5.2 }, .{ left + 0.2, 2.5, 40.2 }, white);
        for ([_]f32{ -5.2, 40 }) |end| try stage.stand(.{ -1.6, 0, end }, .{ 1.6, 2.5, end + 0.2 }, white);
        // A column where the last of them stand.
        try stage.stand(.{ 0.6, 0, 6.5 }, .{ 1.2, 2.5, 7.5 }, white);
        // The same light all along.
        try stage.stand(.{ -0.2, 2.44, -5 }, .{ 0.2, 2.48, 40 }, .{ .base = .{ 0, 0, 0 }, .roughness = 1, .glow = @splat(1) });
        try stage.scene.commit();
        var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, true);
        defer probes.deinit();
        try learnAll(&stage, &probes, .{ 0, 1.2, 0 });
        var among: f64 = 0;
        for ([_][3]f32{ .{ 0, 1.2, -4 }, .{ 0, 1.2, 10 }, .{ 0, 1.2, 20 }, .{ 1, 1.2, 20 } }) |eye| {
            const seen = try probeLook(&stage, &probes, eye, .{ eye[0], if (eye[0] == 0) 1.2 else 0, eye[2] + 4 }, 1, side);
            defer allocator.free(seen);
            var mean: f64 = 0;
            var day: usize = 0;
            for (seen) |pixel| {
                mean += pixel[1] / side / side;
                day += @intFromBool(pixel[1] > 0.3);
            }
            if (among == 0) among = mean;
            say("a hall from {d}, {d}: {d:.4}, and {d} pixels with the light of the day\n", .{ eye[0], eye[2], mean, day });
            try testing.expect(@abs(mean / among - 1) < 0.2 and day < 8);
        }
    }
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -60, -0.2, -60 }, .{ 60, 0, 60 }, white);
    // One that ends where the last of them stand, and one they stand in, with red walls.
    try stage.stand(.{ -12, 0, 5 }, .{ -5, 7, 7.5 }, matte(.{ 0.8, 0.1, 0.1 }));
    try stage.stand(.{ 0, 0, 5 }, .{ 7, 7, 12 }, matte(.{ 0.8, 0.1, 0.1 }));
    try stage.scene.commit();
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, true);
    defer probes.deinit();
    try learnAll(&stage, &probes, .{ 0, 1.2, 0 });
    for ([_][3]f32{ .{ 0, 0, -24 }, .{ -6, 0, 24 }, .{ 4, 0, 24 } }) |target| {
        const seen = try probeLook(&stage, &probes, .{ target[0], 8, target[2] }, .{ target[0], 0, target[2] + 0.1 }, 1, side);
        defer allocator.free(seen);
        var light = [3]f64{ 0, 0, 0 };
        for (seen) |pixel| for (&light, pixel[0..3]) |*mean, value| {
            mean.* += value / side / side;
        };
        say("the field at {d}, {d}: {d:.4} {d:.4}\n", .{ target[0], target[2], light[0], light[1] });
        // Behind the houses it had half of it, and that was red.
        for (light) |value| try testing.expect(@abs(value - 0.8) < 0.02);
    }
}

test "light_probes: a window goes on learning by turns, every round counts alike, and nobody sees it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try hangLights(&stage, 1.2, 12, false);
    var still = try LightProbes.init(allocator, device.device, device.queue, few_rays, true);
    defer still.deinit();
    try learnAll(&stage, &still, .{ 0, 1.2, 0 });
    const right = try rightLight(&stage);
    defer allocator.free(right);
    // Of all the seeds: how much more or less a probe shows from one picture to the next, its light and what a
    // surface has of it, both in parts of what is right, how far off its distances are, and the first of these
    // while it still learns.
    var mean = [5]f64{ 0, 0, 0, 0, 0 };
    for (seeds) |turned| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
        defer probes.deinit();
        probes.late = light_probes.late_groups;
        probes.follow(.{ 0, 1.2, 0 });
        for (probes.pairs) |*pair| pair.turn = turned;
        probes.describe(&stage.uniforms);
        try stage.upload();
        var learned: usize = 0;
        var early: f32 = 0;
        var calm: usize = 0;
        var shown = try shownOf(&probes);
        defer allocator.free(shown);
        while (for (probes.pairs) |pair| {
            if (probes.learns(pair)) break true;
        } else learned == 0) : (learned += 1) {
            try probes.update(stage.inputs());
            const next = try shownOf(&probes);
            // Once the place is no news to any of them, and what they had learned by then is shown.
            for (probes.pairs) |pair| {
                if (pair.needed != 0 and (pair.wary > 0 or !pair.creeps)) break;
            } else calm += 1;
            if (calm > 32) for (hung) |number| {
                early = @max(early, @abs(next[placeOf(&probes, number)] / shown[placeOf(&probes, number)] - 1));
            };
            allocator.free(shown);
            shown = next;
        }
        // Everything it learned at first is shown by now, or on its way.
        for (0..32) |_| try probes.update(stage.inputs());
        var apart: u16 = 0;
        var jump: f32 = 0;
        var before = try shownOf(&probes);
        defer allocator.free(before);
        var rested: usize = 0;
        var step: f32 = 0;
        var last = try allocator.dupe(f32, before);
        defer allocator.free(last);
        while (!probes.atRest()) : (rested += 1) {
            try probes.update(stage.inputs());
            const next = try shownOf(&probes);
            for (hung) |number| step = @max(step, @abs(next[placeOf(&probes, number)] / last[placeOf(&probes, number)] - 1));
            allocator.free(last);
            last = next;
            var least: u16 = std.math.maxInt(u16);
            var most: u16 = 0;
            for (probes.pairs) |pair| if (pair.needed != 0 and pair.needed >= probes.updates) {
                least = @min(least, pair.late);
                most = @max(most, pair.late);
            };
            apart = @max(apart, most -| least);
            // A quarter of a second.
            if (rested % 15 != 14 and !probes.atRest()) continue;
            const now = try shownOf(&probes);
            for (hung) |number| jump = @max(jump, @abs(now[placeOf(&probes, number)] / before[placeOf(&probes, number)] - 1));
            allocator.free(before);
            before = now;
        }
        const all = try placesOf(&probes);
        defer allocator.free(all);
        var ages: [hung.len]f32 = undefined;
        var sights: f32 = std.math.inf(f32);
        var light = [3]f32{ 0, 0, 0 };
        var reach: f64 = 0;
        for (hung, &ages) |number, *age| {
            const at = placeOf(&probes, number);
            age.* = all[at].age;
            sights = @min(sights, all[at].sights);
            for (&light, [_]f32{ right[at], all[at].color[1], before[at] }) |*sum, value| sum.* += value / hung.len;
            const one = try reachOf(&probes, number);
            defer allocator.free(one);
            const other = try reachOf(&still, number);
            defer allocator.free(other);
            for (one, other) |a, b| reach += (a - b) * (a - b) / @as(f64, @floatFromInt(one.len * hung.len));
        }
        std.mem.sort(f32, &ages, {}, std.sort.asc(f32));
        say("a window from round {d} on: learned after {d} updates and rests after {d} more; at most {d} rounds apart, and a quarter of a second shows {d:.4} more or less, a picture {d:.4}, {d:.4} in the {d} before; the middle one counts {d:.0} rounds; {d:.4} light, a still {d:.4}, shown {d:.4}; distances {d:.4} apart\n", .{ turned, learned, rested, apart, jump, step, early, calm, ages[ages.len / 2], light[1], light[0], light[2], @sqrt(reach) });
        for (&mean, [_]f64{ step, light[1] / light[0], light[2] / light[0], @sqrt(reach), early }) |*sum, value| sum.* += value / seeds.len;
        // All by turns, and one round of many isn't worth more than another, of the light or of the distances.
        errdefer std.debug.print("rounds {d} apart, the middle one counts {d:.0} of light, and each {d:.0} of distances or more\n", .{ apart, ages[ages.len / 2], sights });
        try testing.expect(apart <= 4 and ages[ages.len / 2] > 400 and sights > 200);
    }
    say("a window: a picture shows {d:.4} more or less, {d:.4} while it learns; {d:.3} of the light, {d:.3} shown; distances {d:.4} apart\n", .{ mean[0], mean[4], mean[1], mean[2], mean[3] });
    // Thirty steps or more from one light to another a tenth off.
    try testing.expect(mean[0] < 0.003);
    // Before that a few rounds that agree by chance show in a second or so: at once it would be twice as much.
    try testing.expect(mean[4] < 0.04);
    try testing.expect(@abs(mean[1] - 1) < 0.045 and @abs(mean[2] - 1) < 0.045);
    try testing.expect(mean[3] < 0.025);
}

test "light_probes: light that goes without a word is gone soon, and one bright ray on the way is one of many" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var lit = try Stage.init();
    defer lit.deinit();
    try hangLights(&lit, 0.12, 100, true);
    var unlit = try Stage.init();
    defer unlit.deinit();
    try hangLights(&unlit, 0.12, 100, false);
    const right = try rightLight(&unlit);
    defer allocator.free(right);
    // Of all the seeds: how much of the panel's light is left, how much more of it is shown than they know, and
    // how much brighter one of them gets while it goes, in parts of the light that stays.
    var mean = [3]f32{ 0, 0, 0 };
    // How much more is shown at each look on average. What is worst of one seed is chance for a good part, and
    // on another card the rays meet something else.
    var behind: [256]f32 = @splat(0);
    // And how much of the light still shows after 200 updates.
    var shows: f32 = 0;
    var against: usize = 0;
    for (seeds) |turned| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
        defer probes.deinit();
        probes.late = light_probes.late_groups;
        probes.follow(.{ 0, 1.2, 0 });
        for (probes.pairs) |*pair| pair.turn = turned;
        for ([_]*Stage{ &lit, &unlit }) |stage| {
            probes.describe(&stage.uniforms);
            try stage.upload();
        }
        // Half of the rounds they learn for, and more than those in which one alone counts.
        while (for (probes.pairs) |pair| {
            if (probes.learns(pair) and pair.rounds < light_probes.all_rounds / 2) break true;
        } else false or probes.updates == 0) try probes.update(lit.inputs());
        const first = try placesOf(&probes);
        defer allocator.free(first);
        var last = try allocator.dupe(Place, first);
        defer allocator.free(last);
        var least: [hung.len]f32 = @splat(std.math.inf(f32));
        var rise: f32 = 0;
        var left: [2]f32 = undefined;
        var late: f32 = 0;
        var updates: usize = 0;
        while (!probes.atRest()) {
            try probes.update(unlit.inputs());
            updates += 1;
            const all = try placesOf(&probes);
            for (hung) |number| {
                const at = placeOf(&probes, number);
                against += @intFromBool(all[at].color[1] > 1.2 * last[at].color[1] and all[at].age < last[at].age);
            }
            allocator.free(last);
            last = all;
            if (updates % 4 != 0 and !probes.atRest()) continue;
            const shown = try shownOf(&probes);
            defer allocator.free(shown);
            var light = [4]f32{ 0, 0, 0, 0 };
            var up: f32 = 0;
            for (hung, &least) |number, *low| {
                const at = placeOf(&probes, number);
                for (&light, [_]f32{ first[at].color[1], right[at], all[at].color[1], shown[at] }) |*sum, value| sum.* += value / hung.len;
                low.* = @min(low.*, all[at].color[1]);
                up = @max(up, all[at].color[1] - low.*);
            }
            rise = @max(rise, up / light[1]);
            for (&left, light[2..]) |*part, now| part.* = (now - light[1]) / (light[0] - light[1]);
            if (updates == 200) shows += left[1] / seeds.len;
            // What it finds out it shows a third of a second later.
            if (updates < 96) continue;
            late = @max(late, left[1] - left[0]);
            if (updates % 4 == 0) behind[updates / 4] += (left[1] - left[0]) / seeds.len;
        }
        say("a panel that goes from round {d} on: {d:.2} of it left after {d} updates, and {d:.2} is shown, {d:.2} more on the way; up by {d:.3}\n", .{ turned, left[0], updates, left[1], late, rise });
        for (&mean, [_]f32{ left[0], late, rise }) |*sum, value| sum.* += value / seeds.len;
    }
    const most_behind = std.mem.max(f32, &behind);
    say("a panel that goes: {d:.3} left, {d:.3} still shown after 200 updates, {d:.3} on the way ({d:.3} the seeds' own worst), up by {d:.2}, {d} forgot the dark for one ray\n", .{ mean[0], shows, most_behind, mean[1], mean[2], against });
    // Where all rounds count alike, whatever they say, a third of it was left when they came to rest.
    // The sooner they know, the farther the picture is behind them: what it shows has a limit of its own.
    try testing.expect(mean[0] < 0.2 and shows < 0.5 and most_behind < 0.32);
    try testing.expect(mean[2] < 0.5);
    // That their light goes is no reason to believe a ray that meets the lamp more than those before it.
    try testing.expect(against == 0);
}

test "light_probes: light that goes and is told of is gone at once, far from it too" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var lit = try Stage.init();
    defer lit.deinit();
    try hangLights(&lit, 1.2, 12, true);
    var unlit = try Stage.init();
    defer unlit.deinit();
    try hangLights(&unlit, 1.2, 12, false);
    var left: f32 = 0;
    var late: f32 = 0;
    for (seeds) |turned| {
        var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
        defer probes.deinit();
        probes.late = light_probes.late_groups;
        probes.follow(.{ 0, 1.2, 0 });
        for (probes.pairs) |*pair| pair.turn = turned;
        for ([_]*Stage{ &unlit, &lit }) |stage| {
            probes.describe(&stage.uniforms);
            try stage.upload();
        }
        var light: [8][2]f32 = @splat(.{ 0, 0 });
        for (0..200) |_| try probes.update(lit.inputs());
        for (&light, 0..) |*now, at| {
            const all = try placesOf(&probes);
            defer allocator.free(all);
            const shown = try shownOf(&probes);
            defer allocator.free(shown);
            // Those four metres from the panel.
            for (hung) |number| if (number[0] < 0) {
                now[0] += all[placeOf(&probes, number)].color[1] / 18;
                now[1] += shown[placeOf(&probes, number)] / 18;
            };
            if (at == 0) _ = probes.disturb(&.{.{ .box = .{ .min = .{ 1, 2.44, -1 }, .max = .{ 2.5, 2.48, 1 } }, .size = 2.5, .shape = false, .news = true }});
            for (0..if (at == 6) 400 else 10) |_| try probes.update(unlit.inputs());
        }
        say("a panel that is switched off, from round {d} on:", .{turned});
        for (light) |now| say(" {d:.3} {d:.3},", .{ now[0], now[1] });
        say("\n", .{});
        left += (light[3][1] - light[7][1]) / (light[0][1] - light[7][1]) / seeds.len;
        late += (light[6][1] - light[6][0]) / (light[0][1] - light[7][1]) / seeds.len;
    }
    // After half a second, and after one: they went slowly about what they had found out.
    say("a panel that is switched off: {d:.3} left, {d:.3} on the way\n", .{ left, late });
    try testing.expect(left < 0.3 and late < 0.09);
}

test "light_probes: a ray that meets something small and bright makes nobody forget what it knows" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try hangLights(&stage, 1.2, 12, false);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    try learnAll(&stage, &probes, .{ 0, 1.2, 0 });
    const all = try placesOf(&probes);
    defer allocator.free(all);
    var known: usize = 0;
    var forgot: usize = 0;
    var least: f32 = light_probes.all_rounds;
    for ([_]i32{ -2, -1, 0, 1, 2 }) |x| for ([_]i32{ 0, 1, 2 }) |y| for ([_]i32{ -1, 0, 1 }) |z| {
        const place = all[placeOf(&probes, .{ x, y, z })];
        if (place.sights <= 0) continue;
        known += 1;
        least = @min(least, place.age);
        // While its light goes on growing from bounce to bounce what it knew at first may go: not half of all.
        forgot += @intFromBool(place.age < light_probes.all_rounds / 2);
    };
    say("a tube: {d} of {d} forgot what they knew, the least that is left are {d:.0} rounds\n", .{ forgot, known, least });
    try testing.expect(known > 20);
    try testing.expectEqual(@as(usize, 0), forgot);
}

test "light_probes: what hears of news and finds its light as it was goes on from what it knew" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    // Something small and bright: what a few rounds say of its light is off.
    try stage.stand(.{ 0.7, 1.4, -0.5 }, .{ 1.1, 1.8, -0.1 }, .{ .base = .{ 0, 0, 0 }, .roughness = 1, .glow = .{ 20, 20, 20 } });
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1, 2 });
    const before = try placesOf(&probes);
    defer allocator.free(before);
    // A lamp that went on and off again before anybody saw it.
    _ = probes.disturb(&.{.{ .box = .{ .min = .{ 0, 1, 0 }, .max = .{ 0, 1, 0 } }, .size = 4, .shape = false, .news = true }});
    var waited: usize = 0;
    while (probes.held > 0 or waited == 0) : (waited += 1) try probes.update(stage.inputs());
    const all = try placesOf(&probes);
    defer allocator.free(all);
    var offs: std.ArrayList(f32) = .empty;
    defer offs.deinit(allocator);
    for ([_]i32{ -2, -1, 0, 1, 2 }) |x| for ([_]i32{ 0, 1, 2 }) |y| for ([_]i32{ -1, 0, 1, 2 }) |z| {
        const index = placeOf(&probes, .{ x, y, z });
        if (before[index].sights <= 0 or before[index].color[1] <= 0) continue;
        try offs.append(allocator, @abs(all[index].color[1] / before[index].color[1] - 1));
    };
    std.mem.sort(f32, offs.items, {}, std.sort.asc(f32));
    try testing.expect(offs.items.len > 30);
    const off = offs.items[offs.items.len / 2];
    say("a flash: the light waited {d} updates, and is {d:.3} off what it was\n", .{ waited, off });
    try testing.expect(waited >= light_probes.most_held - 1);
    try testing.expect(off < 0.024);
}

test "light_probes: all that a door concerns begin anew once it stands" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    try learnAll(&stage, &probes, .{ 0, 1, 2 });
    var stood: usize = 0;
    for (0..12) |step| {
        const change = [_]light_probes.Disturbance{.{ .box = .{ .min = .{ -1, 0, -1.1 }, .max = .{ 1, 2, -1 } }, .size = 2, .shape = step == 0 }};
        const changes = change[0..@intFromBool(step < 6)];
        _ = probes.disturb(changes);
        const moved = if (probes.swing) |swing| !swing.stands else false;
        probes.followSwing(changes);
        const stands = if (probes.swing) |swing| swing.stands else false;
        if (moved and stands) {
            stood += 1;
            var anew: usize = 0;
            var on: usize = 0;
            for (probes.pairs) |*pair| {
                if (!pair.renewed) continue;
                if (pair.heard == 0) anew += 1 else on += 1;
            }
            say("a door stands: {d} pairs begin anew, {d} go on\n", .{ anew, on });
            try testing.expect(anew > 20);
            try testing.expectEqual(@as(usize, 0), on);
        }
        try probes.update(stage.inputs());
    }
    try testing.expectEqual(@as(usize, 1), stood);
}

test "light_probes: who comes into the grid before new light is shown, or while it rises, shows no more than those around it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try standWall(&stage);
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.matte = true;
    for ([_]bool{ true, false }) |waits| {
        try stage.lightUp(0.2);
        probes.forget();
        try learnAll(&stage, &probes, .{ 0, 1, 2 });
        // Somebody opens the sky, and the camera goes on.
        try stage.lightUp(6);
        probes.unsettle(20, true);
        try probes.update(stage.inputs());
        while (!waits and probes.held > 0) try probes.update(stage.inputs());
        const before = try brightestShown(&probes);
        probes.follow(.{ 2, 1, 2 });
        probes.describe(&stage.uniforms);
        try stage.upload();
        try probes.update(stage.inputs());
        try testing.expectEqual(waits, probes.held > 0);
        const after = try brightestShown(&probes);
        say("comes into the grid, the light waits {}: {d:.2} of what was shown\n", .{ waits, after / before });
        try testing.expect(after < 4 * before);
    }
}

/// The most light a probe of the finest level is shown with, on average over all directions.
fn brightestShown(probes: *const LightProbes) !f32 {
    const device = try headless.sharedDevice();
    const size = probes.shape.size;
    const sides = probes.shape.texels();
    const bytes = try headless.readbackTexture(allocator, device.instance, device.device, device.queue, probes.texture, sides[0], size[2], 8);
    defer allocator.free(bytes);
    const halves = std.mem.bytesAsSlice(f16, bytes);
    // To the right of the ambient's table is how each stands, and to the right of that its light.
    const left = 32 + size[0] * size[1];
    var most: f32 = 0;
    for (0..size[2]) |row| for (0..size[0] * size[1]) |column| {
        most = @max(most, halves[(row * sides[0] + left + column) * 4 + 1]);
    };
    return most;
}

test "light_probes: one that comes into the grid begins with what the next grid knows there, and with no light from behind a wall" {
    const device = try headless.sharedDevice();
    // The same room with its window open, and with a board before it: half a hand thick, and the bright street behind it.
    for ([_]bool{ false, true }) |shut| {
        var stage = try Stage.init();
        defer stage.deinit();
        try furnishRoom(&stage);
        if (shut) try stage.stand(.{ 2, 0.9, 5 }, .{ 4, 2.3, 5.05 }, matte(.{ 0.8, 0.8, 0.8 }));
        try stage.scene.setLights(&.{sunFrom(.{ 0.3, 0.7, 0.8 }, .{ 6, 5.6, 5 })});
        try stage.scene.commit();
        try stage.lightUp(1);
        var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 3, .spacing = 0.5, .groups = 1024 }, false);
        defer probes.deinit();
        probes.matte = true;
        probes.follow(.{ 1.5, 1.2, 2.5 });
        probes.describe(&stage.uniforms);
        try stage.upload();
        for (0..400) |_| try probes.update(stage.inputs());
        // From now on whoever is new has 64 rays in a round, as in a game.
        probes.shape.groups = 128;
        const first = try allocator.alloc([3]f32, probes.shape.size[0] * probes.shape.size[1] * probes.shape.size[2]);
        defer allocator.free(first);
        const is_new = try allocator.alloc(bool, first.len);
        defer allocator.free(is_new);
        @memset(is_new, false);
        // Somebody walks three metres through it, and stands. What each that is new says after its first round is kept.
        for (0..400) |number| {
            probes.follow(.{ 1.5 + 0.05 * @as(f32, @floatFromInt(@min(number, 60))), 1.2, 2.5 });
            probes.describe(&stage.uniforms);
            try stage.upload();
            try probes.update(stage.inputs());
            const places = try placesOf(&probes);
            defer allocator.free(places);
            for (places, first, is_new) |place, *one, *new| if (place.sights == 1 and !new.*) {
                new.* = true;
                one.* = place.color;
            };
        }
        const places = try placesOf(&probes);
        defer allocator.free(places);
        var off: f32 = 0;
        var whole: f32 = 0;
        var most: f32 = 0;
        var count: usize = 0;
        for (places, first, is_new, 0..) |place, one, new, index| {
            const at = standsAt(&probes, index, place.offset);
            if (!new or @reduce(.Or, @as(@Vector(3, f32), at) < [3]f32{ 0, 0, 0 }) or @reduce(.Or, @as(@Vector(3, f32), at) > [3]f32{ 6, 3, 5 })) continue;
            count += 1;
            for (one, place.color) |lane, ends| {
                off += @abs(lane - ends);
                whole += ends;
                most = @max(most, lane);
            }
        }
        say("comes into the grid, shut {}: {d} are new, their first round is off by {d:.3} of the light there, {d:.5} at most\n", .{ shut, count, off / whole, most });
        try testing.expect(count > 40);
        try testing.expect(if (shut) most < 0.002 else off < 0.085 * whole);
    }
}

test "light_probes: one that moves off what comes to stand beside it goes on from its own light" {
    const device = try headless.sharedDevice();
    var stage = try Stage.init();
    defer stage.deinit();
    try furnishRoom(&stage);
    try stage.scene.setLights(&.{sunFrom(.{ 0.3, 0.7, 0.8 }, .{ 6, 5.6, 5 })});
    try stage.scene.commit();
    try stage.lightUp(1);
    var probes = try LightProbes.init(allocator, device.device, device.queue, .{ .size = .{ 12, 6, 12 }, .levels = 3, .spacing = 0.5, .groups = 1024 }, false);
    defer probes.deinit();
    probes.matte = true;
    probes.follow(.{ 3, 1.2, 2.5 });
    probes.describe(&stage.uniforms);
    try stage.upload();
    for (0..400) |_| try probes.update(stage.inputs());
    const stood = try placesOf(&probes);
    defer allocator.free(stood);
    // Crates come to stand three centimetres beside eight rows of them.
    var news: [8]light_probes.Disturbance = undefined;
    for (&news, 0..) |*change, number| {
        const at = [2]f32{ 1.37 + @as(f32, @floatFromInt(number % 4)), if (number < 4) 1.69 else 3.19 };
        const box = trace_bvh.Box{ .min = .{ at[0] - 0.15, 0, at[1] - 0.15 }, .max = .{ at[0] + 0.15, 1.6, at[1] + 0.15 } };
        try stage.stand(box.min, box.max, matte(.{ 0.5, 0.5, 0.5 }));
        change.* = .{ .box = box, .size = 1.6, .shape = true, .news = false };
    }
    try stage.scene.commit();
    _ = probes.disturb(&news);
    var before = try placesOf(&probes);
    defer allocator.free(before);
    const at_once = try allocator.alloc(f32, before.len);
    defer allocator.free(at_once);
    @memset(at_once, 0);
    for (0..60) |_| {
        try probes.update(stage.inputs());
        const now = try placesOf(&probes);
        for (now, before, stood, at_once) |is, was, first, *most| {
            for (is.color, was.color) |lane, had| most.* = @max(most.*, @abs(lane - had) / @max(@reduce(.Max, @as(@Vector(3, f32), first.color)), 1.0e-6));
            // Out of a crate it begins from nothing.
            if (is.sights < 0) most.* = std.math.inf(f32);
        }
        allocator.free(before);
        before = now;
    }
    var moved: usize = 0;
    var most: f32 = 0;
    for (before, stood, at_once) |is, was, one| {
        if (was.sights < 20 or is.sights <= 0 or apartOf(is.offset, was.offset) < 0.02 or std.math.isInf(one)) continue;
        moved += 1;
        if (lab.wants("probes-away")) say("away: {d:.3} at once, from {any} to {any}, {d} sights before\n", .{ one, was.color, is.color, was.sights });
        most = @max(most, one);
    }
    say("moves off a crate: {d} have moved, and the light of one is another by {d:.3} in a round at most\n", .{ moved, most });
    try testing.expect(moved > 8);
    try testing.expect(most < 0.1);
}

test "light_probes: who goes from one place to another wakes both, and leaves what is between them as it was" {
    const device = try headless.sharedDevice();
    var probes = try LightProbes.init(allocator, device.device, device.queue, few_rays, false);
    defer probes.deinit();
    probes.follow(.{ 0, 1, 0 });
    const left = trace_bvh.Box{ .min = .{ -2.2, 0, -0.2 }, .max = .{ -1.8, 1.8, 0.2 } };
    const right = trace_bvh.Box{ .min = .{ 1.8, 0, -0.2 }, .max = .{ 2.2, 1.8, 0.2 } };
    // In one picture they are there and in the next one here, or they walk for a while: that they left is told
    // first, and that they stand when they have stood for some pictures.
    for ([_]u16{ 1, 30 }) |rounds| {
        for (probes.pairs) |*pair| pair.* = .{ .rounds = light_probes.all_rounds, .sights = 200 };
        _ = probes.disturb(&.{.{ .box = left, .size = 1.8, .shape = true }});
        for (probes.pairs) |*pair| {
            pair.sights += rounds;
            pair.sights_before += rounds;
        }
        _ = probes.disturb(&.{.{ .box = right, .size = 1.8, .shape = true }});
        var heard = [3]usize{ 0, 0, 0 };
        for (0..probes.pairs.len / probes.shape.levels) |index| {
            const at = pairAt(&probes, 0, index);
            const pair = &probes.pairs[at.kept];
            const by_left = isNear(at.number, 1, &left, 2.5);
            const by_right = isNear(at.number, 1, &right, 2.5);
            if (!by_left and !by_right) {
                try testing.expectEqual(200 + rounds, pair.sights);
                continue;
            }
            const last = if (by_right) &right else &left;
            try testing.expectEqual(if (by_right) 0 else rounds, pair.sights);
            for (pair.changed.min, pair.changed.max, last.min, last.max, light_probes.shift) |min, max, least, most, shift| {
                try testing.expectApproxEqAbs(least - shift, min, 1.0e-3);
                try testing.expectApproxEqAbs(most - shift, max, 1.0e-3);
            }
            heard[if (!by_right) 0 else if (!by_left) 1 else 2] += 1;
            if (!by_left or !by_right) continue;
            try testing.expectEqual(rounds, pair.sights_before);
            for (pair.changed_before.min, pair.changed_before.max, left.min, left.max, light_probes.shift) |min, max, least, most, shift| {
                try testing.expectApproxEqAbs(least - shift, min, 1.0e-3);
                try testing.expectApproxEqAbs(most - shift, max, 1.0e-3);
            }
        }
        for (heard) |count| try testing.expect(count > 0);
    }
}
