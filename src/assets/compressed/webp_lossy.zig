//! The lossy half of WebP: one VP8 key frame. Each 16 by 16 block is guessed
//! from the pixels above and to the left, corrected by a small transform, and
//! the edges between blocks are smoothed at the end. Written from RFC 6386 and
//! libwebp 1.6.0 (BSD-3-Clause; PORTING.md), whose colours this matches bit
//! for bit.
const std = @import("std");
const Budget = @import("budget.zig").Budget;
const bits_mod = @import("bits.zig");
const tables = @import("webp_tables.zig");

const Allocator = std.mem.Allocator;
pub const Error = bits_mod.Error || error{Unsupported};
pub const Picture = bits_mod.Picture;

/// A whole "VP8 " chunk, opaque.
pub fn decode(arena: Allocator, budget: *Budget, bytes: []const u8) Error!Picture {
    if (bytes.len < 10) return error.Truncated;
    const tag = std.mem.readInt(u24, bytes[0..3], .little);
    // Anything but a shown first frame belongs in a film.
    if (tag & 1 != 0 or tag >> 4 & 1 == 0) return error.Unsupported;
    if (tag >> 1 & 7 > 3) return error.BadData;
    if (!std.mem.eql(u8, bytes[3..6], "\x9d\x01\x2a")) return error.BadData;
    // The two bits above each length ask a player to stretch the picture.
    const width: u32 = std.mem.readInt(u16, bytes[6..8], .little) & 0x3FFF;
    const height: u32 = std.mem.readInt(u16, bytes[8..10], .little) & 0x3FFF;
    const picture = try Picture.init(arena, budget, width, height);

    const rest = bytes[10..];
    const first_length: usize = tag >> 5;
    if (first_length > rest.len) return error.Truncated;
    var head = Bools.init(rest[0..first_length]);
    var frame = try Frame.init(arena, budget, width, height);
    try frame.readHeader(&head);
    const parts = try splitParts(rest[first_length..], @as(usize, 1) << @intCast(frame.part_bits));
    try frame.readBlocks(&head, parts);
    frame.smooth();
    toColour(picture, frame);
    return picture;
}

/// Yes and no, each written in less than a bit when it was likely.
const Bools = struct {
    bytes: []const u8,
    at: usize = 0,
    value: u64 = 0,
    /// Bits held below the eight being compared.
    spare: i32 = -8,
    range: u32 = 254,
    /// Zero bytes read past the end.
    past: u32 = 0,

    fn init(bytes: []const u8) Bools {
        return .{ .bytes = bytes };
    }

    fn fill(self: *Bools) void {
        while (self.spare < 40 and self.at < self.bytes.len) {
            self.value = self.value << 8 | self.bytes[self.at];
            self.at += 1;
            self.spare += 8;
        }
        if (self.spare < 0) {
            self.value <<= 8;
            self.spare += 8;
            self.past +|= 1;
        }
    }

    /// One answer, where `probability` of 256 is how likely "no" was.
    fn one(self: *Bools, probability: u8) bool {
        if (self.spare < 0) self.fill();
        const below: u6 = @intCast(self.spare);
        const split = self.range * probability >> 8;
        const yes = self.value >> below > split;
        var range: u32 = undefined;
        if (yes) {
            range = self.range - split;
            self.value -= @as(u64, split + 1) << below;
        } else range = split + 1;
        const shift: u5 = @intCast(@clz(range) - 24);
        self.range = (range << shift) - 1;
        self.spare -= shift;
        return yes;
    }

    fn bit(self: *Bools, probability: u8) u32 {
        return @intFromBool(self.one(probability));
    }

    fn flag(self: *Bools) bool {
        return self.one(128);
    }

    /// `count` even bits, the highest first.
    fn number(self: *Bools, count: u32) u32 {
        var value: u32 = 0;
        for (0..count) |_| value = value << 1 | self.bit(128);
        return value;
    }

    fn signed(self: *Bools, count: u32) i32 {
        const value: i32 = @intCast(self.number(count));
        return if (self.flag()) -value else value;
    }

    /// Nothing, or a signed number.
    fn change(self: *Bools, count: u32) i32 {
        return if (self.flag()) self.signed(count) else 0;
    }

    /// An encoder may leave the last bytes off when they are zero.
    fn check(self: *const Bools) Error!void {
        if (self.past > 2) return error.Truncated;
    }
};

