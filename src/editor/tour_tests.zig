//! The tour's state machine, its placement arithmetic and its memory — with no
//! window. The drawn bubble against the real widgets is `tour_pane_tests.zig`.
const std = @import("std");
const tour = @import("tour.zig");
const settings = @import("settings.zig");

const Tour = tour.Tour;
const Rect = tour.Rect;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the tour walks five steps in order, the agent last, and Done finishes it" {
    var walk: Tour = .{};
    try expect(!walk.isOpen());
    walk.start();
    try expectEqual(@as(?tour.Step, .composer), walk.step);
    try expectEqual(@as(usize, 1), walk.position());
    walk.next();
    try expectEqual(@as(?tour.Step, .preview), walk.step);
    walk.next();
    try expectEqual(@as(?tour.Step, .checkpoints), walk.step);
    walk.next();
    try expectEqual(@as(?tour.Step, .play), walk.step);
    walk.next();
    try expectEqual(@as(?tour.Step, .agent), walk.step);
    try expectEqual(@as(usize, 5), walk.position());
    try expectEqual(@as(?tour.End, null), walk.takeEnded());
    walk.next();
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, .finished), walk.takeEnded());
    // Taken once.
    try expectEqual(@as(?tour.End, null), walk.takeEnded());
    // A closed tour ignores everything.
    walk.next();
    walk.back();
    walk.dismiss();
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, null), walk.takeEnded());
}

test "Back stops at the first step, and closing ends it from anywhere" {
    var walk: Tour = .{};
    walk.start();
    walk.back();
    try expectEqual(@as(?tour.Step, .composer), walk.step);
    walk.next();
    walk.next();
    walk.back();
    try expectEqual(@as(?tour.Step, .preview), walk.step);
    walk.dismiss();
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, .dismissed), walk.takeEnded());
    // Starting again begins at the start.
    walk.next();
    walk.start();
    try expectEqual(@as(?tour.Step, .composer), walk.step);
}

test "the keyboard: Esc closes, Enter and the right arrow go on, the left arrow goes back" {
    var walk: Tour = .{};
    // Nothing is taken while the tour is closed: the key belongs to someone else.
    try expect(!walk.press(.escape));
    try expect(!walk.press(.enter));
    walk.start();
    try expect(walk.press(.right));
    try expectEqual(@as(?tour.Step, .preview), walk.step);
    try expect(walk.press(.enter));
    try expectEqual(@as(?tour.Step, .checkpoints), walk.step);
    try expect(walk.press(.left));
    try expectEqual(@as(?tour.Step, .preview), walk.step);
    try expect(walk.press(.escape));
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, .dismissed), walk.takeEnded());

    // Enter on the last step is Done.
    walk.start();
    for (0..tour.Step.count) |_| try expect(walk.press(.enter));
    try expectEqual(@as(?tour.End, .finished), walk.takeEnded());
}

test "every step has words and a tag of its own" {
    for (std.enums.values(tour.Step), 0..) |step, index| {
        try expect(step.title().len > 0);
        try expect(step.body().len > 0);
        try expect(step.sides().len > 0);
        for (std.enums.values(tour.Step)[0..index]) |other| {
            try expect(!std.mem.eql(u8, step.tagName(), other.tagName()));
            try expect(!std.mem.eql(u8, step.title(), other.title()));
        }
    }
    try expectEqual(tour.Step.count, std.enums.values(tour.Step).len);
}

// ─── Placement ──────────────────────────────────────────────────────────────

/// The room of a 1400 x 860 editor minus its frame, and a few targets in the
/// places the real ones are: the composer at the bottom of the chat column,
/// the strip near its top, the picture filling the right pane, Play in the
/// tool bar above it.
const room: Rect = .{ .x = 2, .y = 2, .w = 1396, .h = 856 };
const composer: Rect = .{ .x = 14, .y = 770, .w = 390, .h = 74 };
const strip: Rect = .{ .x = 2, .y = 60, .w = 416, .h = 58 };
const picture: Rect = .{ .x = 430, .y = 50, .w = 960, .h = 770 };
const play: Rect = .{ .x = 520, .y = 8, .w = 28, .h = 28 };

fn expectBeside(placed: tour.Placement, target: Rect) !void {
    // Wholly in the room, never over the thing it points at.
    try expect(room.contains(placed.bubble, 0.01));
    try expect(!placed.bubble.overlaps(target));
}

test "above the composer: the arrow's tip is on the composer's top edge" {
    const placed = tour.place(composer, room, 320, 150, tour.Step.composer.sides());
    try expectEqual(tour.Side.above, placed.side);
    try expectBeside(placed, composer);
    try expectEqual(composer.y - tour.arrow_size, placed.bubble.bottom());
    try expectEqual(composer.y, placed.tip_y);
    // The tip points at the composer's middle, which is on the bubble's edge.
    try expect(placed.tip_x >= placed.bubble.x and placed.tip_x <= placed.bubble.right());
    try expect(placed.tip_x >= composer.x and placed.tip_x <= composer.right());
}

test "below the strip and below Play; on the picture at its bottom edge" {
    const under_strip = tour.place(strip, room, 320, 150, tour.Step.checkpoints.sides());
    try expectEqual(tour.Side.below, under_strip.side);
    try expectBeside(under_strip, strip);
    try expectEqual(strip.bottom(), under_strip.tip_y);

    const under_play = tour.place(play, room, 320, 150, tour.Step.play.sides());
    try expectEqual(tour.Side.below, under_play.side);
    try expectBeside(under_play, play);
    try expectEqual(play.bottom() + tour.arrow_size, under_play.bubble.y);
    // Play is a 28 px chip: the arrow still lands on it.
    try expect(under_play.tip_x >= play.x and under_play.tip_x <= play.right());

    const on_picture = tour.place(picture, room, 320, 150, tour.Step.preview.sides());
    try expectEqual(tour.Side.inside, on_picture.side);
    try expect(picture.contains(on_picture.bubble, 0.01));
    try expectEqual(picture.bottom() - tour.edge_margin, on_picture.bubble.bottom());
    try expectEqual(picture.centerX(), on_picture.bubble.centerX());
}

