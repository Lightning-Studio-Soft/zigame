//! **A block of BC7 back into its 16 pixels**, for whoever needs a picture's numbers on the
//! CPU when only its blocks are here (`assets/small_picture.zig`), and for the tests of
//! `image/block_encode.zig`. Written from the format's layout. It reads the modes our
//! encoder writes; a block in another one, which only a damaged file has, is null.
const std = @import("std");
const block_encode = @import("block_encode.zig");

const Pixels = block_encode.Pixels;

/// The five modes the encoder writes: the halves, the bits of a colour and of
/// alpha, the extra lowest bits (a half, or an end), and a place's bits.
const Mode = struct { halves: u8, color: u8, alpha: u8, low_per_half: u8, low_per_end: u8, places: u8 };
const modes = [8]?Mode{
    null,
    .{ .halves = 2, .color = 6, .alpha = 0, .low_per_half = 1, .low_per_end = 0, .places = 3 },
    null,
    .{ .halves = 2, .color = 7, .alpha = 0, .low_per_half = 0, .low_per_end = 1, .places = 2 },
    null,
    .{ .halves = 1, .color = 7, .alpha = 8, .low_per_half = 0, .low_per_end = 0, .places = 2 },
    .{ .halves = 1, .color = 7, .alpha = 7, .low_per_half = 0, .low_per_end = 1, .places = 4 },
    .{ .halves = 2, .color = 5, .alpha = 5, .low_per_half = 0, .low_per_end = 1, .places = 2 },
};

const Reader = struct {
    value: u128,

    fn take(self: *Reader, count: u8) u8 {
        if (count == 0) return 0;
        const out: u8 = @intCast(self.value & ((@as(u128, 1) << @intCast(count)) - 1));
        self.value >>= @intCast(count);
        return out;
    }
};

fn weightOf(index: u8, bits: u8) u32 {
    return switch (bits) {
        2 => ([_]u32{ 0, 21, 43, 64 })[index],
        3 => ([_]u32{ 0, 9, 18, 27, 37, 46, 55, 64 })[index],
        else => ([_]u32{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 })[index],
    };
}

fn between(first: u8, second: u8, weight: u32) u8 {
    return @intCast((first * (64 - weight) + second * weight + 32) >> 6);
}

fn widen(value: u8, bits: u8) u8 {
    if (bits == 8) return value;
    const high = value << @intCast(8 - bits);
    return high | high >> @intCast(bits);
}

/// The 16 pixels of `bytes`, row by row.
pub fn decodeBc7(bytes: *const [16]u8) ?Pixels {
    const number = @ctz(bytes[0]);
    if (number >= modes.len) return null;
    const mode = modes[number] orelse return null;
    var reader = Reader{ .value = std.mem.readInt(u128, bytes, .little) };
    _ = reader.take(number + 1);
    const part: u8 = if (mode.halves == 2) reader.take(6) else 0;
    const rotation = if (number == 5) reader.take(2) else 0;
    var ends: [4][4]u8 = @splat(.{ 0, 0, 0, 255 });
    for (0..4) |channel| {
        const bits = if (channel == 3) mode.alpha else mode.color;
        if (bits == 0) continue;
        for (ends[0 .. mode.halves * 2]) |*end| end[channel] = reader.take(bits);
    }
    const extra = mode.low_per_half + mode.low_per_end;
    if (extra > 0) {
        var low: u8 = 0;
        for (ends[0 .. mode.halves * 2], 0..) |*end, index| {
            if (mode.low_per_end == 1 or index % 2 == 0) low = reader.take(1);
            for (end, 0..) |*value, channel| if (channel < 3 or mode.alpha > 0) {
                value.* = value.* << 1 | low;
            };
        }
    }
    for (&ends) |*end| {
        for (end, 0..) |*value, channel| {
            const bits = if (channel == 3) mode.alpha else mode.color;
            if (bits > 0) value.* = widen(value.*, bits + extra);
        }
    }
    const flags = if (mode.halves == 2) block_encode.partitions[part] else 0;
    const anchor = if (mode.halves == 2) block_encode.partition_anchors[part] else 0;
    var places: [2][16]u8 = undefined;
    for (places[0..if (number == 5) 2 else 1]) |*set| {
        for (set, 0..) |*place, pixel| place.* = reader.take(mode.places - @intFromBool(pixel == 0 or pixel == anchor));
    }
    if (number != 5) places[1] = places[0];
    var out: Pixels = undefined;
    for (&out, 0..) |*pixel, index| {
        const half: usize = flags >> @intCast(index) & 1;
        for (pixel, 0..) |*value, channel| {
            const weight = weightOf(places[@intFromBool(channel == 3)][index], mode.places);
            value.* = between(ends[half * 2][channel], ends[half * 2 + 1][channel], weight);
        }
        if (rotation > 0) std.mem.swap(u8, &pixel[3], &pixel[rotation - 1]);
    }
    return out;
}