/// The corrections come in one, two, four or eight parts, a row of blocks in
/// each by turns.
fn splitParts(bytes: []const u8, count: usize) Error![8]Bools {
    var parts: [8]Bools = undefined;
    const listed = 3 * (count - 1);
    if (listed >= bytes.len) return error.Truncated;
    var rest = bytes[listed..];
    for (parts[0..count], 0..) |*part, index| {
        const length: usize = if (index + 1 == count) rest.len else @min(std.mem.readInt(u24, bytes[index * 3 ..][0..3], .little), rest.len);
        part.* = .init(rest[0..length]);
        rest = rest[length..];
    }
    return parts;
}

/// One channel with room around it: a row above and a column to the left for
/// what the format says lies outside the picture, and four pixels to the right
/// of the row above.
const Plane = struct {
    bytes: []u8,
    stride: usize,

    fn init(arena: Allocator, width: usize, height: usize) Error!Plane {
        const stride = width + 5;
        const bytes = try arena.alloc(u8, stride * (height + 1));
        @memset(bytes, 0);
        @memset(bytes[0..stride], 127);
        for (1..height + 1) |row| bytes[row * stride] = 129;
        return .{ .bytes = bytes, .stride = stride };
    }

    fn index(self: Plane, x: usize, y: usize) usize {
        return (y + 1) * self.stride + x + 1;
    }
};

const Guess = enum(u8) { average = 0, gradient = 1, down = 2, across = 3 };

/// What the header says about blocks of one kind.
const Segment = struct {
    luma: [2]i32 = @splat(0),
    luma_mean: [2]i32 = @splat(0),
    chroma: [2]i32 = @splat(0),
    /// Without and with guesses of 4 by 4.
    smoothing: [2]Smoothing = @splat(.{}),
};

const Smoothing = struct { limit: i32 = 0, inner_limit: i32 = 0, sharp: i32 = 0 };

const Block = struct { smoothing: Smoothing, inside: bool };

/// Which neighbours had corrections: a bit for each 4 by 4 along the edge.
const Neighbour = struct { luma: u4 = 0, red: u2 = 0, blue: u2 = 0, mean: bool = false };

