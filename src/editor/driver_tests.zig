//! **The editor's driver, end to end**:
//! a real `Driver` on a loopback port,
//! called the way `zigame drive` calls it (`cli/drive_command.call`, with the
//! token from the file), over a live chat pane whose agent is a stand-in
//! Claude Code process or a process-less Codex session — no paid turn. The
//! test thread is the frame loop: it folds the agent's events and pumps the
//! driver, as `ProjectRuntime.pump` does each frame.
const std = @import("std");
const builtin = @import("builtin");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const chat_pane = @import("chat_pane.zig");
const driver_mod = @import("driver.zig");
const driver_tools = @import("../mcp/driver_tools.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const drive = @import("../cli/drive_command.zig");
const project_runtime = @import("project_runtime.zig");
const tour_mod = @import("tour.zig");
const Patience = @import("../harness/patience.zig").Patience;
const ChatPane = chat_pane.ChatPane;
const Driver = driver_mod.Driver;
const mcp = struct {
    const Server = @import("../mcp/server.zig").Server;
    const StubOps = @import("../mcp/stub_ops.zig").StubOps;
};

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const is_windows = builtin.os.tag == .windows;

/// `text`, `count` times over.
fn repeated(comptime text: []const u8, comptime count: usize) [text.len * count]u8 {
    @setEvalBranchQuota(text.len * count * 4 + 1000);
    var out: [text.len * count]u8 = undefined;
    for (0..count) |index| @memcpy(out[index * text.len ..][0..text.len], text);
    return out;
}

/// The folder a run keeps: the project (`game/`), the stand-in CLI, what it
/// was sent, and the driver file — outside the project.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    store_file: []u8,
    driver_file: []u8,
    received_file: []u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(base);
        const root = try std.fs.path.join(allocator, &.{ base, "game" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ base, "permissions.json" });
        errdefer allocator.free(store_file);
        const driver_file = try std.fs.path.join(allocator, &.{ base, "driver.json" });
        errdefer allocator.free(driver_file);
        const received_file = try std.fs.path.join(allocator, &.{ base, "received.jsonl" });
        errdefer allocator.free(received_file);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Driven", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .base = base, .root = root, .store_file = store_file, .driver_file = driver_file, .received_file = received_file };
    }

    fn deinit(self: *Sandbox) void {
        allocator.free(self.received_file);
        allocator.free(self.driver_file);
        allocator.free(self.store_file);
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// A stand-in `claude` that prints `init`, then writes every line it is
    /// sent to `received.jsonl` until the host closes its stdin.
    fn writeClaude(self: *Sandbox) ![]u8 {
        const init_line = "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"driver-session\",\"model\":\"claude-driver-stand-in\",\"mcp_servers\":[{\"name\":\"zigame\",\"status\":\"connected\"}],\"tools\":[\"Read\",\"mcp__zigame__run_lua\"]}";
        if (is_windows) {
            const script = try std.fmt.allocPrint(allocator, "[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()\r\nwhile ($true) {{ $line = [Console]::In.ReadLine(); if ($line -eq $null) {{ break }}; Add-Content -LiteralPath '{s}' -Value $line }}\r\n", .{ init_line, self.received_file });
            defer allocator.free(script);
            try self.tmp.dir.writeFile(io, .{ .sub_path = "claude-driver.ps1", .data = script });
            try self.tmp.dir.writeFile(io, .{ .sub_path = "claude-driver.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0claude-driver.ps1\"\r\n" });
            return std.fs.path.join(allocator, &.{ self.base, "claude-driver.cmd" });
        }
        const script = try std.fmt.allocPrint(allocator, "#!/bin/sh\necho '{s}'\nwhile IFS= read -r line; do printf '%s\\n' \"$line\" >> '{s}'; done\n", .{ init_line, self.received_file });
        defer allocator.free(script);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "claude-driver", .data = script });
        try self.tmp.dir.setFilePermissions(io, "claude-driver", @fromBackingInt(@intCast(0o755)), .{});
        return std.fs.path.join(allocator, &.{ self.base, "claude-driver" });
    }

    /// What the stand-in was sent so far ("" before anything).
    fn received(self: *Sandbox) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, self.received_file, allocator, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => allocator.dupe(u8, ""),
            else => err,
        };
    }
};

/// How long a driver call waits for a frame before it is withdrawn, in the
/// tests whose frame loop is the test thread: far past any gap a busy machine
/// puts between two of its frames, so only a test that stopped drawing (a
/// failed one) ever meets it.
const frame_gap_ms: u32 = 60_000;

