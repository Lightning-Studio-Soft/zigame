//! Agent parity through the real chat pane ("Agent
//! parity"): what each CLI shows a person must not
//! depend on which CLI it is. Google's two, Gemini CLI and Antigravity CLI,
//! are offered last, and neither is ever picked by itself ahead of the others.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const Patience = @import("../harness/patience.zig").Patience;
const mcp = struct {
    const Server = @import("../mcp/server.zig").Server;
    const StubOps = @import("../mcp/stub_ops.zig").StubOps;
};
const allocator = std.testing.allocator;

/// A live chat pane over a real `AgentSession`. `installed` decides which
/// CLIs the fake discovery found; nothing is ever spawned.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    pub fn init(installed: []const agent_mod.Provider, provider: ?agent_mod.Provider) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "empty", "Agent parity", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |one, index| {
            var present = false;
            for (installed) |wanted| {
                if (wanted == one) present = true;
            }
            discoveries[index] = .{
                .provider = one,
                .executable = if (present) try allocator.dupe(u8, "C:/fake/zigame-parity-test.exe") else null,
                .version = null,
                .install_hint = agent_mod.discover.installHint(one),
            };
        }
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = provider }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        return .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
    }

    pub fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
    }
};

/// A real `codex exec --json` capture from codex-cli 0.155 (a scripted model:):
/// two reasoning items and a plan that is
/// updated once.
const plan_turn = @embedFile("../agent/fixtures/codex_plan_turn.jsonl");

/// Opens the Codex session (no process: Codex runs one per turn) and plays a
/// capture through its host as if the turn had printed it, then lets the pane
/// fold what the host parsed.
fn replay(fixture: *Fixture, capture: []const u8) !void {
    try fixture.agent.spawn();
    var lines = std.mem.splitScalar(u8, capture, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
        try fixture.agent.host.codex.injectStdoutLine(line);
    }
    fixture.pane.pumpAgent();
}

/// How often `needle` occurs in `haystack`.
pub fn occurrences(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

/// The pane's frame as the UI dump's indented tree (labels included).
pub fn dumpText(harness: *harness_mod.Harness, fixture: *Fixture) ![]u8 {
    fixture.pane.pumpAgent();
    try harness.settle(fixture, 4);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try harness.dumpUi(fixture, &out.writer, .tree);
    return out.toOwnedSlice();
}

test "the setup card lists Claude Code, Codex, Gemini and Antigravity in that order, and calls none of them untested" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&.{}, null);
    defer fixture.deinit();
    // The card is up (no CLI on this machine): "Show every agent".
    try fixture.pane.agent_card.apply(&fixture.pane, fixture.agent, .list);
    const tree = try dumpText(&harness, &fixture);
    defer allocator.free(tree);
    var last: usize = 0;
    for ([_][]const u8{ "Claude Code, by Anthropic: not installed", "Codex, by OpenAI: not installed", "Gemini CLI, by Google: not installed", "Antigravity CLI, by Google: not installed" }) |row| {
        const at = std.mem.indexOf(u8, tree, row) orelse {
            std.debug.print("the card does not list \"{s}\"\n", .{row});
            return error.NoRow;
        };
        try std.testing.expect(at > last);
        last = at;
    }
    try std.testing.expectEqual(@as(usize, 0), occurrences(tree, "ntested"));
}

