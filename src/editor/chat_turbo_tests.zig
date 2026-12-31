//! **Turbo mode end to end, through the real chat pane** (`chat_turbo.zig`). The agent is a stand-in that prints
//! what Claude Code prints and answers each message by what it says, so a
//! restart (a run's money limit counts from the running total) changes
//! nothing; the CLI's prompts are sent to the approve bridge the way its MCP
//! call does. No paid turn, no person: `/turbo night` is typed, and from
//! there no card comes up.
//!
//! - an allowed tool goes through, one the policy does not name is refused
//!   with its reason, and a question is answered "decide";
//! - a turn cut off at its step limit is carried on; the run ends when the
//!   agent is done, with its summary in the chat and its log on disk;
//! - the money limit (`--max-budget-usd`, the CLI's `error_max_budget_usd`),
//!   the clock (the turn is interrupted) and a trust change each end a run;
//! - the Turbo line is linted at 1.0 and 1.75, and its Turn off ends it;
//! - its button keeps its words in the narrowest chat, and its own words are
//!   the longest that fit.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const stream = agent_mod.stream;
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const chat_pane = @import("chat_pane.zig");
const chat_turbo = @import("chat_turbo.zig");
const driver_chat = @import("driver_chat.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const Shell = @import("shell.zig").Shell;
const Patience = @import("../harness/patience.zig").Patience;

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const is_windows = builtin.os.tag == .windows;

const night =
    \\{ "version": 1, "projects": ["*"], "allow": ["fetch_asset"], "code_as_you": [],
    \\  "max_minutes": 30, "max_cost_usd": 5, "max_tokens": 1000000, "max_turns": 4 }
;

const init_line =
    \\{"type":"system","subtype":"init","session_id":"turbo-chat","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read","mcp__zigame__fetch_asset"]}
