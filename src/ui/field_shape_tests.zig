//! Where the text of a field stands: `src/ui/field_shape.zig`.
const std = @import("std");
const edit_mod = @import("edit.zig");
const field_shape = @import("field_shape.zig");
const font_metrics = @import("font_metrics.zig");

const Caret = edit_mod.Caret;
const Shape = field_shape.Shape;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// Every character 6 pixels wide at a size of 10; one the face has not, 5.
const mono = font_metrics.builtin(true, false);

const Case = struct {
    arena: std.heap.ArenaAllocator,
    shape: Shape,

    fn init(self: *Case, text: []const u8, look: field_shape.Look) !void {
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.shape = try Shape.of(self.arena.allocator(), text, look);
    }

    fn deinit(self: *Case) void {
        self.arena.deinit();
    }

    fn expectAt(self: *Case, caret: Caret, line: usize, x: f32) !void {
        errdefer std.debug.print("caret at {d}, {t}\n", .{ caret.index, caret.lean });
        const found = try self.shape.place(self.arena.allocator(), caret);
        try expectEqual(line, found.line);
        try expectApproxEqAbs(x, found.x, 0.01);
    }

    /// Walk from `from`, one press at a time, over these places in the text.
    fn expectWalk(self: *Case, from: Caret, way: field_shape.Way, places: []const usize) !void {
        var caret = from;
        for (places, 0..) |wanted, step| {
            caret = try self.shape.beside(self.arena.allocator(), caret, way);
            errdefer std.debug.print("step {d}\n", .{step});
            try expectEqual(wanted, caret.index);
        }
    }
};

fn lineOf(width: f32) field_shape.Look {
    return .{ .metrics = mono, .size = 10, .width = width };
}

fn pageOf(width: f32) field_shape.Look {
    return .{ .metrics = mono, .size = 10, .width = width, .wraps = true };
}

test "the caret stands between two letters, and a point is the place nearest to it" {
    var case: Case = undefined;
    try case.init("sword", lineOf(100));
    defer case.deinit();
    try case.expectAt(.{ .index = 0 }, 0, 0);
    try case.expectAt(.{ .index = 5 }, 0, 30);
    const arena = case.arena.allocator();
    try expectEqual(@as(usize, 0), (try case.shape.nearest(arena, -40, 4)).index);
    try expectEqual(@as(usize, 1), (try case.shape.nearest(arena, 5, 4)).index);
    try expectEqual(@as(usize, 5), (try case.shape.nearest(arena, 400, 400)).index);
    try case.expectWalk(.{}, .right, &.{ 1, 2, 3, 4, 5, 5 });
    try case.expectWalk(.{ .index = 2 }, .left, &.{ 1, 0, 0 });
    try expectEqual(@as(f32, 100), case.shape.width);
}

test "a line too long for its field is as wide as it is, with room for the caret behind it" {
    var case: Case = undefined;
    try case.init("a long line", lineOf(30));
    defer case.deinit();
    try expectEqual(@as(usize, 1), case.shape.lines.len);
    try expectApproxEqAbs(@as(f32, 67), case.shape.width, 0.01);
    try case.expectAt(.{ .index = 11 }, 0, 66);
}

test "a wrapped line keeps its spaces, and its end is not the start of the next" {
    var case: Case = undefined;
    // the old | mill | | end
    try case.init("the old  mill\n\nend", pageOf(50));
    defer case.deinit();
    try expectEqual(@as(usize, 4), case.shape.lines.len);
    try case.expectAt(.{ .index = 8 }, 0, 48);
    // The space past the edge: the caret waits at the edge for the next letter.
    try case.expectAt(.{ .index = 9, .lean = .before }, 0, 49);
    try case.expectAt(.{ .index = 9 }, 1, 0);
    try case.expectAt(.{ .index = 13 }, 1, 24);
    try case.expectAt(.{ .index = 14 }, 2, 0);
    try case.expectAt(.{ .index = 15 }, 3, 0);
    try case.expectWalk(.{ .index = 12 }, .right, &.{ 13, 14, 15, 16 });
    try case.expectWalk(.{ .index = 16 }, .left, &.{ 15, 14, 13 });
    try expectEqual([2]usize{ 9, 13 }, case.shape.ends(.{ .index = 11 }));
    const arena = case.arena.allocator();
    // Down two lines, over the empty one, to where it was along the line.
    const under = try case.shape.beyond(arena, .{ .index = 12 }, 2, 18);
    try expectEqual(@as(usize, 18), under.index);
    try expectEqual(@as(usize, 0), (try case.shape.beyond(arena, .{ .index = 3 }, -1, 18)).index);
    try expectEqual(@as(usize, 18), (try case.shape.beyond(arena, .{ .index = 15 }, 1, 0)).index);
}

