//! **The heights a normal map's slopes add up to** (docs/RENDERING.md → "Depth
//! in a surface"), for a surface that is to have depth and comes without a
//! height map.
//!
//! - A normal map says how every spot leans, not how high it is. The surface
//!   whose slopes come closest to all of them at once is one division for each
//!   wave of the picture (Frankot and Chellappa 1988, "A Method for Enforcing
//!   Integrability in Shape from Shading Algorithms"): transform, divide,
//!   transform back.
//! - It repeats, as the picture does: the left edge goes on from the right one.
//! - Waves about as long as the picture itself are held back. A map's slopes are
//!   off by half a level of 255 everywhere, which adds up over a long way, and
//!   a bulge as wide as the tile would use the depth its stones are to have.
//! - Tangent-space maps with green up, as glTF, OpenGL and Blender have them.
//!
//! Pure: no GPU. Core tier.
const std = @import("std");
const Image = @import("picture.zig").Image;

const Allocator = std.mem.Allocator;

/// The longest side of the answer. How deep a spot is needs fewer texels than
/// how it leans.
pub const most_side = 1024;

/// A steeper slope is a wall, or noise.
const steepest = 6;
/// Waves as long as the picture over this are held back to half.
const long_waves = 1.5;
/// So many of the texels may be deeper, or higher, than the range runs.
const outliers = 0.002;
/// Heights that differ by less, in texels, are a flat picture.
const flat = 0.02;

/// The heights of the picture `normals`, white the highest, as a gray picture
/// whose sides are powers of two. The caller owns it.
pub fn fromNormals(allocator: Allocator, normals: *const Image) error{OutOfMemory}!Image {
    const width = sideFor(normals.width);
    const height = sideFor(normals.height);
    const count = @as(usize, width) * height;
    const field = try allocator.alloc(Wave, count);
    defer allocator.free(field);
    const other = try allocator.alloc(Wave, count);
    defer allocator.free(other);
    const turns = try allocator.alloc(Wave, @max(width, height) / 2 + 1);
    defer allocator.free(turns);

    try gather(allocator, field, normals, width, height);
    both(field, other, width, height, turns, 1);
    // `other` holds the waves now, column by column.
    heightsOf(other, field, width, height);
    both(field, other, height, width, turns, -1);

    const rgba = try allocator.alloc(u8, count * 4);
    shade(other, rgba);
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// The largest power of two that is no more than `side`.
fn sideFor(side: u32) u32 {
    return @as(u32, 1) << std.math.log2_int(u32, std.math.clamp(side, 1, most_side));
}

/// One value, or one wave: its real and its imaginary part.
const Wave = @Vector(2, f32);

fn times(a: Wave, b: Wave) Wave {
    return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
}

/// How the height changes from each texel of the answer to the next one across
/// (real) and down (imaginary), averaged over the texels it stands for.
fn gather(allocator: Allocator, field: []Wave, normals: *const Image, width: u32, height: u32) error{OutOfMemory}!void {
    @memset(field, .{ 0, 0 });
    const counts = try allocator.alloc(f32, field.len);
    defer allocator.free(counts);
    @memset(counts, 0);
    for (0..normals.height) |y| {
        const row = y * height / normals.height * width;
        for (0..normals.width) |x| {
            const texel = normals.rgba[(y * normals.width + x) * 4 ..][0..3];
            var normal: [3]f32 = undefined;
            for (&normal, texel) |*part, stored| part.* = @as(f32, @floatFromInt(stored)) / 127.5 - 1;
            const up = @max(normal[2], 0.05);
            const at = row + x * width / normals.width;
            field[at] += Wave{ std.math.clamp(-normal[0] / up, -steepest, steepest), std.math.clamp(normal[1] / up, -steepest, steepest) };
            counts[at] += 1;
        }
    }
    const across = @as(f32, @floatFromInt(normals.width)) / @as(f32, @floatFromInt(width));
    const down = @as(f32, @floatFromInt(normals.height)) / @as(f32, @floatFromInt(height));
    for (field, counts) |*slot, held| slot.* *= Wave{ across / held, down / held };
}

/// Both directions of `field`, `width` by `height`, into `out` with its rows
/// and columns changed over. `sign` -1 goes back.
fn both(field: []Wave, out: []Wave, width: u32, height: u32, turns: []Wave, sign: f32) void {
    lines(field, width, turns, sign);
    for (0..height) |y| {
        for (0..width) |x| out[x * height + y] = field[y * width + x];
    }
    lines(out, height, turns, sign);
}

/// The Fourier transform of each line of `length`, in place.
fn lines(field: []Wave, length: u32, turns: []Wave, sign: f32) void {
    if (length < 2) return;
    for (turns[0 .. length / 2], 0..) |*turn, index| {
        const angle = -std.math.tau * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(length));
        turn.* = .{ @cos(angle), @sin(angle) * sign };
    }
    var start: usize = 0;
    while (start < field.len) : (start += length) transform(field[start..][0..length], turns);
}

