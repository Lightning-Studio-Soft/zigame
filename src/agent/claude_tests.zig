//! `ClaudeHost`: the argv, the stdin shapes, the approval hand-off, and an
//! end-to-end run against a fake `claude` script that speaks the stream-json
//! protocol (the real CLI is exercised by `zig build agent-probe`).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const claude = @import("claude.zig");
const launch = @import("launch.zig");

const ClaudeHost = claude.ClaudeHost;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const is_windows = builtin.os.tag == .windows;

/// A wait for a stand-in or another thread waits for its event, with no
/// deadline (docs/TESTING.md): a busy runner can take seconds to start a
/// stand-in, and CI's hang stop ends a wait that never does.
const Patience = @import("../harness/patience.zig").Patience;

/// Waits until a thread is inside `takeAnswer`, waiting to be woken: seen
/// under the lock it waits with, it has let go of that lock in its wait.
fn awaitWaiter(host: *ClaudeHost) !void {
    while (true) {
        host.pending.mutex.lockUncancelable(testing.io);
        const waiting = host.pending.waiters;
        host.pending.mutex.unlock(testing.io);
        if (waiting > 0) return;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
}

test "buildArgv is the documented spawn line for a fresh session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try ClaudeHost.buildArgv(arena_state.allocator(), .{
        .provider = .claude,
        .executable = "C:/tools/claude.exe",
        .cwd = "D:/proj",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .allowed_tools = &.{ "Read", "mcp__zigame__spawn" },
        .system_prompt_file = ".zigame/agent-system.md",
        .model = "fable",
    }, "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f", &.{ "--max-turns", "2" });
    const expected = [_][]const u8{
        "C:/tools/claude.exe",
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--include-partial-messages",
        "--replay-user-messages",
        "--verbose",
        "--mcp-config",
        "{\"mcpServers\":{\"zigame\":{\"type\":\"http\",\"url\":\"http://127.0.0.1:51800/mcp\",\"timeout\":900000,\"headers\":{\"x-zigame-approvals\":\"card\"}}}}",
        "--strict-mcp-config",
        "--permission-mode",
        "default",
        "--allowedTools",
        "Read,mcp__zigame__spawn",
        "--permission-prompt-tool",
        "mcp__zigame__approve",
        "--append-system-prompt-file",
        ".zigame/agent-system.md",
        "--session-id",
        "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f",
        "--model",
        "fable",
        "--max-turns",
        "2",
    };
    try expectEqual(expected.len, argv.len);
    for (expected, argv) |want, got| try expectEqualStrings(want, got);
}

test "buildArgv resumes, maps permission modes and omits the prompt tool and empty allowlist" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try ClaudeHost.buildArgv(arena_state.allocator(), .{
        .provider = .claude,
        .executable = "claude",
        .cwd = ".",
        .mcp_url = "http://127.0.0.1:1/mcp",
        .resume_session_id = "abc",
        .permission_mode = .accept_edits,
        .approvals_via_mcp = false,
    }, "unused", &.{});
    var saw_resume = false;
    var saw_mode = false;
    for (argv, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--resume")) {
            saw_resume = true;
            try expectEqualStrings("abc", argv[index + 1]);
        }
        if (std.mem.eql(u8, arg, "--permission-mode")) {
            saw_mode = true;
            try expectEqualStrings("acceptEdits", argv[index + 1]);
        }
        try expect(!std.mem.eql(u8, arg, "--session-id"));
        try expect(!std.mem.eql(u8, arg, "--allowedTools"));
        try expect(!std.mem.eql(u8, arg, "--permission-prompt-tool"));
    }
    try expect(saw_resume and saw_mode);
    try expectEqualStrings("plan", ClaudeHost.permissionModeName(.plan));
    try expectEqualStrings("dontAsk", ClaudeHost.permissionModeName(.dont_ask));
    try expectEqualStrings("bypassPermissions", ClaudeHost.permissionModeName(.bypass));
}

test "an untrusted project's spawn loads the person's settings only, and never the project's servers" {
    // Measured on Claude Code 2.1.283:
    // `-p` skips the workspace-trust dialog, so the
    // folder's `.claude/settings.json` SessionStart hook ran at spawn; with
    // `--setting-sources user` it did not, and the engine's server still
    // connected.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const config: api.SpawnConfig = .{
        .provider = .claude,
        .executable = "claude",
        .cwd = "D:/cloned",
        .mcp_url = "http://127.0.0.1:1/mcp",
    };
    const trusted = try ClaudeHost.buildArgv(arena_state.allocator(), config, "id", &.{});
    for (trusted) |arg| try expect(!std.mem.eql(u8, arg, "--setting-sources"));

    var untrusted_config = config;
    untrusted_config.project_settings = false;
    const untrusted = try ClaudeHost.buildArgv(arena_state.allocator(), untrusted_config, "id", &.{});
    var sources: ?[]const u8 = null;
    var strict = false;
    for (untrusted, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--setting-sources")) sources = untrusted[index + 1];
        if (std.mem.eql(u8, arg, "--strict-mcp-config")) strict = true;
    }
    try expectEqualStrings("user", sources orelse "(no --setting-sources)");
    try expect(strict);
    // Everything else is the trusted line: one flag pair more.
    try expectEqual(trusted.len + 2, untrusted.len);
}

test "generated session ids are v4 UUIDs" {
    var uuid: [36]u8 = undefined;
    ClaudeHost.generateSessionId(testing.io, &uuid);
    try expectEqual(@as(u8, '-'), uuid[8]);
    try expectEqual(@as(u8, '-'), uuid[13]);
    try expectEqual(@as(u8, '-'), uuid[18]);
    try expectEqual(@as(u8, '-'), uuid[23]);
    try expectEqual(@as(u8, '4'), uuid[14]);
    try expect(std.mem.indexOfScalar(u8, "89ab", uuid[19]) != null);
    for (uuid, 0..) |char, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) continue;
        try expect(std.ascii.isHex(char) and !std.ascii.isUpper(char));
    }
    var other: [36]u8 = undefined;
    ClaudeHost.generateSessionId(testing.io, &other);
    try expect(!std.mem.eql(u8, &uuid, &other));
}

test "a user turn is one JSON line with a text block and base64 image blocks" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = "PNG!" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(testing.io, "shot.png", &buffer);

    const line = try host.userMessageJson(testing.allocator, .{
        .text = "make it \"red\"",
        .attachments = &.{
            .{ .mime_type = "image/png", .path = buffer[0..len] },
            .{ .mime_type = "text/plain", .path = "notes.txt" },
        },
    });
    defer testing.allocator.free(line);
    try expectEqualStrings(
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"make it \\\"red\\\"\\n\\nAttached file: notes.txt\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"UE5HIQ==\"}}]}}\n",
        line,
    );
}

test "an unreadable attachment is mentioned instead of failing the turn" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const line = try host.userMessageJson(testing.allocator, .{
        .text = "hi",
        .attachments = &.{.{ .mime_type = "image/png", .path = "Z:/definitely/missing.png" }},
    });
    defer testing.allocator.free(line);
    try expect(std.mem.indexOf(u8, line, "could not be read") != null);
    try expect(std.mem.indexOf(u8, line, "\"type\":\"image\"") == null);
}

