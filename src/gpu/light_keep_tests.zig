//! What a picture takes over of the light of the one before it (`light_keep.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const testing = std.testing;
const light_keep = @import("light_keep.zig");
const shadow_contact = @import("shadow_contact.zig");

fn frameAt(eye: [3]f32) shadow_contact.Frame {
    var frame = std.mem.zeroes(shadow_contact.Frame);
    frame.rays.eye[0..3].* = eye;
    return frame;
}

/// The functions that say how old a find is, out of the shader itself, and one that lets each number of rays grow older by 40 pictures.
const ageing_source = source: {
    const text = @embedFile("../shaders/light_far_view.wgsl");
    @setEvalBranchQuota(1_000_000);
    const from = std.mem.indexOf(u8, text, "const PROBE_FAR_AGES").?;
    const last = std.mem.indexOfPos(u8, text, from, "fn probe_far_later(").?;
    break :source text[from .. std.mem.indexOfPos(u8, text, last, "\n}\n").? + 3];
} ++
    \\@group(0) @binding(0) var<storage, read_write> ages: array<vec2<u32>>;
    \\@compute @workgroup_size(1)
    \\fn cs_ages(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    var said = probe_far_said(id.x + 1u, 0u);
    \\    for (var picture = 0u; picture < 40u; picture++) {
    \\        // As the texture keeps it.
    \\        let kept = u32(unpack2x16float(pack2x16float(vec2<f32>(said, 0.0))).x);
    \\        ages[id.x * 40u + picture] = vec2<u32>(kept / PROBE_FAR_AGES, kept % PROBE_FAR_AGES);
    \\        said = probe_far_later(kept);
    \\    }
    \\}
;

test "light_keep: what rays have found counts with its own number and age for 32 pictures, and never after" {
    // Its age ended at fifteen, and with that a find counted for as long as its place was seen.
    const device = try headless.sharedDevice();
    // As many as a texel of a window ever says.
    const most_rays = 33;
    const pictures = 40;
    const bytes = most_rays * pictures * @sizeOf([2]u32);
    var pipeline = compute.ComputePipeline.init(device.device, "find_ages", ageing_source, "cs_ages", &.{compute.storageBufferEntry(0, false)});
    defer pipeline.deinit();
    const storage = compute.createStorageBuffer(device.device, "find_ages", bytes);
    defer wgpu.wgpuBufferRelease(storage);
    const readback = compute.createReadbackBuffer(device.device, "find_ages", bytes);
    defer wgpu.wgpuBufferRelease(readback);
    const group = pipeline.createBindGroup(&.{compute.bufferBindGroupEntry(0, storage, bytes)});
    defer wgpu.wgpuBindGroupRelease(group);
    compute.ComputePass.dispatchAndCopy(device.device, device.queue, &pipeline, group, most_rays, 1, 1, storage, readback, bytes);
    const mapped = compute.mapBufferSync(device.instance, readback, bytes) orelse return error.NotMapped;
    defer wgpu.wgpuBufferUnmap(readback);
    for (std.mem.bytesAsSlice([2]u32, @as([]align(4) const u8, @alignCast(mapped[0..bytes]))), 0..) |said, index| {
        const picture: u32 = @intCast(index % pictures);
        const rays: u32 = @intCast(index / pictures + 1);
        errdefer std.debug.print("{d} rays, {d} pictures later: {d} rays, {d} pictures old\n", .{ rays, picture, said[0], said[1] });
        try testing.expectEqual([2]u32{ if (picture < 32) rays else 0, @min(picture, 31) }, said);
    }
}

test "light_keep: a picture alone, one of other light and one that keeps nothing have none before them" {
    const frame = frameAt(.{ 1, 2, 3 });
    const before = light_keep.Before{ .frame = frameAt(.{ 0, 2, 3 }), .of = 7, .origin = @splat(0) };
    try testing.expectEqual(@as(f32, 0), light_keep.viewOf(null, &frame, .{ .of = 7, .pictures = 4 }).moved[3]);
    try testing.expectEqual(@as(f32, 0), light_keep.viewOf(&before, &frame, .{ .of = 8, .pictures = 4 }).moved[3]);
    const still = light_keep.viewOf(&before, &frame, .{ .of = 7, .pictures = 1 });
    try testing.expectEqual(@as(f32, 0), still.moved[3]);
    try testing.expectEqual(@as(u32, 1), still.now[0]);
}

test "light_keep: a place is found again from where the camera stood, though the world's origin moved meanwhile" {
    // The camera went a metre along x, and the origin a kilometre: what stood at 5 stands at -995.
    const frame = frameAt(.{ -999, 2, 3 });
    const before = light_keep.Before{ .frame = frameAt(.{ 0, 2, 3 }), .of = 7, .origin = .{ 0, 0, 0 } };
    const view = light_keep.viewOf(&before, &frame, .{ .of = 7, .origin = .{ 1000, 0, 0 }, .pictures = 4 });
    try testing.expectEqual([4]f32{ 1, 0, 0, 1 }, view.moved);
    try testing.expectEqual(@as(u32, 4), view.now[0]);
}

test "light_keep: where probes go to another place is told level by level, and nothing where none does" {
    const frame = frameAt(.{ 1, 2, 3 });
    const before = light_keep.Before{ .frame = frame, .of = 7, .origin = @splat(0) };
    try testing.expectEqual(@as(u32, 0), light_keep.viewOf(&before, &frame, .{ .of = 7, .pictures = 4 }).now[1]);
    var memory = light_keep.Memory{ .of = 7, .pictures = 4 };
    memory.anew[2] = .{ .min = .{ -3, 0, 3 }, .max = .{ 9, 6, 9 } };
    const view = light_keep.viewOf(&before, &frame, memory);
    try testing.expectEqual(@as(u32, 3), view.now[1]);
    try testing.expectEqual([3]f32{ -3, 0, 3 }, view.anew[4][0..3].*);
    try testing.expectEqual([3]f32{ 9, 6, 9 }, view.anew[5][0..3].*);
    // Nothing lies in the box of a level that has none.
    try testing.expect(view.anew[0][0] > view.anew[1][0]);
}
