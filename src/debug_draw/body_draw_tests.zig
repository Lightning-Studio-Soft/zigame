//! A character's body drawn (`body_draw.zig`): its sides told apart by colour,
//! each shape round its bone, each joint's range round where it is held.
const std = @import("std");
const math = @import("../math/vec.zig");
const climb = @import("../animation/climb_fixture.zig");
const body_fit = @import("../physics/body_fit.zig");
const body_plan = @import("../physics/body_plan.zig");
const pen_mod = @import("pen.zig");
const body_draw = @import("body_draw.zig");
const Batch = @import("../gpu/overlay_batch.zig").Batch;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Side = enum { left, right, middle };

fn sideOf(color: pen_mod.Color) Side {
    if (color[2] > color[0] * 1.5) return .left;
    if (color[0] > color[2] * 1.5) return .right;
    return .middle;
}

test "a body is blue on its left, orange on its right, and every stroke is on the model" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const body = try body_fit.fit(allocator, &model, math.identity(), .{});
    const rest = try body_plan.restOf(allocator, &model, math.identity());
    defer allocator.free(rest);
    var plan = try body_plan.put(allocator, &model, rest, &body, null);
    defer plan.deinit(allocator);
    for (plan.list(), 0..) |part, index| {
        const name = model.nodes[part.bone].name;
        const side = sideOf(body_draw.colorOf(&plan, index, math.vec3(1, 0, 0)));
        const wanted: Side = if (std.mem.startsWith(u8, name, "Left")) .left else if (std.mem.startsWith(u8, name, "Right")) .right else .middle;
        try std.testing.expectEqual(wanted, side);
        // A neighbour is another shade.
        if (part.above != body_plan.no_part) {
            const above = body_draw.colorOf(&plan, part.above, math.vec3(1, 0, 0));
            const own = body_draw.colorOf(&plan, index, math.vec3(1, 0, 0));
            try expect(!std.meta.eql(above, own));
        }
    }

    const places = plan.atRest();
    const view = pen_mod.View.init(math.lookAtRh(math.vec3(0, 1, 5), math.vec3(0, 1, 0), math.vec3(0, 1, 0)), math.perspectiveFovRh(0.7, 1, 0.1, 50), 512, 512);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    var pen = pen_mod.Pen.init(&batch, view);
    try body_draw.draw(&pen, &plan, &places, .{}, .{ .joints = false });
    try expect(batch.lines.items.len > 1000);
    for (batch.lines.items) |vertex| {
        try expect(@abs(vertex.position[0]) < 1.0 and vertex.position[1] > -0.06 and vertex.position[1] < 1.95 and @abs(vertex.position[2]) < 0.4);
    }
    const shapes = batch.lines.items.len;
    // Twice the size, a metre to the side: every stroke with it.
    batch.reset();
    try body_draw.draw(&pen, &plan, &places, .{ .at = math.vec3(9, 0, 0), .scale = 2 }, .{ .joints = false });
    try std.testing.expectEqual(shapes, batch.lines.items.len);
    for (batch.lines.items) |vertex| try expect(vertex.position[0] > 6.9 and vertex.position[1] < 3.9);
    // The joints' ranges come on top.
    batch.reset();
    try body_draw.draw(&pen, &plan, &places, .{}, .{});
    try expect(batch.lines.items.len > shapes + 100);
}
