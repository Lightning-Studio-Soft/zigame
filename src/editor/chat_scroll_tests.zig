//! **The transcript holds still**: after the person answers a question card,
//! while text streams, a card collapses or a burst of events lands, the
//! transcript's scroll offset settles within a few passes and never flips
//! back and forth. Each test drives a live Codex pane through real dvui
//! passes the way the editor's loop does (the agent pumped once a frame, then
//! a settle pass and a visible pass), records the offset every pass
//! (`chat_motion.Scroll`) and holds the record to `expectStill`. Every test
//! sets `harness.motion`: a pane test runs still unless it asks, and the
//! glide, the fades and the reveal are what these hold still.
const std = @import("std");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const chat_pane = @import("chat_pane.zig");
const chat_motion = @import("chat_motion.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");
const Patience = @import("../harness/patience.zig").Patience;

const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The question the agent asks: one question, two options.
const card_input =
    \\{"questions":[{"question":"How long should the game be?","header":"Scope","options":[{"label":"Three short levels (Recommended)","description":"About five minutes, with a level select and a short ending scene"},{"label":"One level","description":"Two minutes, one island and the gems on it"}],"multiSelect":false}]}
;

/// How many passes a test may record.
const max_passes = 4096;

/// A live chat pane over a Codex `AgentSession` (nothing is spawned: Codex
/// runs one process per turn), drawn the way `game.runEditorWith` draws it.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 1.0 / 60.0, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
    /// dvui passes drawn so far: an even one is a frame's settle pass.
    passes: usize = 0,
    /// The scroll of every pass, in order.
    record: [max_passes]chat_motion.Scroll = undefined,
    /// The pane's box, logical px (null: the whole window): a window resized.
    size: ?dvui.Size = null,
    /// Each entry's height as first measured (0: not yet), logical px.
    first_heights: [512]f32 = @splat(0),

    pub fn init() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "empty", "Still", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |one, index| discoveries[index] = .{
            .provider = one,
            .executable = if (one == .codex) try allocator.dupe(u8, "C:/fake/zigame-scroll-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(one),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .codex }, discoveries);
        errdefer agent.destroy();
        self.* = .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
        // No server: the bridge is called straight, as its connection task would.
        try self.agent.setMcpUrl("http://127.0.0.1:9/mcp");
        try self.agent.spawn();
        return self;
    }

    pub fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One dvui pass. An even pass is a frame's first: the agent is pumped
    /// and the clock moves, as in the editor's loop. The pane is drawn in a
    /// box `size` big (logical px), or filling the window.
    pub fn draw(self: *Fixture) void {
        const settle = self.passes % 2 == 0;
        if (settle) {
            self.pane.pumpAgent();
            self.ctx.now += 1.0 / 60.0;
        }
        self.ctx.settle_pass = settle;
        self.ctx.text_input_active = false;
        {
            var holder = dvui.box(@src(), .{}, if (self.size) |size| .{
                .min_size_content = size,
                .max_size_content = .{ .w = size.w, .h = size.h },
            } else .{ .expand = .both });
            defer holder.deinit();
            self.pane.draw(&self.ctx);
        }
        if (self.passes < max_passes) self.record[self.passes] = self.pane.motion.scroll;
        for (self.pane.transcript_heights.slice(), 0..) |height, index| {
            if (index < self.first_heights.len and self.first_heights[index] == 0 and height > 0) self.first_heights[index] = height;
        }
        self.passes += 1;
    }

    /// The scroll of every pass from `from` on.
    pub fn since(self: *const Fixture, from: usize) []const chat_motion.Scroll {
        return self.record[@min(from, self.passes)..@min(self.passes, max_passes)];
    }

    /// A turn's worth of transcript above the card: the person's message,
    /// replies and tool cards, more than one screen of them.
    pub fn fillTurn(self: *Fixture, tools: usize) !void {
        try self.pane.convo.appendUser("Make a small platformer: a fox hops across floating islands and collects gems.");
        for (0..tools) |index| {
            if (index % 3 == 0) try self.pane.convo.appendAssistantOwned(try self.pane.convo.ownFmt(
                "Step {d}: placing the **gems** along the path, then a play test to check that each one can be reached from the island before it.",
                .{index / 3},
            ));
            try self.pane.convo.append(.{ .tool = .{
                .name = alternate[index % 2][8..],
                .summary = try self.pane.convo.ownFmt("Gem {d:0>2}", .{index}),
                .status = .ok,
            } });
        }
        self.pane.busy = true;
    }
};

/// Draw `count` whole frames (a settle pass and a visible pass each).
pub fn frames(harness: *harness_mod.Harness, fixture: *Fixture, count: usize) !void {
    if (fixture.passes % 2 == 1) try harness.frame(fixture);
    for (0..count) |_| {
        try harness.frame(fixture);
        try harness.frame(fixture);
    }
}

