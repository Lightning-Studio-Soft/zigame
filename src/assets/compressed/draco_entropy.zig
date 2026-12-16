//! The bottom layer of the Draco decoder (`draco.zig`): a cursor over the
//! compressed bytes, and the two range coders everything above is written in —
//! one for symbols, one for single bits. Ported from Google's Draco 1.5.7
//! (Apache-2.0; see PORTING.md).
const std = @import("std");
const span = @import("../../util/span.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The bytes end before the model does.
    Truncated,
    /// A field, table or index that no encoder writes.
    BadData,
    /// More work than one import may take (`budget.zig`).
    TooComplex,
    OutOfMemory,
};

/// Bytes read front to back. Every read is checked against what is left.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn left(self: *const Reader) usize {
        return self.bytes.len - self.at;
    }

    pub fn take(self: *Reader, length: usize) Error![]const u8 {
        if (!span.fits(usize, self.at, length, self.bytes.len)) return error.Truncated;
        defer self.at += length;
        return self.bytes[self.at..][0..length];
    }

    pub fn byte(self: *Reader) Error!u8 {
        return (try self.take(1))[0];
    }

    pub fn int(self: *Reader, comptime Int: type) Error!Int {
        return std.mem.readInt(Int, (try self.take(@sizeOf(Int)))[0..@sizeOf(Int)], .little);
    }

    pub fn float(self: *Reader) Error!f32 {
        return @bitCast(try self.int(u32));
    }

    /// Seven bits a byte, the low ones first, the top bit saying "more".
    pub fn varint(self: *Reader, comptime Int: type) Error!Int {
        const bits = @bitSizeOf(Int);
        var value: Int = 0;
        var shift: usize = 0;
        while (true) : (shift += 7) {
            const next = try self.byte();
            if (shift >= bits) return error.BadData;
            value |= @as(Int, next & 0x7F) << @intCast(shift);
            if (next & 0x80 == 0) return value;
        }
    }
};

/// Bits read from the low end of each byte up.
pub const BitReader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn read(self: *BitReader, count: u32) Error!u32 {
        if (count > 32) return error.BadData;
        if (count > self.bytes.len * 8 - self.at) return error.Truncated;
        var value: u32 = 0;
        var have: u32 = 0;
        while (have < count) {
            const shift: u3 = @intCast(self.at & 7);
            const usable = @min(8 - @as(u32, shift), count - have);
            const piece = (self.bytes[self.at >> 3] >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(usable)) - 1));
            value |= @as(u32, piece) << @intCast(have);
            have += usable;
            self.at += usable;
        }
        return value;
    }

    /// Whole bytes touched so far.
    pub fn bytesUsed(self: *const BitReader) usize {
        return (self.at + 7) / 8;
    }
};

/// The last bytes of a range-coded run hold its first state: how many of
/// them, in the top two bits of the last one.
fn initialState(run: []const u8, widest: usize, base: u32) Error!struct { state: u32, left: usize } {
    if (run.len == 0) return error.BadData;
    const width = @as(usize, run[run.len - 1] >> 6) + 1;
    if (width > widest or width > run.len) return error.BadData;
    var raw: u32 = 0;
    for (run[run.len - width ..], 0..) |part, index| raw |= @as(u32, part) << @intCast(index * 8);
    const state = (raw & ((@as(u32, 1) << @intCast(width * 8 - 2)) - 1)) + base;
    if (state >= base * 256) return error.BadData;
    return .{ .state = state, .left = run.len - width };
}

/// Single bits with one probability for the whole run.
pub const BitDecoder = struct {
    run: []const u8,
    left: usize,
    state: u32,
    probability_one: u8,

    const base: u32 = 4096;

    pub fn init(reader: *Reader) Error!BitDecoder {
        const probability_zero = try reader.byte();
        const run = try reader.take(try reader.varint(u32));
        const start = try initialState(run, 3, base);
        return .{ .run = run, .left = start.left, .state = start.state, .probability_one = 0 -% probability_zero };
    }

    pub fn next(self: *BitDecoder) bool {
        if (self.state < base and self.left > 0) {
            self.left -= 1;
            self.state = self.state *% 256 +% self.run[self.left];
        }
        const quotient = self.state >> 8;
        const remainder = self.state & 0xFF;
        const scaled = quotient * self.probability_one;
        if (remainder < self.probability_one) {
            self.state = scaled + remainder;
            return true;
        }
        self.state = self.state -% scaled -% self.probability_one;
        return false;
    }
};