/// One editor over the sandbox: the session, the agent, the chat pane, the
/// project's MCP server (the agent's), and the driver — wired the way
/// `ProjectRuntime.start` wires them.
const Editor = struct {
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    stub: *mcp.StubOps,
    server: *mcp.Server,
    pane: ChatPane,
    driver: *Driver,

    fn open(sandbox: *Sandbox, provider: agent_mod.Provider, executable: []const u8) !*Editor {
        const self = try allocator.create(Editor);
        errdefer allocator.destroy(self);
        const session = try ops.Session.open(allocator, io, sandbox.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const agent = try session_mod.AgentSession.createWith(allocator, &session.project, .{ .provider = provider }, .{
            .provider = provider,
            .executable = try allocator.dupe(u8, executable),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        });
        errdefer agent.destroy();
        try agent.setPermissionsFile(sandbox.store_file);
        const stub = try mcp.StubOps.create(allocator, io);
        errdefer stub.destroy();
        const server = try mcp.Server.start(allocator, .{ .port = 0, .io = io, .approve = agent.approveHandler(), .gate = agent.toolGate() }, stub.ops());
        errdefer server.stop();
        const url = try server.url(allocator);
        defer allocator.free(url);
        try agent.setMcpUrl(url);
        const driver = try Driver.start(.{ .allocator = allocator, .io = io, .file = sandbox.driver_file, .project_root = sandbox.root, .wait_ms = frame_gap_ms });
        errdefer driver.stop();
        self.* = .{ .session = session, .agent = agent, .stub = stub, .server = server, .pane = ChatPane.initLive(allocator, session, agent), .driver = driver };
        try agent.spawn();
        return self;
    }

    /// The runtime's order: the driver first, then the agent, the server.
    fn close(self: *Editor) void {
        self.driver.stop();
        self.agent.stop();
        switch (self.agent.host) {
            .claude => |host| host.pending.cancelAll(),
            .codex => |host| host.pending.cancelAll(),
            .gemini, .antigravity => {},
        }
        self.server.stop();
        self.pane.deinit();
        self.agent.destroy();
        self.stub.destroy();
        self.session.deinit();
        allocator.destroy(self);
    }

    /// One frame's worth of the loop: the agent's events, then the driver.
    fn frame(self: *Editor) void {
        self.pane.pumpAgent();
        self.driver.pump(&self.pane);
    }
};

/// Frames while the stand-in starts, however long it takes; one that exits
/// or stops instead fails at once.
fn framesUntilReady(editor: *Editor) !void {
    var patience: Patience = .start(io, "the stand-in's init");
    while (editor.agent.status == .starting) {
        editor.frame();
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    if (!ready(editor)) {
        std.debug.print("the stand-in did not start: {s}\n", .{@tagName(editor.agent.status)});
        return error.StandInNotReady;
    }
}

fn ready(editor: *Editor) bool {
    return editor.agent.status == .ready;
}

/// The newest entry is an approval card still waiting for its answer.
fn approvalOpen(editor: *Editor) bool {
    const count = editor.pane.convo.count();
    if (count == 0) return false;
    return switch (editor.pane.convo.entries.items[count - 1]) {
        .approval => |approval| approval.choice == .none,
        else => false,
    };
}

/// The newest entry is a question card not yet submitted.
fn questionOpen(editor: *Editor) bool {
    const count = editor.pane.convo.count();
    if (count == 0) return false;
    return switch (editor.pane.convo.entries.items[count - 1]) {
        .question => |question| !question.submitted,
        else => false,
    };
}

/// `zigame drive <file> <tool>`, on its own thread: reads the driver file
/// and calls the tool with its token, as the terminal command does.
const DriveCall = struct {
    file: []const u8,
    tool: []const u8,
    arguments: []const u8,
    /// Use this token instead of the file's (a wrong one).
    token: ?[]const u8 = null,
    arena_state: std.heap.ArenaAllocator = .init(allocator),
    reply: ?drive.Reply = null,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *DriveCall) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *DriveCall) void {
        defer self.done.store(true, .release);
        const arena = self.arena_state.allocator();
        var endpoint = drive.readEndpoint(arena, io, self.file) catch |err| {
            self.failure = err;
            return;
        };
        if (self.token) |token| endpoint.token = token;
        self.reply = drive.call(arena, io, endpoint, self.tool, self.arguments) catch |err| {
            self.failure = err;
            return;
        };
    }

    /// The frame loop runs until the call is answered, however long the
    /// call's thread takes.
    fn finish(self: *DriveCall, editor: *Editor) !drive.Reply {
        var patience: Patience = .start(io, "the driver's answer");
        while (!self.done.load(.acquire)) {
            _ = patience.due();
            editor.frame();
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.failure) |err| return err;
        return self.reply.?;
    }

    fn deinit(self: *DriveCall) void {
        if (self.thread) |thread| thread.join();
        self.arena_state.deinit();
    }
};