test "an empty field, and one that ends with a new line, have a line for the caret" {
    var case: Case = undefined;
    try case.init("", lineOf(60));
    try case.expectAt(.{}, 0, 0);
    case.deinit();
    try case.init("one\n", pageOf(60));
    defer case.deinit();
    try expectEqual(@as(usize, 2), case.shape.lines.len);
    try case.expectAt(.{ .index = 4 }, 1, 0);
}

test "left is left on the glass where a line goes both ways" {
    var case: Case = undefined;
    // On the glass: ab, the three Hebrew letters from the right, cd.
    try case.init("ab\u{5D0}\u{5D1}\u{5D2}cd", lineOf(100));
    defer case.deinit();
    try case.expectWalk(.{}, .right, &.{ 1, 2, 6, 4, 2, 9, 10 });
    try case.expectWalk(.{ .index = 10, .lean = .before }, .left, &.{ 9, 8, 4, 6, 8, 1, 0 });
    // Typed there, the letter comes where the caret is: beside the b, or the gimel.
    try case.expectAt(.{ .index = 2, .lean = .before }, 0, 12);
    try case.expectAt(.{ .index = 2 }, 0, 27);
    var out: std.ArrayList(field_shape.Stretch) = .empty;
    // One stretch of the text can be two on the glass.
    try case.shape.stretches(case.arena.allocator(), 0, 1, 4, &out);
    try expectEqual(@as(usize, 2), out.items.len);
    try expectApproxEqAbs(@as(f32, 6), out.items[0].x, 0.01);
    try expectApproxEqAbs(@as(f32, 22), out.items[1].x, 0.01);
}

test "a paragraph written to the left begins at the right of its field" {
    var case: Case = undefined;
    try case.init("\u{5D0}\u{5D1} ", lineOf(61));
    defer case.deinit();
    try case.expectAt(.{}, 0, 60);
    try case.expectAt(.{ .index = 4 }, 0, 50);
    try case.expectAt(.{ .index = 5 }, 0, 44);
    try case.expectWalk(.{}, .left, &.{ 2, 4, 5, 5 });
    try case.expectWalk(.{}, .right, &.{0});
}

test "what is chosen is a box a line, and a new line in it shows" {
    var case: Case = undefined;
    try case.init("the old\nmill", pageOf(100));
    defer case.deinit();
    const arena = case.arena.allocator();
    var out: std.ArrayList(field_shape.Stretch) = .empty;
    for (0..case.shape.lines.len) |number| try case.shape.stretches(arena, number, 4, 10, &out);
    try expectEqual(@as(usize, 3), out.items.len);
    try expectApproxEqAbs(@as(f32, 24), out.items[0].x, 0.01);
    try expectApproxEqAbs(@as(f32, 18), out.items[0].w, 0.01);
    try expectApproxEqAbs(@as(f32, 42), out.items[1].x, 0.01);
    try expectEqual(@as(usize, 1), out.items[2].line);
    try expectApproxEqAbs(@as(f32, 12), out.items[2].w, 0.01);
    try expectEqual(@as(f32, 26), @round(case.shape.height()));
}

test "a password is dots, one for each letter" {
    var case: Case = undefined;
    var dots = lineOf(100);
    dots.mask = "\u{2022}";
    try case.init("e\u{301}bc", dots);
    defer case.deinit();
    const drawn = try case.shape.drawn(case.arena.allocator(), 0);
    try std.testing.expectEqualStrings("\u{2022}\u{2022}\u{2022}", drawn.line.drawn);
    try case.expectAt(.{ .index = 3 }, 0, 6);
}

test "what is half typed is seen in its place, in the text and part of nothing" {
    var edit = edit_mod.Edit.init(std.testing.allocator);
    defer edit.deinit();
    try edit.setText("ab", .{});
    edit.moveTo(.{ .index = 1 }, false);
    try edit.compose("\u{306B}\u{307B}", 0, 1);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const shown = try field_shape.Shown.of(arena.allocator(), &edit);
    try std.testing.expectEqualStrings("a\u{306B}\u{307B}b", shown.text);
    try expectEqual([2]usize{ 1, 7 }, shown.composed);
    try expectEqual([2]usize{ 1, 4 }, shown.chosen);
    try expectEqual(@as(usize, 4), shown.caret.index);
}
