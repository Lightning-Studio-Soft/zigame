//! **Always allow on the approval card, end to end**:
//! the prompt travels
//! HTTP → the real MCP server's `approve` → `AgentSession` → the host → the
//! chat's card, a real click on **Always allow** answers it and writes the
//! per-user store (a file in the test's sandbox), and after the editor
//! restarts — a NEW session, pane and server over the same project — the same
//! prompt is answered with no card and one quiet line in the chat. Claude Code
//! runs as a stand-in CLI process (no paid turn); Codex opens its session
//! without a process, as it does for real, and asks through its hook's shape.
const std = @import("std");
const builtin = @import("builtin");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const permissions = @import("../project/permissions.zig");
const ChatPane = chat_pane.ChatPane;
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const Patience = @import("../harness/patience.zig").Patience;
const mcp = struct {
    const Server = @import("../mcp/server.zig").Server;
    const StubOps = @import("../mcp/stub_ops.zig").StubOps;
};

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const is_windows = builtin.os.tag == .windows;

/// The folder a run keeps: the project, the store and the stand-in CLI.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    store_file: []u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(base);
        const root = try std.fs.path.join(allocator, &.{ base, "game" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ base, "config", "permissions.json" });
        errdefer allocator.free(store_file);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Always allow", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .base = base, .root = root, .store_file = store_file };
    }

    fn deinit(self: *Sandbox) void {
        allocator.free(self.store_file);
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// A stand-in `claude` that prints `init` and then stays up, reading its
    /// stdin, until the host closes it. Returns its absolute path (caller frees).
    fn writeClaude(self: *Sandbox) ![]u8 {
        const init_line = "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"perms-session\",\"model\":\"claude-perms-stand-in\",\"mcp_servers\":[{\"name\":\"zigame\",\"status\":\"connected\"}],\"tools\":[\"Read\",\"mcp__zigame__run_lua\"]}";
        if (is_windows) {
            try self.tmp.dir.writeFile(io, .{ .sub_path = "claude-perms.ps1", .data = "[Console]::Out.WriteLine('" ++ init_line ++ "'); [Console]::Out.Flush()\r\nwhile ($true) { $line = [Console]::In.ReadLine(); if ($line -eq $null) { break } }\r\n" });
            try self.tmp.dir.writeFile(io, .{ .sub_path = "claude-perms.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0claude-perms.ps1\"\r\n" });
            return std.fs.path.join(allocator, &.{ self.base, "claude-perms.cmd" });
        }
        try self.tmp.dir.writeFile(io, .{ .sub_path = "claude-perms", .data = "#!/bin/sh\necho '" ++ init_line ++ "'\nwhile IFS= read -r line; do :; done\n" });
        try self.tmp.dir.setFilePermissions(io, "claude-perms", @fromBackingInt(@intCast(0o755)), .{});
        return std.fs.path.join(allocator, &.{ self.base, "claude-perms" });
    }
};

/// One editor run over the sandbox's project: the session, the agent (its
/// store pointed at the sandbox), the chat pane and the MCP server, wired the
/// way `game.runEditorWith` wires them.
const Editor = struct {
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    stub: *mcp.StubOps,
    server: *mcp.Server,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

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
        self.* = .{ .session = session, .agent = agent, .stub = stub, .server = server, .pane = ChatPane.initLive(allocator, session, agent) };
        try agent.spawn();
        return self;
    }

    /// Torn down in the editor's own order: the agent stops, the server
    /// joins, then everything is freed.
    fn close(self: *Editor) void {
        self.agent.stop();
        // A prompt still open would keep the listener in the bridge.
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

    pub fn draw(self: *Editor) void {
        self.pane.draw(&self.ctx);
    }

    fn lastIsCard(self: *Editor) bool {
        const count = self.pane.convo.count();
        return count > 0 and self.pane.convo.entries.items[count - 1] == .approval;
    }

    fn hasCard(self: *Editor) bool {
        for (self.pane.convo.entries.items) |entry| {
            if (entry == .approval) return true;
        }
        return false;
    }
};