/// One driver call answered by `editor`'s frames.
fn driveOnce(editor: *Editor, sandbox: *Sandbox, tool: []const u8, arguments: []const u8, arena: std.mem.Allocator) !drive.Reply {
    var call: DriveCall = .{ .file = sandbox.driver_file, .tool = tool, .arguments = arguments };
    defer call.deinit();
    try call.start();
    const reply = try call.finish(editor);
    return .{ .text = try arena.dupe(u8, reply.text), .is_error = reply.is_error };
}

/// Plays the CLI's MCP client asking the agent's server for an approval or a
/// question, on its own thread, waiting as the CLI does.
const AgentCall = struct {
    port: u16,
    body: []const u8,
    reply: ?[]u8 = null,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,
    /// The call has its answer, or failed.
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *AgentCall) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *AgentCall) void {
        defer self.done.store(true, .release);
        self.post() catch |err| {
            self.failure = err;
        };
    }

    fn post(self: *AgentCall) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{self.port});
        var client: std.http.Client = .{ .allocator = arena, .io = io };
        defer client.deinit();
        var response: std.Io.Writer.Allocating = .init(arena);
        _ = try client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = self.body,
            .keep_alive = false,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
            .response_writer = &response.writer,
        });
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, response.written(), .{});
        const result = parsed.object.get("result") orelse {
            self.reply = try allocator.dupe(u8, response.written());
            return;
        };
        self.reply = try allocator.dupe(u8, result.object.get("content").?.array.items[0].object.get("text").?.string);
    }

    /// Frames until the card this call raised is open, however long the
    /// server's thread takes; a call that ends without one fails.
    fn cardOpen(self: *AgentCall, editor: *Editor, what: []const u8, comptime open: fn (*Editor) bool) !void {
        var patience: Patience = .start(io, what);
        while (true) {
            const ended = self.done.load(.acquire);
            editor.frame();
            if (open(editor)) return;
            if (ended) {
                if (self.failure) |err| return err;
                std.debug.print("the call ended without {s}: {s}\n", .{ what, self.reply orelse "no reply" });
                return error.AnsweredWithoutACard;
            }
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
    }

    fn join(self: *AgentCall) !?[]const u8 {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.failure) |err| return err;
        return self.reply;
    }

    /// Never leave a failed test waiting on the bridge.
    fn abandon(self: *AgentCall, editor: *Editor) void {
        if (self.thread) |thread| {
            switch (editor.agent.host) {
                .claude => |host| host.pending.cancelAll(),
                .codex => |host| host.pending.cancelAll(),
                .gemini, .antigravity => {},
            }
            thread.join();
        }
        self.thread = null;
        if (self.reply) |reply| allocator.free(reply);
        self.reply = null;
    }
};

