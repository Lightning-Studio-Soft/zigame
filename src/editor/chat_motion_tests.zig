//! The chat's motion as numbers (`chat_motion.zig`): the follow glides and
//! never turns back, rows fade in, words are revealed within half a second of
//! the last one, an answered card shrinks, and reduced motion is at the end
//! of every one at once.
const std = @import("std");
const chat_motion = @import("chat_motion.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const frame = 1.0 / 60.0;

test "the follow glides to a new end, moving on its first frame and never past the end" {
    var glide: chat_motion.Glide = .{};
    var offset: f32 = 100;
    var now: f64 = 1;
    var frames: usize = 0;
    while (offset < 400) : (frames += 1) {
        const next = glide.step(offset, 400, now + frame, now, false);
        try expect(next > offset);
        try expect(next <= 400);
        offset = next;
        now += frame;
        try expect(frames < 20);
    }
    // 200 ms at 60 frames a second, give or take the rounding of the clock.
    try expect(frames >= 10 and frames <= 13);
    try expect(!glide.running);
}

test "a stream that moves the end every frame is followed smoothly and reached once it stops" {
    var glide: chat_motion.Glide = .{};
    var offset: f32 = 0;
    var target: f32 = 0;
    var now: f64 = 1;
    for (0..90) |index| {
        if (index < 60) target += 7;
        const next = glide.step(offset, target, now + frame, now, false);
        try expect(next >= offset);
        try expect(next <= target);
        // It keeps up: never more than a fifth of a second of the stream behind.
        if (index > 5 and index < 60) try expect(target - next < 7 * 12);
        offset = next;
        now += frame;
    }
    try expectEqual(target, offset);
}

test "an end that came back up is met at once, and reduced motion never glides" {
    var glide: chat_motion.Glide = .{};
    try expectEqual(@as(f32, 120), glide.step(300, 120, 2, 1.99, false));
    try expect(!glide.running);
    try expectEqual(@as(f32, 800), glide.step(300, 800, 2, 1.99, true));
}

test "a row that arrives fades in over the design system's normal duration; the rows the chat opened with never fade" {
    var fades: chat_motion.Fades = .{};
    fades.sync(5, 1);
    try expectEqual(@as(f32, 1), fades.alpha(4, 1));
    fades.sync(7, 2);
    try expectEqual(@as(f32, 0), fades.alpha(5, 2));
    const halfway = fades.alpha(6, 2 + chat_motion.Fades.duration / 2);
    try expect(halfway > 0.5 and halfway < 1);
    try expect(fades.running());
    const after = 2 + chat_motion.Fades.duration + 0.001;
    fades.sync(7, after);
    try expectEqual(@as(f32, 1), fades.alpha(5, after));
    try expect(!fades.running());
    // Cleared: nothing left to fade, and the next row fades again.
    fades.sync(0, 3);
    fades.sync(1, 3);
    try expectEqual(@as(f32, 0), fades.alpha(0, 3));
}

test "a burst past the fades' capacity keeps the newest fading" {
    var fades: chat_motion.Fades = .{};
    fades.sync(0, 1);
    fades.sync(200, 1);
    try expectEqual(@as(f32, 1), fades.alpha(0, 1));
    try expectEqual(@as(f32, 0), fades.alpha(199, 1));
}

test "a reply that arrives whole is revealed in under half a second, a word at a time" {
    var text: [1800]u8 = undefined;
    for (&text, 0..) |*byte, index| byte.* = if (index % 6 == 5) ' ' else 'a';
    var reveal: chat_motion.Reveal = .{};
    reveal.start(3);
    var shown: usize = 0;
    var frames: usize = 0;
    while (reveal.revealing(3)) : (frames += 1) {
        reveal.advance(text.len, false, frame, false);
        const cut = reveal.cut(3, &text);
        try expect(cut.len >= shown);
        if (cut.len < text.len) try expect(cut.len == 0 or cut[cut.len - 1] == ' ');
        shown = cut.len;
        try expect(frames < 40);
    }
    try expect(@as(f64, @floatFromInt(frames)) * frame <= 0.5);
    try expectEqual(text.len, reveal.cut(3, &text).len);
    // A short reply goes no slower than the least rate.
    reveal.start(4);
    frames = 0;
    while (reveal.revealing(4)) : (frames += 1) reveal.advance(40, false, frame, false);
    try expect(frames <= 7);
}

test "a streamed reply is revealed as smoothly and ends within half a second of its last word" {
    var reveal: chat_motion.Reveal = .{};
    reveal.start(0);
    var length: usize = 0;
    var frames: usize = 0;
    while (frames < 140) : (frames += 1) {
        if (frames % 2 == 0 and length < 600) length += 12;
        reveal.advance(length, length < 600, frame, false);
        try expect(reveal.shown <= @as(f64, @floatFromInt(length)));
    }
    try expect(!reveal.revealing(0));
    // An entry already revealed never starts again.
    reveal.start(0);
    try expect(!reveal.revealing(0));
}

test "reduced motion shows a reply whole at once" {
    var reveal: chat_motion.Reveal = .{};
    reveal.start(2);
    reveal.advance(500, false, frame, true);
    try expect(!reveal.revealing(2));
}

test "a cut is after a word, on a code point, and outside an open bold or code span" {
    try expectEqualStrings("The fox ", chat_motion.wordCut("The fox hops", 10));
    try expectEqualStrings("The fox hops", chat_motion.wordCut("The fox hops", 40));
    try expectEqualStrings("caf", chat_motion.wordCut("caf\u{e9}", 4));
    try expectEqualStrings("It holds ", chat_motion.wordCut("It holds **four gems** now", 16));
    try expectEqualStrings("It holds **four gems** ", chat_motion.wordCut("It holds **four gems** now", 24));
    try expectEqualStrings("Run ", chat_motion.wordCut("Run `zig build test` now", 16));
    try expectEqualStrings("```\nzig build test\n", chat_motion.wordCut("```\nzig build test\n```", 20));
}

test "a live reply takes what it measured twice running, never a one-pass line, never less, and lets go once its finished words measure alike twice" {
    var ratchet: chat_motion.Ratchet = .{};
    try expectEqual(@as(?f32, null), ratchet.held(3));
    // Not measured yet, then measured once: its row shows nothing yet.
    ratchet.note(3, true, 400, null);
    try expectEqual(@as(?f32, 0), ratchet.held(3));
    ratchet.note(3, true, 400, 40);
    try expectEqual(@as(?f32, 0), ratchet.held(3));
    // Twice: the smaller of the two.
    ratchet.note(3, true, 400, 60);
    try expectEqual(@as(?f32, 40), ratchet.held(3));
    // A line that stays is taken a pass later…
    ratchet.note(3, true, 400, 80);
    try expectEqual(@as(?f32, 60), ratchet.held(3));
    // …a line that lasts one pass (a word wrapped early) never is…
    ratchet.note(3, true, 400, 60);
    try expectEqual(@as(?f32, 60), ratchet.held(3));
    // …and a word that re-flows the paragraph shorter shrinks nothing.
    ratchet.note(3, true, 400, 40);
    ratchet.note(3, true, 400, 40);
    try expectEqual(@as(?f32, 60), ratchet.held(3));
    try expectEqual(@as(?f32, null), ratchet.held(2));
    // The pane narrowed: the row keeps its height until the words, wrapped
    // anew, measured twice, then takes theirs.
    ratchet.note(3, true, 300, 90);
    try expectEqual(@as(?f32, 60), ratchet.held(3));
    ratchet.note(3, true, 300, 70);
    try expectEqual(@as(?f32, 70), ratchet.held(3));
    // Another reply is the live one now.
    ratchet.note(5, true, 300, 20);
    try expectEqual(@as(?f32, null), ratchet.held(3));
    try expectEqual(@as(?f32, 0), ratchet.held(5));
    // An older reply drawn whole does not let the live one go.
    ratchet.note(3, false, 300, 70);
    try expectEqual(@as(?f32, 0), ratchet.held(5));
    ratchet.note(5, false, 300, 20);
    try expectEqual(@as(?f32, null), ratchet.held(5));
    // Its last words: the pass they land still holds, the line they wrap
    // early for one pass is never taken, and two measures alike let go.
    ratchet.note(7, true, 300, 40);
    ratchet.note(7, true, 300, 40);
    try expectEqual(@as(?f32, 40), ratchet.held(7));
    ratchet.note(7, false, 300, null);
    try expectEqual(@as(?f32, 40), ratchet.held(7));
    ratchet.note(7, false, 300, 80);
    try expectEqual(@as(?f32, 40), ratchet.held(7));
    ratchet.note(7, false, 300, 60);
    try expectEqual(@as(?f32, 60), ratchet.held(7));
    ratchet.note(7, false, 300, 60);
    try expectEqual(@as(?f32, null), ratchet.held(7));
}

test "an answered card's row shrinks from its height to nothing over the normal duration" {
    var collapse: chat_motion.Collapse = .{};
    collapse.start(4, 300, 1);
    try expectEqual(@as(f32, 0), collapse.minHeight(3, 1, false));
    try expectEqual(@as(f32, 300), collapse.minHeight(4, 1, false));
    var last: f32 = 300;
    var now: f64 = 1;
    while (collapse.running) {
        now += frame;
        collapse.update(now, false);
        const height = collapse.minHeight(4, now, false);
        try expect(height <= last);
        last = height;
    }
    try expectEqual(@as(f32, 0), last);
    try expect(now - 1 <= chat_motion.Collapse.duration + frame);
    collapse.start(4, 300, 5);
    try expectEqual(@as(f32, 0), collapse.minHeight(4, 5, true));
}

test "the activity line names the tool without its server and counts the turn's time" {
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("run_tests", chat_motion.toolName("zigame__run_tests"));
    try expectEqualStrings("run_tests", chat_motion.toolName("mcp__zigame__run_tests"));
    try expectEqualStrings("shell", chat_motion.toolName("shell"));
    try expectEqualStrings("Running run_tests\u{2026}", chat_motion.Activity.running.words("run_tests", &buffer));
    try expectEqualStrings("Waiting for your answer", chat_motion.Activity.waiting.words("", &buffer));
    try expectEqualStrings("0s", chat_motion.elapsed(0.4, &buffer));
    try expectEqualStrings("59s", chat_motion.elapsed(59.9, &buffer));
    try expectEqualStrings("1m 05s", chat_motion.elapsed(65, &buffer));
    try expectEqualStrings("1h 02m", chat_motion.elapsed(3720, &buffer));
}

test "a shown line grows in and fades out over the normal duration, at once under reduced motion" {
    var presence: chat_motion.Presence = .{};
    presence.step(true, frame, false);
    try expect(presence.shown() > 0 and presence.shown() < 1);
    for (0..12) |_| presence.step(true, frame, false);
    try expectEqual(@as(f32, 1), presence.shown());
    presence.step(false, 0, true);
    try expectEqual(@as(f32, 0), presence.shown());
}

test "a chat opened with entries jumps to its end, and an end two screens away is met one screen short" {
    var opening: chat_motion.Motion = .{ .opened = 1 };
    _ = opening.tick(1);
    _ = opening.tick(1 + frame);
    try expectEqual(@as(f32, 3000), opening.follow(0, 3000, false));
    try expect(opening.arrived);
    // Once there, a new end glides.
    _ = opening.tick(1 + 2 * frame);
    const next = opening.follow(3000, 3100, false);
    try expect(next > 3000 and next < 3100);

    var far: chat_motion.Motion = .{ .arrived = true, .scroll = .{ .viewport = 500 } };
    _ = far.tick(5);
    _ = far.tick(5 + frame);
    const first = far.follow(0, 4000, false);
    try expect(first >= 3500 and first < 4000);
}