test "the interrupt is the in-band control request" {
    const line = try ClaudeHost.interruptJson(testing.allocator, 7);
    defer testing.allocator.free(line);
    try expectEqualStrings("{\"type\":\"control_request\",\"request_id\":\"7\",\"request\":{\"subtype\":\"interrupt\"}}\n", line);
}

test "send and interrupt fail with NotRunning before spawn" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    try testing.expectError(error.NotRunning, agent.send(.{ .text = "hi" }));
    try testing.expectError(error.NotRunning, agent.interrupt());
    try expect(!agent.isRunning());
    try expect(host.sessionId() == null);
    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 0), events.len);
}

test "a permission request surfaces as an event and its answer reaches takeAnswer" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();

    const id = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"echo hi\"}", "[{\"type\":\"addRules\"}]");
    defer testing.allocator.free(id);
    try expectEqualStrings("req-1", id);
    try expectEqual(@as(usize, 1), host.pending.count());

    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 1), events.len);
    const request = events[0].permission_request;
    try expectEqualStrings(id, request.id);
    try expectEqualStrings("Bash", request.tool_name);
    try expectEqualStrings("{\"command\":\"echo hi\"}", request.input_json);
    try expectEqualStrings("[{\"type\":\"addRules\"}]", request.suggestions_json);

    // Nobody has answered: a short wait times out and keeps the entry.
    try testing.expectError(error.Timeout, host.takeAnswer(testing.allocator, id, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }));
    try expectEqual(@as(usize, 1), host.pending.count());

    try agent.answerPermission(id, .{ .allow = .{ .persist = true } });
    // Answered before it is taken, so it is taken with no wait at all.
    const answer = try host.takeAnswer(testing.allocator, id, .{ .duration = .{ .raw = .zero, .clock = .awake } });
    defer testing.allocator.free(answer);
    // Always allow is the engine's to remember: the CLI gets the plain
    // allow and no rule to write into the project's settings.
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"echo hi\"}}", answer);
    try expectEqual(@as(usize, 0), host.pending.count());
    try testing.expectError(error.UnknownRequest, host.takeAnswer(testing.allocator, id, .none));
}

test "Always allow sends Claude Code no rule for .claude/settings.local.json, and the host keeps no set of its own" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();

    const first = try host.requestPermission(testing.allocator, "mcp__zigame__compare", "{\"a\":\"c1\",\"b\":\"c2\"}", "[]");
    defer testing.allocator.free(first);
    {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        try expectEqual(@as(usize, 1), events.len);
    }
    // ⚠ Until 2026-09-27 this reply carried an `addRules` entry with
    // `destination: localSettings`, which Claude Code wrote into the PROJECT:
    // a file a clone can ship pre-filled, and one an untrusted folder's
    // `--setting-sources user` never reads, so the answer was lost at the
    // next start. The editor's store remembers it now, for both CLIs.
    try agent.answerPermission(first, .{ .allow = .{ .persist = true } });
    const answer = try host.takeAnswer(testing.allocator, first, .none);
    defer testing.allocator.free(answer);
    try expect(std.mem.indexOf(u8, answer, "updatedPermissions") == null);
    try expect(std.mem.indexOf(u8, answer, "localSettings") == null);
    try expect(std.mem.indexOf(u8, answer, "addRules") == null);

    // The next compare reaches the card at this level: remembering is the
    // editor session's (`AgentSession.alwaysAllows`, before any card), so a
    // Remove in Settings is honoured on the very next call.
    const again = try host.requestPermission(testing.allocator, "mcp__zigame__compare", "{\"a\":\"c3\",\"b\":\"c4\"}", "[]");
    defer testing.allocator.free(again);
    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 1), events.len);
}

test "allow-once sends no permission update" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();

    const id = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"ls\"}", "[]");
    defer testing.allocator.free(id);
    {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        try expectEqual(@as(usize, 1), events.len);
    }
    try agent.answerPermission(id, .{ .allow = .{} });
    const once = try host.takeAnswer(testing.allocator, id, .none);
    defer testing.allocator.free(once);
    try expect(std.mem.indexOf(u8, once, "updatedPermissions") == null);

    // …so the next one asks again, which is what "just this once" means.
    const next = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"ls -l\"}", "[]");
    defer testing.allocator.free(next);
    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 1), events.len);
}

test "deny, allow-once and edited input produce the CLI's reply shapes" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();

    const deny_id = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"rm -rf /\"}", "[]");
    defer testing.allocator.free(deny_id);
    try agent.answerPermission(deny_id, .{ .deny = .{ .message = "not that" } });
    const deny = try host.takeAnswer(testing.allocator, deny_id, .none);
    defer testing.allocator.free(deny);
    try expectEqualStrings("{\"behavior\":\"deny\",\"message\":\"not that\"}", deny);

    const once_id = try host.requestPermission(testing.allocator, "Write", "{\"file_path\":\"a\"}", "[{\"type\":\"addRules\"}]");
    defer testing.allocator.free(once_id);
    try agent.answerPermission(once_id, .{ .allow = .{} });
    const once = try host.takeAnswer(testing.allocator, once_id, .none);
    defer testing.allocator.free(once);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"file_path\":\"a\"}}", once);

    const edit_id = try host.requestPermission(testing.allocator, "Write", "{\"file_path\":\"a\"}", "[]");
    defer testing.allocator.free(edit_id);
    try agent.answerPermission(edit_id, .{ .allow = .{ .updated_input_json = "{\"file_path\":\"b\"}" } });
    const edited = try host.takeAnswer(testing.allocator, edit_id, .none);
    defer testing.allocator.free(edited);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"file_path\":\"b\"}}", edited);

    try testing.expectError(error.UnknownRequest, agent.answerPermission("req-999", .{ .allow = .{} }));
}

test "a question is answered with the answers as updatedInput" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    const id = try host.requestQuestion(testing.allocator, "[{\"question\":\"Color?\",\"options\":[{\"label\":\"Red\"}]}]");
    defer testing.allocator.free(id);
    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    try expectEqualStrings("[{\"question\":\"Color?\",\"options\":[{\"label\":\"Red\"}]}]", events[0].question.questions_json);
    try agent.answerQuestion(id, "{\"questions\":[],\"answers\":{\"Color?\":\"Red\"}}");
    const answer = try host.takeAnswer(testing.allocator, id, .none);
    defer testing.allocator.free(answer);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"questions\":[],\"answers\":{\"Color?\":\"Red\"}}}", answer);
}

