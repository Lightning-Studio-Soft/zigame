//! **Closing the editor** (docs/EDITOR.md -> "Closing the editor") with the
//! programs that make it slow: an agent CLI that ignores its closed stdin, a
//! turn under way, lanes' workers that never go. A real project runtime over
//! stand-ins, torn down as the frame loop does it, with a window that notes
//! when it was hidden.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const ops = @import("../ops/ops.zig");
const mcp = @import("../mcp/server.zig");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const shell_mod = @import("shell.zig");
const harness_mod = @import("pane_test_harness.zig");
const project_runtime = @import("project_runtime.zig");
const workers_mod = @import("../lanes/workers.zig");
const test_project = @import("../project/test_project.zig");
const picture_files = @import("../history/picture_files.zig");
const child_run = @import("../util/child_run.zig");
const git_process = @import("../util/git_process.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

const init_line = "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"closing-session\",\"model\":\"stand-in\",\"mcp_servers\":[{\"name\":\"zigame\",\"status\":\"connected\"}],\"tools\":[\"Read\"]}";
const last_words = "The last thing I said before the window went";
const words_line = "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"" ++ last_words ++ "\"}]},\"parent_tool_use_id\":null,\"session_id\":\"closing-session\"}";

/// Ignores its closed stdin and the signal, with a process of its own that
/// holds its pipes and writes `survived` if it is let go.
const sh_stubborn = "#!/bin/sh\ntrap '' TERM\necho '" ++ init_line ++ "'\n(while [ ! -e go ]; do sleep 0.05; done; echo > survived) &\nwait\n";
const ps_stubborn = "[Console]::Out.WriteLine('" ++ init_line ++ "'); [Console]::Out.Flush()\r\nwhile (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\nSet-Content -Path survived -Value x\r\n";

/// Goes on with its turn after its stdin closed, as Claude Code does, unless
/// it is told to stop it (its two startup questions come first).
const sh_mid_turn = "#!/bin/sh\necho '" ++ init_line ++ "'\nread one\nread two\nread turn\necho '" ++ words_line ++ "'\necho > said\n" ++
    "while read -r line; do case \"$line\" in *interrupt*) echo > told;; esac; done\nif [ -e told ]; then echo > ended; exit 0; fi\nwhile [ ! -e go ]; do sleep 0.05; done\n";
const ps_mid_turn = "[Console]::Out.WriteLine('" ++ init_line ++ "'); [Console]::Out.Flush()\r\n$null = [Console]::In.ReadLine()\r\n$null = [Console]::In.ReadLine()\r\n$null = [Console]::In.ReadLine()\r\n" ++
    "[Console]::Out.WriteLine('" ++ words_line ++ "'); [Console]::Out.Flush()\r\nSet-Content -Path said -Value x\r\n" ++
    "while ($true) { $line = [Console]::In.ReadLine(); if ($line -eq $null) { break }; if ($line -match 'interrupt') { Set-Content -Path told -Value x } }\r\n" ++
    "if (Test-Path told) { Set-Content -Path ended -Value x; exit 0 }\r\nwhile (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\n";

/// Ends once the call of ours it waits for was answered.
const sh_in_call = "#!/bin/sh\necho '" ++ init_line ++ "'\nwhile read -r line; do :; done\nwhile [ ! -e answered ]; do sleep 0.02; done\necho > ended\n";
const ps_in_call = "[Console]::Out.WriteLine('" ++ init_line ++ "'); [Console]::Out.Flush()\r\nwhile ([Console]::In.ReadLine() -ne $null) {}\r\nwhile (-not (Test-Path answered)) { Start-Sleep -Milliseconds 20 }\r\nSet-Content -Path ended -Value x\r\n";

/// A lane's worker that serves and never ends by itself.
const sh_worker = "#!/bin/sh\ntrap '' TERM\necho '{\"port\":1,\"pid\":1}'\nwhile [ ! -e ../go ]; do sleep 0.05; done\n";
const ps_worker = "[Console]::Out.WriteLine('{\"port\":1,\"pid\":1}'); [Console]::Out.Flush()\r\nwhile (-not (Test-Path ../go)) { Start-Sleep -Milliseconds 50 }\r\n";

/// The editor's window, as `project_runtime.close` uses it.
const FakeWindow = struct {
    hidden_ms: ?i64 = null,

    pub fn hide(self: *FakeWindow) void {
        self.hidden_ms = nowMs();
    }
};

/// Longer than a stand-in that ends by itself takes on a busy machine.
const patient_ms: i64 = 60_000;

fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// A project open in the editor, with a stand-in for its agent.
const Editor = struct {
    tmp: testing.TmpDir,
    /// The scratch folder; the project is `game` in it.
    base: []u8,
    root: []u8,
    harness: harness_mod.Harness,
    runtime: *project_runtime.ProjectRuntime,

    fn open(self: *Editor, posix: []const u8, windows: []const u8) !void {
        return self.openWith(posix, windows, .{});
    }

    fn openWith(self: *Editor, posix: []const u8, windows: []const u8, options: struct { git: bool = false }) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        self.base = try allocator.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        errdefer allocator.free(self.base);
        self.root = try std.fs.path.join(allocator, &.{ self.base, "game" });
        errdefer allocator.free(self.root);
        if (options.git) {
            try test_project.createWithGit(self.root, "empty", "Closing");
        } else {
            var made = try ops.Project.createWithOptions(allocator, self.root, "empty", "Closing", .{ .git = false });
            made.deinit();
        }
        self.harness = try harness_mod.openShared(allocator, 640, 480);
        errdefer self.harness.deinit();

        const session = try ops.Session.open(allocator, io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const agent = try session_mod.AgentSession.createWith(allocator, &session.project, .{ .provider = .claude }, .{
            .provider = .claude,
            .executable = try self.writeProgram("claude-closing", posix, windows),
            .version = null,
            .install_hint = agent_mod.discover.installHint(.claude),
        });
        errdefer agent.destroy();
        const server = try mcp.Server.start(allocator, .{ .port = 0, .io = io, .approve = agent.approveHandler(), .gate = agent.toolGate() }, session.threadSafeOps());
        errdefer server.stop();
        const url = try server.url(allocator);
        defer allocator.free(url);
        try agent.setMcpUrl(url);
        try agent.spawn();
        const device = self.harness.device;
        const runtime = try allocator.create(project_runtime.ProjectRuntime);
        errdefer allocator.destroy(runtime);
        runtime.* = .{
            .allocator = allocator,
            .session = session,
            .agent = agent,
            .server = server,
            .shell = undefined,
        };
        try runtime.shell.init(allocator, device.device, device.queue, device.instance, &self.harness.overlay.renderer, session, server.port(), agent);
        runtime.shell.chat.check_sign_in_at_start = false;
        self.runtime = runtime;
        var patience: Patience = .start(io, "the stand-in's init");
        while (agent.status == .starting) {
            runtime.pump();
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try expect(agent.status == .ready);
    }

    /// The runtime is closed by the test.
    fn deinit(self: *Editor) void {
        // Closing lets the editor start no more programs. The next test may.
        child_run.reset();
        self.harness.deinit();
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn writeProgram(self: *Editor, comptime name: []const u8, posix: []const u8, windows: []const u8) ![]u8 {
        const file = if (is_windows) name ++ ".cmd" else name;
        if (is_windows) try self.tmp.dir.writeFile(io, .{ .sub_path = name ++ ".ps1", .data = windows });
        try self.tmp.dir.writeFile(io, .{ .sub_path = file, .data = if (is_windows) "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0" ++ name ++ ".ps1\"\r\n" else posix });
        if (!is_windows) try self.tmp.dir.setFilePermissions(io, file, @fromBackingInt(@intCast(0o755)), .{});
        return std.fs.path.join(allocator, &.{ self.base, file });
    }

    /// `count` lanes served by workers that never go.
    fn addWorkers(self: *Editor, comptime names: []const []const u8) !void {
        const executable = try self.writeProgram("worker-closing", sh_worker, ps_worker);
        defer allocator.free(executable);
        const workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = executable, .quiet = true });
        self.runtime.lane_workers = workers;
        self.runtime.session.lanes.workers = workers.laneWorkers();
        for (names) |name| {
            const folder = try std.fs.path.join(allocator, &.{ self.root, name });
            defer allocator.free(folder);
            try std.Io.Dir.cwd().createDirPath(io, folder);
            try workers.start(name, folder, false);
        }
        for (names) |name| {
            var patience: Patience = .start(io, "a stand-in worker to serve");
            while (!workers.waitRunning(name, 1000)) _ = patience.due();
        }
    }

    /// Whether a stand-in wrote `name` into the project's folder, where it runs.
    fn has(self: *Editor, name: []const u8) bool {
        var buffer: [64]u8 = undefined;
        self.tmp.dir.access(io, std.fmt.bufPrint(&buffer, "game/{s}", .{name}) catch unreachable, .{}) catch return false;
        return true;
    }

    fn awaitFile(self: *Editor, name: []const u8) !void {
        var patience: Patience = .start(io, "the stand-in's file");
        while (!self.has(name)) {
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
    }
};

test "the window goes before anything is waited for, and a stubborn agent and two stubborn lanes end in one grace" {
    var editor: Editor = undefined;
    try editor.open(sh_stubborn, ps_stubborn);
    defer editor.deinit();
    try editor.addWorkers(&.{ "one", "two" });
    var window: FakeWindow = .{};
    const started = nowMs();
    project_runtime.close(&window, editor.runtime);
    const took = nowMs() - started;
    const hidden = window.hidden_ms.? - started;
    // Hiding is the first thing it does: nothing these stand-ins hold up, for
    // the whole grace, comes before it. One 5 s grace for each of the three,
    // one after another, was 15 s.
    if (hidden >= 1000 or took >= 5000) {
        std.debug.print("the window went after {d} ms, the rest after {d} ms\n", .{ hidden, took });
        return error.ClosingTooSlow;
    }
    // Let go, what the agent started would write `survived`.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try pathIn(&editor, "go"), .data = "" });
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    try expect(!editor.has("survived"));
}

var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

fn pathIn(editor: *const Editor, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ editor.root, std.fs.path.sep, name });
}