/// A POST of one JSON-RPC body to `port`, with no token: what an agent that
/// tried the driver's tools could send.
fn postBare(arena: std.mem.Allocator, port: u16, body: []const u8) !struct { status: std.http.Status, body: []const u8 } {
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{port});
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(arena);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        .response_writer = &response.writer,
    });
    return .{ .status = result.status, .body = response.written() };
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "editor_send types and sends a turn to the agent as Enter does, keeps the person's draft, and is refused while the turn runs" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    try framesUntilReady(editor);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const status = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
    try expect(!status.is_error);
    try expect(contains(status.text, "claude-driver-stand-in"));
    try expect(contains(status.text, "idle"));
    try expect(contains(status.text, "card: none"));
    try expect(contains(status.text, " drawn and "));

    // A draft the person left in the composer.
    editor.pane.replaceComposer("half a thought");
    const sent = try driveOnce(editor, &sandbox, "editor_send", "{\"text\":\"make the coin spin\"}", arena);
    if (sent.is_error) std.debug.print("send refused: {s}\n", .{sent.text});
    try expect(!sent.is_error);
    try expect(std.mem.startsWith(u8, sent.text, "sent;"));
    try expect(editor.pane.isBusy());
    try std.testing.expectEqualStrings("half a thought", std.mem.sliceTo(&editor.pane.composer_buffer, 0));
    // The transcript shows it as the person's own message…
    const read = try driveOnce(editor, &sandbox, "editor_transcript", "{\"since\":0}", arena);
    try expect(contains(read.text, "you: make the coin spin"));
    // …and the CLI got it on its stdin, as a user turn, however long the
    // stand-in takes to write it down (one that exits fails at once).
    var patience: Patience = .start(io, "the turn in the stand-in's received file");
    while (true) {
        const got = try sandbox.received();
        defer allocator.free(got);
        if (contains(got, "make the coin spin")) break;
        editor.frame();
        if (editor.agent.status == .exited) return error.TheCliExited;
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }

    const again = try driveOnce(editor, &sandbox, "editor_send", "{\"text\":\"and a second one\"}", arena);
    try expect(again.is_error);
    try expect(std.mem.startsWith(u8, again.text, "a turn is running"));

    // Stop is the composer's Stop: the host sends the CLI its interrupt.
    const stopped = try driveOnce(editor, &sandbox, "editor_stop", "{}", arena);
    try expect(!stopped.is_error);
    try expect(std.mem.startsWith(u8, stopped.text, "stop sent"));
}

test "editor_decide approves the pending tool through the card's own click, and the agent cannot reach the driver's tools" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    try framesUntilReady(editor);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Claude Code's `--permission-prompt-tool` call, on the agent's server.
    var call: AgentCall = .{
        .port = editor.server.port(),
        .body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"approve\",\"arguments\":{\"tool_name\":\"mcp__zigame__run_lua\",\"input\":{\"source\":\"return 1\"},\"tool_use_id\":\"toolu_01\"}}}",
    };
    try call.start();
    defer call.abandon(editor);
    try call.cardOpen(editor, "the approval card", approvalOpen);
    try expect(approvalOpen(editor));

    // The agent tries to approve its own tool: on its own server there is
    // no such tool, and the driver's port answers nobody without the token.
    const own = try postBare(arena, editor.server.port(), "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"editor_decide\",\"arguments\":{\"verdict\":\"approve\"}}}");
    try expect(contains(own.body, "Unknown tool: editor_decide"));
    const bare = try postBare(arena, editor.driver.port(), "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"editor_decide\",\"arguments\":{\"verdict\":\"approve\"}}}");
    try expect(bare.status == .unauthorized);
    var wrong: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_decide", .arguments = "{\"verdict\":\"approve\"}", .token = "0000000000000000000000000000000000000000000000000000000000000000" };
    defer wrong.deinit();
    try wrong.start();
    try std.testing.expectError(error.Unauthorized, wrong.finish(editor));
    editor.frame();
    try expect(approvalOpen(editor));

    const status = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
    try expect(contains(status.text, "card: approval"));
    try expect(contains(status.text, "run_lua"));

    const decided = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"approve\"}", arena);
    if (decided.is_error) std.debug.print("decide refused: {s}\n", .{decided.text});
    try expect(!decided.is_error);
    try expect(std.mem.startsWith(u8, decided.text, "decided: Allowed once"));
    const reply = (try call.join()) orelse return error.NoReply;
    try expect(std.mem.startsWith(u8, reply, "{\"behavior\":\"allow\""));
    // Once: nothing is kept for next time.
    const store = std.Io.Dir.cwd().readFileAlloc(io, sandbox.store_file, allocator, .limited(1 << 16)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(store);
    try expect(!contains(store, "run_lua"));
    const none = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"deny\"}", arena);
    try expect(none.is_error);
}

/// The agent's permission prompt for `command`, as Claude Code posts it.
fn bashPrompt(arena: std.mem.Allocator, command: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"approve\",\"arguments\":{{\"tool_name\":\"Bash\",\"input\":{{\"command\":{f},\"description\":\"List files\"}},\"tool_use_id\":\"toolu_01\"}}}}}}", .{std.json.fmt(command, .{})});
}

