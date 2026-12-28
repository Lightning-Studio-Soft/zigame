//! **What the passes of the fog read** (docs/RENDERING.md → "Air that light shines through"): how many times a cell
//! asks the sun's blocks and the sun's map, and how many cells are looked at to steady it. A machine that does other
//! things beside it can't measure what a pass costs; what it reads is the same on every card.
const std = @import("std");
const wgpu = @import("wgpu");
const air = @import("air.zig");
const compute = @import("compute.zig");
const shafts = @import("air_shafts_render_tests.zig");
const submit = @import("submit.zig");

const allocator = std.testing.allocator;
const Place = shafts.Place;

/// The light pass with a count of its reads of the sun's blocks and of its map in place of the light. Caller frees.
pub fn countingShader() ![]u8 {
    var text = try allocator.dupe(u8, air.light_source);
    errdefer allocator.free(text);
    for ([_][2][]const u8{
        .{ "textureGather(0, sun_blocks,", "counted_blocks(" },
        .{ "textureGatherCompare(sun_shadow_map,", "counted_map(" },
        .{ "vec4<f32>(red, made.gb, select(made.w, -made.w, plain))", "vec4<f32>(f32(reads.x), f32(reads.y), 0.0, 0.0)" },
    }) |change| {
        try std.testing.expect(std.mem.indexOf(u8, text, change[0]) != null);
        const changed = try std.mem.replaceOwned(u8, allocator, text, change[0], change[1]);
        allocator.free(text);
        text = changed;
    }
    const all = try std.mem.concat(allocator, u8, &.{
        text,
        \\
        \\var<private> reads: vec2<u32>;
        \\fn counted_blocks(between: sampler, at: vec2<f32>) -> vec4<u32> {
        \\    reads.x = reads.x + 1u;
        \\    return textureGather(0, sun_blocks, between, at);
        \\}
        \\fn counted_map(between: sampler_comparison, at: vec2<f32>, layer: i32, depth: f32) -> vec4<f32> {
        \\    reads.y = reads.y + 1u;
        \\    return textureGatherCompare(sun_shadow_map, between, at, layer, depth);
        \\}
        \\
    });
    allocator.free(text);
    return all;
}

/// How many times a cell of the window's last frame read the sun's blocks and the sun's map, on average.
pub fn readsOf(place: *Place) ![2]f64 {
    return countsIn(place, .light);
}

fn countsIn(place: *Place, pass: enum { light, sum }) ![2]f64 {
    const state = &place.renderer.air.?.air;
    for (&state.views) |*slot| if (slot.*) |*view| {
        const counted = if (pass == .light) &view.light else &view.kept[0];
        const grid = view.shape.grid.?;
        const row = grid.width * 8;
        const size = @as(u64, row) * grid.height * grid.slices;
        const buffer = compute.createReadbackBuffer(place.device.device, "reads", size);
        defer wgpu.wgpuBufferRelease(buffer);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(place.device.device, null);
        wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &.{ .texture = counted.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All }, &.{
            .layout = .{ .offset = 0, .bytesPerRow = row, .rowsPerImage = grid.height },
            .buffer = buffer,
        }, &.{ .width = grid.width, .height = grid.height, .depthOrArrayLayers = grid.slices });
        try std.testing.expect(submit.submitEncoderChecked(place.device.queue, encoder, "reads"));
        const bytes = compute.mapBufferSync(place.device.instance, buffer, size) orelse return error.NotMapped;
        defer wgpu.wgpuBufferUnmap(buffer);
        const cells = std.mem.bytesAsSlice([4]f16, bytes[0..size]);
        var sums: [2]f64 = .{ 0, 0 };
        for (cells) |cell| for (&sums, cell[0..2]) |*sum, reads| {
            sum.* += reads;
        };
        for (&sums) |*sum| sum.* /= @floatFromInt(cells.len);
        return sums;
    };
    return error.NoFog;
}

test "a cell that knows what is in it looks at no other cell and not at the frame before" {
    var text = try allocator.dupe(u8, air.sum_source);
    defer allocator.free(text);
    for ([_][2][]const u8{
        .{ "textureLoad(light_in,", "counted_load(" },
        .{ "textureStore(kept_out, cell, select(fog, vec4<f32>(0.0, 0.0, 0.0, UNKNOWN), raw.r < 0.0));", "textureStore(kept_out, cell, vec4<f32>(f32(loads), 0.0, 0.0, 0.0));\nloads = 0u;" },
    }) |change| {
        try std.testing.expect(std.mem.indexOf(u8, text, change[0]) != null);
        const changed = try std.mem.replaceOwned(u8, allocator, text, change[0], change[1]);
        allocator.free(text);
        text = changed;
    }
    const shader = try std.mem.concat(allocator, u8, &.{
        text,
        \\
        \\var<private> loads: u32;
        \\fn counted_load(cell: vec3<i32>, level: i32) -> vec4<f32> {
        \\    loads = loads + 1u;
        \\    return textureLoad(light_in, cell, level);
        \\}
        \\
    });
    defer allocator.free(shader);
    var place = try Place.hall();
    defer place.deinit();
    place.renderer.air = .{ .air = .init(place.device.device, place.device.queue) };
    place.renderer.air.?.air.sum_shader = shader;
    for (0..3) |_| try place.frame();
    const loads = (try countsIn(&place, .sum))[0];
    std.debug.print("a cell of the hall is added up from {d:.2} cells\n", .{loads});
    // Itself and the eight around it, and itself once more, when each looked.
    try std.testing.expect(loads >= 1 and loads < 5);
}