test "closing in the middle of a turn tells the agent to stop it, and keeps what it said last and the session" {
    var editor: Editor = undefined;
    try editor.open(sh_mid_turn, ps_mid_turn);
    defer editor.deinit();
    const agent = editor.runtime.agent.?;
    editor.runtime.shell.chat.say("Make a cube");
    try editor.awaitFile("said");
    // Said, and read off the pipe, after the last frame: no pump until the close.
    var patience: Patience = .start(io, "the reader to take the agent's words");
    while (true) {
        const host = agent.host.claude;
        host.mutex.lockUncancelable(io);
        const waiting = host.incoming.items.len;
        host.mutex.unlock(io);
        if (waiting > 0) break;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    editor.runtime.destroyIn(.startWith(io, patient_ms, patient_ms));
    // It stopped its turn and ended by itself; killed, it writes nothing.
    try expect(editor.has("ended"));
    const chat = try std.Io.Dir.cwd().readFileAlloc(io, try pathIn(&editor, @import("chat_log.zig").file), allocator, .limited(1 << 20));
    defer allocator.free(chat);
    try expect(std.mem.indexOf(u8, chat, "Make a cube") != null);
    try expect(std.mem.indexOf(u8, chat, last_words) != null);
    const state = try std.Io.Dir.cwd().readFileAlloc(io, try pathIn(&editor, agent_mod.state_file.state_file), allocator, .limited(1 << 16));
    defer allocator.free(state);
    try expect(std.mem.indexOf(u8, state, "closing-session") != null);
}

/// A tool call of the agent's, as the MCP server's thread makes it: queued for
/// a frame. Notes when it was answered.
const ToolCall = struct {
    session: *ops.Session,
    root: []const u8,

    fn run(self: ToolCall) void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        _ = self.session.threadSafeOps().listEntities(arena_state.allocator()) catch {};
        const path = std.fs.path.join(arena_state.allocator(), &.{ self.root, "answered" }) catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" }) catch {};
    }
};