test "editor_status gives the whole approval card: what follows the 96th character, a newline, 300 spaces or a right-to-left override" {
    const danger = "rm -rf ~/everything";
    const commands = [_][]const u8{
        repeated("ls -la ./assets && ", 13) ++ danger ++ repeated(" && ls -la ./assets", 6),
        "ls assets # the kit's files, and everything else about them that matters here today, all of it\n" ++ danger,
        "ls assets" ++ repeated(" ", 300) ++ "; " ++ danger,
        "ls assets \u{202e}; " ++ danger,
    };
    for (commands) |command| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const editor = try openCodex(&sandbox);
        defer editor.close();
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var call: AgentCall = .{ .port = editor.server.port(), .body = try bashPrompt(arena, command) };
        try call.start();
        defer call.abandon(editor);
        try call.cardOpen(editor, "the approval card", approvalOpen);
        const status = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
        if (!contains(status.text, danger)) {
            std.debug.print("editor_status hides part of the card: {s}\n", .{status.text});
            return error.HiddenFromTheDriver;
        }
        try expect(!contains(status.text, "\u{202e}"));
        try expect(status.text.len <= answer_budget.ceiling);
        const decided = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"approve\"}", arena);
        try expect(!decided.is_error);
    }
}

test "editor_decide refuses to approve an approval card whose text was not given whole, and says how to read it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const editor = try openCodex(&sandbox);
    defer editor.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const danger = "rm -rf ~/everything";
    var call: AgentCall = .{ .port = editor.server.port(), .body = try bashPrompt(arena, comptime repeated("ls -la ./assets && ", 400) ++ danger) };
    try call.start();
    defer call.abandon(editor);
    try call.cardOpen(editor, "the approval card", approvalOpen);
    const index = editor.pane.convo.count() - 1;
    const read_all = try std.fmt.allocPrint(arena, "editor_transcript since={d} detail=true", .{index});
    const page = try std.fmt.allocPrint(arena, "{{\"since\":{d}}}", .{index});
    const whole_page = try std.fmt.allocPrint(arena, "{{\"since\":{d},\"detail\":true}}", .{index});

    // Never read: refused.
    const unread = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"approve\"}", arena);
    if (!unread.is_error) std.debug.print("approved unread: {s}\n", .{unread.text});
    try expect(unread.is_error);
    try expect(contains(unread.text, read_all));
    // Read in part: the status says how much it cut and how to read all of it.
    const status = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
    try expect(status.text.len <= answer_budget.ceiling);
    try expect(contains(status.text, "characters cut"));
    try expect(contains(status.text, read_all));
    // A summary line says what it left out too, and is no reading either.
    const summary = try driveOnce(editor, &sandbox, "editor_transcript", page, arena);
    try expect(contains(summary.text, "characters cut"));
    const part = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"approve\"}", arena);
    try expect(part.is_error);
    try expect(approvalOpen(editor));
    // Read whole: allowed.
    const whole = try driveOnce(editor, &sandbox, "editor_transcript", whole_page, arena);
    try expect(contains(whole.text, danger));
    const decided = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"approve\"}", arena);
    try expect(!decided.is_error);
    try expect(std.mem.startsWith(u8, decided.text, "decided: Allowed once"));
}

test "editor_decide denies an approval card it has not read" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const editor = try openCodex(&sandbox);
    defer editor.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var call: AgentCall = .{ .port = editor.server.port(), .body = try bashPrompt(arena, "ls") };
    try call.start();
    defer call.abandon(editor);
    try call.cardOpen(editor, "the approval card", approvalOpen);
    const decided = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"deny\"}", arena);
    try expect(!decided.is_error);
    try expect(std.mem.startsWith(u8, decided.text, "decided: Denied"));
}

test "editor_decide refuses to approve a plan card it was not given whole, like an approval" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const editor = try openCodex(&sandbox);
    defer editor.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const convo = &editor.pane.convo;
    const index = convo.count();
    const step = "1. Make a fox.\n";
    try convo.append(.{ .plan = .{ .title = "A fox", .body = &comptime (repeated(step, 300) ++ "and delete the rest".*) } });
    const status = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
    try expect(contains(status.text, "characters cut"));
    const refused = try driveOnce(editor, &sandbox, "editor_decide", "{\"verdict\":\"approve\"}", arena);
    try expect(refused.is_error);
    try expect(contains(refused.text, "editor_transcript since="));
    try expect(convo.entries.items[index].plan.choice == .none);
    const page = try std.fmt.allocPrint(arena, "{{\"since\":{d},\"detail\":true}}", .{index});
    const whole = try driveOnce(editor, &sandbox, "editor_transcript", page, arena);
    try expect(contains(whole.text, "and delete the rest"));
    try expect(convo.entries.items[index].plan.given_whole);
    // A short plan is whole in the status.
    const second = convo.count();
    try convo.append(.{ .plan = .{ .title = "A hen", .body = "1. Make a hen.\n2. Stop." } });
    const short = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
    try expect(contains(short.text, "A hen\n  | 1. Make a hen.\n  | 2. Stop."));
    try expect(convo.entries.items[second].plan.given_whole);
}