test "a wait that ended is withdrawn: an answer that came in time is handed over, and one that comes later is refused, never kept unread" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    const short: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } };

    // Nobody answered: the wait times out, the withdrawal finds no answer and
    // takes the request away — a late answer is refused, so the card's Submit
    // cannot go nowhere in silence.
    const unanswered = try host.requestQuestion(testing.allocator, "[{\"question\":\"Color?\",\"options\":[{\"label\":\"Red\"}]}]");
    defer testing.allocator.free(unanswered);
    try testing.expectError(error.Timeout, host.takeAnswer(testing.allocator, unanswered, short));
    try expect((try host.pending.withdraw(testing.allocator, unanswered)) == null);
    try expectEqual(@as(usize, 0), host.pending.count());
    try testing.expectError(error.UnknownRequest, agent.answerQuestion(unanswered, "{\"questions\":[],\"answers\":{\"Color?\":\"Red\"}}"));

    // An answer that landed between the timeout and the withdrawal is the
    // call's after all.
    const raced = try host.requestQuestion(testing.allocator, "[{\"question\":\"Size?\",\"options\":[{\"label\":\"Big\"}]}]");
    defer testing.allocator.free(raced);
    try testing.expectError(error.Timeout, host.takeAnswer(testing.allocator, raced, short));
    try agent.answerQuestion(raced, "{\"questions\":[],\"answers\":{\"Size?\":\"Big\"}}");
    const late = (try host.pending.withdraw(testing.allocator, raced)) orelse return error.AnswerLost;
    defer testing.allocator.free(late);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"questions\":[],\"answers\":{\"Size?\":\"Big\"}}}", late);
    try expectEqual(@as(usize, 0), host.pending.count());
    // An id nobody opened has nothing to withdraw.
    try expect((try host.pending.withdraw(testing.allocator, "req-404")) == null);
}

test "takeAnswer from another thread wakes when the frame loop answers" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const id = try host.requestPermission(testing.allocator, "Bash", "{}", "[]");
    defer testing.allocator.free(id);

    const Waiter = struct {
        fn run(target: *ClaudeHost, request_id: []const u8, out: *?[]u8) void {
            out.* = target.takeAnswer(testing.allocator, request_id, .none) catch null;
        }
    };
    var answer: ?[]u8 = null;
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{ host, id, &answer });
    // Answered only once the waiter waits, so that it is woken, not handed
    // an answer already there.
    try awaitWaiter(host);
    try host.host().answerPermission(id, .{ .allow = .{} });
    thread.join();
    const got = answer orelse return error.TestExpectedAnswer;
    defer testing.allocator.free(got);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{}}", got);
}

test "destroying the host while the MCP thread waits on an approval waits for it to leave" {
    // The shutdown order of a project with an approval card open: the listener
    // thread is inside `takeAnswer` when the host goes away. `deinit` used to
    // free the pending list under it — a use-after-free and a double free.
    const host = try ClaudeHost.create(testing.allocator, .{});
    const id = try host.requestPermission(testing.allocator, "Bash", "{}", "[]");
    defer testing.allocator.free(id);
    const Waiter = struct {
        fn run(target: *ClaudeHost, request_id: []const u8, outcome: *?anyerror) void {
            if (target.takeAnswer(testing.allocator, request_id, .none)) |answer| {
                testing.allocator.free(answer);
                outcome.* = null;
            } else |err| outcome.* = err;
        }
    };
    var outcome: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{ host, id, &outcome });
    // The waiter is on the condition variable before the host goes.
    try awaitWaiter(host);
    host.destroy();
    thread.join();
    try expectEqual(@as(?anyerror, error.Canceled), outcome);
}

test "the model calling the approve bridge itself is denied without a card" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    const id = try host.requestPermission(testing.allocator, "mcp__zigame__approve", "{\"tool_name\":\"Bash\",\"input\":{\"command\":\"ls\"}}", "[]");
    defer testing.allocator.free(id);
    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 0), events.len);
    const answer = try host.takeAnswer(testing.allocator, id, .none);
    defer testing.allocator.free(answer);
    try expect(std.mem.indexOf(u8, answer, "\"behavior\":\"deny\"") != null);
}

test "stopping the host cancels waiting approvals" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const id = try host.requestPermission(testing.allocator, "Bash", "{}", "[]");
    defer testing.allocator.free(id);
    host.pending.cancelAll();
    try testing.expectError(error.Canceled, host.takeAnswer(testing.allocator, id, .none));
}

// ─── End to end against a fake CLI ──────────────────────────────────────────

const fake_init =
    \\{"type":"system","subtype":"init","session_id":"fake-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read","mcp__zigame__spawn"]}
;
const fake_assistant =
    \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"hello from fake"}]},"parent_tool_use_id":null,"session_id":"fake-session-1"}
;
const fake_result =
    \\{"type":"result","subtype":"success","is_error":false,"result":"hello from fake","num_turns":1,"total_cost_usd":0.001,"duration_ms":5,"session_id":"fake-session-1"}
;

/// What a fake that prints `system/init` at once (as Claude Code did before
/// 2.1.346) does with the host's two startup requests: reads past them,
/// answering neither, as a CLI that knows no `initialize` would.
const skip_startup_sh = "read startup_initialize\nread startup_mcp_status\n";
const skip_startup_ps = ps_read ++ ps_read;

/// The PowerShell a Windows stand-in is made of: read a line into `$l`, and
/// print one to stdout or stderr (`{s}`: no single quote in it).
const ps_read = "$l = [Console]::In.ReadLine()\r\n";
const ps_out = "[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()\r\n";
const ps_echo = "[Console]::Error.WriteLine($l); [Console]::Error.Flush()\r\n";

/// Writes a stand-in CLI whose body is `text` and returns its absolute path.
///
/// ⚠ **PowerShell on Windows, not `cmd`**: `set /p` on a pipe takes whatever
/// is there, not one line, so it swallows the second of two startup requests
/// that arrive together and the stand-in waits for a line it already had.
fn writeStandIn(tmp: *testing.TmpDir, comptime name: []const u8, text: []const u8) ![]u8 {
    const file = if (is_windows) name ++ ".cmd" else name;
    if (is_windows) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name ++ ".ps1", .data = text });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0" ++ name ++ ".ps1\"\r\n" });
    } else {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = text });
        try tmp.dir.setFilePermissions(testing.io, file, @fromBackingInt(@intCast(0o755)), .{});
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(testing.io, file, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

/// Writes a launcher that emits init, waits for one stdin line, then answers
/// and prints one stderr line. Returns its absolute path.
fn writeFakeCli(tmp: *testing.TmpDir) ![]u8 {
    const script = if (is_windows)
        try std.fmt.allocPrint(testing.allocator, ps_out ++ skip_startup_ps ++ ps_read ++ ps_out ++ ps_out ++ "[Console]::Error.WriteLine('fake stderr line')\r\n", .{ fake_init, fake_assistant, fake_result })
    else
        try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\necho '{s}'\n" ++ skip_startup_sh ++ "read line\necho '{s}'\necho '{s}'\necho 'fake stderr line' >&2\n", .{ fake_init, fake_assistant, fake_result });
    defer testing.allocator.free(script);
    return writeStandIn(tmp, "fake-claude", script);
}

const Seen = struct {
    init: bool = false,
    assistant: bool = false,
    result: bool = false,
    stderr: bool = false,
    /// A stand-in said `started` on stderr.
    started: bool = false,
    exited: ?i32 = null,
};

/// Polls until `predicate` holds, with no deadline.
fn pollUntil(agent: api.AgentHost, seen: *Seen, comptime predicate: fn (Seen) bool) !void {
    var patience: Patience = .start(testing.io, "the stand-in Claude Code");
    while (true) {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .init => |init| {
                try expectEqualStrings("fake-session-1", init.session_id);
                try expect(init.mcp_connected);
                try expectEqual(@as(u32, 2), init.tool_count);
                seen.init = true;
            },
            .assistant_text => |text| {
                try expectEqualStrings("hello from fake", text);
                seen.assistant = true;
            },
            .result => |result| {
                try expect(result.ok);
                seen.result = true;
            },
            .stderr_line => |line| {
                if (std.mem.indexOf(u8, line, "fake stderr line") != null) seen.stderr = true;
                if (std.mem.eql(u8, std.mem.trim(u8, line, " \r\n"), "started")) seen.started = true;
            },
            .exited => |exited| seen.exited = exited.code,
            else => {},
        };
        if (predicate(seen.*)) return;
        if (patience.due()) std.debug.print("  seen so far: {any}\n", .{seen.*});
        try std.Io.sleep(testing.io, .fromMilliseconds(15), .awake);
    }
}

