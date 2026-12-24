//! **What a report tells somebody to change is there under that name**: every
//! name in backticks of a next step is a component, a component's field, an
//! import setting or a setting of project.json. For the tests that read those
//! sentences.
const std = @import("std");
const components = @import("../components/mod.zig");
const views_advice = @import("../debug_draw/views_advice_tests.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const testing = std.testing;

/// How to ask again or look, which is nothing to set.
const questions = [_][]const u8{ "zigame perf <dir> --frames 120", "zigame perf --memory", "get_perf", "frames", "zigame screenshot <dir> --view textures" };

pub fn expectKnown(advice: []const u8) !void {
    var registry: ComponentRegistry = .init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var parts = std.mem.splitScalar(u8, advice, '`');
    _ = parts.next();
    while (parts.next()) |name| {
        errdefer std.debug.print("`{s}` in: {s}\n", .{ name, advice });
        _ = parts.next() orelse return error.OpenBacktick;
        if (!views_advice.known(&registry, name) and !isQuestion(name)) return error.NoSuchName;
    }
}

fn isQuestion(name: []const u8) bool {
    for (questions) |question| if (std.mem.eql(u8, name, question)) return true;
    return false;
}

test "frame report: a name in a next step is looked up, wherever it belongs" {
    try expectKnown("Lower `depth` on the Material, `size` on the Decal and `rendering.textures.budget_mb` in project.json.");
    try testing.expectError(error.NoSuchName, expectKnown("Lower `depth_steps` on the Material."));
    try testing.expectError(error.NoSuchName, expectKnown("Lower `rendering.budget_mb` in project.json."));
    try testing.expectError(error.OpenBacktick, expectKnown("Lower `depth on the Material."));
}
