//! **Every way to scroll the transcript, against everything that can happen
//! meanwhile**, through real dvui passes at 1.0, 1.25 and 1.75. The wheel, a
//! touchpad's momentum, the thumb (held and let go), clicks in the track, the
//! keys and "New messages" each take a transcript away from its end and back,
//! while words stream, cards open and close above and below, pictures arrive,
//! the composer grows, the window changes size and a turn ends.
//!
//! What is asked is not one offset or another but what a person sees
//! (`Watch`): on every pass each row's place on the SCREEN is held to the one
//! before. Held, or with a hand on the thumb, the row being read does not
//! move; following, nothing on screen ever moves back down. The model alone
//! has thousands of random walks in `transcript_scroll_tests.zig`; the ones
//! here also catch a height dvui measured late or a pass drawn in between.
const std = @import("std");
const dvui = @import("dvui");
const chat_activity = @import("chat_activity.zig");
const chat_pane = @import("chat_pane.zig");
const transcript_scroll = @import("transcript_scroll.zig");
const scroll_tests = @import("chat_scroll_tests.zig");
const harness_mod = @import("pane_test_harness.zig");
const png = @import("../image/png.zig");

const Fixture = scroll_tests.Fixture;
const Harness = harness_mod.Harness;
const State = transcript_scroll.Scroll.State;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const scales = [_]f32{ 1, 1.25, 1.75 };

/// Every pair of hands at every scale, for a change to the model itself: minutes.
/// Otherwise the wheel and the held thumb go through all three, each other pair
/// through one, and the random walk takes every hand through all of them.
const every_scale = false;

/// The pane's box, logical px: the harness has room for it at every scale.
const room: dvui.Size = .{ .w = 420, .h = 560 };

/// A long answer under a tool card, for a card that opens.
const answer = "island 1: 3 gems, 1 door\nisland 2: 4 gems, 1 spring\nisland 3: 2 gems, 1 key\nisland 4: 5 gems\nisland 5: the end";

/// Two tools taking turns, so no two calls fold into one card.
const tools = [_][]const u8{ "zigame__spawn", "zigame__set_component" };