/// The physical rect of the visible widget showing exactly `text`.
pub fn rectOf(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !ui_lint.Rect {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.eql(u8, widget.text, text)) return widget.physical;
    }
    std.debug.print("@{d}: nothing visible shows \"{s}\"\n", .{ harness.scale, text });
    return error.NoSuchText;
}

/// Click the visible widget showing `text` in one frame's settle pass, the
/// way a person's click reaches the editor, and draw that frame's visible
/// pass. Returns the pass the click landed in.
fn click(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !usize {
    try frames(harness, fixture, 2);
    const rect = try rectOf(harness, fixture, text);
    if (fixture.passes % 2 == 1) try harness.frame(fixture);
    const landed = fixture.passes;
    try harness.open();
    try harness.moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.frame(fixture);
    return landed;
}

/// **Still**: over `passes`, the offset stops moving within `settle_passes`
/// passes and never turns back (every move is in one direction), and once it
/// stops it is the end of the content when the transcript follows.
fn expectStill(passes: []const chat_motion.Scroll, settle_passes: usize, following: bool, label: []const u8) !void {
    var last_move: usize = 0;
    var direction: f32 = 0;
    var turns: usize = 0;
    for (passes[1..], 1..) |pass, index| {
        const delta = pass.offset - passes[index - 1].offset;
        if (@abs(delta) < 0.01) continue;
        last_move = index;
        const sign: f32 = if (delta > 0) 1 else -1;
        if (direction != 0 and sign != direction) turns += 1;
        direction = sign;
    }
    const end = passes[passes.len - 1];
    const resting = !following or end.max - end.offset < 1.0;
    if (last_move > settle_passes or turns > 0 or !resting) {
        std.debug.print("{s}: the offset moved last at pass {d} (allowed {d}), turned back {d} times, rests {d:.2} short of the end\n", .{ label, last_move, settle_passes, turns, end.max - end.offset });
        for (passes, 0..) |pass, index| std.debug.print("  {d}: offset {d:.2} max {d:.2} viewport {d:.2}\n", .{ index, pass.offset, pass.max, pass.viewport });
        return error.TranscriptNotStill;
    }
}

/// The agent's `ask_person` on the session's bridge, on its own thread the
/// way the MCP server's connection task makes it while the CLI waits.
const AskCall = struct {
    agent: *session_mod.AgentSession,
    reply: ?[]u8 = null,
    /// The bridge answered (or refused) the call.
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *AskCall) void {
        defer self.done.store(true, .release);
        const handler = self.agent.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = ask_ops.card_tool_name, .input_json = card_input }) catch null;
    }
};

