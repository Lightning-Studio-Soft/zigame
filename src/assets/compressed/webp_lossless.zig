//! The lossless half of WebP (VP8L): five prefix codes over pixels, copies of
//! earlier pixels, a small cache of recent ones, and up to four steps to undo
//! afterwards. Written from the specification and libwebp 1.6.0 (BSD-3-Clause;
//! PORTING.md). The same stream, without its header, carries the alpha of a
//! lossy picture.
const std = @import("std");
const Budget = @import("budget.zig").Budget;
const bits_mod = @import("bits.zig");

const Allocator = std.mem.Allocator;
const Bits = bits_mod.Bits;
const Code = bits_mod.Code;
pub const Error = bits_mod.Error;
pub const Picture = bits_mod.Picture;

/// The first byte of the stream.
const signature = 0x2F;

/// A whole VP8L chunk.
pub fn decode(arena: Allocator, budget: *Budget, bytes: []const u8) Error!Picture {
    var bits = Bits{ .bytes = bytes };
    if (try bits.read(8) != signature) return error.BadData;
    const width = try bits.read(14) + 1;
    const height = try bits.read(14) + 1;
    const has_alpha = try bits.read(1) == 1;
    if (try bits.read(3) != 0) return error.BadData;
    const picture = try Picture.init(arena, budget, width, height);
    const pixels = try decodePixels(arena, budget, &bits, width, height);
    for (picture.pixels, pixels) |*to, from| to.* = .{
        @truncate(from >> 16),
        @truncate(from >> 8),
        @truncate(from),
        if (has_alpha) @truncate(from >> 24) else 255,
    };
    return picture;
}

/// The alpha of a lossy picture: a stream without the header, whose green is
/// the value.
pub fn decodeAlpha(arena: Allocator, budget: *Budget, bytes: []const u8, width: u32, height: u32) Error![]u8 {
    var bits = Bits{ .bytes = bytes };
    const pixels = try decodePixels(arena, budget, &bits, width, height);
    const values = try arena.alloc(u8, pixels.len);
    for (values, pixels) |*to, from| to.* = @truncate(from >> 8);
    return values;
}

const Step = struct {
    kind: Kind,
    /// Width of the picture before this step.
    width: u32,
    /// Side of a tile, or pixels in a byte, as a power of two.
    shift: u5 = 0,
    /// One number per tile, or the palette.
    data: []const u32 = &.{},

    const Kind = enum(u2) { predict, cross_colour, add_green, palette };
};

/// `width * height` pixels, alpha in the top byte, then red, green and blue.
fn decodePixels(arena: Allocator, budget: *Budget, bits: *Bits, width: u32, height: u32) Error![]u32 {
    var steps: [4]Step = undefined;
    var step_count: usize = 0;
    var seen: u4 = 0;
    var narrow = width;
    while (try bits.read(1) == 1) {
        const kind: Step.Kind = @fromBackingInt(@intCast(try bits.read(2)));
        const mark = @as(u4, 1) << @backingInt(kind);
        if (seen & mark != 0) return error.BadData;
        seen |= mark;
        var step = Step{ .kind = kind, .width = narrow };
        switch (kind) {
            .predict, .cross_colour => {
                step.shift = @intCast(try bits.read(3) + 2);
                step.data = try decodeStream(arena, budget, bits, tiles(narrow, step.shift), tiles(height, step.shift), null);
            },
            .add_green => {},
            .palette => {
                const colours = try bits.read(8) + 1;
                step.shift = if (colours > 16) 0 else if (colours > 4) 1 else if (colours > 2) 2 else 3;
                const deltas = try decodeStream(arena, budget, bits, colours, 1, null);
                // An index past the colours the file lists is clear black.
                const palette = try arena.alloc(u32, 256);
                @memset(palette, 0);
                var colour: u32 = 0;
                for (deltas, palette[0..deltas.len]) |delta, *entry| {
                    colour = addPixels(colour, delta);
                    entry.* = colour;
                }
                step.data = palette;
                narrow = tiles(narrow, step.shift);
            },
        }
        steps[step_count] = step;
        step_count += 1;
    }

    const all = @as(usize, width) * height;
    const pixels = try arena.alloc(u32, all);
    _ = try decodeStream(arena, budget, bits, narrow, height, pixels[0 .. @as(usize, narrow) * height]);
    while (step_count > 0) {
        step_count -= 1;
        try budget.spend(all);
        undo(steps[step_count], pixels, height);
    }
    return pixels;
}

fn tiles(length: u32, shift: u5) u32 {
    return (length + (@as(u32, 1) << shift) - 1) >> shift;
}

