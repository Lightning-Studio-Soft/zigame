//! **The person's edits reach the agent, headless** (docs/HISTORY.md → "The
//! edit trail"): the editor
//! as `ProjectRuntime` builds it — a Session, the agent session over the
//! gate 16 stand-in Claude Code (`gate16/agent.zig`), the MCP server with the
//! session's edit trail, the two panes — and one turn in which the agent
//! spawns a crate and writes a script with its own Write tool, then waits.
//! Meanwhile the person types a new X into the crate's position (the drawer's
//! own `commit`, what Enter in the field runs) and saves a file of their own
//! by hand. The agent's next call answers with what the person changed; its
//! `edit_trail` call lists the person's two changes and neither of its own.
//! No paid turn is spent; the stand-in's tools are real HTTP `tools/call`s.
//!
//! Whose a file is depends on what the EDITOR has seen of the agent's acts
//! (their windows are timed when it reads the CLI's lines), and the stand-in
//! CLI is a separate process whose lines a busy machine delays. So the test
//! waits on the editor, never on the stand-in's thread, and makes the late
//! line happen on purpose: the Write's answer is let through only after a
//! pause.
const std = @import("std");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const chat_pane = @import("chat_pane.zig");
const agent_session = @import("agent_session.zig");
const stand_in = @import("gate16/agent.zig");
const agent_mod = @import("../agent/agent.zig");
const mcp = @import("../mcp/server.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const edit_trail = @import("../ops/edit_trail.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const blender_background = @import("../ops/blender_background.zig");
const blocking_io = @import("../util/blocking_io.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const ChatPane = chat_pane.ChatPane;
const AgentSession = agent_session.AgentSession;
const Transform = components.Transform;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;

/// Longer than the trail's slack around the agent's acts, so the person's
/// file is not taken for the agent's (`EditTrail.window_slack_ms`).
const person_pause_ms: i64 = edit_trail.EditTrail.window_slack_ms + 300;

const agent_script =
    \\-- scripts/agent.lua: written by the agent's own Write tool.
    \\return {}
    \\
;
const person_script =
    \\-- scripts/notes.lua: saved by the person in their own text editor.
    \\return {}
    \\
;

/// The agent's turn: its own edits, a wait while the person works, then two
/// calls whose answers the test reads back. Its Write parks twice, so the test
/// decides what the editor has seen of it: the call before the file lands, and
/// the answer only when the test lets it through.
const turn: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "spawn", .arguments = "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[1.5,0.5,0]}}}" } },
        .{ .write = .{ .path = "scripts/agent.lua", .content = agent_script, .park_before_file = true, .park_before_answer = true } },
        .hold,
        .{ .tool = .{ .name = "list_scenes", .keep_reply = true } },
        .{ .tool = .{ .name = "edit_trail", .keep_reply = true } },
    },
    .reply = "Noted what you changed.",
    .total_cost_usd = 0.02,
    .duration_ms = 3_000,
};

