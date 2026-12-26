//! The answers about painted glows that are kept (`painted_glows.zig`).
const std = @import("std");
const testing = std.testing;
const zm = @import("zmath");
const glow_share = @import("glow_share.zig");
const painted_glows = @import("painted_glows.zig");

const allocator = testing.allocator;
const Look = painted_glows.Look;

/// Ask as the traced scene does. True when it had to be worked out.
fn asks(glows: *painted_glows.PaintedGlows, look: Look) bool {
    if (glows.get(allocator, look) != null) return false;
    glows.put(allocator, look, 1);
    return true;
}

test "painted_glows: a thing that turns is worked out once, whatever its size" {
    var glows: painted_glows.PaintedGlows = .{};
    defer glows.deinit(allocator);
    for ([_][3]f32{ .{ 0.4, 0.4, 0.4 }, .{ 1, 1, 1 }, .{ 0.05, 2.5, 1.7 } }) |size| {
        var worked_out: usize = 0;
        for (0..100) |step| {
            const turn = @as(f32, @floatFromInt(step)) * 0.37;
            const matrix = zm.mul(zm.mul(zm.scaling(size[0], size[1], size[2]), zm.matFromRollPitchYaw(turn, turn * 0.7, turn * 1.9)), zm.translation(turn, 0, -turn));
            worked_out += @intFromBool(asks(&glows, .{ .number = 1, .scale = glow_share.scaleOf(matrix) }));
        }
        try testing.expect(worked_out == 1);
    }
}

test "painted_glows: things of one mesh with other sizes and pictures don't push each other out" {
    var glows: painted_glows.PaintedGlows = .{};
    defer glows.deinit(allocator);
    var worked_out: usize = 0;
    for (0..20) |_| for (0..5) |number| for (0..100) |size| {
        const larger = 0.2 * std.math.pow(f32, 1.03, @floatFromInt(size));
        worked_out += @intFromBool(asks(&glows, .{ .number = number, .scale = .{ larger, 1, larger } }));
    };
    try testing.expectEqual(@as(usize, 500), worked_out);
}

test "painted_glows: what is asked again stays, and the rest is let go of" {
    var glows: painted_glows.PaintedGlows = .{};
    defer glows.deinit(allocator);
    const stays: Look = .{ .number = 0 };
    try testing.expect(asks(&glows, stays));
    for (1..5 * painted_glows.kept_least) |number| {
        try testing.expect(asks(&glows, .{ .number = number }));
        if (number % 100 == 0) try testing.expect(!asks(&glows, stays));
        try testing.expect(glows.young.count() <= painted_glows.kept_least and glows.old.count() <= painted_glows.kept_least);
    }
    try testing.expect(asks(&glows, .{ .number = 1 }));
}

test "painted_glows: another picture, size or place in it is another answer, and nothing is no number" {
    var glows: painted_glows.PaintedGlows = .{};
    defer glows.deinit(allocator);
    const first: Look = .{ .number = 1, .uv_offset = .{ 0.25, 0 } };
    try testing.expect(asks(&glows, first));
    for ([_]Look{
        .{ .number = 2, .uv_offset = .{ 0.25, 0 } },
        .{ .number = 1, .uv_offset = .{ 0.5, 0 } },
        .{ .number = 1, .uv_offset = .{ 0.25, 0 }, .uv_scale = .{ 2, 1 } },
        .{ .number = 1, .uv_offset = .{ 0.25, 0 }, .scale = .{ 1.05, 1, 1 } },
        .{ .number = 1, .uv_offset = .{ 0.25, 0 }, .scale = .{ 1, 1.05, 1 } },
        .{ .number = 1, .uv_offset = .{ 0.25, 0 }, .scale = .{ 0, std.math.inf(f32), std.math.nan(f32) } },
        .{ .number = 1, .uv_offset = .{ std.math.inf(f32), std.math.nan(f32) } },
    }) |look| try testing.expect(asks(&glows, look));
    // A picture goes on where it ends.
    try testing.expect(!asks(&glows, .{ .number = 1, .uv_offset = .{ 3.25, -1 } }));
    // What an answer is worked out for is as good as what was asked.
    const rounded = (Look{ .number = 1, .uv_offset = .{ 0.301, 0.999 }, .scale = .{ 0.4, 1, 37.3 } }).rounded();
    try testing.expectApproxEqAbs(@as(f32, 0.301), rounded.uv_offset[0], 0.008);
    try testing.expectEqual(@as(f32, 0), rounded.uv_offset[1]);
    for ([_]f32{ 0.4, 1, 37.3 }, rounded.scale) |asked, larger| try testing.expectApproxEqRel(asked, larger, 0.006);
}
