//! **A long turn costs what is on screen**,
//! through a real dvui frame.
//!
//! Run 2 of the real-game loop (docs/GAME_QUALITY.md) ended on one turn of 275
//! tool cards, and the editor sat at 27 fps beside a game running at 60: the
//! chat laid out every card on every pass. These tests build that turn — 300
//! tool cards with a reply every fifth — and hold the frame's work to the
//! cards a person can see, and the layout to exactly what the full draw gives.
const std = @import("std");
const dvui = @import("dvui");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const conversation = @import("conversation.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");

const ChatPane = chat_pane.ChatPane;
const Context = context_mod.Context;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// How many tool calls the long turn makes (run 2 made 275).
const tool_calls = 300;

/// An empty project, a session over it and the chat pane holding one long
/// finished turn: the person's message, 300 tool cards, a reply every fifth.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pane: ChatPane,
    ctx: Context,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var pane = try ChatPane.initDemo(allocator, session);
        errdefer pane.deinit();
        // The demo's scripted conversation out; the long turn in.
        pane.convo.clear();
        try pane.convo.appendUser("Make a small 3D platformer: a fox hops across floating islands and collects 20 gems.");
        for (0..tool_calls) |index| {
            if (index % 5 == 0) {
                try pane.convo.appendAssistantOwned(try pane.convo.ownFmt(
                    "Pass {d}: placing the **gems** along the path, then a play test to check each one can be reached.",
                    .{index / 5},
                ));
            }
            // Two tools taking turns: calls to one tool in a row fold into one
            // card (`chat_runs.zig`), and these tests are about the window.
            try pane.convo.append(.{ .tool = .{
                .name = if (index % 2 == 0) "spawn" else "place",
                .summary = try pane.convo.ownFmt("Gem {d:0>3}", .{index}),
                .status = .ok,
                .details = try pane.convo.ownFmt("{{\"name\":\"Gem {d}\",\"components\":{{\"Transform\":{{\"position\":[{d},1,0]}}}}}}", .{ index, index }),
            } });
        }
        try pane.convo.appendAssistant("Reached maximum number of turns (200)");
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .pane = pane,
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = 0.016,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
    }
};

/// One frame of the chat as numbers: how many widgets it laid out, how many of
/// them are tool cards, and where each card it drew is (by its summary text).
const Frame = struct {
    dump: ui_dump.Dump,
    widgets: usize,
    tool_cards: usize,
    /// How many of those a person can see (inside the scroll viewport).
    visible_cards: usize,

    fn capture(harness: *harness_mod.Harness, fixture: *Fixture) !Frame {
        var dump = try ui_dump.captureUi(allocator, harness, fixture, .{ .pane = .chat });
        errdefer dump.deinit();
        var cards: usize = 0;
        var visible: usize = 0;
        for (dump.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.src_file, "tool_card.zig") and widget.depth > 0) {
                // A card's root box: its parent is not itself a tool-card widget.
                const parent = dump.frame.widgets[widget.parent.?];
                if (!std.mem.eql(u8, parent.src_file, "tool_card.zig")) {
                    cards += 1;
                    if (widget.visible) visible += 1;
                }
            }
        }
        return .{ .dump = dump, .widgets = dump.frame.widgets.len, .tool_cards = cards, .visible_cards = visible };
    }

    fn deinit(self: *Frame) void {
        self.dump.deinit();
    }

    /// The widget showing exactly `text`, or null.
    fn widgetOf(self: *const Frame, text: []const u8) ?ui_lint.Widget {
        for (self.dump.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.text, text)) return widget;
        }
        return null;
    }

    /// The physical rect of the widget showing exactly `text`, or null.
    fn rectOf(self: *const Frame, text: []const u8) ?ui_lint.Rect {
        return if (self.widgetOf(text)) |widget| widget.physical else null;
    }
};

test "a 300-tool-card turn lays out only the cards near the viewport" {
    var harness = try harness_mod.openShared(allocator, 520, 760);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try harness.settle(&fixture, 6);

    var frame = try Frame.capture(&harness, &fixture);
    defer frame.deinit();
    std.debug.print("transcript: {d} chat widgets, {d} tool cards laid out of {d}\n", .{ frame.widgets, frame.tool_cards, tool_calls });
    // The newest cards are on screen (the chat follows the stream)…
    try expect(frame.rectOf("Gem 299") != null);
    // …the first ones are far above it and are not laid out at all.
    try expect(frame.rectOf("Gem 000") == null);
    // A 760 px window shows about a dozen 40 px cards; with two wheel notches
    // of margin above it that is a few more — never the 300.
    try expect(frame.tool_cards <= 60);
    try expect(frame.widgets <= 800);
    // The pane's own count agrees: a few dozen entries of the 361.
    try expect(fixture.pane.transcript_drawn <= 80);
    try expect(fixture.pane.convo.entries.items.len == 1 + tool_calls + tool_calls / 5 + 1);
}

