//! **A picture written as a JPEG**: baseline, 4:2:0, the standard Huffman
//! tables — what every viewer, and every player's Motion JPEG decoder, reads.
//! The engine writes one per frame of a recording's video (`video/avi.zig`);
//! `jpeg.zig` reads them back. `encodeChannels` writes the other kind: three
//! channels that hold numbers and not colours, each on its own.
//!
//! Written from the format's own description (ITU-T T.81): colours to YCbCr,
//! the two colour planes at half size, an 8x8 cosine transform (Arai, Agui and
//! Nakajima's, whose scaling is folded into the quantisation), and the entropy
//! coding of Annex F. Eight pixels at a time where the lanes allow it, since a
//! ten-second recording is three hundred of these.
//!
//! Pure: no GPU, no file.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Lanes = @Vector(8, f32);
/// Eight rows (or columns) of eight samples.
const Block = [8]Lanes;

pub const Error = error{
    /// A side of zero or past the format's 65,535.
    InvalidSize,
    /// Fewer bytes than `width * height * 4`.
    ShortImage,
    OutOfMemory,
};

/// Zigzag position -> natural index (row * 8 + column).
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// The specification's example tables (Annex K), natural order.
const luma_steps = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
};
const chroma_steps = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
};

/// A Huffman table as the file carries it: codes per length, then symbols.
const TableSpec = struct { counts: [16]u8, symbols: []const u8 };

const dc_luma: TableSpec = .{
    .counts = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 },
    .symbols = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
const dc_chroma: TableSpec = .{
    .counts = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 },
    .symbols = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
const ac_luma: TableSpec = .{
    .counts = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d },
    .symbols = &.{
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71,
        0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72,
        0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
        0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83,
        0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3,
        0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
        0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
    },
};
const ac_chroma: TableSpec = .{
    .counts = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 },
    .symbols = &.{
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71, 0x13, 0x22,
        0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1,
        0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36,
        0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
        0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a,
        0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a,
        0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba,
        0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
        0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
    },
};

const Code = struct { bits: u32, length: u6 };

/// Symbol -> its code, from a table's counts (Annex C).
fn codesOf(comptime spec: TableSpec) [256]Code {
    @setEvalBranchQuota(10_000);
    var codes: [256]Code = @splat(.{ .bits = 0, .length = 0 });
    var code: u32 = 0;
    var next: usize = 0;
    for (spec.counts, 1..) |count, length| {
        for (0..count) |_| {
            codes[spec.symbols[next]] = .{ .bits = code, .length = length };
            code += 1;
            next += 1;
        }
        code <<= 1;
    }
    if (next != spec.symbols.len) @compileError("a Huffman table whose counts and symbols disagree");
    return codes;
}

const dc_luma_codes = codesOf(dc_luma);
const dc_chroma_codes = codesOf(dc_chroma);
const ac_luma_codes = codesOf(ac_luma);
const ac_chroma_codes = codesOf(ac_chroma);

/// The quantisation of one plane: the file's bytes, and what a transformed
/// block is multiplied by.
const Steps = struct {
    /// Natural order.
    bytes: [64]u8,
    /// One over the step and the transform's own scale, laid out as
    /// `transform` leaves a block: column by column. Plain floats, not `Lanes`:
    /// a value that holds a vector wider than 128 bits loses the error returned
    /// in its place on arm64 (.claude/rules/zig-conventions.md -> "Types").
    scale: [8][8]f32,

    fn of(base: *const [64]u8, quality: u8) Steps {
        const asked: u32 = std.math.clamp(quality, 1, 100);
        const percent: u32 = if (asked < 50) 5000 / asked else 200 - asked * 2;
        const aan = [8]f32{ 1.0, 1.387039845, 1.306562965, 1.175875602, 1.0, 0.785694958, 0.541196100, 0.275899379 };
        var steps: Steps = undefined;
        for (base, &steps.bytes) |step, *byte| byte.* = @intCast(std.math.clamp((@as(u32, step) * percent + 50) / 100, 1, 255));
        for (0..8) |column| {
            var lanes: [8]f32 = undefined;
            for (0..8) |row| lanes[row] = 1.0 / (@as(f32, @floatFromInt(steps.bytes[row * 8 + column])) * aan[row] * aan[column] * 8);
            steps.scale[column] = lanes;
        }
        return steps;
    }
};

