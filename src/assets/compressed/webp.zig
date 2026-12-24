//! WebP, as `EXT_texture_webp` puts it in a model: the box around one picture,
//! written lossy (`webp_lossy.zig`, with its alpha beside it) or lossless
//! (`webp_lossless.zig`). Written from the container specification and libwebp
//! 1.6.0 (BSD-3-Clause; PORTING.md).
const std = @import("std");
const Budget = @import("budget.zig").Budget;
const lossless = @import("webp_lossless.zig");
const lossy = @import("webp_lossy.zig");

const Allocator = std.mem.Allocator;
pub const Picture = lossy.Picture;
pub const Error = lossy.Error || error{NotWebp};

/// Whether `bytes` start as a WebP file does.
pub fn is(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
}

/// The picture in a whole WebP file, as eight-bit red, green, blue and alpha.
/// `Unsupported` is a moving one.
pub fn decode(arena: Allocator, budget: *Budget, bytes: []const u8) Error!Picture {
    if (!is(bytes)) return error.NotWebp;
    var rest = bytes[12..];
    var alpha: ?[]const u8 = null;
    var canvas: ?[2]u32 = null;
    while (rest.len >= 8) {
        const length: usize = std.mem.readInt(u32, rest[4..8], .little);
        if (length > rest.len - 8) return error.Truncated;
        const body = rest[8..][0..length];
        const name = rest[0..4].*;
        rest = rest[@min(rest.len, 8 + length + length % 2)..];
        switch (@as(u32, @bitCast(name))) {
            tag("VP8X") => {
                // Said once: of two, which is it?
                if (canvas != null) return error.BadData;
                if (body.len < 10) return error.Truncated;
                canvas = .{ @as(u32, std.mem.readInt(u24, body[4..7], .little)) + 1, @as(u32, std.mem.readInt(u24, body[7..10], .little)) + 1 };
            },
            tag("VP8L") => return onCanvas(canvas, try lossless.decode(arena, budget, body)),
            tag("VP8 ") => {
                const picture = try onCanvas(canvas, try lossy.decode(arena, budget, body));
                if (alpha) |chunk| try putAlpha(arena, budget, picture, chunk);
                return picture;
            },
            tag("ALPH") => alpha = body,
            tag("ANIM"), tag("ANMF") => return error.Unsupported,
            else => {},
        }
    }
    return error.Truncated;
}

/// A still picture fills the canvas its box names, when it names one. libwebp
/// refuses a file of two sizes too.
fn onCanvas(canvas: ?[2]u32, picture: Picture) error{BadData}!Picture {
    const size = canvas orelse return picture;
    return if (size[0] == picture.width and size[1] == picture.height) picture else error.BadData;
}

fn tag(comptime name: *const [4]u8) u32 {
    return @bitCast(name.*);
}

/// The alpha beside a lossy picture: plain or compressed, each value maybe
/// written as its difference from the ones before it.
fn putAlpha(arena: Allocator, budget: *Budget, picture: Picture, chunk: []const u8) Error!void {
    if (chunk.len == 0) return error.Truncated;
    const method = chunk[0] & 3;
    const order: enum(u2) { none, across, down, gradient } = @fromBackingInt(@intCast(chunk[0] >> 2 & 3));
    if (chunk[0] >> 5 != 0) return error.BadData;
    const count = picture.pixels.len;
    const values = switch (method) {
        0 => blk: {
            if (chunk.len - 1 < count) return error.Truncated;
            break :blk try arena.dupe(u8, chunk[1..][0..count]);
        },
        1 => try lossless.decodeAlpha(arena, budget, chunk[1..], picture.width, picture.height),
        else => return error.BadData,
    };
    try budget.spend(count);
    const width = picture.width;
    if (order != .none) for (values, 0..) |*value, at| {
        const x = at % width;
        const left = if (x > 0) values[at - 1] else if (at > 0) values[at - width] else 0;
        value.* +%= if (at < width) left else switch (order) {
            .none => unreachable,
            .across => left,
            .down => values[at - width],
            // A row's first has only the one above.
            .gradient => if (x == 0) left else @intCast(std.math.clamp(@as(i32, left) + values[at - width] - values[at - width - 1], 0, 255)),
        };
    };
    for (picture.pixels, values) |*pixel, value| pixel[3] = value;
}

test {
    _ = @import("webp_tests.zig");
}
