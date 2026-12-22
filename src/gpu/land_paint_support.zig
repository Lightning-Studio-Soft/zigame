//! **Ground to paint a test's landscape with**: grass, grey stone and red rock in
//! beds, each a picture that repeats without a seam and the bumps that go with it,
//! made by rule so that a test needs no file. The beds of the red rock lie level on
//! a wall whose picture stands upright.
const std = @import("std");
const png = @import("../image/png.zig");

/// Texels across a picture.
const side = 128;

pub const Paint = enum {
    grass,
    stone,
    rock,

    const Spot = struct { bump: f32, color: [3]f32 };

    fn at(self: Paint, across: f32, down: f32) Spot {
        const fine = blots(across, down, 40, 1);
        const middling = blots(across, down, 14, 2);
        const coarse = blots(across, down, 5, 3);
        switch (self) {
            .grass => {
                const tuft = 0.5 * fine + 0.3 * middling + 0.2 * coarse;
                return .{ .bump = 0.6 * tuft, .color = between(.{ 34, 60, 20 }, .{ 118, 146, 62 }, tuft) };
            },
            .stone => {
                const grain = 0.35 * fine + 0.45 * middling + 0.2 * coarse;
                return .{ .bump = grain, .color = between(.{ 74, 73, 71 }, .{ 166, 162, 152 }, grain) };
            },
            .rock => {
                const beds = 0.5 + 0.5 * @sin(std.math.tau * (5 * down + 0.5 * coarse));
                const grain = 0.5 * beds + 0.3 * middling + 0.2 * fine;
                return .{ .bump = grain, .color = between(.{ 92, 34, 22 }, .{ 204, 108, 66 }, grain) };
            },
        }
    }
};

fn between(dark: [3]f32, light: [3]f32, share: f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, dark, light) |*channel, from, to| channel.* = from + (to - from) * share;
    return out;
}

/// Smooth noise from 0 to 1 that repeats without a seam, `cells` knots across.
fn blots(across: f32, down: f32, cells: u32, seed: u32) f32 {
    const wide: f32 = @floatFromInt(cells);
    const column = @floor(across * wide);
    const row = @floor(down * wide);
    const right = eased(across * wide - column);
    const below = eased(down * wide - row);
    const left: u32 = @intFromFloat(@mod(column, wide));
    const top: u32 = @intFromFloat(@mod(row, wide));
    const upper = knot(left, top, cells, seed) * (1 - right) + knot(left + 1, top, cells, seed) * right;
    const lower = knot(left, top + 1, cells, seed) * (1 - right) + knot(left + 1, top + 1, cells, seed) * right;
    return upper * (1 - below) + lower * below;
}

fn eased(share: f32) f32 {
    return share * share * (3 - 2 * share);
}

fn knot(column: u32, row: u32, cells: u32, seed: u32) f32 {
    var bits = ((column % cells) *% 0x9E3779B1) ^ ((row % cells) *% 0x85EBCA6B) ^ (seed *% 0xC2B2AE35);
    bits = (bits ^ (bits >> 15)) *% 0x2C1B3C6D;
    bits = (bits ^ (bits >> 12)) *% 0x297A2D39;
    bits ^= bits >> 15;
    return @as(f32, @floatFromInt(bits & 0xffff)) / 65535;
}

/// Writes `<name>.png`, `<name>_bumps.png` and the material `<name>.json` that wears
/// both, repeated `repeats` times across a mesh's UVs, into `folder`, which a
/// material calls `assets`.
pub fn write(allocator: std.mem.Allocator, io: std.Io, folder: std.Io.Dir, paint: Paint, name: []const u8, repeats: f32) !void {
    const color = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(color);
    const bumps = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(bumps);
    const texel = 1.0 / @as(f32, side);
    for (0..side) |row| for (0..side) |column| {
        const across = (@as(f32, @floatFromInt(column)) + 0.5) * texel;
        const down = (@as(f32, @floatFromInt(row)) + 0.5) * texel;
        const here = paint.at(across, down);
        // Green leans up the picture, which is against v.
        const lean_right = (here.bump - paint.at(across + texel, down).bump) * 5;
        const lean_up = (paint.at(across, down + texel).bump - here.bump) * 5;
        const long = 1 / @sqrt(lean_right * lean_right + lean_up * lean_up + 1);
        const index = (row * side + column) * 4;
        for (here.color, color[index..][0..3]) |value, *out| out.* = @round(value);
        for ([3]f32{ lean_right * long, lean_up * long, long }, bumps[index..][0..3]) |value, *out| out.* = @round(127.5 + 127.5 * value);
        color[index + 3] = 255;
        bumps[index + 3] = 255;
    };
    var text: [320]u8 = undefined;
    for ([2][]const u8{ color, bumps }, [2][]const u8{ "", "_bumps" }) |pixels, suffix| {
        const file = try png.encodeRgba(allocator, side, side, pixels);
        defer allocator.free(file);
        try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&text, "{s}{s}.png", .{ name, suffix }), .data = file });
    }
    var path: [80]u8 = undefined;
    const material = try std.fmt.bufPrint(&text, "{{\"base_color_texture\": \"assets/{s}.png\", \"normal_texture\": \"assets/{s}_bumps.png\", \"roughness\": 0.95, \"uv_scale\": [{d}, {d}]}}", .{ name, name, repeats, repeats });
    try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path, "{s}.json", .{name}), .data = material });
}