/// **The pane, watched**: draws it, then holds every row to where it was.
const Watch = struct {
    harness: *Harness,
    fixture: *Fixture,
    picture: []const u8,
    /// Where each row was on the pass before, physical px down the screen.
    rows: [512]?f32 = @splat(null),
    /// The row being read, and how tall it was.
    reader: ?usize = null,
    reader_height: f32 = 0,
    state: State = .following,
    max: f32 = 0,
    epoch: u32 = 0,
    view_top: f32 = 0,
    /// Passes left in which a move is the person's: an event is answered on
    /// the pass after the one it came in.
    hand: u8 = 0,
    /// Things done so far, for the names of new calls.
    count: usize = 0,
    doing: []const u8 = "",
    /// Passes in which rows still take their heights of another width or scale.
    laid_anew: u8 = 0,
    /// The first pass that went wrong, already printed.
    failed: ?anyerror = null,
    /// The last passes, for the report: where they put the rows round the one
    /// that moved.
    trail: [4]Trace = @splat(.{}),

    const Trace = struct { offset: f32 = 0, max: f32 = 0, tops: [512]f32 = @splat(0), heights: [512]f32 = @splat(0), rows: [512]?f32 = @splat(null) };

    fn init(harness: *Harness, picture: []const u8) !*Watch {
        const self = try allocator.create(Watch);
        errdefer allocator.destroy(self);
        self.* = .{ .harness = harness, .fixture = try Fixture.init(), .picture = picture };
        self.fixture.size = room;
        return self;
    }

    fn deinit(self: *Watch) void {
        self.fixture.deinit();
        allocator.destroy(self);
    }

    pub fn draw(self: *Watch) void {
        self.fixture.draw();
        self.trace();
        self.look();
        self.remember();
        self.hand -|= 1;
    }

    fn trace(self: *Watch) void {
        std.mem.rotate(Trace, &self.trail, 1);
        const last = &self.trail[self.trail.len - 1];
        const heights = &self.fixture.pane.transcript_heights;
        const scroll = self.fixture.pane.motion.scroll;
        last.* = .{ .offset = scroll.offset, .max = scroll.max };
        for (heights.slice(), heights.tops.items, 0..) |height, top, index| {
            if (index >= last.tops.len) break;
            last.tops[index] = top;
            last.heights[index] = height;
            last.rows[index] = heights.shownAt(index);
        }
    }

    /// Print the last passes round `row`.
    fn tell(self: *const Watch, row: usize) void {
        for (self.trail, 0..) |one, back| {
            std.debug.print("  {d}: offset {d:.2} of {d:.2};", .{ self.fixture.passes - self.trail.len + 1 + back, one.offset, one.max });
            for (row -| 3..row + 2) |index| {
                std.debug.print(" [{d}] top {d:.1} h {d:.1} y {?d:.1}", .{ index, one.tops[index], one.heights[index], one.rows[index] });
            }
            // Every other row that took another height on it.
            if (back > 0) for (one.heights, self.trail[back - 1].heights, 0..) |now, was, index| {
                if (now == was or index >= self.fixture.pane.convo.entries.items.len) continue;
                std.debug.print(" {s} [{d}] {d:.1} -> {d:.1}", .{ @tagName(self.fixture.pane.convo.entries.items[index]), index, was, now });
            };
            std.debug.print("\n", .{});
        }
    }

    fn look(self: *Watch) void {
        const pane = &self.fixture.pane;
        const heights = &pane.transcript_heights;
        const scroll = pane.motion.scroll;
        const state = pane.scroll.state(pane.stick_to_bottom);
        if (scroll.offset < 0 or scroll.offset > scroll.max + 0.01) return self.fail(error.PastTheEnd, "", .{});
        if (self.hand > 0) return;
        if (pane.scroll.person) return self.fail(error.MovedByNobody, "the transcript took a move for the person's", .{});
        if (state != self.state) return self.fail(error.StateChanged, "{s} became {s} by itself", .{ @tagName(self.state), @tagName(state) });
        // Another width or scale lays every row out anew.
        if (heights.epoch != self.epoch) {
            self.laid_anew = 8;
            return;
        }
        self.laid_anew -|= 1;
        const scale = self.harness.scale;
        const slack = 1.01;
        // The end came up under the view, or is about to (the activity line leaves):
        // there is nowhere else to be.
        const end = pane.scroll.end;
        const at_end = end - scroll.offset < 1 and (end < scroll.max or scroll.max < self.max);
        if (at_end) return;
        if (state == .following) {
            const were = &self.trail[self.trail.len - 2].heights;
            for (heights.slice(), 0..) |height, index| {
                if (index >= self.rows.len) break;
                const before = self.rows[index] orelse continue;
                const now = heights.shownAt(index) orelse continue;
                // One that got shorter itself keeps its lower edge.
                if (now <= before + slack + @max(0, were[index] - height) * scale) continue;
                self.fail(error.MovedBackDown, "row {d} came back down by {d:.2} px", .{ index, now - before });
                return self.tell(index);
            }
            return;
        }
        const row = self.reader orelse return;
        if (pane.runs.hidden(row)) return;
        const before = self.rows[row] orelse return;
        const now = heights.shownAt(row) orelse return self.fail(error.ReaderLost, "row {d}, being read, is not drawn", .{row});
        const up = now - before;
        // A row that shrank gives the change up out of sight above it.
        const change = (heights.slice()[row] - self.reader_height) * scale;
        const same = @abs(up) < slack;
        const under = change < 0 and (@abs(up + change) < slack + scale or scroll.offset == 0);
        // Its words wrap anew: the line at the view's edge stays, about as far
        // into the row as it was.
        const wrapped = self.laid_anew > 0 and up * change <= 0 and @abs(up) < @abs(change) + slack;
        if (same or under or wrapped) return;
        self.fail(error.ReaderMoved, "row {d}, being read, moved by {d:.2} px (it is {d:.2} px taller)", .{ row, up, change });
        self.tell(row);
    }

    fn remember(self: *Watch) void {
        const pane = &self.fixture.pane;
        const heights = &pane.transcript_heights;
        const scroll = pane.motion.scroll;
        self.rows = @splat(null);
        self.reader = null;
        for (heights.slice(), heights.tops.items, 0..) |height, top, index| {
            if (index >= self.rows.len or pane.runs.hidden(index)) continue;
            // Above the view nobody sees it.
            if (top + height <= scroll.offset) continue;
            self.rows[index] = heights.shownAt(index);
            if (self.reader != null or top + height - scroll.offset <= transcript_scroll.sliver) continue;
            self.reader = index;
            self.reader_height = height;
        }
        self.state = pane.scroll.state(pane.stick_to_bottom);
        self.max = scroll.max;
        self.epoch = heights.epoch;
    }

    fn fail(self: *Watch, err: anyerror, comptime format: []const u8, args: anytype) void {
        if (self.failed != null) return;
        self.failed = err;
        const scroll = self.fixture.pane.motion.scroll;
        std.debug.print("@{d}, {s}, pass {d}, {s}: offset {d:.2} of {d:.2}: " ++ format ++ "\n", .{ self.harness.scale, self.doing, self.fixture.passes, @tagName(self.state), scroll.offset, scroll.max } ++ args);
    }

    fn check(self: *const Watch) !void {
        if (self.failed) |err| return err;
    }

    /// `count` whole frames: a settle pass and a visible one each.
    fn frames(self: *Watch, count: usize) !void {
        if (self.fixture.passes % 2 == 1) try self.harness.frame(self);
        for (0..count * 2) |_| try self.harness.frame(self);
        try self.check();
    }

    fn scroll_(self: *const Watch) struct { offset: f32, max: f32 } {
        const scroll = self.fixture.pane.motion.scroll;
        return .{ .offset = scroll.offset, .max = scroll.max };
    }

    fn atEnd(self: *const Watch) bool {
        const scroll = self.scroll_();
        return scroll.max - scroll.offset < transcript_scroll.end_slack;
    }

    // ─── The hands ───────────────────────────────────────────────────────

    /// One frame with the pointer at `(x, y)` and, in it, what a hand does.
    fn point(self: *Watch, x: f32, y: f32, what: union(enum) { move, press, release, click, wheel: f32 }) !void {
        if (self.fixture.passes % 2 == 1) try self.harness.frame(self);
        try self.harness.open();
        try self.harness.moveTo(x, y);
        switch (what) {
            .move => {},
            .press => try self.harness.press(),
            .release => try self.harness.release(),
            .click => {
                try self.harness.press();
                try self.harness.release();
            },
            .wheel => |ticks| try self.harness.wheel(ticks),
        }
        self.hand = 4;
        self.draw();
        try self.harness.close();
        try self.harness.frame(self);
        try self.check();
    }

    fn area(self: *Watch) !dvui.Rect.Physical {
        return (self.harness.window().tags.get(chat_pane.messages_tag) orelse return error.TagNotFound).rect;
    }

    fn wheel(self: *Watch, ticks: f32) !void {
        const view = try self.area();
        try self.point(view.x + view.w / 2, view.y + view.h / 2, .{ .wheel = ticks });
    }

    /// A flick on a touchpad: a move a frame, each a little less.
    fn flick(self: *Watch, ticks: f32, stream: bool) !void {
        var rest = ticks;
        while (@abs(rest) > 0.2) : (rest *= 0.88) {
            const before = self.scroll_();
            if (stream) try self.happen(.words, 0);
            try self.wheel(rest);
            const now = self.scroll_();
            // The momentum is not fought: no pass takes back what it gave.
            if (ticks > 0) try expect(now.offset <= before.offset + 0.01) else try expect(now.offset >= before.offset - 0.01 or self.atEnd());
        }
    }

    const Thumb = struct { x: f32, y: f32, top: f32, bottom: f32 };

    /// The scroll bar's thumb as it is drawn: its middle, and the track.
    fn thumb(self: *Watch) !Thumb {
        const view = try self.area();
        const bar = self.fixture.pane.scroll_bar;
        // The New messages button, while it is there, is under the track.
        const track_height = @min(view.h, self.fixture.pane.motion.scroll.viewport * self.harness.scale);
        const height = @max(20 * self.harness.scale, track_height * bar.viewport.h / @max(bar.virtual_size.h, 1));
        const y = view.y + (track_height - height) * bar.offsetFraction(.vertical);
        return .{ .x = view.x + view.w - 5 * self.harness.scale, .y = y + height / 2, .top = view.y, .bottom = view.y + track_height };
    }

    /// Take the thumb and drag it to `to` (0: the top, 1: the end); it is
    /// still held. Returns where the hand is.
    fn drag(self: *Watch, to: f32) !struct { x: f32, y: f32 } {
        const from = try self.thumb();
        const goal = if (to >= 1) from.bottom - 2 else from.top + (from.bottom - from.top) * to;
        try self.point(from.x, from.y, .press);
        for (1..13) |step| try self.point(from.x, from.y + (goal - from.y) * @as(f32, @floatFromInt(step)) / 12, .move);
        return .{ .x = from.x, .y = goal };
    }

    /// One click in the track, above the thumb or below it.
    fn track(self: *Watch, up: bool) !void {
        const at = try self.thumb();
        try self.point(at.x, if (up) at.top + 3 else at.bottom - 3, .click);
    }

    /// A key, the keyboard in the transcript: a click beside its rows puts it
    /// there, as a person's does.
    fn key(self: *Watch, code: dvui.enums.Key) !void {
        const view = try self.area();
        const container = view.x + 3 * self.harness.scale;
        try self.point(container, view.y + view.h / 2, .click);
        if (self.fixture.passes % 2 == 1) try self.harness.frame(self);
        try self.harness.open();
        self.hand = 4;
        _ = self.harness.window().addEventKey(.{ .code = code, .mod = .none, .action = .down }) catch return error.OutOfMemory;
        _ = self.harness.window().addEventKey(.{ .code = code, .mod = .none, .action = .up }) catch return error.OutOfMemory;
        self.draw();
        try self.harness.close();
        try self.harness.frame(self);
        try self.check();
    }

    fn jump(self: *Watch) !void {
        const button = (self.harness.window().tags.get(chat_activity.new_messages_tag) orelse return error.NoNewMessages).rect;
        try self.point(button.x + button.w / 2, button.y + button.h / 2, .click);
    }

    // ─── What happens meanwhile ──────────────────────────────────────────

    const News = enum {
        words,
        calls,
        opens_above,
        opens_in_view,
        opens_below,
        pictures,
        composer,
        shorter,
        wider,
        panes_dragged,
        turn_ends,
        scale,
    };

    /// How many frames each of them takes.
    const news_frames = 10;

    fn happen(self: *Watch, news: News, frame: usize) !void {
        const pane = &self.fixture.pane;
        const convo = &pane.convo;
        self.doing = @tagName(news);
        switch (news) {
            .words => try pane.foldEventForTest(.{ .text_delta = "The fox hops on to the next island. " }),
            .calls => if (frame % 3 == 0) try self.call(""),
            .opens_above, .opens_in_view, .opens_below => if (frame == 0 or frame == 5) {
                const reader = self.reader orelse return;
                const index = switch (news) {
                    .opens_above => previousTool(convo, reader -| 1),
                    .opens_in_view => nextTool(convo, reader + 2),
                    else => nextTool(convo, reader + 30) orelse nextTool(convo, reader + 2),
                } orelse return;
                const tool = &convo.entries.items[index].tool;
                tool.details = answer;
                tool.expanded = frame == 0;
            },
            .pictures => if (frame % 4 == 0) try self.call(self.picture),
            .composer => switch (frame) {
                0 => pane.fillComposer("and then"),
                2 => write(pane, "and then make the third island a little higher than the second one, so that the fox has to use the spring"),
                5 => write(pane, "and then make the third island a little higher than the second one, so that the fox has to use the spring, and put the key behind the door on the fourth, with two more gems on the way to it"),
                8 => write(pane, ""),
                else => {},
            },
            .shorter => self.fixture.size = if (frame < 5) .{ .w = room.w, .h = room.h - 120 } else room,
            .wider => self.fixture.size = if (frame < 5) .{ .w = room.w + 60, .h = room.h } else room,
            .panes_dragged => self.fixture.size = .{ .w = room.w - @as(f32, @floatFromInt(if (frame < 5) frame * 9 else (9 - frame) * 9)), .h = room.h },
            .turn_ends => switch (frame) {
                0 => {
                    try pane.foldEventForTest(.{ .assistant_text = "Done: the fox collects every gem, and the level ends at the door." });
                    try pane.foldEventForTest(.{ .result = .{ .ok = true, .text = "Done", .num_turns = 3, .cost_usd = 0, .duration_ms = 42_000, .session_id = "scroll-test" } });
                },
                6 => pane.busy = true,
                else => {},
            },
            .scale => self.harness.scale = if (frame < 5) (if (self.harness.scale > 1.2) 1 else 1.5) else self.harness.scale,
        }
    }

    /// One call and its answer, with a picture or without.
    fn call(self: *Watch, picture: []const u8) !void {
        const pane = &self.fixture.pane;
        self.count += 1;
        const id = try pane.convo.ownFmt("case-{d}", .{self.count});
        try pane.foldEventForTest(.{ .tool_use = .{ .id = id, .name = tools[self.count % 2], .input_json = "{\"name\":\"Coin\"}" } });
        try pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = id, .content = "ok", .is_error = false, .image = picture } });
    }

    /// All of it, one after the other, then a rest.
    fn everything(self: *Watch) !void {
        const scale = self.harness.scale;
        for (std.enums.values(News)) |news| {
            if (news == .scale) continue;
            for (0..news_frames) |frame| {
                try self.happen(news, frame);
                // A window's own passes lay every row out anew; the reader is
                // held to the row, not the pixel (`expectSameRow`).
                try self.frames(1);
            }
            try self.frames(4);
        }
        // Another scale and back: what is read is still what is read.
        const reader = self.reader;
        const state = self.state;
        self.doing = "scale";
        self.harness.scale = if (scale > 1.2) 1 else 1.5;
        try self.frames(12);
        self.harness.scale = scale;
        try self.frames(12);
        if (state == .held) try expectNear(reader, self.reader);
    }
};