/// The editor over a fresh project (`blender_turn_tests.zig` drives it too).
pub const Editor = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    cli_dir: []u8,
    mcp_url: []u8,
    session: *Session,
    agent: *AgentSession,
    server: *mcp.Server,
    scene: *ui_dump.Scene,
    harness: *Harness,
    model: stand_in.Model,

    pub fn init(harness: *Harness) !*Editor {
        if (!hasGit()) return error.SkipZigTest;
        const self = try allocator.create(Editor);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const cli_dir = try std.fs.path.join(allocator, &.{ buffer[0..length], "cli" });
        errdefer allocator.free(cli_dir);
        try Dir.cwd().createDirPath(io, cli_dir);

        var project = try Project.createWithOptions(allocator, root, "empty", "Trail", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const cli = try stand_in.writeStandIn(allocator, io, cli_dir);
        var discoveries: [agent_session.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = if (provider == .claude) cli else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();

        // The server's options as `ProjectRuntime.start` passes them.
        const server = try mcp.Server.start(allocator, .{
            .port = 0,
            .io = io,
            .project_dir = session.project.root,
            .approve = agent.approveHandler(),
            .gate = agent.toolGate(),
            .reminder = &agent.checkpoint_reminder,
            .edit_trail = &session.edit_trail,
            .job_note = .{ .ctx = &session.blender_jobs.news, .take = blender_background.takeNews },
        }, session.threadSafeOps());
        errdefer {
            session.mailbox.close();
            server.stop();
        }
        const mcp_url = try server.url(allocator);
        errdefer allocator.free(mcp_url);
        try agent.setMcpUrl(mcp_url);

        self.* = .{
            .tmp = tmp,
            .root = root,
            .cli_dir = cli_dir,
            .mcp_url = mcp_url,
            .session = session,
            .agent = agent,
            .server = server,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
            .model = .{ .allocator = allocator, .io = io, .dir_path = cli_dir, .project_root = root, .mcp_url = mcp_url },
        };
        self.scene.chat.deinit();
        self.scene.chat = ChatPane.initLive(allocator, session, agent);
        try agent.spawn();
        return self;
    }

    pub fn deinit(self: *Editor) void {
        var stop_dir = Dir.cwd().openDir(io, self.cli_dir, .{}) catch null;
        if (stop_dir) |*dir| {
            dir.writeFile(io, .{ .sub_path = stand_in.stop_file, .data = "stop" }) catch {};
            dir.close(io);
        }
        self.agent.host.claude.pending.cancelAll();
        self.session.mailbox.close();
        self.model.abandon();
        self.scene.destroy();
        self.agent.destroy();
        self.server.stop();
        self.session.deinit();
        allocator.free(self.mcp_url);
        allocator.free(self.cli_dir);
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One frame: the mailbox, the watcher and the agent's events, then both panes.
    fn frame(self: *Editor) !void {
        try self.harness.open();
        _ = self.session.pump();
        self.scene.chat.pumpAgent();
        self.scene.chat.direct_edits = &self.scene.preview.direct_edits;
        self.scene.draw();
        try self.harness.close();
    }

    /// Frames until `ready`, however long the stand-in takes; each minute it
    /// is still waiting it says where the trail stands.
    pub fn waitFor(self: *Editor, what: []const u8, comptime ready: fn (*Editor) bool) !void {
        var patience: Patience = .start(io, what);
        while (!ready(self)) {
            if (patience.due()) {
                const trail = &self.session.edit_trail;
                std.debug.print("  edit trail: {d} entries, {d} acts open, {d} closed, watcher {s}\n", .{
                    trail.len,
                    trail.open_len,
                    trail.closed_len,
                    if (self.session.watcher != null) "on" else "off",
                });
                if (trail.answerJson(allocator, 0, 3_000)) |json| {
                    defer allocator.free(json);
                    std.debug.print("{s}\n", .{json});
                } else |_| {}
            }
            try self.frame();
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
    }

    /// Frames for at least `ms` milliseconds.
    fn idle(self: *Editor, ms: i64) !void {
        const start = nowMs();
        while (nowMs() - start < ms) {
            try self.frame();
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
    }
};

fn hasGit() bool {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn agentReady(editor: *Editor) bool {
    return editor.agent.status == .ready;
}

fn modelHeld(editor: *Editor) bool {
    return editor.model.isHeld();
}

/// The agent's Write as the chat shows it: the turn's second call.
const write_call_id = "toolu_002";

/// The editor has seen the agent's Write begin: its act is open on the trail.
fn writeRunning(editor: *Editor) bool {
    const call = editor.scene.chat.convo.toolById(write_call_id) orelse return false;
    return call.status == .running;
}

/// The editor has seen the agent's Write answer: its act is closed.
fn writeAnswered(editor: *Editor) bool {
    const call = editor.scene.chat.convo.toolById(write_call_id) orelse return false;
    return call.status != .running;
}

/// Both of the person's changes are on the trail: the field and the file.
fn personDone(editor: *Editor) bool {
    return editor.session.edit_trail.len >= 2;
}

fn turnEnded(editor: *Editor) bool {
    return editor.model.finished() and !editor.scene.chat.busy;
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

test "edit trail: the person moves the agent's crate and saves a file while the agent works, and its next answer says so; edit_trail lists both and none of the agent's own" {
    const harness = try allocator.create(Harness);
    defer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, 1600, 900);
    defer harness.deinit();
    const editor = try Editor.init(harness);
    defer editor.deinit();
    try editor.waitFor("the CLI's init", agentReady);

    editor.scene.chat.sendTurn("add a crate and a script");
    try expect(editor.scene.chat.busy);
    try editor.model.start(&turn);
    // Claude Code prints a call before it acts: the agent's file lands once
    // the editor has seen its Write begin, so the file is the agent's.
    try editor.waitFor("the agent's Write to be called", modelHeld);
    try editor.waitFor("the editor to see the Write begin", writeRunning);
    editor.model.release();
    try editor.waitFor("the agent's file to land", modelHeld);
    // The Write's answer reaches the editor late, as a busy machine's line
    // does: a pause after the agent acted, and only then is it printed.
    try editor.idle(person_pause_ms);
    editor.model.release();
    try editor.waitFor("the agent to wait mid-turn", modelHeld);
    // The agent's acts end when the editor sees them end, so the person's
    // pause counts from there, never from what the agent's process did.
    try editor.waitFor("the editor to see the Write answer", writeAnswered);
    // The agent's own spawn and Write are behind it; the trail holds none.
    try std.testing.expectEqual(@as(usize, 0), editor.session.edit_trail.len);

    // Past the slack around the agent's last act, the person works.
    try editor.idle(person_pause_ms);
    const crate = editor.session.findEntityByName("Crate") orelse return error.NoCrate;
    const meta = &components.transform_mod.meta;
    const position = for (meta.fields) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, "position")) break descriptor;
    } else return error.NoPositionField;
    var staged = (editor.session.world.getComponent(crate, Transform) orelse return error.NoTransform).*;
    staged.position[0] = 3;
    editor.scene.preview.drawer.commit(editor.session, crate, meta, position, @ptrCast(&staged), .{ .lane = 0, .value = "3", .number = 3 });
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const notes = try std.fmt.bufPrint(&path_buffer, "{s}/scripts/notes.lua", .{editor.root});
    try Dir.cwd().writeFile(io, .{ .sub_path = notes, .data = person_script });
    try editor.waitFor("the person's two changes on the trail", personDone);

    const before = editor.scene.chat.turn;
    editor.model.release();
    try editor.waitFor("the turn's result", turnEnded);
    try editor.model.join();
    try expect(editor.scene.chat.turn > before);

    const kept = editor.model.keptReplies();
    const split = std.mem.indexOf(u8, kept, "{\"latest\"") orelse return error.NoTrailAnswer;
    const next_answer = kept[0..split];
    const trail_answer = kept[split..];
    // The agent's next answer: what the person changed, in a sentence.
    try expectContains(next_answer, edit_trail.EditTrail.marker);
    try expectContains(next_answer, "moved Crate to (3, 0.5, 0) (was (1.5, 0.5, 0))");
    try expectContains(next_answer, "created scripts/notes.lua on disk");
    // `edit_trail`: the two, by whom, and nothing of the agent's.
    try expectContains(trail_answer, "\"by\":\"person\"");
    try expectContains(trail_answer, "\"by\":\"disk\"");
    try std.testing.expectEqual(@as(usize, 2), count(trail_answer, "\"seq\":"));
    try expect(std.mem.indexOf(u8, trail_answer, "agent.lua") == null);
    try expect(std.mem.indexOf(u8, trail_answer, edit_trail.EditTrail.marker) == null);
    std.debug.print("edit trail: the agent's next answer carried {d} bytes of note\n", .{next_answer.len - (std.mem.indexOf(u8, next_answer, edit_trail.EditTrail.marker) orelse 0)});
}

// ─── The agent's lines and the watcher, frame by frame ─────────────────────

/// A project with a chat and no CLI behind it: a test folds the agent's lines
/// where a frame folds them (`ChatPane.foldEventForTest`, after
/// `Session.pump`) and says when the watcher has seen a file, so what lands in
/// which frame is the test's choice, never the machine's speed.
const Frames = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    agent: *AgentSession,
    pane: ChatPane,

    fn open(self: *Frames) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "fox" });
        errdefer allocator.free(self.root);
        var project = try Project.createWithOptions(allocator, self.root, "empty", "Fox", .{ .git = false });
        project.deinit();
        self.session = try Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        self.agent = try AgentSession.createWith(allocator, &self.session.project, .{ .provider = .claude }, .{
            .provider = .claude,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-edit-trail-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(.claude),
        });
        self.pane = .initLive(allocator, self.session, self.agent);
    }

    fn close(self: *Frames) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A file lands on disk and the watcher sees it settle: the next frame
    /// takes the change.
    fn lands(self: *Frames, rel: []const u8) !void {
        try self.session.project.writeFile(rel, "return {}\n");
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
    }

    /// The agent's Write is called, naming its file as Claude Code does: by
    /// its absolute path.
    fn writeCalled(self: *Frames, id: []const u8, rel: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        const input = try std.json.Stringify.valueAlloc(allocator, .{ .file_path = path, .content = "return {}\n" }, .{});
        defer allocator.free(input);
        try self.pane.foldEventForTest(.{ .tool_use = .{ .id = id, .name = "Write", .input_json = input } });
    }

    /// The agent's Write answers.
    fn writeAnswered(self: *Frames, id: []const u8) !void {
        try self.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = id, .content = "File created successfully", .is_error = false } });
    }

    /// Frames until the slack after every file written so far has passed,
    /// then one more: every change the watcher reported is judged by then.
    fn settle(self: *Frames) !void {
        const due = edit_trail_ops.nowMs(io) + edit_trail.EditTrail.window_slack_ms;
        while (edit_trail_ops.nowMs(io) <= due) {
            _ = self.session.pump();
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        _ = self.session.pump();
    }

    /// The trail as `edit_trail` answers it (the caller frees it).
    fn trail(self: *Frames) ![]u8 {
        return self.session.ops().editTrail(allocator, .{});
    }
};

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) return;
    std.debug.print("expected no \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestUnexpectedContains;
}