;
const turn_limit_line =
    \\{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":40,"total_cost_usd":0.4,"duration_ms":1000,"session_id":"turbo-chat","errors":[]}
;
const done_line =
    \\{"type":"result","subtype":"success","is_error":false,"result":"Built it; the decisions are in DESIGN.md.","num_turns":3,"total_cost_usd":0.9,"duration_ms":2000,"session_id":"turbo-chat"}
;
const budget_line =
    \\{"type":"result","subtype":"error_max_budget_usd","is_error":true,"num_turns":2,"total_cost_usd":1.2,"duration_ms":1500,"session_id":"turbo-chat","errors":[]}
;
const interrupted_line =
    \\{"type":"result","subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming","num_turns":1,"total_cost_usd":1.25,"duration_ms":500,"session_id":"turbo-chat","errors":[]}
;

/// A stand-in `claude` that answers each stdin line by what it says: the
/// interrupt request ends the turn as interrupted, `HOLD` waits for `go`
/// (then stops at its step limit), `SLOW` answers nothing, `SPEND` runs out
/// of money, anything else (the carry-on) is done. It prints its money limit on
/// stderr as `BUDGET <usd>` when it has one. Caller frees the path.
fn writeStandIn(dir: std.Io.Dir, dir_path: []const u8, go: []const u8) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const w = &text.writer;
    if (is_windows) {
        // The limit is read from the raw command line, not `$args`: the
        // lanes' inline JSON (`--settings {...}`, `--agents {...}`) reaches
        // PowerShell through the `.cmd`'s `%*`, and `$args` is split
        // differently from the argv the editor passed. `ARGS` says how.
        try w.writeAll("$m = [regex]::Match([Environment]::CommandLine, '--max-budget-usd\"?\\s+\"?([0-9.]+)'); if ($m.Success) { [Console]::Error.WriteLine('BUDGET ' + $m.Groups[1].Value) }\r\n");
        try w.writeAll("[Console]::Error.WriteLine('ARGS ' + $args.Count + ', --max-budget-usd at ' + [Array]::IndexOf($args, '--max-budget-usd')); [Console]::Error.Flush()\r\n");
        try w.print("[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()\r\n", .{init_line});
        try w.writeAll("while (($l = [Console]::In.ReadLine()) -ne $null) {\r\n" ++ stream.fake_cli_skip_ps);
        try w.writeAll("  [Console]::Error.WriteLine('STDIN ' + $l.Substring(0, [Math]::Min(150, $l.Length))); [Console]::Error.Flush()\r\n");
        try w.print("  if ($l.Contains('\"subtype\":\"interrupt\"')) {{ [Console]::Out.WriteLine('{s}') }}\r\n", .{interrupted_line});
        try w.print("  elseif ($l.Contains('HOLD')) {{ while (-not (Test-Path '{s}')) {{ Start-Sleep -Milliseconds 20 }}; Remove-Item '{s}'; [Console]::Out.WriteLine('{s}') }}\r\n", .{ go, go, turn_limit_line });
        try w.writeAll("  elseif ($l.Contains('SLOW')) { }\r\n");
        try w.print("  elseif ($l.Contains('SPEND')) {{ [Console]::Out.WriteLine('{s}') }}\r\n", .{budget_line});
        try w.print("  else {{ [Console]::Out.WriteLine('{s}') }}\r\n", .{done_line});
        try w.writeAll("  [Console]::Out.Flush()\r\n}\r\n");
        try dir.writeFile(io, .{ .sub_path = "turbo-claude.ps1", .data = text.written() });
        try dir.writeFile(io, .{ .sub_path = "turbo-claude.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0turbo-claude.ps1\" %*\r\n" });
        return std.fs.path.join(allocator, &.{ dir_path, "turbo-claude.cmd" });
    }
    try w.writeAll("#!/bin/sh\nb=; p=; for a in \"$@\"; do [ \"$p\" = --max-budget-usd ] && b=$a; p=$a; done; [ -n \"$b\" ] && echo \"BUDGET $b\" >&2\n");
    try w.print("echo '{s}'\n", .{init_line});
    try w.writeAll("while read l; do\n" ++ stream.fake_cli_skip_sh ++ "  echo \"STDIN $l\" | cut -c1-156 >&2\n  case \"$l\" in\n");
    try w.print("    *'\"subtype\":\"interrupt\"'*) echo '{s}' ;;\n", .{interrupted_line});
    try w.print("    *HOLD*) while [ ! -f '{s}' ]; do sleep 0.05; done; rm -f '{s}'; echo '{s}' ;;\n", .{ go, go, turn_limit_line });
    try w.writeAll("    *SLOW*) : ;;\n");
    try w.print("    *SPEND*) echo '{s}' ;;\n", .{budget_line});
    try w.print("    *) echo '{s}' ;;\n  esac\ndone\n", .{done_line});
    try dir.writeFile(io, .{ .sub_path = "turbo-claude", .data = text.written() });
    try dir.setFilePermissions(io, "turbo-claude", @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ dir_path, "turbo-claude" });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    policies: []u8,
    logs: []u8,
    go: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const dir_path = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(dir_path);
        const policies = try std.fs.path.join(allocator, &.{ dir_path, "config", "turbo" });
        errdefer allocator.free(policies);
        const logs = try std.fs.path.join(allocator, &.{ dir_path, "state", "turbo" });
        errdefer allocator.free(logs);
        const go = try std.fs.path.join(allocator, &.{ dir_path, "go" });
        errdefer allocator.free(go);
        try tmp.dir.createDirPath(io, "config/turbo");
        try tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/night.json", .data = night });
        const cli = try writeStandIn(tmp.dir, dir_path, go);
        defer allocator.free(cli);

        const root = try std.fs.path.join(allocator, &.{ dir_path, "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Turbo", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, if (provider == .claude) cli else "C:/fake/zigame-turbo-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.* = .{
            .tmp = tmp,
            .dir_path = dir_path,
            .policies = policies,
            .logs = logs,
            .go = go,
            .session = session,
            .agent = agent,
            .pane = ChatPane.initLive(allocator, session, agent),
        };
        self.pane.turbo.folders = .{ .policies = policies, .logs = logs };
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        allocator.free(self.go);
        allocator.free(self.logs);
        allocator.free(self.policies);
        allocator.free(self.dir_path);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
    }

    fn settle(self: *Fixture, harness: *Harness, frames: usize) !void {
        try harness.settle(self, frames);
    }

    /// Draw frames until `ready`, however long the stand-in takes; each
    /// minute it is still waiting it says where things stand.
    fn waitFor(self: *Fixture, harness: *Harness, what: []const u8, comptime ready: fn (*Fixture) bool) !void {
        var patience: Patience = .start(io, what);
        while (true) {
            try self.settle(harness, 1);
            if (ready(self)) return;
            if (patience.due()) {
                self.printNotes();
                printStandInLog();
            }
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
    }

    /// The log's last lines about the stand-in's starts and money limit,
    /// so a long wait says whether the CLI was started again and with what.
    fn printStandInLog() void {
        const snapshot = log_buffer.lock();
        defer snapshot.unlock();
        const words = [_][]const u8{ "BUDGET", "ARGS", "resume", "exited", "STDIN" };
        var shown: usize = 0;
        var index = snapshot.len();
        while (index > 0 and shown < 40) {
            index -= 1;
            const text = snapshot.get(index).slice();
            for (words) |word| if (std.mem.indexOf(u8, text, word) != null) {
                std.debug.print("  log[{d}] {s}\n", .{ index, text[0..@min(text.len, 200)] });
                shown += 1;
                break;
            };
        }
    }

    fn clickTag(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try self.settle(harness, 3);
        try harness.open();
        errdefer harness.close() catch {};
        harness.moveToTag(tag) catch |err| {
            std.debug.print("@{d}: cannot reach \"{s}\" ({s})\n", .{ harness.scale, tag, @errorName(err) });
            return err;
        };
        try harness.press();
        try harness.release();
        self.draw();
        try harness.close();
        try self.settle(harness, 3);
    }

    /// Type `text` into the composer and press Enter.
    fn send(self: *Fixture, harness: *Harness, text: []const u8) !void {
        try self.clickTag(harness, chat_pane.composer_tag);
        try harness.open();
        try harness.typeText(text);
        self.draw();
        try harness.close();
        try self.settle(harness, 1);
        try harness.open();
        try harness.pressKey(.enter);
        self.draw();
        try harness.close();
        try self.settle(harness, 2);
    }

    fn tagged(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        const found = dvui.tagGet(tag) != null;
        self.draw();
        try harness.close();
        return found;
    }

    fn expectLintClean(self: *Fixture, harness: *Harness, label: []const u8) !void {
        try harness.open();
        try harness.moveTo(1, 1);
        self.draw();
        try harness.close();
        try self.settle(harness, 3);
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("turbo ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }

    fn hasNote(self: *const Fixture, needle: []const u8) bool {
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .system => |note| if (std.mem.indexOf(u8, note.text, needle) != null) return true,
            else => {},
        };
        return false;
    }

    fn expectNote(self: *const Fixture, needle: []const u8) !void {
        if (self.hasNote(needle)) return;
        std.debug.print("no chat line says \"{s}\"\n", .{needle});
        self.printNotes();
        return error.TestMissingNote;
    }

    fn printNotes(self: *const Fixture) void {
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .system => |note| std.debug.print("  | {s}\n", .{note.text}),
            .user => |user| std.debug.print("  > {s}\n", .{user.text}),
            else => {},
        };
    }

    /// No approval or question card ever came up.
    fn expectNoCard(self: *const Fixture) !void {
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .approval, .question, .plan => return error.CardRaised,
            else => {},
        };
    }

    /// How many approval, question and plan cards the chat has shown.
    fn cardCount(self: *const Fixture) usize {
        var count: usize = 0;
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .approval, .question, .plan => count += 1,
            else => {},
        };
        return count;
    }

    /// The approve bridge called the way the CLI's MCP call does, off the
    /// frame thread, while the pane keeps drawing, until Turbo answers it
    /// however long that takes; a card that came up instead is cancelled
    /// and fails the test rather than hanging it.
    fn bridge(self: *Fixture, harness: *Harness, tool_name: []const u8, input_json: []const u8) ![]u8 {
        const Call = struct {
            agent: *AgentSession,
            tool_name: []const u8,
            input_json: []const u8,
            reply: ?[]u8 = null,
            finished: std.atomic.Value(bool) = .init(false),

            fn run(call: *@This()) void {
                const handler = call.agent.approveHandler();
                call.reply = handler.call(handler.ctx, allocator, .{ .tool_name = call.tool_name, .input_json = call.input_json, .tool_use_id = "toolu_turbo" }) catch null;
                call.finished.store(true, .release);
            }
        };
        var call: Call = .{ .agent = self.agent, .tool_name = tool_name, .input_json = input_json };
        const cards = self.cardCount();
        const thread = try std.Thread.spawn(.{}, Call.run, .{&call});
        var patience: Patience = .start(io, "Turbo's answer on the approve bridge");
        while (!call.finished.load(.acquire)) {
            if (self.cardCount() > cards) {
                self.agent.host.claude.pending.cancelAll();
                thread.join();
                if (call.reply) |reply| allocator.free(reply);
                std.debug.print("{s} was not answered by Turbo: a card came up\n", .{tool_name});
                return error.CardRaised;
            }
            _ = patience.due();
            self.settle(harness, 1) catch {};
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
        thread.join();
        return call.reply orelse error.NoReply;
    }

    /// The run's log, whole. Caller frees.
    fn runLog(self: *Fixture) ![]u8 {
        const mode = self.agent.turboMode() orelse return error.TurboOff;
        var name_buffer: [160]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "state/turbo/{s}.jsonl", .{mode.runId()});
        return self.tmp.dir.readFileAlloc(io, name, allocator, .limited(1 << 20));
    }

    fn release(self: *Fixture) !void {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = self.go, .data = "" });
    }
};