/// The row read after the window came back to what it was: the same one, or a
/// neighbour where two share the view's top edge.
fn expectNear(before: ?usize, after: ?usize) !void {
    const from = before orelse return;
    const to = after orelse return error.ReaderLost;
    if (@max(from, to) - @min(from, to) <= 1) return;
    std.debug.print("the row read was {d} and is {d}\n", .{ from, to });
    return error.ReaderLost;
}

fn write(pane: *chat_pane.ChatPane, text: []const u8) void {
    @memset(&pane.composer_buffer, 0);
    @memcpy(pane.composer_buffer[0..text.len], text);
}

fn previousTool(convo: anytype, from: usize) ?usize {
    var index = @min(from + 1, convo.entries.items.len);
    while (index > 0) {
        index -= 1;
        if (convo.entries.items[index] == .tool) return index;
    }
    return null;
}

fn nextTool(convo: anytype, from: usize) ?usize {
    for (@min(from, convo.entries.items.len)..convo.entries.items.len) |index| {
        if (convo.entries.items[index] == .tool) return index;
    }
    return null;
}

fn pictureFile() ![]u8 {
    const rgba = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba);
    @memset(rgba, 180);
    return png.encodeRgba(allocator, 320, 180, rgba);
}

const Away = enum { wheel, flick, thumb, thumb_held, track, page_up, home };
const Back = enum { wheel, flick, thumb, thumb_held, track, page_down, end, jump };

