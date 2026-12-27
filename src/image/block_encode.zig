//! **4x4 blocks a GPU samples directly**: BC7 for colours and packed masks, BC5
//! for tangent-space normals: 16 bytes for 16 pixels, a quarter of RGBA8. BC4
//! for one number a pixel, in 8.
//!
//! - Written from the format's own description (the Khronos Data Format
//!   Specification, "BC7" and "RGTC"): five of BC7's eight modes. One line
//!   through the block's colours (mode 6, with alpha), two lines over one of 64
//!   ways to part the block (1 and 3; 7 with alpha), and one line with the
//!   fourth channel on its own (5). The modes left out add little: three lines
//!   over a block (0, 2) and coarser mixes of 5 (4).
//! - A block of one colour comes back exactly that colour, so flat art (a
//!   palette atlas) stays flat.
//! - Every fit is scored by what a GPU will show (the integer interpolation the
//!   format fixes), and `encodeBc7` answers that score: no decoder is needed to
//!   know how far a texture moved. `gpu/block_texture_tests.zig` holds it
//!   against the adapter's own.
//!
//! Pure: no GPU, no allocation.
const std = @import("std");

/// Pixels of one block, row by row.
pub const Pixels = [16][4]u8;
pub const block_bytes = 16;

const Lanes = @Vector(16, f32);
const Mask = @Vector(16, bool);
const zero: Lanes = @splat(0);

/// What one encoding of a block came to.
pub const Encoded = struct {
    bytes: [block_bytes]u8,
    /// Squared error over the block's 64 values.
    err: f32,
};

/// Below this a block has nothing to win: under one level off on average.
const good_enough = 24;

pub fn encodeBc7(pixels: *const Pixels) Encoded {
    const block = Block.of(pixels);
    if (block.flat) return solid(pixels[0]);
    const everything: Mask = @splat(true);

    var best = packSingle(fit(mode6, &block, everything));
    if (best.err <= good_enough) return best;

    const parts = block.bestPartitions();
    if (block.opaque_) {
        for (parts) |part| keepBetter(&best, packSplit(mode1, 1, &block, part));
        keepBetter(&best, packSplit(mode3, 3, &block, parts[0]));
    } else {
        for (parts) |part| keepBetter(&best, packSplit(mode7, 7, &block, part));
    }
    // One channel on its own: alpha where there is some, a colour where
    // nothing has done well yet.
    const poor = best.err > good_enough * 8;
    for (0..4) |alone| {
        if (if (alone == 0) block.opaque_ else !poor) continue;
        keepBetter(&best, packApart(&block, @intCast(alone)));
    }
    return best;
}

fn keepBetter(best: *Encoded, other: Encoded) void {
    if (other.err < best.err) best.* = other;
}

// ─── The block as lanes ────────────────────────────────────────────────────

