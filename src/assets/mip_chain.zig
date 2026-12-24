//! **A texture's mip chain, built on the CPU** — the half of `assets/texture.zig`
//! that needs no GPU, so it can run on the background loader's thread
//! (`assets/loader.zig`) and be tested in the fast tier.
//!
//! CPU rather than a GPU blit chain, deliberately: the image was decoded on the
//! CPU anyway, a GPU chain would need a pipeline, a shader and a render pass
//! per level plus a submit in the middle of a frame's asset load, a box filter
//! is 33 % more pixel work on data already in cache, and averaging in **linear
//! light** — the thing that keeps a mipped albedo map from going dark — is
//! three lines here and another shader there.
//!
//! A chain that runs out of memory part-way keeps the levels it has: a texture
//! that aliases beats a texture that is missing. `Chain.wanted` still says how
//! many levels the texture is CREATED with, so the upload makes exactly the
//! texture it always made (the untouched levels stay zero, as before).
const std = @import("std");
const builtin = @import("builtin");
const level_file = @import("level_file.zig");

/// The longest side a texture has: what WebGPU gives every device, and no device
/// is asked for more. One past it is no texture at all, and whatever wears it
/// takes the frame down with it.
pub const max_side: u32 = 8192;

/// How a level's bytes are averaged: colour is decoded to linear light first,
/// numbers are averaged exactly as stored. `assets/texture.zig`'s `ColorSpace`
/// maps onto it one to one.
pub const Encoding = enum {
    /// Authored colour (base colour, emissive).
    srgb,
    /// Raw numbers (metallic-roughness, normals).
    linear,
};

/// How many mip levels a `width` x `height` texture has when the chain is
/// built: down to 1x1.
pub fn levelCount(width: u32, height: u32) u32 {
    var levels: u32 = 1;
    var side = @max(width, height);
    while (side > 1) : (side >>= 1) levels += 1;
    return levels;
}

/// One level's size, never below 1.
pub fn halved(value: u32) u32 {
    return @max(value >> 1, 1);
}

/// **A picture longer on a side than a texture may be**, as a message says it:
/// `{f}` reads after "x.png: ".
pub const TooBig = struct {
    width: u32,
    height: u32,

    /// Null for a picture that is a texture as it is.
    pub fn of(width: u32, height: u32) ?TooBig {
        return if (@max(width, height) > max_side) .{ .width = width, .height = height } else null;
    }

    /// The size it is drawn from: the first half of it that fits (`build`).
    pub fn drawn(self: TooBig) [2]u32 {
        var size = [2]u32{ self.width, self.height };
        while (@max(size[0], size[1]) > max_side) size = .{ halved(size[0]), halved(size[1]) };
        return size;
    }

    pub fn format(self: TooBig, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const size = self.drawn();
        try writer.print("{d}x{d} pixels are more than a texture holds ({d} on a side), so it is drawn from a copy of {d}x{d}; save it smaller, or cut it in pieces", .{ self.width, self.height, max_side, size[0], size[1] });
    }
};

/// What a chain's bytes are: four a pixel, or blocks of 4x4 pixels in 16 or 8
/// (`assets/texture_cook.zig`). A kept file names it by its number
/// (`assets/level_file.zig`): a new one goes at the end.
pub const Coding = enum(u8) {
    rgba8 = 0,
    bc7 = 1,
    /// Two channels: a normal's x and y.
    bc5 = 2,
    /// One channel, red.
    bc4 = 3,

    pub fn isBlocks(self: Coding) bool {
        return self != .rgba8;
    }

    /// What one block takes.
    pub fn blockBytes(self: Coding) usize {
        return switch (self) {
            .rgba8 => unreachable,
            .bc7, .bc5 => 16,
            .bc4 => 8,
        };
    }

    pub fn bytesFor(self: Coding, width: u32, height: u32) usize {
        return self.rowBytes(width) * self.rows(height);
    }

    /// One row of pixels, or of blocks.
    pub fn rowBytes(self: Coding, width: u32) usize {
        return if (self.isBlocks()) (@as(usize, width) + 3) / 4 * self.blockBytes() else @as(usize, width) * 4;
    }

    pub fn rows(self: Coding, height: u32) usize {
        return if (self.isBlocks()) (@as(usize, height) + 3) / 4 else height;
    }
};