test "edit trail: the agent's file and its Write's call, read in one long frame, are the agent's; the person's save right after is the person's" {
    var frames: Frames = undefined;
    try frames.open();
    defer frames.close();
    if (frames.session.watcher == null) return error.SkipZigTest;
    // Claude Code prints the Write's call, then writes its file. The next
    // frame comes late, past the slack: in it the watcher's change is taken
    // first, then the CLI's line.
    try frames.lands("scripts/agent.lua");
    try std.Io.sleep(io, .fromMilliseconds(edit_trail.EditTrail.window_slack_ms + 100), .awake);
    _ = frames.session.pump();
    try frames.writeCalled("toolu_w1", "scripts/agent.lua");
    try frames.writeAnswered("toolu_w1");
    // The person saves another file the moment the Write has answered.
    try frames.lands("scripts/notes.lua");
    try frames.settle();

    const answer = try frames.trail();
    defer allocator.free(answer);
    try expectAbsent(answer, "agent.lua");
    try expectContains(answer, "created scripts/notes.lua on disk");
}

test "edit trail: the person's save of another file while the agent's Write waits for its answer is the person's" {
    var frames: Frames = undefined;
    try frames.open();
    defer frames.close();
    if (frames.session.watcher == null) return error.SkipZigTest;
    // The Write's call is read, and its answer comes late: a busy machine,
    // or the person still deciding on its approval card.
    try frames.writeCalled("toolu_w2", "scripts/agent.lua");
    try frames.lands("scripts/agent.lua");
    try frames.lands("scripts/notes.lua");
    try frames.settle();

    const answer = try frames.trail();
    defer allocator.free(answer);
    try expectContains(answer, "created scripts/notes.lua on disk");
    try expectAbsent(answer, "agent.lua");
    try frames.writeAnswered("toolu_w2");
}