const Block = struct {
    /// The pixels by channel.
    channels: [4]Lanes,
    flat: bool,
    opaque_: bool,

    fn of(pixels: *const Pixels) Block {
        var rows: [4][16]f32 = undefined;
        var flat = true;
        var solid_alpha = true;
        for (pixels, 0..) |pixel, index| {
            for (pixel, 0..) |value, channel| rows[channel][index] = @floatFromInt(value);
            flat = flat and std.mem.eql(u8, &pixel, &pixels[0]);
            solid_alpha = solid_alpha and pixel[3] == 255;
        }
        return .{ .channels = .{ rows[0], rows[1], rows[2], rows[3] }, .flat = flat, .opaque_ = solid_alpha };
    }

    /// The two ways to part the block whose halves lie closest to two lines.
    fn bestPartitions(self: *const Block) [2]u6 {
        // Sums and products of the channels, by pixel.
        const Sums = @Vector(16, f32);
        var moments: [16]Sums = undefined;
        var rows: [4][16]f32 = undefined;
        // About the middle of the range, where f32 sums lose nothing.
        for (&rows, self.channels) |*row, lanes| row.* = lanes - @as(Lanes, @splat(128));
        for (&moments, 0..) |*slot, pixel| {
            var values: [16]f32 = @splat(0);
            var at: usize = 5;
            values[0] = 1;
            for (0..4) |a| {
                const x = rows[a][pixel];
                values[1 + a] = x;
                for (a..4) |b| {
                    values[at] = x * rows[b][pixel];
                    at += 1;
                }
            }
            slot.* = values;
        }
        var whole: Sums = @splat(0);
        for (moments) |row| whole += row;

        var best = [2]u6{ 0, 1 };
        var errors = [2]f32{ std.math.inf(f32), std.math.inf(f32) };
        for (partitions, 0..) |partition, index| {
            var second: Sums = @splat(0);
            for (moments, 0..) |row, pixel| {
                if (partition >> @intCast(pixel) & 1 == 1) second += row;
            }
            const off = offLine(whole - second) + offLine(second);
            if (off < errors[0]) {
                // One after the other: `best = .{ index, best[0] }` would read what it has just written.
                best[1] = best[0];
                errors[1] = errors[0];
                best[0] = @intCast(index);
                errors[0] = off;
            } else if (off < errors[1]) {
                best[1] = @intCast(index);
                errors[1] = off;
            }
        }
        return best;
    }

    /// Squared distance from the best line, from the sums above.
    fn offLine(lanes: @Vector(16, f32)) f32 {
        const sums: [16]f32 = lanes;
        const count = sums[0];
        if (count < 2) return 0;
        var spread: [4][4]f32 = undefined;
        var at: usize = 5;
        var total: f32 = 0;
        for (0..4) |a| {
            for (a..4) |b| {
                const value = sums[at] - sums[1 + a] * sums[1 + b] / count;
                spread[a][b] = value;
                spread[b][a] = value;
                at += 1;
            }
            total += spread[a][a];
        }
        const axis = mainAxis(&spread, 3) orelse return 0;
        var along: f32 = 0;
        for (0..4) |a| {
            for (0..4) |b| along += axis[a] * spread[a][b] * axis[b];
        }
        return @max(total - along, 0);
    }
};

/// The direction a set of colours is longest in, length 1; null when they are
/// all one colour.
fn mainAxis(spread: *const [4][4]f32, steps: usize) ?[4]f32 {
    var longest: usize = 0;
    for (1..4) |channel| {
        if (spread[channel][channel] > spread[longest][longest]) longest = channel;
    }
    if (spread[longest][longest] < 1e-3) return null;
    var axis: @Vector(4, f32) = spread[longest];
    for (0..steps) |_| {
        var next: @Vector(4, f32) = @splat(0);
        const along: [4]f32 = axis;
        for (0..4) |channel| next += @as(@Vector(4, f32), spread[channel]) * @as(@Vector(4, f32), @splat(along[channel]));
        const size = @reduce(.Max, @abs(next));
        if (size < 1e-6) break;
        axis = next / @as(@Vector(4, f32), @splat(size));
    }
    const length = @sqrt(@reduce(.Add, axis * axis));
    return axis / @as(@Vector(4, f32), @splat(length));
}

// ─── One line through some of the pixels ───────────────────────────────────

/// How a mode stores one line: the bits of each channel's two ends, the extra
/// lowest bit they may share, and the bits of a pixel's place between them.
const Form = struct {
    bits: [4]u4,
    low: enum { none, shared, each },
    index_bits: u3,

    fn weights(comptime form: Form) []const i32 {
        return switch (form.index_bits) {
            2 => &.{ 0, 21, 43, 64 },
            3 => &.{ 0, 9, 18, 27, 37, 46, 55, 64 },
            4 => &.{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 },
            else => unreachable,
        };
    }

    /// The value 0 to 255 a stored one stands for.
    fn widen(comptime form: Form, comptime channel: usize, stored: u8, low: u1) i32 {
        const total = form.bits[channel] + @intFromBool(form.low != .none);
        const value: i32 = if (form.low == .none) stored else @as(i32, stored) * 2 + low;
        if (total == 8) return value;
        return value << (8 - total) | value >> (2 * total - 8);
    }

    /// The stored value nearest `value`.
    fn narrow(comptime form: Form, comptime channel: usize, value: f32, low: u1) u8 {
        const bits = form.bits[channel];
        const total = bits + @intFromBool(form.low != .none);
        const most: f32 = @floatFromInt((@as(u32, 1) << total) - 1);
        const scaled = value * most / 255;
        const top: f32 = @floatFromInt((@as(u32, 1) << bits) - 1);
        const stored = if (form.low == .none) scaled else (scaled - @as(f32, @floatFromInt(low))) / 2;
        return @intFromFloat(std.math.clamp(@round(stored), 0, top));
    }
};