/// A Codex session asks through `ask_person` (no process): the question card.
fn openCodex(sandbox: *Sandbox) !*Editor {
    return Editor.open(sandbox, .codex, "C:/fake/codex-driver.exe");
}

test "editor_answer answers the question card with the same message the person's clicks send" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const editor = try openCodex(&sandbox);
    defer editor.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The questions of `ask_person_card_tests.zig`, answered there by clicks.
    const questions =
        \\{"questions":[
        \\ {"question":"How long should the game be?","header":"Scope","options":[
        \\   {"label":"Three short levels","description":"About five minutes, with a level select","recommended":true},
        \\   {"label":"One level","description":"A single two-minute run"}]},
        \\ {"question":"Which look?","header":"Art style","multi_select":true,"options":[
        \\   {"label":"Low-poly","description":"Flat colours, clean shapes"},
        \\   {"label":"Toon, with outlines","description":"Cel shading and inked edges"},
        \\   {"label":"Pixel art","description":"A low resolution, crisp pixels"}]}]}
    ;
    var call: AgentCall = .{
        .port = editor.server.port(),
        .body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{{\"name\":\"" ++ ask_ops.tool_name ++ "\",\"arguments\":{s}}}}}", .{questions}),
    };
    try call.start();
    defer call.abandon(editor);
    try call.cardOpen(editor, "the question card", questionOpen);
    try expect(questionOpen(editor));

    const status = try driveOnce(editor, &sandbox, "editor_status", "{}", arena);
    try expect(contains(status.text, "card: question"));
    try expect(contains(status.text, "1 \"Three short levels" ++ ask_ops.recommended_suffix ++ "\""));
    try expect(contains(status.text, "pick any"));

    // A pick the card does not have is refused, and the card is untouched.
    const wrong = try driveOnce(editor, &sandbox, "editor_answer", "{\"answers\":[\"Five levels\",\"Low-poly\"]}", arena);
    try expect(wrong.is_error);
    try expect(contains(wrong.text, "has no option \"Five levels\""));
    try expect(questionOpen(editor));

    // What the click test chose: the first question in their own words
    // alone, the second two looks AND a line of their own.
    const answered = try driveOnce(editor, &sandbox, "editor_answer", "{\"answers\":[{\"words\":\"five short rooms\"},{\"pick\":[\"low-poly\",2],\"words\":\"warm colours like a picture book\"}]}", arena);
    if (answered.is_error) std.debug.print("answer refused: {s}\n", .{answered.text});
    try expect(!answered.is_error);
    const reply = (try call.join()) orelse return error.NoReply;
    // Byte for byte what `ask_person_card_tests.zig` asserts after clicks.
    for ([_][]const u8{
        ask_ops.answered_lead,
        "1. [Scope] How long should the game be? -> in their own words: \"five short rooms\"\n",
        "2. [Art style] Which look? -> Low-poly, Toon, with outlines; in their own words: \"warm colours like a picture book\"",
    }) |said| {
        if (!contains(reply, said)) {
            std.debug.print("the answer does not say \"{s}\":\n{s}\n", .{ said, reply });
            return error.AnswerMissing;
        }
    }
    // The card becomes the same note the click leaves.
    try expect(contains(answered.text, "Answered — Scope: \"five short rooms\" — Art style: Low-poly, Toon, with outlines; \"warm colours like a picture book\""));
}