/// One level of a chain, in the chain's coding: tightly packed RGBA8 rows, top
/// to bottom, or blocks the same way.
pub const Level = struct {
    width: u32,
    height: u32,
    rgba: []u8,
};

/// A texture's pixels, ready to upload: level 0 and every level built below
/// it, or, with some `skipped`, only the smaller ones. Owns every level's
/// bytes, level 0 included.
pub const Chain = struct {
    /// The levels the texture is created with — the full chain when mips were
    /// asked for (and the image is bigger than 1x1), else 1.
    wanted: u32,
    /// `wanted` slots; the first `built` hold a level.
    slots: []Level,
    /// Levels actually built, level 0 first; never 0. Fewer than `wanted`
    /// only when memory ran out part-way.
    built: u32,
    coding: Coding = .rgba8,
    /// How many of the picture's largest levels are not here: the first slot
    /// is this level of it. `picture` is then the size of its largest.
    skipped: u8 = 0,
    picture: level_file.Table.Size = .{ .width = 0, .height = 0 },
    /// The file those can be fetched from, when they are in one.
    rest: ?level_file.Rest = null,
    /// The size of the picture itself, when it is longer on a side than a
    /// texture may be (`max_side`) and level 0 is a half of it, or a half of that.
    whole: ?[2]u32 = null,

    /// The levels that exist, level 0 first.
    pub fn levels(self: *const Chain) []const Level {
        return self.slots[0..self.built];
    }

    pub fn width(self: *const Chain) u32 {
        return self.slots[0].width;
    }

    pub fn height(self: *const Chain) u32 {
        return self.slots[0].height;
    }

    /// The size of the picture's largest level, whether it is here or not.
    pub fn largest(self: *const Chain) level_file.Table.Size {
        return if (self.skipped > 0) self.picture else .{ .width = self.width(), .height = self.height() };
    }

    /// Let go of the `count` largest levels.
    pub fn drop(self: *Chain, allocator: std.mem.Allocator, count: u8) void {
        std.debug.assert(self.built == self.wanted and count < self.built);
        if (count == 0) return;
        self.picture = self.largest();
        self.skipped += count;
        for (self.slots[0..count]) |level| allocator.free(level.rgba);
        // The slots are freed as they were made, all of them.
        self.built -= count;
        self.wanted -= count;
        std.mem.copyForwards(Level, self.slots[0..self.built], self.slots[count..][0..self.built]);
    }

    /// Bytes held across every level.
    pub fn byteCount(self: *const Chain) usize {
        var total: usize = 0;
        for (self.levels()) |level| total += level.rgba.len;
        return total;
    }

    pub fn deinit(self: *Chain, allocator: std.mem.Allocator) void {
        for (self.levels()) |level| allocator.free(level.rgba);
        allocator.free(self.slots);
        self.* = undefined;
    }
};

/// Build the chain over `rgba` (`width * height * 4` bytes), **taking
/// ownership of it** as level 0 — it is freed with the chain, or here on
/// failure. `mips` false (or a 1x1 image) makes a one-level chain. A picture
/// longer than `max_side` is halved until it fits, with mips or without
/// (`Chain.whole`).
pub fn build(
    allocator: std.mem.Allocator,
    rgba: []u8,
    width: u32,
    height: u32,
    encoding: Encoding,
    mips: bool,
) error{OutOfMemory}!Chain {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    var top: Level = .{ .width = width, .height = height, .rgba = rgba };
    while (@max(top.width, top.height) > max_side) {
        errdefer allocator.free(top.rgba);
        const next = try half(allocator, top, encoding);
        allocator.free(top.rgba);
        top = next;
    }
    const wanted: u32 = if (mips and (top.width > 1 or top.height > 1)) levelCount(top.width, top.height) else 1;
    const slots = allocator.alloc(Level, wanted) catch |err| {
        allocator.free(top.rgba);
        return err;
    };
    slots[0] = top;
    var built: u32 = 1;
    while (built < wanted) : (built += 1) {
        // Out of memory keeps every level above this one — the same answer
        // the GPU-side chain gave when it built levels one at a time.
        slots[built] = half(allocator, slots[built - 1], encoding) catch break;
    }
    return .{ .wanted = wanted, .slots = slots, .built = built, .whole = if (top.width == width and top.height == height) null else .{ width, height } };
}