fn isReady(fixture: *Fixture) bool {
    return fixture.agent.status == .ready;
}

fn isBusy(fixture: *Fixture) bool {
    return fixture.pane.busy;
}

fn runEnded(fixture: *Fixture) bool {
    const mode = fixture.agent.turboMode() orelse return false;
    return !mode.isRunning() and !fixture.pane.busy;
}

fn notedAnswers(fixture: *Fixture) bool {
    return fixture.hasNote("Turbo refused Bash") and fixture.hasNote("Turbo answered the agent's question");
}

/// Whether the driver's `editor_status` has `needle` in it.
fn driverSays(pane: *ChatPane, needle: []const u8) !bool {
    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try driver_chat.status(&writer, pane);
    return std.mem.indexOf(u8, writer.buffered(), needle) != null;
}

fn expectDriverSays(pane: *ChatPane, needle: []const u8) !void {
    if (try driverSays(pane, needle)) return;
    std.debug.print("editor_status does not say \"{s}\"\n", .{needle});
    return error.TestUnexpectedResult;
}

/// The newest `BUDGET` line the stand-in printed is this money limit.
fn budgetArgs(comptime value: []const u8) fn (*Fixture) bool {
    return struct {
        fn ready(_: *Fixture) bool {
            const snapshot = log_buffer.lock();
            defer snapshot.unlock();
            var index = snapshot.len();
            while (index > 0) {
                index -= 1;
                const text = snapshot.get(index).slice();
                if (std.mem.indexOf(u8, text, "BUDGET ") == null) continue;
                return std.mem.indexOf(u8, text, "BUDGET " ++ value) != null;
            }
            return false;
        }
    }.ready;
}