/// Ask on the bridge and pump the agent until an unanswered question card is
/// the newest entry, however long the bridge's thread takes, then draw the
/// frame that shows it; a call that ends without one fails. Nothing is drawn
/// while it waits: the scroll record holds `max_passes` passes, and a slow
/// thread must not use them up.
fn ask(harness: *harness_mod.Harness, fixture: *Fixture, call: *AskCall) !std.Thread {
    const thread = try std.Thread.spawn(.{}, AskCall.run, .{call});
    errdefer {
        fixture.agent.stop();
        switch (fixture.agent.host) {
            inline else => |host| host.pending.cancelAll(),
        }
        thread.join();
        if (call.reply) |reply| allocator.free(reply);
    }
    var patience: Patience = .start(std.testing.io, "the agent's question card");
    while (true) {
        const ended = call.done.load(.acquire);
        fixture.pane.pumpAgent();
        if (questionOpen(fixture)) break;
        if (ended) return error.NoQuestionCard;
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try frames(harness, fixture, 1);
    return thread;
}

/// The newest entry is a question card not yet submitted.
fn questionOpen(fixture: *const Fixture) bool {
    const count = fixture.pane.convo.count();
    if (count == 0) return false;
    return switch (fixture.pane.convo.entries.items[count - 1]) {
        .question => |question| !question.submitted,
        else => false,
    };
}

test "answering the agent's question card leaves the transcript still at its end, at every common interface scale" {
    for ([_]f32{ 1, 1.25, 1.5, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(12);
        try frames(&harness, fixture, 4);

        var call: AskCall = .{ .agent = fixture.agent };
        const thread = try ask(&harness, fixture, &call);
        var joined = false;
        defer if (!joined) {
            fixture.agent.stop();
            switch (fixture.agent.host) {
                inline else => |host| host.pending.cancelAll(),
            }
            thread.join();
            if (call.reply) |reply| allocator.free(reply);
        };
        try frames(&harness, fixture, 40);
        try expectStill(fixture.since(fixture.passes - 4), 0, true, "the card, before it is answered");

        _ = try click(&harness, fixture, "One level");
        try frames(&harness, fixture, 6);
        const submitted = try click(&harness, fixture, "Submit");
        thread.join();
        joined = true;
        if (call.reply) |reply| allocator.free(reply);
        try expect(fixture.pane.convo.entries.items[fixture.pane.convo.count() - 1] == .system);
        try frames(&harness, fixture, 60);
        var label: [64]u8 = undefined;
        // The card shrinks to its line over the normal duration (`chat_motion.Collapse`).
        try expectStill(fixture.since(submitted), settle_budget, true, try std.fmt.bufPrint(&label, "answered @{d}", .{scale}));
    }
}

test "calls arriving frame after frame once a question is answered move the transcript only toward its end" {
    // An answered agent goes on working, and a loop over entities sends a
    // call or two every frame for seconds. A row that put the end somewhere
    // on its first pass and took it back on the next would shake the
    // transcript once per call.
    const stream_frames = 120;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(12);
        try frames(&harness, fixture, 4);
        var call: AskCall = .{ .agent = fixture.agent };
        const thread = try ask(&harness, fixture, &call);
        var joined = false;
        defer if (!joined) {
            fixture.agent.stop();
            switch (fixture.agent.host) {
                inline else => |host| host.pending.cancelAll(),
            }
            thread.join();
            if (call.reply) |reply| allocator.free(reply);
        };
        try frames(&harness, fixture, 40);
        _ = try click(&harness, fixture, "One level");
        try frames(&harness, fixture, 6);
        _ = try click(&harness, fixture, "Submit");
        thread.join();
        joined = true;
        if (call.reply) |reply| allocator.free(reply);
        // The card has shrunk to its line (`chat_motion.Collapse`).
        try frames(&harness, fixture, 30);
        const streaming = fixture.passes;
        const first_call = fixture.pane.convo.count();
        var ids: [stream_frames * 2][24]u8 = undefined;
        for (0..stream_frames) |frame| {
            for (0..2) |slot| {
                const index = frame * 2 + slot;
                const id = try std.fmt.bufPrint(&ids[index], "stream-{d}", .{index});
                try toolCall(fixture, alternate[index % 2], id, "{\"entity\":\"Coin\"}");
            }
            try frames(&harness, fixture, 1);
        }
        try frames(&harness, fixture, 60);
        try expectMeasuredOnce(fixture, first_call, "calls streaming after an answer");
        var label: [64]u8 = undefined;
        try expectStill(fixture.since(streaming), fixture.passes - streaming, true, try std.fmt.bufPrint(&label, "calls streaming after an answer @{d}", .{scale}));
    }
}

/// The record from `from` on must be still at the end: `expectStill` with the
/// label naming the case and the scale.
pub fn expectStillAt(fixture: *const Fixture, from: usize, settle_passes: usize, case: []const u8, scale: f32) !void {
    var label: [96]u8 = undefined;
    try expectStill(fixture.since(from), settle_passes, true, try std.fmt.bufPrint(&label, "{s} @{d}", .{ case, scale }));
}

/// A call to `name` and its answer, as Codex reports an `mcp_tool_call`.
fn toolCall(fixture: *Fixture, name: []const u8, id: []const u8, input: []const u8) !void {
    try fixture.pane.foldEventForTest(.{ .tool_use = .{ .id = id, .name = name, .input_json = input } });
    try fixture.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = id, .content = "ok", .is_error = false } });
}

/// Two tools taking turns: calls to one tool in a row fold into one card
/// (`chat_runs.zig`), and these scenarios are about cards arriving.
const alternate = [_][]const u8{ "zigame__spawn", "zigame__set_component" };

/// How many passes a case may take to come to rest: nothing in the chat
/// changes in one frame, so a reply revealed (at most `Reveal.window`, about
/// half a second) and the follow gliding after it (`Glide.duration`) take
/// about 0.7 s, 42 frames of two passes each.
pub const settle_budget = 90;

test "a second question card arriving after the first was answered leaves the transcript still at its end" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(12);
        try frames(&harness, fixture, 4);
        for (0..2) |round| {
            var call: AskCall = .{ .agent = fixture.agent };
            const thread = try ask(&harness, fixture, &call);
            var joined = false;
            defer if (!joined) {
                fixture.agent.stop();
                switch (fixture.agent.host) {
                    inline else => |host| host.pending.cancelAll(),
                }
                thread.join();
                if (call.reply) |reply| allocator.free(reply);
            };
            const arrived = fixture.passes;
            try frames(&harness, fixture, 30);
            try expectStillAt(fixture, arrived, settle_budget, if (round == 0) "the first card arriving" else "the second card arriving", scale);
            _ = try click(&harness, fixture, "One level");
            const submitted = try click(&harness, fixture, "Submit");
            thread.join();
            joined = true;
            if (call.reply) |reply| allocator.free(reply);
            try frames(&harness, fixture, 30);
            try expectStillAt(fixture, submitted, settle_budget, "answered", scale);
            // The agent works on: a tool call between the two questions.
            const worked = fixture.passes;
            try toolCall(fixture, "zigame__spawn", if (round == 0) "between-1" else "between-2", "{\"name\":\"Gem\"}");
            try frames(&harness, fixture, 30);
            try expectStillAt(fixture, worked, settle_budget, "answered, and the agent works on", scale);
        }
    }
}

