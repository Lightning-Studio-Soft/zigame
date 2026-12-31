const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const math = @import("../math/vec.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const support = @import("trace_test_support.zig");
const trace_pass = @import("trace_pass.zig");
const Movers = @import("light_movers.zig");
const Box = @import("trace_bvh.zig").Box;
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;

/// What `Movers` asks of a `TraceScene`: some who stand on the ground, half a metre wide and as high as somebody.
const Street = struct {
    const most = 226;

    clock: u32 = 0,
    loose: struct { items: []const u32 },
    at: [most][3]f32 = @splat(@splat(0)),
    before: [most][3]f32 = @splat(@splat(0)),
    moves: [most]bool = @splat(false),
    fresh: [most]bool = @splat(false),
    lift: u32 = most - 1,

    pub fn bodyOf(self: *const Street, id: u32) ?Movers.Body {
        const at = self.at[id];
        return .{ .at = at, .from = self.before[id], .limb = .{ .middle = .{ at[0], at[1] + 0.9, at[2], 1 }, .turn = .{ 0, 0, 0, 1 }, .half = .{ 0.25, 0.9, 0.25, 0 } }, .moves = self.moves[id], .fresh = self.fresh[id], .box = .{ .min = .{ at[0] - 0.25, at[1], at[2] - 0.25 }, .max = .{ at[0] + 0.25, at[1] + 1.8, at[2] + 0.25 } } };
    }

    pub fn isSomebody(self: *const Street, id: u32) bool {
        return id != self.lift;
    }

    /// A picture later.
    fn next(self: *Street, movers: *Movers) void {
        self.clock += 16;
        movers.follow(self, @splat(0));
        self.before = self.at;
    }
};

test "light_movers: who sets off is told of from their first picture on, and who stops bit by bit less, until nobody is three seconds later" {
    var street = Street{ .loose = .{ .items = &.{0} } };
    var movers = Movers{};
    street.next(&movers);
    try testing.expectEqual(0, movers.all().len);
    street.moves[0] = true;
    var before: f32 = 0;
    for (0..30) |picture| {
        street.at[0][0] += 0.05;
        street.next(&movers);
        const way: f32 = if (movers.all().len > 0) movers.all()[0].way[0] else 0;
        // Not all at once either: most of it in the first.
        try testing.expectApproxEqAbs(@as(f32, if (picture == 0) 0.05 / 0.075 else 1), way, 1.0e-4);
        before = way;
    }
    const mover = &movers.all()[0];
    try testing.expectApproxEqAbs(street.at[0][0], mover.middle[0], 1.0e-5);
    try testing.expect(mover.half[0] > 0.25 and mover.half[0] < 0.4);
    try testing.expectApproxEqAbs(street.at[0][0] - 0.25, mover.boxOf().min[0], 1.0e-5);
    // They turn round, and nothing of it is lost.
    for (0..20) |_| {
        street.at[0][0] -= 0.05;
        street.next(&movers);
        try testing.expect(@abs(movers.all()[0].way[0]) > 0.98);
    }
    before = 1;
    // They stand. That they no longer move is only known half a second later.
    for (0..220) |picture| {
        if (picture == 30) street.moves[0] = false;
        street.next(&movers);
        const way: f32 = if (movers.all().len > 0) @abs(movers.all()[0].way[0]) else 0;
        try testing.expect(way <= before and before - way < 0.007);
        before = way;
    }
    try testing.expectEqual(0, movers.all().len);
}

test "light_movers: who only shifts their weight is hardly told of, at once and later" {
    var street = Street{ .loose = .{ .items = &.{0} } };
    var movers = Movers{};
    street.next(&movers);
    street.moves[0] = true;
    // Two centimetres in three pictures, and then they stand.
    for (0..200) |picture| {
        if (picture < 3) street.at[0][0] += 0.02 / 3.0;
        if (picture == 30) street.moves[0] = false;
        street.next(&movers);
        if (movers.all().len > 0) try testing.expect(@abs(movers.all()[0].way[0]) < 0.27);
    }
    try testing.expectEqual(0, movers.all().len);
}

test "light_movers: who sways, crawls, is put elsewhere or is far off is nobody on their way, and nor is a lift" {
    var street = Street{ .loose = .{ .items = &.{ 0, 1, 2, 3, 4, Street.most - 1 } } };
    var movers = Movers{};
    street.at[2][2] = 5;
    street.at[3][0] = 60;
    street.at[4][2] = -5;
    street.at[street.lift][2] = -9;
    for (street.loose.items[1..]) |id| street.moves[id] = true;
    for (0..80) |picture| {
        street.at[0][0] = if (picture % 2 == 0) 0.004 else -0.004;
        street.at[1][0] += 0.002;
        street.at[2][0] = if (picture < 40) 0 else 8;
        street.at[3][0] += 0.05;
        // Three centimetres to and fro, once a second.
        street.at[4][0] = 0.03 * @sin(2 * std.math.pi * 0.016 * @as(f32, @floatFromInt(picture)));
        street.at[street.lift][1] += 0.05;
        street.next(&movers);
        try testing.expectEqual(0, movers.all().len);
    }
}

test "light_movers: what gets the number of somebody who is gone doesn't go on their way" {
    // Another one is put where they were, or a lift goes on from there.
    for ([_]bool{ true, false }) |another| {
        var street = Street{ .loose = .{ .items = &.{0} } };
        var movers = Movers{};
        street.moves[0] = true;
        for (0..20) |_| {
            street.at[0][0] += 0.05;
            street.next(&movers);
        }
        try testing.expectEqual(1, movers.all().len);
        if (another) street.fresh[0] = true else street.lift = 0;
        street.at[0][0] += 0.05;
        street.next(&movers);
        try testing.expectEqual(0, movers.all().len);
    }
}

test "light_movers: limbs that go along are one body, who crosses their way is another, and of a crowd the nearest are told of" {
    var ids: [Street.most]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = @intCast(index);
    var street = Street{ .loose = .{ .items = ids[0..12] } };
    var movers = Movers{};
    street.moves = @splat(true);
    // Eleven limbs and somebody who crosses before them.
    for (street.at[0..11], 0..) |*at, index| at.* = .{ 0.02 * @as(f32, @floatFromInt(index)), 0, 0 };
    street.at[11] = .{ 0.8, 0, -0.6 };
    for (0..12) |_| {
        for (street.at[0..11]) |*at| at[0] += 0.05;
        street.at[11][2] += 0.05;
        street.next(&movers);
    }
    try testing.expectEqual(2, movers.all().len);
    // Each with its own limbs, one after the other.
    try testing.expectEqual(12, movers.limbs().len);
    for (movers.all()) |*mover| {
        const theirs = movers.limbs()[@intFromFloat(mover.middle[3])..@intFromFloat(mover.half[3])];
        try testing.expectEqual(if (@abs(mover.way[2]) > 0.5) @as(usize, 1) else 11, theirs.len);
    }
    try testing.expectApproxEqAbs(0, movers.all()[0].way[0] * movers.all()[1].way[0], 1.0e-5);
    // A crowd in a square, a metre apart: more than are followed, and the nearest come last.
    movers.forget();
    street.loose.items = &ids;
    for (&street.at, 0..) |*at, index| at.* = .{ @floatFromInt((Street.most - 1 - index) % 15), 0, @floatFromInt((Street.most - 1 - index) / 15) };
    for (0..60) |_| {
        for (&street.at) |*at| at[2] += 0.05;
        street.next(&movers);
    }
    comptime std.debug.assert(Street.most > Movers.most_known);
    try testing.expectEqual(Movers.most, movers.all().len);
    try testing.expectEqual(Movers.most, movers.limbs().len);
    for (movers.all()) |*mover| try testing.expect(std.math.hypot(mover.middle[0], mover.middle[2] - 3) < 6);
}

const limb_shader = @embedFile("../shaders/light_movers.wgsl") ++
    \\@group(0) @binding(0) var<storage, read> limb: ProbeLimb;
    \\@group(0) @binding(1) var<storage, read_write> places: array<vec4<f32>, 8>;
    \\@compute @workgroup_size(8)
    \\fn cs_limb(@builtin(local_invocation_index) index: u32) {
    \\    places[index].w = probe_limb_has(limb, places[index].xyz);
    \\}
;

test "light_movers: of a pole on somebody's shoulder only the pole is theirs, and not what stands in the box around it" {
    const device = try headless.sharedDevice();
    // Three metres long and as thick as an arm, its middle a little off its own zero; aslant, and turned to one side.
    const bounds = Box{ .min = .{ -1, -0.05, -0.05 }, .max = .{ 2, 0.05, 0.05 } };
    const pole = Transform{ .position = math.vec3(4, 1.5, -2), .rotation = math.qmul(math.quatFromAxisAngle(math.vec3(0, 1, 0), 0.9), math.quatFromAxisAngle(math.vec3(0, 0, 1), 0.7)), .scale = math.vec3(1, 1.2, 1) };
    const matrix = pole.toMat4();
    const limb = Movers.Limb.of(&bounds, matrix);
    // As the pole itself has them: in it, at both of its ends, right on it as a coat's cloth, and beside it by a hand's breadth and by a metre.
    const own = [8][3]f32{ .{ 0.5, 0, 0 }, .{ -1, 0, 0 }, .{ 2, 0.05, -0.05 }, .{ 1, 0, 0.08 }, .{ 1, 0, 0.17 }, .{ 1, -0.16, 0 }, .{ 2.12, 0, 0 }, .{ 1, 1, 0 } };
    var places: [8][4]f32 = undefined;
    for (&places, own) |*place, at| place.* = zm.mul(math.vec4(at[0], at[1], at[2], 1), matrix);

    const layout = trace_pass.bindGroupLayout(device.device, "light_limb", &.{ compute.storageBufferEntry(0, true), compute.storageBufferEntry(1, false) });
    defer pipeline_share.releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "light_limb", limb_shader, "cs_limb", &.{layout}, &.{});
    defer pipeline_share.releaseComputePipeline(pipeline);
    const limb_buffer = compute.createStorageBuffer(device.device, "light_limb", @sizeOf(Movers.Limb));
    defer wgpu.wgpuBufferRelease(limb_buffer);
    const place_buffer = compute.createStorageBuffer(device.device, "light_limb", @sizeOf(@TypeOf(places)));
    defer wgpu.wgpuBufferRelease(place_buffer);
    wgpu.wgpuQueueWriteBuffer(device.queue, limb_buffer, 0, &limb, @sizeOf(Movers.Limb));
    wgpu.wgpuQueueWriteBuffer(device.queue, place_buffer, 0, &places, @sizeOf(@TypeOf(places)));
    const group = trace_pass.bindGroup(device.device, "light_limb", layout, &.{ trace_pass.bufferEntry(0, limb_buffer, 0, @sizeOf(Movers.Limb)), trace_pass.bufferEntry(1, place_buffer, 0, @sizeOf(@TypeOf(places))) });
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .label = trace_pass.text("light_limb") });
    const pass = trace_pass.begin(encoder, "light_limb");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 1, 1, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "light_limb");
    const read = try support.readBuffer(testing.allocator, [4]f32, device, place_buffer, places.len);
    defer testing.allocator.free(read);
    errdefer for (read, own) |place, at| std.debug.print("\n{any}: {d:.3}", .{ at, place[3] });
    for (read[0..4]) |place| try testing.expect(place[3] > 0.99);
    for (read[4..]) |place| try testing.expect(place[3] < 0.01);
}
