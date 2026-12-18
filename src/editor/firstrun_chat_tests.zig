//! **What the chat offers after a turn, and what it tells the agent** — two
//! findings of the clean-account live gate (2026-09-27, captures
//! `p14live/clean/p16/`), through the real chat pane at 1.0 and 1.75 over a
//! stand-in CLI that prints what Claude Code prints (no paid turn):
//!
//! - after a sign-in error the next steps were "Fix the error" (a paid turn
//!   that fails the same way) and "Take a screenshot" (`24-after-send.png`);
//!   after a rollback they still offered "Undo this turn" for a turn that was
//!   no longer the head (`48-rolled-back.png`).
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const stream = agent_mod.stream;
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const Patience = @import("../harness/patience.zig").Patience;

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const is_windows = builtin.os.tag == .windows;

const scales = [_]f32{ 1, 1.75 };
const claude_index = @backingInt(agent_mod.Provider.claude);

// ─── A stand-in CLI (the shape `chat_turn_tests.zig` uses) ──────────────────

const Step = union(enum) {
    /// Print a stream-json line on stdout.
    out: []const u8,
    /// Read one stdin line (a turn) and write the whole of it to this file:
    /// written beside it and renamed, so once the file is there it is whole
    /// (a test waits for it to appear).
    stdin_to_file: []const u8,
    /// Wait until this file exists (the test's "go on").
    wait_file: []const u8,
};

/// Write a stand-in `claude` that runs `steps`, then waits for stdin to
/// close. Returns its absolute path (the caller frees it). PowerShell on
/// Windows: `cmd`'s `set /p` reads a long line in pieces.
fn writeStandIn(dir: std.Io.Dir, dir_path: []const u8, name: []const u8, steps: []const Step) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const writer = &text.writer;
    if (is_windows) {
        for (steps) |step| switch (step) {
            .out => |line| try writer.print("[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()\r\n", .{line}),
            .stdin_to_file => |path| {
                try writer.writeAll(stream.fake_cli_read_ps);
                try writer.print("[IO.File]::WriteAllText('{s}.part', $l); Move-Item -Force -LiteralPath '{s}.part' -Destination '{s}'\r\n", .{ path, path, path });
            },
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
        .stdin_to_file => |path| {
            try writer.writeAll(stream.fake_cli_read_sh);
            try writer.print("printf '%s' \"$l\" > '{s}.part' && mv '{s}.part' '{s}'\n", .{ path, path, path });
        },
        .wait_file => |path| try writer.print("while [ ! -f '{s}' ]; do sleep 0.05; done\n", .{path}),
    };
    try writer.writeAll("while read l; do :; done\n");
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text.written() });
    try dir.setFilePermissions(std.testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ dir_path, name });
}

const init_line =
    \\{"type":"system","subtype":"init","session_id":"firstrun-session","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read","mcp__zigame__spawn"]}
;
/// What Claude Code 2.1.283 answered the live gate's first turn, signed out.
const signed_out_result_line =
    \\{"type":"result","subtype":"success","is_error":true,"result":"Not logged in - Please run /login","num_turns":1,"total_cost_usd":0,"duration_ms":100,"session_id":"firstrun-session"}
;
const changed_result_line =
    \\{"type":"result","subtype":"success","is_error":false,"result":"Added a script.","num_turns":2,"total_cost_usd":0.02,"duration_ms":4000,"session_id":"firstrun-session"}
;