/// Away from the end by one hand, everything happens; back by another,
/// everything happens again.
fn thereAndBack(away: Away, back: Back, some: []const f32) !void {
    const picture = try pictureFile();
    defer allocator.free(picture);
    for (if (every_scale) &scales else some) |scale| {
        var harness = try harness_mod.openShared(allocator, 900, 1100);
        defer harness.deinit();
        harness.motion = true;
        harness.fixed_clock = true;
        harness.drawn = false;
        harness.scale = scale;
        const watch = try Watch.init(&harness, picture);
        defer watch.deinit();
        errdefer std.debug.print("@{d}: away by {s}, back by {s}, during {s}\n", .{ scale, @tagName(away), @tagName(back), watch.doing });
        watch.hand = 80;
        try watch.fixture.fillTurn(60);
        try watch.frames(40);
        try expect(watch.atEnd());

        watch.doing = @tagName(away);
        var held: ?struct { x: f32, y: f32 } = null;
        switch (away) {
            .wheel => for (0..4) |_| try watch.wheel(90),
            .flick => try watch.flick(90, true),
            .thumb, .thumb_held => {
                const hand = try watch.drag(0.55);
                if (away == .thumb) try watch.point(hand.x, hand.y, .release) else held = .{ .x = hand.x, .y = hand.y };
            },
            .track => for (0..2) |_| try watch.track(true),
            .page_up => for (0..2) |_| try watch.key(.page_up),
            .home => try watch.key(.home),
        }
        try watch.frames(4);
        const left = watch.scroll_();
        try expect(left.max - left.offset > 200);
        if (away == .home) try expect(left.offset < 1);
        try expectEqual(if (held == null) State.held else State.dragging, watch.state);
        try watch.everything();
        if (held) |hand| try watch.point(hand.x, hand.y, .release);
        try watch.frames(2);
        try expectEqual(State.held, watch.state);

        watch.doing = @tagName(back);
        held = null;
        switch (back) {
            .wheel => for (0..60) |_| {
                if (watch.atEnd()) break;
                try watch.wheel(-200);
            },
            .flick => for (0..20) |_| {
                if (watch.atEnd()) break;
                try watch.flick(-160, false);
            },
            .thumb, .thumb_held => {
                const hand = try watch.drag(1);
                if (back == .thumb) try watch.point(hand.x, hand.y, .release) else held = .{ .x = hand.x, .y = hand.y };
            },
            .track => for (0..60) |_| {
                if (watch.atEnd()) break;
                try watch.track(false);
            },
            .page_down => for (0..60) |_| {
                if (watch.atEnd()) break;
                try watch.key(.page_down);
            },
            .end => try watch.key(.end),
            .jump => try watch.jump(),
        }
        try watch.frames(if (back == .jump) 40 else 4);
        if (held) |hand| {
            // Still in the hand at the bottom: what arrives waits below.
            try expectEqual(State.dragging, watch.state);
            try watch.everything();
            try watch.point(hand.x, hand.y, .release);
            try watch.frames(2);
        }
        watch.doing = "back at the end";
        try expectEqual(State.following, watch.state);
        try watch.frames(60);
        try expect(watch.atEnd());
        // Following is the same whichever hand brought it there.
        if (back == .wheel or back == .thumb_held) try watch.everything();
        watch.doing = "at rest";
        try watch.frames(60);
        try expectEqual(State.following, watch.state);
        try expect(watch.atEnd());
    }
}