test "the person's own words on a question card, answered, leave the transcript still at its end" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(12);
        try frames(&harness, fixture, 4);
        var call: AskCall = .{ .agent = fixture.agent };
        const thread = try ask(&harness, fixture, &call);
        var joined = false;
        defer if (!joined) {
            fixture.agent.stop();
            switch (fixture.agent.host) {
                inline else => |host| host.pending.cancelAll(),
            }
            thread.join();
            if (call.reply) |reply| allocator.free(reply);
        };
        try frames(&harness, fixture, 4);
        _ = try click(&harness, fixture, "Other\u{2026}");
        // Typed straight on: the field took the keyboard.
        try harness.open();
        try harness.typeText("five short rooms, each with a gem and a door to the next one");
        fixture.draw();
        try harness.close();
        try frames(&harness, fixture, 10);
        const typed = fixture.passes;
        try frames(&harness, fixture, 10);
        try expectStillAt(fixture, typed, settle_budget, "words typed on the card", scale);
        const submitted = try click(&harness, fixture, "Submit");
        thread.join();
        joined = true;
        if (call.reply) |reply| allocator.free(reply);
        try frames(&harness, fixture, 60);
        try expectStillAt(fixture, submitted, settle_budget, "own words, answered", scale);
    }
}

test "a reply streaming in word by word keeps the transcript at its end, never jumping back" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(10);
        try frames(&harness, fixture, 4);
        const started = fixture.passes;
        const words = [_][]const u8{ "The ", "fox ", "now ", "hops ", "across ", "**five** ", "islands, ", "and ", "each ", "one ", "holds ", "four ", "gems ", "that ", "glow ", "when ", "it ", "comes ", "near.\n\n", "Next ", "I ", "add ", "a ", "door." };
        for (0..6) |_| for (words) |word| {
            try fixture.pane.foldEventForTest(.{ .text_delta = word });
            try frames(&harness, fixture, 1);
        };
        // While it grows, the offset only ever moves down (toward the end);
        // the follow glides after it, and rests there once the words stop.
        try expectStill(fixture.since(started), max_passes, false, "streaming");
        try fixture.pane.foldEventForTest(.{ .assistant_text = "" });
        const finished = fixture.passes;
        try frames(&harness, fixture, 60);
        try expectStillAt(fixture, finished, settle_budget, "streamed and finished", scale);
    }
}

test "a burst of fifty events in one frame leaves the transcript still at its end" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(6);
        try frames(&harness, fixture, 4);
        const burst = fixture.passes;
        var ids: [25][16]u8 = undefined;
        for (0..25) |index| {
            const id = try std.fmt.bufPrint(&ids[index], "burst-{d}", .{index});
            try toolCall(fixture, alternate[index % 2], id, "{\"name\":\"Coin\"}");
        }
        try fixture.pane.foldEventForTest(.{ .assistant_text = "Placed twenty-five coins along the path; each one is reachable from the island before it." });
        try frames(&harness, fixture, 60);
        try expectMeasuredOnce(fixture, 0, "a burst of events");
        try expectStillAt(fixture, burst, settle_budget, "a burst of events", scale);
    }
}

test "a picture arriving in a tool's answer leaves the transcript still at its end" {
    const png = @import("../image/png.zig");
    var rgba: [96 * 64 * 4]u8 = @splat(180);
    const file = try png.encodeRgba(allocator, 96, 64, &rgba);
    defer allocator.free(file);
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(10);
        try frames(&harness, fixture, 4);
        const arrived = fixture.passes;
        try fixture.pane.foldEventForTest(.{ .tool_use = .{ .id = "shot", .name = "zigame__screenshot", .input_json = "{}" } });
        try fixture.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = "shot", .content = "saved .zigame/shot.png", .is_error = false, .image = file } });
        try frames(&harness, fixture, 60);
        try expectStillAt(fixture, arrived, settle_budget, "a picture arriving", scale);
    }
}