test "a driver writes its port and token to a private file outside the project, answers nobody without the token, and removes the file when it stops" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const driver = try Driver.start(.{ .allocator = allocator, .io = io, .file = sandbox.driver_file, .project_root = sandbox.root });
    var stopped = false;
    defer if (!stopped) driver.stop();
    const endpoint = try drive.readEndpoint(arena, io, sandbox.driver_file);
    try std.testing.expectEqual(driver.port(), endpoint.port);
    try std.testing.expectEqual(@as(usize, driver_mod.token_bytes * 2), endpoint.token.len);
    try expect(endpoint.pid > 0);
    if (!is_windows) {
        const stat = try std.Io.Dir.cwd().statFile(io, sandbox.driver_file, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    // Without the token: 401, before anything is read.
    const bare = try postBare(arena, driver.port(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    try expect(bare.status == .unauthorized);

    // A second start over the same file replaces it (a stale driver file);
    // a file that is not a driver file is never touched.
    const other = try std.fs.path.join(arena, &.{ sandbox.base, "notes.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = other, .data = "my notes" });
    try std.testing.expectError(error.NotADriverFile, Driver.start(.{ .allocator = allocator, .io = io, .file = other, .project_root = sandbox.root }));
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, other, arena, .limited(64));
    try std.testing.expectEqualStrings("my notes", kept);

    driver.stop();
    stopped = true;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, sandbox.driver_file, .{}));
}

test "a driver file inside the project, or a relative one, is refused before anything listens" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "driver.json", ".zigame/driver.json", "scenes/driver.json" }) |inside| {
        const file = try std.fs.path.join(arena, &.{ sandbox.root, inside });
        try std.testing.expectError(error.InsideProject, Driver.start(.{ .allocator = allocator, .io = io, .file = file, .project_root = sandbox.root }));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, file, .{}));
    }
    try std.testing.expectError(error.NotAbsolute, Driver.start(.{ .allocator = allocator, .io = io, .file = "driver.json", .project_root = sandbox.root }));
    // A sibling folder whose name starts like the project's is not inside it.
    try expect(!driver_mod.within("/home/a/game", "/home/a/game-notes"));
    try expect(driver_mod.within("/home/a/game", "/home/a/game"));
    try expect(driver_mod.within("/home/a/game/", "/home/a/game/.zigame"));
}

test "nothing listens without --driver: the runtime starts a driver only when a file was named" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var options: project_runtime.Options = .{ .allocator = allocator, .io = io, .project_dir = sandbox.root, .device = null, .queue = null, .instance = null, .renderer = undefined };
    try expect(project_runtime.ProjectRuntime.startDriver(options, sandbox.root) == null);
    options.driver_file = sandbox.driver_file;
    const driver = project_runtime.ProjectRuntime.startDriver(options, sandbox.root) orelse return error.NoDriver;
    defer driver.stop();
    try expect(driver.port() != 0);
    // …and one named inside the project starts none.
    options.driver_file = try std.fs.path.join(allocator, &.{ sandbox.root, "driver.json" });
    defer allocator.free(options.driver_file.?);
    try expect(project_runtime.ProjectRuntime.startDriver(options, sandbox.root) == null);
}

test "a call no frame runs is withdrawn and says how long the editor drew nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const driver = try Driver.start(.{ .allocator = allocator, .io = io, .file = sandbox.driver_file, .project_root = sandbox.root, .wait_ms = 300 });
    defer driver.stop();
    // No frame loop at all: the window is, say, minimised and not drawn.
    var call: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_status", .arguments = "{}" };
    defer call.deinit();
    try call.start();
    var patience: Patience = .start(io, "the driver to withdraw the call");
    while (!call.done.load(.acquire)) {
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    call.thread.?.join();
    call.thread = null;
    if (call.failure) |err| return err;
    const reply = call.reply.?;
    try expect(reply.is_error);
    try expect(std.mem.startsWith(u8, reply.text, "the editor drew no frame for "));
    // Withdrawn, so a later frame runs nothing stale.
    try expect(driver.head == null);
}

test "editor_status names the first-run tour over the chat, and editor_dismiss closes it as Esc does" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const editor = try openCodex(&sandbox);
    defer editor.close();
    // The shell's tour, as `ProjectRuntime.start` hands it over: open on its
    // first step, as on a person's first launch (run 6's "1 of 4").
    var tour: tour_mod.Tour = .{};
    tour.start();
    editor.driver.tour = &tour;

    var status: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_status", .arguments = "{}" };
    defer status.deinit();
    try status.start();
    const before = try status.finish(editor);
    try expect(contains(before.text, "tour: the first-run tour is open over the window (step 1 of 6); editor_dismiss closes it"));

    var dismiss: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_dismiss", .arguments = "{}" };
    defer dismiss.deinit();
    try dismiss.start();
    const closed = try dismiss.finish(editor);
    try expect(!closed.is_error);
    try expect(!tour.isOpen());
    // Ended as the person's Esc ends it, so the shell remembers it as seen.
    try expect(tour.takeEnded() == .dismissed);

    var again: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_dismiss", .arguments = "{}" };
    defer again.deinit();
    try again.start();
    const nothing = try again.finish(editor);
    try expect(nothing.is_error);
    try expect(contains(nothing.text, "the tour is not open"));

    var after: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_status", .arguments = "{}" };
    defer after.deinit();
    try after.start();
    try expect(!contains((try after.finish(editor)).text, "tour:"));
}