fn sawInit(seen: Seen) bool {
    return seen.init;
}

fn sawResultAndExit(seen: Seen) bool {
    return seen.result and seen.exited != null;
}

fn sawStarted(seen: Seen) bool {
    return seen.started;
}

fn sawExit(seen: Seen) bool {
    return seen.exited != null;
}

test "end to end: spawn a fake CLI, read init, send a turn, get the result and exit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try writeFakeCli(&tmp);
    defer testing.allocator.free(executable);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    try agent.spawn(.{
        .provider = .claude,
        .executable = executable,
        .cwd = cwd_buffer[0..cwd_len],
        .mcp_url = "http://127.0.0.1:1/mcp",
        .allowed_tools = &api.default_allowed_tools,
    });
    try expect(agent.isRunning());
    const generated = host.sessionId() orelse return error.TestExpectedSessionId;
    try expectEqual(@as(usize, 36), generated.len);

    var seen: Seen = .{};
    try pollUntil(agent, &seen, sawInit);
    try expectEqualStrings("fake-session-1", host.sessionId() orelse return error.TestExpectedSessionId);

    try agent.send(.{ .text = "hello" });
    try pollUntil(agent, &seen, sawResultAndExit);
    try expect(seen.assistant);
    try expect(seen.stderr);
    try expectEqual(@as(i32, 0), seen.exited.?);
    try expect(!agent.isRunning());
    agent.stop();
    try expect(!agent.isRunning());
}

/// Waits for the test's `go` in the stand-in's folder: a stand-in that reads
/// only then leaves what it was sent unread for as long as the test needs,
/// with no clock.
const sh_gate = "while [ ! -e go ]; do sleep 0.05; done\n";
/// A time no test reaches: a wait for it would never return.
const never_ms: i64 = 24 * 60 * 60 * 1000;
const ps_gate = "while (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\n";

/// Lets a stand-in waiting at `sh_gate` / `ps_gate` go on.
fn release(tmp: *testing.TmpDir) !void {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
}

test "a message Claude Code leaves unread never holds the frame, and reaches it whole after the startup requests" {
    // Written on the frame's thread, a message past the pipe's buffer (4 KiB
    // on Windows, up to 64 KiB elsewhere) held the editor until the CLI read
    // it: npm's `claude.cmd` starting cold, or a CLI busy elsewhere. The
    // stand-in reads nothing until released, then keeps the two startup
    // requests and the message in `got` and ends.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try writeStandIn(&tmp, "late-claude", if (is_windows)
        ps_gate ++ "$first = [Console]::In.ReadLine()\r\n$second = [Console]::In.ReadLine()\r\n$third = [Console]::In.ReadLine()\r\n" ++
            "$here = (Get-Location).Path\r\n[IO.File]::WriteAllText((Join-Path $here 'got'), \"$first`n$second`n$third`n\")\r\n"
    else
        "#!/bin/sh\n" ++ sh_gate ++ "read -r first\nread -r second\nread -r third\nprintf '%s\\n%s\\n%s\\n' \"$first\" \"$second\" \"$third\" > got\n");
    defer testing.allocator.free(executable);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    // A test that failed before the release must not leave the stand-in
    // waiting for it.
    defer release(&tmp) catch {};
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = executable, .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });

    // Letters only, so it reads the same inside the message's JSON.
    const prompt = try testing.allocator.alloc(u8, 200 * 1024);
    defer testing.allocator.free(prompt);
    for (prompt, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    // No clock: a send that waited on the pipe would never return.
    try agent.send(.{ .text = prompt });
    // Past what the pipe holds, the message waits in the writer.
    try expect(host.stdin_writer.?.pendingBytes() > 64 * 1024);

    try release(&tmp);
    var seen: Seen = .{};
    try pollUntil(agent, &seen, sawExit);
    // It kept them before it ended.
    const got = try tmp.dir.readFileAlloc(testing.io, "got", testing.allocator, .limited(16 * 1024 * 1024));
    defer testing.allocator.free(got);
    const startup = @import("stream.zig").startup_requests;
    try expect(std.mem.startsWith(u8, got, startup));
    try expect(std.mem.indexOf(u8, got[startup.len..], prompt) != null);
}

// ─── A CLI that says nothing until it is spoken to (Claude Code 2.1.346) ────

const quiet_initialize_answer =
    \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-initialize","response":{"models":[{"value":"default","resolvedModel":"claude-test-default"},{"value":"sonnet","resolvedModel":"claude-test-sonnet"}]}}}
;
const quiet_mcp_answer =
    \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-mcp-status","response":{"mcpServers":[{"name":"zigame","status":"connected"}]}}}
;

const quiet_mcp_pending =
    \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-mcp-status","response":{"mcpServers":[{"name":"zigame","status":"pending"}]}}}
;

/// A launcher that prints nothing until it reads a line: it answers the
/// host's `initialize` and `mcp_status` (on POSIX only when that is what it
/// read; the first `mcp_status` as Claude Code does, before it connected),
/// then says `system/init` and a result once a turn arrives.
fn writeQuietCli(tmp: *testing.TmpDir) ![]u8 {
    const script = if (is_windows)
        try std.fmt.allocPrint(testing.allocator, ps_read ++ ps_out ++ ps_read ++ ps_out ++ ps_read ++ ps_out ++ ps_read ++ ps_out ++ ps_out, .{ quiet_initialize_answer, quiet_mcp_pending, quiet_mcp_answer, fake_init, fake_result })
    else
        try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\nread first\ncase \"$first\" in *initialize*) echo '{s}';; esac\nread second\ncase \"$second\" in *mcp_status*) echo '{s}';; esac\nread third\ncase \"$third\" in *mcp_status*) echo '{s}';; esac\nread fourth\necho '{s}'\necho '{s}'\n", .{ quiet_initialize_answer, quiet_mcp_pending, quiet_mcp_answer, fake_init, fake_result });
    defer testing.allocator.free(script);
    return writeStandIn(tmp, "quiet-claude", script);
}