test "chat_scroll_cases: the wheel, up and back down" {
    try thereAndBack(.wheel, .wheel, &scales);
}

test "chat_scroll_cases: a touchpad's momentum is not fought, up or down" {
    try thereAndBack(.flick, .flick, &.{1.75});
}

test "chat_scroll_cases: the thumb dragged and let go, up and at the bottom" {
    try thereAndBack(.thumb, .thumb, &.{1});
}

test "chat_scroll_cases: the thumb held while everything happens, up and at the bottom" {
    try thereAndBack(.thumb_held, .thumb_held, &scales);
}

test "chat_scroll_cases: clicks in the track, a page each" {
    try thereAndBack(.track, .track, &.{1.25});
}

test "chat_scroll_cases: PageUp and PageDown" {
    try thereAndBack(.page_up, .page_down, &.{1.75});
}

test "chat_scroll_cases: Home and End" {
    try thereAndBack(.home, .end, &.{1});
}

test "chat_scroll_cases: New messages takes a reader to the end" {
    try thereAndBack(.wheel, .jump, &.{1.25});
}

test "chat_scroll_cases: a long chat reopened opens at its end and stays there, and reading up in it before it is measured moves nothing" {
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 900, 1100);
        defer harness.deinit();
        harness.motion = true;
        harness.fixed_clock = true;
        harness.drawn = false;
        harness.scale = scale;
        const watch = try Watch.init(&harness, "");
        defer watch.deinit();
        watch.doing = "reopened";
        // An empty chat first, as the pane is before it reads the saved one.
        // No turn runs in it.
        watch.fixture.pane.busy = false;
        watch.hand = 8;
        try watch.frames(2);
        try watch.fixture.fillTurn(330);
        watch.fixture.pane.busy = false;
        watch.hand = 4;
        const opened = watch.fixture.passes;
        try watch.frames(3);
        for (watch.fixture.since(opened + 3), 0..) |pass, index| {
            if (pass.max - pass.offset < transcript_scroll.end_slack) continue;
            std.debug.print("@{d}, pass {d} after the chat opened: {d:.2} px short of its end\n", .{ scale, index + 3, pass.max - pass.offset });
            for (watch.fixture.since(opened), 0..) |one, number| std.debug.print("  {d}: offset {d:.2} of {d:.2}, view {d:.2}\n", .{ number, one.offset, one.max, one.viewport });
            return error.NotAtTheEnd;
        }
        // Up at once, while most of its rows are still a guess.
        try expect(watch.fixture.pane.transcript_heights.guessing);
        for (0..12) |_| {
            try watch.wheel(260);
            try watch.frames(1);
        }
        var length = watch.fixture.pane.scroll.bar.height;
        for (0..60) |_| {
            try watch.frames(1);
            // The thumb takes its true length without a jump to be seen.
            const now = watch.fixture.pane.scroll.bar.height;
            try expect(@abs(now - length) < length * 0.05);
            length = now;
        }
        try expect(!watch.fixture.pane.transcript_heights.guessing);
        try expectEqual(State.held, watch.state);
    }
}