test "a row that arrives in the transcript fades in" {
    var harness = try harness_mod.openShared(allocator, 640, 800);
    defer harness.deinit();
    harness.motion = true;
    harness.drawn = true;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.pane.convo.appendUser("Make a small platformer.");
    try frames(&harness, fixture, 4);
    const arriving = "A fox hops over the islands.";
    try fixture.pane.convo.appendUser(arriving);
    // The design system's `normal` is 12 frames, of two passes each.
    var pictures: [30][]u8 = undefined;
    try harness.film(allocator, fixture, &pictures);
    defer for (pictures) |pixels| allocator.free(pixels);
    try harness.expectFadesIn(&pictures, try rectOf(&harness, fixture, arriving));
}

test "a person scrolled up to read is never pulled down by new entries" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(14);
        try frames(&harness, fixture, 6);
        // Three notches up, in a settle pass, over the transcript.
        if (fixture.passes % 2 == 1) try harness.frame(fixture);
        try harness.open();
        try harness.moveToTag(chat_pane.messages_tag);
        try harness.wheel(240);
        fixture.draw();
        try harness.close();
        try frames(&harness, fixture, 30);
        const reading = fixture.passes;
        const left_at = fixture.pane.motion.scroll.offset;
        try expect(fixture.pane.motion.scroll.max - left_at > 100);
        var ids: [8][16]u8 = undefined;
        for (0..8) |index| {
            try toolCall(fixture, alternate[index % 2], try std.fmt.bufPrint(&ids[index], "late-{d}", .{index}), "{\"name\":\"Coin\"}");
            try fixture.pane.foldEventForTest(.{ .text_delta = "More words arrive below the place being read. " });
            try frames(&harness, fixture, 3);
        }
        for (fixture.since(reading)) |pass| {
            if (@abs(pass.offset - left_at) > 0.01) {
                std.debug.print("@{d}: the reader was moved from {d:.2} to {d:.2}\n", .{ scale, left_at, pass.offset });
                return error.ReaderMoved;
            }
        }
    }
}

/// Tab until the keyboard is on something in the transcript.
fn tabIntoTranscript(harness: *harness_mod.Harness, fixture: *Fixture) !void {
    for (0..40) |_| {
        try harness.open();
        try harness.pressKey(.tab);
        fixture.draw();
        try harness.close();
        try frames(harness, fixture, 1);
        if (fixture.pane.keyboard_in_transcript) return;
    }
    return error.KeyboardNeverInTranscript;
}

/// How far the transcript is from its end, logical px; an error when it all fits.
fn fromEnd(fixture: *const Fixture) !f32 {
    const scroll = fixture.pane.motion.scroll;
    if (scroll.max < 40) return error.NothingToScroll;
    return scroll.max - scroll.offset;
}

test "a chat that opens where the keyboard already is opens at its end and follows it, until a key moves the keyboard" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.scale = scale;
        const request: agent_mod.Event = .{ .permission_request = .{ .id = "req-1", .tool_name = "Write", .input_json = "{\"file_path\":\"run.sh\",\"content\":\"echo coins\"}", .suggestions_json = "[]" } };
        {
            const last = try Fixture.init();
            defer last.deinit();
            try last.fillTurn(14);
            try last.pane.foldEventForTest(request);
            try frames(&harness, last, 6);
            try tabIntoTranscript(&harness, last);
        }
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(14);
        try fixture.pane.foldEventForTest(request);
        try frames(&harness, fixture, 6);
        try expect(fixture.pane.keyboard_in_transcript);
        try expect(try fromEnd(fixture) < 2);
        try toolCall(fixture, alternate[0], "news-1", "{\"name\":\"Coin\"}");
        try fixture.pane.foldEventForTest(.{ .text_delta = "The first coin is in place, and the next one goes over the gap." });
        try frames(&harness, fixture, 4);
        try expect(try fromEnd(fixture) < 2);
        // The person's own Tab: now they read, and news leaves them there.
        try tabIntoTranscript(&harness, fixture);
        try frames(&harness, fixture, 4);
        const reading = fixture.pane.motion.scroll.offset;
        try toolCall(fixture, alternate[1], "news-2", "{\"name\":\"Coin\"}");
        try fixture.pane.foldEventForTest(.{ .text_delta = "The second coin is in place too, and the path is walked once more from the start to be sure." });
        try frames(&harness, fixture, 60);
        try expect(@abs(fixture.pane.motion.scroll.offset - reading) < 1);
        try expect(try fromEnd(fixture) > 10);
    }
}

