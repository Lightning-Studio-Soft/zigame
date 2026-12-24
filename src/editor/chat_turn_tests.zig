//! **Cheaper, faster turns, through the real chat pane**.
//! Every click is a synthetic mouse on the pane at 1.0
//! and at 1.75, every layout is linted, and every agent is a
//! stand-in script that prints what Claude Code prints — no paid turn is spent.
//!
//! - The strip's model picker lists the CLI's models, takes a pick by a real
//!   click, saves it, and cannot open during a turn; "Plan first" toggles and
//!   is not offered where the CLI has no plan step.
//! - A turn ends in a quiet caption with the turn's own cost, time and tools,
//!   the strip keeps this window's running total, and the next-step chips run
//!   a free door (Play, check) or fill the composer (Fix the error) — sending
//!   nothing.
//! - A plan turn, end to end: the CLI is put in plan mode before the message,
//!   the plan arrives as the plan card, Reject keeps everything shut, Approve
//!   opens the gate and tells the CLI to leave plan mode, and nothing in the
//!   project changed before that click.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_mod = @import("../agent/agent.zig");
const stream = agent_mod.stream;
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const ops_api = @import("../ops/api.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const hooks_mod = @import("../lanes/hooks.zig");
const permissions = @import("../project/permissions.zig");
const chat_pane = @import("chat_pane.zig");
const picker = @import("chat_model_picker.zig");
const chat_composer = @import("chat_composer.zig");
const prompt_chips = @import("prompt_chips.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const Harness = harness_mod.Harness;
const api = agent_mod.api;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

const scales = [_]f32{ 1, 1.75 };

// ─── A stand-in CLI ─────────────────────────────────────────────────────────

/// One thing the stand-in does, in order.
const Step = union(enum) {
    /// Print a stream-json line on stdout.
    out: []const u8,
    /// Read one stdin line and echo (its start) to stderr as `STDIN <line>`,
    /// so the test can read what the CLI was told, and in what order.
    echo_stdin,
    /// Wait until this file exists (the test's "go on").
    wait_file: []const u8,
};

/// Write a stand-in `claude` that runs `steps`, then waits for stdin to
/// close. Returns its absolute path (the caller frees it).
///
/// ⚠ **PowerShell on Windows, not `cmd`**: `set /p` reads a line in pieces
/// once it is longer than its buffer, and a turn with its context block is
/// (`errors_for_humans_tests.zig` found it first).
fn writeStandIn(dir: std.Io.Dir, dir_path: []const u8, name: []const u8, steps: []const Step) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const writer = &text.writer;
    if (is_windows) {
        for (steps) |step| switch (step) {
            .out => |line| try writer.print("[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()\r\n", .{line}),
            .echo_stdin => try writer.writeAll(stream.fake_cli_read_ps ++ "if ($l -ne $null) { [Console]::Error.WriteLine('STDIN ' + $l.Substring(0, [Math]::Min(150, $l.Length))); [Console]::Error.Flush() }\r\n"),
            .wait_file => |path| try writer.print("while (-not (Test-Path '{s}')) {{ Start-Sleep -Milliseconds 20 }}\r\n", .{path}),
        };
        try writer.writeAll("while ([Console]::In.ReadLine() -ne $null) { }\r\n");
        const ps1 = try std.fmt.allocPrint(allocator, "{s}.ps1", .{name});
        defer allocator.free(ps1);
        try dir.writeFile(std.testing.io, .{ .sub_path = ps1, .data = text.written() });
        const cmd = try std.fmt.allocPrint(allocator, "{s}.cmd", .{name});
        defer allocator.free(cmd);
        const launcher = try std.fmt.allocPrint(allocator, "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0{s}\"\r\n", .{ps1});
        defer allocator.free(launcher);
        try dir.writeFile(std.testing.io, .{ .sub_path = cmd, .data = launcher });
        return std.fs.path.join(allocator, &.{ dir_path, cmd });
    }
    try writer.writeAll("#!/bin/sh\n");
    for (steps) |step| switch (step) {
        .out => |line| try writer.print("echo '{s}'\n", .{line}),
        .echo_stdin => try writer.writeAll(stream.fake_cli_read_sh ++ "echo \"STDIN $l\" | cut -c1-156 >&2\n"),
        .wait_file => |path| try writer.print("while [ ! -f '{s}' ]; do sleep 0.05; done\n", .{path}),
    };
    try writer.writeAll("while read l; do :; done\n");
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text.written() });
    try dir.setFilePermissions(std.testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ dir_path, name });
}

const init_line =
    \\{"type":"system","subtype":"init","session_id":"turn-session","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read","mcp__zigame__spawn"]}
;
/// A tool call the engine refused: the error the next steps offer to fix.
const tool_use_line =
    \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"mcp__zigame__spawn","input":{"name":"Ball","components":{"RigidBdy":{}}}}]},"parent_tool_use_id":null,"session_id":"turn-session"}