const Frame = struct {
    budget: *Budget,
    /// In blocks of 16 pixels.
    across: usize,
    down: usize,
    luma: Plane,
    blue: Plane,
    red: Plane,
    blocks: []Block,
    above: []Neighbour,
    modes_above: []u8,

    part_bits: u32 = 0,
    segments: [4]Segment = @splat(.{}),
    /// How a block says which segment it is in, when blocks do.
    segment_odds: ?[3]u8 = null,
    /// How a block says it has no corrections, when blocks do.
    skip_odds: ?u8 = null,
    simple: bool = false,
    smooths: bool = false,
    odds: [tables.coefficients.len]u8 = tables.coefficients,

    fn init(arena: Allocator, budget: *Budget, width: u32, height: u32) Error!Frame {
        const across: usize = (width + 15) / 16;
        const down: usize = (height + 15) / 16;
        // Reading, guessing and smoothing a block is some thousand steps.
        try budget.spend(@as(u64, across * down) * 1024);
        const above = try arena.alloc(Neighbour, across);
        @memset(above, .{});
        const modes_above = try arena.alloc(u8, across * 4);
        @memset(modes_above, @backingInt(Guess.average));
        return .{
            .budget = budget,
            .across = across,
            .down = down,
            .luma = try .init(arena, across * 16, down * 16),
            .blue = try .init(arena, across * 8, down * 8),
            .red = try .init(arena, across * 8, down * 8),
            .blocks = try arena.alloc(Block, across * down),
            .above = above,
            .modes_above = modes_above,
        };
    }

    fn readHeader(self: *Frame, head: *Bools) Error!void {
        // Two notes to a player: the colour space, and that no colour needs
        // clamping (which clamping does not change).
        _ = head.number(2);

        const segmented = head.flag();
        var absolute = true;
        var qualities: [4]i32 = @splat(0);
        var levels: [4]i32 = @splat(0);
        if (segmented) {
            const maps = head.flag();
            if (head.flag()) {
                absolute = head.flag();
                for (&qualities) |*quality| quality.* = head.change(7);
                for (&levels) |*level| level.* = head.change(6);
            }
            if (maps) {
                var odds: [3]u8 = @splat(255);
                for (&odds) |*odd| if (head.flag()) {
                    odd.* = @intCast(head.number(8));
                };
                self.segment_odds = odds;
            }
        }

        self.simple = head.flag();
        const level: i32 = @intCast(head.number(6));
        const sharpness: u5 = @intCast(head.number(3));
        var for_key_frame: i32 = 0;
        var for_small_guesses: i32 = 0;
        if (head.flag() and head.flag()) {
            // One change for each kind of frame, then one for each kind of
            // guess; a key frame has only the first of both.
            for (0..4) |which| {
                const change = head.change(6);
                if (which == 0) for_key_frame = change;
            }
            for (0..4) |which| {
                const change = head.change(6);
                if (which == 0) for_small_guesses = change;
            }
        }
        self.smooths = level != 0;
        self.part_bits = head.number(2);

        const base: i32 = @intCast(head.number(7));
        var changes: [5]i32 = undefined;
        for (&changes) |*change| change.* = head.change(4);
        for (&self.segments, qualities, levels) |*segment, own_quality, own_level| {
            const quality = if (!segmented) base else if (absolute) own_quality else base + own_quality;
            segment.luma = .{ stepAt(&tables.first_steps, quality + changes[0], 127), stepAt(&tables.rest_steps, quality, 127) };
            segment.luma_mean = .{
                stepAt(&tables.first_steps, quality + changes[1], 127) * 2,
                @max(8, stepAt(&tables.rest_steps, quality + changes[2], 127) * 101581 >> 16),
            };
            segment.chroma = .{ stepAt(&tables.first_steps, quality + changes[3], 117), stepAt(&tables.rest_steps, quality + changes[4], 127) };
            const segment_level = if (!segmented) level else if (absolute) own_level else level + own_level;
            segment.smoothing[0] = smoothingOf(segment_level + for_key_frame, sharpness);
            segment.smoothing[1] = smoothingOf(segment_level + for_key_frame + for_small_guesses, sharpness);
        }

        // Whether to keep these odds for the next frame of a film.
        _ = head.flag();
        for (&self.odds, tables.coefficient_updates) |*odd, update| if (head.one(update)) {
            odd.* = @intCast(head.number(8));
        };
        if (head.flag()) self.skip_odds = @intCast(head.number(8));
        try head.check();
    }

    fn readBlocks(self: *Frame, head: *Bools, parts_given: [8]Bools) Error!void {
        var parts = parts_given;
        const turns = (@as(usize, 1) << @intCast(self.part_bits)) - 1;
        for (0..self.down) |row| {
            const part = &parts[row & turns];
            var left = Neighbour{};
            var modes_left: [4]u8 = @splat(@backingInt(Guess.average));
            for (0..self.across) |column| try self.readBlock(head, part, row, column, &left, &modes_left);
            try head.check();
            try part.check();
        }
    }

    fn readBlock(self: *Frame, head: *Bools, part: *Bools, row: usize, column: usize, left: *Neighbour, modes_left: *[4]u8) Error!void {
        const which: usize = if (self.segment_odds) |odds| (if (head.one(odds[0])) 2 + head.bit(odds[2]) else head.bit(odds[1])) else 0;
        const segment = &self.segments[which];
        const told_skip = if (self.skip_odds) |odds| head.one(odds) else false;
        const small = !head.one(145);
        var modes: [16]u8 = undefined;
        const modes_above = self.modes_above[column * 4 ..][0..4];
        var whole: Guess = .average;
        if (small) {
            for (0..4) |y| for (0..4) |x| {
                const odds = tables.block_modes[@as(usize, modes_above[x]) * 90 + @as(usize, modes_left[y]) * 9 ..][0..9];
                const mode = readSmallGuess(head, odds);
                modes[y * 4 + x] = mode;
                modes_above[x] = mode;
                modes_left[y] = mode;
            };
        } else {
            whole = if (head.one(156)) (if (head.flag()) .gradient else .across) else (if (head.one(163)) .down else .average);
            @memset(modes_above, @backingInt(whole));
            @memset(modes_left, @backingInt(whole));
        }
        const chroma: Guess = if (!head.one(142)) .average else if (!head.one(114)) .down else if (head.one(183)) .gradient else .across;

        const above = &self.above[column];
        var residue: Residue = .{};
        if (told_skip) {
            const mean_above = above.mean;
            const mean_left = left.mean;
            above.* = .{ .mean = small and mean_above };
            left.* = .{ .mean = small and mean_left };
        } else self.readResidue(part, segment, small, above, left, &residue);
        self.blocks[row * self.across + column] = .{ .smoothing = segment.smoothing[@intFromBool(small)], .inside = small or residue.any };

        const at = self.luma.index(column * 16, row * 16);
        if (small) {
            self.guessSmall(at, row, column, &modes, &residue);
        } else {
            guessWhole(self.luma, at, 16, whole, row > 0, column > 0);
            if (residue.any) for (0..16) |part_index| {
                addResidue(self.luma, at + part_index / 4 * 4 * self.luma.stride + part_index % 4 * 4, &residue.values[part_index]);
            };
        }
        for ([_]Plane{ self.blue, self.red }, 0..) |channel, channel_index| {
            const corner = channel.index(column * 8, row * 8);
            guessWhole(channel, corner, 8, chroma, row > 0, column > 0);
            if (residue.any) for (0..4) |part_index| {
                addResidue(channel, corner + part_index / 2 * 4 * channel.stride + part_index % 2 * 4, &residue.values[16 + channel_index * 4 + part_index]);
            };
        }
    }

    fn readResidue(self: *const Frame, part: *Bools, segment: *const Segment, small: bool, above: *Neighbour, left: *Neighbour, residue: *Residue) void {
        var kind: usize = 3;
        var first: usize = 0;
        if (!small) {
            // The means of the sixteen parts are corrected together.
            var means: [16]i32 = @splat(0);
            const context = @as(usize, @intFromBool(above.mean)) + @intFromBool(left.mean);
            const end = self.readNumbers(part, 1, context, segment.luma_mean, 0, &means);
            above.mean = end > 0;
            left.mean = end > 0;
            spreadMeans(&means, residue);
            kind = 0;
            first = 1;
        }
        for (0..4) |y| for (0..4) |x| {
            const values = &residue.values[y * 4 + x];
            const context = @as(usize, above.luma >> @intCast(x) & 1) + (left.luma >> @intCast(y) & 1);
            const end = self.readNumbers(part, kind, context, segment.luma, first, values);
            setBit(u4, &above.luma, x, end > first);
            setBit(u4, &left.luma, y, end > first);
            if (end > 1 or values[0] != 0) residue.any = true;
        };
        inline for (.{ "blue", "red" }, 0..) |channel, channel_index| {
            for (0..2) |y| for (0..2) |x| {
                const values = &residue.values[16 + channel_index * 4 + y * 2 + x];
                const context = @as(usize, @field(above, channel) >> @intCast(x) & 1) + (@field(left, channel) >> @intCast(y) & 1);
                const end = self.readNumbers(part, 2, context, segment.chroma, 0, values);
                setBit(u2, &@field(above, channel), x, end > 0);
                setBit(u2, &@field(left, channel), y, end > 0);
                if (end > 0) residue.any = true;
            };
        }
    }

    /// Up to sixteen numbers, the low frequencies first. What comes back is
    /// one past the last that was written.
    fn readNumbers(self: *const Frame, part: *Bools, kind: usize, context: usize, steps: [2]i32, first: usize, out: *[16]i32) usize {
        var at = first;
        var odds = self.oddsAt(kind, at, context);
        while (at < 16) {
            if (!part.one(odds[0])) return at;
            while (!part.one(odds[1])) {
                at += 1;
                if (at == 16) return 16;
                odds = self.oddsAt(kind, at, 0);
            }
            var value: i32 = 1;
            if (part.one(odds[2])) value = readLarge(part, odds);
            const next_context: usize = if (value == 1) 1 else 2;
            if (part.flag()) value = -value;
            // As the format's own decoder holds it.
            out[zigzag[at]] = @as(i16, @truncate(value * steps[@intFromBool(at > 0)]));
            at += 1;
            if (at < 16) odds = self.oddsAt(kind, at, next_context);
        }
        return 16;
    }

    fn oddsAt(self: *const Frame, kind: usize, at: usize, context: usize) *const [11]u8 {
        return self.odds[((kind * 8 + bands[at]) * 3 + context) * 11 ..][0..11];
    }

    /// Sixteen parts of 4 by 4, each guessed from the ones before it.
    fn guessSmall(self: *const Frame, at: usize, row: usize, column: usize, modes: *const [16]u8, residue: *const Residue) void {
        const bytes = self.luma.bytes;
        const stride = self.luma.stride;
        // Above and to the right: the next block's, for every row of parts.
        var beyond: [4]u8 = bytes[at - stride + 16 ..][0..4].*;
        if (row > 0 and column + 1 == self.across) beyond = @splat(bytes[at - stride + 15]);
        for (modes, 0..) |mode, part_index| {
            const x = part_index % 4;
            const y = part_index / 4;
            const corner = at + y * 4 * stride + x * 4;
            var edge: [13]u8 = undefined;
            for (0..4) |down| edge[3 - down] = bytes[corner + down * stride - 1];
            edge[4..9].* = bytes[corner - stride - 1 ..][0..5].*;
            edge[9..13].* = if (x == 3) beyond else bytes[corner - stride + 4 ..][0..4].*;
            guessPart(bytes, corner, stride, mode, &edge);
            if (residue.any) addResidue(self.luma, corner, &residue.values[part_index]);
        }
    }

    fn smooth(self: *Frame) void {
        if (!self.smooths) return;
        for (0..self.down) |row| for (0..self.across) |column| {
            const block = self.blocks[row * self.across + column];
            const rule = block.smoothing;
            if (rule.limit == 0) continue;
            const planes = [_]Plane{ self.luma, self.blue, self.red };
            for (planes[0..if (self.simple) 1 else 3], 0..) |channel, index| {
                const side: usize = if (index == 0) 16 else 8;
                const at = channel.index(column * side, row * side);
                const work = Smoother{ .bytes = channel.bytes, .side = side, .rule = rule, .simple = self.simple };
                if (column > 0) work.edge(at, 1, channel.stride, true);
                if (block.inside) for (1..side / 4) |inner| work.edge(at + inner * 4, 1, channel.stride, false);
                if (row > 0) work.edge(at, channel.stride, 1, true);
                if (block.inside) for (1..side / 4) |inner| work.edge(at + inner * 4 * channel.stride, channel.stride, 1, false);
            }
        };
    }
};