test "Gemini's card says where its key goes, and has no button that cannot" {
    var harness = try harness_mod.openShared(allocator, 560, 1000);
    defer harness.deinit();
    var fixture = try Fixture.init(&.{.gemini}, .gemini);
    defer fixture.deinit();
    // What a sign-in error leaves, and what /login brings up: the same words.
    fixture.pane.signInAgain();
    const tree = try dumpText(&harness, &fixture);
    defer allocator.free(tree);
    for ([_][]const u8{ "Sign in to Gemini CLI", "GEMINI_API_KEY=", "run `gemini` once in a terminal", "Look again" }) |words| {
        if (std.mem.indexOf(u8, tree, words) != null) continue;
        std.debug.print("Gemini's card does not say \"{s}\"\n", .{words});
        return error.KeyNotSaid;
    }
    // No sign-in of its own that zigame could start. (The chat box's own button leads to
    // this card.)
    var lines = std.mem.splitScalar(u8, tree, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "agent_card.zig") == null) continue;
        errdefer std.debug.print("{s}\n", .{line});
        try std.testing.expect(std.mem.indexOf(u8, line, "\"Sign in\"") == null);
    }
    try std.testing.expect(fixture.pane.agent_card.sign_in == null);
    var lint = try harness.lintUi(&fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("gemini row: {s}:{d} {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
}

test "switching to Gemini turns Turbo mode off: a policy never judges a call by its summary" {
    var fixture = try Fixture.init(&.{ .claude, .codex, .gemini, .antigravity }, .claude);
    defer fixture.deinit();
    const switches = [_]struct { to: agent_mod.Provider, stays_on: bool }{
        .{ .to = .codex, .stays_on = true },
        // Its questions carry the call's exact arguments, as Codex's do.
        .{ .to = .antigravity, .stays_on = true },
        .{ .to = .gemini, .stays_on = false },
    };
    const loaded = try agent_mod.turbo.load(allocator, std.testing.io, null, agent_mod.turbo.safe_name);
    try fixture.agent.startTurbo(loaded.policy, null);
    for (switches) |change| {
        try fixture.pane.applyLive(fixture.agent, .{ .switch_provider = change.to });
        try std.testing.expectEqual(change.to, fixture.agent.provider);
        try std.testing.expectEqual(change.stays_on, fixture.agent.turboMode() != null);
        try std.testing.expectEqual(change.stays_on, fixture.agent.turbo_on.load(.acquire));
    }
    try std.testing.expectEqual(@as(usize, 1), notesSaying(&fixture, "Turbo mode off: Gemini CLI says what a call will do in a line of text"));
    // And below the chat: whoever switches the session, the policy goes.
    const again = try agent_mod.turbo.load(allocator, std.testing.io, null, agent_mod.turbo.safe_name);
    try fixture.agent.switchProvider(.claude);
    try fixture.agent.startTurbo(again.policy, null);
    try fixture.agent.switchProvider(.gemini);
    try std.testing.expect(fixture.agent.turboMode() == null);
}

/// The chat's newest line that is a note ("" when it is something else).
pub fn lastNote(fixture: *Fixture) []const u8 {
    const entries = fixture.pane.convo.entries.items;
    if (entries.len == 0) return "";
    return switch (entries[entries.len - 1]) {
        .system => |note| note.text,
        else => "",
    };
}

/// How many of the chat's notes say `words`.
pub fn notesSaying(fixture: *Fixture, words: []const u8) usize {
    var count: usize = 0;
    for (fixture.pane.convo.entries.items) |entry| switch (entry) {
        .system => |note| count += @intFromBool(std.mem.indexOf(u8, note.text, words) != null),
        else => {},
    };
    return count;
}

/// Starts the Gemini session with no process: what the host writes goes to
/// `wire`, and `geminiSays` is the CLI.
fn startGemini(fixture: *Fixture, wire: *std.Io.Writer.Allocating) !void {
    fixture.agent.host.gemini.options.wire = wire;
    fixture.agent.host.gemini.options.system_policies = "no-such-folder";
    try fixture.agent.spawn();
}

fn geminiSays(fixture: *Fixture, lines: []const []const u8) !void {
    for (lines) |line| {
        try fixture.agent.host.gemini.pushLine(line);
        fixture.pane.pumpAgent();
    }
}

const gemini_hello = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentInfo\":{\"name\":\"gemini-cli\",\"version\":\"0.73.0\"},\"agentCapabilities\":{\"loadSession\":true}}}";

test "a Gemini session is named like the others, never untested, and a later init with no model keeps the model name" {
    var fixture = try Fixture.init(&.{.gemini}, .gemini);
    defer fixture.deinit();
    var wire: std.Io.Writer.Allocating = .init(allocator);
    defer wire.deinit();
    try startGemini(&fixture, &wire);
    try geminiSays(&fixture, &.{ gemini_hello, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"one\",\"models\":{\"currentModelId\":\"auto\"}}}" });
    try std.testing.expectEqual(@as(usize, 1), notesSaying(&fixture, "Gemini CLI · MCP configured"));
    try std.testing.expectEqual(@as(usize, 0), notesSaying(&fixture, "ntested"));
    try std.testing.expectEqualStrings("auto", fixture.pane.model.?);
    // A start-up line with no model (Claude Code's answer before its
    // `system/init`, a resumed session) must not blank the name.
    try fixture.pane.foldEventForTest(.{ .init = .{ .session_id = "one", .model = "", .mcp_connected = false, .tool_count = 0 } });
    try std.testing.expectEqualStrings("auto", fixture.pane.model.?);
}

test "a conversation Gemini could not go on with starts over, and the chat says so" {
    var fixture = try Fixture.init(&.{.gemini}, .gemini);
    defer fixture.deinit();
    var wire: std.Io.Writer.Allocating = .init(allocator);
    defer wire.deinit();
    try fixture.agent.rememberSessionId("gone");
    try fixture.agent.saveState();
    try startGemini(&fixture, &wire);
    try geminiSays(&fixture, &.{
        gemini_hello,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32603,\"message\":\"Session not found\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"sessionId\":\"fresh\"}}",
    });
    try std.testing.expectEqualStrings("fresh", fixture.agent.session_id.?);
    try std.testing.expectEqual(@as(usize, 1), notesSaying(&fixture, "the saved session could not be resumed; started a fresh one"));
    // One process all along: nothing was started a second time.
    try std.testing.expectEqual(@as(u32, 1), fixture.agent.spawns);
}

test "a CLI that says why it ended is quoted, brings the sign-in up, and is not started again" {
    var fixture = try Fixture.init(&.{.gemini}, .gemini);
    defer fixture.deinit();
    var wire: std.Io.Writer.Allocating = .init(allocator);
    defer wire.deinit();
    try fixture.agent.rememberSessionId("kept");
    try fixture.agent.saveState();
    try startGemini(&fixture, &wire);
    try geminiSays(&fixture, &.{
        gemini_hello,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000,\"message\":\"Gemini API key is missing or not configured.\"}}",
    });
    fixture.pane.pumpAgent();
    try std.testing.expectEqual(@as(usize, 1), notesSaying(&fixture, "Gemini CLI is not signed in."));
    try std.testing.expectEqual(@as(usize, 0), notesSaying(&fixture, "agent exited"));
    try std.testing.expect(fixture.pane.auth_error);
    try std.testing.expectEqual(@as(u32, 1), fixture.agent.spawns);
    try std.testing.expectEqualStrings("kept", fixture.agent.session_id.?);
}

test "Turbo mode stays off under Gemini, and says why" {
    var fixture = try Fixture.init(&.{.gemini}, .gemini);
    defer fixture.deinit();
    const loaded = try agent_mod.turbo.load(allocator, std.testing.io, null, agent_mod.turbo.safe_name);
    // Its prompts carry a line of text, not the call's arguments.
    if (fixture.agent.startTurbo(loaded.policy, null)) |_| return error.TurboStarted else |err| try std.testing.expectEqualStrings("InexactCalls", @errorName(err));
    try std.testing.expect(fixture.agent.turboMode() == null);
}

test "a sentence that says which agent CLIs can do something names every one that can, and no other" {
    const reasons = @import("permissions_turbo.zig");
    for (agent_mod.api.offered_providers) |provider| {
        const caps = agent_mod.capabilitiesOf(provider);
        const name = if (provider == .codex) "Codex" else caps.display_name;
        for ([_]struct { can: bool, words: []const u8 }{
            .{ .can = caps.approvals_via_mcp, .words = reasons.no_bridge_reason },
            .{ .can = caps.exact_calls, .words = reasons.inexact_reason },
            .{ .can = caps.exact_calls and !caps.reports_cost, .words = agent_mod.turbo.no_money_clis },
        }) |sentence| {
            if ((std.mem.indexOf(u8, sentence.words, name) != null) == sentence.can) continue;
            std.debug.print("{s} {s}: \"{s}\"\n", .{ name, if (sentence.can) "is missing" else "cannot", sentence.words });
            return error.WrongList;
        }
    }
}

test "the setup card says, per CLI, how it asks for approval" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 560, 900);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        var fixture = try Fixture.init(&.{}, null);
        defer fixture.deinit();
        // Every offered CLI asks on the same card (Claude through
        // --permission-prompt-tool, Codex through its PermissionRequest hook,
        // Google's two through their host).
        for (agent_mod.api.offered_providers) |provider| {
            fixture.pane.pumpAgent();
            try fixture.pane.agent_card.apply(&fixture.pane, fixture.agent, .{ .pick = provider });
            const tree = try dumpText(&harness, &fixture);
            defer allocator.free(tree);
            errdefer std.debug.print("{s} @{d}\n", .{ @tagName(provider), scale });
            try std.testing.expectEqual(1, occurrences(tree, session_mod.approvals_via_card_sentence));
            // Whoever reads this has no agent yet, so no line takes "CLI" for known: it stands in a name only.
            try std.testing.expectEqual(occurrences(tree, "Gemini CLI") + occurrences(tree, "Antigravity CLI"), occurrences(tree, "CLI"));
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| {
                std.debug.print("setup card @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            }
            try std.testing.expectEqual(0, lint.findings.items.len);
        }
        try writeReview(&harness, if (scale == 1) "agent-setup-100.png" else "agent-setup-175.png");
    }
}