test "a bubble slides to stay in the room, and takes the next side when one does not fit" {
    // A composer hard against the room's left edge: the bubble starts at the
    // margin, and the arrow still meets the composer.
    const narrow: Rect = .{ .x = 4, .y = 700, .w = 120, .h = 60 };
    const slid = tour.place(narrow, room, 320, 150, &.{.above});
    try expectEqual(tour.Side.above, slid.side);
    try expectEqual(room.x + tour.edge_margin, slid.bubble.x);
    try expect(slid.tip_x <= narrow.right());

    // No room above a target at the top: below it is.
    const top: Rect = .{ .x = 600, .y = 10, .w = 100, .h = 30 };
    const flipped = tour.place(top, room, 320, 150, &.{ .above, .below });
    try expectEqual(tour.Side.below, flipped.side);
    try expectBeside(flipped, top);

    // A picture too small to hold the bubble is not "inside".
    const small: Rect = .{ .x = 900, .y = 400, .w = 200, .h = 100 };
    const beside = tour.place(small, room, 320, 150, &.{ .inside, .left });
    try expectEqual(tour.Side.left, beside.side);
    try expectBeside(beside, small);
}

test "no target on screen, or nowhere it fits: the middle of the room, with no arrow" {
    const lost = tour.place(null, room, 320, 150, tour.Step.checkpoints.sides());
    try expectEqual(tour.Side.centred, lost.side);
    try expect(!lost.side.hasArrow());
    try expect(room.contains(lost.bubble, 0.01));
    try expectEqual(room.centerX(), lost.bubble.centerX());

    const cramped: Rect = .{ .x = 0, .y = 0, .w = 330, .h = 170 };
    const everywhere: Rect = .{ .x = 0, .y = 0, .w = 330, .h = 170 };
    const nowhere = tour.place(everywhere, cramped, 320, 150, &.{ .above, .below, .left, .right, .inside });
    try expectEqual(tour.Side.centred, nowhere.side);
}

// ─── Memory ─────────────────────────────────────────────────────────────────

test "the tour starts for a person who never finished it, unless ZIGAME_TOUR says otherwise" {
    try expect(tour.shouldStart(false, null));
    try expect(!tour.shouldStart(true, null));
    try expect(!tour.shouldStart(false, "0"));
    try expect(tour.shouldStart(true, "1"));
    // Anything else is not an instruction.
    try expect(tour.shouldStart(false, "yes"));
    try expect(!tour.shouldStart(true, ""));
}

test "finishing or closing the tour is written to editor.json, and the next launch does not start it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], settings.file_name });
    defer std.testing.allocator.free(file);

    // A file from before the tour existed: no `tour_done` at all.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = settings.file_name, .data = "{\"split_ratio\": 0.4}" });

    for ([_]tour.End{ .dismissed, .finished }) |how| {
        {
            var store = settings.Store.loadPath(std.testing.allocator, file);
            defer store.deinit();
            // First launch: it starts.
            var walk: Tour = .{};
            if (tour.shouldStart(store.current.tour_done, null)) walk.start();
            try expect(walk.isOpen());
            // Nothing is remembered while it is still up.
            try expect(!tour.remember(&walk, &store.current.tour_done));
            switch (how) {
                .dismissed => try expect(walk.press(.escape)),
                .finished => for (0..tour.Step.count) |_| walk.next(),
            }
            try expect(tour.remember(&walk, &store.current.tour_done));
            try expect(store.current.tour_done);
            // `deinit` saves, as the shell's does.
        }
        {
            var store = settings.Store.loadPath(std.testing.allocator, file);
            defer store.deinit();
            try expect(store.current.tour_done);
            try expect(!tour.shouldStart(store.current.tour_done, null));
            // The split the person dragged survived the write.
            try expectEqual(@as(f32, 0.4), store.current.split_ratio);
            // `/tour` still opens it; ending it again changes nothing on disk.
            var walk: Tour = .{};
            walk.start();
            walk.dismiss();
            try expect(!tour.remember(&walk, &store.current.tour_done));
        }
        // Back to "never seen it" for the second pass.
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = settings.file_name, .data = "{\"split_ratio\": 0.4, \"tour_done\": false}" });
    }
}

test "the agent step hangs under the title bar's agent caption, in the panes' room under the bar" {
    // The room starts under the bar; the caption sits in the bar, at the right.
    const panes: Rect = .{ .x = 2, .y = 38, .w = 1396, .h = 820 };
    const caption: Rect = .{ .x = 1120, .y = 6, .w = 180, .h = 26 };
    const placed = tour.place(caption, panes, 320, 150, tour.Step.agent.sides());
    try expectEqual(tour.Side.below, placed.side);
    try expect(panes.contains(placed.bubble, 0.01));
    try expect(!placed.bubble.overlaps(caption));
    try expectEqual(caption.bottom() + tour.arrow_size, placed.bubble.y);
    // The arrow points at the caption, though the bubble is kept in the room.
    try expect(placed.tip_x >= caption.x and placed.tip_x <= caption.right());
}
