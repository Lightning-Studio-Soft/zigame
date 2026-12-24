//! How far a scroll area or a list is scrolled: `src/ui/scroll.zig`.
const std = @import("std");
const testing = std.testing;
const scroll_mod = @import("scroll.zig");
const Scroll = scroll_mod.Scroll;

fn page(content: f64, room: f64) Scroll {
    var out: Scroll = .{};
    out.measure(content, room);
    return out;
}

test "the wheel glides to a place and stops there exactly" {
    var scroll = page(1000, 400);
    try testing.expect(scroll.by(90));
    try testing.expectEqual(@as(f64, 0), scroll.offset);
    var frames: usize = 0;
    var last: f64 = 0;
    while (scroll.step()) : (frames += 1) {
        try testing.expect(scroll.offset > last);
        last = scroll.offset;
        try testing.expect(frames < 30);
    }
    try testing.expectEqual(@as(f64, 90), scroll.offset);
    try testing.expect(frames >= 5);
}

test "a page never goes past either end, and says when it has nowhere to go" {
    var scroll = page(1000, 400);
    try testing.expect(!scroll.by(-50));
    try testing.expect(scroll.by(5000));
    try testing.expectEqual(@as(f64, 600), scroll.target);
    try testing.expect(scroll.isAtEnd());
    try testing.expect(!scroll.by(1));
    // Fewer rows than before: the end moved, and the page with it.
    scroll.jump(600);
    scroll.measure(700, 400);
    try testing.expectEqual(@as(f64, 300), scroll.offset);
    // Everything fits: there is nothing to scroll.
    scroll.measure(300, 400);
    try testing.expect(!scroll.canScroll());
    try testing.expectEqual(@as(f64, 0), scroll.offset);
}

test "what gets the focus is brought into sight, and no further than it has to" {
    var scroll = page(1000, 400);
    scroll.reveal(100, 150, 20);
    try testing.expectEqual(@as(f64, 0), scroll.target);
    scroll.reveal(500, 550, 20);
    try testing.expectEqual(@as(f64, 170), scroll.target);
    scroll.reveal(100, 150, 20);
    try testing.expectEqual(@as(f64, 80), scroll.target);
    scroll.reveal(0, 50, 20);
    try testing.expectEqual(@as(f64, 0), scroll.target);
    // Taller than the room: its start is what is shown, and asking again moves nothing.
    scroll.reveal(300, 900, 20);
    try testing.expectEqual(@as(f64, 300), scroll.target);
    scroll.reveal(300, 900, 20);
    try testing.expectEqual(@as(f64, 300), scroll.target);
}

test "the thumb says where the page is, and holding it says where the page goes" {
    var scroll = page(4000, 400);
    try testing.expectEqual(@as(f64, 40), scroll.thumb(400).length);
    scroll.jump(1800);
    try testing.expectEqual(@as(f64, 180), scroll.thumb(400).start);
    try testing.expectEqual(@as(f64, 1800), scroll.offsetAt(180, 400));
    try testing.expectEqual(@as(f64, 3600), scroll.offsetAt(9999, 400));
    try testing.expectEqual(@as(f64, 0), scroll.offsetAt(-5, 400));
    // Five thousand rows still leave something to hold.
    scroll.measure(200_000, 400);
    try testing.expectEqual(scroll_mod.min_thumb, scroll.thumb(400).length);
    scroll.jump(scroll.limit());
    try testing.expectApproxEqAbs(@as(f64, 400), scroll.thumb(400).start + scroll_mod.min_thumb, 0.01);
}

test "numbers a stranger's file can make are no page at all" {
    var scroll = page(std.math.inf(f64), std.math.nan(f64));
    try testing.expectEqual(@as(f64, 0), scroll.limit());
    scroll.jump(std.math.nan(f64));
    try testing.expectEqual(@as(f64, 0), scroll.offset);
    try testing.expect(!scroll.step());
}