test "Codex's reasoning is a collapsed thinking card and its plan one checklist updated in place" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 560, 900);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        var fixture = try Fixture.init(&.{.codex}, .codex);
        defer fixture.deinit();
        try replay(&fixture, plan_turn);

        const tree = try dumpText(&harness, &fixture);
        defer allocator.free(tree);
        // Each reasoning item is one card, collapsed to its title: the
        // summary's bold first line, without the asterisks.
        try std.testing.expect(std.mem.indexOf(u8, tree, "Planning the change") != null);
        try std.testing.expect(std.mem.indexOf(u8, tree, "Adding the cube") != null);
        try std.testing.expect(std.mem.indexOf(u8, tree, "**") == null);
        try std.testing.expect(std.mem.indexOf(u8, tree, "then add the cube and its spinner") == null);
        // The plan is ONE card however often Codex updated it (started,
        // updated, completed), showing its latest state.
        try std.testing.expectEqual(@as(usize, 1), occurrences(tree, "Inspect the scene"));
        try std.testing.expectEqual(@as(usize, 1), occurrences(tree, "Add a cube with a Spinner"));
        try std.testing.expect(std.mem.indexOf(u8, tree, "2 of 2 done") != null);
        // The reply is still the reply.
        try std.testing.expect(std.mem.indexOf(u8, tree, "Added a spinning cube.") != null);

        // A click opens the newest thinking card to its whole text.
        try harness.open();
        try harness.moveToTag(chat_pane.thinking_tag);
        try harness.press();
        try harness.release();
        fixture.draw();
        try harness.close();
        const opened = try dumpText(&harness, &fixture);
        defer allocator.free(opened);
        try std.testing.expect(std.mem.indexOf(u8, opened, "The scene has a camera only.") != null);

        // Both cards sit on the editor's layout rules at desktop and 175 %.
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("agent cards @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
        // The frame for a person to look at (docs/TESTING.md: pixels are
        // read, never reasoned about).
        try writeReview(&harness, if (scale == 1) "agent-cards-100.png" else "agent-cards-175.png");
    }
}