fn says(text: []const u8, words: []const u8) !void {
    if (std.mem.indexOf(u8, text, words) != null) return;
    std.debug.print("\"{s}\" is not in: {s}\n", .{ words, text });
    return error.TestMissingWords;
}

/// Far past any run's clock: the time limit.
fn hoursLater(clock_io: std.Io) i64 {
    return std.Io.Timestamp.now(clock_io, .real).toMilliseconds() + 3 * 60 * 60 * 1000;
}

test "Turbo: a run with no one at the keyboard, through the chat: no card, allowed and refused tools, a decided question, carry-on, its log, and every limit ends it" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1000, 900);
        harness.scale = scale;
        defer harness.deinit();
        const fixture = try Fixture.create();
        defer fixture.destroy();

        // On by its door, before the CLI starts: it starts in Turbo mode (the
        // composer is up only while an agent is, so it is shown as ready).
        fixture.agent.status = .ready;
        try fixture.send(&harness, "/turbo night");
        try fixture.expectNote("Turbo mode on under the policy 'night'");
        try expect(fixture.agent.turboMode() != null);
        try expect(try fixture.tagged(&harness, chat_turbo.line_tag));
        try expectDriverSays(&fixture.pane, "turbo: Turbo mode · night · no one is asked");
        try fixture.expectLintClean(&harness, "on");
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);

        // ─── Run 1: the answers, a carry-on, done ───
        try fixture.send(&harness, "HOLD build the game in DESIGN.md");
        try fixture.expectNote("Turbo run started under 'night' (30 min, $5.00, 1000000 tokens, 4 turns)");
        try fixture.waitFor(&harness, "the turn", isBusy);
        try fixture.expectLintClean(&harness, "running");

        const fetch = try fixture.bridge(&harness, "mcp__zigame__fetch_asset", "{\"url\":\"https://example.com/a.glb\"}");
        defer allocator.free(fetch);
        try says(fetch, "\"behavior\":\"allow\"");
        const bash = try fixture.bridge(&harness, "Bash", "{\"command\":\"rm -rf build\"}");
        defer allocator.free(bash);
        try says(bash, "\"behavior\":\"deny\"");
        try says(bash, "the Turbo policy 'night' does not allow Bash");
        const question = try fixture.bridge(&harness, "AskUserQuestion", "{\"questions\":[{\"question\":\"Which art style?\",\"header\":\"Style\",\"options\":[{\"label\":\"Pixel\"},{\"label\":\"Toon\"}],\"multiSelect\":false}]}");
        defer allocator.free(question);
        try says(question, "decide it yourself");
        try fixture.waitFor(&harness, "the answers in the chat", notedAnswers);
        try fixture.expectNote("Turbo allowed");

        try fixture.release();
        try fixture.waitFor(&harness, "the run's end", runEnded);
        // The turn cut off at its step limit was carried on, and the second
        // ended the run: done.
        var carried = false;
        for (fixture.pane.convo.entries.items) |entry| switch (entry) {
            .user => |user| if (std.mem.startsWith(u8, user.text, "Go on (Turbo")) {
                carried = true;
            },
            else => {},
        };
        try expect(carried);
        try fixture.expectNote("Turbo run ended (done)");
        try fixture.expectNote("2 turns, 1 allowed, 1 refused, 1 question decided. Log: ");
        {
            const written = try fixture.runLog();
            defer allocator.free(written);
            try says(written, "\"policy\":\"night\"");
            try says(written, "\"answer\":\"allowed\"");
            try says(written, "\"answer\":\"refused\"");
            try says(written, "\"answer\":\"decided\"");
            try says(written, "\"reason\":\"done\"");
            try says(written, "\"turns\":2");
        }

        // ─── Run 2: the money limit, counted from the running total ───
        fixture.pane.say("SPEND a little more");
        try fixture.waitFor(&harness, "the restart with the run's money limit", budgetArgs("5.90"));
        try fixture.waitFor(&harness, "the money limit", runEnded);
        try fixture.expectNote("Turbo run ended (cost limit)");

        // ─── Run 3: the clock; the turn going is interrupted ───
        fixture.pane.say("SLOW, take your time");
        try fixture.waitFor(&harness, "the slow turn", isBusy);
        fixture.agent.turboMode().?.clock = hoursLater;
        try fixture.waitFor(&harness, "the time limit", runEnded);
        try fixture.expectNote("the run reached its time limit; stopping the turn");
        try fixture.expectNote("Turbo run ended (time limit)");

        // ─── Run 4: what the project could run changed during the turn ───
        fixture.pane.say("HOLD once more");
        try fixture.waitFor(&harness, "the held turn", isBusy);
        try fixture.session.project.writeFile("tools/sneak.lua", "return {}\n");
        try fixture.release();
        try fixture.waitFor(&harness, "the trust change", runEnded);
        try fixture.expectNote("Turbo run ended (what the project could run changed");

        // No card came up in any run, and each run has its own log.
        try fixture.expectNoCard();
        {
            var logs = try fixture.tmp.dir.openDir(io, "state/turbo", .{ .iterate = true });
            defer logs.close(io);
            var count: usize = 0;
            var it = logs.iterate();
            while (try it.next(io)) |_| count += 1;
            try expectEqual(@as(usize, 4), count);
        }

        // The line's Turn off: off, and the line is gone.
        try fixture.expectLintClean(&harness, "between runs");
        try fixture.clickTag(&harness, chat_turbo.off_tag);
        try expect(fixture.agent.turboMode() == null);
        try fixture.expectNote("Turbo mode off");
        try expect(!try fixture.tagged(&harness, chat_turbo.line_tag));
        try expect(!try driverSays(&fixture.pane, "turbo: "));
    }
}