/// Cooley and Tukey's, over a power of two.
fn transform(line: []Wave, turns: []const Wave) void {
    var mirrored: usize = 0;
    for (1..line.len) |index| {
        var bit = line.len >> 1;
        while (mirrored & bit != 0) : (bit >>= 1) mirrored ^= bit;
        mirrored ^= bit;
        if (index < mirrored) std.mem.swap(Wave, &line[index], &line[mirrored]);
    }
    var half: usize = 1;
    while (half < line.len) : (half *= 2) {
        const stride = line.len / (half * 2);
        var start: usize = 0;
        while (start < line.len) : (start += half * 2) {
            for (line[start..][0..half], line[start + half ..][0..half], 0..) |*near, *far, index| {
                const turned = times(far.*, turns[index * stride]);
                far.* = near.* - turned;
                near.* += turned;
            }
        }
    }
}

/// From the waves of the slopes to those of the heights. Both are laid out
/// column by column.
fn heightsOf(slopes: []const Wave, heights: []Wave, width: u32, height: u32) void {
    for (0..width) |column| {
        const across = waveOf(column, width);
        for (0..height) |row| {
            const down = waveOf(row, height);
            const at = column * height + row;
            const a = slopes[at];
            // The two slopes were packed into one number; the wave the other way
            // round tells them apart.
            const opposite = slopes[(width - column) % width * height + (height - row) % height];
            const b = Wave{ opposite[0], -opposite[1] };
            const half: Wave = @splat(0.5);
            const slope_across = (a + b) * half;
            const rest = (a - b) * half;
            const slope_down = Wave{ rest[1], -rest[0] };
            const wave = Wave{ across * std.math.tau / @as(f32, @floatFromInt(width)), down * std.math.tau / @as(f32, @floatFromInt(height)) };
            const length = @reduce(.Add, wave * wave);
            if (length == 0) {
                heights[at] = .{ 0, 0 };
                continue;
            }
            const sum = slope_across * @as(Wave, @splat(wave[0])) + slope_down * @as(Wave, @splat(wave[1]));
            const waves = across * across + down * down;
            const kept = waves / (waves + long_waves * long_waves) / length;
            heights[at] = Wave{ sum[1], -sum[0] } * @as(Wave, @splat(kept));
        }
    }
}

/// How many waves of the picture line `index` stands for, 0 for the shortest
/// one, which has no direction.
fn waveOf(index: usize, side: u32) f32 {
    if (index * 2 == side) return 0;
    const signed: f32 = @floatFromInt(index);
    return if (index * 2 < side) signed else signed - @as(f32, @floatFromInt(side));
}

/// Black to white over the range nearly all of `heights` are in.
fn shade(heights: []const Wave, rgba: []u8) void {
    var low = std.math.inf(f32);
    var high = -std.math.inf(f32);
    for (heights) |value| {
        low = @min(low, value[0]);
        high = @max(high, value[0]);
    }
    const scale = 1 / @as(f32, @floatFromInt(heights.len));
    if (!((high - low) * scale > flat)) return @memset(rgba, 255);
    var bins: [1024]u32 = @splat(0);
    const step = (high - low) / @as(f32, bins.len);
    for (heights) |value| bins[@min(@as(usize, @intFromFloat((value[0] - low) / step)), bins.len - 1)] += 1;
    const spare: u32 = @intFromFloat(@as(f32, @floatFromInt(heights.len)) * outliers);
    var first: usize = 0;
    var gone: u32 = bins[0];
    while (gone <= spare and first < bins.len - 1) : (gone += bins[first]) first += 1;
    var last: usize = bins.len - 1;
    gone = bins[last];
    while (gone <= spare and last > first) : (gone += bins[last]) last -= 1;
    const bottom = low + @as(f32, @floatFromInt(first)) * step;
    const range = @as(f32, @floatFromInt(last + 1 - first)) * step;
    for (heights, 0..) |value, index| {
        const level: u8 = @intFromFloat(@round(std.math.clamp((value[0] - bottom) / range, 0, 1) * 255));
        rgba[index * 4 ..][0..4].* = .{ level, level, level, 255 };
    }
}

test {
    _ = @import("relief_tests.zig");
}