/// One size and quality, encoded again and again.
pub const Encoder = struct {
    width: u32,
    height: u32,
    luma: Steps,
    chroma: Steps,

    /// `quality` is the usual 1 to 100; 80 to 85 is a good picture.
    pub fn init(width: u32, height: u32, quality: u8) Error!Encoder {
        if (width == 0 or height == 0 or width > 65_535 or height > 65_535) return error.InvalidSize;
        return .{
            .width = width,
            .height = height,
            .luma = .of(&luma_steps, quality),
            .chroma = .of(&chroma_steps, quality),
        };
    }

    /// `rgba` (RGBA8, row by row, alpha ignored) as a JPEG, appended to `out`.
    pub fn encode(self: *const Encoder, allocator: Allocator, rgba: []const u8, out: *std.ArrayList(u8)) Error!void {
        if (rgba.len / 4 / self.width < self.height) return error.ShortImage;
        try self.writeHeaders(allocator, out);
        var bits: BitWriter = .{};
        var previous = [3]i32{ 0, 0, 0 };
        var top: u32 = 0;
        while (top < self.height) : (top += 16) {
            var left: u32 = 0;
            while (left < self.width) : (left += 16) {
                // Six blocks of at most 64 codes of at most 26 bits, each byte
                // of which may need a zero after it: room once, not per bit.
                try out.ensureUnusedCapacity(allocator, 6 * 64 * 8);
                var tile: Tile = undefined;
                tile.load(rgba, self.width, self.height, left, top);
                for (&tile.luma) |*block| writeBlock(block, &self.luma, &previous[0], &dc_luma_codes, &ac_luma_codes, &bits, out);
                writeBlock(&tile.blue, &self.chroma, &previous[1], &dc_chroma_codes, &ac_chroma_codes, &bits, out);
                writeBlock(&tile.red, &self.chroma, &previous[2], &dc_chroma_codes, &ac_chroma_codes, &bits, out);
            }
        }
        try out.ensureUnusedCapacity(allocator, 32);
        bits.finish(out);
        out.appendSliceAssumeCapacity(&.{ 0xFF, 0xD9 });
    }

    fn writeHeaders(self: *const Encoder, allocator: Allocator, out: *std.ArrayList(u8)) Error!void {
        try out.ensureUnusedCapacity(allocator, 1024);
        out.appendSliceAssumeCapacity(&.{
            0xFF, 0xD8, // Start of image.
            0xFF, 0xE0, 0, 16, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, // Square pixels, no thumbnail.
        });
        for ([_]*const Steps{ &self.luma, &self.chroma }, 0..) |steps, index| {
            out.appendSliceAssumeCapacity(&.{ 0xFF, 0xDB, 0, 67, @intCast(index) });
            for (zigzag) |natural| out.appendAssumeCapacity(steps.bytes[natural]);
        }
        out.appendSliceAssumeCapacity(&.{
            0xFF,                       0xC0,                         0,                         17,                          8, // Baseline, eight bits.
            @intCast(self.height >> 8), @intCast(self.height & 0xFF), @intCast(self.width >> 8), @intCast(self.width & 0xFF),
            3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, // Y twice as fine both ways.
        });
        for ([_]TableSpec{ dc_luma, ac_luma, dc_chroma, ac_chroma }, [_]u8{ 0x00, 0x10, 0x01, 0x11 }) |spec, slot| writeTable(&spec, slot, out);
        out.appendSliceAssumeCapacity(&.{ 0xFF, 0xDA, 0, 12, 3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0 });
    }
};