// ─── The pane over a live session ───────────────────────────────────────────

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    /// A git project and a Claude session over the stand-in `cli`.
    fn create(cli: []const u8) !*Fixture {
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
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "First run", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, if (provider == .claude) cli else "C:/fake/zigame-firstrun-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.* = .{ .tmp = tmp, .dir_path = dir_path, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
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

    /// Draw frames until `ready`, however long the stand-in takes.
    fn waitFor(self: *Fixture, harness: *Harness, what: []const u8, comptime ready: fn (*Fixture) bool) !void {
        var patience: Patience = .start(std.testing.io, what);
        while (true) {
            try harness.settle(self, 1);
            if (ready(self)) return;
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
    }

    fn clickTag(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try harness.settle(self, 3);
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
        try harness.settle(self, 3);
    }

    /// Type `text` into the composer and press Enter — how a person sends.
    fn send(self: *Fixture, harness: *Harness, text: []const u8) !void {
        try self.clickTag(harness, chat_pane.composer_tag);
        try harness.open();
        try harness.typeText(text);
        self.draw();
        try harness.close();
        try harness.settle(self, 1);
        try harness.open();
        try harness.pressKey(.enter);
        self.draw();
        try harness.close();
        try harness.settle(self, 2);
    }

    /// Where the chip that says `label` is drawn, as its tag.
    fn chipTag(self: *const Fixture, label: []const u8) ?[]const u8 {
        for (self.pane.suggestions.slice(), 0..) |chip, index| {
            if (std.mem.eql(u8, chip.label(), label)) return ChatPane.suggestion_tags[index];
        }
        return null;
    }

    /// Whether the chips say exactly `labels`, in order.
    fn chipsSay(self: *const Fixture, labels: []const []const u8) bool {
        const chips = self.pane.suggestions.slice();
        if (chips.len != labels.len) return false;
        for (chips, labels) |chip, label| {
            if (!std.mem.eql(u8, chip.label(), label)) return false;
        }
        return true;
    }

    fn printChips(self: *const Fixture, scale: f32, when: []const u8) void {
        std.debug.print("@{d}: {s} the chips are:", .{ scale, when });
        for (self.pane.suggestions.slice()) |chip| std.debug.print(" \"{s}\"", .{chip.label()});
        std.debug.print("\n", .{});
    }

    /// Whether the tagged widget sits wholly inside the message list's
    /// visible region this frame.
    fn onScreen(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        const list = dvui.tagGet(chat_pane.messages_tag) orelse return false;
        const found = dvui.tagGet(tag) orelse return false;
        if (!found.visible) return false;
        return found.rect.y >= list.rect.y - 0.5 and found.rect.y + found.rect.h <= list.rect.y + list.rect.h + 0.5;
    }
};

fn openHarness(scale: f32, width: f32, height: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
    harness.scale = scale;
    return harness;
}

fn expectLintClean(fixture: *Fixture, harness: *Harness, label: []const u8) !void {
    try harness.open();
    try harness.moveTo(1, 1);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("first run chat ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len);
}

fn isReady(fixture: *Fixture) bool {
    return fixture.agent.status == .ready;
}

fn turnEnded(fixture: *Fixture) bool {
    return !fixture.pane.busy and fixture.pane.turn >= 1;
}

/// A scratch folder beside the project for the stand-in and its files.
const Scratch = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Scratch {
        var scratch: Scratch = .{ .tmp = std.testing.tmpDir(.{}) };
        scratch.len = try scratch.tmp.dir.realPath(std.testing.io, &scratch.buffer);
        return scratch;
    }

    fn path(self: *const Scratch) []const u8 {
        return self.buffer[0..self.len];
    }

    fn file(self: *const Scratch, out: []u8, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(out, "{s}{c}{s}", .{ self.path(), std.fs.path.sep, name });
    }

    fn deinit(self: *Scratch) void {
        self.tmp.cleanup();
    }
};

test "after a sign-in error the next steps are Sign in and Check again, and Sign in opens the card's row" {
    for (scales) |scale| {
        var harness = try openHarness(scale, 560, 760);
        defer harness.deinit();
        var scratch = try Scratch.init();
        defer scratch.deinit();
        var turn_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cli = try writeStandIn(scratch.tmp.dir, scratch.path(), "signed-out-claude", &.{
            .{ .out = init_line },
            .{ .stdin_to_file = try scratch.file(&turn_buffer, "turn.txt") },
            .{ .out = signed_out_result_line },
        });
        defer allocator.free(cli);
        const fixture = try Fixture.create(cli);
        defer fixture.destroy();
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);

        try fixture.send(&harness, "Make a red ball bounce on the ground");
        try fixture.waitFor(&harness, "the signed-out result", turnEnded);
        try harness.settle(fixture, 4);
        try expect(fixture.pane.auth_error);

        if (!fixture.chipsSay(&.{ "Sign in", "Check again" })) {
            fixture.printChips(scale, "after a sign-in error");
            return error.WrongNextSteps;
        }
        try expectLintClean(fixture, &harness, "signed out");

        // Sign in: the card's row, on screen, armed for its confirming click.
        try fixture.clickTag(&harness, fixture.chipTag("Sign in") orelse return error.NoSignInChip);
        try harness.settle(fixture, 6);
        try expect(fixture.pane.sign_in_armed_until[claude_index] > fixture.ctx.now);
        try expect(try fixture.onScreen(&harness, chat_pane.setup_sign_in_tags[claude_index]));
        try expectLintClean(fixture, &harness, "Sign in chip");
    }
}