/// The corrections of one block: sixteen parts of luma, four of blue, four of
/// red.
const Residue = struct {
    values: [24][16]i32 = @splat(@splat(0)),
    any: bool = false,
};

fn setBit(comptime Flags: type, flags: *Flags, at: usize, value: bool) void {
    const mask = @as(Flags, 1) << @intCast(at);
    if (value) flags.* |= mask else flags.* &= ~mask;
}

fn stepAt(steps: *const [128]u16, quality: i32, most: i32) i32 {
    return steps[@intCast(std.math.clamp(quality, 0, most))];
}

fn smoothingOf(wanted: i32, sharpness: u5) Smoothing {
    const level = std.math.clamp(wanted, 0, 63);
    if (level == 0) return .{};
    var inner = level;
    if (sharpness > 0) inner = @min(inner >> @as(u5, if (sharpness > 4) 2 else 1), 9 - @as(i32, sharpness));
    inner = @max(inner, 1);
    return .{ .limit = 2 * level + inner, .inner_limit = inner, .sharp = if (level >= 40) 2 else if (level >= 15) 1 else 0 };
}

const zigzag = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
const bands = [16]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7 };

/// Two or more.
fn readLarge(part: *Bools, odds: *const [11]u8) i32 {
    if (!part.one(odds[3])) {
        if (!part.one(odds[4])) return 2;
        return 3 + @as(i32, @intCast(part.bit(odds[5])));
    }
    if (!part.one(odds[6])) {
        if (!part.one(odds[7])) return 5 + @as(i32, @intCast(part.bit(159)));
        const high = part.bit(165);
        return 7 + @as(i32, @intCast(2 * high + part.bit(145)));
    }
    const high = part.bit(odds[8]);
    const group = 2 * high + part.bit(odds[9 + high]);
    const chances: []const u8 = switch (group) {
        0 => &.{ 173, 148, 140 },
        1 => &.{ 176, 155, 140, 135 },
        2 => &.{ 180, 157, 141, 134, 130 },
        else => &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 },
    };
    var value: u32 = 0;
    for (chances) |chance| value = value << 1 | part.bit(chance);
    return @intCast(value + 3 + (@as(u32, 8) << @intCast(group)));
}