test "an agent inside one of our tool calls hears that it failed, and is not waited for in vain" {
    var editor: Editor = undefined;
    try editor.open(sh_in_call, ps_in_call);
    defer editor.deinit();
    const session = editor.runtime.session;
    const thread = try std.Thread.spawn(.{}, ToolCall.run, .{ToolCall{ .session = session, .root = editor.root }});
    var patience: Patience = .start(io, "the call to be queued");
    while (true) {
        session.mailbox.mutex.lockUncancelable(io);
        const queued = session.mailbox.pending;
        session.mailbox.mutex.unlock(io);
        if (queued > 0) break;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    // The thread holds the session's mailbox: it is answered while closing.
    editor.runtime.destroyIn(.startWith(io, patient_ms, patient_ms));
    thread.join();
    try expect(editor.has("ended"));
}

/// The open scene's file, as it is on disk. The caller frees it.
fn sceneOnDisk(editor: *const Editor) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, try pathIn(editor, "scenes/main.json"), allocator, .limited(1 << 22));
}

/// The newest commit's subject, or how many there are. The caller frees it.
fn gitSays(editor: *const Editor, argv: []const []const u8) ![]u8 {
    const result = try git_process.run(allocator, io, editor.root, argv);
    allocator.free(result.stderr);
    return result.stdout;
}

/// A renderer that answers one colour.
const Flat = struct {
    const vtable: ops.Renderer.VTable = .{ .render = render, .renderPose = renderPose };
    var nothing: u8 = 0;
    const renderer: ops.Renderer = .{ .ctx = &nothing, .vtable = &vtable };

    fn fill(into: std.mem.Allocator, width: u32, height: u32) ![]u8 {
        const pixels = try into.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0xff);
        return pixels;
    }

    fn render(_: *anyopaque, into: std.mem.Allocator, _: *const @import("../ecs/world.zig").World, _: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        return fill(into, width, height);
    }

    fn renderPose(_: *anyopaque, into: std.mem.Allocator, _: *ops.Session, _: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        return fill(into, width, height);
    }
};