/// The level below `source`: half as wide and half as high, never below 1.
fn half(allocator: std.mem.Allocator, source: Level, encoding: Encoding) error{OutOfMemory}!Level {
    const next: Level = .{ .width = halved(source.width), .height = halved(source.height), .rgba = try allocator.alloc(u8, @as(usize, halved(source.width)) * halved(source.height) * 4) };
    downsample(source.rgba, source.width, source.height, next.rgba, next.width, next.height, encoding);
    return next;
}

/// A 2x2 box filter, **averaged in linear light** for an sRGB texture. Halving
/// an sRGB image by averaging its encoded bytes darkens it - the encoding is a
/// curve, so the mean of two encoded values is not the encoding of their mean -
/// which is why a naively-mipped albedo map goes a shade darker with every
/// level. A linear texture (metallic-roughness, normals) holds numbers, and its
/// bytes are averaged exactly as stored. Alpha is linear in both.
pub fn downsample(
    source: []const u8,
    source_width: u32,
    source_height: u32,
    destination: []u8,
    destination_width: u32,
    destination_height: u32,
    encoding: Encoding,
) void {
    switch (encoding) {
        .srgb => downsampleWith(source, source_width, source_height, destination, destination_width, destination_height, sharedCurve()),
        .linear => downsampleWith(source, source_width, source_height, destination, destination_width, destination_height, Stored{}),
    }
}

/// `downsample` with the curve chosen once, not per texel.
fn downsampleWith(
    source: []const u8,
    source_width: u32,
    source_height: u32,
    destination: []u8,
    destination_width: u32,
    destination_height: u32,
    curve: anytype,
) void {
    var row: u32 = 0;
    while (row < destination_height) : (row += 1) {
        const row0 = @min(row * 2, source_height - 1);
        const row1 = @min(row * 2 + 1, source_height - 1);
        var column: u32 = 0;
        while (column < destination_width) : (column += 1) {
            const column0 = @min(column * 2, source_width - 1);
            const column1 = @min(column * 2 + 1, source_width - 1);
            const taps = [4]usize{
                (@as(usize, row0) * source_width + column0) * 4,
                (@as(usize, row0) * source_width + column1) * 4,
                (@as(usize, row1) * source_width + column0) * 4,
                (@as(usize, row1) * source_width + column1) * 4,
            };
            const out = (@as(usize, row) * destination_width + column) * 4;
            inline for (0..3) |channel| {
                var total: f32 = 0;
                for (taps) |tap| total += curve.decode(source[tap + channel]);
                destination[out + channel] = curve.encode(total * 0.25);
            }
            var alpha: f32 = 0;
            for (taps) |tap| alpha += @floatFromInt(source[tap + 3]);
            destination[out + 3] = @intFromFloat(@round(alpha * 0.25));
        }
    }
}

/// Numbers as stored: the curve of a linear texture.
const Stored = struct {
    fn decode(_: Stored, byte: u8) f32 {
        return toLinear(byte, .linear);
    }

    fn encode(_: Stored, value: f32) u8 {
        return fromLinear(value, .linear);
    }
};