test "the pane resized and the interface scale changed mid-stream leave the transcript at its end" {
    var harness = try harness_mod.openShared(allocator, 900, 1100);
    defer harness.deinit();
    harness.motion = true;
    harness.scale = 1.75;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.size = .{ .w = 420, .h = 560 };
    try fixture.fillTurn(12);
    try frames(&harness, fixture, 4);
    const sizes = [_]dvui.Size{ .{ .w = 360, .h = 520 }, .{ .w = 480, .h = 600 }, .{ .w = 400, .h = 420 } };
    for (sizes, 0..) |size, index| {
        try fixture.pane.foldEventForTest(.{ .text_delta = "Words keep arriving while the window changes size around them. " });
        fixture.size = size;
        const resized = fixture.passes;
        for (0..30) |_| {
            try fixture.pane.foldEventForTest(.{ .text_delta = "more " });
            try frames(&harness, fixture, 1);
        }
        // The words pause: the follow, gliding after them, reaches the end.
        try frames(&harness, fixture, 40);
        try expectStill(fixture.since(resized + 8), max_passes, true, if (index == 0) "narrower" else if (index == 1) "wider" else "shorter");
    }
    harness.scale = 1.0;
    const rescaled = fixture.passes;
    try frames(&harness, fixture, 60);
    // Every row takes its height at the new scale over the first two frames, and
    // the end is where they put it: at it on every pass, and still once they have.
    for (fixture.since(rescaled)) |pass| try expect(pass.max - pass.offset < 2);
    try expectStillAt(fixture, rescaled + 4, settle_budget, "the scale changed", 1.0);
}

test "opening and closing a thinking card leaves a following transcript at its end" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(10);
        try fixture.pane.foldEventForTest(.{ .thinking = .{ .id = "r1", .text = "**Placing the gems**\n\nEach island needs a gem the fox can reach from the one before it, so the jump arcs decide where they go. The third island is higher than the others, so its gem sits on the near edge." } });
        try frames(&harness, fixture, 6);
        for (0..2) |_| {
            if (fixture.passes % 2 == 1) try harness.frame(fixture);
            const toggled = fixture.passes;
            try harness.open();
            try harness.moveToTag(chat_pane.thinking_tag);
            try harness.press();
            try harness.release();
            fixture.draw();
            try harness.close();
            try frames(&harness, fixture, 60);
            try expectStillAt(fixture, toggled, settle_budget, "the thinking card toggled", scale);
        }
    }
}

test "a maximised transcript and an empty chat hold still" {
    var harness = try harness_mod.openShared(allocator, 2560, 1600);
    defer harness.deinit();
    harness.motion = true;
    harness.scale = 1.75;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    // Empty: nothing to scroll, the offset stays 0.
    try frames(&harness, fixture, 10);
    for (fixture.since(0)) |pass| try expect(pass.offset == 0);
    try fixture.fillTurn(30);
    const filled = fixture.passes;
    try frames(&harness, fixture, 60);
    try expectMeasuredOnce(fixture, 0, "a maximised transcript");
    try expectStillAt(fixture, filled, settle_budget, "a maximised transcript filled", 1.75);
}

test "a turn ending, and a long draft growing the composer, leave the transcript at its end" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(12);
        try frames(&harness, fixture, 4);
        try fixture.pane.foldEventForTest(.{ .assistant_text = "Done: the fox collects every gem, and the level ends at the door." });
        try fixture.pane.foldEventForTest(.{ .result = .{ .ok = true, .text = "Done", .num_turns = 3, .cost_usd = 0, .duration_ms = 42_000, .session_id = "scroll-test" } });
        const ended = fixture.passes;
        try frames(&harness, fixture, 60);
        try expectStillAt(fixture, ended, settle_budget, "the turn ended", scale);
        // A long draft: the composer grows a line at a time.
        if (fixture.passes % 2 == 1) try harness.frame(fixture);
        try harness.open();
        try harness.moveToTag(chat_pane.composer_tag);
        try harness.press();
        try harness.release();
        fixture.draw();
        try harness.close();
        const drafting = fixture.passes;
        for (0..12) |_| {
            try harness.open();
            try harness.typeText("and then make the third island a little higher than the second one ");
            fixture.draw();
            try harness.close();
            try frames(&harness, fixture, 2);
        }
        try frames(&harness, fixture, 30);
        try expectStill(fixture.since(drafting), max_passes, true, "a long draft");
    }
}

/// No entry measured taller on a pass than it settles at: a row that does
/// moves everything under it (and the end the transcript follows) back up. A
/// row may grow (a reply revealed, a picture loaded): the end moves on.
fn expectMeasuredOnce(fixture: *const Fixture, first_entry: usize, label: []const u8) !void {
    var changed: usize = 0;
    for (fixture.pane.transcript_heights.slice(), 0..) |height, index| {
        if (index < first_entry) continue;
        if (index >= fixture.first_heights.len) break;
        const first = fixture.first_heights[index];
        if (height > first - 0.01) continue;
        changed += 1;
        std.debug.print("{s}: entry {d} ({s}) measured {d:.2} first, {d:.2} now\n", .{ label, index, @tagName(fixture.pane.convo.entries.items[index]), first, height });
    }
    if (changed > 0) return error.RowMeasuredTwice;
}

