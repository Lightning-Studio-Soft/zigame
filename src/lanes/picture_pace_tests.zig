//! `picture_pace.zig`: how many pictures a lane's worker draws, counted over
//! ten simulated seconds.
const std = @import("std");
const picture_pace = @import("picture_pace.zig");

const testing = std.testing;
const Pace = picture_pace.Pace;

/// A worker's loop on a clock of its own: each pass either draws (taking
/// `render_ms`) or waits. Counts the pictures begun.
const Clock = struct {
    pace: Pace,
    now_ms: i64 = 0,
    render_ms: i64 = 4,
    drawn: u32 = 0,
    /// What the next picture shows.
    pixels: u64 = 1,
    playing: bool = false,

    fn runUntil(self: *Clock, end_ms: i64) void {
        while (self.now_ms < end_ms) {
            const wait = self.pace.wait(self.now_ms);
            if (wait > 0) {
                self.now_ms = @min(self.now_ms + wait, end_ms);
                continue;
            }
            const began = self.now_ms;
            self.now_ms += self.render_ms;
            self.drawn += 1;
            if (self.playing) self.pixels += 1;
            self.pace.drew(began, std.mem.asBytes(&self.pixels), self.playing);
        }
    }
};

test "a stopped lane nobody touches is drawn a few times a second, not thirty" {
    var clock: Clock = .{ .pace = .{ .interval_ms = 33 } };
    clock.runUntil(10_000);
    // Four to see that it is still, then one every 400 ms. Every pass drew
    // before: 304.
    try testing.expectEqual(@as(u32, 28), clock.drawn);
}

test "a playing lane is drawn at its view's rate, the time a picture takes included" {
    var clock: Clock = .{ .pace = .{ .interval_ms = 33 }, .playing = true, .render_ms = 12 };
    clock.runUntil(9_900);
    // 33 ms apart, not 33 ms of rest after 12 ms of work (220).
    try testing.expectEqual(@as(u32, 300), clock.drawn);
    // A still frame of a playing game (a menu) keeps the rate.
    var menu: Clock = .{ .pace = .{ .interval_ms = 100 }, .playing = false };
    for (0..5) |index| menu.pace.drew(@intCast(index * 100), "menu", true);
    try testing.expectEqual(@as(u32, 100), menu.pace.wait(400));
}

test "only a stopped lane's pictures are read to tell whether they changed" {
    var playing: Clock = .{ .pace = .{ .interval_ms = 33 }, .playing = true };
    playing.runUntil(10_000);
    try testing.expectEqual(@as(u64, 0), playing.pace.hashed_bytes);
    var stopped: Clock = .{ .pace = .{ .interval_ms = 33 } };
    stopped.runUntil(10_000);
    try testing.expectEqual(@as(u64, 28 * @sizeOf(u64)), stopped.pace.hashed_bytes);
    // Stopped after playing: still again only once its own pictures say so.
    playing.playing = false;
    const before = playing.drawn;
    playing.runUntil(playing.now_ms + 390);
    try testing.expectEqual(1 + picture_pace.still_after, playing.drawn - before);
}

test "a change is drawn on the next pass, and until the picture is still again" {
    var clock: Clock = .{ .pace = .{ .interval_ms = 33 } };
    clock.runUntil(5_000);
    try testing.expect(clock.pace.wait(clock.now_ms) > 0);
    const before = clock.drawn;
    // Something ran, long after the last picture: due at once.
    clock.now_ms = clock.pace.drawn_at_ms.? + 60;
    clock.pace.moved();
    try testing.expectEqual(@as(u32, 0), clock.pace.wait(clock.now_ms));
    // It shows something new for two pictures, then stays.
    const changed_at = clock.now_ms;
    clock.pixels = 2;
    clock.runUntil(changed_at + 30);
    clock.pixels = 3;
    clock.runUntil(changed_at + 400);
    try testing.expectEqual(2 + picture_pace.still_after, clock.drawn - before);
}

test "a picture that never comes out the same twice is never called still" {
    var clock: Clock = .{ .pace = .{ .interval_ms = 100 } };
    while (clock.now_ms < 10_000) {
        clock.pixels += 1;
        clock.runUntil(clock.now_ms + 100);
    }
    try testing.expect(clock.drawn >= 95);
}