const mode1 = Form{ .bits = .{ 6, 6, 6, 0 }, .low = .shared, .index_bits = 3 };
const mode3 = Form{ .bits = .{ 7, 7, 7, 0 }, .low = .each, .index_bits = 2 };
const mode5_color = Form{ .bits = .{ 7, 7, 7, 0 }, .low = .none, .index_bits = 2 };
const mode5_alone = Form{ .bits = .{ 8, 0, 0, 0 }, .low = .none, .index_bits = 2 };
const mode6 = Form{ .bits = .{ 7, 7, 7, 7 }, .low = .each, .index_bits = 4 };
const mode7 = Form{ .bits = .{ 5, 5, 5, 5 }, .low = .each, .index_bits = 2 };

const Fit = struct {
    ends: [2][4]u8,
    low: [2]u1,
    places: [16]u8,
    err: f32,
};

fn fit(comptime form: Form, block: *const Block, mask: Mask) Fit {
    const weight = @select(f32, mask, @as(Lanes, @splat(1)), zero);
    const count = @reduce(.Add, weight);
    var middle: [4]f32 = @splat(0);
    var centered: [4]Lanes = @splat(zero);
    inline for (0..4) |channel| {
        if (form.bits[channel] == 0) continue;
        middle[channel] = @reduce(.Add, block.channels[channel] * weight) / count;
        centered[channel] = (block.channels[channel] - @as(Lanes, @splat(middle[channel]))) * weight;
    }
    var spread: [4][4]f32 = @splat(@splat(0));
    inline for (0..4) |a| {
        if (form.bits[a] == 0) continue;
        inline for (a..4) |b| {
            if (form.bits[b] == 0) continue;
            spread[a][b] = @reduce(.Add, centered[a] * centered[b]);
            spread[b][a] = spread[a][b];
        }
    }
    var ends: [2][4]f32 = .{ middle, middle };
    if (mainAxis(&spread, 6)) |axis| {
        var along: Lanes = zero;
        inline for (0..4) |channel| along += centered[channel] * @as(Lanes, @splat(axis[channel]));
        const low = @reduce(.Min, along);
        const high = @reduce(.Max, along);
        for (0..4) |channel| {
            ends[0][channel] = middle[channel] + axis[channel] * low;
            ends[1][channel] = middle[channel] + axis[channel] * high;
        }
    }
    var best = place(form, block, mask, ends);
    // With every pixel's place known, the ends that suit those places best.
    for (0..3) |_| {
        const better = refine(form, block, weight, &best) orelse break;
        const next = place(form, block, mask, better);
        if (next.err >= best.err) break;
        best = next;
    }
    return best;
}

fn refine(comptime form: Form, block: *const Block, weight: Lanes, last: *const Fit) ?[2][4]f32 {
    const weights = comptime form.weights();
    var along: [16]f32 = undefined;
    for (&along, last.places) |*slot, index| slot.* = @as(f32, @floatFromInt(weights[index])) / 64;
    const b: Lanes = along;
    const a = @as(Lanes, @splat(1)) - b;
    const aa = @reduce(.Add, a * a * weight);
    const ab = @reduce(.Add, a * b * weight);
    const bb = @reduce(.Add, b * b * weight);
    const determinant = aa * bb - ab * ab;
    if (determinant < 1e-4) return null;
    var ends: [2][4]f32 = @splat(@splat(0));
    inline for (0..4) |channel| {
        if (form.bits[channel] == 0) continue;
        const ax = @reduce(.Add, a * block.channels[channel] * weight);
        const bx = @reduce(.Add, b * block.channels[channel] * weight);
        ends[0][channel] = std.math.clamp((ax * bb - bx * ab) / determinant, 0, 255);
        ends[1][channel] = std.math.clamp((bx * aa - ax * ab) / determinant, 0, 255);
    }
    return ends;
}

