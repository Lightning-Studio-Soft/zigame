//! **When the agent compacts**:
//! the session starts its CLI with the person's compaction
//! window — 300k unless they chose another in Settings → General → Agent,
//! none for Auto — and a changed setting reaches a running, idle CLI at once
//! by restarting it on its own conversation (`--resume`), the way the model
//! picker does; a busy one waits for its turn to end. Every CLI here is a
//! stand-in script that prints what it was started with — no paid turn.
const std = @import("std");
const builtin = @import("builtin");
const agent_session = @import("agent_session.zig");
const settings = @import("settings.zig");
const agent = @import("../agent/agent.zig");
const claude = @import("../agent/claude.zig");
const stream = @import("../agent/stream.zig");
const codex = @import("../agent/codex.zig");
const Project = @import("../project/project.zig").Project;
const ops = @import("../ops/ops.zig");
const ChatPane = @import("chat_pane.zig").ChatPane;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const api = agent.api;
const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

const init_line =
    \\{"type":"system","subtype":"init","session_id":"fake-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read"]}
;

/// A project in a temp directory, stand-in CLIs beside it, and an inherited
/// environment with no window in it (whatever the shell running the tests says).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: Project,
    person: std.process.Environ.Map,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Compact", .{ .git = false });
        errdefer project.deinit();
        var person = (try claude.processEnvironMap(allocator)) orelse std.process.Environ.Map.init(allocator);
        _ = person.swapRemove(claude.auto_compact_variable);
        return .{ .tmp = tmp, .root = root, .project = project, .person = person };
    }

    fn deinit(self: *Fixture) void {
        self.person.deinit();
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A stand-in that prints its argv and the window it was given on
    /// stderr, then `stdout_lines`, then waits for its stdin to close (a live
    /// session between turns; a Codex turn reads its prompt). Caller frees.
    fn writeCli(self: *Fixture, name: []const u8, stdout_lines: []const []const u8) ![]u8 {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        const file_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, if (is_windows) ".cmd" else "" });
        defer allocator.free(file_name);
        if (is_windows) {
            try text.writer.writeAll("@echo off\r\necho ARGS %* 1>&2\r\necho WINDOW=%" ++ claude.auto_compact_variable ++ "% 1>&2\r\n");
            for (stdout_lines) |line| try text.writer.print("echo {s}\r\n", .{line});
            try text.writer.writeAll(stream.fake_cli_wait_cmd);
        } else {
            try text.writer.writeAll("#!/bin/sh\necho ARGS \"$@\" >&2\necho \"WINDOW=$" ++ claude.auto_compact_variable ++ "\" >&2\n");
            for (stdout_lines) |line| try text.writer.print("echo '{s}'\n", .{line});
            try text.writer.writeAll(stream.fake_cli_wait_sh);
        }
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = text.written() });
        if (!is_windows) try self.tmp.dir.setFilePermissions(std.testing.io, file_name, @fromBackingInt(@intCast(0o755)), .{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPathFile(std.testing.io, file_name, &buffer);
        return allocator.dupe(u8, buffer[0..length]);
    }

    /// A session over this project whose only installed CLI is `provider` at
    /// `executable`, inheriting `person` rather than this process's environment.
    fn session(self: *Fixture, provider: api.Provider, executable: []const u8) !*AgentSession {
        const live = try AgentSession.createWith(allocator, &self.project, .{}, .{
            .provider = provider,
            .executable = try allocator.dupe(u8, executable),
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        });
        errdefer live.destroy();
        try live.setMcpUrl("http://127.0.0.1:1/mcp");
        switch (live.host) {
            .claude => |host| host.options.environ = &self.person,
            else => {},
        }
        return live;
    }
};

/// What a stand-in said at its start: its argv and its window (empty: none).
const Start = struct {
    args: []u8,
    window: []u8,
    /// Its turn's `result` arrived in the same polls (a Codex turn's process
    /// ends as soon as it has read its prompt).
    ended: bool = false,

    fn deinit(self: Start) void {
        allocator.free(self.args);
        allocator.free(self.window);
    }
};

/// What a stand-in has said of its start so far.
const Partial = struct {
    args: ?[]u8 = null,
    window: ?[]u8 = null,
    ended: bool = false,

    fn deinit(self: *Partial) void {
        if (self.args) |text| allocator.free(text);
        if (self.window) |text| allocator.free(text);
        self.* = .{};
    }

    /// One poll; the start once both lines are in (the caller owns it then).
    fn poll(self: *Partial, live: *AgentSession) !?Start {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| {
                const trimmed = std.mem.trim(u8, line, " \r\n");
                if (self.args == null and std.mem.startsWith(u8, trimmed, "ARGS")) self.args = try allocator.dupe(u8, trimmed);
                if (self.window == null and std.mem.startsWith(u8, trimmed, "WINDOW=")) self.window = try allocator.dupe(u8, trimmed["WINDOW=".len..]);
            },
            .result => self.ended = true,
            else => {},
        };
        if (self.args == null or self.window == null) return null;
        const start: Start = .{ .args = self.args.?, .window = self.window.?, .ended = self.ended };
        self.* = .{};
        return start;
    }
};

