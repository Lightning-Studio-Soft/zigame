//! The larger of Basis Universal's two texture codecs, UASTC: sixteen bytes
//! for each 4 by 4 block, a subset of ASTC with hints for other formats, which
//! are skipped here.
//!
//! Ported from basis_universal 1.16.4 (Apache-2.0; PORTING.md).
const std = @import("std");

const Mode = struct {
    code: u7,
    code_length: u3,
    /// Bits for other formats, between the code and the block itself.
    hint_bits: u7,
    /// How the colours are packed (a row of ASTC's table of ranges).
    range: u5,
    weight_bits: u3,
    /// 4 is colour and alpha, 2 is brightness and alpha.
    parts: u3,
    subsets: u2 = 1,
    /// One channel has weights of its own: named in the block, or alpha.
    second: enum { none, named, alpha } = .none,
    patterns: []const u32 = &.{},
};

/// Mode 8 is one colour. Its other fields are not read.
const solid_mode = 8;

const modes = [19]Mode{
    .{ .code = 0x01, .code_length = 4, .hint_bits = 15, .range = 19, .weight_bits = 4, .parts = 3 },
    .{ .code = 0x35, .code_length = 6, .hint_bits = 15, .range = 20, .weight_bits = 2, .parts = 3 },
    .{ .code = 0x1D, .code_length = 5, .hint_bits = 15, .range = 8, .weight_bits = 3, .parts = 3, .subsets = 2, .patterns = &patterns_two },
    .{ .code = 0x03, .code_length = 5, .hint_bits = 15, .range = 7, .weight_bits = 2, .parts = 3, .subsets = 3, .patterns = &patterns_three },
    .{ .code = 0x13, .code_length = 5, .hint_bits = 15, .range = 12, .weight_bits = 2, .parts = 3, .subsets = 2, .patterns = &patterns_two },
    .{ .code = 0x0B, .code_length = 5, .hint_bits = 15, .range = 20, .weight_bits = 3, .parts = 3 },
    .{ .code = 0x1B, .code_length = 5, .hint_bits = 15, .range = 18, .weight_bits = 2, .parts = 3, .second = .named },
    .{ .code = 0x07, .code_length = 5, .hint_bits = 15, .range = 12, .weight_bits = 2, .parts = 3, .subsets = 2, .patterns = &patterns_other_two },
    .{ .code = 0x17, .code_length = 5, .hint_bits = 0, .range = 0, .weight_bits = 0, .parts = 4 },
    .{ .code = 0x0F, .code_length = 5, .hint_bits = 23, .range = 8, .weight_bits = 2, .parts = 4, .subsets = 2, .patterns = &patterns_two },
    .{ .code = 0x02, .code_length = 3, .hint_bits = 17, .range = 13, .weight_bits = 4, .parts = 4 },
    .{ .code = 0x00, .code_length = 2, .hint_bits = 17, .range = 13, .weight_bits = 2, .parts = 4, .second = .named },
    .{ .code = 0x06, .code_length = 3, .hint_bits = 17, .range = 19, .weight_bits = 3, .parts = 4 },
    .{ .code = 0x1F, .code_length = 5, .hint_bits = 23, .range = 20, .weight_bits = 1, .parts = 4, .second = .named },
    .{ .code = 0x0D, .code_length = 5, .hint_bits = 23, .range = 20, .weight_bits = 2, .parts = 4 },
    .{ .code = 0x05, .code_length = 7, .hint_bits = 23, .range = 20, .weight_bits = 4, .parts = 2 },
    .{ .code = 0x15, .code_length = 6, .hint_bits = 23, .range = 20, .weight_bits = 2, .parts = 2, .subsets = 2, .patterns = &patterns_two },
    .{ .code = 0x25, .code_length = 6, .hint_bits = 23, .range = 20, .weight_bits = 2, .parts = 2, .second = .alpha },
    .{ .code = 0x09, .code_length = 4, .hint_bits = 15, .range = 11, .weight_bits = 5, .parts = 3 },
};