;
const tool_error_line =
    \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"unknown component: RigidBdy","is_error":true}]},"parent_tool_use_id":null,"session_id":"turn-session"}
;
/// Two turns' results: the running total goes 0.0412 → 0.0712.
const first_result_line =
    \\{"type":"result","subtype":"success","is_error":false,"result":"I tried to add the ball.","num_turns":2,"total_cost_usd":0.0412,"duration_ms":12300,"session_id":"turn-session"}
;
const second_result_line =
    \\{"type":"result","subtype":"success","is_error":false,"result":"Nothing needed changing.","num_turns":1,"total_cost_usd":0.0712,"duration_ms":3100,"session_id":"turn-session"}
;
const plan_result_line =
    \\{"type":"result","subtype":"success","is_error":false,"result":"The ball bounces.","num_turns":4,"total_cost_usd":0.02,"duration_ms":5000,"session_id":"turn-session"}
;

// ─── The pane over a live session ───────────────────────────────────────────

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    /// A git project and a Claude session over `executable` (a stand-in, or a
    /// path nothing runs). Heap-allocated: the pane keeps pointers into it.
    fn create(executable: ?[]const u8) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const dir_path = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(dir_path);
        const root = try std.fs.path.join(allocator, &.{ dir_path, "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Turns", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, if (provider == .claude) (executable orelse "C:/fake/zigame-turn-test.exe") else "C:/fake/zigame-turn-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.* = .{
            .tmp = tmp,
            .dir_path = dir_path,
            .session = session,
            .agent = agent,
            .pane = ChatPane.initLive(allocator, session, agent),
        };
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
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

    /// Draw frames until `ready` says so (real processes answer on their own
    /// clock), or fail naming `what`.
    fn waitFor(self: *Fixture, harness: *Harness, what: []const u8, comptime ready: fn (*Fixture) bool) !void {
        var waited: usize = 0;
        while (waited < 1500) : (waited += 1) {
            try self.settle(harness, 1);
            if (ready(self)) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
        std.debug.print("gave up waiting for {s}\n", .{what});
        return error.TestTimedOut;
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

    fn pressKey(self: *Fixture, harness: *Harness, code: @import("dvui").enums.Key) !void {
        try harness.open();
        errdefer harness.close() catch {};
        try harness.pressKey(code);
        self.draw();
        try harness.close();
        try self.settle(harness, 3);
    }

    /// Click the visible widget that shows `text` (the plan card's buttons
    /// carry no tag of their own: the design system draws them).
    fn clickText(self: *Fixture, harness: *Harness, text: []const u8) !void {
        try self.settle(harness, 3);
        var lint = try harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var found: ?ui_lint.Rect = null;
        for (lint.dump.frame.widgets) |widget| {
            if (widget.visible and std.mem.eql(u8, widget.text, text)) found = widget.physical;
        }
        const rect = found orelse {
            std.debug.print("@{d}: nothing shows \"{s}\"\n", .{ harness.scale, text });
            return error.NoSuchText;
        };
        try harness.clickAt(self, rect.x + rect.w / 2, rect.y + rect.h / 2);
        try self.settle(harness, 2);
    }

    /// Type `text` into the composer and press Enter — how a person sends.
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
            std.debug.print("chat turn ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }

    /// Whether a widget is tagged `tag` — asked inside a frame, where dvui
    /// answers tags (last frame's, before this one draws).
    fn tagged(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        const found = dvui.tagGet(tag) != null;
        self.draw();
        try harness.close();
        return found;
    }

    /// Where a chip for `action` is drawn, as its tag.
    fn chipTag(self: *const Fixture, action: @import("turn_summary.zig").Action) ?[]const u8 {
        for (self.pane.suggestions.slice(), 0..) |chip, index| {
            if (chip == action) return ChatPane.suggestion_tags[index];
        }
        return null;
    }

    fn countUserTurns(self: *const Fixture) usize {
        var count: usize = 0;
        for (self.pane.convo.entries.items) |entry| {
            if (entry == .user) count += 1;
        }
        return count;
    }

    /// The newest system note that contains `needle`.
    fn hasNote(self: *const Fixture, needle: []const u8) bool {
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .system => |note| if (std.mem.indexOf(u8, note.text, needle) != null) return true,
            else => {},
        };
        return false;
    }
};

/// **`ZIGAME_TURN_SHOTS=<folder>`**: write the pane as a PNG at the named
/// moments (`<name>@<scale>.png`), for a person to read what the lint
/// measured. Off by default — a normal run writes nothing.
fn maybeShot(harness: *Harness, name: []const u8) !void {
    const folder = std.c.getenv("ZIGAME_TURN_SHOTS") orelse return;
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
    try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
}

fn openHarness(scale: f32, width: u32, height: u32) !Harness {
    var harness = try harness_mod.openShared(allocator, width, height);
    harness.scale = scale;
    harness.drawn = std.c.getenv("ZIGAME_TURN_SHOTS") != null;
    return harness;
}

fn isReady(fixture: *Fixture) bool {
    return fixture.agent.status == .ready;
}

fn turnEnded(fixture: *Fixture) bool {
    return !fixture.pane.busy and fixture.pane.turn >= 1;
}

fn secondTurnEnded(fixture: *Fixture) bool {
    return !fixture.pane.busy and fixture.pane.turn >= 2;
}

fn planCardShown(fixture: *Fixture) bool {
    for (fixture.pane.convo.entries.items) |entry| {
        if (entry == .plan) return true;
    }
    return false;
}

// ─── The strip ──────────────────────────────────────────────────────────────

test "the agent picker lists the CLI's models and efforts, takes picks by real clicks, and holds a change until the turn ends" {
    for (scales) |scale| {
        // The editor's smallest window (`Shell.min_window_width`, 646 logical
        // px): the picker hangs over the whole window, not the chat column.
        var harness = try openHarness(scale, 1140, 800);
        defer harness.deinit();
        // The picture has the search field's caret, which blinks by the
        // frame's clock (500 ms on from the field's first frame, then 500 ms
        // off): frame N is the same point of the blink on any machine.
        harness.fixed_clock = true;
        const fixture = try Fixture.create(null);
        defer fixture.destroy();
        fixture.agent.status = .ready;

        // The composer's pill names the model and opens the picker.
        try fixture.settle(&harness, 5);
        try expect(try fixture.tagged(&harness, chat_pane.model_pill_tag));
        try expect(!try fixture.tagged(&harness, picker.model_tags[0]));
        try fixture.clickTag(&harness, chat_pane.model_pill_tag);
        try fixture.settle(&harness, 2);
        try expect(fixture.pane.picker.open);
        try fixture.expectLintClean(&harness, "picker");
        if (scale == 1.75) {
            // Six frames: the card's 100 ms fade-in is over, and the caret stays in
            // its first 500 ms on for both pictures.
            try fixture.settle(&harness, 6);
            // The same picture whatever the chat behind it shows.
            for ([_]bool{ true, false }) |has_prompts| {
                if (!has_prompts) {
                    fixture.pane.example_prompts = .{};
                    try fixture.settle(&harness, 2);
                }
                try expectEqual(has_prompts, try fixture.tagged(&harness, prompt_chips.chip_tags[0]));
                try @import("input_sheet_tests.zig").blessPopover(&harness, fixture, "agent_picker@1.75", picker.tag, ds.tokens.current.radius_lg, &.{ "chat_model_picker.zig", "agent_picker.zig", "popover.zig" });
            }
        }

        // Pick the third row: Default, fable, OPUS, …
        try fixture.clickTag(&harness, picker.model_tags[2]);
        try expectEqualStrings("opus", fixture.agent.model_choice orelse return error.NothingPicked);
        try expect(fixture.hasNote("Model: Opus"));
        // Saved for the provider, and named in the title bar until the CLI's
        // own `init` says what "opus" resolved to.
        try expect(fixture.session.project.exists(".zigame/agent-claude.json"));
        var shell: @import("shell.zig").Shell = undefined;
        shell.agent = fixture.agent;
        var caption: [160]u8 = undefined;
        try expectEqualStrings("Agent: Claude Code · Opus", shell.agentCaption(&caption));

        // Its reasoning: Default, low, medium, HIGH, …
        try fixture.clickTag(&harness, picker.effort_tags[3]);
        try expectEqualStrings("high", fixture.agent.effort_choice orelse return error.NoEffort);
        try expect(fixture.hasNote("Reasoning effort: High"));
        try fixture.expectLintClean(&harness, "picked");

        // Back to the default model: the effort it also takes is kept.
        try fixture.clickTag(&harness, picker.model_tags[0]);
        try expect(fixture.agent.model_choice == null);
        try expectEqualStrings("high", fixture.agent.effort_choice.?);

        // During a turn the pick is saved and waits for the turn to end.
        fixture.pane.busy = true;
        try fixture.clickTag(&harness, picker.model_tags[1]);
        try expectEqualStrings("fable", fixture.agent.model_choice.?);
        try expect(fixture.hasNote("once this turn ends"));
        fixture.pane.busy = false;

        // Esc closes it.
        try fixture.pressKey(&harness, .escape);
        try expect(!fixture.pane.picker.open);
    }
}

test "Plan first is the agent picker's switch: on by a click, during a turn too, said by the pill, and not offered where the CLI has no plan step" {
    for (scales) |scale| {
        var harness = try openHarness(scale, 1140, 800);
        defer harness.deinit();
        const fixture = try Fixture.create(null);
        defer fixture.destroy();
        fixture.agent.status = .ready;
        var label_buffer: [chat_composer.pill_max_len]u8 = undefined;
        // It is not in the composer: the picker has it, under the permission
        // modes, with a line saying what it does.
        try fixture.settle(&harness, 4);
        try expect(!try fixture.tagged(&harness, picker.plan_first_tag));
        try expectEqualStrings("Default model", fixture.pane.modelPillLabel(&label_buffer).?);
        try fixture.clickTag(&harness, chat_pane.model_pill_tag);
        try fixture.settle(&harness, 3);
        try fixture.clickTag(&harness, picker.plan_first_tag);
        try expect(fixture.pane.planFirstOn());
        try expect(fixture.hasNote("Plan first is on: the agent plans each message you send"));
        // The pill says so, and so does its tooltip.
        try expectEqualStrings("Plan first · Default model", fixture.pane.modelPillLabel(&label_buffer).?);
        var tooltip_buffer: [512]u8 = undefined;
        try expect(std.mem.indexOf(u8, fixture.pane.modelPillTooltip(&tooltip_buffer), "nothing changes until you approve") != null);
        try fixture.expectLintClean(&harness, "plan first on");

        // A click while a turn runs counts too: it is about the next message
        // (it was dropped without a word).
        fixture.pane.busy = true;
        try fixture.clickTag(&harness, picker.plan_first_tag);
        try expect(!fixture.pane.planFirstOn());
        try expect(fixture.hasNote("Plan first is off"));
        try fixture.clickTag(&harness, picker.plan_first_tag);
        try expect(fixture.pane.planFirstOn());
        fixture.pane.busy = false;

        // Codex has no plan step: the switch is not there, and one left on
        // from Claude does not follow the person over.
        try fixture.clickTag(&harness, picker.provider_tags[1]);
        try fixture.settle(&harness, 3);
        try expectEqual(agent_mod.Provider.codex, fixture.agent.provider);
        fixture.agent.status = .ready;
        if (!fixture.pane.picker.open) fixture.pane.toggleAgentPicker(null);
        try fixture.settle(&harness, 4);
        try expect(!fixture.pane.plan_first);
        try expect(!try fixture.tagged(&harness, picker.plan_first_tag));
        try fixture.expectLintClean(&harness, "codex picker");
    }
}

// ─── A turn: its caption, the strip's total, the next steps ────────────────

test "a turn ends in its own cost caption and next steps that run a free door or fill the composer, sending nothing" {
    for (scales) |scale| {
        var harness = try openHarness(scale, 1000, 900);
        defer harness.deinit();
        var scratch = std.testing.tmpDir(.{});
        defer scratch.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const scratch_len = try scratch.dir.realPath(std.testing.io, &path_buffer);
        const go = try std.fs.path.join(allocator, &.{ path_buffer[0..scratch_len], "go" });
        defer allocator.free(go);
        const cli = try writeStandIn(scratch.dir, path_buffer[0..scratch_len], "turn-claude", &.{
            .{ .out = init_line },
            .echo_stdin,
            .{ .wait_file = go },
            .{ .out = tool_use_line },
            .{ .out = tool_error_line },
            .{ .out = first_result_line },
            .echo_stdin,
            .{ .out = second_result_line },
        });
        defer allocator.free(cli);
        const fixture = try Fixture.create(cli);
        defer fixture.destroy();
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);

        try fixture.send(&harness, "make a red ball");
        // Something to commit DURING the turn, so its checkpoint has a file in
        // it (a change made before the send is the person's own checkpoint).
        _ = try fixture.session.ops().spawn(.{ .name = "Ball" });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = go, .data = "" });
        try fixture.waitFor(&harness, "the first result", turnEnded);

        // The boundary: one file changed, and under it what the turn cost —
        // its own cost (the first result's total), its time, its one tool.
        var boundary: ?usize = null;
        for (fixture.pane.convo.entries.items, 0..) |entry, index| {
            if (entry == .checkpoint) boundary = index;
        }
        const at = boundary orelse return error.NoCheckpoint;
        try expectEqualStrings("Turn 1 · 1 file changed", fixture.pane.convo.entries.items[at].checkpoint.label);
        const under = fixture.pane.convo.entries.items[at + 1];
        try expectEqualStrings("$0.04 · 12 s · 1 tool", under.system.text);
        // The next steps: the error first, then play it, then look at it.
        const Action = @import("turn_summary.zig").Action;
        try expect(std.mem.eql(Action, &.{ .fix_error, .play, .screenshot }, fixture.pane.suggestions.slice()));
        try fixture.expectLintClean(&harness, "after a turn");
        try maybeShot(&harness, "after_a_turn");

        // "Play it" is a free door: the game runs and no turn is sent.
        const users_before = fixture.countUserTurns();
        try fixture.clickTag(&harness, fixture.chipTag(.play) orelse return error.NoPlayChip);
        try expectEqual(ops_api.PlayState.playing, fixture.session.play_state);
        try expectEqual(users_before, fixture.countUserTurns());
        try expect(!fixture.pane.busy);
        try fixture.session.ops().setPlayState(.stopped);

        // "Fix the error" fills the composer with the error — and sends nothing.
        try fixture.clickTag(&harness, fixture.chipTag(.fix_error) orelse return error.NoFixChip);
        const composer = std.mem.sliceTo(&fixture.pane.composer_buffer, 0);
        try expect(std.mem.indexOf(u8, composer, "spawn: unknown component: RigidBdy") != null);
        try expectEqual(users_before, fixture.countUserTurns());
        try expect(!fixture.pane.busy);
        // The chip used went; the look is still offered.
        try expect(fixture.chipTag(.fix_error) == null);
        try expect(fixture.chipTag(.screenshot) != null);

        // The second turn (what the composer holds, sent): nothing changed,
        // so its caption rides on the "no changes" note, and its cost is the
        // STEP in the running total — 0.03, not 0.0712.
        try fixture.send(&harness, "");
        try fixture.waitFor(&harness, "the second result", secondTurnEnded);
        try expect(fixture.hasNote("Turn 2 · no changes"));
        try expect(fixture.hasNote("$0.03 · 3.1 s · no tools"));
        try expect(std.mem.eql(Action, &.{ .screenshot, .run_tests, .check }, fixture.pane.suggestions.slice()));
        // The strip: this window's total over its two turns.
        try std.testing.expectApproxEqAbs(@as(f64, 0.0712), fixture.pane.session_cost_usd, 1e-9);
        try expectEqual(@as(u32, 2), fixture.pane.session_turns);
        // "Check the project" runs `check` right here.
        try fixture.clickTag(&harness, fixture.chipTag(.check) orelse return error.NoCheckChip);
        try expect(fixture.hasNote("check:"));

        // A model picked while the CLI RUNS: it is restarted with it, resuming
        // the same conversation, and the chat says so once — no "agent
        // exited", no fresh session behind the person's back.
        try fixture.clickTag(&harness, chat_pane.model_pill_tag);
        try fixture.settle(&harness, 2);
        try fixture.clickTag(&harness, picker.model_tags[3]);
        try fixture.pressKey(&harness, .escape);
        try expectEqualStrings("sonnet", fixture.agent.model_choice orelse return error.NothingPicked);
        try expect(fixture.hasNote("Model: Sonnet — from the next turn"));
        try fixture.waitFor(&harness, "the restarted CLI's init", isReady);
        try fixture.settle(&harness, 10);
        try expect(!fixture.hasNote("agent exited"));
        try expect(!fixture.hasNote("could not be resumed"));
        try expect(fixture.agent.resumed);
        try fixture.expectLintClean(&harness, "after two turns");
        try maybeShot(&harness, "after_two_turns");
    }
}