/// The five codes a stretch of the picture is written with.
const Group = struct { green: Code, red: Code, blue: Code, alpha: Code, distance: Code };

const literals = 256;
const lengths = 24;
const distances = 40;

/// One picture of prefix codes and copies. `out` is where the main picture
/// goes; without it this is one of the small ones the format keeps its
/// settings in, which have no settings of their own.
fn decodeStream(arena: Allocator, budget: *Budget, bits: *Bits, width: u32, height: u32, out: ?[]u32) Error![]u32 {
    const cache_bits: u5 = if (try bits.read(1) == 1) @intCast(try bits.read(4)) else 0;
    if (cache_bits > 11) return error.BadData;
    const cache = try arena.alloc(u32, if (cache_bits > 0) @as(usize, 1) << cache_bits else 0);
    @memset(cache, 0);

    var tile_shift: u5 = 0;
    var tile_groups: []const u32 = &.{};
    var group_count: usize = 1;
    if (out != null and try bits.read(1) == 1) {
        tile_shift = @intCast(try bits.read(3) + 2);
        const picture = try decodeStream(arena, budget, bits, tiles(width, tile_shift), tiles(height, tile_shift), null);
        for (picture) |*pixel| {
            pixel.* = pixel.* >> 8 & 0xFFFF;
            group_count = @max(group_count, pixel.* + 1);
        }
        tile_groups = picture;
    }
    // Codes no tile names are in the file all the same.
    const named = try arena.alloc(bool, group_count);
    @memset(named, tile_groups.len == 0);
    for (tile_groups) |group| named[group] = true;
    const groups = try arena.alloc(Group, group_count);
    var spare: std.heap.ArenaAllocator = .init(arena);
    defer spare.deinit();
    for (groups, named) |*group, kept| {
        const memory = if (kept) arena else spare.allocator();
        group.* = .{
            .green = try readCode(memory, budget, bits, literals + lengths + cache.len),
            .red = try readCode(memory, budget, bits, literals),
            .blue = try readCode(memory, budget, bits, literals),
            .alpha = try readCode(memory, budget, bits, literals),
            .distance = try readCode(memory, budget, bits, distances),
        };
        if (!kept) _ = spare.reset(.retain_capacity);
    }

    const total = @as(usize, width) * height;
    const pixels = out orelse try arena.alloc(u32, total);
    try budget.spend(total * 2);
    const tiles_across = tiles(width, tile_shift);
    const within = (@as(u32, 1) << tile_shift) - 1;
    var at: usize = 0;
    var cached: usize = 0;
    var column: u32 = 0;
    var row: u32 = 0;
    var group = &groups[0];
    while (at < total) {
        if (tile_groups.len > 0 and column & within == 0) group = &groups[tile_groups[@as(usize, row >> tile_shift) * tiles_across + (column >> tile_shift)]];
        const symbol = try group.green.next(bits);
        var written: usize = 1;
        if (symbol < literals) {
            const red = try group.red.next(bits);
            const blue = try group.blue.next(bits);
            const alpha = try group.alpha.next(bits);
            pixels[at] = alpha << 24 | red << 16 | symbol << 8 | blue;
        } else if (symbol < literals + lengths) {
            written = try readCount(bits, symbol - literals);
            const back = planeDistance(width, try readCount(bits, try group.distance.next(bits)));
            if (back > at or written > total - at) return error.BadData;
            for (at..at + written) |to| pixels[to] = pixels[to - back];
        } else {
            while (cached < at) : (cached += 1) cache[cacheSlot(pixels[cached], cache_bits)] = pixels[cached];
            pixels[at] = cache[symbol - literals - lengths];
        }
        at += written;
        column += @intCast(written);
        if (column >= width) {
            row += column / width;
            column %= width;
        }
        // A copy can end inside a tile that other codes write.
        if (written > 1 and tile_groups.len > 0 and at < total)
            group = &groups[tile_groups[@as(usize, row >> tile_shift) * tiles_across + (column >> tile_shift)]];
    }
    return pixels;
}

fn cacheSlot(pixel: u32, cache_bits: u5) usize {
    return (pixel *% 0x1E35A7BD) >> @intCast(32 - @as(u6, cache_bits));
}

/// A copy's length or distance: short ones by symbol, longer ones with more
/// bits.
fn readCount(bits: *Bits, symbol: u32) Error!u32 {
    if (symbol < 4) return symbol + 1;
    const extra: u5 = @intCast((symbol - 2) >> 1);
    return ((2 + (symbol & 1)) << extra) + try bits.read(extra) + 1;
}