/// The ten guesses for a 4 by 4 part, by their numbers in the file.
const average_4 = 0;
const gradient_4 = 1;

fn readSmallGuess(head: *Bools, odds: *const [9]u8) u8 {
    if (!head.one(odds[0])) return average_4;
    if (!head.one(odds[1])) return gradient_4;
    if (!head.one(odds[2])) return 2;
    if (!head.one(odds[3])) {
        if (!head.one(odds[4])) return 3;
        return if (!head.one(odds[5])) 4 else 5;
    }
    if (!head.one(odds[6])) return 6;
    if (!head.one(odds[7])) return 7;
    return if (!head.one(odds[8])) 8 else 9;
}

/// A whole block of one channel from its edges. Outside the picture the format
/// has 127 above and 129 to the left, except for the average, which leaves
/// them out.
fn guessWhole(channel: Plane, at: usize, side: usize, guess: Guess, has_above: bool, has_left: bool) void {
    const bytes = channel.bytes;
    const stride = channel.stride;
    const above = bytes[at - stride ..][0..side];
    switch (guess) {
        .average => {
            var sum: u32 = 0;
            if (has_above) for (above) |value| {
                sum += value;
            };
            if (has_left) for (0..side) |y| {
                sum += bytes[at + y * stride - 1];
            };
            const count: u32 = @intCast(side * (@as(usize, @intFromBool(has_above)) + @intFromBool(has_left)));
            const mean: u8 = if (count == 0) 128 else @intCast((sum + count / 2) / count);
            for (0..side) |y| @memset(bytes[at + y * stride ..][0..side], mean);
        },
        .down => for (0..side) |y| @memcpy(bytes[at + y * stride ..][0..side], above),
        .across => for (0..side) |y| @memset(bytes[at + y * stride ..][0..side], bytes[at + y * stride - 1]),
        .gradient => gradient(bytes, at, stride, side),
    }
}