/// The last frame the harness drew, as `.zig-cache/ui-review/<name>`.
pub fn writeReview(harness: *harness_mod.Harness, name: []const u8) !void {
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/{s}", .{name}));
}

test "a plan still in progress shows how much is left" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    harness.drawn = true;
    var fixture = try Fixture.init(&.{.codex}, .codex);
    defer fixture.deinit();
    // The capture up to the plan's first line: nothing is done yet.
    var cut: usize = 0;
    var seen: usize = 0;
    while (seen < 5) : (seen += 1) cut = std.mem.indexOfScalarPos(u8, plan_turn, cut, '\n').? + 1;
    try replay(&fixture, plan_turn[0..cut]);
    const tree = try dumpText(&harness, &fixture);
    defer allocator.free(tree);
    try std.testing.expect(std.mem.indexOf(u8, tree, "0 of 2 done") != null);
    try std.testing.expect(std.mem.indexOf(u8, tree, "Add a cube with a Spinner") != null);
    try writeReview(&harness, "agent-plan-open-100.png");
}

/// Codex's own `tools/call` through its PermissionRequest hook, verbatim from
/// codex-cli 0.155 (the `params`).
const hook_call_params = @embedFile("../agent/fixtures/codex_hook_approve_call.json");

/// Plays Codex's MCP client on its own thread: POSTs the captured `approve`
/// call to the editor's MCP server and waits, as Codex does, for the answer.
const HookCall = struct {
    port: u16,
    reply: ?[]u8 = null,
    failure: ?anyerror = null,
    /// The call has its answer, or failed.
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *HookCall) void {
        defer self.done.store(true, .release);
        self.post() catch |err| {
            self.failure = err;
        };
    }

    fn post(self: *HookCall) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{s}}}", .{std.mem.trim(u8, hook_call_params, " \r\n")});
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

/// The newest entry is an approval card still waiting for its answer.
pub fn approvalOpen(pane: *ChatPane) bool {
    const entries = pane.convo.entries.items;
    if (entries.len == 0) return false;
    return switch (entries[entries.len - 1]) {
        .approval => |approval| approval.choice == .none,
        else => false,
    };
}