/// The first 120 distances name a pixel near this one in the rows above.
fn planeDistance(width: u32, code: u32) usize {
    if (code > near.len) return code - near.len;
    const place = near[code - 1];
    const distance = @as(i64, place >> 4) * width + 8 - (place & 15);
    return @intCast(@max(distance, 1));
}

/// Rows up in the high four bits, eight less the columns back in the low four.
const near = [120]u8{
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a, 0x26, 0x2a, 0x38, 0x05, 0x37, 0x39,
    0x15, 0x1b, 0x36, 0x3a, 0x25, 0x2b, 0x48, 0x04, 0x47, 0x49, 0x14, 0x1c, 0x35, 0x3b, 0x46, 0x4a,
    0x24, 0x2c, 0x58, 0x45, 0x4b, 0x34, 0x3c, 0x03, 0x57, 0x59, 0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d,
    0x44, 0x4c, 0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1e, 0x66, 0x6a, 0x22, 0x2e,
    0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b, 0x32, 0x3e, 0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f,
    0x64, 0x6c, 0x42, 0x4e, 0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b, 0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e,
    0x00, 0x74, 0x7c, 0x41, 0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d, 0x51, 0x5f, 0x40, 0x72,
    0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70,
};

const length_order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

fn readCode(arena: Allocator, budget: *Budget, bits: *Bits, symbols: usize) Error!Code {
    var held: [literals + lengths + (1 << 11)]u8 = @splat(0);
    const code_lengths = held[0..symbols];
    if (try bits.read(1) == 1) {
        // One symbol or two, written out.
        const two = try bits.read(1) == 1;
        const first = try bits.read(if (try bits.read(1) == 1) 8 else 1);
        if (first >= symbols) return error.BadData;
        code_lengths[first] = 1;
        if (two) {
            const second = try bits.read(8);
            if (second >= symbols) return error.BadData;
            code_lengths[second] = 1;
        }
    } else {
        var small: [length_order.len]u8 = @splat(0);
        const listed = try bits.read(4) + 4;
        for (length_order[0..listed]) |symbol| small[symbol] = @intCast(try bits.read(3));
        var memory: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        const code = try Code.init(fixed.allocator(), budget, &small, .nothing) orelse return error.BadData;
        var left: usize = symbols;
        if (try bits.read(1) == 1) {
            const wide = 2 + 2 * try bits.read(3);
            left = 2 + try bits.read(wide);
            if (left > symbols) return error.BadData;
        }
        var previous: u8 = 8;
        var symbol: usize = 0;
        while (symbol < symbols and left > 0) : (left -= 1) {
            const length = try code.next(bits);
            if (length < 16) {
                code_lengths[symbol] = @intCast(length);
                symbol += 1;
                if (length != 0) previous = @intCast(length);
                continue;
            }
            const repeats = switch (length) {
                16 => 3 + try bits.read(2),
                17 => 3 + try bits.read(3),
                else => 11 + try bits.read(7),
            };
            if (repeats > symbols - symbol) return error.BadData;
            @memset(code_lengths[symbol..][0..repeats], if (length == 16) previous else 0);
            symbol += repeats;
        }
    }
    return try Code.init(arena, budget, code_lengths, .nothing) orelse error.BadData;
}

fn undo(step: Step, pixels: []u32, height: u32) void {
    switch (step.kind) {
        .predict => undoPredict(step, pixels, height),
        .cross_colour => undoCrossColour(step, pixels, height),
        .add_green => for (pixels[0 .. @as(usize, step.width) * height]) |*pixel| {
            const green = pixel.* >> 8 & 0xFF;
            pixel.* = (pixel.* & 0xFF00FF00) | ((pixel.* & 0x00FF00FF) +% (green << 16 | green) & 0x00FF00FF);
        },
        .palette => undoPalette(step, pixels, height),
    }
}

/// Each byte of one added to the same byte of the other.
fn addPixels(one: u32, other: u32) u32 {
    const high = (one & 0xFF00FF00) +% (other & 0xFF00FF00);
    const low = (one & 0x00FF00FF) + (other & 0x00FF00FF);
    return (high & 0xFF00FF00) | (low & 0x00FF00FF);
}

const black: u32 = 0xFF000000;

