//! **The order sprites are drawn in** (docs/RENDERING.md → "Sprites and
//! tilemaps"): by layer, then by world-space Y, and in collection order where
//! both are equal — what a stable sort on `(layer, y)` gives.
//!
//! The frame packs both into one 64-bit key and sorts the keys with a stable
//! radix sort, skipping the bytes every key shares (one layer: the top four).
//! It was a stable comparison sort of the 96-byte entries themselves: a
//! quarter of a 10,000-sprite frame (2026-12-08). Pure, no GPU: the core tier
//! tests it against that sort.
const std = @import("std");

/// One sprite's place: its key and its position in the collected list.
pub const Keyed = struct {
    key: u64,
    index: u32,
};

/// The key of a sprite on `layer` at height `y`: keys compare as `(layer,
/// y)` do. -0 and +0 are one height; a NaN height sorts after every number
/// (a comparison sort left it wherever it fell).
pub fn key(layer: i32, y: f32) u64 {
    const layer_bits: u32 = @as(u32, @bitCast(layer)) ^ 0x8000_0000;
    const height: f32 = if (y == 0) 0 else y;
    const bits: u32 = @bitCast(height);
    // Negative floats order backwards as integers: flip them all; set the
    // sign bit of the rest so they come after.
    const y_bits: u32 = if (bits & 0x8000_0000 != 0) ~bits else bits | 0x8000_0000;
    return (@as(u64, layer_bits) << 32) | y_bits;
}

/// Sort `items` by key, equal keys keeping their order, using `scratch`
/// (at least as long). Returns whichever of the two holds the result.
pub fn sort(items: []Keyed, scratch: []Keyed) []Keyed {
    std.debug.assert(scratch.len >= items.len);
    if (items.len < 2) return items;
    // Every byte's histogram in one pass.
    var counts: [8][256]u32 = @splat(@splat(0));
    for (items) |item| {
        inline for (0..8) |byte| counts[byte][@as(u8, @truncate(item.key >> (byte * 8)))] += 1;
    }
    var source = items;
    var target = scratch[0..items.len];
    for (0..8) |byte| {
        const histogram = &counts[byte];
        // A byte every key shares orders nothing.
        if (histogram[@as(u8, @truncate(source[0].key >> @intCast(byte * 8)))] == items.len) continue;
        var offsets: [256]u32 = undefined;
        var total: u32 = 0;
        for (histogram, &offsets) |count, *offset| {
            offset.* = total;
            total += count;
        }
        const shift: u6 = @intCast(byte * 8);
        for (source) |item| {
            const digit: u8 = @truncate(item.key >> shift);
            target[offsets[digit]] = item;
            offsets[digit] += 1;
        }
        const done = target;
        target = source;
        source = done;
    }
    return source;
}

test {
    _ = @import("sprite_order_tests.zig");
}