/// **The sRGB curve as two tables**, filled once from `toLinear` and
/// `fromLinear`, so a chain holds exactly the bytes the formula gives. A `pow`
/// per tap was two thirds of the time a textured game took to its first
/// picture (Lamplighter, 2026-12-13).
const Curve = struct {
    /// Every byte in linear light.
    linear: [256]f32,
    /// `steps[byte]`: the bits of the smallest value that encodes to `byte` or
    /// more. Positive floats sort like their bits. `steps[256]` is past every value.
    steps: [257]u32,
    /// The byte at the start of each of `buckets` equal parts of 0..1: where
    /// the search begins, never more than a step or two away.
    first: [buckets + 1]u8,

    const buckets = 4096;
    /// How near a step (in the last place) the formula itself is asked: `pow`
    /// is not promised to rise with every float, so a step can be ragged.
    const ragged = 16;

    fn fill(self: *Curve) void {
        for (&self.linear, 0..) |*value, byte| value.* = toLinear(@intCast(byte), .srgb);
        self.steps[0] = 0;
        self.steps[256] = std.math.maxInt(u32);
        for (1..256) |byte| {
            var below = self.steps[byte - 1];
            var above: u32 = @bitCast(@as(f32, 1));
            while (above - below > 1) {
                const middle = below + (above - below) / 2;
                if (fromLinear(@bitCast(middle), .srgb) >= byte) above = middle else below = middle;
            }
            self.steps[byte] = above;
        }
        var byte: usize = 0;
        for (&self.first, 0..) |*first, bucket| {
            const start: u32 = @bitCast(@as(f32, @floatFromInt(bucket)) / buckets);
            while (start >= self.steps[byte + 1]) byte += 1;
            first.* = @intCast(byte);
        }
    }

    fn decode(self: *const Curve, byte: u8) f32 {
        return self.linear[byte];
    }

    fn encode(self: *const Curve, value: f32) u8 {
        const clamped = std.math.clamp(value, 0, 1);
        const bits: u32 = @bitCast(clamped);
        var byte: usize = self.first[@intFromFloat(clamped * buckets)];
        while (bits >= self.steps[byte + 1]) byte += 1;
        if (bits - self.steps[byte] < ragged or self.steps[byte + 1] - bits <= ragged) return fromLinear(clamped, .srgb);
        return @intCast(byte);
    }
};

var curve_storage: Curve = undefined;
var curve_state: std.atomic.Value(CurveState) = .init(.empty);
const CurveState = enum(u32) { empty, filling, ready };

/// The table, filled by whichever thread asks first (a decode runs on the
/// frame's thread or a loader's). Filling takes well under a millisecond, so a
/// second thread arriving meanwhile spins.
fn sharedCurve() *const Curve {
    while (true) switch (curve_state.load(.acquire)) {
        .ready => return &curve_storage,
        .empty => if (curve_state.cmpxchgStrong(.empty, .filling, .acquire, .monotonic) == null) {
            curve_storage.fill();
            curve_state.store(.ready, .release);
        },
        .filling => std.atomic.spinLoopHint(),
    };
}

/// How many times the sRGB curve's `pow` ran, ever: counted in test builds only
/// (`mip_chain_tests.zig` holds a chain to next to none).
pub var curve_evaluations: std.atomic.Value(u64) = .init(0);

fn countEvaluation() void {
    if (comptime builtin.is_test) _ = curve_evaluations.fetchAdd(1, .monotonic);
}

/// One byte as a linear value (sRGB decoded, or the raw 0..1 number).
pub fn toLinear(byte: u8, encoding: Encoding) f32 {
    const value = @as(f32, @floatFromInt(byte)) / 255.0;
    if (encoding == .linear) return value;
    countEvaluation();
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
}

/// The inverse of `toLinear`, back to a byte.
pub fn fromLinear(value: f32, encoding: Encoding) u8 {
    const clamped = std.math.clamp(value, 0, 1);
    if (encoding == .srgb) countEvaluation();
    const encoded = if (encoding == .linear)
        clamped
    else if (clamped <= 0.0031308)
        clamped * 12.92
    else
        1.055 * std.math.pow(f32, clamped, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(std.math.clamp(encoded, 0, 1) * 255.0));
}

test {
    _ = @import("mip_chain_tests.zig");
}