fn gradient(bytes: []u8, at: usize, stride: usize, side: usize) void {
    const corner: i32 = bytes[at - stride - 1];
    for (0..side) |y| {
        const start = at + y * stride;
        const change = @as(i32, bytes[start - 1]) - corner;
        for (bytes[start..][0..side], bytes[at - stride ..][0..side]) |*to, above| to.* = clip(above + change);
    }
}

fn clip(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, 255));
}

/// `edge` runs from the bottom left, up, over the corner (`[4]`) and along the
/// row above, eight pixels of it.
fn guessPart(bytes: []u8, at: usize, stride: usize, mode: u8, edge: *const [13]u8) void {
    switch (mode) {
        average_4 => {
            var sum: u32 = 4;
            for (edge[0..4]) |value| sum += value;
            for (edge[5..9]) |value| sum += value;
            for (0..4) |y| @memset(bytes[at + y * stride ..][0..4], @intCast(sum >> 3));
        },
        gradient_4 => gradient(bytes, at, stride, 4),
        2 => {
            var row: [4]u8 = undefined;
            for (&row, 0..) |*value, x| value.* = three(edge, 4 + x);
            for (0..4) |y| bytes[at + y * stride ..][0..4].* = row;
        },
        3 => for (0..4) |y| {
            // The last of the column counts twice.
            const value = if (y == 3) blend(edge[1], edge[0], edge[0]) else three(edge, 2 - y);
            @memset(bytes[at + y * stride ..][0..4], value);
        },
        // Down and to the right, at 45 degrees.
        4 => for (0..4) |y| for (0..4) |x| {
            bytes[at + y * stride + x] = three(edge, 3 + x - y);
        },
        // Down and to the left, the last pixel twice.
        6 => for (0..4) |y| for (0..4) |x| {
            bytes[at + y * stride + x] = if (x + y == 6) blend(edge[11], edge[12], edge[12]) else three(edge, 5 + x + y);
        },
        else => {
            const shape = &slants[mode];
            for (0..4) |y| for (0..4) |x| {
                const place = shape[y * 4 + x];
                const from = place >> 1;
                bytes[at + y * stride + x] = if (place & 1 == 1) three(edge, from) else two(edge, from);
            };
            // Two guesses run past the end of the edge.
            if (mode == 9) {
                const last = edge[0];
                bytes[at + stride + 3] = blend(edge[1], last, last);
                bytes[at + 2 * stride + 1] = blend(edge[1], last, last);
                for ([_]usize{ 2 * stride + 2, 2 * stride + 3, 3 * stride, 3 * stride + 1, 3 * stride + 2, 3 * stride + 3 }) |beyond| bytes[at + beyond] = last;
            }
        },
    }
}

fn blend(one: u32, middle: u32, other: u32) u8 {
    return @intCast((one + 2 * middle + other + 2) >> 2);
}

/// Three neighbours along the edge, from `from`.
fn three(edge: *const [13]u8, from: usize) u8 {
    return blend(edge[from], edge[from + 1], edge[from + 2]);
}

fn two(edge: *const [13]u8, from: usize) u8 {
    return @intCast((@as(u32, edge[from]) + edge[from + 1] + 1) >> 1);
}

