//! Skirts on a figure that turns fast (docs/CLOTH.md → "Layers"): on the mesh that a new `Cloth`
//! has, on a finer one, on one finer down than around, and with a wide hem, one skirt and
//! two over each other. None may tear or roll up at the hip. zigame 1.0 lost most of the two.
const std = @import("std");
const components = @import("../components/mod.zig");
const Dressed = @import("layer_tests.zig").Dressed;

const Shape = struct {
    cols: u16 = 24,
    rows: u16 = 24,
    /// The petticoat's and the skirt's.
    hems: [2]f32 = .{ 0.36, 0.40 },
    heights: [2]f32 = .{ 0.46, 0.55 },

    fn skirts(self: Shape) [2]components.Cloth {
        const inner: components.Cloth = .{ .preset = .skirt, .layer = 0, .top_radius = 0.165, .bottom_radius = self.hems[0], .height = self.heights[0], .cols = self.cols, .rows = self.rows };
        var outer = inner;
        outer.layer = 1;
        outer.top_radius = 0.178;
        outer.bottom_radius = self.hems[1];
        outer.height = self.heights[1];
        return .{ inner, outer };
    }
};

const Turn = struct { around: f32 = 1, seconds: f32 };
/// The last one in a single tick, as a figure does that only ever looks left or right.
const turns = [_]Turn{ .{ .seconds = 0.8 }, .{ .seconds = 0.5 }, .{ .seconds = 0.25 }, .{ .around = 0.5, .seconds = 0.1 }, .{ .around = 0.5, .seconds = 1.0 / 60.0 } };

/// Whether no edge is torn and every hem hangs down, less than 7 cm short of its length.
fn isWhole(dressed: *Dressed, worn: []const components.Cloth) bool {
    for (worn, dressed.garments()) |skirt, garment| {
        const length = std.math.hypot(skirt.height, skirt.bottom_radius - skirt.top_radius);
        if (dressed.lowest(garment) > 0.07 - length) return false;
    }
    return dressed.longestEdge() < 1.6;
}

fn expectWholeAfterEveryTurn(shape: Shape) !void {
    const skirts = shape.skirts();
    // The two of them, and the outer one alone.
    for ([_][]const components.Cloth{ &skirts, skirts[1..] }) |worn| for (turns) |turn| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = worn });
        defer dressed.deinit();
        _ = try dressed.stand(0.4, 0);
        _ = try dressed.turn(turn.around, turn.seconds);
        // A thread may stay caught for a moment, and is free again within three seconds.
        _ = try dressed.stand(1, std.math.tau * turn.around);
        for (0..4) |_| {
            if (isWhole(&dressed, worn)) break;
            _ = try dressed.stand(0.5, std.math.tau * turn.around);
        }
        errdefer std.debug.print("{d} skirts of {d} x {d}, {d} around in {d} s: an edge {d} times its length, the outer hem at {d} m\n", .{ worn.len, shape.cols, shape.rows, turn.around, turn.seconds, dressed.longestEdge(), dressed.lowest(dressed.garments()[worn.len - 1]) });
        try std.testing.expect(isWhole(&dressed, worn));
    };
}

test "cloth settles: skirts on the mesh of a new Cloth stay on through every turn" {
    try expectWholeAfterEveryTurn(.{});
}

test "cloth settles: skirts on a finer mesh stay on through every turn" {
    try expectWholeAfterEveryTurn(.{ .cols = 32, .rows = 32 });
}

test "cloth settles: skirts on a mesh finer down than around stay on through every turn" {
    try expectWholeAfterEveryTurn(.{ .rows = 32 });
}

test "cloth settles: skirts with a wide hem stay on through every turn" {
    try expectWholeAfterEveryTurn(.{ .hems = .{ 0.60, 0.65 } });
}

test "cloth settles: a skirt stays on a figure that turns half around while it runs" {
    const skirts = (Shape{}).skirts();
    for ([_]f32{ 4, 5, 6 }) |ticks| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = skirts[1..] });
        defer dressed.deinit();
        dressed.running = 4;
        _ = try dressed.stand(0.5, 0);
        _ = try dressed.turn(0.5, ticks / 60);
        _ = try dressed.stand(3, std.math.pi);
        errdefer std.debug.print("in {d} ticks: an edge {d} times its length\n", .{ ticks, dressed.longestEdge() });
        try std.testing.expect(dressed.longestEdge() < 1.6);
    }
}

test "cloth settles: a cape hangs behind a figure that turned on its heel and runs back" {
    const cape: components.Cloth = .{ .preset = .sheet, .width = 0.4, .height = 0.9 };
    for ([_]f32{ 3, 4 }) |ticks| for ([_]f32{ 68, 72 }) |start| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = &.{cape} });
        defer dressed.deinit();
        dressed.hang = .{ 0, 0.36, -0.2 };
        dressed.running = 4;
        dressed.runs_where_it_faces = true;
        _ = try dressed.stand(start / 60, 0);
        _ = try dressed.turn(0.5, ticks / 60);
        _ = try dressed.stand(3, std.math.pi);
        const low = dressed.lowest(dressed.garments()[0]);
        errdefer std.debug.print("in {d} ticks after {d}: down to {d} m, an edge {d} times its length\n", .{ ticks, start, low, dressed.longestEdge() });
        // Over the shoulder it ends at 0.1 m.
        try std.testing.expect(low < -0.3);
        try std.testing.expect(dressed.longestEdge() < 1.6);
    };
}
