//! The quantisation primitives: bits round-trip at every width and offset,
//! varints and zigzag keep small numbers small, fixed point is within half a
//! quantum, smallest-three quaternions are within 0.2°, bounded floats within
//! half a step — and a hostile stream is `Truncated`, never a crash.
const std = @import("std");
const quantize = @import("quantize.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

test "bits of every width round-trip at every offset" {
    var buffer: [64]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    var widths: [120]u7 = undefined;
    var values: [120]u64 = undefined;
    var total: usize = 0;
    for (&widths, &values) |*width, *value| {
        width.* = random.intRangeAtMost(u7, 1, 13);
        if (total + width.* > buffer.len * 8) {
            width.* = 0;
            value.* = 0;
            continue;
        }
        value.* = random.int(u64) & ((@as(u64, 1) << @intCast(width.*)) - 1);
        writer.bits(value.*, width.*);
        total += width.*;
    }
    try expect(!writer.overflow);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    for (widths, values) |width, value| {
        if (width == 0) continue;
        try expectEqual(value, try reader.bits(width));
    }
    // A full 64-bit word too.
    var wide: [8]u8 = undefined;
    var word_writer = quantize.BitWriter.init(&wide);
    word_writer.bits(0xDEAD_BEEF_0123_4567, 64);
    var word_reader = quantize.BitReader.init(&wide);
    try expectEqual(@as(u64, 0xDEAD_BEEF_0123_4567), try word_reader.bits(64));
}

test "writing past the buffer sets overflow and reading past the stream is Truncated" {
    var buffer: [2]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    writer.bits(0xff, 8);
    writer.bits(0x1ff, 9);
    try expect(writer.overflow);
    var reader = quantize.BitReader.init(buffer[0..1]);
    _ = try reader.bits(8);
    try expectError(error.Truncated, reader.bits(1));
    // A varint that never ends.
    const endless = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    var runaway = quantize.BitReader.init(&endless);
    try expectError(error.Truncated, runaway.varint());
}

test "varints and zigzag keep small numbers small and every number exact" {
    var buffer: [256]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    const unsigned = [_]u64{ 0, 1, 127, 128, 300, 1 << 35, std.math.maxInt(u64) };
    const signed_values = [_]i64{ 0, -1, 1, -64, 63, -1000, 1000, std.math.minInt(i64), std.math.maxInt(i64) };
    for (unsigned) |value| writer.varint(value);
    for (signed_values) |value| writer.signed(value);
    try expect(!writer.overflow);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    for (unsigned) |value| try expectEqual(value, try reader.varint());
    for (signed_values) |value| try expectEqual(value, try reader.signed());
    // One group (8 bits) for anything within ±63.
    var small: [4]u8 = undefined;
    var small_writer = quantize.BitWriter.init(&small);
    small_writer.signed(-63);
    try expectEqual(@as(usize, 8), small_writer.bit);
}

test "fixed point is within half a quantum and a NaN is zero" {
    const quantum: f32 = 0.001;
    const samples = [_]f32{ 0, 0.0004, 0.0006, -3.14159, 1234.5678, -0.0005 };
    for (samples) |value| {
        const back = quantize.fromFixed(quantize.toFixed(value, quantum), quantum);
        try expect(@abs(back - value) <= quantum * 0.5 + 1e-4 * @abs(value));
    }
    try expectEqual(@as(i32, 0), quantize.toFixed(std.math.nan(f32), quantum));
    try expectEqual(@as(i32, 0), quantize.toFixed(std.math.inf(f32), quantum));
    // Held to the i32 range, not a panic.
    try expect(quantize.toFixed(1.0e30, quantum) > 2_000_000_000);
}

test "smallest-three quaternions are within 0.2 degree and keep exact zeros" {
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    var worst: f32 = 0;
    var count: usize = 0;
    while (count < 2000) : (count += 1) {
        var lanes: [4]f32 = undefined;
        var length_squared: f32 = 0;
        for (&lanes) |*lane| {
            lane.* = random.float(f32) * 2 - 1;
            length_squared += lane.* * lane.*;
        }
        if (length_squared < 1e-6) continue;
        for (&lanes) |*lane| lane.* /= @sqrt(length_squared);
        const back = quantize.unpackQuaternion(quantize.packQuaternion(lanes));
        // q and -q are one rotation: the angle between them is 2 acos |dot|.
        var dot: f32 = 0;
        for (lanes, back) |a, b| dot += a * b;
        const angle = 2 * std.math.acos(@min(@abs(dot), 1.0));
        worst = @max(worst, angle);
    }
    try expect(worst < std.math.degreesToRadians(0.2));
    // The identity comes back exactly, and so does a quarter turn about Y.
    try expectEqual([4]f32{ 0, 0, 0, 1 }, quantize.unpackQuaternion(quantize.packQuaternion(.{ 0, 0, 0, 1 })));
    const quarter = quantize.unpackQuaternion(quantize.packQuaternion(.{ 0, 0.70710678, 0, 0.70710678 }));
    try expectEqual(@as(f32, 0), quarter[0]);
    try expectEqual(@as(f32, 0), quarter[2]);
    // Nothing usable is the identity.
    try expectEqual([4]f32{ 0, 0, 0, 1 }, quantize.unpackQuaternion(quantize.packQuaternion(.{ 0, 0, 0, 0 })));
}

test "a bounded float is within half a step and a wide range goes whole" {
    try expectEqual(@as(u7, 16), quantize.boundedBits(0, 2));
    try expectEqual(@as(u7, 24), quantize.boundedBits(0, 100_000));
    try expectEqual(@as(u7, 0), quantize.boundedBits(0, 1e9));
    try expectEqual(@as(u7, 0), quantize.boundedBits(-std.math.inf(f64), 0));
    const bits: u7 = 16;
    const samples = [_]f64{ 0, 0.3, 1.99999, 2, 5, -1 };
    for (samples) |value| {
        const back = quantize.fromBounded(quantize.toBounded(value, 0, 2, bits), 0, 2, bits);
        try expect(@abs(back - std.math.clamp(value, 0, 2)) <= quantize.boundedStep(0, 2, bits) / 2);
    }
    // The step is within twice the finest the bits could give.
    try expect(quantize.boundedStep(0, 2, bits) < 2 * 2.0 / 65534.0);
}

test "a whole number in a range comes out as it went in, and so do both its ends" {
    const Range = struct { min: f64, max: f64 };
    // Health, a volume, a rate of fire, a temperature.
    for ([_]Range{ .{ .min = 0, .max = 1_000_000 }, .{ .min = 0, .max = 1 }, .{ .min = 0.01, .max = 100 }, .{ .min = -40, .max = 60 } }) |range| {
        const bits = quantize.boundedBits(range.min, range.max);
        for ([_]f64{ range.min, range.max }) |end| {
            try expectEqual(end, quantize.fromBounded(quantize.toBounded(end, range.min, range.max, bits), range.min, range.max, bits));
        }
        var whole = @ceil(range.min);
        while (whole <= range.max) : (whole += @max(1, @floor(range.max / 997))) {
            try expectEqual(whole, quantize.fromBounded(quantize.toBounded(whole, range.min, range.max, bits), range.min, range.max, bits));
        }
        // Everything the wire can say is inside the range.
        const most = quantize.fromBounded((@as(u64, 1) << @intCast(bits)) - 1, range.min, range.max, bits);
        try expect(most >= range.min and most <= range.max);
    }
    // No range to speak of: its own bits.
    try expectEqual(@as(u7, 0), quantize.boundedBits(5, 5 + 1.0e-300));
}

test "colour lanes are bytes" {
    try expectEqual(@as(u64, 255), quantize.toByte(1));
    try expectEqual(@as(u64, 0), quantize.toByte(-3));
    try expectEqual(@as(f32, 1), quantize.fromByte(255));
}