/// Where each pixel of a slanted guess comes from: twice a place on the edge,
/// and one more when it blends three there instead of two.
const slants = blk: {
    var shapes: [10][16]u8 = @splat(@splat(0));
    shapes[5] = .{
        8, 10, 12, 14,
        7, 9,  11, 13,
        5, 8,  10, 12,
        3, 7,  9,  11,
    };
    shapes[7] = .{
        10, 12, 14, 16,
        11, 13, 15, 17,
        12, 14, 16, 19,
        13, 15, 17, 21,
    };
    shapes[8] = .{
        6, 7, 9, 11,
        4, 5, 6, 7,
        2, 3, 4, 5,
        0, 1, 2, 3,
    };
    // The zeros are written over: they come from the end of the edge.
    shapes[9] = .{
        4, 3, 2, 1,
        2, 1, 0, 0,
        0, 0, 0, 0,
        0, 0, 0, 0,
    };
    break :blk shapes;
};

/// Hand the corrected means of a block to its sixteen parts.
fn spreadMeans(means: *const [16]i32, residue: *Residue) void {
    var held: [16]i32 = undefined;
    for (0..4) |column| {
        const outer_sum = means[column] + means[12 + column];
        const inner_sum = means[4 + column] + means[8 + column];
        const inner_gap = means[4 + column] - means[8 + column];
        const outer_gap = means[column] - means[12 + column];
        held[column] = outer_sum + inner_sum;
        held[8 + column] = outer_sum - inner_sum;
        held[4 + column] = outer_gap + inner_gap;
        held[12 + column] = outer_gap - inner_gap;
    }
    for (0..4) |row| {
        const line = held[row * 4 ..][0..4];
        const outer_sum = line[0] + 3 + line[3];
        const inner_sum = line[1] + line[2];
        const inner_gap = line[1] - line[2];
        const outer_gap = line[0] + 3 - line[3];
        const spread = [4]i32{ outer_sum + inner_sum, outer_gap + inner_gap, outer_sum - inner_sum, outer_gap - inner_gap };
        for (spread, 0..) |value, column| residue.values[row * 4 + column][0] = @as(i16, @truncate(value >> 3));
    }
}

/// Sixteen frequencies back to pixels, added to the guess.
fn addResidue(channel: Plane, at: usize, values: *const [16]i32) void {
    var any: i32 = 0;
    for (values[1..]) |value| any |= value;
    if (any == 0) {
        if (values[0] == 0) return;
        const change = (values[0] + 4) >> 3;
        for (0..4) |y| for (channel.bytes[at + y * channel.stride ..][0..4]) |*pixel| {
            pixel.* = clip(pixel.* + change);
        };
        return;
    }
    var held: [16]i32 = undefined;
    for (0..4) |line| held[line * 4 ..][0..4].* = turn(values[line], values[4 + line], values[8 + line], values[12 + line]);
    for (0..4) |y| {
        const row = turn(held[y] +% 4, held[4 + y], held[8 + y], held[12 + y]);
        for (channel.bytes[at + y * channel.stride ..][0..4], row) |*pixel, change| pixel.* = clip(pixel.* + (change >> 3));
    }
}

/// One line of the transform. It wraps, as no honest file makes it.
fn turn(first: i32, second: i32, third: i32, fourth: i32) [4]i32 {
    const sum = first +% third;
    const gap = first -% third;
    const low = (second *% 35468 >> 16) -% ((fourth *% 20091 >> 16) +% fourth);
    const high = ((second *% 20091 >> 16) +% second) +% (fourth *% 35468 >> 16);
    return .{ sum +% high, gap +% low, gap -% low, sum -% high };
}

