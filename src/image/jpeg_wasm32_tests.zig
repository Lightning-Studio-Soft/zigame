//! JPEG where `usize` is 32 bits. `zig build web-test` compiles this file for
//! wasm32-wasi and runs it under Node's WASI, so a browser game's textures
//! are proven to be the native ones, and a size that does not fit 32 bits to
//! be refused rather than wrapped.
const std = @import("std");
const jpeg = @import("jpeg.zig");
const png = @import("png.zig");
const corpus = @import("fuzz_corpus");

fn seed(name: []const u8) []const u8 {
    for (corpus.seedsOf("jpeg")) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.bytes;
    }
    @panic("no such seed");
}

test "a JPEG decodes to the same pixels in the browser" {
    const allocator = std.testing.allocator;
    var want = try png.decode(allocator, @embedFile("fixtures/420.png"));
    defer want.deinit(allocator);
    for ([_][]const u8{ "420-35x27.jpg", "progressive-restarts-35x27.jpg" }) |name| {
        var got = try jpeg.decode(allocator, seed(name));
        defer got.deinit(allocator);
        try std.testing.expectEqualSlices(u8, want.rgba, got.rgba);
    }
}

test "65535 x 65535 is too large, not a size that wrapped" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.dupe(u8, seed("420-35x27.jpg"));
    defer allocator.free(bytes);
    const frame = std.mem.indexOf(u8, bytes, &.{ 0xFF, 0xC0 }).?;
    @memset(bytes[frame + 5 ..][0..4], 0xFF);
    try std.testing.expectError(error.TooLarge, jpeg.decode(allocator, bytes));
}