/// Poll until a stand-in has printed its argv and its window, with no
/// deadline.
fn nextStart(live: *AgentSession) !Start {
    var partial: Partial = .{};
    defer partial.deinit();
    var patience: Patience = .start(std.testing.io, "a stand-in's argv and window");
    while (true) {
        if (try partial.poll(live)) |start| return start;
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
}

/// Whether no stand-in started within `window_ms`: a check that something
/// did NOT happen, whose fixed window a slow machine only makes easier.
fn noStartWithin(live: *AgentSession, window_ms: usize) !bool {
    var partial: Partial = .{};
    defer partial.deinit();
    var waited: usize = 0;
    while (waited < window_ms) : (waited += 10) {
        if (try partial.poll(live)) |start| {
            start.deinit();
            return false;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    return partial.args == null and partial.window == null;
}

test "a session starts Claude Code with the 300k window by default, and with none on Auto" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("window-claude", &.{init_line});
    defer allocator.free(cli);

    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    try expectEqual(@as(?u32, settings.default_agent_compact_tokens), live.auto_compact_tokens);
    try live.spawn();
    const first = try nextStart(live);
    defer first.deinit();
    try expectEqualStrings("300000", first.window);

    // Auto: the CLI's own window — nothing in its environment at all.
    live.stop();
    live.auto_compact_tokens = null;
    try live.spawn();
    const auto = try nextStart(live);
    defer auto.deinit();
    try expectEqualStrings("", auto.window);
}

test "a changed window restarts an idle running CLI on its own conversation; a busy one waits for its turn" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("follow-claude", &.{init_line});
    defer allocator.free(cli);
    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    // A conversation something was said in: only such a one is resumed.
    try live.rememberSessionId("fake-session-1");
    try live.saveState();
    try live.spawn();
    const first = try nextStart(live);
    first.deinit();
    // The init names the conversation the restart must resume.
    var patience: Patience = .start(std.testing.io, "the stand-in's init");
    while (live.session_id == null or !std.mem.eql(u8, live.session_id.?, "fake-session-1")) {
        const events = try live.poll(allocator);
        live.freeEvents(allocator, events);
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }

    // The same window every frame: nothing happens.
    live.followAutoCompact(settings.default_agent_compact_tokens, false);
    try expect(try noStartWithin(live, 300));

    // Changed mid-turn: kept for later, the turn is not cut short.
    live.followAutoCompact(400_000, true);
    try expectEqual(@as(?u32, 400_000), live.auto_compact_tokens);
    try expect(try noStartWithin(live, 300));
    try expect(live.isRunning());

    // The turn ended: the CLI restarts on the same conversation with the new window.
    live.followAutoCompact(400_000, false);
    const restarted = try nextStart(live);
    defer restarted.deinit();
    try expectEqualStrings("400000", restarted.window);
    try expect(std.mem.indexOf(u8, restarted.args, "--resume fake-session-1") != null);

    // Once: the next frames see the window it already runs with.
    live.followAutoCompact(400_000, false);
    try expect(try noStartWithin(live, 300));
}

test "a window set while no CLI runs waits for the next start" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("idle-claude", &.{init_line});
    defer allocator.free(cli);
    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    live.followAutoCompact(200_000, false);
    try expect(!live.isRunning());
    try live.spawn();
    const start = try nextStart(live);
    defer start.deinit();
    try expectEqualStrings("200000", start.window);
}

test "a Codex turn passes the window as model_auto_compact_token_limit, and Auto passes none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("window-codex", &.{});
    defer allocator.free(cli);
    const live = try fixture.session(.codex, cli);
    defer live.destroy();
    try live.spawn();
    try live.send(.{ .text = "hello" });
    const turn = try nextStart(live);
    defer turn.deinit();
    try expect(std.mem.indexOf(u8, turn.args, codex.auto_compact_key ++ "=300000") != null);

    // Auto, followed while idle: the session reopens on its thread and the
    // next turn carries no limit.
    if (!turn.ended) try drainUntilExited(live);
    live.followAutoCompact(null, false);
    try live.send(.{ .text = "again" });
    const bare = try nextStart(live);
    defer bare.deinit();
    try expect(std.mem.indexOf(u8, bare.args, codex.auto_compact_key) == null);
}

/// Poll until the running Codex turn has finished (its `result`), with no
/// deadline.
fn drainUntilExited(live: *AgentSession) !void {
    var patience: Patience = .start(std.testing.io, "the stand-in Codex's turn to end");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .result => return,
            else => {},
        };
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
}

test "the chat hands the person's compaction window to its agent every frame, so a change needs no editor restart" {
    // The shell hands the chat its settings store each frame (as it does the
    // preview's), and `pumpAgent` passes the window on; a CLI that is not
    // running only keeps it for its next start.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude, "C:/fake/zigame-compact-follow.exe");
    defer live.destroy();
    const session = try ops.Session.open(allocator, std.testing.io, fixture.root);
    defer session.deinit();
    var pane = ChatPane.initLive(allocator, session, live);
    defer pane.deinit();
    const file = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame", "editor-test.json" });
    defer allocator.free(file);
    var store = settings.Store.loadPath(allocator, file);
    defer store.deinit();
    pane.settings_store = &store;

    store.current.agent_compact_tokens = 400_000;
    pane.pumpAgent();
    try expectEqual(@as(?u32, 400_000), live.auto_compact_tokens);

    store.current.agent_compact_tokens = null; // Auto
    pane.pumpAgent();
    try expectEqual(@as(?u32, null), live.auto_compact_tokens);
}

test "the standing instructions keep DESIGN.md current across a compaction, within the 3 KiB budget" {
    const text = try agent_session.renderSystemPrompt(allocator, "Compact");
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "after a compaction") != null);
    try expect(std.mem.indexOf(u8, text, "pass plan") != null);
    try expect(text.len <= 3 * 1024);
}