/// The newest checkpoint has its picture in the History list.
fn expectPictured(editor: *const Editor) !void {
    const sha = try gitSays(editor, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(sha);
    var buffer: [picture_files.path_capacity]u8 = undefined;
    const name = picture_files.path(&buffer, sha);
    std.Io.Dir.cwd().access(io, try pathIn(editor, name), .{}) catch {
        std.debug.print("no {s} for the checkpoint closing made\n", .{name});
        return error.NoPicture;
    };
}

const newest_subject = [_][]const u8{ "git", "log", "-1", "--format=%s" };
const commit_count = [_][]const u8{ "git", "rev-list", "--count", "HEAD" };

test "a hand edit made a moment before the close is in the scene's file, with its own checkpoint and picture" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var editor: Editor = undefined;
    try editor.openWith(sh_in_call, ps_in_call, .{ .git = true });
    defer editor.deinit();
    editor.runtime.session.setRenderer(Flat.renderer);
    _ = try editor.runtime.session.ops().spawn(.{ .name = "Moved by hand" });
    editor.runtime.shell.preview.recordDirectEdit("Added Moved by hand");
    try expect(editor.runtime.shell.preview.pending.isPending());
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try pathIn(&editor, "answered"), .data = "" }) catch {};
    editor.runtime.destroyIn(.startWith(io, patient_ms, patient_ms));
    const text = try sceneOnDisk(&editor);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "Moved by hand") != null);
    const subject = try gitSays(&editor, &newest_subject);
    defer allocator.free(subject);
    try testing.expectEqualStrings("edit: Added Moved by hand\n", subject);
    try expectPictured(&editor);
}

test "with nothing unsaved, closing writes no scene and makes no checkpoint" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var editor: Editor = undefined;
    try editor.openWith(sh_in_call, ps_in_call, .{ .git = true });
    defer editor.deinit();
    const count_before = try gitSays(&editor, &commit_count);
    defer allocator.free(count_before);
    const before = try sceneOnDisk(&editor);
    defer allocator.free(before);
    // In the world and nobody's edit: a scene written anyway would show it.
    _ = try editor.runtime.session.ops().spawn(.{ .name = "Nobody's" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try pathIn(&editor, "answered"), .data = "" });
    editor.runtime.destroyIn(.startWith(io, patient_ms, patient_ms));
    const text = try sceneOnDisk(&editor);
    defer allocator.free(text);
    try testing.expectEqualStrings(before, text);
    const count_after = try gitSays(&editor, &commit_count);
    defer allocator.free(count_after);
    try testing.expectEqualStrings(count_before, count_after);
}

test "closing in the middle of a turn saves what the agent built and checkpoints it as Stop does" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var editor: Editor = undefined;
    try editor.openWith(sh_mid_turn, ps_mid_turn, .{ .git = true });
    defer editor.deinit();
    editor.runtime.session.setRenderer(Flat.renderer);
    editor.runtime.shell.chat.say("Make a cube");
    try editor.awaitFile("said");
    _ = try editor.runtime.session.ops().spawn(.{ .name = "Built by the agent" });
    editor.runtime.destroyIn(.startWith(io, patient_ms, patient_ms));
    const text = try sceneOnDisk(&editor);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "Built by the agent") != null);
    const subject = try gitSays(&editor, &newest_subject);
    defer allocator.free(subject);
    try testing.expectEqualStrings("agent: interrupted, the editor was closed\n", subject);
    try expectPictured(&editor);
    // The chat says how the turn ended, for the next time it is open.
    const chat = try std.Io.Dir.cwd().readFileAlloc(io, try pathIn(&editor, @import("chat_log.zig").file), allocator, .limited(1 << 20));
    defer allocator.free(chat);
    try expect(std.mem.indexOf(u8, chat, "turn ended: interrupted, the editor was closed") != null);
}

test "a scene file the agent wrote a moment before the close is not written over" {
    var editor: Editor = undefined;
    try editor.open(sh_mid_turn, ps_mid_turn);
    defer editor.deinit();
    editor.runtime.shell.chat.say("Make a cube");
    try editor.awaitFile("said");
    const written = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"From the agent's own hand\",\"parent\":null,\"components\":{}}]}";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try pathIn(&editor, "scenes/main.json"), .data = written });
    editor.runtime.destroyIn(.startWith(io, patient_ms, patient_ms));
    const text = try sceneOnDisk(&editor);
    defer allocator.free(text);
    try testing.expectEqualStrings(written, text);
}
