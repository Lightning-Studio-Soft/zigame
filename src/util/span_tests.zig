//! `span.fits` at the width the browser build has: every case below is a
//! length read out of a file into a 32-bit size, where the obvious addition
//! wraps and the obvious check passes.
const std = @import("std");
const span = @import("span.zig");

const expect = std.testing.expect;

test "a length that would wrap a 32-bit size does not fit, where the addition would have said it did" {
    // A PNG chunk at offset 8 declaring 0xFFFFFFF4 bytes, in a 100-byte file:
    // `8 + 12 + len` is 0x1_0000_0008, which a u32 holds as 8 — "fits".
    const header: u32 = 12;
    const len: u32 = 0xFFFF_FFF4;
    const wrapped = @addWithOverflow(@addWithOverflow(@as(u32, 8), header)[0], len);
    try expect(wrapped[1] == 1 and wrapped[0] <= 100);
    try expect(!span.fits(u32, 8 + header, len, 100));

    // A GLB chunk at offset 20 declaring 0xFFFFFFF0 bytes, in a 28-byte file.
    try expect(!span.fits(u32, 20, 0xFFFF_FFF0, 28));
    try expect(!span.fits(u32, 20, std.math.maxInt(u32), 28));
}

test "what fits exactly still fits, one byte more does not, and a start past the end never does" {
    try expect(span.fits(u32, 0, 0, 0));
    try expect(span.fits(u32, 20, 8, 28));
    try expect(!span.fits(u32, 20, 9, 28));
    try expect(span.fits(u32, 28, 0, 28));
    try expect(!span.fits(u32, 29, 0, 28));
    try expect(span.fits(u32, std.math.maxInt(u32), 0, std.math.maxInt(u32)));
    try expect(!span.fits(u32, 1, std.math.maxInt(u32), std.math.maxInt(u32)));
    // The same answers at the native width.
    try expect(span.fits(usize, 20, 8, 28));
    try expect(!span.fits(usize, 20, std.math.maxInt(usize), 28));
}