// ─── Plan first, end to end ─────────────────────────────────────────────────

/// The approve bridge's call on its own thread, the way the MCP listener
/// makes it when the CLI asks.
const BridgeCall = struct {
    agent: *AgentSession,
    tool_name: []const u8,
    input_json: []const u8,
    reply: ?[]u8 = null,

    fn run(self: *BridgeCall) void {
        const handler = self.agent.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = self.tool_name, .input_json = self.input_json, .tool_use_id = "toolu_plan" }) catch null;
    }

    /// A test that failed before answering: cancel the wait (the way a
    /// stopped session does), collect the thread, free its reply.
    fn abandon(self: *BridgeCall, thread: std.Thread) void {
        self.agent.host.claude.pending.cancelAll();
        thread.join();
        if (self.reply) |reply| allocator.free(reply);
        self.reply = null;
    }
};

/// Whether the `PreToolUse` hook refuses the main agent's own tool because
/// the turn is a plan turn.
fn hookRefuses(hooks: *hooks_mod.Hooks, tool: []const u8, input: []const u8) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = try hooks.answer(arena, "PreToolUse", try std.fmt.allocPrint(arena, "{{\"session_id\":\"s\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"{s}\",\"tool_input\":{s},\"tool_use_id\":\"toolu_own\"}}", .{ tool, input }));
    try expectEqual(std.http.Status.ok, reply.status);
    return std.mem.indexOf(u8, reply.body, "\"permissionDecision\":\"deny\"") != null and std.mem.indexOf(u8, reply.body, "this is a plan turn") != null;
}