/// Symbols with a probability each, read through a table of every remainder.
const SymbolDecoder = struct {
    precision_bits: u5,
    /// The symbol each remainder belongs to.
    lookup: []const u32,
    entries: []const Entry,
    run: []const u8 = &.{},
    left: usize = 0,
    state: u32 = 0,

    const Entry = struct { probability: u32, cumulative: u32 };

    /// The table as the file writes it: two bits of each entry's first byte
    /// say how many more bytes it has, or that a run of zeros follows.
    fn init(scratch: Allocator, budget: *Budget, reader: *Reader, symbol_bits: u32) Error!SymbolDecoder {
        const precision_bits: u5 = @intCast(std.math.clamp(symbol_bits * 3 / 2, 12, 20));
        const precision = @as(u32, 1) << precision_bits;
        const count = try reader.varint(u32);
        // A byte covers at most 64 symbols, and an empty table has no use:
        // it is only built to read at least one symbol.
        if (count == 0 or count / 64 > reader.left()) return error.BadData;
        try budget.spend(@as(u64, precision) + count);
        const entries = try scratch.alloc(Entry, count);
        const lookup = try scratch.alloc(u32, precision);
        var cumulative: u32 = 0;
        var index: usize = 0;
        while (index < count) {
            const first = try reader.byte();
            const form: u2 = @truncate(first);
            if (form == 3) {
                const run = @as(usize, first >> 2) + 1;
                if (run > count - index) return error.BadData;
                for (entries[index..][0..run]) |*entry| entry.* = .{ .probability = 0, .cumulative = cumulative };
                index += run;
                continue;
            }
            var probability: u32 = first >> 2;
            for (0..form) |extra| probability |= @as(u32, try reader.byte()) << @intCast(extra * 8 + 6);
            if (probability > precision - cumulative) return error.BadData;
            entries[index] = .{ .probability = probability, .cumulative = cumulative };
            @memset(lookup[cumulative..][0..probability], @intCast(index));
            cumulative += probability;
            index += 1;
        }
        if (cumulative != precision) return error.BadData;
        return .{ .precision_bits = precision_bits, .lookup = lookup, .entries = entries };
    }

    fn start(self: *SymbolDecoder, reader: *Reader) Error!void {
        const length = try reader.varint(u64);
        if (length > reader.left()) return error.Truncated;
        self.run = try reader.take(@intCast(length));
        const first = try initialState(self.run, 4, @as(u32, 4) << self.precision_bits);
        self.state = first.state;
        self.left = first.left;
    }

    fn next(self: *SymbolDecoder) u32 {
        const base = @as(u32, 4) << self.precision_bits;
        while (self.state < base and self.left > 0) {
            self.left -= 1;
            self.state = self.state *% 256 +% self.run[self.left];
        }
        const remainder = self.state & ((@as(u32, 1) << self.precision_bits) - 1);
        const symbol = self.lookup[remainder];
        const entry = self.entries[symbol];
        self.state = (self.state >> self.precision_bits) *% entry.probability +% remainder -% entry.cumulative;
        return symbol;
    }
};

/// Fill `out` with the next run of symbols. `components` values share one bit
/// length in the tagged form.
pub fn decodeSymbols(scratch: Allocator, budget: *Budget, reader: *Reader, components: usize, out: []u32) Error!void {
    if (out.len == 0) return;
    try budget.spend(out.len);
    switch (try reader.byte()) {
        // Tagged: a range-coded bit length per entry, then the bits.
        0 => {
            var lengths = try SymbolDecoder.init(scratch, budget, reader, 5);
            try lengths.start(reader);
            var bits = BitReader{ .bytes = reader.bytes[reader.at..] };
            var index: usize = 0;
            while (index < out.len) : (index += components) {
                const length = lengths.next();
                if (components > out.len - index) return error.BadData;
                for (out[index..][0..components]) |*value| value.* = try bits.read(length);
            }
            reader.at += bits.bytesUsed();
        },
        // Raw: every value is a range-coded symbol.
        1 => {
            const symbol_bits = try reader.byte();
            if (symbol_bits < 1 or symbol_bits > 18) return error.BadData;
            var symbols = try SymbolDecoder.init(scratch, budget, reader, symbol_bits);
            try symbols.start(reader);
            for (out) |*value| value.* = symbols.next();
        },
        else => return error.BadData,
    }
}

/// A symbol as the signed number it stands for: even is zero and up, odd is
/// minus one and down.
pub fn signedOf(symbol: u32) i32 {
    const magnitude: i32 = @intCast(symbol >> 1);
    return if (symbol & 1 == 0) magnitude else -magnitude - 1;
}