/// Store `ends` every way the mode allows and keep the one that shows the
/// pixels best.
fn place(comptime form: Form, block: *const Block, mask: Mask, ends: [2][4]f32) Fit {
    const choices: []const [2]u1 = switch (form.low) {
        .none => &.{.{ 0, 0 }},
        .shared => &.{ .{ 0, 0 }, .{ 1, 1 } },
        .each => &.{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } },
    };
    var best: Fit = undefined;
    best.err = std.math.inf(f32);
    for (choices) |low| {
        // Alpha 255 needs both lowest bits: what is opaque stays opaque.
        if (block.opaque_ and form.bits[3] > 0 and low[0] & low[1] == 0) continue;
        var tried = Fit{ .ends = @splat(@splat(0)), .low = low, .places = undefined, .err = 0 };
        var wide: [2][4]i32 = undefined;
        inline for (0..4) |channel| {
            for (0..2) |end| {
                if (form.bits[channel] == 0) {
                    wide[end][channel] = 0;
                    continue;
                }
                tried.ends[end][channel] = form.narrow(channel, ends[end][channel], low[end]);
                wide[end][channel] = form.widen(channel, tried.ends[end][channel], low[end]);
            }
        }
        var nearest: Lanes = @splat(std.math.inf(f32));
        var places: @Vector(16, u8) = @splat(0);
        const weights = comptime form.weights();
        inline for (weights, 0..) |weight, index| {
            var off: Lanes = zero;
            inline for (0..4) |channel| {
                if (form.bits[channel] == 0) continue;
                const shown: f32 = @floatFromInt((wide[0][channel] * (64 - weight) + wide[1][channel] * weight + 32) >> 6);
                const apart = block.channels[channel] - @as(Lanes, @splat(shown));
                off += apart * apart;
            }
            const closer = off < nearest;
            nearest = @select(f32, closer, off, nearest);
            places = @select(u8, closer, @as(@Vector(16, u8), @splat(index)), places);
        }
        tried.err = @reduce(.Add, @select(f32, mask, nearest, zero));
        tried.places = places;
        if (tried.err < best.err) best = tried;
    }
    return best;
}

// ─── The bytes ─────────────────────────────────────────────────────────────

const Bits = struct {
    value: u128 = 0,
    at: u8 = 0,

    fn put(self: *Bits, value: u128, count: u8) void {
        self.value |= value << @intCast(self.at);
        self.at += count;
    }

    fn done(self: *const Bits, err: f32) Encoded {
        std.debug.assert(self.at == 128);
        var out = Encoded{ .bytes = undefined, .err = err };
        std.mem.writeInt(u128, &out.bytes, self.value, .little);
        return out;
    }
};

/// The pixel at `anchor` leaves its highest bit out: it has to be 0. Turn the
/// line round when it is not.
fn turn(comptime form: Form, line: *Fit, anchor: usize) void {
    const most = (@as(u8, 1) << form.index_bits) - 1;
    if (line.places[anchor] <= most / 2) return;
    std.mem.swap([4]u8, &line.ends[0], &line.ends[1]);
    std.mem.swap(u1, &line.low[0], &line.low[1]);
    for (&line.places) |*index| index.* = most - index.*;
}

fn putPlaces(bits: *Bits, places: [16]u8, index_bits: u8, anchors: []const usize) void {
    for (places, 0..) |index, pixel| {
        const short = std.mem.indexOfScalar(usize, anchors, pixel) != null;
        bits.put(index, index_bits - @intFromBool(short));
    }
}

fn packSingle(found: Fit) Encoded {
    var line = found;
    turn(mode6, &line, 0);
    var bits = Bits{};
    bits.put(1 << 6, 7);
    for (0..4) |channel| {
        for (line.ends) |end| bits.put(end[channel], 7);
    }
    for (line.low) |low| bits.put(low, 1);
    putPlaces(&bits, line.places, 4, &.{0});
    return bits.done(line.err);
}

fn packSplit(comptime form: Form, comptime number: u8, block: *const Block, part: u6) Encoded {
    const partition = partitions[part];
    var flags: [16]bool = undefined;
    for (&flags, 0..) |*flag, pixel| flag.* = partition >> @intCast(pixel) & 1 == 1;
    const second: Mask = flags;
    const anchors = [2]usize{ 0, partition_anchors[part] };
    var lines = [2]Fit{ fit(form, block, !second), fit(form, block, second) };
    for (&lines, anchors) |*line, anchor| turn(form, line, anchor);
    var bits = Bits{};
    bits.put(@as(u128, 1) << number, number + 1);
    bits.put(part, 6);
    for (form.bits, 0..) |count, channel| {
        if (count == 0) continue;
        for (lines) |line| {
            for (line.ends) |end| bits.put(end[channel], count);
        }
    }
    for (lines) |line| {
        bits.put(line.low[0], 1);
        if (form.low == .each) bits.put(line.low[1], 1);
    }
    var places: [16]u8 = undefined;
    for (&places, flags, 0..) |*slot, flag, pixel| slot.* = lines[@intFromBool(flag)].places[pixel];
    putPlaces(&bits, places, form.index_bits, &anchors);
    // Modes 1 and 3 store no alpha: it reads as 255.
    return bits.done(lines[0].err + lines[1].err);
}