/// Every `STDIN …` line the stand-in echoed, oldest first.
fn stdinEchoes(out: *std.ArrayList([]u8)) !void {
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    for (0..snapshot.len()) |index| {
        const text = snapshot.get(index).slice();
        const at = std.mem.indexOf(u8, text, "STDIN ") orelse continue;
        try out.append(allocator, try allocator.dupe(u8, text[at..]));
    }
}

fn freeLines(lines: *std.ArrayList([]u8)) void {
    for (lines.items) |line| allocator.free(line);
    lines.deinit(allocator);
}

const plan_input =
    \\{"plan":"# Bouncing red ball\n1. Spawn a red sphere above the floor.\n2. Give it a RigidBody with restitution 0.8.","planFilePath":"C:/plans/ball.md"}
;

test "a plan turn end to end, with prompts on and with every prompt skipped: plan mode first, the plan card, Reject changes nothing, Approve opens the gate" {
    for (scales) |scale| for ([_]bool{ false, true }) |skipped| {
        log_buffer.clear();
        var harness = try openHarness(scale, 1000, 900);
        defer harness.deinit();
        var scratch = std.testing.tmpDir(.{});
        defer scratch.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const scratch_len = try scratch.dir.realPath(std.testing.io, &path_buffer);
        const scratch_path = path_buffer[0..scratch_len];
        var go_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const go_path = try std.fmt.bufPrint(&go_buffer, "{s}{c}plan-go", .{ scratch_path, std.fs.path.sep });
        const cli = try writeStandIn(scratch.dir, scratch_path, "plan-claude", &.{
            .{ .out = init_line },
            .echo_stdin, // the switch into plan mode
            .echo_stdin, // the message
            .{ .wait_file = go_path },
            .{ .out = plan_result_line },
            .echo_stdin, // the switch back
        });
        defer allocator.free(cli);
        const fixture = try Fixture.create(cli);
        defer fixture.destroy();
        // The hooks as the editor wires them: with every prompt skipped the
        // CLI asks the bridge nothing, and only they can refuse its own tools.
        const hooks = try hooks_mod.Hooks.create(allocator, std.testing.io, .{ .project_root = fixture.session.project.root, .ops = fixture.session.ops(), .router = null });
        defer hooks.destroy();
        fixture.agent.useLaneHooks(hooks);
        defer fixture.agent.useLaneHooks(null);
        const store_file = try std.fs.path.join(allocator, &.{ fixture.dir_path, "config", "permissions.json" });
        defer allocator.free(store_file);
        try fixture.agent.setPermissionsFile(store_file);
        if (skipped) {
            try permissions.setBypassIn(allocator, std.testing.io, store_file, fixture.session.project.root, true);
            fixture.agent.followPermissions(false);
        }
        try expectEqual(skipped, fixture.agent.bypassOn());
        const started_in = if (skipped) "bypassPermissions" else "default";
        // Whatever happens below, the stand-in is let go before the session
        // stops: one left waiting for its file would outlive the test (a
        // `.cmd` launcher's PowerShell is not killed with it).
        defer scratch.dir.writeFile(std.testing.io, .{ .sub_path = "plan-go", .data = "go" }) catch {};
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);
        log_buffer.clear();

        // What the project is before the plan turn: nothing may change it
        // until the person approves.
        const scene_before = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
        defer allocator.free(scene_before);
        const entities_before = fixture.session.world.entityCount();

        // Plan first in the agent picker, then the message — typed and
        // sent like any other.
        try fixture.clickTag(&harness, chat_pane.model_pill_tag);
        try fixture.clickTag(&harness, picker.plan_first_tag);
        try fixture.pressKey(&harness, .escape);
        try expect(!fixture.pane.picker.open);
        try fixture.send(&harness, "make a red ball bounce");
        try expect(fixture.hasNote("Plan first — the agent plans"));
        try expect(fixture.agent.planPending());
        const gate = fixture.agent.toolGate();
        try expect(gate.refuses(gate.ctx, "spawn"));
        try expect(gate.refuses(gate.ctx, "set_component"));
        try expect(!gate.refuses(gate.ctx, "list_entities"));

        // A write the CLI asks for before the plan is approved: denied at
        // once, and no card for anybody to click through.
        const handler = fixture.agent.approveHandler();
        const early = try handler.call(handler.ctx, allocator, .{ .tool_name = "Write", .input_json = "{\"file_path\":\"scripts/ball.lua\"}", .tool_use_id = "toolu_w" });
        defer allocator.free(early);
        try expect(std.mem.startsWith(u8, early, "{\"behavior\":\"deny\""));
        try fixture.settle(&harness, 3);
        for (fixture.pane.convo.entries.items) |entry| try expect(entry != .approval);
        // With every prompt skipped the CLI does not even ask: its own files
        // and shells are refused at the hook.
        try expectEqual(skipped, try hookRefuses(hooks, "Write", "{\"file_path\":\"scripts/ball.lua\",\"content\":\"x\"}"));
        try expectEqual(skipped, try hookRefuses(hooks, "Edit", "{\"file_path\":\"scripts/ball.lua\"}"));
        try expectEqual(skipped, try hookRefuses(hooks, "Bash", "{\"command\":\"rm -rf scripts\"}"));
        try expect(!try hookRefuses(hooks, "Write", "{\"file_path\":\"/home/someone/.claude/plans/ball.md\",\"content\":\"x\"}"));

        // The plan arrives as the plan card: its heading is the title.
        var first: BridgeCall = .{ .agent = fixture.agent, .tool_name = api.plan_tool_name, .input_json = plan_input };
        const first_thread = try std.Thread.spawn(.{}, BridgeCall.run, .{&first});
        var first_joined = false;
        defer if (!first_joined) first.abandon(first_thread);
        try fixture.waitFor(&harness, "the plan card", planCardShown);
        for (fixture.pane.convo.entries.items) |entry| switch (entry) {
            .plan => |plan| {
                try expectEqualStrings("Bouncing red ball", plan.title);
                try expect(std.mem.indexOf(u8, plan.body, "RigidBody") != null);
            },
            else => {},
        };
        try fixture.expectLintClean(&harness, "plan card");
        try maybeShot(&harness, "plan_card");

        // Reject: the CLI hears no, and the gate stays shut.
        try fixture.clickText(&harness, "Reject");
        first_thread.join();
        first_joined = true;
        defer if (first.reply) |reply| allocator.free(reply);
        try expect(std.mem.indexOf(u8, first.reply orelse return error.NoReply, "\"behavior\":\"deny\"") != null);
        try expect(std.mem.indexOf(u8, first.reply.?, "rejected this plan") != null);
        try expect(fixture.hasNote("Plan rejected — \"Bouncing red ball\". Nothing was changed."));
        try expect(!planCardShown(fixture));
        try expect(fixture.agent.planPending());
        try expect(gate.refuses(gate.ctx, "spawn"));

        // The plan again — and Approve.
        var second: BridgeCall = .{ .agent = fixture.agent, .tool_name = api.plan_tool_name, .input_json = plan_input };
        const second_thread = try std.Thread.spawn(.{}, BridgeCall.run, .{&second});
        var second_joined = false;
        defer if (!second_joined) second.abandon(second_thread);
        try fixture.waitFor(&harness, "the plan card again", planCardShown);
        // Up to this click nothing in the project changed.
        const scene_during = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
        defer allocator.free(scene_during);
        try expectEqualStrings(scene_before, scene_during);
        try expectEqual(entities_before, fixture.session.world.entityCount());
        try fixture.clickText(&harness, "Approve");
        second_thread.join();
        second_joined = true;
        defer if (second.reply) |reply| allocator.free(reply);
        const approved = second.reply orelse return error.NoReply;
        try expect(std.mem.indexOf(u8, approved, "\"behavior\":\"allow\"") != null);
        // …and the CLI is told to leave plan mode for the one it started in.
        var mode_buffer: [128]u8 = undefined;
        try expect(std.mem.indexOf(u8, approved, try std.fmt.bufPrint(&mode_buffer, "{{\"type\":\"setMode\",\"mode\":\"{s}\",\"destination\":\"session\"}}", .{started_in})) != null);
        try expect(fixture.hasNote("Plan approved — \"Bouncing red ball\""));
        // The gate is open for the rest of the turn.
        try expect(!fixture.agent.planPending());
        try expect(!gate.refuses(gate.ctx, "spawn"));
        try expect(!try hookRefuses(hooks, "Write", "{\"file_path\":\"scripts/ball.lua\",\"content\":\"x\"}"));

        // The turn ends; the session goes back to the mode it was spawned in.
        try scratch.dir.writeFile(std.testing.io, .{ .sub_path = "plan-go", .data = "go" });
        try fixture.waitFor(&harness, "the plan turn's result", turnEnded);
        try expect(!fixture.pane.plan_turn);
        var lines: std.ArrayList([]u8) = .empty;
        defer freeLines(&lines);
        var waited: usize = 0;
        while (waited < 600) : (waited += 1) {
            for (lines.items) |line| allocator.free(line);
            lines.clearRetainingCapacity();
            try stdinEchoes(&lines);
            if (lines.items.len >= 3) break;
            try fixture.settle(&harness, 1);
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
        if (lines.items.len < 3) {
            for (lines.items) |line| std.debug.print("  stdin: {s}\n", .{line});
            return error.CliSawTooLittle;
        }
        // What the CLI read, in order: plan mode, the message, plan mode off.
        try expect(std.mem.indexOf(u8, lines.items[0], "set_permission_mode") != null);
        try expect(std.mem.indexOf(u8, lines.items[0], "\"plan\"") != null);
        try expect(std.mem.indexOf(u8, lines.items[1], "\"type\":\"user\"") != null);
        try expect(std.mem.indexOf(u8, lines.items[2], "set_permission_mode") != null);
        try expect(std.mem.indexOf(u8, lines.items[2], started_in) != null);
        try expect(fixture.hasNote("$0.02 · 5.0 s · no tools"));
        try fixture.expectLintClean(&harness, "after the plan turn");
    };
}