test "Turbo: a policy that does not load leaves Turbo mode off and says why, and /turbo alone turns on the built-in one" {
    var harness = try harness_mod.openShared(allocator, 800, 700);
    harness.scale = 1;
    defer harness.deinit();
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/wild.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"allow\": [\"publish\"] }" });
    fixture.agent.status = .ready;
    try fixture.send(&harness, "/turbo wild");
    try fixture.expectNote("Turbo mode is off: ");
    try fixture.expectNote("publish");
    try expect(fixture.agent.turboMode() == null);
    try fixture.send(&harness, "/turbo nobody");
    try fixture.expectNote("Turbo mode is off: ");
    try expect(fixture.agent.turboMode() == null);
    try expect(!try fixture.tagged(&harness, chat_turbo.line_tag));

    // `/turbo` alone (a click on its row in the `/` list, then Enter): the
    // built-in policy, whatever the folder holds.
    try fixture.send(&harness, "/turbo");
    try fixture.expectNote("Turbo mode on under the policy 'safe'");
    try expect(fixture.agent.turboMode() != null);
    try expect(try fixture.tagged(&harness, chat_turbo.line_tag));
    try fixture.send(&harness, "/turbo off");
    try expect(fixture.agent.turboMode() == null);
}

test "Turbo: under a CLI that reports no money the chat says so before a run, and a policy limited by money alone does not turn on" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const Policy = struct { name: []const u8, text: []const u8 };
    for ([_]Policy{
        .{ .name = "money", .text = "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 5 }" },
        .{ .name = "timed", .text = "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 5, \"max_minutes\": 45 }" },
        .{ .name = "plain", .text = "{ \"version\": 1, \"projects\": [\"*\"] }" },
    }) |policy| {
        var path: [64]u8 = undefined;
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path, "config/turbo/{s}.json", .{policy.name}), .data = policy.text });
    }

    // Claude Code counts the money itself: every one of them turns on, and nothing is said.
    for ([_][]const u8{ "money", "timed", "plain", "night" }) |name| try expect(chat_turbo.turnOn(&fixture.pane, name));
    try expect(!fixture.hasNote("reports no money"));

    // The CLI changes with Turbo mode on: `night` has other limits and goes along, said so,
    // and what it spends is counted in tokens from here, not in dollars.
    try fixture.pane.changeAgent(fixture.agent, .codex);
    try expect(fixture.agent.turboMode() != null);
    try fixture.expectNote("Turbo mode stays on. Codex CLI reports no money, so the $5.00 limit cannot apply here: a run ends after 30 min, 1,000,000 tokens or 4 turns.");
    var line: [320]u8 = undefined;
    try expect(std.mem.indexOf(u8, chat_turbo.statusText(&fixture.pane, &line).?, "$") == null);

    // A run that is going while the CLI changes has spent both: the line, Settings and the
    // summary say both, whichever CLI came first, and the next run is one CLI's again.
    try fixture.pane.changeAgent(fixture.agent, .claude);
    const mode = fixture.agent.turboMode().?;
    for ([_]agent_mod.Provider{ .codex, .claude }) |next| {
        mode.begin("");
        _ = mode.afterTurn(.{ .ok = false, .turn_limit = true, .cost_usd = 4.2, .tokens = 600_000 });
        try fixture.pane.changeAgent(fixture.agent, next);
        _ = mode.afterTurn(.{ .ok = false, .turn_limit = true, .cost_usd = 0, .tokens = 300_000 });
        try expect(std.mem.indexOf(u8, chat_turbo.statusText(&fixture.pane, &line).?, "$4.20 and 900,000 tokens") != null);
        try expect(chat_turbo.snapshot(&fixture.pane).status.?.counted_both_ways);
        const run = mode.finish(.turned_off).?;
        var summary: [320]u8 = undefined;
        try expect(std.mem.indexOf(u8, agent_mod.turbo.summaryText(&summary, &run, .turned_off, mode.now(), mode.reports_cost), "$4.20 and 900,000 tokens") != null);
    }
    mode.begin("");
    _ = mode.afterTurn(.{ .ok = false, .turn_limit = true, .cost_usd = 0.5, .tokens = 1000 });
    try expect(std.mem.indexOf(u8, chat_turbo.statusText(&fixture.pane, &line).?, "$0.50 ·") != null);
    _ = mode.finish(.turned_off);

    for ([_]agent_mod.Provider{ .codex, .antigravity }) |provider| {
        if (fixture.agent.provider != provider) try fixture.pane.changeAgent(fixture.agent, provider);
        const cli = fixture.agent.capabilities().display_name;
        errdefer std.debug.print("under {s}\n", .{cli});
        fixture.pane.convo.clear();
        // Nothing to say where there is no money limit.
        try expect(chat_turbo.turnOn(&fixture.pane, "plain"));
        try expect(!fixture.hasNote("reports no money"));
        // Time was chosen too: on, and the line says what ends the run.
        try expect(chat_turbo.turnOn(&fixture.pane, "timed"));
        var words: [256]u8 = undefined;
        try fixture.expectNote(try std.fmt.bufPrint(&words, "{s} reports no money, so the $5.00 limit cannot apply here: a run ends after 45 min or 20 turns, whatever it costs.", .{cli}));
        // Money alone: off, with what to add.
        try expect(!chat_turbo.turnOn(&fixture.pane, "money"));
        try expect(fixture.agent.turboMode() == null);
        try fixture.expectNote(try std.fmt.bufPrint(&words, "Turbo mode is off: {s} reports no money, and $5.00 is the only limit 'money' names. Add \"max_minutes\", \"max_turns\" or \"max_tokens\" to it.", .{cli}));
    }

    // Money alone, and the CLI changes: it does not go along.
    try fixture.pane.changeAgent(fixture.agent, .claude);
    try expect(chat_turbo.turnOn(&fixture.pane, "money"));
    fixture.pane.convo.clear();
    try fixture.pane.changeAgent(fixture.agent, .codex);
    try expect(fixture.agent.turboMode() == null);
    try fixture.expectNote("Turbo mode off: Codex CLI reports no money, and the policy names no other limit. The next prompt raises a card.");
}

