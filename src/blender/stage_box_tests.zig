//! The box that stands in for a model being made is about the model's size:
//! each stage's against what that stage made (measured in its `.glb`).
const std = @import("std");
const stage_box = @import("stage_box.zig");
const scripts = @import("scripts.zig");

const expect = std.testing.expect;

const Made = struct { stage: []const u8, params: []const u8, size: [3]f32, bottom: f32 = 0 };

/// Width, height and depth of the file each call made.
const made = [_]Made{
    .{ .stage = "creature", .params = "{\"preset\":\"fox\"}", .size = .{ 0.31, 0.68, 0.85 } },
    .{ .stage = "creature", .params = "{\"preset\":\"kit\"}", .size = .{ 0.34, 0.75, 0.54 } },
    .{ .stage = "creature", .params = "{\"preset\":\"cat\"}", .size = .{ 0.26, 0.58, 0.77 } },
    .{ .stage = "rock", .params = "{}", .size = .{ 0.73, 0.58, 0.69 } },
    .{ .stage = "tree", .params = "{\"kind\":\"pine\",\"height\":6.5}", .size = .{ 3.8, 6.62, 3.81 } },
    .{ .stage = "tree", .params = "{\"kind\":\"round\",\"height\":5}", .size = .{ 4.01, 4.97, 4.09 } },
    .{ .stage = "bush", .params = "{\"radius\":0.8}", .size = .{ 1.64, 0.93, 1.61 } },
    .{ .stage = "bush", .params = "{\"radius\":0.3,\"height\":0.24}", .size = .{ 0.57, 0.3, 0.48 } },
    .{ .stage = "crystal", .params = "{}", .size = .{ 0.79, 1.02, 0.71 } },
    .{ .stage = "lantern", .params = "{\"style\":\"standing\"}", .size = .{ 0.46, 1.77, 0.46 } },
    .{ .stage = "island", .params = "{}", .size = .{ 3.93, 3.25, 3.53 }, .bottom = -3.09 },
};

test "stage_box: the box that stands in for a model is within a third of what the stage makes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for (made) |one| {
        try expect(scripts.stage(one.stage) != null);
        const box = stage_box.of(arena_state.allocator(), one.stage, one.params);
        for (one.size, 0..) |real, axis| {
            const guess = box.max[axis] - box.min[axis];
            if (guess < real * 0.67 or guess > real * 1.34) {
                std.debug.print("{s} {s}: axis {d} is {d:.2} m, the box is {d:.2}\n", .{ one.stage, one.params, axis, real, guess });
                return error.TestUnexpectedResult;
            }
        }
        try expect(@abs(box.min[1] - one.bottom) < 0.3);
    }
}

test "stage_box: what does not read is a metre on the ground" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_][2][]const u8{ .{ "uvs", "{}" }, .{ "rock", "[]" }, .{ "rock", "{" }, .{ "nothing", "{}" } }) |one| {
        const box = stage_box.of(arena_state.allocator(), one[0], one[1]);
        try std.testing.expectEqual([3]f32{ -0.5, 0, -0.5 }, box.min);
        try std.testing.expectEqual([3]f32{ 0.5, 1, 0.5 }, box.max);
    }
    // A number no model has is its default.
    const wild = stage_box.of(arena_state.allocator(), "tree", "{\"height\": -4, \"kind\": 3}");
    try std.testing.expectApproxEqAbs(@as(f32, 3), wild.max[1], 0.001);
}