// ─── Your edits get their own checkpoint ────────────────────────────────────

/// The hand-edit turn's one result: what the turn's checkpoint is named after.
const hand_edit_result_line =
    \\{"type":"result","subtype":"success","is_error":false,"result":"Wrote a file of my own.","num_turns":1,"total_cost_usd":0.01,"duration_ms":1000,"session_id":"turn-session"}
;

/// Write `data` to `relative` in the project the way another text editor
/// does: straight to the folder, no engine in between.
fn writeByHand(fixture: *Fixture, relative: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ fixture.session.project.root, relative });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

/// `git <args>` in the project; its stdout, the caller's to free.
fn git(fixture: *Fixture, argv: []const []const u8) ![]u8 {
    const result = try @import("../util/git_process.zig").run(allocator, std.testing.io, fixture.session.project.root, argv);
    defer allocator.free(result.stderr);
    return result.stdout;
}

test "a hand edit made before a turn is the person's own checkpoint: the turn's holds only what changed during it, and its Undo keeps the hand edit" {
    // Finding F17 of the first-hour walk (2026-12-05): the turn's checkpoint
    // was `git add -A`, so a file the person had edited in another editor
    // went into the agent's commit and "Undo this turn" took it away too. The
    // the rule: "Your edits get their own" (docs/HISTORY.md -> "Your
    // changes before a turn").
    var harness = try openHarness(1, 1000, 900);
    defer harness.deinit();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const scratch_len = try scratch.dir.realPath(std.testing.io, &path_buffer);
    const go = try std.fs.path.join(allocator, &.{ path_buffer[0..scratch_len], "go" });
    defer allocator.free(go);
    const cli = try writeStandIn(scratch.dir, path_buffer[0..scratch_len], "hand-edit-claude", &.{
        .{ .out = init_line },
        .echo_stdin,
        .{ .wait_file = go },
        .{ .out = hand_edit_result_line },
    });
    defer allocator.free(cli);
    const fixture = try Fixture.create(cli);
    defer fixture.destroy();
    try fixture.agent.spawn();
    try fixture.waitFor(&harness, "the stand-in's init", isReady);

    // The person's edit, made by hand before the turn; then the turn, during
    // which the agent (a process of its own, like the real CLI) writes its file.
    try writeByHand(fixture, "notes.txt", "my own words\n");
    try fixture.send(&harness, "add a file of your own");
    try writeByHand(fixture, "agent.txt", "the agent's words\n");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = go, .data = "" });
    try fixture.waitFor(&harness, "the turn's result", turnEnded);

    // Two checkpoints, each holding only its own file.
    const turn = try git(fixture, &.{ "git", "show", "--format=%s", "--name-only", "HEAD" });
    defer allocator.free(turn);
    try expectEqualStrings("agent: Wrote a file of my own.\n\nagent.txt\n", turn);
    const mine = try git(fixture, &.{ "git", "show", "--format=%s", "--name-only", "HEAD~1" });
    defer allocator.free(mine);
    try expectEqualStrings("edit: " ++ chat_pane.your_changes_caption ++ "\n\nnotes.txt\n", mine);
    var boundary: ?usize = null;
    for (fixture.pane.convo.entries.items, 0..) |entry, index| {
        if (entry == .checkpoint) boundary = index;
    }
    try expectEqualStrings("Turn 1 · 1 file changed", fixture.pane.convo.entries.items[boundary orelse return error.NoCheckpoint].checkpoint.label);

    // Undo the turn: the agent's file goes, the person's edit stays.
    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer ops.Session.freeUndoResult(allocator, undone);
    try expectEqualStrings("Wrote a file of my own.", undone.caption());
    try std.testing.expectError(error.FileNotFound, fixture.session.project.readFile(allocator, "agent.txt", 1024));
    const kept = try fixture.session.project.readFile(allocator, "notes.txt", 1024);
    defer allocator.free(kept);
    try expectEqualStrings("my own words\n", kept);
}

