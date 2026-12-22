//! Tests for the drawing of buttons (`button_picture.zig`).
const std = @import("std");
const button_names = @import("../runtime/button_names.zig");
const button_picture = @import("button_picture.zig");

const Drawing = button_picture.Drawing;
const Mark = button_names.Mark;
const Shape = button_names.Shape;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The box around everything a drawing paints, line ends and all.
fn boundsOf(drawing: *const Drawing) [4]f32 {
    var box: [4]f32 = .{ 100, 100, -100, -100 };
    for (drawing.slice()) |op| {
        switch (op) {
            .box => |part| for ([_]button_picture.Point{ part.from, part.to }) |point| grow(&box, point, 0),
            .shape => |part| for (part.points.slice()) |point| grow(&box, point, 0),
            .line => |part| for (part.points.slice()) |point| grow(&box, point, part.thickness / 2),
            .letters => |part| grow(&box, part.at, 0),
        }
    }
    return box;
}

fn grow(box: *[4]f32, point: button_picture.Point, by: f32) void {
    box.* = .{ @min(box[0], point[0] - by), @min(box[1], point[1] - by), @max(box[2], point[0] + by), @max(box[3], point[1] + by) };
}

test "every button with every sign it can have is drawn inside its own box" {
    for (std.enums.values(Shape)) |shape| {
        for (std.enums.values(Mark)) |mark| {
            const drawing = button_picture.of(shape, mark);
            errdefer std.debug.print("{t} with {t}\n", .{ shape, mark });
            try expect(drawing.count > 0 and drawing.count < button_picture.max_ops);
            const box = boundsOf(&drawing);
            try expect(box[0] >= -0.001 and box[1] >= -0.001);
            try expect(box[2] <= drawing.width + 0.001 and box[3] <= button_picture.height + 0.001);
            // It says something: a sign or a place for letters over its body.
            if (mark == .none) try expect(drawing.hasLetters() or shape == .dpad or shape == .mouse or shape == .arrow);
        }
    }
}

test "every sign of a button any make has is painted on it" {
    var told: usize = 0;
    const names = [_][]const u8{ "south", "east", "west", "north", "back", "start", "guide", "leftstick", "rightstick", "leftshoulder", "rightshoulder", "lefttrigger", "righttrigger", "dpup", "dpdown", "dpleft", "dpright", "leftx", "lefty", "Mouse1", "Mouse2", "Mouse3", "MouseWheel", "Space", "Up" };
    for (names) |name| {
        for (std.enums.values(button_names.Family)) |family| {
            const look = button_names.lookOf(name, false, family, .{});
            const drawing = button_picture.of(look.shape, look.mark);
            const plain = button_picture.of(look.shape, .none);
            errdefer std.debug.print("{s} on {t}\n", .{ name, family });
            // A sign adds to the body or takes the letters' place.
            if (look.mark != .none) {
                try expect(!sameOps(&drawing, &plain));
                told += 1;
            } else try expect(drawing.hasLetters());
        }
    }
    try expect(told > 60);
    // The wheel turned one way, the other and either are three pictures.
    const wheels = [_]Drawing{ button_picture.of(.mouse, .wheel_up), button_picture.of(.mouse, .wheel_down), button_picture.of(.mouse, .wheel), button_picture.of(.mouse, .none) };
    for (&wheels, 0..) |*one, at| for (wheels[at + 1 ..]) |*other| try expect(!sameOps(one, other));
}

test "a picture is as wide as what is printed on it, and no narrower than a key" {
    const key = button_picture.of(.key, .none);
    // One letter: the smallest key. "Space", about two and a half letters
    // wide: wider by what it needs.
    try expectEqual(@as(f32, 0), key.extra(0.6));
    const space = key.extra(2.6);
    try expect(space > 1 and space < 1.5);
    try expectEqual(key.width + space + 2 * button_picture.margin, key.advance(2.6));
    // The left edge stays, the right one moves, the middle halfway.
    try expectEqual(@as(f32, 0), key.stretched(0, space));
    try expectEqual(key.width + space, key.stretched(key.width, space));
    try expectEqual(key.width / 2 + space / 2, key.stretched(key.width / 2, space));
    // A sign has no letters to make room for, whatever its button is called.
    try expectEqual(@as(f32, 0), button_picture.of(.small, .lines).extra(4));
    try expectEqual(@as(f32, 0), key.extra(std.math.nan(f32)));
}

fn sameOps(one: *const Drawing, other: *const Drawing) bool {
    if (one.count != other.count) return false;
    for (one.slice(), other.slice()) |left, right| if (!std.meta.eql(left, right)) return false;
    return true;
}