fn undoPredict(step: Step, pixels: []u32, height: u32) void {
    const width: usize = step.width;
    const across = tiles(step.width, step.shift);
    pixels[0] = addPixels(pixels[0], black);
    for (1..width) |x| pixels[x] = addPixels(pixels[x], pixels[x - 1]);
    for (1..height) |y| {
        const row = y * width;
        pixels[row] = addPixels(pixels[row], pixels[row - width]);
        const modes = step.data[(y >> step.shift) * across ..];
        for (row + 1..row + width, 1..) |at, x| {
            const mode: u4 = @truncate(modes[x >> step.shift] >> 8);
            // Above and to the right of a row's last pixel is, as the format
            // has it, this row's first.
            const guess = predict(mode, pixels[at - 1], pixels[at - width - 1], pixels[at - width], pixels[at - width + 1]);
            pixels[at] = addPixels(pixels[at], guess);
        }
    }
}

fn predict(mode: u4, left: u32, above_left: u32, above: u32, above_right: u32) u32 {
    return switch (mode) {
        0, 14, 15 => black,
        1 => left,
        2 => above,
        3 => above_right,
        4 => above_left,
        5 => average(average(left, above_right), above),
        6 => average(left, above_left),
        7 => average(left, above),
        8 => average(above_left, above),
        9 => average(above, above_right),
        10 => average(average(left, above_left), average(above, above_right)),
        11 => closer(above, left, above_left),
        12 => eachByte(left, above, above_left, plane),
        13 => eachByte(average(left, above), above_left, 0, halfway),
    };
}

fn average(one: u32, other: u32) u32 {
    return ((one ^ other) & 0xFEFEFEFE) / 2 + (one & other);
}

/// Whichever of the two the third would be further from.
fn closer(above: u32, left: u32, corner: u32) u32 {
    var balance: i32 = 0;
    for (0..4) |channel| {
        const shift: u5 = @intCast(channel * 8);
        const corner_byte: i32 = @intCast(corner >> shift & 0xFF);
        const above_byte: i32 = @intCast(above >> shift & 0xFF);
        const left_byte: i32 = @intCast(left >> shift & 0xFF);
        balance += @as(i32, @intCast(@abs(left_byte - corner_byte))) - @as(i32, @intCast(@abs(above_byte - corner_byte)));
    }
    return if (balance <= 0) above else left;
}

fn plane(one: i32, other: i32, corner: i32) i32 {
    return one + other - corner;
}

fn halfway(middle: i32, corner: i32, _: i32) i32 {
    return middle + @divTrunc(middle - corner, 2);
}

fn eachByte(one: u32, other: u32, third: u32, comptime mix: fn (i32, i32, i32) i32) u32 {
    var result: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        const mixed = mix(@intCast(one >> shift & 0xFF), @intCast(other >> shift & 0xFF), @intCast(third >> shift & 0xFF));
        result |= @as(u32, @intCast(std.math.clamp(mixed, 0, 255))) << shift;
    }
    return result;
}

fn undoCrossColour(step: Step, pixels: []u32, height: u32) void {
    const width: usize = step.width;
    const across = tiles(step.width, step.shift);
    for (0..height) |y| {
        const rules = step.data[(y >> step.shift) * across ..];
        for (pixels[y * width ..][0..width], 0..) |*pixel, x| {
            const rule = rules[x >> step.shift];
            const green = pixel.* >> 8;
            const red = (pixel.* >> 16) +% shareOf(rule, green);
            const blue = pixel.* +% shareOf(rule >> 8, green) +% shareOf(rule >> 16, red);
            pixel.* = (pixel.* & 0xFF00FF00) | (red & 0xFF) << 16 | (blue & 0xFF);
        }
    }
}

/// How much of one channel to add to another, both as signed bytes.
fn shareOf(rule: u32, channel: u32) u32 {
    const factor: i32 = @as(i8, @bitCast(@as(u8, @truncate(rule))));
    const value: i32 = @as(i8, @bitCast(@as(u8, @truncate(channel))));
    return @bitCast(factor * value >> 5);
}

fn undoPalette(step: Step, pixels: []u32, height: u32) void {
    const width: usize = step.width;
    const packed_width: usize = tiles(step.width, step.shift);
    const index_bits: u5 = @as(u5, 8) >> @intCast(step.shift);
    const index_mask = (@as(u32, 1) << index_bits) - 1;
    const within = (@as(usize, 1) << step.shift) - 1;
    // Each row is at least as long unpacked, so from the end nothing is
    // written over before it is read.
    var y: usize = height;
    while (y > 0) {
        y -= 1;
        var x = width;
        while (x > 0) {
            x -= 1;
            const held = pixels[y * packed_width + (x >> step.shift)] >> 8;
            pixels[y * width + x] = step.data[held >> @intCast((x & within) * index_bits) & index_mask];
        }
    }
}