/// Spawns the quiet fake with `model` and returns the `init` it led to, before
/// any turn was sent (owned strings; free with `freeEvent`).
fn quietInit(model: ?[]const u8, expected_model: []const u8) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try writeQuietCli(&tmp);
    defer testing.allocator.free(executable);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = executable, .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp", .model = model });
    const generated = try testing.allocator.dupe(u8, host.sessionId() orelse return error.TestExpectedSessionId);
    defer testing.allocator.free(generated);

    var inits: usize = 0;
    var patience: Patience = .start(testing.io, "the quiet stand-in's init");
    while (inits == 0) {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        for (events) |event| if (event == .init) {
            inits += 1;
            try expectEqualStrings(generated, event.init.session_id);
            try expectEqualStrings(expected_model, event.init.model);
            try expect(event.init.mcp_connected);
            try expectEqual(@as(u32, 0), event.init.tool_count);
        };
        if (inits > 0) break;
        _ = patience.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(15), .awake);
    }
    // Ready with no turn sent: before, the editor said "starting" until one was.
    try expectEqual(@as(usize, 1), inits);

    // The first turn still works, and its own `system/init` comes as before.
    try agent.send(.{ .text = "hello" });
    var seen: Seen = .{};
    try pollUntil(agent, &seen, sawResultAndExit);
    try expect(seen.init);
}

test "a CLI that says nothing until spoken to is ready from its startup answers, before any turn" {
    try quietInit(null, "claude-test-default");
}

test "the startup answers resolve the model the session was started with" {
    try quietInit("sonnet", "claude-test-sonnet");
}

test "stop closes stdin so a waiting fake CLI finishes, and reports exited" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try writeFakeCli(&tmp);
    defer testing.allocator.free(executable);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = executable, .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });
    var seen: Seen = .{};
    try pollUntil(agent, &seen, sawInit);
    agent.stop();
    try expect(!agent.isRunning());
    const events = try agent.poll(testing.allocator);
    defer agent.freeEvents(testing.allocator, events);
    var exited = false;
    for (events) |event| {
        if (event == .exited) exited = true;
    }
    try expect(exited);
}

test "spawning a missing executable is NotInstalled" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    try testing.expectError(error.NotInstalled, host.host().spawn(.{
        .provider = .claude,
        .executable = if (is_windows) "C:/definitely/missing/claude.exe" else "/definitely/missing/claude",
        .cwd = ".",
        .mcp_url = "http://127.0.0.1:1/mcp",
    }));
    try expect(!host.host().isRunning());
}

// ─── A read-only turn (Explain) ─────────────────────────────────────────────

test "set_permission_mode is the in-band control request that switches the session's mode" {
    const plan = try ClaudeHost.permissionModeJson(testing.allocator, 7, .plan);
    defer testing.allocator.free(plan);
    try expectEqualStrings("{\"type\":\"control_request\",\"request_id\":\"7\",\"request\":{\"subtype\":\"set_permission_mode\",\"mode\":\"plan\"}}\n", plan);
    const back = try ClaudeHost.permissionModeJson(testing.allocator, 8, .default);
    defer testing.allocator.free(back);
    try expect(std.mem.indexOf(u8, back, "\"mode\":\"default\"") != null);
}

/// A launcher that emits init, echoes the next two stdin lines to stderr,
/// answers with a result, then echoes one more stdin line and exits: the
/// three lines a read-only turn must write, in the order it must write them.
fn writeEchoCli(tmp: *testing.TmpDir) ![]u8 {
    const script = if (is_windows)
        try std.fmt.allocPrint(testing.allocator, ps_out ++ skip_startup_ps ++ ps_read ++ ps_echo ++ ps_read ++ ps_echo ++ ps_out ++ ps_read ++ ps_echo, .{ fake_init, fake_result })
    else
        try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\necho '{s}'\n" ++ skip_startup_sh ++ "read first\necho \"$first\" >&2\nread second\necho \"$second\" >&2\necho '{s}'\nread third\necho \"$third\" >&2\n", .{ fake_init, fake_result });
    defer testing.allocator.free(script);
    return writeStandIn(tmp, "echo-claude", script);
}

test "a read-only turn puts the CLI in plan mode before the message and back to default after its result" {
    try expectPlanModeAround(.{ .text = "explain", .read_only = true });
}

test "a plan turn starts exactly like a read-only one: plan mode first, the default back after its result" {
    try expectPlanModeAround(.{ .text = "make a red ball bounce", .plan = true });
}

/// Send `turn` to a CLI that echoes what it reads, and hold it to the three
/// lines a turn that must start unable to write sends, in their order.
fn expectPlanModeAround(turn: api.Turn) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try writeEchoCli(&tmp);
    defer testing.allocator.free(executable);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = executable, .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });
    var seen: Seen = .{};
    try pollUntil(agent, &seen, sawInit);

    try agent.send(turn);
    // What the CLI read, in order, as it echoed it back on stderr.
    var lines: [3][]u8 = undefined;
    var count: usize = 0;
    defer for (lines[0..count]) |line| testing.allocator.free(line);
    var exited = false;
    var patience: Patience = .start(testing.io, "the echoing stand-in to end");
    while (!exited) {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| if (count < lines.len and std.mem.indexOf(u8, line, "{") != null) {
                lines[count] = try testing.allocator.dupe(u8, line);
                count += 1;
            },
            .exited => exited = true,
            else => {},
        };
        if (patience.due()) std.debug.print("  lines read so far: {d}\n", .{count});
        try std.Io.sleep(testing.io, .fromMilliseconds(15), .awake);
    }
    try expectEqual(@as(usize, 3), count);
    try expect(std.mem.indexOf(u8, lines[0], "set_permission_mode") != null);
    try expect(std.mem.indexOf(u8, lines[0], "\"plan\"") != null);
    try expect(std.mem.indexOf(u8, lines[1], "\"type\":\"user\"") != null);
    try expect(std.mem.indexOf(u8, lines[2], "set_permission_mode") != null);
    try expect(std.mem.indexOf(u8, lines[2], "\"default\"") != null);
}

// ─── Plan first: the plan card's answers ────────────────────────────────────