/// A Huffman table as `slot`, in room there is.
fn writeTable(spec: *const TableSpec, slot: u8, out: *std.ArrayList(u8)) void {
    const length = 2 + 1 + 16 + spec.symbols.len;
    out.appendSliceAssumeCapacity(&.{ 0xFF, 0xC4, 0, @intCast(length), slot });
    out.appendSliceAssumeCapacity(&spec.counts);
    out.appendSliceAssumeCapacity(spec.symbols);
}

/// The first three channels of `rgba` as a JPEG in which none is mixed into
/// another and each is as fine as the picture: for a sheet whose channels hold
/// numbers (how much light comes out of smoke on each side). Adobe's marker
/// says so, and every reader knows it. The caller frees it.
pub fn encodeChannels(allocator: Allocator, width: u32, height: u32, rgba: []const u8, quality: u8) Error![]u8 {
    if (width == 0 or height == 0 or width > 65_535 or height > 65_535) return error.InvalidSize;
    if (rgba.len / 4 / width < height) return error.ShortImage;
    const steps: Steps = .of(&luma_steps, quality);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureUnusedCapacity(allocator, 1024);
    out.appendSliceAssumeCapacity(&.{
        0xFF, 0xD8, // Start of image.
        0xFF, 0xEE, 0, 14, 'A', 'd', 'o', 'b', 'e', 0, 100, 0, 0, 0, 0, 0, // Three channels as they are.
        0xFF, 0xDB, 0, 67, 0,
    });
    for (zigzag) |natural| out.appendAssumeCapacity(steps.bytes[natural]);
    out.appendSliceAssumeCapacity(&.{
        0xFF,                  0xC0,                    0,                    17,                     8, // Baseline, eight bits.
        @intCast(height >> 8), @intCast(height & 0xFF), @intCast(width >> 8), @intCast(width & 0xFF), 3,
        'R',                   0x11,                    0,                    'G',                    0x11,
        0,                     'B',                     0x11,                 0,
    });
    writeTable(&dc_luma, 0x00, &out);
    writeTable(&ac_luma, 0x10, &out);
    out.appendSliceAssumeCapacity(&.{ 0xFF, 0xDA, 0, 12, 3, 'R', 0, 'G', 0, 'B', 0, 0, 63, 0 });

    var bits: BitWriter = .{};
    var previous = [3]i32{ 0, 0, 0 };
    var top: u32 = 0;
    while (top < height) : (top += 8) {
        var left: u32 = 0;
        while (left < width) : (left += 8) {
            try out.ensureUnusedCapacity(allocator, 3 * 64 * 8);
            for (&previous, 0..) |*before, channel| {
                var block = blockOf(rgba, width, height, left, top, channel);
                writeBlock(&block, &steps, before, &dc_luma_codes, &ac_luma_codes, &bits, &out);
            }
        }
    }
    try out.ensureUnusedCapacity(allocator, 32);
    bits.finish(&out);
    out.appendSliceAssumeCapacity(&.{ 0xFF, 0xD9 });
    return out.toOwnedSlice(allocator);
}

/// Eight by eight numbers of one channel. Past the picture's edge the last one
/// is repeated.
fn blockOf(rgba: []const u8, width: u32, height: u32, left: u32, top: u32, channel: usize) Block {
    var block: Block = undefined;
    for (&block, 0..) |*lanes, line| {
        const start = @as(usize, @min(top + @as(u32, @intCast(line)), height - 1)) * width;
        var values: [8]f32 = undefined;
        for (&values, 0..) |*value, lane| {
            const at = start + @min(left + @as(u32, @intCast(lane)), width - 1);
            value.* = @as(f32, @floatFromInt(rgba[at * 4 + channel])) - 128;
        }
        lanes.* = values;
    }
    return block;
}