/// Smooths the edges of one block in one channel.
const Smoother = struct {
    bytes: []u8,
    side: usize,
    rule: Smoothing,
    simple: bool,

    /// The edge before `start`. `over` steps across it, `along` follows it, and
    /// `outer` is one between two blocks, not inside one.
    fn edge(self: Smoother, start: usize, over: usize, along: usize, outer: bool) void {
        const most = 2 * (self.rule.limit + @as(i32, if (outer) 4 else 0)) + 1;
        for (0..self.side) |step| {
            const at = start + step * along;
            const before: [4]i32 = .{ self.get(at - over), self.get(at - 2 * over), self.get(at - 3 * over), self.get(at - 4 * over) };
            const after: [4]i32 = .{ self.get(at), self.get(at + over), self.get(at + 2 * over), self.get(at + 3 * over) };
            if (4 * apart(before[0], after[0]) + apart(before[1], after[1]) > most) continue;
            if (self.simple) {
                self.small(at, over, before, after);
                continue;
            }
            const inner = self.rule.inner_limit;
            if (apart(before[3], before[2]) > inner or apart(before[2], before[1]) > inner or apart(before[1], before[0]) > inner) continue;
            if (apart(after[3], after[2]) > inner or apart(after[2], after[1]) > inner or apart(after[1], after[0]) > inner) continue;
            const sharp = apart(before[1], before[0]) > self.rule.sharp or apart(after[1], after[0]) > self.rule.sharp;
            if (sharp) self.small(at, over, before, after) else if (outer) self.wide(at, over, before, after) else self.middling(at, over, before, after);
        }
    }

    fn get(self: Smoother, at: usize) i32 {
        return self.bytes[at];
    }

    fn small(self: Smoother, at: usize, over: usize, before: [4]i32, after: [4]i32) void {
        const gap = 3 * (after[0] - before[0]) + toByte(before[1] - after[1]);
        self.bytes[at - over] = clip(before[0] + toSmall((gap + 3) >> 3));
        self.bytes[at] = clip(after[0] - toSmall((gap + 4) >> 3));
    }

    fn middling(self: Smoother, at: usize, over: usize, before: [4]i32, after: [4]i32) void {
        const gap = 3 * (after[0] - before[0]);
        const near_change = toSmall((gap + 4) >> 3);
        const far_change = (near_change + 1) >> 1;
        self.bytes[at - 2 * over] = clip(before[1] + far_change);
        self.bytes[at - over] = clip(before[0] + toSmall((gap + 3) >> 3));
        self.bytes[at] = clip(after[0] - near_change);
        self.bytes[at + over] = clip(after[1] - far_change);
    }

    fn wide(self: Smoother, at: usize, over: usize, before: [4]i32, after: [4]i32) void {
        const gap = toByte(3 * (after[0] - before[0]) + toByte(before[1] - after[1]));
        for ([3]i32{ 27, 18, 9 }, 0..) |share, distance| {
            const change = (share * gap + 63) >> 7;
            self.bytes[at - (distance + 1) * over] = clip(before[distance] + change);
            self.bytes[at + distance * over] = clip(after[distance] - change);
        }
    }
};

fn apart(one: i32, other: i32) i32 {
    return @intCast(@abs(one - other));
}

fn toByte(value: i32) i32 {
    return std.math.clamp(value, -128, 127);
}

fn toSmall(value: i32) i32 {
    return std.math.clamp(value, -16, 15);
}

/// Luma at every pixel, the other two at every second one each way, filled in
/// by nine parts of the nearest, three and three of the next, and one of the
/// furthest.
fn toColour(picture: Picture, frame: Frame) void {
    const width: usize = picture.width;
    const last_row = (picture.height + 1) / 2 - 1;
    for (0..picture.height) |y| {
        const luma = frame.luma.bytes[frame.luma.index(0, y)..][0..width];
        const near_row = y / 2;
        const far_row = if (y % 2 == 1) @min(near_row + 1, last_row) else near_row -| 1;
        const half = (width + 1) / 2;
        const blue = [2][]const u8{ frame.blue.bytes[frame.blue.index(0, near_row)..][0..half], frame.blue.bytes[frame.blue.index(0, far_row)..][0..half] };
        const red = [2][]const u8{ frame.red.bytes[frame.red.index(0, near_row)..][0..half], frame.red.bytes[frame.red.index(0, far_row)..][0..half] };
        for (picture.pixels[y * width ..][0..width], luma, 0..) |*pixel, light, x|
            pixel.* = colourOf(light, between(blue, x, width), between(red, x, width));
    }
}

/// `rows` are the nearest and the next.
fn between(rows: [2][]const u8, x: usize, width: usize) i32 {
    const here = x / 2;
    if (x == 0 or (x + 1 == width and width % 2 == 0)) return @intCast((3 * @as(u32, rows[0][here]) + rows[1][here] + 2) >> 2);
    const beside = if (x % 2 == 1) here + 1 else here - 1;
    const nearest: u32 = rows[0][here];
    const next: u32 = @as(u32, rows[0][beside]) + rows[1][here];
    const all = nearest + next + rows[1][beside] + 8;
    return @intCast(((all + 2 * next) / 8 + nearest) / 2);
}

fn colourOf(light: i32, blue: i32, red: i32) [4]u8 {
    const scaled = light * 19077 >> 8;
    return .{
        clip((scaled + (red * 26149 >> 8) - 14234) >> 6),
        clip((scaled - (blue * 6419 >> 8) - (red * 13320 >> 8) + 8708) >> 6),
        clip((scaled + (blue * 33050 >> 8) - 17685) >> 6),
        255,
    };
}