test "after a rollback the next steps drop Undo this turn: that turn is no longer the head" {
    for (scales) |scale| {
        var harness = try openHarness(scale, 560, 760);
        defer harness.deinit();
        var scratch = try Scratch.init();
        defer scratch.deinit();
        var turn_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var go_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const go_path = try scratch.file(&go_buffer, "go");
        const cli = try writeStandIn(scratch.tmp.dir, scratch.path(), "script-claude", &.{
            .{ .out = init_line },
            .{ .stdin_to_file = try scratch.file(&turn_buffer, "turn.txt") },
            .{ .wait_file = go_path },
            .{ .out = changed_result_line },
        });
        defer allocator.free(cli);
        const fixture = try Fixture.create(cli);
        defer fixture.destroy();
        // Let the stand-in go whatever happens, before the session stops.
        defer scratch.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "go", .data = "go" }) catch {};
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);

        // A turn that adds a script: the turn's checkpoint commits it.
        try fixture.send(&harness, "Add a script");
        try fixture.session.project.writeFile("scripts/turn.lua", "function on_update(self, dt) end\n");
        try scratch.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "go", .data = "go" });
        try fixture.waitFor(&harness, "the turn's result", turnEnded);
        try harness.settle(fixture, 4);
        if (fixture.chipTag("Undo this turn") == null) {
            fixture.printChips(scale, "after a turn that changed a file");
            return error.NoUndoChip;
        }

        // The person rolls back to the project's first commit (/history's
        // Roll back, through the same op), keeping the script aside.
        {
            const log = try fixture.session.ops().history(allocator, .{});
            defer log.deinit();
            const first = log.checkpoints[log.checkpoints.len - 1].id;
            const rolled = try fixture.session.ops().rollback(allocator, .{ .id = first, .choices = .{ .deleted = .keep_aside } });
            rolled.deinit();
        }
        try harness.settle(fixture, 4);
        if (fixture.chipTag("Undo this turn") != null) {
            fixture.printChips(scale, "after a rollback");
            return error.StaleUndoChip;
        }
        // Nor does the turn's row in the transcript still count as the one
        // Undo reverts.
        try expect(fixture.pane.latest_checkpoint == null);
        try expectLintClean(fixture, &harness, "rolled back");
    }
}

/// The file `watchedFileExists` waits for (a test sets it first).
var watched_file: []const u8 = "";

fn watchedFileExists(_: *Fixture) bool {
    std.Io.Dir.cwd().access(std.testing.io, watched_file, .{}) catch return false;
    return true;
}

test "a turn sent while the game plays tells the agent its edits reach the scene and not to stop the game" {
    // The live gate (35-blue-*.png): during Play the person typed "make it
    // blue"; the agent set it blue, then called `stop` itself — "anything
    // changed during play is lost on Stop", false since D31 (the agent's
    // component edits while playing also reach the scene Stop restores).
    var harness = try openHarness(1, 560, 760);
    defer harness.deinit();
    var scratch = try Scratch.init();
    defer scratch.deinit();
    var stopped_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var playing_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const stopped_turn = try scratch.file(&stopped_buffer, "stopped-turn.txt");
    const playing_turn = try scratch.file(&playing_buffer, "playing-turn.txt");
    const idle_result =
        \\{"type":"result","subtype":"success","is_error":false,"result":"Done.","num_turns":1,"total_cost_usd":0.01,"duration_ms":900,"session_id":"firstrun-session"}
    ;
    const cli = try writeStandIn(scratch.tmp.dir, scratch.path(), "context-claude", &.{
        .{ .out = init_line },
        .{ .stdin_to_file = stopped_turn },
        .{ .out = idle_result },
        .{ .stdin_to_file = playing_turn },
        .{ .out = idle_result },
    });
    defer allocator.free(cli);
    const fixture = try Fixture.create(cli);
    defer fixture.destroy();
    try fixture.agent.spawn();
    try fixture.waitFor(&harness, "the stand-in's init", isReady);

    // Stopped: the context says so, and says nothing about edits while playing.
    try fixture.send(&harness, "what is in the scene?");
    try fixture.waitFor(&harness, "the first result", turnEnded);
    const stopped = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, stopped_turn, allocator, .limited(1 << 20));
    defer allocator.free(stopped);
    if (std.mem.indexOf(u8, stopped, "the game is stopped") == null) {
        std.debug.print("the turn sent while stopped read: {s}\n", .{stopped[0..@min(stopped.len, 400)]});
        return error.NoPlayState;
    }
    try expect(std.mem.indexOf(u8, stopped, "do not stop the game") == null);

    // Playing: the sentence is in what the CLI read on its stdin.
    try fixture.session.ops().setPlayState(.playing);
    try fixture.send(&harness, "make it blue");
    watched_file = playing_turn;
    try fixture.waitFor(&harness, "the playing turn to reach the CLI", watchedFileExists);
    try fixture.session.ops().setPlayState(.stopped);
    const playing = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, playing_turn, allocator, .limited(1 << 20));
    defer allocator.free(playing);
    if (std.mem.indexOf(u8, playing, "do not stop the game to make a change stick") == null) {
        std.debug.print("the turn sent while playing read: {s}\n", .{playing[0..@min(playing.len, 400)]});
        return error.NoPlayStateSentence;
    }
    try expect(std.mem.indexOf(u8, playing, "the game is playing") != null);
}
