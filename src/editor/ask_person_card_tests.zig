//! **The agent's question on the card, under Codex**.
//! Codex has no `AskUserQuestion` of its own,
//! so it asks through the engine's `ask_person`: a `tools/call` over HTTP to the
//! editor's real MCP server, which hands the questions to the session's approve
//! bridge, which raises the SAME question card a Claude Code question does. The
//! person answers with real clicks at 1.0 and 1.75 — each question's own
//! "Other…" with their words typed under it, options beside them, Submit — and
//! the call answers with each question's words on THAT question. Nothing is
//! spawned: Codex runs one process per turn, and a question needs none.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");
const headless = @import("../gpu/headless.zig");
const Patience = @import("../harness/patience.zig").Patience;
const mcp = struct {
    const Server = @import("../mcp/server.zig").Server;
    const StubOps = @import("../mcp/stub_ops.zig").StubOps;
};
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A live chat pane over a real Codex `AgentSession` (the fake discovery finds
/// only Codex).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "empty", "Asked", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |one, index| discoveries[index] = .{
            .provider = one,
            .executable = if (one == .codex) try allocator.dupe(u8, "C:/fake/zigame-ask-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(one),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .codex }, discoveries);
        errdefer agent.destroy();
        return .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.ctx.text_input_active = false;
        self.pane.draw(&self.ctx);
    }
};

/// What the agent asks: the journey's first two questions.
const arguments =
    \\{"questions":[
    \\ {"question":"How long should the game be?","header":"Scope","options":[
    \\   {"label":"Three short levels","description":"About five minutes, with a level select","recommended":true},
    \\   {"label":"One level","description":"A single two-minute run"}]},
    \\ {"question":"Which look?","header":"Art style","multi_select":true,"options":[
    \\   {"label":"Low-poly","description":"Flat colours, clean shapes"},
    \\   {"label":"Toon, with outlines","description":"Cel shading and inked edges"},
    \\   {"label":"Pixel art","description":"A low resolution, crisp pixels"}]}]}
;

/// Codex's MCP client, played on its own thread: POSTs `ask_person` to the
/// editor's server and waits, as Codex does, for the person.
const AskCall = struct {
    port: u16,
    reply: ?[]u8 = null,
    failure: ?anyerror = null,
    /// The call has its answer, or failed.
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *AskCall) void {
        defer self.done.store(true, .release);
        self.post() catch |err| {
            self.failure = err;
        };
    }

    fn post(self: *AskCall) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{{\"name\":\"" ++ ask_ops.tool_name ++ "\",\"arguments\":{s}}}}}", .{arguments});
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{self.port});
        var client: std.http.Client = .{ .allocator = arena, .io = std.testing.io };
        defer client.deinit();
        var response: std.Io.Writer.Allocating = .init(arena);
        _ = try client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .keep_alive = false,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
            .response_writer = &response.writer,
        });
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, response.written(), .{});
        const text = parsed.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        self.reply = try allocator.dupe(u8, text);
    }
};

fn dumpText(harness: *harness_mod.Harness, fixture: *Fixture) ![]u8 {
    try harness.settle(fixture, 4);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try harness.dumpUi(fixture, &out.writer, .tree);
    return out.toOwnedSlice();
}

/// Click the visible widget showing exactly `text` (the design system's
/// option rows, text box and Submit carry no tag of their own).
fn clickText(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !void {
    try clickTextAt(harness, fixture, text, 0);
}

/// Click the `occurrence`-th (from 0, in drawing order) visible widget showing
/// exactly `text` — every question has an "Other…" of its own.
fn clickTextAt(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8, occurrence: usize) !void {
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var found: ?ui_lint.Rect = null;
    var seen: usize = 0;
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.eql(u8, widget.text, text)) continue;
        if (seen == occurrence) found = widget.physical;
        seen += 1;
    }
    const rect = found orelse {
        std.debug.print("@{d}: nothing shows \"{s}\" (occurrence {d} of {d})\n", .{ harness.scale, text, occurrence, seen });
        return error.NoSuchText;
    };
    try harness.clickAt(fixture, rect.x + rect.w / 2, rect.y + rect.h / 2);
    try harness.settle(fixture, 2);
}

/// The label every question's own-words choice shows.
const ds_other_label = "Other\u{2026}";