/// Sixteen by sixteen pixels as the six blocks the file holds for them. Past
/// the picture's edge the last pixel is repeated.
const Tile = struct {
    luma: [4]Block,
    blue: Block,
    red: Block,

    fn load(self: *Tile, rgba: []const u8, width: u32, height: u32, left: u32, top: u32) void {
        var blue: [16][2]Lanes = undefined;
        var red: [16][2]Lanes = undefined;
        for (0..16) |line| {
            const row = @min(top + line, height - 1);
            const start = @as(usize, row) * width;
            for (0..2) |half| {
                var channels: [3]@Vector(8, u8) = undefined;
                const from = left + half * 8;
                if (from + 8 <= width) {
                    const pixels: @Vector(32, u8) = rgba[(start + from) * 4 ..][0..32].*;
                    inline for (0..3) |channel| {
                        channels[channel] = @shuffle(u8, pixels, undefined, picked: {
                            var mask: [8]i32 = undefined;
                            for (&mask, 0..) |*at, lane| at.* = @intCast(lane * 4 + channel);
                            break :picked mask;
                        });
                    }
                } else {
                    var edge: [3][8]u8 = undefined;
                    for (0..8) |lane| {
                        const at = (start + @min(from + lane, width - 1)) * 4;
                        for (0..3) |channel| edge[channel][lane] = rgba[at + channel];
                    }
                    for (&channels, edge) |*lanes, values| lanes.* = values;
                }
                const r: Lanes = @floatFromInt(channels[0]);
                const g: Lanes = @floatFromInt(channels[1]);
                const b: Lanes = @floatFromInt(channels[2]);
                self.luma[(line / 8) * 2 + half][line % 8] =
                    r * weight(0.299) + g * weight(0.587) + b * weight(0.114) - weight(128);
                blue[line][half] = r * weight(-0.168736) + g * weight(-0.331264) + b * weight(0.5);
                red[line][half] = r * weight(0.5) + g * weight(-0.418688) + b * weight(-0.081312);
            }
        }
        for (0..8) |line| {
            self.blue[line] = halved(blue[line * 2], blue[line * 2 + 1]);
            self.red[line] = halved(red[line * 2], red[line * 2 + 1]);
        }
    }

    /// Two rows of sixteen as one of eight: the mean of each two by two.
    fn halved(upper: [2]Lanes, lower: [2]Lanes) Lanes {
        const first = upper[0] + lower[0];
        const second = upper[1] + lower[1];
        const even = @shuffle(f32, first, second, [8]i32{ 0, 2, 4, 6, -1, -3, -5, -7 });
        const odd = @shuffle(f32, first, second, [8]i32{ 1, 3, 5, 7, -2, -4, -6, -8 });
        return (even + odd) * weight(0.25);
    }
};

inline fn weight(value: f32) Lanes {
    return @splat(value);
}

/// The cosine transform along the eight rows, all columns at once.
fn pass(block: *Block) void {
    const sum0 = block[0] + block[7];
    const difference0 = block[0] - block[7];
    const sum1 = block[1] + block[6];
    const difference1 = block[1] - block[6];
    const sum2 = block[2] + block[5];
    const difference2 = block[2] - block[5];
    const sum3 = block[3] + block[4];
    const difference3 = block[3] - block[4];

    const outer = sum0 + sum3;
    const inner = sum1 + sum2;
    const outer_difference = sum0 - sum3;
    const turned = (sum1 - sum2 + outer_difference) * weight(0.707106781);
    block[0] = outer + inner;
    block[4] = outer - inner;
    block[2] = outer_difference + turned;
    block[6] = outer_difference - turned;

    const low = difference3 + difference2;
    const middle = (difference2 + difference1) * weight(0.707106781);
    const high = difference1 + difference0;
    const shared = (low - high) * weight(0.382683433);
    const low_turned = low * weight(0.541196100) + shared;
    const high_turned = high * weight(1.306562965) + shared;
    const near = difference0 + middle;
    const far = difference0 - middle;
    block[5] = far + low_turned;
    block[3] = far - low_turned;
    block[1] = near + high_turned;
    block[7] = near - high_turned;
}