/// The physical centre of the widget showing exactly `text`, in the frame the
/// harness draws next.
pub fn centreOfText(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !struct { x: f32, y: f32 } {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.text, text)) continue;
        return .{ .x = widget.physical.x + widget.physical.w / 2, .y = widget.physical.y + widget.physical.h / 2 };
    }
    return error.TextNotDrawn;
}

test "a Codex hook request is the same approval card, and the click answers Codex in its own shape" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&.{.codex}, .codex);
    defer fixture.deinit();
    // The editor's MCP server with the session's approve bridge, wired the way
    // game.runEditorWith wires it.
    const stub = try mcp.StubOps.create(allocator, std.testing.io);
    defer stub.destroy();
    const server = try mcp.Server.start(allocator, .{ .port = 0, .io = std.testing.io, .approve = fixture.agent.approveHandler() }, stub.ops());
    defer server.stop();
    try fixture.agent.spawn();

    var call: HookCall = .{ .port = server.port() };
    const thread = try std.Thread.spawn(.{}, HookCall.run, .{&call});
    var joined = false;
    defer if (!joined) {
        // Never leave the caller waiting ten minutes on a failed test.
        fixture.agent.stop();
        thread.join();
    };
    defer if (call.reply) |reply| allocator.free(reply);

    // The request travels HTTP -> approve tool -> AgentSession -> CodexHost ->
    // the frame loop's poll, like any Claude prompt: the card, however long
    // that takes, or the call's end without one.
    var patience: Patience = .start(std.testing.io, "the Codex hook's approval card");
    while (true) {
        const ended = call.done.load(.acquire);
        fixture.pane.pumpAgent();
        if (approvalOpen(&fixture.pane)) break;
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
    // The card Claude Code gets for a command with words for it
    // (`chat_fold.approvalText`, the first-hour walk: "Allow Bash: <the
    // agent's words>?" over the command). Codex words its description as a
    // question ("Make a folder outside the sandbox?"), so the card must not
    // ask it twice.
    if (std.mem.indexOf(u8, tree, "Allow Bash: Make a folder outside the sandbox?") == null or
        std.mem.indexOf(u8, tree, "sandbox??") != null)
    {
        const at = std.mem.indexOf(u8, tree, "Allow Bash") orelse 0;
        std.debug.print("the Codex card's title is not Claude's: {s}\n", .{tree[at..@min(tree.len, at + 80)]});
        return error.CardDiffers;
    }
    try std.testing.expect(std.mem.indexOf(u8, tree, "mkdir made-by-codex") != null);

    const allow = try centreOfText(&harness, &fixture, "Allow once");
    try harness.open();
    try harness.moveTo(allow.x, allow.y);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();

    thread.join();
    joined = true;
    if (call.failure) |err| return err;
    // Codex reads exactly this and runs the command; anything without the
    // decision would hand the approval to its own model reviewer.
    try std.testing.expectEqualStrings(
        "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}",
        call.reply.?,
    );
    const after = try dumpText(&harness, &fixture);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "Allowed once") != null);
}

test "a shell command's card asks once whatever the agent's words end with, whichever CLI asks" {
    // Codex words its description as a question ("Make a folder outside the
    // sandbox?") and the card read "…sandbox??"; an agent may end its words
    // with "!" or "…" as well. The title is "Allow Bash: <words>?" whatever
    // they end with, and the same for every CLI's requests.
    const chat_fold = @import("chat_fold.zig");
    const endings = [_][]const u8{ "", ".", "?", "!", "?!", "...", " ?", "!?.", "…", "?…" };
    for (agent_mod.api.offered_providers) |provider| {
        if (!agent_mod.capabilitiesOf(provider).exact_calls) continue;
        var fixture = try Fixture.init(&.{provider}, provider);
        defer fixture.deinit();
        for (endings) |ending| {
            var buffer: [160]u8 = undefined;
            const input = try std.fmt.bufPrint(&buffer, "{{\"command\":\"mkdir fox\",\"description\":\"Make a folder{s}\"}}", .{ending});
            const asked = try chat_fold.approvalText(&fixture.pane, "Bash", input);
            if (!std.mem.eql(u8, asked.title, "Allow Bash: Make a folder?")) {
                std.debug.print("{s}, words ending \"{s}\": the card reads \"{s}\"\n", .{ @tagName(provider), ending, asked.title });
                return error.AsksTwice;
            }
            try std.testing.expectEqualStrings("mkdir fox", asked.detail);
        }
    }
}