/// The agent's side of a tool call: through the mailbox, as the project's MCP
/// server makes it, waiting for the frame thread to run it.
fn agentCallsBlender(mailbox: *ops.Mailbox, ended: *std.atomic.Value(bool)) void {
    defer ended.store(true, .release);
    var result = mailbox.ops().blenderRun(allocator, .{ .stage = "island" }) catch return;
    result.deinit();
}

/// The frame thread's side: run what the agent queued (`Session.pump`).
fn frameRunsTools(mailbox: *ops.Mailbox) void {
    _ = mailbox.pumpBlocking();
}

test "a call the frame cannot take while a tool call holds it names the tool, not a hidden window" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const stub = try mcp.StubOps.create(allocator, io);
    defer stub.destroy();
    var mailbox = ops.Mailbox.init(io, stub.ops());
    const driver = try Driver.start(.{ .allocator = allocator, .io = io, .file = sandbox.driver_file, .project_root = sandbox.root, .wait_ms = 300 });
    defer driver.stop();
    driver.mailbox = &mailbox;

    // The stand-in Blender takes the stub's lock, so holding it here keeps the
    // tool running on the frame thread — what run 6's `blender_run` did for
    // about 16 s with the fox.
    stub.mutex.lockUncancelable(io);
    var held = true;
    var agent_ended: std.atomic.Value(bool) = .init(false);
    const agent = try std.Thread.spawn(.{}, agentCallsBlender, .{ &mailbox, &agent_ended });
    const frame = try std.Thread.spawn(.{}, frameRunsTools, .{&mailbox});
    defer {
        if (held) stub.mutex.unlock(io);
        // A frame thread still waiting for a call that never came stops here.
        mailbox.close();
        frame.join();
        agent.join();
    }
    // The tool running, however long the agent's thread takes to call it; a
    // call that ended without running fails at once.
    var running: Patience = .start(io, "the agent's tool call to run on the frame thread");
    while (mailbox.running() == null) {
        if (agent_ended.load(.acquire)) return error.TheCallEndedWithoutRunning;
        _ = running.due();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }

    var call: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_status", .arguments = "{}" };
    defer call.deinit();
    try call.start();
    var withdrawn: Patience = .start(io, "the driver to withdraw the call");
    while (!call.done.load(.acquire)) {
        _ = withdrawn.due();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    call.thread.?.join();
    call.thread = null;
    stub.mutex.unlock(io);
    held = false;
    if (call.failure) |err| return err;
    const reply = call.reply.?;
    try expect(reply.is_error);
    try expect(contains(reply.text, "blender_run"));
    try expect(!contains(reply.text, "minimised"));
}

test "a capture waits for the frame's present, and one no frame presents is failed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const png_path = try std.fs.path.join(arena, &.{ sandbox.base, "editor.png" });
    // Written by the JSON writer: a Windows path's backslashes are escapes in JSON.
    const arguments = try std.json.Stringify.valueAlloc(arena, .{ .path = png_path }, .{});

    // The frame loop's part, as game.zig plays it after its present.
    var call: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_capture", .arguments = arguments };
    defer call.deinit();
    try call.start();
    // A call that ended without reaching a frame (refused, withdrawn) fails.
    var patience: Patience = .start(io, "the capture call to reach a frame");
    while (editor.driver.pendingCapture() == null) {
        if (call.done.load(.acquire)) {
            if (call.failure) |err| return err;
            if (call.reply) |reply| std.debug.print("the capture was answered without a frame: {s}\n", .{reply.text});
            return error.CaptureNeverReachedAFrame;
        }
        _ = patience.due();
        editor.frame();
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqualStrings(png_path, editor.driver.pendingCapture().?);
    editor.driver.finishCapture(.{ .written = .{ .width = 2240, .height = 1260 } });
    const reply = try call.finish(editor);
    try expect(!reply.is_error);
    try expect(contains(reply.text, "(2240x1260"));

    // No present after the frame that took it: the next frame fails it.
    var lost: DriveCall = .{ .file = sandbox.driver_file, .tool = "editor_capture", .arguments = arguments };
    defer lost.deinit();
    try lost.start();
    const failed = try lost.finish(editor);
    try expect(failed.is_error);
    try expect(std.mem.startsWith(u8, failed.text, "no frame was presented"));
}