fn transpose(block: *Block) void {
    const flat: [64]f32 = @bitCast(block.*);
    for (block, 0..) |*lanes, row| {
        var turned: [8]f32 = undefined;
        for (&turned, 0..) |*value, column| value.* = flat[column * 8 + row];
        lanes.* = turned;
    }
}

/// Zigzag position -> index in a transformed block, which lies column by column.
const scan = blk: {
    var order: [64]u8 = undefined;
    for (zigzag, &order) |natural, *at| at.* = (natural % 8) * 8 + natural / 8;
    break :blk order;
};

/// One block transformed, quantised and written.
fn writeBlock(block: *Block, steps: *const Steps, previous: *i32, dc: *const [256]Code, ac: *const [256]Code, bits: *BitWriter, out: *std.ArrayList(u8)) void {
    pass(block);
    transpose(block);
    pass(block);
    var levels: [64]i32 = undefined;
    // One bit per level that is not zero, by its place in `levels`.
    var used: u64 = 0;
    for (block, steps.scale, 0..) |lanes, scale, column| {
        const rounded: @Vector(8, i32) = @intFromFloat(@round(lanes * @as(Lanes, scale)));
        levels[column * 8 ..][0..8].* = rounded;
        const present: u8 = @bitCast(rounded != @as(@Vector(8, i32), @splat(0)));
        used |= @as(u64, present) << @intCast(column * 8);
    }

    const difference = levels[0] - previous.*;
    previous.* = levels[0];
    const dc_size = sizeOf(difference);
    bits.put(dc[dc_size], out);
    bits.putValue(difference, dc_size, out);

    if (used & ~@as(u64, 1) == 0) {
        bits.put(ac[0x00], out);
        return;
    }
    var zeros: u32 = 0;
    for (scan[1..]) |at| {
        const level = levels[at];
        if (level == 0) {
            zeros += 1;
            continue;
        }
        while (zeros > 15) : (zeros -= 16) bits.put(ac[0xF0], out);
        const size = sizeOf(level);
        bits.put(ac[(zeros << 4) | size], out);
        bits.putValue(level, size, out);
        zeros = 0;
    }
    if (zeros > 0) bits.put(ac[0x00], out);
}

/// Bits the magnitude of `value` takes: a level's category.
fn sizeOf(value: i32) u32 {
    return 32 - @clz(@abs(value));
}

/// Codes packed most significant bit first; a byte of ones is followed by a
/// zero byte, so it is never read as a marker.
const BitWriter = struct {
    pending: u64 = 0,
    count: u6 = 0,

    fn put(self: *BitWriter, entry: Code, out: *std.ArrayList(u8)) void {
        self.push(entry.bits, entry.length, out);
    }

    /// A level's own bits: itself, or one less than itself when negative.
    fn putValue(self: *BitWriter, value: i32, size: u32, out: *std.ArrayList(u8)) void {
        if (size == 0) return;
        const raw: u32 = @bitCast(if (value < 0) value - 1 else value);
        self.push(raw & ((@as(u32, 1) << @intCast(size)) - 1), @intCast(size), out);
    }

    fn push(self: *BitWriter, value: u32, length: u6, out: *std.ArrayList(u8)) void {
        self.pending = (self.pending << length) | value;
        self.count += length;
        while (self.count >= 8) {
            self.count -= 8;
            const byte: u8 = @truncate(self.pending >> self.count);
            out.appendAssumeCapacity(byte);
            if (byte == 0xFF) out.appendAssumeCapacity(0);
        }
    }

    fn finish(self: *BitWriter, out: *std.ArrayList(u8)) void {
        if (self.count == 0) return;
        const missing: u6 = 8 - self.count;
        self.push((@as(u32, 1) << @intCast(missing)) - 1, missing, out);
    }
};

test {
    _ = @import("jpeg_encode_tests.zig");
}