/// Plays the CLI's MCP client on its own thread: POSTs one `approve` call to
/// the editor's MCP server and waits, as the CLI does, for the answer.
const ApproveCall = struct {
    port: u16,
    arguments: []const u8,
    reply: ?[]u8 = null,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *ApproveCall) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *ApproveCall) void {
        defer self.done.store(true, .release);
        self.post() catch |err| {
            self.failure = err;
        };
    }

    fn post(self: *ApproveCall) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"approve\",\"arguments\":{s}}}}}", .{self.arguments});
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{self.port});
        var client: std.http.Client = .{ .allocator = arena, .io = io };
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

    /// Wait for the answer, however late a busy machine brings it back: the
    /// editor has given it, and a wait that never ends is a bug the hang
    /// stop names, with a line every minute saying what this still waits for.
    fn finish(self: *ApproveCall) ![]const u8 {
        var patience: Patience = .start(io, "the answer over HTTP");
        while (!self.done.load(.acquire)) {
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.failure) |err| return err;
        return self.reply orelse error.NoReply;
    }

    /// Never leave a failed test waiting ten minutes on the bridge: every
    /// open prompt is failed (a stopped CLI would not do it — `stop` does
    /// nothing to a session whose process already went).
    fn abandon(self: *ApproveCall, editor: *Editor) void {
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

/// Pump the pane until `done`, with no deadline: the stand-in CLI's start
/// and a prompt's way over HTTP run on other processes and threads, which a
/// busy machine runs seconds late (a PowerShell stand-in's start alone).
fn pumpUntil(editor: *Editor, comptime done: fn (*Editor) bool) void {
    var patience: Patience = .start(io, "the agent's session");
    while (true) {
        editor.pane.pumpAgent();
        if (done(editor)) return;
        if (patience.due()) std.debug.print("  the agent is {s}; the chat holds {d} entries\n", .{ @tagName(editor.agent.status), editor.pane.convo.count() });
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn ready(editor: *Editor) bool {
    return editor.agent.status == .ready;
}

/// The pane's frame as the UI dump's indented tree (labels included).
fn dumpText(harness: *harness_mod.Harness, editor: *Editor) ![]u8 {
    try harness.settle(editor, 4);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try harness.dumpUi(editor, &out.writer, .tree);
    return out.toOwnedSlice();
}

/// A click in the middle of the widget showing exactly `text`, once the
/// frame has settled (a card's first frame is not yet laid out).
fn clickText(harness: *harness_mod.Harness, editor: *Editor, text: []const u8) !void {
    try harness.settle(editor, 4);
    var lint = try harness.lintUi(editor, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.text, text)) continue;
        try harness.open();
        try harness.moveTo(widget.physical.x + widget.physical.w / 2, widget.physical.y + widget.physical.h / 2);
        try harness.press();
        try harness.release();
        editor.draw();
        try harness.close();
        return;
    }
    return error.TextNotDrawn;
}

/// How each CLI asks about `run_lua` through the bridge.
fn promptFor(provider: agent_mod.Provider, source: []const u8, buffer: []u8) ![]const u8 {
    return switch (provider) {
        // Claude Code's `--permission-prompt-tool` call.
        .claude => std.fmt.bufPrint(buffer, "{{\"tool_name\":\"mcp__zigame__run_lua\",\"input\":{{\"source\":\"{s}\"}},\"tool_use_id\":\"toolu_01\"}}", .{source}),
        // Codex's PermissionRequest hook:
        // Claude's naming, plus `hook_event_name`.
        else => std.fmt.bufPrint(buffer, "{{\"tool_name\":\"mcp__zigame__run_lua\",\"input\":{{\"source\":\"{s}\"}},\"tool_use_id\":\"turn-1\",\"hook_event_name\":\"PermissionRequest\"}}", .{source}),
    };
}

fn isAllow(provider: agent_mod.Provider, reply: []const u8) bool {
    return switch (provider) {
        .claude => std.mem.startsWith(u8, reply, "{\"behavior\":\"allow\""),
        else => std.mem.eql(u8, reply, "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}"),
    };
}

test "Always allow on the card is kept by the engine, and after a restart the same prompt runs without a card — Claude Code and Codex" {
    for ([_]agent_mod.Provider{ .claude, .codex }) |provider| {
        var harness = try harness_mod.openShared(allocator, 560, 900);
        defer harness.deinit();
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const cli = if (provider == .claude) try sandbox.writeClaude() else try allocator.dupe(u8, "C:/fake/codex-perms.exe");
        defer allocator.free(cli);
        var buffer: [256]u8 = undefined;

        // ── The first run: the card, and a click on Always allow. ──
        {
            const editor = try Editor.open(&sandbox, provider, cli);
            defer editor.close();
            pumpUntil(editor, ready);
            try expect(ready(editor));
            var call: ApproveCall = .{ .port = editor.server.port(), .arguments = try promptFor(provider, "return 1", &buffer) };
            try call.start();
            defer call.abandon(editor);
            pumpUntil(editor, Editor.lastIsCard);
            const tree = try dumpText(&harness, editor);
            defer allocator.free(tree);
            try expect(std.mem.indexOf(u8, tree, "Allow run_lua?") != null);
            try expect(std.mem.indexOf(u8, tree, "Always allow") != null);
            try clickText(&harness, editor, "Always allow");
            const reply = try call.finish();
            try expect(isAllow(provider, reply));
            const after = try dumpText(&harness, editor);
            defer allocator.free(after);
            try expect(std.mem.indexOf(u8, after, "Always allowed in this project") != null);
        }
        // The engine kept it — per user (the sandbox's store), per project —
        // and the project got nothing a CLI would read as a rule.
        try expect(permissions.allowsIn(allocator, io, sandbox.store_file, sandbox.root, .of("run_lua")));
        var project_dir = try std.Io.Dir.cwd().openDir(io, sandbox.root, .{});
        defer project_dir.close(io);
        try std.testing.expectError(error.FileNotFound, project_dir.access(io, ".claude/settings.local.json", .{}));

        // ── The editor restarts: a new session, pane and server. ──
        const editor = try Editor.open(&sandbox, provider, cli);
        defer editor.close();
        pumpUntil(editor, ready);
        var call: ApproveCall = .{ .port = editor.server.port(), .arguments = try promptFor(provider, "return 2", &buffer) };
        try call.start();
        defer call.abandon(editor);
        const reply = try call.finish();
        try expect(isAllow(provider, reply));
        editor.pane.pumpAgent();
        try expect(!editor.hasCard());
        const tree = try dumpText(&harness, editor);
        defer allocator.free(tree);
        try expect(std.mem.indexOf(u8, tree, "run_lua ran without asking") != null);
        try expect(std.mem.indexOf(u8, tree, "/permissions to change that") != null);
        // The quiet line sits on the pane's layout rules.
        var lint = try harness.lintUi(editor, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("always-allowed line: {s}:{d} {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}

test "Allow once on the card asks again on the next prompt, and Deny tells the agent the words typed" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const editor = try Editor.open(&sandbox, .codex, "C:/fake/codex-perms.exe");
    defer editor.close();
    pumpUntil(editor, ready);
    var buffer: [256]u8 = undefined;
    {
        var call: ApproveCall = .{ .port = editor.server.port(), .arguments = try promptFor(.codex, "return 1", &buffer) };
        try call.start();
        defer call.abandon(editor);
        pumpUntil(editor, Editor.lastIsCard);
        try clickText(&harness, editor, "Allow once");
        try expect(isAllow(.codex, try call.finish()));
    }
    try expect(!permissions.allowsIn(allocator, io, sandbox.store_file, sandbox.root, .of("run_lua")));
    // The next prompt is a card again.
    var call: ApproveCall = .{ .port = editor.server.port(), .arguments = try promptFor(.codex, "return 3", &buffer) };
    try call.start();
    defer call.abandon(editor);
    pumpUntil(editor, Editor.lastIsCard);
    try expect(editor.lastIsCard());
    // Deny with the words typed under the card.
    try clickText(&harness, editor, "Tell it what you want instead");
    try harness.open();
    try harness.typeText("use set_component");
    editor.draw();
    try harness.close();
    try clickText(&harness, editor, "Deny");
    const reply = try call.finish();
    try std.testing.expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"use set_component\"}}}", reply);
}

/// Two cards are open: the pane shows two "Allow" titles.
fn twoCards(editor: *Editor) bool {
    var count: usize = 0;
    for (editor.pane.convo.entries.items) |entry| {
        if (entry == .approval) count += 1;
    }
    return count >= 2;
}

/// A long instruction for a web fetch, as Claude Code's own subagent writes them
/// (the first-hour walk, 2026-12-05: nine cards that all read "Report: exact
/// license shown on the page …" and none the address).
const long_fetch_prompt = "Report: exact license shown on the page (quote the license line verbatim), view/perspective (top-down, side-view), tile size and the full list of animals";

test "An Allow card tells a newcomer the address a web fetch reaches, and what the agent says its shell command is for" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    pumpUntil(editor, ready);
    try expect(ready(editor));
    {
        var call: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"WebFetch\",\"input\":{\"url\":\"https://example.com/fox-kit\",\"prompt\":\"" ++ long_fetch_prompt ++ "\"},\"tool_use_id\":\"toolu_02\"}" };
        try call.start();
        defer call.abandon(editor);
        pumpUntil(editor, Editor.lastIsCard);
        const tree = try dumpText(&harness, editor);
        defer allocator.free(tree);
        try expect(std.mem.indexOf(u8, tree, "Allow WebFetch?") != null);
        // The address is what the person judges; the instruction can wait.
        try expect(std.mem.indexOf(u8, tree, "https://example.com/fox-kit") != null);
        try clickText(&harness, editor, "Allow once");
        try expect(isAllow(.claude, try call.finish()));
    }
    {
        var call: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"Bash\",\"input\":{\"command\":\"sed -n '140,240p' AGENTS.md | grep -o '^- [A-Za-z0-9]* ([A-Za-z ]*)' | cut -c1-200 | sort | uniq -c | sort -rn | head -40\",\"description\":\"List the component names in the project guide\"},\"tool_use_id\":\"toolu_03\"}" };
        try call.start();
        defer call.abandon(editor);
        pumpUntil(editor, Editor.lastIsCard);
        const tree = try dumpText(&harness, editor);
        defer allocator.free(tree);
        // The agent's plain words on the title; the command itself under it.
        try expect(std.mem.indexOf(u8, tree, "Allow Bash: List the component names in the project guide?") != null);
        try expect(std.mem.indexOf(u8, tree, "sed -n '140,240p' AGENTS.md") != null);
        var lint = try harness.lintUi(editor, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        // The title is whole. The command under it is one line that keeps its
        // own width in dvui-ds's card, so a long one is cut at the card's edge
        // as it was before (an open dvui-ds item: the detail should expand or
        // wrap); nothing else on the card may break a rule.
        const command_line = for (lint.dump.frame.widgets) |widget| {
            if (std.mem.startsWith(u8, widget.text, "sed -n '140,240p' AGENTS.md")) break widget;
        } else return error.CommandNotDrawn;
        var unexpected: usize = 0;
        for (lint.findings.items) |finding| {
            if (finding.rule == .elided and finding.src_line == command_line.src_line and std.mem.eql(u8, finding.src_file, command_line.src_file)) continue;
            std.debug.print("bash card: {s}:{d} {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            unexpected += 1;
        }
        try std.testing.expectEqual(@as(usize, 0), unexpected);
        try clickText(&harness, editor, "Allow once");
        try expect(isAllow(.claude, try call.finish()));
    }
}

test "agent_net_card: the game's network request in the agent's run reads as what it opens, never a tool name, and Deny keeps it closed" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    pumpUntil(editor, ready);
    try expect(ready(editor));
    {
        var call: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"mcp__zigame__allow_game_network\",\"input\":{\"request\":\"join 127.0.0.1:4242\"},\"tool_use_id\":\"toolu_04\"}" };
        try call.start();
        defer call.abandon(editor);
        pumpUntil(editor, Editor.lastIsCard);
        const tree = try dumpText(&harness, editor);
        defer allocator.free(tree);
        if (std.mem.indexOf(u8, tree, "Allow the game to join 127.0.0.1:4242?") == null) std.debug.print("network card: {s}\n", .{tree});
        try expect(std.mem.indexOf(u8, tree, "Allow the game to join 127.0.0.1:4242?") != null);
        try expect(std.mem.indexOf(u8, tree, "The agent's test run: the game's own code asks to open the network") != null);
        try expect(std.mem.indexOf(u8, tree, "allow_game_network") == null);
        var lint = try harness.lintUi(editor, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| std.debug.print("network card: {s}:{d} {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
        try clickText(&harness, editor, "Deny");
        const reply = try call.finish();
        try expect(std.mem.startsWith(u8, reply, "{\"behavior\":\"deny\""));
    }
    try expect(!permissions.allowsIn(allocator, io, sandbox.store_file, sandbox.root, .of("allow_game_network")));
    var call: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"mcp__zigame__allow_game_network\",\"input\":{\"request\":\"host 4242\"},\"tool_use_id\":\"toolu_05\"}" };
    try call.start();
    defer call.abandon(editor);
    pumpUntil(editor, Editor.lastIsCard);
    const tree = try dumpText(&harness, editor);
    defer allocator.free(tree);
    try expect(std.mem.indexOf(u8, tree, "Allow the game to host a match on UDP port 4242?") != null);
    try clickText(&harness, editor, "Allow once");
    try expect(isAllow(.claude, try call.finish()));
    try expect(!permissions.allowsIn(allocator, io, sandbox.store_file, sandbox.root, .of("allow_game_network")));
}

test "Always allow on one card answers every open card it now covers, so a newcomer clicks once" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    pumpUntil(editor, ready);
    try expect(ready(editor));
    // Claude Code's subagent fetches pages in parallel: two cards at once.
    var first: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"WebFetch\",\"input\":{\"url\":\"https://example.com/a\",\"prompt\":\"licence\"},\"tool_use_id\":\"toolu_04\"}" };
    try first.start();
    defer first.abandon(editor);
    var second: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"WebFetch\",\"input\":{\"url\":\"https://example.com/b\",\"prompt\":\"licence\"},\"tool_use_id\":\"toolu_05\"}" };
    try second.start();
    defer second.abandon(editor);
    pumpUntil(editor, twoCards);
    try expect(twoCards(editor));
    try clickText(&harness, editor, "Always allow");
    try expect(isAllow(.claude, try first.finish()));
    // The other card asked about the same tool, which is now always allowed:
    // it is answered too, not left for a second click.
    try expect(isAllow(.claude, try second.finish()));
    try expect(!editor.hasCard());
    const tree = try dumpText(&harness, editor);
    defer allocator.free(tree);
    try expect(std.mem.indexOf(u8, tree, "https://example.com/a") != null);
    try expect(std.mem.indexOf(u8, tree, "https://example.com/b") != null);
}