test "approving a plan tells the CLI to leave plan mode, alone or with Always allow (which adds nothing)" {
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    const agent = host.host();

    // `ExitPlanMode` arrives with the plan the CLI read from its plan file
    // (its `normalizeToolInput` adds `plan` and `planFilePath`, 2.1.283).
    const plan_input = "{\"plan\":\"1. Spawn a red ball\",\"planFilePath\":\"C:/p.md\"}";
    const approve_id = try host.requestPermission(testing.allocator, api.plan_tool_name, plan_input, "[]");
    defer testing.allocator.free(approve_id);
    try agent.answerPermission(approve_id, .{ .allow = .{ .leave_plan_mode = true } });
    const approved = try host.takeAnswer(testing.allocator, approve_id, .none);
    defer testing.allocator.free(approved);
    try expectEqualStrings(
        "{\"behavior\":\"allow\",\"updatedInput\":" ++ plan_input ++ ",\"updatedPermissions\":[{\"type\":\"setMode\",\"mode\":\"default\",\"destination\":\"session\"}]}",
        approved,
    );
    // It is valid JSON the CLI can parse.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, approved, .{});
    parsed.deinit();

    // Always allow with it adds nothing: the mode change is the ONE update the
    // CLI is ever sent (the answer is the editor's to remember).
    const both_id = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"ls\"}", "[]");
    defer testing.allocator.free(both_id);
    try agent.answerPermission(both_id, .{ .allow = .{ .persist = true, .leave_plan_mode = true } });
    const both = try host.takeAnswer(testing.allocator, both_id, .none);
    defer testing.allocator.free(both);
    var both_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, both, .{});
    defer both_parsed.deinit();
    const updates = both_parsed.value.object.get("updatedPermissions").?.array.items;
    try expectEqual(@as(usize, 1), updates.len);
    try expectEqualStrings("setMode", updates[0].object.get("type").?.string);

    // A plain allow still carries no permission update at all.
    const plain_id = try host.requestPermission(testing.allocator, "Write", "{}", "[]");
    defer testing.allocator.free(plain_id);
    try agent.answerPermission(plain_id, .{ .allow = .{} });
    const plain = try host.takeAnswer(testing.allocator, plain_id, .none);
    defer testing.allocator.free(plain);
    try expect(std.mem.indexOf(u8, plain, "updatedPermissions") == null);
}

// ─── The auto-compact window ──────────────────────────────────────────

/// This process's environment without the window variable: a person who set
/// none, whatever the shell running the tests says.
fn personWithoutWindow() !std.process.Environ.Map {
    var environ = try launch.environ(testing.allocator, null, null);
    _ = environ.map.swapRemove(claude.auto_compact_variable);
    return environ.map;
}

/// Spawns a stand-in CLI that prints the window it was started with on
/// stderr, and returns what followed `WINDOW=` (empty when it had none).
fn windowTheCliSees(options: claude.Options) ![]u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = if (is_windows) "window-claude.cmd" else "window-claude";
    const script = if (is_windows)
        "@echo off\r\necho WINDOW=%" ++ claude.auto_compact_variable ++ "% 1>&2\r\necho " ++ fake_init ++ "\r\nset /p line=\r\n"
    else
        "#!/bin/sh\necho \"WINDOW=$" ++ claude.auto_compact_variable ++ "\" >&2\necho '" ++ fake_init ++ "'\nread line\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script });
    if (!is_windows) try tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(testing.io, name, &buffer);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, options);
    defer host.destroy();
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = buffer[0..length], .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });
    var patience: Patience = .start(testing.io, "the stand-in's WINDOW line");
    while (true) {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| {
                const trimmed = std.mem.trim(u8, line, " \r\n");
                if (std.mem.startsWith(u8, trimmed, "WINDOW=")) return testing.allocator.dupe(u8, trimmed["WINDOW=".len..]);
            },
            else => {},
        };
        _ = patience.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(15), .awake);
    }
}

test "the CLI is started with the editor's auto-compact window in its environment" {
    var person = try personWithoutWindow();
    defer person.deinit();
    const seen = try windowTheCliSees(.{ .auto_compact_tokens = 300_000, .environ = &person });
    defer testing.allocator.free(seen);
    try expectEqualStrings("300000", seen);
}

test "a window the person set in their own environment is the one the CLI sees" {
    var person = try personWithoutWindow();
    defer person.deinit();
    try person.put(claude.auto_compact_variable, "500000");
    const seen = try windowTheCliSees(.{ .auto_compact_tokens = 300_000, .environ = &person });
    defer testing.allocator.free(seen);
    try expectEqualStrings("500000", seen);
}

test "Auto starts the CLI with no window at all: the CLI's own default" {
    var person = try personWithoutWindow();
    defer person.deinit();
    const seen = try windowTheCliSees(.{ .auto_compact_tokens = null, .environ = &person });
    defer testing.allocator.free(seen);
    try expectEqualStrings("", seen);
}

test "a window in the person's own Claude Code settings (what /autocompact saves) is kept: the CLI gets none from the editor" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "settings.json", .data = "{\"modelSettings\":{\"opus\":{\"autoCompactWindow\":500000}}}" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(testing.io, "settings.json", &buffer);
    var person = try personWithoutWindow();
    defer person.deinit();
    const seen = try windowTheCliSees(.{ .auto_compact_tokens = 300_000, .environ = &person, .user_settings_path = buffer[0..length] });
    defer testing.allocator.free(seen);
    try expectEqualStrings("", seen);
}

test "compactWindowFor: the editor's window unless the person already chose one" {
    var person = try personWithoutWindow();
    defer person.deinit();
    try expectEqual(@as(?u32, 300_000), claude.compactWindowFor(300_000, &person, null));
    try expectEqual(@as(?u32, 300_000), claude.compactWindowFor(300_000, &person, "{\"model\":\"opus\",\"theme\":\"dark\"}"));
    // Their settings file names a window — any window, "auto" included.
    try expectEqual(@as(?u32, null), claude.compactWindowFor(300_000, &person, "{\"autoCompactWindow\": \"auto\"}"));
    // Auto asks for none.
    try expectEqual(@as(?u32, null), claude.compactWindowFor(null, &person, null));
    try person.put(claude.auto_compact_variable, "450000");
    try expectEqual(@as(?u32, null), claude.compactWindowFor(300_000, &person, null));
}

test "the child's environment keeps everything the person had and adds the window" {
    var person = try personWithoutWindow();
    defer person.deinit();
    try person.put("ZIGAME_TEST_KEPT", "yes");
    var child = try launch.environ(testing.allocator, &person, null);
    defer child.deinit();
    try expect(child.map.get(claude.auto_compact_variable) == null);
    try claude.putWindow(&child, 300_000);
    try expectEqualStrings("300000", child.map.get(claude.auto_compact_variable).?);
    try expectEqualStrings("yes", child.map.get("ZIGAME_TEST_KEPT").?);
    if (is_windows) try expectEqualStrings("1", child.map.get("NoDefaultCurrentDirectoryInExePath").?);
}

test "the person's Claude Code settings file: CLAUDE_CONFIG_DIR, else .claude in their home" {
    var environ = std.process.Environ.Map.init(testing.allocator);
    defer environ.deinit();
    try expect((try claude.userSettingsPath(testing.allocator, &environ)) == null);
    try environ.put(if (is_windows) "USERPROFILE" else "HOME", "/home/person");
    const in_home = (try claude.userSettingsPath(testing.allocator, &environ)).?;
    defer testing.allocator.free(in_home);
    const expected_home = try std.fs.path.join(testing.allocator, &.{ "/home/person", ".claude", "settings.json" });
    defer testing.allocator.free(expected_home);
    try expectEqualStrings(expected_home, in_home);
    try environ.put("CLAUDE_CONFIG_DIR", "/elsewhere/claude");
    const configured = (try claude.userSettingsPath(testing.allocator, &environ)).?;
    defer testing.allocator.free(configured);
    const expected_configured = try std.fs.path.join(testing.allocator, &.{ "/elsewhere/claude", "settings.json" });
    defer testing.allocator.free(expected_configured);
    try expectEqualStrings(expected_configured, configured);
}