test "a maximised transcript lays out the screen it shows and two wheel notches, not three screens" {
    // The chat column of a maximised editor at 175 %: 660 x 1100
    // logical. With a whole viewport of margin above and below, the stuck-to-
    // the-bottom transcript laid out two screens of cards to show one — 4.1 ms
    // of a Debug frame live on run 2's turn.
    const scale: f32 = 1.75;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(660 * scale), @intFromFloat(1100 * scale));
    defer harness.deinit();
    harness.scale = scale;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Long enough for every row that arrived at once to be measured out of sight
    // (`Heights.plan`, some a pass).
    try harness.settle(&fixture, 40);

    var frame = try Frame.capture(&harness, &fixture);
    defer frame.deinit();
    std.debug.print("maximised transcript: {d} tool cards laid out, {d} of them in view\n", .{ frame.tool_cards, frame.visible_cards });
    try expect(frame.visible_cards >= 10);
    // Two notches (160 logical px) above the viewport hold four 40 px cards
    // and a reply or two: a handful past what is in view, never another screen.
    try expect(frame.tool_cards <= frame.visible_cards + 8);
}

/// The same pane drawn whole (every entry laid out, as before) for the
/// reference, then windowed again, settled each time.
fn drawn(harness: *harness_mod.Harness, fixture: *Fixture, whole: bool) !Frame {
    fixture.pane.draw_whole_transcript = whole;
    try harness.settle(fixture, 4);
    return Frame.capture(harness, fixture);
}

/// Every card summary both frames show sits at exactly the same rect.
fn expectSameCards(windowed: *const Frame, whole: *const Frame) !usize {
    var compared: usize = 0;
    var buffer: [16]u8 = undefined;
    for (0..tool_calls) |index| {
        const text = try std.fmt.bufPrint(&buffer, "Gem {d:0>3}", .{index});
        const widget = whole.widgetOf(text) orelse continue;
        // Only the ones a person can see: the full draw lays out all 300,
        // most of them clipped far outside the scroll viewport.
        if (!widget.visible) continue;
        const reference = widget.physical;
        const rect = windowed.rectOf(text) orelse {
            std.debug.print("{s} is visible in the full draw and missing from the windowed one\n", .{text});
            return error.CardMissing;
        };
        try std.testing.expectEqual(reference.y, rect.y);
        try std.testing.expectEqual(reference.x, rect.x);
        try std.testing.expectEqual(reference.h, rect.h);
        compared += 1;
    }
    return compared;
}

test "the windowed transcript is laid out exactly as the full draw, at the bottom and at the top, at 1.0 and 1.75" {
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(520 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();

        // At the bottom, where the chat follows the stream.
        {
            var whole = try drawn(&harness, &fixture, true);
            defer whole.deinit();
            var windowed = try drawn(&harness, &fixture, false);
            defer windowed.deinit();
            try expect(whole.tool_cards == tool_calls);
            try expect(windowed.tool_cards < tool_calls / 4);
            try expect(try expectSameCards(&windowed, &whole) >= 5);
            try expect(windowed.rectOf("Reached maximum number of turns (200)") != null);
        }

        // Wheel to the very top in one jump: the first cards come back,
        // drawn where the full draw puts them.
        try harness.open();
        const messages = dvui.tagGet(chat_pane.messages_tag) orelse return error.TagNotFound;
        try harness.moveTo(messages.rect.center().x, messages.rect.center().y);
        try harness.wheel(1_000_000);
        fixture.draw();
        try harness.close();
        {
            var windowed = try drawn(&harness, &fixture, false);
            defer windowed.deinit();
            try expect(windowed.rectOf("Gem 000") != null);
            try expect(windowed.rectOf("Gem 299") == null);
            try expect(windowed.tool_cards < tool_calls / 4);
            var whole = try drawn(&harness, &fixture, true);
            defer whole.deinit();
            try expect(try expectSameCards(&windowed, &whole) >= 5);
        }
    }
}

test "a card scrolled back into view still opens on a click" {
    var harness = try harness_mod.openShared(allocator, 520, 760);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try harness.settle(&fixture, 4);

    try harness.open();
    const messages = dvui.tagGet(chat_pane.messages_tag) orelse return error.TagNotFound;
    try harness.moveTo(messages.rect.center().x, messages.rect.center().y);
    try harness.wheel(1_000_000);
    fixture.draw();
    try harness.close();
    try harness.settle(&fixture, 4);

    var frame = try Frame.capture(&harness, &fixture);
    const first = frame.rectOf("Gem 000") orelse {
        frame.deinit();
        return error.CardMissing;
    };
    frame.deinit();
    const card = toolAt(&fixture, 0);
    try expect(!card.expanded);
    try harness.clickAt(&fixture, first.x + first.w / 2, first.y + first.h / 2);
    try harness.settle(&fixture, 2);
    try expect(card.expanded);
}

/// The `n`th tool card of the conversation.
fn toolAt(fixture: *Fixture, n: usize) *conversation.Tool {
    var seen: usize = 0;
    for (fixture.pane.convo.entries.items) |*entry| switch (entry.*) {
        .tool => |*tool| {
            if (seen == n) return tool;
            seen += 1;
        },
        else => {},
    };
    unreachable;
}

test "a new entry while the person reads the top is drawn and measured, and the bottom follows again" {
    var harness = try harness_mod.openShared(allocator, 520, 760);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try harness.settle(&fixture, 4);
    try fixture.pane.convo.append(.{ .tool = .{ .name = "screenshot", .summary = "Gem 300", .status = .running } });
    try harness.settle(&fixture, 4);
    var frame = try Frame.capture(&harness, &fixture);
    defer frame.deinit();
    try expect(frame.rectOf("Gem 300") != null);
    try expect(frame.tool_cards < tool_calls / 4);
}