/// Mode 5 with channel `alone` (1 red, 2 green, 3 blue, 0 alpha) on a line of
/// its own, in the place of alpha.
fn packApart(block: *const Block, alone: u2) Encoded {
    const everything: Mask = @splat(true);
    const channel: usize = if (alone == 0) 3 else @as(usize, alone) - 1;
    var rest = block.*;
    rest.channels[channel] = block.channels[3];
    var color = fit(mode5_color, &rest, everything);
    const single = Block{ .channels = .{ block.channels[channel], zero, zero, zero }, .flat = false, .opaque_ = false };
    var other = fit(mode5_alone, &single, everything);
    turn(mode5_color, &color, 0);
    turn(mode5_alone, &other, 0);
    return mode5Bytes(alone, color, other);
}

fn mode5Bytes(alone: u2, color: Fit, other: Fit) Encoded {
    var bits = Bits{};
    bits.put(1 << 5, 6);
    bits.put(alone, 2);
    for (0..3) |channel| {
        for (color.ends) |end| bits.put(end[channel], 7);
    }
    for (other.ends) |end| bits.put(end[0], 8);
    putPlaces(&bits, color.places, 2, &.{0});
    putPlaces(&bits, other.places, 2, &.{0});
    return bits.done(color.err + other.err);
}

/// Every pixel the same: two 7-bit ends that meet at exactly that value a third
/// of the way along.
fn solid(pixel: [4]u8) Encoded {
    const places: [16]u8 = @splat(1);
    var color = Fit{ .ends = @splat(@splat(0)), .low = .{ 0, 0 }, .places = places, .err = 0 };
    for (0..3) |channel| {
        color.ends[0][channel] = solid_ends[pixel[channel]][0];
        color.ends[1][channel] = solid_ends[pixel[channel]][1];
    }
    const other = Fit{ .ends = .{ .{ pixel[3], 0, 0, 0 }, .{ pixel[3], 0, 0, 0 } }, .low = .{ 0, 0 }, .places = places, .err = 0 };
    return mode5Bytes(0, color, other);
}

const solid_ends: [256][2]u8 = table: {
    @setEvalBranchQuota(200_000);
    var ends: [256][2]u8 = undefined;
    for (&ends, 0..) |*slot, value| {
        // The two ends are never more than a few steps apart.
        const near: i32 = @as(i32, @intCast(value)) / 2;
        slot.* = found: for (0..4) |down| {
            for (0..8) |up| {
                const low = near - @as(i32, @intCast(down));
                const high = near - 2 + @as(i32, @intCast(up));
                if (low < 0 or high < 0 or low > 127 or high > 127) continue;
                const a = low << 1 | low >> 6;
                const b = high << 1 | high >> 6;
                if ((a * 43 + b * 21 + 32) >> 6 == value) break :found .{ @intCast(low), @intCast(high) };
            }
        } else unreachable;
    }
    break :table ends;
};

/// Which pixels are in the second half, a bit each, lowest first.
pub const partitions = [64]u16{
    0xCCCC, 0x8888, 0xEEEE, 0xECC8, 0xC880, 0xFEEC, 0xFEC8, 0xEC80, 0xC800, 0xFFEC, 0xFE80, 0xE800, 0xFFE8, 0xFF00, 0xFFF0, 0xF000,
    0xF710, 0x008E, 0x7100, 0x08CE, 0x008C, 0x7310, 0x3100, 0x8CCE, 0x088C, 0x3110, 0x6666, 0x366C, 0x17E8, 0x0FF0, 0x718E, 0x399C,
    0xAAAA, 0xF0F0, 0x5A5A, 0x33CC, 0x3C3C, 0x55AA, 0x9696, 0xA55A, 0x73CE, 0x13C8, 0x324C, 0x3BDC, 0x6996, 0xC33C, 0x9966, 0x0660,
    0x0272, 0x04E4, 0x4E40, 0x2720, 0xC936, 0x936C, 0x39C6, 0x639C, 0x9336, 0x9CC6, 0x817E, 0xE718, 0xCCF0, 0x0FCC, 0x7744, 0xEE22,
};