test "Always allow leaves a newcomer's card about another tool waiting" {
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cli = try sandbox.writeClaude();
    defer allocator.free(cli);
    const editor = try Editor.open(&sandbox, .claude, cli);
    defer editor.close();
    pumpUntil(editor, ready);
    var fetch: ApproveCall = .{ .port = editor.server.port(), .arguments = "{\"tool_name\":\"WebFetch\",\"input\":{\"url\":\"https://example.com/a\",\"prompt\":\"licence\"},\"tool_use_id\":\"toolu_06\"}" };
    try fetch.start();
    defer fetch.abandon(editor);
    pumpUntil(editor, Editor.lastIsCard);
    var buffer: [256]u8 = undefined;
    var lua: ApproveCall = .{ .port = editor.server.port(), .arguments = try promptFor(.claude, "return 4", &buffer) };
    try lua.start();
    defer lua.abandon(editor);
    pumpUntil(editor, twoCards);
    try expect(twoCards(editor));
    try clickText(&harness, editor, "Always allow");
    try expect(isAllow(.claude, try fetch.finish()));
    // run_lua was never allowed: its card waits for the person.
    editor.pane.pumpAgent();
    try expect(editor.hasCard());
    try expect(!lua.done.load(.acquire));
    try clickText(&harness, editor, "Deny");
    try expect(!isAllow(.claude, try lua.finish()));
}