/// Open while the stand-in test processes may finish.
var tests_gate: std.atomic.Value(bool) = .init(false);

fn heldLaunch(gpa: std.mem.Allocator, _: std.Io, _: @import("../ops/test_children.zig").Command, file: []const u8) anyerror![]u8 {
    while (!tests_gate.load(.acquire)) std.Thread.yield() catch {};
    return std.fmt.allocPrint(gpa, "{{\"passed\":1,\"failed\":0,\"skipped\":0,\"cases\":[{{\"name\":\"held\",\"file\":\"{s}\",\"outcome\":\"passed\",\"duration_ms\":1,\"message\":\"\",\"frame\":0,\"events\":[]}}]}}", .{file});
}

test "/test leaves the frame alone: it says it is running, and its card comes when it is done" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const fixture = try Fixture.create(null);
    defer fixture.destroy();
    const session = fixture.session;
    session.play_tests.exe_buffer[0..4].* = "/exe".*;
    session.play_tests.exe_len = 4;
    session.play_tests.launch = heldLaunch;
    tests_gate.store(false, .release);
    _ = session.pump();
    fixture.pane.runTests("");
    fixture.pane.pumpAgent();
    try expect(fixture.hasNote("Running the play tests"));
    try expect(fixture.pane.test_card == null);
    tests_gate.store(true, .release);
    var spins: u32 = 0;
    while (fixture.pane.test_card == null) : (spins += 1) {
        if (spins > 20_000_000) return error.NoCard;
        _ = session.pump();
        fixture.pane.pumpAgent();
        std.Thread.yield() catch {};
    }
    const card = fixture.pane.convo.testRunAt(fixture.pane.test_card.?).?;
    try expect(card.passed >= 1);
}
