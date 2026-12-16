//! What the picture decoders here share: bits read from the low end of each
//! byte up, prefix (Huffman) codes over them, and the picture they fill in.
const std = @import("std");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The bytes end before the picture does.
    Truncated,
    /// Not what any encoder writes.
    BadData,
    /// More steps than one import may take.
    TooComplex,
    OutOfMemory,
};

/// Longest side and most pixels of a picture from a compressed texture: what
/// graphics cards commonly take, and as many pixels as 8192 by 8192.
pub const max_side = 16384;
pub const max_pixels = 8192 * 8192;

/// Eight-bit red, green, blue and alpha, row by row from the top.
pub const Picture = struct {
    width: u32,
    height: u32,
    pixels: [][4]u8,

    pub fn init(arena: Allocator, budget: *Budget, width: u32, height: u32) Error!Picture {
        if (width == 0 or height == 0) return error.BadData;
        if (width > max_side or height > max_side) return error.TooComplex;
        const count = @as(usize, width) * height;
        if (count > max_pixels) return error.TooComplex;
        try budget.spend(count);
        return .{ .width = width, .height = height, .pixels = try arena.alloc([4]u8, count) };
    }

    /// Put a 4 by 4 block in its place, less what hangs over the edges.
    pub fn putBlock(self: Picture, block_x: usize, block_y: usize, block: *const [16][4]u8) void {
        for (0..4) |y| for (0..4) |x| {
            const across = block_x * 4 + x;
            const down = block_y * 4 + y;
            if (across < self.width and down < self.height) self.pixels[down * self.width + across] = block[y * 4 + x];
        };
    }
};

pub const Bits = struct {
    bytes: []const u8,
    at: usize = 0,
    held: u64 = 0,
    count: u32 = 0,

    /// The next `wanted` bits (at most 32) without taking them; zeros past the
    /// end.
    pub fn peek(self: *Bits, wanted: u32) u32 {
        if (self.count < wanted) while (self.count <= 56 and self.at < self.bytes.len) {
            self.held |= @as(u64, self.bytes[self.at]) << @intCast(self.count);
            self.at += 1;
            self.count += 8;
        };
        return @truncate(self.held & ((@as(u64, 1) << @intCast(wanted)) - 1));
    }

    /// Take bits that `peek` showed.
    pub fn drop(self: *Bits, taken: u32) Error!void {
        if (taken > self.count) return error.Truncated;
        self.held = if (taken == 64) 0 else self.held >> @intCast(taken);
        self.count -= taken;
    }

    pub fn read(self: *Bits, wanted: u32) Error!u32 {
        const value = self.peek(wanted);
        try self.drop(wanted);
        return value;
    }
};

/// A canonical prefix code: shorter codes first, and by symbol among equals.
pub const Code = struct {
    fast: []const Entry,
    fast_bits: u5,
    /// How many symbols have each length.
    counts: [max_length + 1]u16,
    /// The symbols in the order of their codes.
    symbols: []const u16,

    pub const max_length = 16;
    const Entry = struct { symbol: u16, length: u8 };
    const longer: u8 = 0xFF;

    /// What a code of one symbol costs to read.
    pub const Lone = enum { its_length, nothing };

    /// Null when no symbol has a length.
    pub fn init(arena: Allocator, budget: *Budget, lengths: []const u8, lone: Lone) Error!?Code {
        var counts: [max_length + 1]u16 = @splat(0);
        var longest: u5 = 0;
        var used: usize = 0;
        for (lengths) |length| {
            if (length == 0) continue;
            if (length > max_length) return error.BadData;
            counts[length] += 1;
            longest = @max(longest, @as(u5, @intCast(length)));
            used += 1;
        }
        if (used == 0) return null;
        // Every string of bits must lead to one symbol.
        var room: u32 = 0;
        for (1..max_length + 1) |length| room += @as(u32, counts[length]) << @intCast(max_length - length);
        if (used > 1 and room != 1 << max_length) return error.BadData;

        const symbols = try arena.alloc(u16, used);
        var places: [max_length + 2]usize = @splat(0);
        for (1..max_length + 1) |length| places[length + 1] = places[length] + counts[length];
        for (lengths, 0..) |length, symbol| {
            if (length == 0) continue;
            symbols[places[length]] = @intCast(symbol);
            places[length] += 1;
        }

        const fast_bits: u5 = @min(longest, 9);
        const fast = try arena.alloc(Entry, @as(usize, 1) << fast_bits);
        try budget.spend(lengths.len + fast.len);
        @memset(fast, .{ .symbol = 0, .length = longer });
        if (used == 1 and lone == .nothing) {
            @memset(fast, .{ .symbol = symbols[0], .length = 0 });
            return .{ .fast = fast, .fast_bits = fast_bits, .counts = counts, .symbols = symbols };
        }
        var code: u32 = 0;
        var index: usize = 0;
        for (1..@as(usize, fast_bits) + 1) |length| {
            for (0..counts[length]) |_| {
                var slot: usize = @bitReverse(code) >> @intCast(32 - length);
                while (slot < fast.len) : (slot += @as(usize, 1) << @intCast(length))
                    fast[slot] = .{ .symbol = symbols[index], .length = @intCast(length) };
                code += 1;
                index += 1;
            }
            code <<= 1;
        }
        return .{ .fast = fast, .fast_bits = fast_bits, .counts = counts, .symbols = symbols };
    }

    pub fn next(self: *const Code, bits: *Bits) Error!u32 {
        const ahead = bits.peek(max_length);
        const entry = self.fast[ahead & (@as(u32, 1) << self.fast_bits) - 1];
        if (entry.length != longer) {
            try bits.drop(entry.length);
            return entry.symbol;
        }
        var code: u32 = 0;
        var first: u32 = 0;
        var index: u32 = 0;
        for (1..max_length + 1) |length| {
            code = code << 1 | (ahead >> @intCast(length - 1) & 1);
            const count = self.counts[length];
            if (code - first < count) {
                try bits.drop(@intCast(length));
                return self.symbols[index + (code - first)];
            }
            index += count;
            first = (first + count) << 1;
        }
        return error.BadData;
    }
};