/// Type `words` into the field that holds the keyboard (a question's Other
/// field, the frame after Other was chosen).
fn typeWords(harness: *harness_mod.Harness, fixture: *Fixture, words: []const u8) !void {
    try harness.open();
    try harness.typeText(words);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

/// The last frame the harness drew, as `.zig-cache/ui-review/<name>`.
fn writeReview(harness: *harness_mod.Harness, name: []const u8) !void {
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/{s}", .{name}));
}

test "a Codex session's ask_person is the question card, and the person's clicks and own words answer the call" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1400);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        // The editor's MCP server with the session's bridge and gate, wired
        // the way game.runEditorWith wires them.
        const stub = try mcp.StubOps.create(allocator, std.testing.io);
        defer stub.destroy();
        const server = try mcp.Server.start(allocator, .{
            .port = 0,
            .io = std.testing.io,
            .approve = fixture.agent.approveHandler(),
            .gate = fixture.agent.toolGate(),
        }, stub.ops());
        defer server.stop();
        const url = try server.url(allocator);
        defer allocator.free(url);
        try fixture.agent.setMcpUrl(url);
        try fixture.agent.spawn();
        try expect(fixture.agent.capabilities().supports_questions);

        var call: AskCall = .{ .port = server.port() };
        const thread = try std.Thread.spawn(.{}, AskCall.run, .{&call});
        // Declared before the join below, so it runs AFTER it: a failed test's
        // join still lets the call write its reply, which must not leak.
        defer if (call.reply) |reply| allocator.free(reply);
        var joined = false;
        defer if (!joined) {
            // Never leave the call waiting ten minutes on a failed test.
            fixture.agent.stop();
            switch (fixture.agent.host) {
                inline else => |host| host.pending.cancelAll(),
            }
            thread.join();
        };

        // HTTP -> ask_person -> the approve bridge -> CodexHost -> the frame
        // loop's poll: a question card, not an approval card, however long
        // that takes, or the call's end without one.
        var patience: Patience = .start(std.testing.io, "ask_person's question card");
        while (true) {
            const ended = call.done.load(.acquire);
            fixture.pane.pumpAgent();
            const count = fixture.pane.convo.count();
            if (count > 0) switch (fixture.pane.convo.entries.items[count - 1]) {
                .question => |question| if (!question.submitted) break,
                .approval => return error.ApprovalCardInsteadOfQuestion,
                else => {},
            };
            if (ended) {
                thread.join();
                joined = true;
                if (call.failure) |err| return err;
                return error.AnsweredWithoutACard;
            }
            _ = patience.due();
            std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
        }
        const tree = try dumpText(&harness, &fixture);
        defer allocator.free(tree);
        for ([_][]const u8{ "How long should the game be?", "Scope", "Three short levels" ++ ask_ops.recommended_suffix, "About five minutes, with a level select", "Which look?", "Art style", "Toon, with outlines" }) |shown| {
            if (std.mem.indexOf(u8, tree, shown) == null) {
                std.debug.print("@{d}: the card does not show \"{s}\"\n", .{ scale, shown });
                return error.CardMissingText;
            }
        }

        // The person's answer: the first question in their own words alone
        // (its "Other…" clears the option picked before it), the second two
        // looks AND a line of their own under ITS "Other…". Choosing Other
        // hands its field the keyboard: the words are typed straight on.
        try clickText(&harness, &fixture, "One level");
        try clickTextAt(&harness, &fixture, ds_other_label, 0);
        try typeWords(&harness, &fixture, "five short rooms");
        try clickText(&harness, &fixture, "Low-poly");
        try clickText(&harness, &fixture, "Toon, with outlines");
        try clickTextAt(&harness, &fixture, ds_other_label, 1);
        try typeWords(&harness, &fixture, "warm colours like a picture book");

        // The card sits on the editor's layout rules at desktop and 175 %.
        {
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| {
                std.debug.print("question card @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            }
            try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
        }
        try writeReview(&harness, if (scale == 1) "ask-person-card-100.png" else "ask-person-card-175.png");

        try clickText(&harness, &fixture, "Submit");
        thread.join();
        joined = true;
        if (call.failure) |err| return err;
        const reply = call.reply.?;
        // What the agent reads: each choice, and each question's own words
        // with THAT question — never dropped, never moved to another.
        for ([_][]const u8{
            ask_ops.answered_lead,
            "1. [Scope] How long should the game be? -> in their own words: \"five short rooms\"\n",
            "2. [Art style] Which look? -> Low-poly, Toon, with outlines; in their own words: \"warm colours like a picture book\"",
            "DESIGN.md",
        }) |said| {
            if (std.mem.indexOf(u8, reply, said) == null) {
                std.debug.print("@{d}: the answer does not say \"{s}\":\n{s}\n", .{ scale, said, reply });
                return error.AnswerMissing;
            }
        }
        // The card becomes a note saying what was answered, words included.
        const after = try dumpText(&harness, &fixture);
        defer allocator.free(after);
        if (std.mem.indexOf(u8, after, "Answered — Scope: \"five short rooms\" — Art style: Low-poly, Toon, with outlines; \"warm colours like a picture book\"") == null) {
            std.debug.print("@{d}: no answered note in:\n{s}\n", .{ scale, after });
            return error.NoAnsweredNote;
        }
    }
}