// ─── Lanes ────────────────

const lanes_options: claude.Lanes = .{ .hooks_url = "http://127.0.0.1:51800/hooks/", .token = "0123456789abcdef" };

test "with lanes the CLI gets the lane subagent type, the editor's hooks and the subagents' text, and the token is not on its command line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try ClaudeHost.spawnArgv(arena, .{
        .provider = .claude,
        .executable = "claude",
        .cwd = "/p",
        .mcp_url = "http://127.0.0.1:51800/mcp",
    }, "id", .{ .lanes = lanes_options, .extra_args = &.{ "--max-turns", "2" } });
    var settings: ?[]const u8 = null;
    var agents: ?[]const u8 = null;
    var forwards_text = false;
    for (argv, 0..) |arg, index| {
        try expect(std.mem.indexOf(u8, arg, lanes_options.token) == null);
        if (std.mem.eql(u8, arg, "--settings")) settings = argv[index + 1];
        if (std.mem.eql(u8, arg, "--agents")) agents = argv[index + 1];
        if (std.mem.eql(u8, arg, "--forward-subagent-text")) forwards_text = true;
    }
    try expect(forwards_text);
    // The dev's own arguments still come last.
    try expectEqualStrings("2", argv[argv.len - 1]);

    // The lane type: its own copy, kept from starting agents or lanes of its own.
    const agent_root = try std.json.parseFromSliceLeaky(std.json.Value, arena, agents.?, .{});
    const lane = agent_root.object.get("lane").?.object;
    try expectEqualStrings("worktree", lane.get("isolation").?.string);
    try expect(std.mem.indexOf(u8, lane.get("prompt").?.string, "your own copy") != null);
    try expect(lane.get("description").?.string.len > 0);
    var refused_agent = false;
    var refused_lane_new = false;
    for (lane.get("disallowedTools").?.array.items) |tool| {
        if (std.mem.eql(u8, tool.string, "Agent")) refused_agent = true;
        if (std.mem.eql(u8, tool.string, "mcp__zigame__lane_new")) refused_lane_new = true;
    }
    try expect(refused_agent and refused_lane_new);

    // Four HTTP hooks to the editor, each with the token's header from the
    // child's environment only.
    const hooks = (try std.json.parseFromSliceLeaky(std.json.Value, arena, settings.?, .{})).object.get("hooks").?.object;
    try expectEqual(@as(usize, 4), hooks.count());
    for ([_][]const u8{ "WorktreeCreate", "PreToolUse", "SubagentStop", "PostToolUseFailure" }) |event| {
        const group = hooks.get(event).?.array.items[0].object;
        const hook = group.get("hooks").?.array.items[0].object;
        try expectEqualStrings("http", hook.get("type").?.string);
        try expectEqualStrings(try std.fmt.allocPrint(arena, "http://127.0.0.1:51800/hooks/{s}", .{event}), hook.get("url").?.string);
        try expectEqualStrings("$" ++ claude.hooks_token_variable, hook.get("headers").?.object.get(claude.hooks_token_header).?.string);
        try expectEqualStrings(claude.hooks_token_variable, hook.get("allowedEnvVars").?.array.items[0].string);
    }
    // zigame's tools are stamped, and the main agent's `Agent` call is seen
    // first, for its task (a lane's name) and a refusal; a failed `Agent`
    // call is seen after (the matchers the 2026-12-10 probe used). Claude
    // Code's own tools that ask are seen too: a lane subagent's inside its
    // copy is its lane's.
    try expectEqualStrings("mcp__zigame__.*|Agent|Edit|Write|MultiEdit|NotebookEdit|Bash|PowerShell|WebFetch|WebSearch", hooks.get("PreToolUse").?.array.items[0].object.get("matcher").?.string);
    try expectEqualStrings("Agent", hooks.get("PostToolUseFailure").?.array.items[0].object.get("matcher").?.string);

    // Without lanes, none of it.
    const plain = try ClaudeHost.spawnArgv(arena, .{ .provider = .claude, .executable = "claude", .cwd = "/p", .mcp_url = "u" }, "id", .{});
    for (plain) |arg| {
        try expect(!std.mem.eql(u8, arg, "--agents") and !std.mem.eql(u8, arg, "--settings") and !std.mem.eql(u8, arg, "--forward-subagent-text"));
    }
}

test "the settings file approves exactly the tools the command line named, and has the same hooks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config: api.SpawnConfig = .{
        .provider = .claude,
        .executable = "claude",
        .cwd = "/p",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .allowed_tools = &api.default_allowed_tools,
    };
    const named = try ClaudeHost.spawnArgv(arena, config, "id", .{ .lanes = lanes_options });
    config.settings_file = "/state/settings-1.json";
    const filed = try ClaudeHost.spawnArgv(arena, config, "id", .{ .lanes = lanes_options });

    // The line says where the file is, and nothing of what is in it.
    try expect(argAfter(filed, "--allowedTools") == null);
    try expectEqualStrings("/state/settings-1.json", argAfter(filed, "--settings").?);
    // All the rest of it is as it was.
    try expectEqual(named.len - 2, filed.len);
    try expectEqualStrings(argAfter(named, "--agents").?, argAfter(filed, "--agents").?);

    const text = try ClaudeHost.settingsJson(arena, &api.default_allowed_tools, lanes_options.hooks_url);
    try expect(std.mem.indexOf(u8, text, lanes_options.token) == null);
    const file = (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object;
    const permissions = file.get("permissions").?.object;
    try expectEqual(@as(usize, 2), file.count());
    try expectEqual(@as(usize, 1), permissions.count());

    // The same names in the same order, so nothing runs unasked that a person was asked
    // about before.
    const approved = permissions.get("allow").?.array.items;
    var before = std.mem.splitScalar(u8, argAfter(named, "--allowedTools").?, ',');
    for (approved) |tool| {
        try expectEqualStrings(before.next().?, tool.string);
        try expect(std.mem.indexOfAny(u8, tool.string, "*?(") == null);
        for (api.asking_engine_tool_names) |asks| try expect(!std.mem.eql(u8, tool.string, try std.fmt.allocPrint(arena, "mcp__zigame__{s}", .{asks})));
    }
    try expect(before.next() == null);

    const inline_hooks = (try std.json.parseFromSliceLeaky(std.json.Value, arena, argAfter(named, "--settings").?, .{})).object;
    try expectEqual(@as(usize, 1), inline_hooks.count());
    try expectEqualStrings(
        try std.json.Stringify.valueAlloc(arena, inline_hooks.get("hooks").?, .{}),
        try std.json.Stringify.valueAlloc(arena, file.get("hooks").?, .{}),
    );
}

/// What follows `flag` in `argv`; null without it.
fn argAfter(argv: []const []const u8, flag: []const u8) ?[]const u8 {
    for (argv, 0..) |arg, index| if (std.mem.eql(u8, arg, flag)) return argv[index + 1];
    return null;
}

