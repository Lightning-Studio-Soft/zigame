//! `image/block_encode.zig`: what the blocks decode to is what the encoder said
//! it would be, by a decoder written from the format's layout here
//! (`gpu/block_texture_tests.zig` asks the graphics card the same).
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

fn between(a: u8, b: u8, weight: u32) u8 {
    return @intCast((a * (64 - weight) + b * weight + 32) >> 6);
}

fn widen(value: u8, bits: u8) u8 {
    if (bits == 8) return value;
    const high = value << @intCast(8 - bits);
    return high | high >> @intCast(bits);
}

pub fn decodeBc7(bytes: *const [16]u8) Pixels {
    var reader = Reader{ .value = std.mem.readInt(u128, bytes, .little) };
    var number: usize = 0;
    while (reader.take(1) == 0) number += 1;
    const mode = modes[number].?;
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

/// The eight steps of one channel of BC5, in float as a GPU shows them.
pub fn decodeLine(bits: u64) [16]f32 {
    const first: f32 = @floatFromInt(bits & 255);
    const second: f32 = @floatFromInt(bits >> 8 & 255);
    std.debug.assert(first > second);
    var out: [16]f32 = undefined;
    for (&out, 0..) |*value, pixel| {
        const place = bits >> @intCast(16 + pixel * 3) & 7;
        const along: f32 = if (place < 2) @floatFromInt(place * 7) else @floatFromInt(place - 1);
        value.* = (first * (7 - along) + second * along) / 7;
    }
    return out;
}

fn apart(a: *const Pixels, b: *const Pixels) f32 {
    var total: f32 = 0;
    for (a, b) |x, y| {
        for (x, y) |p, q| {
            const off = @as(f32, @floatFromInt(p)) - @as(f32, @floatFromInt(q));
            total += off * off;
        }
    }
    return total;
}

/// Blocks of the kinds pictures are made of, from the same numbers every time.
pub const Sample = struct {
    random: std.Random.DefaultPrng = .init(7),

    pub const Kind = enum { flat, ramp, edge, ramp_and_edge, grain, noise, cutout, glass };

    pub fn next(self: *Sample, kind: Kind) Pixels {
        const random = self.random.random();
        var a: [4]f32 = undefined;
        var b: [4]f32 = undefined;
        for (&a, &b) |*x, *y| {
            x.* = random.float(f32) * 255;
            y.* = random.float(f32) * 255;
        }
        if (kind != .glass) a[3] = 255;
        const angle = random.float(f32) * std.math.tau;
        const direction = [2]f32{ @cos(angle) / 3, @sin(angle) / 3 };
        const at = random.float(f32) * 2 - 1;
        var out: Pixels = undefined;
        for (&out, 0..) |*pixel, index| {
            const x: f32 = @floatFromInt(index % 4);
            const y: f32 = @floatFromInt(index / 4);
            const along = x * direction[0] + y * direction[1];
            const far = along > at;
            for (pixel, 0..) |*value, channel| {
                const ramp = a[channel] + (b[channel] - a[channel]) * std.math.clamp(along * 0.2 + 0.5, 0, 1) * 0.3;
                const shown = switch (kind) {
                    .flat => a[channel],
                    .ramp, .glass => ramp,
                    .edge => if (far) a[channel] else b[channel],
                    .ramp_and_edge => if (far) ramp else b[channel] + along * 12,
                    .grain => ramp + (random.float(f32) - 0.5) * 24,
                    .noise => random.float(f32) * 255,
                    .cutout => ramp,
                };
                value.* = @intFromFloat(@round(std.math.clamp(shown, 0, 255)));
            }
            if (kind == .cutout) pixel[3] = if (far) 255 else 0 else if (kind != .glass) pixel[3] = 255;
        }
        return out;
    }
};

test "block_encode: every block decodes to what the encoder said, and how close each kind comes" {
    var sample = Sample{};
    for (std.enums.values(Sample.Kind)) |kind| {
        var total: f32 = 0;
        const count = 400;
        for (0..count) |_| {
            const pixels = sample.next(kind);
            const encoded = block_encode.encodeBc7(&pixels);
            const shown = decodeBc7(&encoded.bytes);
            const err = apart(&pixels, &shown);
            try std.testing.expectEqual(encoded.err, err);
            if (pixels[0][3] == 255 and kind != .cutout and kind != .glass) {
                for (shown) |pixel| try std.testing.expectEqual(@as(u8, 255), pixel[3]);
            }
            total += err;
        }
        const rms = @sqrt(total / count / 64);
        const most: f32 = switch (kind) {
            .flat => 0,
            .ramp, .edge, .glass => 0.6,
            .ramp_and_edge, .cutout => 1,
            .grain => 3.5,
            .noise => 35,
        };
        try std.testing.expect(rms <= most);
    }
}

test "block_encode: a block that parts in two is tried both of the ways that lie closest" {
    // A hard edge between two ramps, where the way that lies closest is not always the one that
    // shows it best. With the closest one tried twice this comes to 0.725.
    var sample = Sample{};
    var total: f64 = 0;
    const count = 4000;
    for (0..count) |_| total += block_encode.encodeBc7(&sample.next(.ramp_and_edge)).err;
    const rms = @sqrt(total / count / 64);
    errdefer std.debug.print("off by {d:.4} of 255, root mean square\n", .{rms});
    try std.testing.expect(rms < 0.71);
}

test "block_encode: every value of a flat block comes back exactly" {
    for (0..256) |value| {
        const level: u8 = @intCast(value);
        const pixels: Pixels = @splat(.{ level, 255 - level, level / 2, level });
        const encoded = block_encode.encodeBc7(&pixels);
        try std.testing.expectEqual(pixels, decodeBc7(&encoded.bytes));
        try std.testing.expectEqual(@as(f32, 0), encoded.err);
    }
}

test "block_encode: one number in half the bytes is a normal's first channel" {
    var random = std.Random.DefaultPrng.init(4);
    for (0..300) |_| {
        var values: [16]f32 = undefined;
        var pairs: [16][2]f32 = undefined;
        for (&values, &pairs) |*value, *pair| {
            value.* = random.random().float(f32) * 255;
            pair.* = .{ value.*, 0 };
        }
        const encoded = block_encode.encodeBc4(&values);
        try std.testing.expectEqualSlices(u8, block_encode.encodeBc5(&pairs).bytes[0..8], &encoded.bytes);
        var total: f32 = 0;
        for (decodeLine(std.mem.readInt(u64, &encoded.bytes, .little)), values) |shown, value| total += (shown - value) * (shown - value);
        try std.testing.expectApproxEqAbs(encoded.err, total, 0.01 + total * 1e-4);
    }
}

test "block_encode: a normal's two channels decode to what the encoder said, a flat one within half a level" {
    var random = std.Random.DefaultPrng.init(3);
    for (0..500) |round| {
        var values: [16][2]f32 = undefined;
        const slope = random.random().float(f32) * 10;
        for (&values, 0..) |*pair, index| {
            const along: f32 = @floatFromInt(index % 4 + index / 4);
            pair.* = if (round == 0) .{ 127.5, 255 } else .{ 100 + along * slope, random.random().float(f32) * 255 };
        }
        const encoded = block_encode.encodeBc5(&values);
        var total: f32 = 0;
        for (0..2) |channel| {
            const shown = decodeLine(std.mem.readInt(u64, encoded.bytes[channel * 8 ..][0..8], .little));
            for (shown, values) |value, pair| {
                const off = value - pair[channel];
                total += off * off;
                if (round == 0) try std.testing.expect(@abs(off) <= 0.5);
                if (channel == 0) try std.testing.expect(@abs(off) <= 5);
            }
        }
        try std.testing.expectApproxEqAbs(encoded.err, total, 0.01 + total * 1e-4);
    }
}
