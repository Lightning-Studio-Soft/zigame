//! **The pictures that editor tests make for a person to look at** (`.zig-cache/ui-review/*.png`), drawn and written
//! only with `ZIGAME_UI_SHOTS=1`. No test asks anything of them: what a test checks it measures, or reads off a frame
//! it draws whether these are wanted or not. Where the GPU is the CPU, drawing costs ten times all the rest.
const std = @import("std");
const Harness = @import("pane_test_harness.zig").Harness;
const ui_dump = @import("ui_dump.zig");

const allocator = std.testing.allocator;

pub fn wanted() bool {
    return std.c.getenv("ZIGAME_UI_SHOTS") != null;
}

/// The frame just drawn, as `.zig-cache/ui-review/<name>`.
pub fn write(harness: *Harness, comptime name: []const u8, args: anytype) !void {
    if (!wanted()) return;
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path: [200]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/" ++ name, args));
}

/// `count` frames of `body`: the last two drawn when the pictures are wanted, all of them only measured when not.
pub fn settle(harness: *Harness, body: anytype, count: usize) !void {
    if (!wanted()) return harness.settle(body, count);
    try harness.settle(body, count - 2);
    const drawn = harness.drawn;
    harness.drawn = true;
    defer harness.drawn = drawn;
    try harness.settle(body, 2);
}