/// Which mode a block's low seven bits name; 255 is one the format keeps for
/// later.
const mode_of: [128]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [128]u8 = @splat(255);
    for (&table, 0..) |*slot, low| for (modes, 0..) |mode, index| {
        if (low & ((1 << mode.code_length) - 1) == mode.code) slot.* = index;
    };
    break :blk table;
};

/// Which of two or three colour pairs each pixel takes: two bits a pixel, the
/// first pixel lowest.
const patterns_two = packPatterns(.{
    "0011001100110011", "0001000100010001", "1000100010001000", "0001001100110111", "1111111011101100",
    "0011011101111111", "1110110010000000", "1111111011001000", "0000000000010011", "1100100000000000",
    "0000000101111111", "1111111111101000", "1110100000000000", "1111111100000000", "0000111111111111",
    "1111111111110000", "1000111011111111", "1111111101110001", "0111001100010000", "0011000100000000",
    "0000100011001110", "1111111101110011", "1000110011001110", "0011000100010000", "1111011101110011",
    "0110011001100110", "1111000000001111", "1010101010101010", "1111000011110000", "1001001101101100",
});
const patterns_three = packPatterns(.{
    "0000000011221122", "1111111100002222", "1111000000002222", "1111222200000000", "1120112011201120", "0112011201120112",
    "0211021102110211", "2000200021112111", "2012201220122012", "1111000022221111", "0022001100110022",
});
const patterns_other_two = packPatterns(.{
    "0000111100000000", "0010001000100010", "1100110010000000", "0000000100110011", "1111111100001111",
    "0100010001000100", "0001001111111111", "0111001100110011", "1100000000111100", "0111011100000000",
    "0000000011101110", "1100000000001100", "0111001100000000", "0000000111111111", "1111111111110110",
    "1100110011001000", "1111111110001000", "0011011011001000", "1111011100000000",
});

fn packPatterns(comptime drawn: anytype) [drawn.len]u32 {
    @setEvalBranchQuota(10_000);
    var out: [drawn.len]u32 = @splat(0);
    for (&out, drawn) |*pattern, text| for (text, 0..) |digit, pixel| {
        pattern.* |= @as(u32, digit - '0') << (pixel * 2);
    };
    return out;
}

/// How ASTC packs a number: some bits, with a digit of three or of five above
/// them. `spread` and `step` are how the digit and bits become 0 to 255.
const Range = struct { bits: u4, digit: u3 = 1, spread: []const u8 = "", step: u32 = 0 };

fn rangeOf(index: u5) Range {
    return switch (index) {
        7 => .{ .bits = 2, .digit = 3, .spread = "b000b0bb0", .step = 93 },
        8 => .{ .bits = 4 },
        11 => .{ .bits = 5 },
        12 => .{ .bits = 3, .digit = 5, .spread = "cb0000cbc", .step = 26 },
        13 => .{ .bits = 4, .digit = 3, .spread = "dcb000dcb", .step = 22 },
        18 => .{ .bits = 5, .digit = 5, .spread = "edcb0000e", .step = 6 },
        19 => .{ .bits = 6, .digit = 3, .spread = "fedcb000f", .step = 5 },
        20 => .{ .bits = 8 },
        else => .{ .bits = 0 },
    };
}

const unpacked: [21][256]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var table: [21][256]u8 = @splat(@splat(0));
    for (&table, 0..) |*row, index| {
        const range = rangeOf(index);
        if (range.bits == 0) continue;
        for (0..@as(usize, range.digit) << range.bits) |value| row[value] = unpack(range, value);
    }
    break :blk table;
};

fn unpack(range: Range, value: u32) u8 {
    const low = value & ((@as(u32, 1) << range.bits) - 1);
    if (range.digit == 1) return switch (range.bits) {
        4 => low * 17,
        5 => low << 3 | low >> 2,
        else => low,
    };
    var between: u32 = 0;
    for (range.spread) |letter| between = between << 1 | if (letter == '0') 0 else low >> (letter - 'a') & 1;
    const turned: u32 = if (low & 1 == 1) 511 else 0;
    return (turned & 0x80) | (((value >> range.bits) * range.step + between) ^ turned) >> 2;
}

