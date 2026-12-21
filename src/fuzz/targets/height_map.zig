//! Fuzz target: a `Terrain`'s height map (`terrain/height_files.zig`) — a
//! 16-bit grey PNG (`image/png_gray.zig`) or a raw run of samples. What loads
//! is measured into tiles and asked for its height everywhere a body could
//! stand, as the engine does with it. Edits keep a PNG's chunks whole, as the
//! `png` target's do.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const png_target = @import("png.zig");
const png = @import("../../image/png.zig");
const png_gray = @import("../../image/png_gray.zig");
const height_files = @import("../../terrain/height_files.zig");
const height_map = @import("../../terrain/height_map.zig");

const Allocator = std.mem.Allocator;

/// A terrain's height map (`terrain/height_files.zig`).
pub const target = fuzz.Target{
    .name = "height_map",
    .format = .binary,
    .run = runHeightMap,
    .repair = png_target.target.repair,
    .mutate = png_target.target.mutate,
    // Two bytes a sample, which 8 bits of a stream inflating 1032 times over
    // can ask for, and the tiles' ranges beside them.
    .budget = .{ .base = 16 << 20, .per_input_byte = 2 * 1032 + 64 },
};

fn runHeightMap(allocator: Allocator, input: []const u8) anyerror!void {
    if (!std.mem.startsWith(u8, input, png.signature[0..4])) {
        const side = height_files.sideOfRaw(input.len) orelse return error.NoSquare;
        const samples = try allocator.alloc(u16, @as(usize, side) * side);
        for (samples, 0..) |*sample, index| sample.* = std.mem.readInt(u16, input[index * 2 ..][0..2], .little);
        return use(allocator, side, samples);
    }
    const bytes = try allocator.dupe(u8, input);
    defer allocator.free(bytes);
    const picture = try png_gray.decode(allocator, bytes, height_map.max_side);
    if (picture.width != picture.height or picture.width < 2) {
        allocator.free(picture.samples);
        return error.NotSquare;
    }
    try use(allocator, picture.width, picture.samples);
}

fn use(allocator: Allocator, side: u32, samples: []u16) !void {
    var map = try height_map.HeightMap.init(allocator, side, samples);
    defer map.deinit();
    const whole = map.range(map.levels - 1, 0, 0);
    const scale = height_map.Scale.of(100, 1000);
    for (0..9) |row| for (0..9) |column| {
        const x = -50 + @as(f32, @floatFromInt(column)) * 12.5;
        const z = -50 + @as(f32, @floatFromInt(row)) * 12.5;
        const found = map.heightAt(scale, x, z) orelse return common.oracle("height_map: no ground on the map's own square", "", "");
        const low = @as(f32, @floatFromInt(whole.low)) * scale.unit();
        const high = @as(f32, @floatFromInt(whole.high)) * scale.unit();
        if (!(found >= low - 0.01 and found <= high + 0.01)) return common.oracle("height_map: ground outside the map's lowest and highest", "", "");
        const normal = map.normalAt(scale, x, z) orelse return common.oracle("height_map: no normal on the map's own square", "", "");
        if (!(normal[1] > 0)) return common.oracle("height_map: ground that faces down", "", "");
    };
}
