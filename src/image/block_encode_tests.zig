//! `image/block_encode.zig`: what the blocks decode to is what the encoder said
//! it would be, by a decoder written from the format's layout
//! (`image/block_decode.zig`; `gpu/block_texture_tests.zig` asks the graphics card the same).
const std = @import("std");
const block_encode = @import("block_encode.zig");
const block_decode = @import("block_decode.zig");

const Pixels = block_encode.Pixels;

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
            const shown = block_decode.decodeBc7(&encoded.bytes).?;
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
        try std.testing.expectEqual(pixels, block_decode.decodeBc7(&encoded.bytes).?);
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
