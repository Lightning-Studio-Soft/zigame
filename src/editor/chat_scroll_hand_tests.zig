//! **The transcript's scroll never fights the hand on it.** The scroll bar's
//! thumb dragged to the end, let go or still held, while text streams, cards
//! and pictures arrive: following, the offset only ever moves toward the end;
//! under a hand that does not move, it does not move at all. Driven through
//! real dvui passes, as `chat_scroll_tests.zig` (its `Fixture`) does.
const std = @import("std");
const dvui = @import("dvui");
const chat_pane = @import("chat_pane.zig");
const chat_motion = @import("chat_motion.zig");
const scroll_tests = @import("chat_scroll_tests.zig");
const harness_mod = @import("pane_test_harness.zig");

const Fixture = scroll_tests.Fixture;
const frames = scroll_tests.frames;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Two tools taking turns, so no two calls fold into one card.
const tools = [_][]const u8{ "zigame__spawn", "zigame__set_component" };

/// The scroll bar's thumb as dvui draws it: its middle, physical pixels.
fn thumb(harness: *harness_mod.Harness, fixture: *Fixture) !struct { x: f32, y: f32, top: f32, bottom: f32 } {
    const area = (harness.window().tags.get(chat_pane.messages_tag) orelse return error.TagNotFound).rect;
    const scroll = fixture.pane.motion.scroll;
    const scale = harness.scale;
    const height = @max(20 * scale, area.h * scroll.viewport / (scroll.max + scroll.viewport));
    const y = area.y + (area.h - height) * (if (scroll.max > 0) scroll.offset / scroll.max else 0);
    return .{ .x = area.x + area.w - 5 * scale, .y = y + height / 2, .top = area.y, .bottom = area.y + area.h };
}

/// One frame with the pointer at `(x, y)`, `press`ed or `release`d in it.
fn hand(harness: *harness_mod.Harness, fixture: *Fixture, x: f32, y: f32, what: enum { move, press, release }) !void {
    if (fixture.passes % 2 == 1) try harness.frame(fixture);
    try harness.open();
    try harness.moveTo(x, y);
    switch (what) {
        .move => {},
        .press => try harness.press(),
        .release => try harness.release(),
    }
    fixture.draw();
    try harness.close();
    try harness.frame(fixture);
}

/// What an agent sends while it works, one thing a frame: words, a call and
/// its answer, now and then a picture.
fn work(fixture: *Fixture, frame: usize, png: []const u8) !void {
    switch (frame % 12) {
        3 => {
            const id = try fixture.pane.convo.ownFmt("work-{d}", .{frame});
            try fixture.pane.foldEventForTest(.{ .tool_use = .{ .id = id, .name = tools[(frame / 12) % 2], .input_json = "{\"name\":\"Coin\"}" } });
            try fixture.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = id, .content = "ok", .is_error = false, .image = if (frame % 48 == 3) png else "" } });
        },
        else => try fixture.pane.foldEventForTest(.{ .text_delta = "The fox hops on to the next island. " }),
    }
}

fn picture(rgba: *[320 * 180 * 4]u8) ![]u8 {
    const png = @import("../image/png.zig");
    rgba.* = @splat(180);
    return png.encodeRgba(allocator, 320, 180, rgba);
}

/// Over `passes` the offset never moves back up.
fn expectOnward(passes: []const chat_motion.Scroll, label: []const u8, scale: f32) !void {
    var backward: usize = 0;
    var worst: f32 = 0;
    for (passes[1..], 1..) |pass, index| {
        const back = passes[index - 1].offset - pass.offset;
        if (back < 0.01) continue;
        backward += 1;
        worst = @max(worst, back);
    }
    if (backward == 0) return;
    std.debug.print("{s} @{d}: the offset moved back up in {d} of {d} passes, by {d:.1} px at worst\n", .{ label, scale, backward, passes.len, worst });
    return error.TranscriptJumpedBack;
}

/// Over `passes` the offset does not move at all.
fn expectUnmoved(passes: []const chat_motion.Scroll, label: []const u8, scale: f32) !void {
    var moved: usize = 0;
    var low = passes[0].offset;
    var high = passes[0].offset;
    for (passes[1..], 1..) |pass, index| {
        if (@abs(pass.offset - passes[index - 1].offset) >= 0.01) moved += 1;
        low = @min(low, pass.offset);
        high = @max(high, pass.offset);
    }
    if (moved == 0) return;
    std.debug.print("{s} @{d}: the offset moved in {d} of {d} passes, between {d:.1} and {d:.1}\n", .{ label, scale, moved, passes.len, low, high });
    return error.TranscriptMovedUnderTheHand;
}

/// A long turn, drawn until it rests at its end.
fn longTurn(harness: *harness_mod.Harness, tool_calls: usize) !*Fixture {
    const fixture = try Fixture.init();
    errdefer fixture.deinit();
    try fixture.fillTurn(tool_calls);
    try frames(harness, fixture, 40);
    return fixture;
}

