//! Fuzz target: Radiance HDR (`image/hdr.zig`) — an `Environment`'s HDRI sky,
//! read whole and at the importer's thumbnail width.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const hdr = @import("../../image/hdr.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// Radiance HDR (`image/hdr.zig`): an `Environment`'s HDRI sky.
pub const target = Target{
    .name = "hdr",
    .format = .binary,
    .run = runHdr,
    .dictionary = &.{ "#?RADIANCE\n", "FORMAT=32-bit_rle_rgbe\n", "EXPOSURE=", "\n\n", "-Y ", "+Y ", " +X ", "\x02\x02" },
};

fn runHdr(allocator: Allocator, input: []const u8) anyerror!void {
    _ = try hdr.parseHeader(input);
    // The importer's check reads a panorama at a few dozen texels wide.
    var small = try hdr.decode(allocator, input, .{ .max_output_width = 64 });
    small.deinit(allocator);
    var full = try hdr.decode(allocator, input, .{});
    full.deinit(allocator);
}