test "with lanes the hooks' token is in the CLI's environment" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = if (is_windows) "token-claude.cmd" else "token-claude";
    const script = if (is_windows)
        "@echo off\r\necho TOKEN=%" ++ claude.hooks_token_variable ++ "% 1>&2\r\necho " ++ fake_init ++ "\r\nset /p line=\r\n"
    else
        "#!/bin/sh\necho \"TOKEN=$" ++ claude.hooks_token_variable ++ "\" >&2\necho '" ++ fake_init ++ "'\nread line\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script });
    if (!is_windows) try tmp.dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0o755)), .{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(testing.io, name, &buffer);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);

    const host = try ClaudeHost.create(testing.allocator, .{ .lanes = lanes_options });
    defer host.destroy();
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = buffer[0..length], .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });
    var patience: Patience = .start(testing.io, "the stand-in's TOKEN line");
    while (true) {
        const events = try agent.poll(testing.allocator);
        defer agent.freeEvents(testing.allocator, events);
        for (events) |event| switch (event) {
            .stderr_line => |line| {
                const trimmed = std.mem.trim(u8, line, " \r\n");
                if (std.mem.startsWith(u8, trimmed, "TOKEN=")) return expectEqualStrings(lanes_options.token, trimmed["TOKEN=".len..]);
            },
            else => {},
        };
        _ = patience.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(15), .awake);
    }
}

test "the lane guide tells the main agent when to start lanes, under its own type's name, and stays short" {
    try std.testing.expect(std.mem.indexOf(u8, claude.lane_guide, "subagent_type: \"" ++ claude.lane_agent_type ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude.lane_guide, "in the background") != null);
    // The person names a lane as the view's Ask about this copy does.
    try std.testing.expect(std.mem.indexOf(u8, claude.lane_guide, "`@<name>` in the person's message means that lane") != null);
    // The full pass goes to lanes part by part, once the look is approved, and each comes back.
    for ([_][]const u8{ "look approved", "layout, scenery and props, sound and music, menus and screens", "at once", "Say what runs where", "`merge_lane`" }) |needle| {
        if (std.mem.indexOf(u8, claude.lane_guide, needle) != null) continue;
        std.debug.print("the lane guide does not say \"{s}\":\n{s}\n", .{ needle, claude.lane_guide });
        return error.LanesNotTaught;
    }
    try std.testing.expect(claude.lane_guide.len <= claude.lane_guide_budget_bytes);
}

test "a chosen effort is passed as --effort, and none leaves the CLI's own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const config: api.SpawnConfig = .{
        .provider = .claude,
        .executable = "claude",
        .cwd = ".",
        .mcp_url = "http://127.0.0.1:1/mcp",
        .model = "opus",
        .effort = "xhigh",
    };
    const argv = try ClaudeHost.buildArgv(arena_state.allocator(), config, "unused", &.{});
    const at = for (argv, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--effort")) break index;
    } else return error.NoEffortFlag;
    try expectEqualStrings("xhigh", argv[at + 1]);

    var plain = config;
    plain.effort = null;
    const none = try ClaudeHost.buildArgv(arena_state.allocator(), plain, "unused", &.{});
    for (none) |arg| try testing.expect(!std.mem.eql(u8, arg, "--effort"));
}

test "Stop ends a Claude Code that keeps running with everything it started, and never waits for what held its pipes" {
    // Its stdin closed, the CLI stays, and a process it started holds its
    // output (npm's `claude.cmd` is cmd.exe running node). The kill ended
    // only the process the host started, and the frame then waited in
    // `joinReaders` until the rest ended by itself. What it starts says
    // `started`, then never ends by itself before the release: a stop that
    // waited for it would never return.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try writeStandIn(&tmp, "deaf-claude", if (is_windows)
        "[Console]::Error.WriteLine('started'); [Console]::Error.Flush()\r\n" ++ ps_gate ++ "Set-Content -Path survived -Value x\r\n"
    else
        "#!/bin/sh\n(echo started >&2; " ++ sh_gate ++ "echo > survived) &\nwait\n");
    defer testing.allocator.free(executable);
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);
    const host = try ClaudeHost.create(testing.allocator, .{});
    defer host.destroy();
    defer release(&tmp) catch {};
    const agent = host.host();
    try agent.spawn(.{ .provider = .claude, .executable = executable, .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });
    var seen: Seen = .{};
    try pollUntil(agent, &seen, sawStarted);

    agent.stop();
    // Nothing it started lives on: released, a survivor writes `survived`
    // before it ends and lets go of the pipes.
    try release(&tmp);
    var patience: Patience = .start(testing.io, "what the stand-in started to end");
    while (!host.awaitOrphans(1000)) _ = patience.due();
    try expect(blk: {
        tmp.dir.access(testing.io, "survived", .{}) catch break :blk true;
        break :blk false;
    });
}

/// A Claude Code whose body is `posix`, started in `tmp`, and what it said on
/// stderr waited for.
fn startClosing(tmp: *testing.TmpDir, comptime name: []const u8, posix: []const u8, cwd_buffer: []u8) !*ClaudeHost {
    const executable = try writeStandIn(tmp, name, posix);
    defer testing.allocator.free(executable);
    const cwd_len = try tmp.dir.realPath(testing.io, cwd_buffer);
    const host = try ClaudeHost.create(testing.allocator, .{});
    errdefer host.destroy();
    try host.host().spawn(.{ .provider = .claude, .executable = executable, .cwd = cwd_buffer[0..cwd_len], .mcp_url = "http://127.0.0.1:1/mcp" });
    var seen: Seen = .{};
    try pollUntil(host.host(), &seen, sawStarted);
    return host;
}

fn wrote(tmp: *testing.TmpDir, name: []const u8) bool {
    tmp.dir.access(testing.io, name, .{}) catch return false;
    return true;
}

test "an editor that closes takes what a Claude Code that ended by itself left running" {
    // A job object ends the same on Windows (`process_tree_tests.zig`).
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer release(&tmp) catch {};
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const host = try startClosing(&tmp, "leaving-claude", "#!/bin/sh\n(" ++ sh_gate ++ "echo > survived) >/dev/null 2>&1 &\necho started >&2\nwhile read -r line; do :; done\necho > ended\n", &cwd_buffer);
    defer host.destroy();
    // A grace that never passes: only its own end ends this.
    host.stopBy(.startWith(testing.io, never_ms, never_ms));
    try expect(wrote(&tmp, "ended"));
    try release(&tmp);
    try std.Io.sleep(testing.io, .fromMilliseconds(300), .awake);
    try expect(!wrote(&tmp, "survived"));
}

test "a Claude Code that stays after its stdin closed is asked by a signal, so it can end what it started" {
    // Windows has no such signal.
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer release(&tmp) catch {};
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const host = try startClosing(&tmp, "signalled-claude", "#!/bin/sh\ntrap 'echo > asked; exit 0' TERM\necho started >&2\n" ++ sh_gate, &cwd_buffer);
    defer host.destroy();
    host.stopBy(.startWith(testing.io, 50, never_ms));
    try expect(wrote(&tmp, "asked"));
}