/// `ticks` of the wheel over the transcript (positive: up), in one frame.
fn wheel(harness: *harness_mod.Harness, fixture: *Fixture, ticks: f32) !void {
    if (fixture.passes % 2 == 1) try harness.frame(fixture);
    try harness.open();
    try harness.moveToTag(chat_pane.messages_tag);
    try harness.wheel(ticks);
    fixture.draw();
    try harness.close();
    try harness.frame(fixture);
}

test "chat_scroll_hand: the thumb dragged up from the end leaves the transcript where the hand put it" {
    for ([_]f32{ 1, 1.25, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.fixed_clock = true;
        harness.drawn = false;
        harness.scale = scale;
        const fixture = try longTurn(&harness, 60);
        defer fixture.deinit();
        const start = try thumb(&harness, fixture);
        try hand(&harness, fixture, start.x, start.y, .press);
        for (1..11) |step| try hand(&harness, fixture, start.x, start.y - 20 * @as(f32, @floatFromInt(step)), .move);
        const dragged = fixture.passes;
        try frames(&harness, fixture, 30);
        try hand(&harness, fixture, start.x, start.y - 200, .release);
        try frames(&harness, fixture, 30);
        const left = fixture.pane.motion.scroll;
        if (left.max - left.offset < 200) {
            std.debug.print("@{d}: the thumb dragged up 200 px left the transcript at {d:.1} of {d:.1}\n", .{ scale, left.offset, left.max });
            return error.ThumbNotDragged;
        }
        try expectUnmoved(fixture.since(dragged), "dragged up, held and let go", scale);
    }
}

test "chat_scroll_hand: the thumb dragged to the bottom, held there and let go: nothing moves under the hand, and then the follow only goes on" {
    var rgba: [320 * 180 * 4]u8 = undefined;
    const png = try picture(&rgba);
    defer allocator.free(png);
    // chat_scroll_cases_tests.zig holds the thumb at 1.25 too.
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.fixed_clock = true;
        harness.drawn = false;
        harness.scale = scale;
        const fixture = try longTurn(&harness, 60);
        defer fixture.deinit();
        // Up a good way by the wheel, then down past the track's end by the thumb.
        try wheel(&harness, fixture, 1500);
        try frames(&harness, fixture, 40);
        const start = try thumb(&harness, fixture);
        try hand(&harness, fixture, start.x, start.y, .press);
        for (1..21) |step| try hand(&harness, fixture, start.x, start.y + (start.bottom - 2 - start.y) * @as(f32, @floatFromInt(step)) / 20, .move);
        const at_end = fixture.pane.motion.scroll;
        try expect(at_end.max - at_end.offset < 2);
        // Held there, trembling by a pixel, while the agent works.
        const held = fixture.passes;
        for (0..90) |frame| {
            try work(fixture, frame, png);
            try hand(&harness, fixture, start.x, start.bottom - 2 + @as(f32, @floatFromInt(frame % 2)), .move);
        }
        const onward = expectOnward(fixture.since(held), "held at the bottom", scale);
        try expectUnmoved(fixture.since(held), "held at the bottom", scale);
        try onward;
        // Let go: it follows, and never comes back up.
        const let_go = fixture.passes;
        try hand(&harness, fixture, start.x, start.bottom - 2, .release);
        for (90..190) |frame| {
            try work(fixture, frame, png);
            try frames(&harness, fixture, 1);
        }
        try expectOnward(fixture.since(let_go), "let go at the bottom", scale);
        try frames(&harness, fixture, 60);
        const end = fixture.pane.motion.scroll;
        try expect(end.max - end.offset < 1);
    }
}

test "chat_scroll_hand: the scroll bar's thumb rests at the end of its track while the transcript follows" {
    var rgba: [320 * 180 * 4]u8 = undefined;
    const png = try picture(&rgba);
    defer allocator.free(png);
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.fixed_clock = true;
        harness.drawn = false;
        harness.scale = scale;
        const fixture = try longTurn(&harness, 40);
        defer fixture.deinit();
        var before: f32 = 1;
        var up: usize = 0;
        var worst: f32 = 0;
        const track = (harness.window().tags.get(chat_pane.messages_tag) orelse return error.TagNotFound).rect.h;
        for (0..150) |frame| {
            try work(fixture, frame, png);
            for (0..2) |_| {
                try harness.frame(fixture);
                const now = fixture.pane.scroll_bar.offsetFraction(.vertical);
                if (now < before - 0.0005) {
                    up += 1;
                    worst = @max(worst, (before - now) * track);
                }
                before = now;
            }
        }
        if (up == 0) continue;
        std.debug.print("@{d}: the thumb went back up its track {d} times in 150 frames, by {d:.1} px at worst\n", .{ scale, up, worst });
        return error.ThumbJumps;
    }
}