/// Whether a visible widget's text holds `needle`.
fn shows(harness: *harness_mod.Harness, fixture: *Fixture, needle: []const u8) !bool {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.indexOf(u8, widget.text, needle) != null) return true;
    }
    return false;
}

/// How many frames the offset took to reach the end, from pass `from`: the
/// distinct offsets on the way, and whether it ever turned back.
pub const Approach = struct { steps: usize, reached: bool };

pub fn approach(fixture: *const Fixture, from: usize) Approach {
    const passes = fixture.since(from);
    var steps: usize = 0;
    for (passes[1..], 1..) |pass, index| {
        if (@abs(pass.offset - passes[index - 1].offset) >= 0.01) steps += 1;
    }
    const end = passes[passes.len - 1];
    return .{ .steps = steps, .reached = end.max - end.offset < 1.0 };
}

test "the follow glides to a new end over several frames instead of jumping" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(12);
        try frames(&harness, fixture, 30);
        const grown = fixture.passes;
        try fixture.pane.foldEventForTest(.{ .assistant_text = "Placed the door at the end of the last island; the fox reaches it after the twentieth gem, and the level ends there." });
        // The reply arrived whole (Codex): its words are revealed over frames.
        try frames(&harness, fixture, 2);
        const reply = fixture.pane.convo.count() - 1;
        try expect(fixture.pane.motion.reveal.revealing(reply));
        try frames(&harness, fixture, 58);
        try expect(!fixture.pane.motion.reveal.revealing(reply));
        try expectStillAt(fixture, grown, settle_budget, "a reply arriving", scale);
        const moved = approach(fixture, grown);
        if (moved.steps < 4 or !moved.reached) {
            std.debug.print("@{d}: the end was reached in {d} step(s) (reached: {})\n", .{ scale, moved.steps, moved.reached });
            for (fixture.since(grown), 0..) |pass, index| std.debug.print("  {d}: offset {d:.2} max {d:.2}\n", .{ index, pass.offset, pass.max });
            return error.FollowJumped;
        }
    }
}

test "a person reading above new entries is offered a jump to them, which glides there" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.drawn = std.c.getenv("ZIGAME_CHAT_SHOTS") != null;
        harness.motion = true;
        harness.scale = scale;
        const fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.fillTurn(14);
        try frames(&harness, fixture, 30);
        try expect(!try shows(&harness, fixture, "New messages"));
        if (fixture.passes % 2 == 1) try harness.frame(fixture);
        try harness.open();
        try harness.moveToTag(chat_pane.messages_tag);
        try harness.wheel(240);
        fixture.draw();
        try harness.close();
        try frames(&harness, fixture, 30);
        if (fixture.pane.stick_to_bottom) return error.WheelDidNotUnstick;
        try toolCall(fixture, "zigame__spawn", "new-1", "{\"name\":\"Door\"}");
        try fixture.pane.foldEventForTest(.{ .assistant_text = "The door is in place." });
        try frames(&harness, fixture, 30);
        if (!try shows(&harness, fixture, "New messages")) {
            std.debug.print("@{d}: no \"New messages\" under a transcript read above new entries\n", .{scale});
            return error.NoNewMessagesPill;
        }
        try look(&harness, fixture, "new-messages");
        const clicked = try click(&harness, fixture, "New messages");
        try frames(&harness, fixture, 60);
        try expectStillAt(fixture, clicked, settle_budget, "taken to the new messages", scale);
        const moved = approach(fixture, clicked);
        try expect(moved.reached and moved.steps >= 4);
        try expect(!try shows(&harness, fixture, "New messages"));
    }
}

test "a turn says what it is doing from send to its end: thinking, running a tool, waiting, then nothing" {
    var harness = try harness_mod.openShared(allocator, 640, 1000);
    defer harness.deinit();
    harness.drawn = std.c.getenv("ZIGAME_CHAT_SHOTS") != null;
    harness.motion = true;
    harness.scale = 1.75;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.fillTurn(4);
    try frames(&harness, fixture, 20);
    try look(&harness, fixture, "thinking");
    if (!try shows(&harness, fixture, "Thinking\u{2026}")) {
        std.debug.print("a turn in flight shows no \"Thinking…\"\n", .{});
        return error.NoActivityLine;
    }
    try fixture.pane.foldEventForTest(.{ .tool_use = .{ .id = "tests-1", .name = "zigame__run_tests", .input_json = "{}" } });
    try frames(&harness, fixture, 4);
    try expect(try shows(&harness, fixture, "Running run_tests\u{2026}"));
    try look(&harness, fixture, "running");
    try fixture.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = "tests-1", .content = "ok", .is_error = false } });
    var call: AskCall = .{ .agent = fixture.agent };
    const thread = try ask(&harness, fixture, &call);
    var joined = false;
    defer if (!joined) {
        fixture.agent.stop();
        switch (fixture.agent.host) {
            inline else => |host| host.pending.cancelAll(),
        }
        thread.join();
        if (call.reply) |reply| allocator.free(reply);
    };
    try frames(&harness, fixture, 4);
    const waiting = try shows(&harness, fixture, "Waiting for your answer");
    try look(&harness, fixture, "waiting");
    _ = try click(&harness, fixture, "One level");
    _ = try click(&harness, fixture, "Submit");
    thread.join();
    joined = true;
    if (call.reply) |reply| allocator.free(reply);
    try expect(waiting);
    try fixture.pane.foldEventForTest(.{ .result = .{ .ok = true, .text = "Done", .num_turns = 2, .cost_usd = 0, .duration_ms = 9_000, .session_id = "activity-test" } });
    try frames(&harness, fixture, 30);
    try expect(!try shows(&harness, fixture, "Thinking\u{2026}"));
    try expect(!try shows(&harness, fixture, "Running"));
    // A still chat asks for no frame of its own.
    try expect(!fixture.pane.motion.animating(fixture.pane.isBusy()));
}