const weights = [6][]const u8{
    &.{},
    &.{ 0, 64 },
    &.{ 0, 21, 43, 64 },
    &.{ 0, 9, 18, 27, 37, 46, 55, 64 },
    &.{ 0, 4, 8, 12, 17, 21, 25, 29, 35, 39, 43, 47, 52, 56, 60, 64 },
    &.{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 34, 36, 38, 40, 42, 44, 46, 48, 50, 52, 54, 56, 58, 60, 62, 64 },
};

const BlockBits = struct {
    left: u128,

    fn read(self: *BlockBits, count: u7) u32 {
        defer self.left >>= count;
        return @truncate(self.left & ((@as(u128, 1) << count) - 1));
    }
};

/// The sixteen pixels of one block, or an error for a mode or pattern the
/// format does not have.
pub fn decodeBlock(bytes: *const [16]u8) error{BadData}![16][4]u8 {
    var bits = BlockBits{ .left = std.mem.readInt(u128, bytes, .little) };
    const index = mode_of[bytes[0] & 0x7F];
    if (index >= modes.len) return error.BadData;
    const mode = &modes[index];
    _ = bits.read(mode.code_length);
    if (index == solid_mode) {
        var color: [4]u8 = undefined;
        for (&color) |*part| part.* = @intCast(bits.read(8));
        return @splat(color);
    }
    _ = bits.read(mode.hint_bits);

    var pattern: u32 = 0;
    if (mode.subsets > 1) {
        const named = bits.read(if (mode.subsets == 2) 5 else 4);
        if (named >= mode.patterns.len) return error.BadData;
        pattern = mode.patterns[named];
    }
    const second: ?usize = switch (mode.second) {
        .none => null,
        .named => bits.read(2),
        .alpha => 3,
    };

    // The digits of three or five come first, several to a number, then each
    // value's plain bits.
    const range = rangeOf(mode.range);
    const count = @as(usize, mode.parts) * 2 * mode.subsets;
    var values: [18]u32 = @splat(0);
    if (range.digit > 1) {
        const bundle: usize = if (range.digit == 3) 5 else 3;
        const sizes: []const u7 = if (range.digit == 3) &.{ 2, 4, 5, 7, 8 } else &.{ 3, 5, 7 };
        var at: usize = 0;
        while (at < count) : (at += bundle) {
            const here = @min(bundle, count - at);
            var digits = bits.read(sizes[here - 1]);
            for (values[at..][0..here]) |*value| {
                value.* = digits % range.digit << range.bits;
                digits /= range.digit;
            }
        }
    }
    var ends: [3][2][4]u8 = @splat(@splat(@splat(255)));
    for (values[0..count], 0..) |*value, at| {
        value.* |= bits.read(range.bits);
        const ended = unpacked[mode.range][value.*];
        const pair = &ends[at / 2 / mode.parts][at % 2];
        const part = at / 2 % mode.parts;
        if (mode.parts > 2) {
            pair[part] = ended;
        } else if (part == 0) {
            pair[0..3].* = @splat(ended);
        } else pair[3] = ended;
    }

    var out: [16][4]u8 = undefined;
    var met: [3]bool = @splat(false);
    for (&out, 0..) |*pixel, at| {
        const subset = pattern >> @intCast(at * 2) & 3;
        // The first pixel of a subset has a weight below half, so a bit less.
        const width = mode.weight_bits - @intFromBool(!met[subset]);
        met[subset] = true;
        const first = weights[mode.weight_bits][bits.read(width)];
        const other = if (second != null) weights[mode.weight_bits][bits.read(width)] else first;
        for (pixel, ends[subset][0], ends[subset][1], 0..) |*value, low, high, part| {
            const weight: u32 = if (part == second) other else first;
            value.* = @intCast((low * @as(u32, 257) * (64 - weight) + high * @as(u32, 257) * weight + 32) >> 14);
        }
    }
    return out;
}