test "chat_scroll_cases: at random, for a long while" {
    const picture = try pictureFile();
    defer allocator.free(picture);
    for (scales, 0..) |scale, seed| {
        var prng: std.Random.DefaultPrng = .init(seed + 1);
        const random = prng.random();
        var harness = try harness_mod.openShared(allocator, 900, 1100);
        defer harness.deinit();
        harness.motion = true;
        harness.fixed_clock = true;
        harness.drawn = false;
        harness.scale = scale;
        const watch = try Watch.init(&harness, picture);
        defer watch.deinit();
        watch.hand = 80;
        try watch.fixture.fillTurn(45);
        try watch.frames(30);
        var held: ?struct { x: f32, y: f32 } = null;
        for (0..260) |step| {
            errdefer std.debug.print("@{d}, step {d}: {s}\n", .{ scale, step, watch.doing });
            // The hand, a third of the time; news, the rest.
            if (random.uintLessThan(u8, 3) == 0) {
                if (held) |hand| {
                    watch.doing = "the thumb moved or let go";
                    if (random.boolean()) {
                        try watch.point(hand.x, hand.y, .release);
                        held = null;
                    } else {
                        const view = try watch.area();
                        held = .{ .x = hand.x, .y = view.y + view.h * random.float(f32) };
                        try watch.point(held.?.x, held.?.y, .move);
                    }
                } else switch (random.uintLessThan(u8, 6)) {
                    0, 1 => {
                        watch.doing = "the wheel";
                        try watch.wheel(@as(f32, @floatFromInt(random.intRangeAtMost(i16, -300, 300))) / 1.5);
                    },
                    2 => {
                        watch.doing = "the thumb taken";
                        const hand = try watch.drag(random.float(f32) * 1.2);
                        held = .{ .x = hand.x, .y = hand.y };
                    },
                    3 => {
                        watch.doing = "the track";
                        try watch.track(random.boolean());
                    },
                    4 => {
                        watch.doing = "a page";
                        try watch.key(if (random.boolean()) .page_up else .page_down);
                    },
                    else => {
                        watch.doing = "Home or End";
                        try watch.key(if (random.uintLessThan(u8, 3) == 0) .home else .end);
                    },
                }
            } else {
                const news = random.enumValue(Watch.News);
                if (news != .scale) try watch.happen(news, random.uintLessThan(usize, Watch.news_frames));
            }
            try watch.frames(random.uintLessThan(usize, 3));
        }
        if (held) |hand| try watch.point(hand.x, hand.y, .release);
        watch.doing = "End, and a rest";
        watch.fixture.size = room;
        try watch.key(.end);
        try watch.frames(80);
        try expect(watch.atEnd());
    }
}