test "five hundred calls to one tool in a row are one card that grows in place, and a different tool starts another" {
    var harness = try harness_mod.openShared(allocator, 640, 1000);
    defer harness.deinit();
    harness.drawn = std.c.getenv("ZIGAME_CHAT_SHOTS") != null;
    harness.motion = true;
    harness.scale = 1.75;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.fillTurn(10);
    try frames(&harness, fixture, 20);
    var id_buffer: [24]u8 = undefined;
    var input_buffer: [64]u8 = undefined;
    var drawn_at_50: usize = 0;
    var widgets_at_50: usize = 0;
    var growing: usize = 0;
    for (0..500) |index| {
        const id = try std.fmt.bufPrint(&id_buffer, "set-{d}", .{index});
        const input = try std.fmt.bufPrint(&input_buffer, "{{\"entity\":{d},\"component\":\"Transform\"}}", .{index % 140});
        try toolCall(fixture, "zigame__set_component", id, input);
        if (index % 10 == 0) try frames(&harness, fixture, 1);
        if (index == 49) {
            try frames(&harness, fixture, 30);
            drawn_at_50 = fixture.pane.transcript_drawn;
            widgets_at_50 = try widgetCount(&harness, fixture);
            growing = fixture.passes;
        }
    }
    try frames(&harness, fixture, 30);
    // The card grew in place: nothing under the person moved.
    try expectStill(fixture.since(growing), 0, true, "a run growing");
    if (!try shows(&harness, fixture, "set_component \u{d7}500")) {
        std.debug.print("no one card says \"set_component ×500\"\n", .{});
        return error.RunNotFolded;
    }
    try expect(try shows(&harness, fixture, "140 entities"));
    try look(&harness, fixture, "run-folded");
    // The frame costs what it did at fifty.
    try expectEqual(drawn_at_50, fixture.pane.transcript_drawn);
    try expectEqual(widgets_at_50, try widgetCount(&harness, fixture));
    // Another tool between starts a new card, and the calls after it another.
    try toolCall(fixture, "zigame__get_entity", "get-1", "{\"entity\":3}");
    for (0..3) |index| try toolCall(fixture, "zigame__set_component", try std.fmt.bufPrint(&id_buffer, "after-{d}", .{index}), "{\"entity\":4}");
    try frames(&harness, fixture, 30);
    try expect(try shows(&harness, fixture, "set_component \u{d7}500"));
    try expect(try shows(&harness, fixture, "get_entity"));
    try expect(try shows(&harness, fixture, "set_component \u{d7}3"));
    try look(&harness, fixture, "runs");
}

/// The widgets one pass of the pane lays out.
fn widgetCount(harness: *harness_mod.Harness, fixture: *Fixture) !usize {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    return lint.dump.frame.widgets.len;
}

/// **The pane at a moment a person looks at**: the layout lint finds nothing
/// in it (every finding printed), so the line, the bar, the button and a
/// folded run are held to the editor's rules while they show.
fn look(harness: *harness_mod.Harness, fixture: *Fixture, name: []const u8) !void {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("{s}@{d}: {s}:{d} {s}: {s}\n", .{ name, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len);
    try maybeShot(harness, name);
}

/// **`ZIGAME_CHAT_SHOTS=<folder>`**: write the pane as a PNG at the named
/// moments (`<name>@<scale>.png`), for a person to look at the line, the bar,
/// the pill and a folded run. Off by default: a normal run writes nothing.
fn maybeShot(harness: *harness_mod.Harness, name: []const u8) !void {
    const folder = std.c.getenv("ZIGAME_CHAT_SHOTS") orelse return;
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
    try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
}