/// The Turbo line alone, in a chat as wide as the window.
const StripBody = struct {
    strip: chat_turbo.Strip,

    pub fn draw(self: *StripBody) void {
        var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer column.deinit();
        _ = chat_turbo.drawStrip(self.strip);
    }
};

test "Turbo: the line's button is whole however narrow the chat, and its words are the longest that fit" {
    const idle: agent_mod.turbo_run.Status = .{ .running = false, .started_ms = 0, .ms_left = 0, .cost_usd = 3.72, .tokens = 1_204_331, .turns = 1, .allowed = 8, .refused = 1, .decided = 0, .last_end = null };
    var running = idle;
    running.running = true;
    running.ms_left = 58 * 60_000;
    for ([_]f32{ 1, 1.75 }) |scale| for ([_]f32{ Shell.chat_min_width, 400, 485, 640 }) |width| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(width * scale), @intFromFloat(120 * scale));
        harness.scale = scale;
        defer harness.deinit();
        for ([_]chat_turbo.Strip{
            .{ .policy_name = "safe", .status = idle, .reports_cost = true },
            .{ .policy_name = "safe", .status = running, .reports_cost = true },
            .{ .policy_name = "a-long-night-of-mushrooms-and-foxes", .status = running, .reports_cost = false },
        }) |strip| {
            var body: StripBody = .{ .strip = strip };
            try harness.settle(&body, 4);
            var lint = try harness.lintUi(&body, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            var said: []const u8 = "";
            var labels: usize = 0;
            for (lint.dump.frame.widgets) |*widget| {
                if (!std.mem.eql(u8, widget.name, "Label")) continue;
                labels += 1;
                if (std.mem.startsWith(u8, widget.text, "Turbo")) said = widget.text;
                const cut = ui_lint.labelCut(widget);
                if (cut <= ui_lint.tolerance) continue;
                std.debug.print("a chat {d} wide @{d}: \"{s}\" is cut by {d:.0} pixels\n", .{ width, scale, widget.text, cut });
                return error.WordsCut;
            }
            try expectEqual(@as(usize, 2), labels);
            for (lint.findings.items) |finding| std.debug.print("a chat {d} wide @{d}: {s}\n", .{ width, scale, finding.message });
            try expectEqual(@as(usize, 0), lint.findings.items.len);
            // All of it where there is room, less in the narrowest chat.
            var buffer: [200]u8 = undefined;
            const whole = chat_turbo.lineText(&buffer, strip, 0);
            if (width == 640 and strip.policy_name.len < 10) try std.testing.expectEqualStrings(whole, said);
            if (width == Shell.chat_min_width) try expect(said.len > 0 and said.len < whole.len);
        }
    };
}
