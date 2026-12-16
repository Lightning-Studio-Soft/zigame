//! The smaller of Basis Universal's two texture codecs, ETC1S, as a KTX2 file
//! holds it ("BasisLZ"): two palettes for the whole file — block colours, and
//! which of a block's four shades each pixel takes — and for each picture a
//! stream saying which of each a block uses.
//!
//! Ported from basis_universal 1.16.4 (Apache-2.0; PORTING.md).
const std = @import("std");
const bits_mod = @import("bits.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;
const Bits = bits_mod.Bits;
const Code = bits_mod.Code;
const Error = bits_mod.Error;
const Picture = bits_mod.Picture;

/// How far a block's four shades are from its colour.
const shade_steps = [8][4]i16{
    .{ -8, -2, 2, 8 },     .{ -17, -5, 5, 17 },   .{ -29, -9, 9, 29 },     .{ -42, -13, 13, 42 },
    .{ -60, -18, 18, 60 }, .{ -80, -24, 24, 80 }, .{ -106, -33, 33, 106 }, .{ -183, -47, 47, 183 },
};

const Endpoint = struct { color: [3]u8, steps: u3 };

/// What every picture in one file shares.
pub const Codebook = struct {
    endpoints: []const Endpoint,
    /// Sixteen shades, two bits each, from the top left along the rows.
    selectors: []const u32,
    prediction: Code,
    endpoint_step: Code,
    selector: Code,
    run: Code,
    history_size: usize,

    pub fn init(
        arena: Allocator,
        budget: *Budget,
        endpoint_count: usize,
        endpoint_bytes: []const u8,
        selector_count: usize,
        selector_bytes: []const u8,
        table_bytes: []const u8,
    ) Error!Codebook {
        if (endpoint_count == 0 or selector_count == 0) return error.BadData;
        try budget.spend((endpoint_count + selector_count) * 4);
        var tables = Bits{ .bytes = table_bytes };
        var self: Codebook = undefined;
        for ([_]*Code{ &self.prediction, &self.endpoint_step, &self.selector, &self.run }) |code|
            code.* = try readCode(arena, budget, &tables) orelse return error.BadData;
        self.history_size = try tables.read(13);
        if (self.history_size == 0) return error.BadData;
        self.endpoints = try readEndpoints(arena, budget, endpoint_count, endpoint_bytes);
        self.selectors = try readSelectors(arena, budget, selector_count, selector_bytes);
        return self;
    }
};

fn readEndpoints(arena: Allocator, budget: *Budget, count: usize, bytes: []const u8) Error![]const Endpoint {
    var bits = Bits{ .bytes = bytes };
    var codes: [4]Code = undefined;
    for (&codes) |*code| code.* = try readCode(arena, budget, &bits) orelse return error.BadData;
    const gray = try bits.read(1) == 1;
    const endpoints = try arena.alloc(Endpoint, count);
    var last = Endpoint{ .color = @splat(16), .steps = 0 };
    for (endpoints) |*endpoint| {
        last.steps = @truncate(last.steps + try codes[3].next(&bits));
        for (last.color[0..if (gray) 1 else 3]) |*part| {
            const code = &codes[if (part.* <= 9) 0 else if (part.* <= 21) 1 else 2];
            part.* = @intCast((part.* + try code.next(&bits)) & 31);
        }
        if (gray) last.color = @splat(last.color[0]);
        endpoint.* = last;
    }
    return endpoints;
}

fn readSelectors(arena: Allocator, budget: *Budget, count: usize, bytes: []const u8) Error![]const u32 {
    var bits = Bits{ .bytes = bytes };
    // Palettes kept outside the file: an idea the format dropped.
    if (try bits.read(2) != 0) return error.BadData;
    const plain = try bits.read(1) == 1;
    const step = if (plain) null else try readCode(arena, budget, &bits);
    const selectors = try arena.alloc(u32, count);
    for (selectors, 0..) |*selector, index| {
        if (plain or index == 0) {
            selector.* = try bits.read(32);
            continue;
        }
        const code = step orelse return error.BadData;
        var change: [4]u8 = undefined;
        for (&change) |*byte| byte.* = std.math.cast(u8, try code.next(&bits)) orelse return error.BadData;
        selector.* = selectors[index - 1] ^ std.mem.readInt(u32, &change, .little);
    }
    return selectors;
}

/// A prefix code, itself written with one. Null when it has no symbols.
fn readCode(arena: Allocator, budget: *Budget, bits: *Bits) Error!?Code {
    const count = try bits.read(14);
    if (count == 0) return null;
    const order = [21]u8{ 17, 18, 19, 20, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15, 16 };
    const given = try bits.read(5);
    if (given == 0 or given > order.len) return error.BadData;
    var length_lengths: [order.len]u8 = @splat(0);
    for (order[0..given]) |symbol| length_lengths[symbol] = @intCast(try bits.read(3));
    const length_code = try Code.init(arena, budget, &length_lengths, .its_length) orelse return error.BadData;
    const lengths = try arena.alloc(u8, count);
    @memset(lengths, 0);
    var at: usize = 0;
    while (at < count) {
        const symbol = try length_code.next(bits);
        if (symbol <= 16) {
            lengths[at] = @intCast(symbol);
            at += 1;
            continue;
        }
        const run = switch (symbol) {
            17 => 3 + try bits.read(3),
            18 => 11 + try bits.read(7),
            19 => 3 + try bits.read(2),
            else => 7 + try bits.read(7),
        };
        if (run > count - at) return error.BadData;
        if (symbol >= 19) {
            if (at == 0 or lengths[at - 1] == 0) return error.BadData;
            @memset(lengths[at..][0..run], lengths[at - 1]);
        }
        at += run;
    }
    return try Code.init(arena, budget, lengths, .its_length) orelse error.BadData;
}

/// A number in groups of `width` bits, each followed by whether more come.
fn readGroups(bits: *Bits, width: u5) Error!u32 {
    var value: u32 = 0;
    var shift: u32 = 0;
    while (shift < 32) : (shift += width) {
        value |= try bits.read(width) << @intCast(shift);
        if (try bits.read(1) == 0) return value;
    }
    return error.BadData;
}

/// Recently used selectors, roughly most used first.
const History = struct {
    items: []u32,
    at: usize,

    fn add(self: *History, value: u32) void {
        self.items[self.at] = value;
        self.at += 1;
        if (self.at == self.items.len) self.at = self.items.len / 2;
    }
};

/// What a stream fills in: the picture's colour, or only its alpha (kept as
/// the green of a second picture).
pub const Part = enum { color, alpha };

pub fn decode(arena: Allocator, budget: *Budget, codebook: *const Codebook, bytes: []const u8, picture: Picture, part: Part) Error!void {
    const across = (picture.width + 3) / 4;
    const down = (picture.height + 3) / 4;
    const total = @as(u64, across) * down;
    try budget.spend(total * 4);
    var bits = Bits{ .bytes = bytes };
    const history_items = try arena.alloc(u32, codebook.history_size);
    @memset(history_items, 0);
    var history = History{ .items = history_items, .at = history_items.len / 2 };
    // The row above, and for every two by two blocks the predictions of the
    // lower two, read with the upper ones.
    const above = try arena.alloc(u32, across);
    const lower = try arena.alloc(u8, across);
    @memset(above, 0);
    var endpoint_index: u32 = 0;
    var last_predictions: u32 = 0;
    var prediction_repeats: u32 = 0;
    var first_repeats: u32 = 0;
    const selector_count: u32 = @intCast(codebook.selectors.len);
    for (0..down) |block_y| {
        var predictions: u32 = 0;
        var above_left: u32 = 0;
        for (0..across) |block_x| {
            if (block_x & 1 == 0) {
                if (block_y & 1 == 0) {
                    if (prediction_repeats > 0) {
                        prediction_repeats -= 1;
                    } else {
                        const symbol = try codebook.prediction.next(&bits);
                        if (symbol > 256) return error.BadData;
                        if (symbol == 256) {
                            prediction_repeats = try readGroups(&bits, 4) +| 2;
                        } else last_predictions = symbol;
                    }
                    predictions = last_predictions;
                    lower[block_x] = @intCast(predictions >> 4);
                } else predictions = lower[block_x];
            }
            const prediction = predictions & 3;
            predictions >>= 2;
            switch (prediction) {
                0 => if (block_x == 0) return error.BadData,
                1 => {
                    if (block_y == 0) return error.BadData;
                    endpoint_index = above[block_x];
                },
                2 => {
                    if (block_x == 0 or block_y == 0) return error.BadData;
                    endpoint_index = above_left;
                },
                else => {
                    endpoint_index += try codebook.endpoint_step.next(&bits);
                    if (endpoint_index >= codebook.endpoints.len) endpoint_index -= @intCast(codebook.endpoints.len);
                    if (endpoint_index >= codebook.endpoints.len) return error.BadData;
                },
            }
            above_left = above[block_x];
            above[block_x] = endpoint_index;

            var symbol = selector_count;
            if (first_repeats > 0) {
                first_repeats -= 1;
            } else {
                symbol = try codebook.selector.next(&bits);
                if (symbol == selector_count + codebook.history_size) {
                    const run = try codebook.run.next(&bits);
                    if (run > 63) return error.BadData;
                    first_repeats = (if (run == 63) try readGroups(&bits, 7) else run) +| 2;
                    if (first_repeats >= total) return error.BadData;
                    symbol = selector_count;
                }
            }
            const selector_index = if (symbol < selector_count) blk: {
                history.add(symbol);
                break :blk symbol;
            } else blk: {
                const index = symbol - selector_count;
                if (index >= history.items.len) return error.BadData;
                const value = history.items[index];
                std.mem.swap(u32, &history.items[index / 2], &history.items[index]);
                break :blk value;
            };
            if (selector_index >= selector_count) return error.BadData;
            fill(picture, part, block_x, block_y, codebook.endpoints[endpoint_index], codebook.selectors[selector_index]);
        }
    }
}

fn fill(picture: Picture, part: Part, block_x: usize, block_y: usize, endpoint: Endpoint, selector: u32) void {
    var shades: [4][4]u8 = undefined;
    for (&shades, shade_steps[endpoint.steps]) |*shade, step| {
        for (shade[0..3], endpoint.color) |*value, color|
            value.* = @intCast(std.math.clamp(@as(i16, color << 3 | color >> 2) + step, 0, 255));
        shade[3] = 255;
    }
    for (0..@min(4, picture.height - block_y * 4)) |y| {
        const row = picture.pixels[(block_y * 4 + y) * picture.width + block_x * 4 ..];
        for (0..@min(4, picture.width - block_x * 4)) |x| {
            const shade = shades[selector >> @intCast(y * 8 + x * 2) & 3];
            switch (part) {
                .color => row[x] = shade,
                .alpha => row[x][3] = shade[1],
            }
        }
    }
}