/// The second half's pixel that stores one bit less.
pub const partition_anchors = [64]u8{
    15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
    15, 2,  8,  2,  2,  8,  8,  15, 2,  8,  2,  2,  8,  8,  2,  2,
    15, 15, 6,  8,  2,  8,  15, 15, 2,  8,  2,  2,  2,  15, 15, 6,
    6,  2,  6,  8,  15, 15, 2,  2,  15, 15, 15, 15, 15, 2,  2,  15,
};

// ─── BC4 and BC5 ───────────────────────────────────────────────────────────

/// What an encoding in half the bytes came to.
pub const Small = struct {
    bytes: [8]u8,
    /// Squared error over the values that are stored.
    err: f32,
};

/// One channel, as each of `encodeBc5`'s two. `err` is over the 16 values.
pub fn encodeBc4(values: *const [16]f32) Small {
    const half = encodeLine(values.*);
    var out = Small{ .bytes = undefined, .err = half.err };
    std.mem.writeInt(u64, &out.bytes, half.bits, .little);
    return out;
}

/// Two channels, each a line of eight steps between two 8-bit ends. `err` is
/// over the 32 values.
pub fn encodeBc5(values: *const [16][2]f32) Encoded {
    var out = Encoded{ .bytes = undefined, .err = 0 };
    for (0..2) |channel| {
        var lanes: [16]f32 = undefined;
        for (&lanes, values) |*slot, pair| slot.* = pair[channel];
        const half = encodeLine(lanes);
        std.mem.writeInt(u64, out.bytes[channel * 8 ..][0..8], half.bits, .little);
        out.err += half.err;
    }
    return out;
}

const Half = struct { bits: u64, err: f32 };

fn encodeLine(values: Lanes) Half {
    var high = @reduce(.Max, values);
    var low = @reduce(.Min, values);
    var best = lineBetween(values, high, low);
    for (0..3) |_| {
        // Least squares again, as in `refine`.
        const b: Lanes = best.along;
        const a = @as(Lanes, @splat(1)) - b;
        const aa = @reduce(.Add, a * a);
        const ab = @reduce(.Add, a * b);
        const bb = @reduce(.Add, b * b);
        const determinant = aa * bb - ab * ab;
        if (determinant < 1e-4) break;
        const ax = @reduce(.Add, a * values);
        const bx = @reduce(.Add, b * values);
        high = (ax * bb - bx * ab) / determinant;
        low = (bx * aa - ax * ab) / determinant;
        const next = lineBetween(values, high, low);
        if (next.half.err >= best.half.err) break;
        best = next;
    }
    return best.half;
}

const Line = struct { half: Half, along: [16]f32 };

fn lineBetween(values: Lanes, high: f32, low: f32) Line {
    var first: u8 = @intFromFloat(std.math.clamp(@round(high), 0, 255));
    var second: u8 = @intFromFloat(std.math.clamp(@round(low), 0, 255));
    if (first < second) std.mem.swap(u8, &first, &second);
    // Equal ends would mean the other layout; every step shows that value.
    if (first == second) {
        if (first == 255) second = 254 else first += 1;
    }
    const a: f32 = @floatFromInt(first);
    const b: f32 = @floatFromInt(second);
    // Steps from the first end to the second, 0 to 7.
    const steps = @round(std.math.clamp((@as(Lanes, @splat(a)) - values) / @as(Lanes, @splat(a - b)), zero, @as(Lanes, @splat(1))) * @as(Lanes, @splat(7)));
    const along = steps / @as(Lanes, @splat(7));
    const apart = values - (@as(Lanes, @splat(a)) - along * @as(Lanes, @splat(a - b)));
    var bits: u64 = first | @as(u64, second) << 8;
    for (@as([16]f32, steps), 0..) |step, pixel| {
        // Stored as 0, 1 for the ends and 2 to 7 between them.
        const order = [8]u64{ 0, 2, 3, 4, 5, 6, 7, 1 };
        bits |= order[@as(usize, @intFromFloat(step))] << @intCast(16 + pixel * 3);
    }
    return .{ .half = .{ .bits = bits, .err = @reduce(.Add, apart * apart) }, .along = along };
}

test {
    _ = @import("block_encode_tests.zig");
}
