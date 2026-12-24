//! PNG chunk bounds where `usize` is 32 bits. `zig build web-test` compiles this
//! file for wasm32-wasi and runs it under Node's WASI — the claim is the browser
//! build, so the native run of the same file (with the other PNG tests) proves
//! only that 64 bits never had the problem.
const std = @import("std");
const png = @import("png.zig");

/// A header, then a chunk claiming 0xFFFFFFF4 bytes of `IDAT`, then a few bytes
/// (`tests/fuzz/png/repro-chunk-length-wraps-32-bit.png` holds the same 57). At
/// 32 bits `pos + 12 + len` is 0x1_0000_0021, which wraps to 33 — no more than
/// the file holds — so the old check passed and the CRC ran over four gigabytes
/// past the end of the file (a trap in the browser).
const hostile = png.signature ++ "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89".* ++
    [_]u8{ 0xFF, 0xFF, 0xFF, 0xF4 } ++ "IDAT".* ++ @as([16]u8, @splat(0));

test "a chunk whose length is near 4 GiB is refused, not wrapped into one that fits" {
    var chunks = try png.ChunkIterator.init(&hostile);
    _ = try chunks.next();
    try std.testing.expectError(error.BadChunk, chunks.next());
    try std.testing.expectError(error.BadChunk, png.decode(std.testing.allocator, &hostile));
}
