//! `codex.parseLine` and `codex.CodexHost.buildArgv` against the Codex CLI's
//! real output.
//!
//! `fixtures/codex_turn.jsonl` and `fixtures/codex_resume.jsonl` are **verbatim
//! captures** of `codex exec --json` / `codex exec resume … --json` from
//! `codex-cli 0.146.0-alpha.9.2` on 2026-09-03.
//!
//! `fixtures/codex_tool_turn.jsonl` is **assembled from the CLI's own serde
//! schema** — the event and field names were read out of the binary's string
//! table (see the protocol doc), the arrangement is ours. Its `mcp_tool_call`
//! lines are corroborated: `zig build agent-probe -- chat --provider codex`
//! drove the real CLI through the engine's MCP server and it emitted exactly
//! that shape (`item.started`/`item.completed` with `server`, `tool`,
//! `arguments`, `result`). The `command_execution`, `file_change` and
//! `web_search` lines are NOT corroborated: no probe run produced one, so what
//! they prove is a claim about this parser, not an observation of the CLI.
const std = @import("std");
const api = @import("api.zig");
const codex = @import("codex.zig");
const secret_words = @import("../util/secret_words.zig");
const codex_hook = @import("codex_hook.zig");
const ops_api = @import("../ops/api.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const real_turn = @embedFile("fixtures/codex_turn.jsonl");
const real_resume = @embedFile("fixtures/codex_resume.jsonl");
const tool_turn = @embedFile("fixtures/codex_tool_turn.jsonl");

// ─── codex-cli 0.155.0-alpha.9.2 (2026-09-26) ─────────────────────────────
//
// Verbatim `codex exec --json` stdout of the REAL CLI, driven through whole
// turns by a scripted stand-in for the model (an OpenAI Responses API server
// on 127.0.0.1, `tools/agent/codex_fake_model.mjs`) under a scratch
// CODEX_HOME: no login, no model call, nothing of the person's `~/.codex`
// touched. What the "model" says is ours; every line Codex printed is Codex's.
// Paths are shortened to D:\proj.
/// A reasoning summary and a plan updated once (`update_plan`), then a reply.
const plan_turn = @embedFile("fixtures/codex_plan_turn.jsonl");
/// A mutating MCP tool pre-approved per tool (`approval_mode = "approve"`).
const mcp_result_turn = @embedFile("fixtures/codex_mcp_result_turn.jsonl");
/// The same mutating tool under the adapter's old `approval_policy="never"`.
const never_policy_turn = @embedFile("fixtures/codex_never_policy_turn.jsonl");
/// A command the approval reviewer declined.
const declined_turn = @embedFile("fixtures/codex_declined_turn.jsonl");
/// A command the person approved through the PermissionRequest hook.
const approved_command_turn = @embedFile("fixtures/codex_approved_command_turn.jsonl");

/// Parses a whole fixture, keeping the text tracker across lines exactly as the
/// host does.
const Parsed = struct {
    list: std.ArrayList(api.Event) = .empty,
    progress: codex.TextProgress = .{},

    fn run(text: []const u8) !Parsed {
        var parsed: Parsed = .{};
        errdefer parsed.deinit();
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
            try codex.parseLine(testing.allocator, line, &parsed.progress, testing.allocator, 1234, "host-thread", &parsed.list);
        }
        return parsed;
    }

    fn deinit(self: *Parsed) void {
        for (self.list.items) |event| codex.freeEvent(testing.allocator, event);
        self.list.deinit(testing.allocator);
        self.progress.deinit(testing.allocator);
    }

    fn items(self: *const Parsed) []const api.Event {
        return self.list.items;
    }

    fn count(self: *const Parsed, comptime tag: std.meta.Tag(api.Event)) usize {
        var total: usize = 0;
        for (self.list.items) |event| {
            if (event == tag) total += 1;
        }
        return total;
    }

    fn first(self: *const Parsed, comptime tag: std.meta.Tag(api.Event)) ?api.Event {
        for (self.list.items) |event| {
            if (event == tag) return event;
        }
        return null;
    }
};

// ─── The captured turns ─────────────────────────────────────────────────────

test "a real captured turn yields init, the assistant message and a successful result" {
    var parsed = try Parsed.run(real_turn);
    defer parsed.deinit();

    try expectEqual(@as(usize, 3), parsed.items().len);

    const init = parsed.items()[0].init;
    try expectEqualStrings("01a0673e-8f54-7671-bd63-6632328bce4a", init.session_id);
    // `thread.started` carries no model; the adapter's fallback name is used.
    try expectEqualStrings("codex", init.model);

    try expectEqualStrings("ok", parsed.items()[1].assistant_text);

    const result = parsed.items()[2].result;
    try expect(result.ok);
    // Codex reports token counts, never money (Capabilities.reports_cost = false).
    try expectEqual(@as(f64, 0), result.cost_usd);
    // The host measures the duration; the CLI reports none.
    try expectEqual(@as(u64, 1234), result.duration_ms);
    // `turn.completed` carries no thread id, so the host's is used: without it
    // the closing result would have an empty session id.
    try expectEqualStrings("host-thread", result.session_id);
}

test "a resumed turn reports the same thread id, which is what makes resume work" {
    var first_turn = try Parsed.run(real_turn);
    defer first_turn.deinit();
    var second_turn = try Parsed.run(real_resume);
    defer second_turn.deinit();

    try expectEqualStrings(
        first_turn.items()[0].init.session_id,
        second_turn.items()[0].init.session_id,
    );
    try expectEqualStrings("two", second_turn.items()[1].assistant_text);
}

test "a non-JSON stdout line is reported as InvalidJson so the host can log it" {
    var list: std.ArrayList(api.Event) = .empty;
    defer list.deinit(testing.allocator);
    var progress: codex.TextProgress = .{};
    defer progress.deinit(testing.allocator);
    try testing.expectError(
        error.InvalidJson,
        codex.parseLine(testing.allocator, "warning: something", &progress, testing.allocator, 0, "", &list),
    );
}

// ─── Tool cards ─────────────────────────────────────────────────────────────

test "an mcp_tool_call becomes a tool_use on start and a tool_result on completion" {
    // The one item type confirmed end to end against the real CLI.
    var parsed = try Parsed.run(tool_turn);
    defer parsed.deinit();

    var saw_use = false;
    var saw_result = false;
    for (parsed.items()) |event| switch (event) {
        .tool_use => |use| if (std.mem.eql(u8, use.id, "item_1")) {
            // Codex splits server and tool; the adapter flattens them the way
            // `Capabilities.tool_name_prefix` promises.
            try expectEqualStrings("zigame__list_entities", use.name);
            try expectEqualStrings("{}", use.input_json);
            saw_use = true;
        },
        .tool_result => |result| if (std.mem.eql(u8, result.tool_use_id, "item_1")) {
            try expect(!result.is_error);
            try expect(std.mem.indexOf(u8, result.content, "Main Camera") != null);
            saw_result = true;
        },
        else => {},
    };
    try expect(saw_use);
    try expect(saw_result);
}

test "a shell command and a file change get tool cards too" {
    var parsed = try Parsed.run(tool_turn);
    defer parsed.deinit();

    var shell_input: ?[]const u8 = null;
    var shell_output: ?[]const u8 = null;
    var patch_summary: ?[]const u8 = null;
    for (parsed.items()) |event| switch (event) {
        .tool_use => |use| {
            if (std.mem.eql(u8, use.id, "item_2")) {
                try expectEqualStrings("shell", use.name);
                shell_input = use.input_json;
            }
            if (std.mem.eql(u8, use.id, "item_3")) try expectEqualStrings("apply_patch", use.name);
        },
        .tool_result => |result| {
            if (std.mem.eql(u8, result.tool_use_id, "item_2")) shell_output = result.content;
            if (std.mem.eql(u8, result.tool_use_id, "item_3")) patch_summary = result.content;
        },
        else => {},
    };
    try expect(std.mem.indexOf(u8, shell_input.?, "zig build test") != null);
    try expectEqualStrings("All 4 tests passed.", shell_output.?);
    try expectEqualStrings("update scenes/main.json, add scripts/spin.lua", patch_summary.?);
}

test "a failed command execution marks its tool result as an error" {
    var parsed = try Parsed.run(
        \\{"type":"item.completed","item":{"id":"c","type":"command_execution","command":"false","aggregated_output":"boom","exit_code":1,"status":"failed"}}
    );
    defer parsed.deinit();
    // A completion with no start still opens its card first.
    try expectEqual(@as(usize, 2), parsed.items().len);
    try expectEqualStrings("c", parsed.items()[0].tool_use.id);
    const result = parsed.items()[1].tool_result;
    try expect(result.is_error);
    try expectEqualStrings("boom", result.content);
}

test "the captured plan turn keeps its reasoning and its plan instead of dropping them" {
    // 0.155, real: init, a warning item, two reasoning items, a todo_list
    // started / updated / completed, the reply and the result. Reasoning and
    // plans used to be dropped (debug log only), so a person never saw what
    // Codex was about to do.
    var parsed = try Parsed.run(plan_turn);
    defer parsed.deinit();
    try expectEqual(@as(usize, 9), parsed.items().len);
    // Neither is the answer: the reply is still the one assistant_text.
    try expectEqual(@as(usize, 1), parsed.count(.assistant_text));
}

test "a reasoning item is a thinking event with its id and whole text" {
    var parsed = try Parsed.run(plan_turn);
    defer parsed.deinit();
    try expectEqual(@as(usize, 2), parsed.count(.thinking));
    const first = parsed.first(.thinking).?.thinking;
    try expectEqualStrings("item_1", first.id);
    try expectEqualStrings("**Planning the change**\n\nI will look at the scene first, then add the cube and its spinner.", first.text);
}

test "a todo_list is one todo event per line, each carrying the whole list" {
    var parsed = try Parsed.run(plan_turn);
    defer parsed.deinit();
    var lists: std.ArrayList([]const api.TodoItem) = .empty;
    defer lists.deinit(testing.allocator);
    for (parsed.items()) |event| {
        if (event != .todo) continue;
        // Started, updated and completed: the same item, so one card.
        try expectEqualStrings("item_2", event.todo.id);
        try lists.append(testing.allocator, event.todo.items);
    }
    try expectEqual(@as(usize, 3), lists.items.len);
    // The first plan: nothing done yet ("in_progress" arrives as not done).
    try expectEqual(@as(usize, 2), lists.items[0].len);
    try expectEqualStrings("Inspect the scene", lists.items[0][0].text);
    try expect(!lists.items[0][0].done and !lists.items[0][1].done);
    // The update: both steps done.
    try expect(lists.items[1][0].done and lists.items[1][1].done);
    try expectEqualStrings("Add a cube with a Spinner", lists.items[2][1].text);
}

test "a malformed todo list keeps the steps it can read" {
    var parsed = try Parsed.run(
        \\{"type":"item.started","item":{"id":"t","type":"todo_list","items":[{"text":"one","completed":true},7,{"completed":false},{"text":"two"}]}}
        \\{"type":"item.updated","item":{"id":"t","type":"todo_list"}}
    );
    defer parsed.deinit();
    const first = parsed.first(.todo).?.todo;
    try expectEqual(@as(usize, 2), first.items.len);
    try expect(first.items[0].done);
    try expect(!first.items[1].done);
    // A line with no list at all is an empty plan, not a failure.
    try expectEqual(@as(usize, 2), parsed.count(.todo));
}

// ─── What 0.155 changed ─────────────────────────────────────────────────────

test "0.155: an MCP tool's result is an object of content blocks, and the card gets its text" {
    // 0.146 printed `result` as a string; 0.155 prints the MCP result itself.
    // Re-serialising the wrapper put `{"content":[…]}` in the card and broke
    // the pane's screenshot-path and checkpoint bookkeeping, which parse the
    // tool's own JSON text.
    var parsed = try Parsed.run(mcp_result_turn);
    defer parsed.deinit();
    const use = parsed.first(.tool_use).?.tool_use;
    try expectEqualStrings("zigame__spawn", use.name);
    const result = parsed.first(.tool_result).?.tool_result;
    try expect(!result.is_error);
    try expectEqualStrings("[{\"id\":1,\"name\":\"Main Camera\",\"components\":[\"Transform\",\"Camera\"]}]", result.content);
}

test "0.155: a failed MCP tool call carries its error message" {
    // The very failure that made Codex unable to edit a scene: a mutating
    // engine tool under the old `approval_policy="never"`.
    var parsed = try Parsed.run(never_policy_turn);
    defer parsed.deinit();
    const result = parsed.first(.tool_result).?.tool_result;
    try expect(result.is_error);
    try expectEqualStrings("MCP tool call requires approval, but approval policy is never", result.content);
}

test "0.155: a declined command is a failed tool result that says it was declined" {
    // `status: "declined"` with `exit_code: null`: nothing ran. It used to
    // read as a success with no output.
    var parsed = try Parsed.run(declined_turn);
    defer parsed.deinit();
    const result = parsed.first(.tool_result).?.tool_result;
    try expect(result.is_error);
    try expect(std.mem.indexOf(u8, result.content, "declined") != null);
}

test "0.155: an approved command runs and its output reaches the card" {
    var parsed = try Parsed.run(approved_command_turn);
    defer parsed.deinit();
    const use = parsed.first(.tool_use).?.tool_use;
    try expectEqualStrings("shell", use.name);
    try expect(std.mem.indexOf(u8, use.input_json, "mkdir made-by-codex") != null);
    const result = parsed.first(.tool_result).?.tool_result;
    try expect(!result.is_error);
    try expect(std.mem.indexOf(u8, result.content, "made-by-codex") != null);
}

test "0.155: an error item is a warning for the log drawer, not a failed turn" {
    // `{"type":"error","message":…}` items are the CLI's own warnings (an
    // unknown model's metadata, a dangerous flag); the turn goes on.
    var parsed = try Parsed.run(plan_turn);
    defer parsed.deinit();
    const warning = parsed.first(.stderr_line) orelse return error.TestExpectedWarningLine;
    try expect(std.mem.indexOf(u8, warning.stderr_line, "Model metadata for `fake-model` not found") != null);
    try expect(parsed.first(.result).?.result.ok);
}

// ─── Streaming text ─────────────────────────────────────────────────────────

test "a growing agent_message streams only the new suffix, then the whole message" {
    var parsed = try Parsed.run(tool_turn);
    defer parsed.deinit();

    var deltas: std.ArrayList([]const u8) = .empty;
    defer deltas.deinit(testing.allocator);
    for (parsed.items()) |event| {
        if (event == .text_delta) try deltas.append(testing.allocator, event.text_delta);
    }
    try expectEqual(@as(usize, 2), deltas.items.len);
    try expectEqualStrings("There is ", deltas.items[0]);
    try expectEqualStrings("1 entity", deltas.items[1]);

    // The completed message arrives whole, so the pane can replace the stream.
    const text = parsed.first(.assistant_text).?.assistant_text;
    try expectEqualStrings("There is 1 entity.", text);
}

test "TextProgress never re-emits text and tolerates a shrinking rewrite" {
    var progress: codex.TextProgress = .{};
    defer progress.deinit(testing.allocator);
    try expectEqualStrings("abc", try progress.delta(testing.allocator, "x", "abc"));
    try expectEqualStrings("de", try progress.delta(testing.allocator, "x", "abcde"));
    try expectEqualStrings("", try progress.delta(testing.allocator, "x", "abcde"));
    try expectEqualStrings("", try progress.delta(testing.allocator, "x", "ab"));
    // A different item tracks independently.
    try expectEqualStrings("zz", try progress.delta(testing.allocator, "y", "zz"));
    try expectEqual(@as(usize, 5), progress.emitted("x"));
}

// ─── turn.failed ────────────────────────────────────────────────────────────

test "turn.failed becomes a failed result carrying the error message" {
    var parsed = try Parsed.run(
        \\{"type":"turn.failed","error":{"message":"model request failed: 429"}}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].result;
    try expect(!result.ok);
    try expectEqualStrings("model request failed: 429", result.text);
}

// ─── codex-cli 0.178.0: streaming, steps and sub-agents (2026-12-16) ──────
//
// Captured as the 0.155 ones were (`tools/agent/codex_fake_model.mjs`, a
// scratch CODEX_HOME, no model call), through `codex exec --json` and through
// `codex app-server` (JSON-RPC on stdio, which the host runs by default).
// Paths are shortened to D:\proj; the app-server's `remoteControl` and
// `account/rateLimits` notifications (a machine name, an install id) are left
// out. 0.166.0 printed the same shapes.

/// app-server: a reasoning summary in three pieces, then a reply in five.
const app_stream = @embedFile("fixtures/codex_app_stream.jsonl");
/// app-server: two sub-agents at once; the first lists the entities; the
/// main agent waits for both, sends the first a follow-up and waits again.
const app_collab = @embedFile("fixtures/codex_app_collab.jsonl");
/// The same turn through `codex exec --json`, which says less.
const exec_collab = @embedFile("fixtures/codex_exec_collab.jsonl");
/// exec with code mode: the model's script (`exec`) calls `list_entities`.
const exec_codemode = @embedFile("fixtures/codex_exec_codemode.jsonl");
/// The same code-mode turn through the app-server.
const app_codemode = @embedFile("fixtures/codex_app_codemode.jsonl");

/// The thread ids in the 0.178 sub-agent captures.
const exec_first_agent = "01a280c3-2907-71e1-9983-71a1fa61c2f1";
const exec_second_agent = "01a280c3-2918-7193-ab29-446ec43587c1";
const app_main_thread = "01a280c3-3166-7193-ad93-5fbc6b1f1f37";
const app_first_agent = "01a280c3-31ae-7320-89b8-0656bae7aa6f";
const app_second_agent = "01a280c3-31c1-7fb1-ba29-9f5c3425a593";

const ToolUse = @FieldType(api.Event, "tool_use");
const ToolResult = @FieldType(api.Event, "tool_result");

/// Every `tool_use` of `parsed` named `name`, in order.
fn toolUses(parsed: *const Parsed, name: []const u8, out: *[16]ToolUse) []ToolUse {
    var count: usize = 0;
    for (parsed.items()) |event| {
        if (event != .tool_use or !std.mem.eql(u8, event.tool_use.name, name) or count == out.len) continue;
        out[count] = event.tool_use;
        count += 1;
    }
    return out[0..count];
}

/// The `subagent` news of `parsed` about the card `parent`, in order.
fn newsOf(parsed: *const Parsed, parent: []const u8, out: *[16]api.Subagent) []api.Subagent {
    var count: usize = 0;
    for (parsed.items()) |event| {
        if (event != .subagent or !std.mem.eql(u8, event.subagent.parent_id, parent) or count == out.len) continue;
        out[count] = event.subagent;
        count += 1;
    }
    return out[0..count];
}

/// The `tool_result` of the call `id`.
fn resultOf(parsed: *const Parsed, id: []const u8) ?ToolResult {
    for (parsed.items()) |event| {
        if (event == .tool_result and std.mem.eql(u8, event.tool_result.tool_use_id, id)) return event.tool_result;
    }
    return null;
}

test "0.178 exec: a code-mode script is a step, and each tool it calls is a step of its own" {
    // A real run made 57 of these and the chat showed none of them.
    var parsed = try Parsed.run(exec_codemode);
    defer parsed.deinit();
    var found: [16]ToolUse = undefined;
    const scripts = toolUses(&parsed, "exec", &found);
    try expectEqual(@as(usize, 1), scripts.len);
    try expectEqualStrings("item_2", scripts[0].id);
    const script_end = resultOf(&parsed, "item_2").?;
    try expect(!script_end.is_error);
    var calls: [16]ToolUse = undefined;
    try expectEqual(@as(usize, 1), toolUses(&parsed, "zigame__list_entities", &calls).len);
    try expect(std.mem.indexOf(u8, resultOf(&parsed, "item_3").?.content, "Main Camera") != null);
    try expectEqualStrings("done", parsed.first(.assistant_text).?.assistant_text);
}

test "0.178 app-server: a code-mode script's tool calls are steps" {
    var parsed = try Parsed.run(app_codemode);
    defer parsed.deinit();
    var calls: [16]ToolUse = undefined;
    const listed = toolUses(&parsed, "zigame__list_entities", &calls);
    try expectEqual(@as(usize, 1), listed.len);
    try expect(std.mem.startsWith(u8, listed[0].id, "exec-"));
    try expect(std.mem.indexOf(u8, resultOf(&parsed, listed[0].id).?.content, "Main Camera") != null);
    try expect(parsed.first(.result).?.result.ok);
}

test "0.178 app-server: the reply streams in pieces as the model writes it, then arrives whole" {
    // `codex exec --json` printed the same reply once, whole, after the
    // model had streamed it for a second and a half: the chat looked hung.
    var parsed = try Parsed.run(app_stream);
    defer parsed.deinit();

    const init = parsed.first(.init).?.init;
    try expectEqualStrings("01a280b8-311e-7c63-accf-a68f43f0abaa", init.session_id);
    try expectEqualStrings("fake-model", init.model);

    var streamed: std.ArrayList(u8) = .empty;
    defer streamed.deinit(testing.allocator);
    var pieces: usize = 0;
    var whole_at: ?usize = null;
    var first_piece_at: ?usize = null;
    for (parsed.items(), 0..) |event, index| switch (event) {
        .text_delta => |piece| {
            pieces += 1;
            if (first_piece_at == null) first_piece_at = index;
            try streamed.appendSlice(testing.allocator, piece);
        },
        .assistant_text => whole_at = index,
        else => {},
    };
    try expectEqual(@as(usize, 5), pieces);
    try expectEqualStrings("The scene has one camera and no cubes yet.", streamed.items);
    try expect(first_piece_at.? < whole_at.?);
    try expectEqualStrings("The scene has one camera and no cubes yet.", parsed.items()[whole_at.?].assistant_text);

    // The reasoning summary grows on one card (the same id replaces it).
    var thoughts: usize = 0;
    var last_thought: []const u8 = "";
    for (parsed.items()) |event| if (event == .thinking) {
        thoughts += 1;
        try expectEqualStrings("reasoning_0_0", event.thinking.id);
        last_thought = event.thinking.text;
    };
    try expect(thoughts >= 3);
    try expectEqualStrings("**Looking at the scene**\n\nOne camera, no cubes.", last_thought);

    const result = parsed.first(.result).?.result;
    try expect(result.ok);
    try expectEqual(@as(u64, 2083), result.duration_ms);
    try expectEqualStrings("01a280b8-311e-7c63-accf-a68f43f0abaa", result.session_id);
    try expectEqual(@as(u64, 100), result.usage.?.input_tokens);
    try expectEqual(@as(u64, 10), result.usage.?.output_tokens);
    try expectEqual(@as(usize, 1), parsed.count(.result));
    // The model's metadata warning goes to the log, once.
    try expectEqual(@as(usize, 1), parsed.count(.stderr_line));
}

test "0.178 app-server: two sub-agents at once are two cards, each with its task, its own steps, its words and its end" {
    var parsed = try Parsed.run(app_collab);
    defer parsed.deinit();

    // The two `spawn_agent` calls are the two cards, in the main chat.
    var spawns: [16]ToolUse = undefined;
    const cards = toolUses(&parsed, "spawn_agent", &spawns);
    try expectEqual(@as(usize, 2), cards.len);
    try expectEqualStrings("call_spawn_a", cards[0].id);
    try expectEqualStrings("call_spawn_b", cards[1].id);
    for (cards) |card| try expectEqualStrings("", card.parent_id);
    // Each card's answer leaves it working: the agent goes on.
    try expect(resultOf(&parsed, "call_spawn_a").?.async_launched);
    try expect(resultOf(&parsed, "call_spawn_b").?.async_launched);

    var first: [16]api.Subagent = undefined;
    const first_news = newsOf(&parsed, "call_spawn_a", &first);
    try expectEqual(api.SubagentWhat.started, first_news[0].what);
    try expectEqualStrings(app_first_agent, first_news[0].agent_id);
    try expectEqualStrings("SUBAGENT-A: count the cubes in the scene.", first_news[0].text);
    try expectEqualStrings(codex.subagent_kind, first_news[0].kind);
    // Its words, its end; the follow-up wakes it; its new words, its end again.
    const expected = [_]struct { api.SubagentWhat, []const u8 }{
        .{ .started, "SUBAGENT-A: count the cubes in the scene." },
        .{ .said, "Two cubes." },
        .{ .done, "" },
        .{ .resumed, "follow-up" },
        .{ .said, "And one light." },
        .{ .done, "" },
    };
    try expectEqual(expected.len, first_news.len);
    for (expected, first_news) |want, got| {
        try expectEqual(want[0], got.what);
        try expectEqualStrings(want[1], got.text);
    }

    var second: [16]api.Subagent = undefined;
    const second_news = newsOf(&parsed, "call_spawn_b", &second);
    try expectEqual(@as(usize, 3), second_news.len);
    try expectEqualStrings(app_second_agent, second_news[0].agent_id);
    try expectEqual(api.SubagentWhat.said, second_news[1].what);
    try expectEqualStrings("One light.", second_news[1].text);
    try expectEqual(api.SubagentWhat.done, second_news[2].what);

    // The first agent's own call folds under its card, never the main chat.
    var own: [16]ToolUse = undefined;
    const listed = toolUses(&parsed, "zigame__list_entities", &own);
    try expectEqual(@as(usize, 1), listed.len);
    try expectEqualStrings("call_spawn_a", listed[0].parent_id);
    try expectEqualStrings("call_spawn_a", resultOf(&parsed, listed[0].id).?.parent_id);

    // The main agent's waits and its follow-up are steps of the agent they name.
    var waits: [16]ToolUse = undefined;
    const waited = toolUses(&parsed, "wait_agent", &waits);
    try expectEqual(@as(usize, 3), waited.len);
    try expectEqualStrings("call_spawn_a", waited[0].parent_id);
    try expectEqualStrings("call_spawn_b", waited[1].parent_id);
    try expectEqualStrings("call_spawn_a", waited[2].parent_id);
    try expectEqualStrings("call_wait_first_0/" ++ app_first_agent, waited[0].id);
    try expectEqualStrings("completed: Two cubes.", resultOf(&parsed, waited[0].id).?.content);
    var sends: [16]ToolUse = undefined;
    const sent = toolUses(&parsed, "send_input", &sends);
    try expectEqual(@as(usize, 1), sent.len);
    try expectEqualStrings("call_spawn_a", sent[0].parent_id);
    try expect(std.mem.indexOf(u8, sent[0].input_json, "SUBAGENT-FOLLOWUP") != null);

    // Only the main agent's reply streams into the chat.
    var streamed: std.ArrayList(u8) = .empty;
    defer streamed.deinit(testing.allocator);
    for (parsed.items()) |event| if (event == .text_delta) try streamed.appendSlice(testing.allocator, event.text_delta);
    try expectEqualStrings("The sub-agents counted two cubes and one light.", streamed.items);
    try expectEqual(@as(usize, 1), parsed.count(.assistant_text));
    // One end for the turn, the main thread's; each thread repeats the
    // model's warning, the log shows it once.
    try expectEqual(@as(usize, 1), parsed.count(.result));
    try expectEqualStrings(app_main_thread, parsed.first(.result).?.result.session_id);
    try expectEqual(@as(usize, 1), parsed.count(.stderr_line));
    for (parsed.items()) |event| if (event == .subagent) try expect(event.subagent.what != .failed);
}

test "0.178 app-server: a wait that answers before a follow-up began does not end the card (as 0.166 can)" {
    // Codex 0.166 answered the main agent's second wait with the state from
    // before the follow-up ("completed: Two cubes."), then the sub-agent's
    // follow-up turn began, and the main turn ended before it finished. The
    // card works from the follow-up until the turn stops it: never "done"
    // in between.
    var parsed: Parsed = .{};
    defer parsed.deinit();
    var lines: [80][]const u8 = undefined;
    var count: usize = 0;
    var split = std.mem.splitScalar(u8, app_collab, '\n');
    while (split.next()) |line| : (count += 1) lines[count] = line;
    const stale = try std.mem.replaceOwned(u8, testing.allocator, lines[69], "And one light.", "Two cubes.");
    defer testing.allocator.free(stale);
    var order: [60][]const u8 = undefined;
    @memcpy(order[0..56], lines[0..56]);
    order[56] = stale; // the second wait, answered at once
    order[57] = lines[57]; // the sub-agent's follow-up turn begins
    order[58] = lines[76]; // the main turn ends
    for (order[0..59]) |line| {
        try codex.parseLine(testing.allocator, line, &parsed.progress, testing.allocator, 0, "", &parsed.list);
    }

    var news_buffer: [16]api.Subagent = undefined;
    const news = newsOf(&parsed, "call_spawn_a", &news_buffer);
    var woken: usize = 0;
    while (woken < news.len and news[woken].what != .resumed) woken += 1;
    const after = news[woken..];
    try expectEqual(@as(usize, 2), after.len);
    try expectEqual(api.SubagentWhat.resumed, after[0].what);
    try expectEqual(api.SubagentWhat.failed, after[1].what);
    try expectEqualStrings(codex.stopped_with_turn, after[1].text);
    // What Codex answered the wait is still its step's result.
    try expectEqualStrings("completed: Two cubes.", resultOf(&parsed, "call_wait_again/" ++ app_first_agent).?.content);
}

/// app-server lines, made up in the shapes of the 0.178 capture: a main
/// thread `main-1` spawns `agent-a` and `agent-b`, and each does its task.
const two_agents_done =
    \\{"id":2,"result":{"thread":{"id":"main-1"},"model":"m"}}
    \\{"id":3,"result":{"turn":{"id":"m1","status":"inProgress"}}}
    \\{"method":"item/completed","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_spawn_a","tool":"spawnAgent","status":"completed","receiverThreadIds":["agent-a"],"prompt":"count the cubes","agentsStates":{}}}}
    \\{"method":"item/completed","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_spawn_b","tool":"spawnAgent","status":"completed","receiverThreadIds":["agent-b"],"prompt":"count the lights","agentsStates":{}}}}
    \\{"method":"turn/started","params":{"threadId":"agent-a","turn":{"id":"a1"}}}
    \\{"method":"turn/completed","params":{"threadId":"agent-a","turn":{"id":"a1","status":"completed"}}}
    \\{"method":"turn/started","params":{"threadId":"agent-b","turn":{"id":"b1"}}}
    \\{"method":"turn/completed","params":{"threadId":"agent-b","turn":{"id":"b1","status":"completed"}}}
    \\
;

test "0.178 app-server: a follow-up Codex refuses, or a resume no turn follows, leaves the card done" {
    // A follow-up woke the card when the call began and kept it waiting for
    // a turn of its own: refused, no turn came, the wait's "completed" was
    // taken for old news, and the turn's end told an agent that had finished
    // "stopped: the turn ended before it finished".
    var parsed = try Parsed.run(two_agents_done ++
        \\{"method":"item/started","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_send","tool":"sendInput","status":"inProgress","receiverThreadIds":["agent-a"],"prompt":"and the lights?","agentsStates":{}}}}
        \\{"method":"item/completed","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_send","tool":"sendInput","status":"failed","receiverThreadIds":["agent-a"],"prompt":"and the lights?","agentsStates":{}}}}
        \\{"method":"item/started","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_resume","tool":"resumeAgent","status":"inProgress","receiverThreadIds":["agent-b"],"prompt":null,"agentsStates":{}}}}
        \\{"method":"item/completed","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_resume","tool":"resumeAgent","status":"completed","receiverThreadIds":["agent-b"],"prompt":null,"agentsStates":{"agent-b":{"status":"completed","message":null}}}}}
        \\{"method":"item/completed","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_wait","tool":"wait","status":"completed","receiverThreadIds":["agent-a","agent-b"],"prompt":null,"agentsStates":{"agent-a":{"status":"completed","message":"Two cubes."},"agent-b":{"status":"completed","message":"One light."}}}}}
        \\{"method":"turn/completed","params":{"threadId":"main-1","turn":{"id":"m1","status":"completed"}}}
    );
    defer parsed.deinit();
    for ([_][]const u8{ "call_spawn_a", "call_spawn_b" }) |card| {
        var buffer: [16]api.Subagent = undefined;
        const news = newsOf(&parsed, card, &buffer);
        try expectEqual(@as(usize, 2), news.len);
        try expectEqual(api.SubagentWhat.started, news[0].what);
        try expectEqual(api.SubagentWhat.done, news[1].what);
    }
    // The refused follow-up is a failed step of the card it named.
    try expect(resultOf(&parsed, "call_send/agent-a").?.is_error);
    try expect(!resultOf(&parsed, "call_resume/agent-b").?.is_error);

    // A follow-up that Codex takes works the card again when its turn
    // begins, and its turn's end ends the card again.
    var taken = try Parsed.run(two_agents_done ++
        \\{"method":"item/started","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_send","tool":"sendInput","status":"inProgress","receiverThreadIds":["agent-a"],"prompt":"and the lights?","agentsStates":{}}}}
        \\{"method":"item/completed","params":{"threadId":"main-1","item":{"type":"collabAgentToolCall","id":"call_send","tool":"sendInput","status":"completed","receiverThreadIds":["agent-a"],"prompt":"and the lights?","agentsStates":{"agent-a":{"status":"completed","message":"Two cubes."}}}}}
        \\{"method":"turn/started","params":{"threadId":"agent-a","turn":{"id":"a2"}}}
        \\{"method":"turn/completed","params":{"threadId":"agent-a","turn":{"id":"a2","status":"completed"}}}
        \\{"method":"turn/completed","params":{"threadId":"main-1","turn":{"id":"m1","status":"completed"}}}
    );
    defer taken.deinit();
    var buffer: [16]api.Subagent = undefined;
    const news = newsOf(&taken, "call_spawn_a", &buffer);
    const expected = [_]api.SubagentWhat{ .started, .done, .resumed, .done };
    try expectEqual(expected.len, news.len);
    for (expected, news) |want, got| try expectEqual(want, got.what);
}

test "0.178 app-server: tokens Codex counts again unchanged are counted once" {
    // Codex sends the thread's count again when only its rate limits
    // changed, `last` the same: added every time, the turn's usage doubled.
    const first_call =
        \\{"method":"thread/tokenUsage/updated","params":{"threadId":"main-1","turnId":"m1","tokenUsage":{"total":{"totalTokens":110,"inputTokens":100,"cachedInputTokens":40,"outputTokens":10,"reasoningOutputTokens":3},"last":{"totalTokens":110,"inputTokens":100,"cachedInputTokens":40,"outputTokens":10,"reasoningOutputTokens":3},"modelContextWindow":258400}}}
        \\
    ;
    const second_call =
        \\{"method":"thread/tokenUsage/updated","params":{"threadId":"main-1","turnId":"m1","tokenUsage":{"total":{"totalTokens":330,"inputTokens":300,"cachedInputTokens":120,"outputTokens":30,"reasoningOutputTokens":9},"last":{"totalTokens":220,"inputTokens":200,"cachedInputTokens":80,"outputTokens":20,"reasoningOutputTokens":6},"modelContextWindow":258400}}}
        \\
    ;
    var parsed = try Parsed.run(
        \\{"id":2,"result":{"thread":{"id":"main-1"},"model":"m"}}
        \\
    ++ first_call ++ first_call ++ second_call ++ second_call ++ second_call ++
        \\{"method":"turn/completed","params":{"threadId":"main-1","turn":{"id":"m1","status":"completed"}}}
    );
    defer parsed.deinit();
    const usage = parsed.first(.result).?.result.usage.?;
    try expectEqual(@as(u64, 300), usage.input_tokens);
    try expectEqual(@as(u64, 120), usage.cached_input_tokens);
    try expectEqual(@as(u64, 30), usage.output_tokens);
}

test "0.178 app-server: the thread becomes the session's only once Codex takes the turn" {
    // The thread's id was the session's as soon as it opened: a Stop or a
    // refused `turn/start` before the turn began left a thread without the
    // editor's instructions, which the next turn resumed without them.
    const opened =
        \\{"id":1,"result":{"userAgent":"zigame/0.178.0"}}
        \\{"id":2,"result":{"thread":{"id":"thread-new"},"model":"gpt-6.3-astra"}}
        \\
    ;
    var parsed = try Parsed.run(opened);
    defer parsed.deinit();
    try expect(parsed.progress.thread_ready);
    try expectEqualStrings("thread-new", parsed.progress.main_thread.?);
    try expectEqual(@as(usize, 0), parsed.count(.init));
    try codex.parseLine(testing.allocator, "{\"id\":3,\"result\":{\"turn\":{\"id\":\"u1\",\"status\":\"inProgress\"}}}", &parsed.progress, testing.allocator, 0, "", &parsed.list);
    const init = parsed.first(.init).?.init;
    try expectEqualStrings("thread-new", init.session_id);
    try expectEqualStrings("gpt-6.3-astra", init.model);

    var refused = try Parsed.run(opened ++
        \\{"id":3,"error":{"code":-32600,"message":"the turn could not start"}}
    );
    defer refused.deinit();
    try expectEqual(@as(usize, 0), refused.count(.init));
    try expect(!refused.first(.result).?.result.ok);

    // Through the host: Stop before Codex answered `turn/start` leaves no
    // thread to resume, so the next turn opens one with the instructions.
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    var line_iterator = std.mem.splitScalar(u8, opened, '\n');
    while (line_iterator.next()) |line| if (line.len > 0) try host.injectStdoutLine(line);
    const events = try host.host().poll(testing.allocator);
    codex.freeEvents(testing.allocator, events);
    try expect(host.sessionId() == null);
}

test "0.178 app-server: the thread's answer reaches the frame without the thread's history" {
    // Codex answers `thread/resume` with every turn of the thread and its
    // items; the frame's thread parsed it whole, and it grows with the thread.
    const filler: [2048]u8 = @splat('x');
    var line: std.Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    try line.writer.writeAll("{\"id\":2,\"result\":{\"thread\":{\"id\":\"thread-old\",\"preview\":\"count the cubes\",\"turns\":[");
    for (0..200) |index| {
        if (index > 0) try line.writer.writeByte(',');
        try line.writer.print("{{\"id\":\"turn-{d}\",\"items\":[{{\"type\":\"userMessage\",\"text\":\"{s}\"}},{{\"type\":\"agentMessage\",\"text\":\"Two cubes.\"}}]}}", .{ index, &filler });
    }
    try line.writer.writeAll("]},\"model\":\"gpt-6.3-astra\",\"cwd\":\"/projects/cubes\",\"approvalPolicy\":\"on-request\"}}");
    const small = try codex.compactThreadAnswer(testing.allocator, line.written()) orelse {
        std.debug.print("the thread's answer went to the frame whole: {d} bytes\n", .{line.written().len});
        return error.TestExpectedSmallAnswer;
    };
    defer testing.allocator.free(small);
    try expect(small.len < 128);
    var parsed = try Parsed.run(small);
    defer parsed.deinit();
    try expectEqualStrings("thread-old", parsed.progress.main_thread.?);
    try expectEqualStrings("gpt-6.3-astra", parsed.progress.thread_model.?);

    // Every other line goes on as it is.
    for ([_][]const u8{
        "{\"id\":1,\"result\":{\"userAgent\":\"zigame/0.178.0\"}}",
        "{\"id\":3,\"result\":{\"turn\":{\"id\":\"u1\",\"status\":\"inProgress\"}}}",
        "{\"id\":2,\"error\":{\"code\":-32600,\"message\":\"no such thread\"}}",
        "{\"id\":2,\"result\":{\"thread\":\"not an object\"}}",
        "{\"method\":\"turn/started\",\"params\":{\"threadId\":\"thread-old\",\"turn\":{\"id\":\"u1\"}}}",
    }) |other| try expect(try codex.compactThreadAnswer(testing.allocator, other) == null);
}

test "0.178 app-server: a turn Codex refuses at every request still ends once" {
    var parsed = try Parsed.run(
        \\{"id":1,"error":{"code":-32603,"message":"not initialized"}}
        \\{"id":2,"error":{"code":-32603,"message":"not initialized"}}
        \\{"id":3,"error":{"code":-32603,"message":"not initialized"}}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 1), parsed.count(.result));
    try expect(std.mem.indexOf(u8, parsed.first(.result).?.result.text, "not initialized") != null);
}

test "0.178 exec: sub-agents are the same cards, with what exec says of them" {
    // exec prints no sub-agent's own steps or words: its card has the
    // main agent's calls and each agent's last message.
    var parsed = try Parsed.run(exec_collab);
    defer parsed.deinit();
    var spawns: [16]ToolUse = undefined;
    const cards = toolUses(&parsed, "spawn_agent", &spawns);
    try expectEqual(@as(usize, 2), cards.len);

    var first: [16]api.Subagent = undefined;
    const first_news = newsOf(&parsed, cards[0].id, &first);
    const expected = [_]struct { api.SubagentWhat, []const u8 }{
        .{ .started, "SUBAGENT-A: count the cubes in the scene." },
        .{ .done, "Two cubes." },
        .{ .resumed, "follow-up" },
        .{ .done, "And one light." },
    };
    try expectEqual(expected.len, first_news.len);
    for (expected, first_news) |want, got| {
        try expectEqual(want[0], got.what);
        try expectEqualStrings(want[1], got.text);
        try expectEqualStrings(exec_first_agent, got.agent_id);
    }
    var second: [16]api.Subagent = undefined;
    const second_news = newsOf(&parsed, cards[1].id, &second);
    try expectEqual(@as(usize, 2), second_news.len);
    try expectEqualStrings(exec_second_agent, second_news[1].agent_id);
    try expectEqualStrings("One light.", second_news[1].text);

    // A wait that named both and came back for one is a step of that one only.
    var waits: [16]ToolUse = undefined;
    const waited = toolUses(&parsed, "wait_agent", &waits);
    try expectEqual(@as(usize, 3), waited.len);
    try expectEqualStrings(cards[0].id, waited[0].parent_id);
    try expectEqualStrings(cards[1].id, waited[1].parent_id);
    try expectEqual(@as(usize, 1), parsed.count(.result));
}

test "0.178: a sub-agent still working when the turn ends is stopped with it" {
    var parsed = try Parsed.run(
        \\{"type":"item.completed","item":{"id":"item_1","type":"collab_tool_call","tool":"spawn_agent","sender_thread_id":"main","receiver_thread_ids":["kid"],"prompt":"Count.","agents_states":{"kid":{"status":"pending_init","message":null}},"status":"completed"}}
        \\{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1}}
    );
    defer parsed.deinit();
    var found: [16]api.Subagent = undefined;
    const news = newsOf(&parsed, "item_1", &found);
    try expectEqual(@as(usize, 2), news.len);
    try expectEqual(api.SubagentWhat.started, news[0].what);
    try expectEqual(api.SubagentWhat.failed, news[1].what);
    try expectEqualStrings(codex.stopped_with_turn, news[1].text);
}

test "0.178: an item kind the parser does not know is a step, never nothing" {
    var parsed = try Parsed.run(
        \\{"type":"turn.started"}
        \\{"type":"item.started","item":{"id":"i","type":"some_future_item","what":"thing"}}
        \\{"type":"item.completed","item":{"id":"i","type":"some_future_item","what":"thing","status":"completed"}}
        \\{"type":"some.future.event","payload":1}
        \\{"type":"item.completed","item":{"id":"j","type":"agent_message","text":"done"}}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 3), parsed.items().len);
    const step = parsed.items()[0].tool_use;
    try expectEqualStrings("some_future_item", step.name);
    try expectEqualStrings("{\"what\":\"thing\"}", step.input_json);
    try expectEqualStrings("i", parsed.items()[1].tool_result.tool_use_id);
    try expectEqualStrings("done", parsed.items()[2].assistant_text);
}

test "0.178 app-server: an interrupted turn says so, and a refused thread ends the turn saying why" {
    var interrupted = try Parsed.run(
        \\{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"u","items":[],"status":"interrupted","error":null}}}
    );
    defer interrupted.deinit();
    try expect(!interrupted.first(.result).?.result.ok);
    try expectEqualStrings(codex.interrupted_text, interrupted.first(.result).?.result.text);

    var refused = try Parsed.run(
        \\{"id":1,"result":{"userAgent":"zigame/0.178.0","platformFamily":"windows","platformOs":"windows"}}
        \\{"id":2,"error":{"code":-32600,"message":"no rollout found for thread id 01a2"}}
    );
    defer refused.deinit();
    const result = refused.first(.result).?.result;
    try expect(!result.ok);
    try expect(std.mem.indexOf(u8, result.text, "no rollout found for thread id 01a2") != null);
}

test "0.178 app-server: the plan is the to-do list, each step done or not" {
    var parsed = try Parsed.run(
        \\{"method":"turn/plan/updated","params":{"threadId":"t","turnId":"u","explanation":null,"plan":[{"step":"Look","status":"completed"},{"step":"Build","status":"inProgress"}]}}
    );
    defer parsed.deinit();
    const todo = parsed.first(.todo).?.todo;
    try expectEqual(@as(usize, 2), todo.items.len);
    try expectEqualStrings("Look", todo.items[0].text);
    try expect(todo.items[0].done);
    try expect(!todo.items[1].done);
}

test "0.178 app-server: a request of the server's own gets a no, and the log says so" {
    // Approvals go through the hook, which answers before Codex asks its
    // client: a request that still comes would hold the turn forever.
    var parsed = try Parsed.run(
        \\{"id":7,"method":"item/commandExecution/requestApproval","params":{"threadId":"t","turnId":"u","itemId":"i","command":"rm -rf /"}}
        \\{"id":"x8","method":"item/tool/requestUserInput","params":{"threadId":"t"}}
        \\{"id":9,"method":"some/futureRequest","params":{}}
    );
    defer parsed.deinit();
    const replies = parsed.progress.replies.items;
    try expectEqual(@as(usize, 3), replies.len);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"decision\":\"decline\"}}\n", replies[0]);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"x8\",\"result\":{\"answers\":{}}}\n", replies[1]);
    try expect(std.mem.startsWith(u8, replies[2], "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32601,"));
    try expectEqual(@as(usize, 3), parsed.count(.stderr_line));
    try expect(std.mem.indexOf(u8, parsed.first(.stderr_line).?.stderr_line, "item/commandExecution/requestApproval") != null);
}

test "0.178 app-server: the thread's answer opens the turn, and the main thread's end closes it" {
    var parsed = try Parsed.run(app_collab);
    defer parsed.deinit();
    try expect(parsed.progress.thread_ready);
    try expect(parsed.progress.turn_over);
    try expectEqualStrings(app_main_thread, parsed.progress.main_thread.?);

    // A sub-agent's end is not the turn's.
    var early: Parsed = .{};
    defer early.deinit();
    var lines = std.mem.splitScalar(u8, app_collab, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"call_wait_again\"") != null) break;
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
        try codex.parseLine(testing.allocator, line, &early.progress, testing.allocator, 0, "", &early.list);
    }
    try expect(!early.progress.turn_over);
    try expectEqual(@as(usize, 0), early.count(.result));
}

test "0.178: each turn's sub-agent cards are new cards, though exec numbers its items from item_0 every turn" {
    // The chat finds a group by its card's id: a second turn's spawn must
    // not land in the first turn's group.
    var parsed: Parsed = .{};
    defer parsed.deinit();
    var ids: [2][]const u8 = undefined;
    for (&ids) |*id| {
        parsed.progress.clear(testing.allocator);
        const before = parsed.list.items.len;
        var lines = std.mem.splitScalar(u8, exec_collab, '\n');
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
            try codex.parseLine(testing.allocator, line, &parsed.progress, testing.allocator, 0, "", &parsed.list);
        }
        for (parsed.list.items[before..]) |event| if (event == .tool_use and std.mem.eql(u8, event.tool_use.name, "spawn_agent")) {
            id.* = event.tool_use.id;
            break;
        };
    }
    try expect(!std.mem.eql(u8, ids[0], ids[1]));
    try expect(std.mem.startsWith(u8, ids[0], "item_1"));
    try expect(std.mem.startsWith(u8, ids[1], "item_1"));
}

fn appConfig() api.SpawnConfig {
    return .{
        .provider = .codex,
        .executable = "C:/codex.exe",
        .cwd = "D:/proj",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .permission_mode = .default,
        .model = "gpt-6.3-astra",
        .effort = "high",
    };
}

test "0.178 app-server: a turn runs codex app-server with the engine's server, the hook and the limits as overrides" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try codex.CodexHost.buildAppServerArgv(arena, appConfig(), &.{}, real_trust_arg, 200_000);
    try expectEqualStrings("C:/codex.exe", argv[0]);
    try expectEqualStrings("app-server", argv[1]);
    try expectEqualStrings("-c", argv[indexOfArg(argv, codex_hook.config_arg).? - 1]);
    try expectEqualStrings("-c", argv[indexOfArg(argv, real_trust_arg).? - 1]);
    try expect(indexOfArg(argv, "mcp_servers.zigame.url=\"http://127.0.0.1:51800/mcp\"") != null);
    try expect(toolsOverride(argv) != null);
    try expect(indexOfArg(argv, "model_auto_compact_token_limit=200000") != null);
    try expect(indexOfArg(argv, "model_reasoning_effort=\"high\"") != null);
    // exec's flags are thread/start's parameters here, and there is no prompt argument.
    for ([_][]const u8{ "exec", "--json", "--approve-for-me", "--sandbox", "-C", "-m", "resume", "-" }) |flag| {
        try expect(indexOfArg(argv, flag) == null);
    }
    const without_hook = try codex.CodexHost.buildAppServerArgv(arena, appConfig(), &.{}, null, null);
    try expect(indexOfArg(without_hook, codex_hook.config_arg) == null);
}

test "0.178 app-server: the opening starts a thread, or resumes the project's, with its folder, model, sandbox and approvals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fresh = try codex.CodexHost.appServerOpening(arena, appConfig(), .workspace_write, null, true);
    var lines = std.mem.splitScalar(u8, fresh, '\n');
    try expect(std.mem.indexOf(u8, lines.next().?, "\"id\":1,\"method\":\"initialize\"") != null);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}", lines.next().?);
    // With the hook: approvals go to it, then Codex's own reviewer (exec's
    // --approve-for-me), never to the editor as a request.
    try expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"thread/start\",\"params\":{\"cwd\":\"D:/proj\",\"model\":\"gpt-6.3-astra\",\"sandbox\":\"workspace-write\",\"approvalPolicy\":\"on-request\",\"approvalsReviewer\":\"auto_review\"}}",
        lines.next().?,
    );
    try expectEqualStrings("", lines.next().?);
    try expect(lines.next() == null);

    // Without it, exec's sandbox and policy; a known thread is resumed.
    var config = appConfig();
    config.model = null;
    const resumed = try codex.CodexHost.appServerOpening(arena, config, .read_only, "01a0673e", false);
    try expect(std.mem.indexOf(u8, resumed, "\"id\":2,\"method\":\"thread/resume\",\"params\":{\"threadId\":\"01a0673e\",\"cwd\":\"D:/proj\",\"sandbox\":\"read-only\",\"approvalPolicy\":\"never\"}}\n") != null);

    const turn_start = try codex.CodexHost.appServerTurnStart(arena, "01a0673e", "Make \"it\" jump.\n");
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{\"threadId\":\"01a0673e\",\"input\":[{\"type\":\"text\",\"text\":\"Make \\\"it\\\" jump.\\n\"}]}}\n", turn_start);
}

test "D49 through the app-server: bypass opens the thread with full access, approvals never and every engine tool approved; an Explain turn stays read-only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = appConfig();
    config.permission_mode = .bypass;
    // Bypass runs without the hook, as exec's turn does.
    const skips = try codex.CodexHost.appServerOpening(arena, config, .workspace_write, null, false);
    try expect(std.mem.indexOf(u8, skips, "\"sandbox\":\"danger-full-access\",\"approvalPolicy\":\"never\"}}\n") != null);
    try expect(std.mem.indexOf(u8, skips, "approvalsReviewer") == null);
    const argv = try codex.CodexHost.buildAppServerArgv(arena, config, &.{}, null, null);
    try expect(codex.argvApproves(argv, "run_lua"));
    try expect(codex.argvApproves(argv, "fetch_asset"));
    const explain = try codex.CodexHost.appServerOpening(arena, config, .read_only, null, false);
    try expect(std.mem.indexOf(u8, explain, "\"sandbox\":\"read-only\",\"approvalPolicy\":\"never\"}}\n") != null);
}

test "0.178: a turn runs the app-server, but an untrusted folder's runs exec, the one that can leave the person's config out" {
    var config = appConfig();
    try expectEqual(codex.Transport.app_server, codex.CodexHost.turnTransport(.app_server, config));
    try expectEqual(codex.Transport.exec, codex.CodexHost.turnTransport(.exec, config));
    config.project_settings = false;
    try expectEqual(codex.Transport.exec, codex.CodexHost.turnTransport(.app_server, config));
    // The default is the transport that streams.
    try expectEqual(codex.Transport.app_server, (codex.Options{}).transport);
}

// ─── The argv ───────────────────────────────────────────────────────────────

fn buildArgv(arena: std.mem.Allocator, resume_id: ?[]const u8) ![]const []const u8 {
    return buildArgvWith(arena, resume_id, null);
}

fn buildArgvWith(arena: std.mem.Allocator, resume_id: ?[]const u8, hook_trust_arg: ?[]const u8) ![]const []const u8 {
    return codex.CodexHost.buildArgv(arena, .{
        .provider = .codex,
        .executable = "C:/codex.exe",
        .cwd = "D:/proj",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .permission_mode = .default,
    }, .workspace_write, resume_id, &.{}, hook_trust_arg);
}

/// What `codex_trust` makes of the real 0.155 `hooks/list` answer.
const real_trust_arg = "hooks.state={ \"C:\\\\<session-flags>\\\\config.toml:permission_request:0:0\" = { trusted_hash = \"sha256:b18815615ac706af49383191af68d3ccb46727fec6cf06d82be3fbdd7f76d6bb\" } }";

test "with the hook's trust a turn runs under --approve-for-me with the hook and exactly that trust" {
    // exec's only on-request mode; the hook answers its approvals before
    // Codex's own model reviewer can.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgvWith(arena_state.allocator(), "01a0673e", real_trust_arg);
    try expect(indexOfArg(argv, "--approve-for-me") != null);
    // The CLI refuses --sandbox beside --approve-for-me, and exec ignores the
    // policy override anyway.
    try expect(indexOfArg(argv, "--sandbox") == null);
    for (argv) |arg| try expect(!std.mem.startsWith(u8, arg, "approval_policy"));
    const hook = indexOfArg(argv, codex_hook.config_arg).?;
    try expectEqualStrings("-c", argv[hook - 1]);
    const trust = indexOfArg(argv, real_trust_arg).?;
    try expectEqualStrings("-c", argv[trust - 1]);
    // What never asks is still pre-approved, and the rest is unchanged.
    try expect(toolsOverride(argv) != null);
    try expect(indexOfArg(argv, "resume") != null);
    try expectEqualStrings("-", argv[argv.len - 1]);
}

test "an untrusted project's turn loads no project layer, with the hook or without it" {
    // Measured on codex-cli 0.155.0-alpha.9.2:
    // in a folder the person's config.toml
    // trusts, `.codex/config.toml`'s MCP server started on the turn; a `-c
    // projects.<path>.trust_level` override did not stop it,
    // `--ignore-user-config` did, and the editor's approval hook still
    // answered under it.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config: api.SpawnConfig = .{
        .provider = .codex,
        .executable = "C:/codex.exe",
        .cwd = "D:/cloned",
        .mcp_url = "http://127.0.0.1:51800/mcp",
    };
    for ([_]?[]const u8{ null, real_trust_arg }) |hook_trust| {
        const trusted = try codex.CodexHost.buildArgv(arena, config, .workspace_write, null, &.{}, hook_trust);
        try expect(indexOfArg(trusted, "--ignore-user-config") == null);
        try expect(indexOfArg(trusted, "--ignore-rules") == null);

        var untrusted_config = config;
        untrusted_config.project_settings = false;
        const untrusted = try codex.CodexHost.buildArgv(arena, untrusted_config, .workspace_write, null, &.{}, hook_trust);
        try expect(indexOfArg(untrusted, "--ignore-user-config") != null);
        try expect(indexOfArg(untrusted, "--ignore-rules") != null);
        try expectEqual(trusted.len + 2, untrusted.len);
        // Still the engine's server and still the stdin prompt.
        try expectEqualStrings("-", untrusted[untrusted.len - 1]);
        if (hook_trust) |arg| try expect(indexOfArg(untrusted, arg) != null);
    }
}

test "a turn gets the hook only when approvals are wanted, its trust is known and the turn may write" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    try expect(host.hookArgFor(.{ .text = "go" }) == null);
    host.approvals_wanted = true;
    try expect(host.hookArgFor(.{ .text = "go" }) == null);
    host.trust_arg = try testing.allocator.dupe(u8, real_trust_arg);
    try expectEqualStrings(real_trust_arg, host.hookArgFor(.{ .text = "go" }).?);
    // Explain changes nothing, so it has nothing to approve: read-only sandbox.
    try expect(host.hookArgFor(.{ .text = "explain", .read_only = true }) == null);
}

test "without codex app-server the session runs without the hook and says so once" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try sandbox.dir.realPath(testing.io, &root);
    try host.host().spawn(.{
        .provider = .codex,
        .executable = "C:/definitely/not/codex.exe",
        .cwd = root[0..root_len],
        .mcp_url = "http://127.0.0.1:1/mcp",
        .approvals_via_mcp = true,
    });
    // The turn cannot start either (no executable), but the hook's state is
    // settled and reported first.
    try testing.expectError(error.NotInstalled, host.host().send(.{ .text = "hi" }));
    try expect(!host.hookActive());
    const events = try drain(host);
    defer codex.freeEvents(testing.allocator, events);
    var notes: usize = 0;
    for (events) |event| {
        if (event == .stderr_line and std.mem.indexOf(u8, event.stderr_line, "approvals are off") != null) {
            try expect(std.mem.indexOf(u8, event.stderr_line, "did not start") != null);
            notes += 1;
        }
    }
    try expectEqual(@as(usize, 1), notes);
}

fn indexOfArg(argv: []const []const u8, needle: []const u8) ?usize {
    for (argv, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, needle)) return index;
    }
    return null;
}

test "the argv runs exec with JSON output, the project as root and a stdin prompt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), null);

    try expectEqualStrings("C:/codex.exe", argv[0]);
    try expectEqualStrings("exec", argv[1]);
    try expect(indexOfArg(argv, "--json") != null);
    // The prompt is the last argument and is `-`: it arrives on stdin, which
    // avoids the Windows argv limit and the "reading additional input" stall.
    try expectEqualStrings("-", argv[argv.len - 1]);

    const cd = indexOfArg(argv, "-C").?;
    try expectEqualStrings("D:/proj", argv[cd + 1]);

    const sandbox = indexOfArg(argv, "--sandbox").?;
    try expectEqualStrings("workspace-write", argv[sandbox + 1]);
}

test "the MCP server is a per-invocation override, so the user's config.toml is untouched" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), null);

    var saw_override = false;
    for (argv) |arg| {
        if (std.mem.startsWith(u8, arg, "mcp_servers.zigame.url")) {
            try expectEqualStrings("mcp_servers.zigame.url=\"http://127.0.0.1:51800/mcp\"", arg);
            saw_override = true;
        }
        // Nothing may point the CLI at a config file we wrote.
        try expect(!std.mem.eql(u8, arg, "--config"));
    }
    try expect(saw_override);
    // The override is always introduced by `-c`.
    try expect(indexOfArg(argv, "-c") != null);
}

/// The `-c mcp_servers.zigame.tools={…}` override in an argv, if any.
fn toolsOverride(argv: []const []const u8) ?[]const u8 {
    for (argv) |arg| {
        if (std.mem.startsWith(u8, arg, "mcp_servers.zigame.tools=")) return arg;
    }
    return null;
}

test "the argv approves exactly the engine tools the Claude allowlist does, and names only the ones that ask" {
    // Codex 0.155 asks before every MCP tool not annotated read-only, and
    // under approval_policy="never" that ask is a FAILURE: the real capture
    // fixtures/codex_never_policy_turn.jsonl shows `spawn` refused with "MCP
    // tool call requires approval, but approval policy is never". So Codex
    // could read a scene and change nothing. The server's default mode and
    // the tools table are Codex's `--allowedTools`.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), null);
    const default_at = indexOfArg(argv, codex.mcp_default_approval_override) orelse return error.TestExpectedDefaultApproval;
    try expectEqualStrings("-c", argv[default_at - 1]);
    const override = toolsOverride(argv) orelse return error.TestExpectedToolsOverride;
    try expectEqualStrings("-c", argv[indexOfArg(argv, override).? - 1]);
    for (api.engine_tool_names) |name| {
        try expect(codex.argvApproves(argv, name));
        try expect(!namesTool(override, name));
    }
    for ([_][]const u8{ "spawn", "set_component", "checkpoint", "instantiate", "list_entities" }) |name| {
        try expect(codex.argvApproves(argv, name));
    }
    // Project edits (`destroy`, `save_scene`, `apply_prefab`) are approved,
    // since D48; what must still ask a person is named, in Codex's own mode.
    for ([_][]const u8{ "destroy", "save_scene", "apply_prefab" }) |name| try expect(codex.argvApproves(argv, name));
    for ([_][]const u8{ "fetch_asset", "run_lua", "restart_from_checkpoint", "call_project_tool", "test_signing" }) |name| {
        try expect(!codex.argvApproves(argv, name));
        try expect(namesTool(override, name));
    }
    for (api.asking_engine_tool_names) |name| try expect(!codex.argvApproves(argv, name));
    // Without the default, nothing the table leaves out is approved.
    try expect(!codex.argvApproves(&.{override}, "spawn"));
}

/// Codex's approval mode for one engine tool (`AppToolApproval`): the tool's
/// own entry, else its server's default, else `auto`.
const CodexMode = enum { auto, approve };

/// The mode a tools table gave `name` before, when it named every approved
/// tool and left the rest to Codex's default.
fn modeWhenNamed(approved: []const []const u8, name: []const u8) CodexMode {
    for (approved) |each| if (std.mem.eql(u8, each, name)) return .approve;
    return .auto;
}

/// The mode the turn `argv` gives `name` now.
fn modeNow(argv: []const []const u8, name: []const u8) CodexMode {
    return if (codex.argvApproves(argv, name)) .approve else .auto;
}

test "every engine tool asks or runs in every Codex mode exactly as when every approved tool was named" {
    // The line used to name each approved tool and leave the rest to Codex's
    // `auto`; now the server approves by default and names the rest as
    // `auto`. For each tool, in each permission mode, for exec and for the
    // app-server, the mode must be the same, but for a plain read-only tool
    // (`readOnlyHint` without `destructiveHint`: `mcp/tools.zig` writes
    // `!mutates` and `requires_user_interaction`), which Codex's `auto` lets
    // through in every release from 0.146 to 0.179: there `approve` and
    // `auto` both run it unasked. The bridge itself is one.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var moved_plain: usize = 0;
    for ([_]api.PermissionMode{ .default, .accept_edits, .plan, .dont_ask, .bypass }) |mode| {
        const approved_before: []const []const u8 = if (mode == .bypass) &api.every_asking_engine_tool_name else &api.engine_tool_names;
        const trust_arg: ?[]const u8 = if (mode == .bypass) null else real_trust_arg;
        const config = npmCodexConfig(mode);
        const lines = [_][]const []const u8{
            try codex.CodexHost.buildTurnArgv(arena, config, .workspace_write, null, &.{}, trust_arg, null),
            try codex.CodexHost.buildAppServerArgv(arena, config, &.{}, trust_arg, null),
            // Without the hook's trust, and a read-only (Explain) turn.
            try codex.CodexHost.buildTurnArgv(arena, config, .read_only, null, &.{}, null, null),
        };
        for (lines) |argv| for (ops_api.tools) |tool| {
            const before = modeWhenNamed(approved_before, tool.name);
            const now = modeNow(argv, tool.name);
            if (before == now) continue;
            const plain_read_only = !tool.mutates and !tool.requires_user_interaction;
            if (!(plain_read_only and before == .auto and now == .approve)) {
                std.debug.print("{s} {s}: {s} was {s}, now {s}\n", .{ argv[1], @tagName(mode), tool.name, @tagName(before), @tagName(now) });
                return error.TestApprovalChanged;
            }
            moved_plain += 1;
        };
    }
    // Every mode but bypass named the plain read-only tools already, but the
    // bridge; bypass left them all to `auto`.
    try expect(moved_plain > 0);
}

test "a known thread id becomes the resume subcommand, still ending in the stdin prompt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), "01a0673e-8f54-7671-bd63-6632328bce4a");

    const at = indexOfArg(argv, "resume").?;
    try expectEqualStrings("01a0673e-8f54-7671-bd63-6632328bce4a", argv[at + 1]);
    try expectEqualStrings("-", argv[argv.len - 1]);
    try expectEqual(argv.len - 2, at + 1);
}

/// **cmd.exe's own limit on one command line**, in characters: npm installs
/// Codex as `codex.cmd`, and a `.cmd` runs in cmd.exe, which refuses a longer
/// line ("The command line is too long") — far below Windows' 32,767.
const cmd_line_limit = 8191;

/// The line cmd.exe is handed for a `.cmd` shim, as it counts it: `cmd.exe /d
/// /e:ON /v:OFF /c "…"` around every argument quoted, a quote inside doubled,
/// one space between (`std.process` on Windows).
fn cmdLineLength(argv: []const []const u8) usize {
    var length: usize = "cmd.exe /d /e:ON /v:OFF /c \"\"".len;
    for (argv) |arg| length += arg.len + 3 + std.mem.count(u8, arg, "\"");
    return length;
}

test "a Codex turn's command line fits cmd.exe's 8,191 characters through npm's codex.cmd, every prompt skipped included" {
    // Windows, 2026-12-08: with every prompt skipped the line approved
    // every engine tool by name and outgrew cmd.exe, so the stand-in `.cmd`
    // never ran — nor would npm's `codex.cmd`.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const executable = "C:\\Users\\a-rather-long-user-name\\AppData\\Roaming\\npm\\codex.cmd";
    const cwd = "C:\\Users\\a-rather-long-user-name\\Documents\\zigame projects\\A Game With Quite A Long Name";
    for ([_]api.PermissionMode{ .default, .accept_edits, .plan, .dont_ask, .bypass }) |mode| {
        const argv = try codex.CodexHost.buildTurnArgv(arena, .{
            .provider = .codex,
            .executable = executable,
            .cwd = cwd,
            .mcp_url = "http://127.0.0.1:51800/mcp",
            .permission_mode = mode,
            .model = "gpt-5.5-codex",
        }, .workspace_write, "01a0673e-8f54-7671-bd63-6632328bce4a", &.{}, null, 300_000);
        const length = cmdLineLength(argv);
        if (length > cmd_line_limit) std.debug.print("{s}: a {d}-character line, over cmd.exe's {d}\n", .{ @tagName(mode), length, cmd_line_limit });
        try expect(length <= cmd_line_limit);
    }
}

/// Engine tools still to come that a turn's command line keeps room for,
/// each named as long as the longest today.
const tools_to_come = blk: {
    var names: [20][]const u8 = undefined;
    for (&names, 0..) |*name, index| name.* = std.fmt.comptimePrint("a_tool_still_to_come_{d:0>2}", .{index});
    break :blk names;
};

/// A turn's settings on Windows with npm's Codex under a long user name and a
/// long project folder: the paths a line's length grows with.
fn npmCodexConfig(mode: api.PermissionMode) api.SpawnConfig {
    return .{
        .provider = .codex,
        .executable = "C:\\Users\\a-rather-long-user-name\\AppData\\Roaming\\npm\\codex.cmd",
        .cwd = "C:\\Users\\a-rather-long-user-name\\Documents\\zigame projects\\A Game With Quite A Long Name",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .permission_mode = mode,
        .model = "gpt-5.5-codex",
        .effort = "high",
    };
}

/// Whether the tools table `override` has an entry for exactly `name`,
/// whatever its mode: one that starts the table or follows a comma (`play`
/// is not `replay`).
fn namesTool(override: []const u8, name: []const u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, override, index, name)) |at| : (index = at + 1) {
        if (at == 0 or (override[at - 1] != '{' and override[at - 1] != ',')) continue;
        if (std.mem.startsWith(u8, override[at + name.len ..], ".approval_mode=")) return true;
    }
    return false;
}

/// What a tool that still asks costs on the line besides its name and its
/// comma: Codex's own default, named (`codex.tool_asks`).
const asking_entry = ".approval_mode='auto'";

test "a Codex turn's command line does not grow with the tools it approves, and keeps room under cmd.exe's 8,191 characters for 20 more that ask" {
    // Each approved engine tool used to cost its name and 25 characters
    // (`spawn.approval_mode='approve'`), and every feature adds tools: with
    // the PermissionRequest hook a default-mode exec turn's line was 7,180
    // characters, and 20 more approved tools took it to the edge of cmd.exe's
    // 8,191, past which npm's codex.cmd never starts. Now no approved tool is
    // named, so their number cannot move the line; only a tool that asks
    // costs room, for an exec turn and for the app-server, in every mode.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var more_asking: usize = 0;
    for (tools_to_come) |name| more_asking += name.len + asking_entry.len + 1;
    var wrong = false;
    for ([_]api.PermissionMode{ .default, .accept_edits, .plan, .dont_ask, .bypass }) |mode| {
        const config = npmCodexConfig(mode);
        const trust_arg: ?[]const u8 = if (mode == .bypass) null else real_trust_arg;
        const approved: []const []const u8 = if (mode == .bypass) &api.every_asking_engine_tool_name else &api.engine_tool_names;
        const lines = [_][]const []const u8{
            try codex.CodexHost.buildTurnArgv(arena, config, .workspace_write, "01a0673e-8f54-7671-bd63-6632328bce4a", &.{}, trust_arg, 300_000),
            try codex.CodexHost.buildAppServerArgv(arena, config, &.{}, trust_arg, 300_000),
        };
        for (lines) |argv| {
            const override = toolsOverride(argv) orelse return error.TestExpectedToolsOverride;
            var named: usize = 0;
            for (approved) |name| named += @intFromBool(namesTool(override, name));
            const length = cmdLineLength(argv);
            if (named > 0 or length + more_asking > cmd_line_limit) {
                std.debug.print("{s} {s}: a {d}-character line, {d} with 20 more tools that ask; {d} of {d} approved tools named\n", .{ argv[1], @tagName(mode), length, length + more_asking, named, approved.len });
                wrong = true;
            }
        }
    }
    try expect(!wrong);
}

test "a default-mode Codex turn with the hook starts npm's codex.cmd through cmd.exe" {
    // What the length test counts, run for real: a `.cmd` stand-in for npm's
    // codex.cmd, started with a default-mode turn's whole command line.
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "codex.cmd", .data = "@echo off\r\necho started\r\n" });
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = npmCodexConfig(.default);
    config.executable = exe_buffer[0..try tmp.dir.realPathFile(testing.io, "codex.cmd", &exe_buffer)];
    const argv = try codex.CodexHost.buildTurnArgv(arena, config, .workspace_write, "01a0673e-8f54-7671-bd63-6632328bce4a", &.{}, real_trust_arg, 300_000);
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .create_no_window = true });
    if (std.mem.indexOf(u8, result.stdout, "started") == null) {
        std.debug.print("the stand-in did not start from a {d}-character line: {s}\n", .{ cmdLineLength(argv), std.mem.trim(u8, result.stderr, " \r\n") });
        return error.TestExpectedStandInStarted;
    }
}

test "approval policy never asks, because codex exec has no approval prompt at all" {
    // Verified: `codex exec -a never` fails with "unexpected argument '-a'".
    try expectEqualStrings("never", codex.CodexHost.approvalPolicy(.default));
    try expectEqualStrings("never", codex.CodexHost.approvalPolicy(.bypass));
    // Plan mode is the one place we ask the CLI to be conservative.
    try expectEqualStrings("untrusted", codex.CodexHost.approvalPolicy(.plan));
}

test "the sandbox flag values are the CLI's spellings" {
    try expectEqualStrings("read-only", codex.Sandbox.read_only.flagValue());
    try expectEqualStrings("workspace-write", codex.Sandbox.workspace_write.flagValue());
    try expectEqualStrings("danger-full-access", codex.Sandbox.danger_full_access.flagValue());
}

// ─── Capabilities and the config copy ───────────────────────────────────────

test "capabilities declare how Codex differs from Claude Code, and that it asks the same way" {
    const caps = codex.capabilities;
    try expect(caps.supports_resume);
    // One process per turn: there is nothing to send an in-band interrupt to.
    try expect(!caps.supports_interrupt);
    // Approvals reach the engine through the PermissionRequest hook, so the
    // chat pane can show the same approval card it shows for Claude Code.
    try expect(caps.approvals_via_mcp);
    try expect(!caps.reports_cost);
    try expect(!caps.reports_mcp_status);
    try expectEqualStrings("zigame__", caps.tool_name_prefix);
}

test "the written TOML documents the setting without being the CLI's source of truth" {
    const toml = try codex.CodexHost.mcpConfigToml(testing.allocator, "http://127.0.0.1:51800/mcp");
    defer testing.allocator.free(toml);
    try expect(std.mem.indexOf(u8, toml, "[mcp_servers.zigame]") != null);
    try expect(std.mem.indexOf(u8, toml, "url = \"http://127.0.0.1:51800/mcp\"") != null);
    // It must say out loud that it is not what configures the CLI.
    try expect(std.mem.indexOf(u8, toml, "NOT pointed at this file") != null);
}

test "the allowlist carries the engine tools under the Codex prefix" {
    try expectEqual(api.allowed_tools_len, codex.default_allowed_tools.len);
    try expectEqualStrings("zigame__list_entities", codex.default_allowed_tools[api.file_tool_names.len]);
}

// ─── The host as an AgentHost ───────────────────────────────────────────────

test "the host implements the contract and reports its capabilities through it" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();

    const contract = host.host();
    try expect(contract.capabilities().approvals_via_mcp);
    try expectEqualStrings("Codex CLI", contract.capabilities().display_name);

    // No session yet: nothing is running and a turn cannot be sent.
    try expect(!contract.isRunning());
    try testing.expectError(error.NotRunning, contract.send(.{ .text = "hi" }));
    try testing.expectError(error.NotRunning, contract.interrupt());
}

test "spawning another provider's config is refused" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    try testing.expectError(error.SpawnFailed, host.host().spawn(.{
        .provider = .claude,
        .executable = "C:/claude.exe",
        .cwd = ".",
        .mcp_url = "http://127.0.0.1:1/mcp",
    }));
}

/// No waiting: an answer must already be there.
const no_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(0), .clock = .awake } };

/// The events a host has queued, freed by the caller with `codex.freeEvents`.
fn drain(host: *codex.CodexHost) ![]api.Event {
    return host.host().poll(testing.allocator);
}

test "a turn ends once, when Codex exits a poll after its turn.completed line" {
    // Codex 0.178 keeps running about a second after `turn.completed`: the
    // line comes in one poll, the exit in a later one. The chat showed
    // "Turn 1" and "Turn 2" for one message, and a turn the editor sends
    // at once (late answers, Turbo's next turn) found Codex still running.
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    var events: std.ArrayList(api.Event) = .empty;
    defer {
        for (events.items) |event| codex.freeEvent(testing.allocator, event);
        events.deinit(testing.allocator);
    }

    // The poll that converts turn.completed, the process still running.
    try events.append(testing.allocator, try testResult(true, "", "thread-1"));
    try host.settleTurnEnd(testing.allocator, &events, .running);
    try expectEqual(@as(usize, 0), events.items.len);

    // The poll that reaps the exit: the turn's own result, once.
    try host.settleTurnEnd(testing.allocator, &events, .{ .exited = 0 });
    try expectEqual(@as(usize, 1), events.items.len);
    try expect(events.items[0].result.ok);
    try expectEqualStrings("thread-1", events.items[0].result.session_id);
    try expectEqual(@as(u64, 17_000), events.items[0].result.duration_ms);
    for (events.items) |event| codex.freeEvent(testing.allocator, event);
    events.clearRetainingCapacity();
    try host.settleTurnEnd(testing.allocator, &events, .none);
    try expectEqual(@as(usize, 0), events.items.len);

    // Stop in the process's last second: the held result still goes out.
    try events.append(testing.allocator, try testResult(true, "", "thread-1"));
    try host.settleTurnEnd(testing.allocator, &events, .running);
    try host.settleTurnEnd(testing.allocator, &events, .none);
    try expectEqual(@as(usize, 1), events.items.len);
    try expect(events.items[0].result.ok);
    for (events.items) |event| codex.freeEvent(testing.allocator, event);
    events.clearRetainingCapacity();

    // A process that dies with no turn.completed still ends its turn.
    try host.settleTurnEnd(testing.allocator, &events, .{ .exited = 1 });
    try expectEqual(@as(usize, 1), events.items.len);
    try expect(!events.items[0].result.ok);
    try expectEqualStrings("the Codex CLI exited without finishing the turn", events.items[0].result.text);
}

test "a turn Stop killed ends with a result that says so, once, so the chat stops waiting" {
    // `interrupt` kills the process and forgets it: the next poll has no
    // process to reap, and the turn must still end.
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    var events: std.ArrayList(api.Event) = .empty;
    defer {
        for (events.items) |event| codex.freeEvent(testing.allocator, event);
        events.deinit(testing.allocator);
    }
    host.turn_interrupted = true;
    try host.settleTurnEnd(testing.allocator, &events, .none);
    try expectEqual(@as(usize, 1), events.items.len);
    try expect(!events.items[0].result.ok);
    try expectEqualStrings(codex.interrupted_text, events.items[0].result.text);
    try host.settleTurnEnd(testing.allocator, &events, .none);
    try expectEqual(@as(usize, 1), events.items.len);
}

// ─── A turn's process: stand-ins for codex app-server ─────────────────────

const is_windows = @import("builtin").os.tag == .windows;

/// What the stand-ins answer, in the app-server's shapes.
const answer_initialize = "{\"id\":1,\"result\":{}}";
const answer_thread = "{\"id\":2,\"result\":{\"thread\":{\"id\":\"thread-1\"},\"model\":\"m\"}}";
const answer_turn = "{\"id\":3,\"result\":{\"turn\":{\"id\":\"t1\",\"status\":\"inProgress\"}}}";
const turn_done = "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"thread-1\",\"turn\":{\"id\":\"t1\",\"status\":\"completed\"}}}";

fn shSay(comptime line: []const u8) []const u8 {
    return "echo '" ++ line ++ "'\n";
}

fn psSay(comptime line: []const u8) []const u8 {
    return "[Console]::Out.WriteLine('" ++ line ++ "'); [Console]::Out.Flush()\r\n";
}

const ps_read = "$null = [Console]::In.ReadLine()\r\n";

/// Reads the opening (`initialize`, `initialized`, `thread/start`), answers
/// it, reads `turn/start` and answers that.
const sh_opening = "#!/bin/sh\nread initialize\nread initialized\nread thread\n" ++ shSay(answer_initialize) ++ shSay(answer_thread) ++ "read turn\n" ++ shSay(answer_turn);
const ps_opening = ps_read ++ ps_read ++ ps_read ++ psSay(answer_initialize) ++ psSay(answer_thread) ++ ps_read ++ psSay(answer_turn);

/// A wait for a stand-in or another thread waits for its event, with no
/// deadline (docs/TESTING.md): a busy runner can take seconds to start a
/// stand-in, and CI's hang stop ends a wait that never does.
const Patience = @import("../harness/patience.zig").Patience;

/// A time no turn here ever reaches: an `interrupt` that waited for a grace
/// this long would never return, and the suite's hang guard names the test;
/// an opening given this long is answered however slow the machine is.
const never_ms: i64 = 24 * 60 * 60 * 1000;

/// Waits for the test's `go` (`StandInTurn.release`) in the turn's folder:
/// a stand-in that reads, answers or ends only then does so for as long as
/// the test needs, with no clock.
const sh_gate = "while [ ! -e go ]; do sleep 0.05; done";
const ps_gate = "while (-not (Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 50 }\r\n";

/// A process the stand-in starts, which holds its pipes and, unless it is
/// killed first, writes `survived` into the turn's folder once released.
const sh_outlive = "(" ++ sh_gate ++ "; echo > survived) &\nwait\n";
const ps_outlive = ps_gate ++ "Set-Content -Path survived -Value x\r\n";

/// Whether what the stand-in started outlived the kill (`sh_outlive`).
fn survived(tmp: *testing.TmpDir) bool {
    tmp.dir.access(testing.io, "survived", .{}) catch return false;
    return true;
}

/// Writes a stand-in `codex` and returns its absolute path: `posix` is a
/// `sh` script whose subshell is a process of its own; on Windows `windows`
/// is PowerShell run by a `.cmd`, as npm's `codex.cmd` runs node. Either
/// way the process the host starts is not the only one holding its pipes.
fn writeCodexStandIn(tmp: *testing.TmpDir, comptime name: []const u8, posix: []const u8, windows: []const u8) ![]u8 {
    const file = if (is_windows) name ++ ".cmd" else name;
    if (is_windows) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name ++ ".ps1", .data = windows });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0" ++ name ++ ".ps1\"\r\n" });
    } else {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = posix });
        try tmp.dir.setFilePermissions(testing.io, file, @fromBackingInt(@intCast(0o755)), .{});
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(testing.io, file, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

/// One turn of a session on a stand-in, in a scratch folder.
const StandInTurn = struct {
    tmp: testing.TmpDir,
    executable: []u8,
    host: *codex.CodexHost,

    fn start(comptime name: []const u8, posix: []const u8, windows: []const u8, options: codex.Options) !StandInTurn {
        var turn = try open(name, posix, windows, options);
        errdefer turn.deinit();
        try turn.host.send(.{ .text = "count the cubes" });
        return turn;
    }

    /// `start` with no turn sent yet. The host's own minute for the opening
    /// (`answer_timeout_ms`) is a clock a slow machine can outrun: a test
    /// that does not set one gives the stand-in as long as it takes.
    fn open(comptime name: []const u8, posix: []const u8, windows: []const u8, options: codex.Options) !StandInTurn {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const executable = try writeCodexStandIn(&tmp, name, posix, windows);
        errdefer testing.allocator.free(executable);
        var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd_len = try tmp.dir.realPath(testing.io, &cwd_buffer);
        var patient = options;
        if (patient.answer_timeout_ms == codex.answer_timeout_ms) patient.answer_timeout_ms = never_ms;
        const host = try codex.CodexHost.create(testing.allocator, patient);
        errdefer host.destroy();
        try host.spawn(.{
            .provider = .codex,
            .executable = executable,
            .cwd = cwd_buffer[0..cwd_len],
            .mcp_url = "http://127.0.0.1:1/mcp",
            .approvals_via_mcp = false,
        });
        return .{ .tmp = tmp, .executable = executable, .host = host };
    }

    /// Lets every stand-in process waiting at `sh_gate` / `ps_gate` go on.
    fn release(self: *StandInTurn) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    }

    fn deinit(self: *StandInTurn) void {
        // A test that failed before `release` must not leave a stand-in
        // waiting for it, nor `destroy` waiting on its pipes.
        self.release() catch {};
        // A turn still running is killed here, and what it started may hold
        // its pipes a moment longer: the thread that waits for them holds the
        // host, and would free it after this test ended, under the next one.
        self.host.stop();
        awaitOrphans(self.host);
        self.host.destroy();
        testing.allocator.free(self.executable);
        self.tmp.cleanup();
    }
};

/// How a turn ended, as the frame loop saw it.
const Ending = struct {
    ok: bool = false,
    text_buffer: [256]u8 = undefined,
    text_len: usize = 0,
    results: usize = 0,

    fn text(self: *const Ending) []const u8 {
        return self.text_buffer[0..self.text_len];
    }
};

/// One poll as the frame loop makes it, counting the `result`s it brought.
fn pollOnce(host: *codex.CodexHost, ending: *Ending) !void {
    const events = try host.host().poll(testing.allocator);
    defer codex.freeEvents(testing.allocator, events);
    for (events) |event| if (event == .result) {
        ending.results += 1;
        ending.ok = event.result.ok;
        ending.text_len = @min(event.result.text.len, ending.text_buffer.len);
        @memcpy(ending.text_buffer[0..ending.text_len], event.result.text[0..ending.text_len]);
    };
}

/// Polls as the frame loop does until a `result` comes, with no deadline.
fn pollToEnd(host: *codex.CodexHost, ending: *Ending) !void {
    var patience: Patience = .start(testing.io, "the stand-in Codex's turn to end");
    while (true) {
        try pollOnce(host, ending);
        if (ending.results > 0) return;
        _ = patience.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    }
}

fn turnTaken(host: *codex.CodexHost) bool {
    return host.sessionId() != null;
}

fn promptQueued(host: *codex.CodexHost) bool {
    return host.pending_prompt == null;
}

/// Polls as the frame loop does until `done` says so, with no deadline; a
/// turn that ends first fails the test.
fn pollUntil(host: *codex.CodexHost, comptime done: fn (*codex.CodexHost) bool) !void {
    var patience: Patience = .start(testing.io, "the stand-in Codex");
    var ending: Ending = .{};
    while (!done(host)) {
        try pollOnce(host, &ending);
        if (ending.results > 0) {
            std.debug.print("the turn ended first: {s}\n", .{ending.text()});
            return error.TestUnexpectedResult;
        }
        _ = patience.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    }
}

/// Waits, with no deadline, until every process the host gave up on has
/// ended, so the test allocator sees the host freed.
fn awaitOrphans(host: *codex.CodexHost) void {
    var patience: Patience = .start(testing.io, "what the stand-in started to end");
    while (!host.awaitOrphans(1000)) _ = patience.due();
}

test "an app-server that outlives its turn is killed with what it started, and no poll waits for it" {
    // Its turn over and its input closed, the process stays, and a process it
    // started holds its output (npm's `codex.cmd` is cmd.exe running node
    // running codex.exe). The kill ended only the process the host started,
    // so the rest ran on; on POSIX it then waited for the pipes the rest held,
    // on the frame's thread (closing a pipe does not end a read there), and
    // the editor froze until they exited by themselves.
    var turn = try StandInTurn.start("lingering-codex", comptime sh_opening ++ shSay(turn_done) ++ sh_outlive, comptime ps_opening ++ psSay(turn_done) ++ ps_outlive, .{ .stop_grace_ms = 300 });
    defer turn.deinit();
    // What it started never ends by itself before `release`: a poll that
    // waited for it, or for the pipes it holds, would never return, and a
    // host that never killed it would never end the turn.
    var ending: Ending = .{};
    try pollToEnd(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    try expect(ending.ok);
    // Nothing it started lives on: released, a survivor writes `survived`
    // before it ends and lets go of the pipes.
    try turn.release();
    awaitOrphans(turn.host);
    try expect(!survived(&turn.tmp));
    // The next turn can start.
    try turn.host.send(.{ .text = "and the lights?" });
}

test "Stop ends a turn with everything it started, at once" {
    var turn = try StandInTurn.start("busy-codex", comptime sh_opening ++ sh_outlive, comptime ps_opening ++ ps_outlive, .{ .stop_grace_ms = never_ms });
    defer turn.deinit();
    // Wait until the turn is under way: Codex took it.
    try pollUntil(turn.host, turnTaken);
    try expectEqualStrings("thread-1", turn.host.sessionId().?);

    // What it started never ends by itself before `release`, and the grace a
    // Stop skips never passes: an interrupt that waited for either would
    // never return.
    try turn.host.interrupt();
    // The first poll after it ends the turn.
    var ending: Ending = .{};
    try pollOnce(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    try expectEqualStrings(codex.interrupted_text, ending.text());
    // Nothing it started lives on.
    try turn.release();
    awaitOrphans(turn.host);
    try expect(!survived(&turn.tmp));
}

test "Stop ends what a turn is starting at that moment too" {
    // A job object misses nobody (`process_tree_tests.zig`).
    if (is_windows) return error.SkipZigTest;
    const starts_many = sh_opening ++ "i=0; while [ $i -lt 100 ]; do (" ++ sh_gate ++ "; echo > survived) & i=$((i + 1)); done; wait\n";
    for (0..10) |_| {
        var turn = try StandInTurn.start("starting-codex", starts_many, "", .{ .stop_grace_ms = never_ms });
        defer turn.deinit();
        try pollUntil(turn.host, turnTaken);
        try turn.host.interrupt();
        try turn.release();
        awaitOrphans(turn.host);
        try expect(!survived(&turn.tmp));
    }
}

test "an editor that closes ends a turn with everything it started, in the grace it is given" {
    // The host's own grace never passes: only the editor's ends this.
    var turn = try StandInTurn.start("closing-codex", comptime sh_opening ++ sh_outlive, comptime ps_opening ++ ps_outlive, .{ .stop_grace_ms = never_ms });
    defer turn.deinit();
    try pollUntil(turn.host, turnTaken);
    turn.host.askToStop(true);
    turn.host.stopBy(.startWith(testing.io, 50, 200));
    try expect(turn.host.child == null);
    try turn.release();
    awaitOrphans(turn.host);
    try expect(!survived(&turn.tmp));
}

test "a process the kill cannot reach is left to a thread of its own, and the turn still ends at once" {
    // `kill_whole_tree = false` kills only the process the host started, as
    // a kill would that something the turn started had escaped. What escaped
    // holds the pipes until `release`.
    var turn = try StandInTurn.start("escaping-codex", comptime sh_opening ++ "(" ++ sh_gate ++ ") &\nwait\n", comptime ps_opening ++ ps_gate, .{ .kill_whole_tree = false, .stop_grace_ms = never_ms });
    defer turn.deinit();
    try pollUntil(turn.host, turnTaken);
    // An interrupt that waited for the pipes would never return.
    try turn.host.interrupt();
    var ending: Ending = .{};
    try pollOnce(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    try expectEqualStrings(codex.interrupted_text, ending.text());
    // A next turn starts while the old one's process still runs; nothing of
    // the old one reaches it.
    try turn.host.send(.{ .text = "and the lights?" });
    try turn.host.interrupt();
    // `destroy` never waits for them: the last of the escaped processes to
    // end frees the host. Released, they end; waiting here lets the test
    // allocator see it freed.
    try turn.release();
    awaitOrphans(turn.host);
}

test "an app-server that never answers ends its turn with a failure that says so" {
    // The time-out under test is the host's 500 ms; the wait for it has no
    // deadline.
    var turn = try StandInTurn.start("silent-codex", "#!/bin/sh\ncat >/dev/null\n", "$null = [Console]::In.ReadToEnd()\r\n", .{ .answer_timeout_ms = 500 });
    defer turn.deinit();
    var ending: Ending = .{};
    try pollToEnd(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    try expect(!ending.ok);
    try expect(std.mem.indexOf(u8, ending.text(), "did not answer") != null);
}

test "an app-server that opens the thread but never answers turn/start ends its turn with a failure that says so" {
    // The opening answered, the turn was never taken: with the timeout
    // counting only up to the thread's answer, it waited for ever.
    var turn = try StandInTurn.start(
        "deaf-codex",
        comptime "#!/bin/sh\nread initialize\nread initialized\nread thread\n" ++ shSay(answer_initialize) ++ shSay(answer_thread) ++ "cat >/dev/null\n",
        comptime ps_read ++ ps_read ++ ps_read ++ psSay(answer_initialize) ++ psSay(answer_thread) ++ "$null = [Console]::In.ReadToEnd()\r\n",
        .{ .answer_timeout_ms = 1_000 },
    );
    defer turn.deinit();
    var ending: Ending = .{};
    try pollToEnd(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    try expect(!ending.ok);
    try expect(std.mem.indexOf(u8, ending.text(), "did not answer") != null);
    // A thread no turn began in is never the session's.
    try expect(turn.host.sessionId() == null);
}

/// A prompt past every platform's pipe buffer (4 KiB on Windows, up to 64
/// KiB elsewhere), in letters only, so it reads the same inside JSON. Owned.
fn bigPrompt() ![]u8 {
    const prompt = try testing.allocator.alloc(u8, 200 * 1024);
    for (prompt, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    return prompt;
}

/// The file `name` the stand-in wrote in the turn's folder. Owned.
fn turnFile(tmp: *testing.TmpDir, name: []const u8) ![]u8 {
    return tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(16 * 1024 * 1024));
}

/// Writes `$text` to `got` in the turn's folder.
const ps_keep = "$here = (Get-Location).Path\r\n[IO.File]::WriteAllText((Join-Path $here 'got'), $text)\r\n";

/// Answers the opening, then reads `turn/start` only once released (a cold
/// start, a busy app-server), keeps the four lines it read in `got`, and
/// ends the turn.
const sh_late_reader = "#!/bin/sh\nread -r first\nread -r second\nread -r third\n" ++ shSay(answer_initialize) ++ shSay(answer_thread) ++
    sh_gate ++ "\nread -r fourth\nprintf '%s\\n%s\\n%s\\n%s\\n' \"$first\" \"$second\" \"$third\" \"$fourth\" > got\n" ++
    shSay(answer_turn) ++ shSay(turn_done);
const ps_late_reader = "$first = [Console]::In.ReadLine()\r\n$second = [Console]::In.ReadLine()\r\n$third = [Console]::In.ReadLine()\r\n" ++
    psSay(answer_initialize) ++ psSay(answer_thread) ++
    ps_gate ++ "$fourth = [Console]::In.ReadLine()\r\n" ++
    "$text = \"$first`n$second`n$third`n$fourth`n\"\r\n" ++ ps_keep ++
    psSay(answer_turn) ++ psSay(turn_done);

test "a prompt the app-server leaves unread never holds the frame, and reaches it whole after the opening" {
    // Written on the frame's thread, a prompt past the pipe's buffer held
    // the editor until Codex read it: npm's `codex.cmd` starting cold
    // (cmd.exe, then node, then codex.exe), or an app-server busy elsewhere.
    const prompt = try bigPrompt();
    defer testing.allocator.free(prompt);
    var turn = try StandInTurn.open("late-codex", sh_late_reader, ps_late_reader, .{});
    defer turn.deinit();
    // The stand-in reads nothing past the opening until released: a send or
    // a poll that waited on the pipe would never return.
    try turn.host.send(.{ .text = prompt });
    try pollUntil(turn.host, promptQueued);
    // Past what the pipe holds, the prompt waits in the writer.
    try expect(turn.host.stdin_writer.?.pendingBytes() > 64 * 1024);
    try turn.release();
    var ending: Ending = .{};
    try pollToEnd(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    try expect(ending.ok);

    // In the order they were written: the opening, then the whole prompt.
    // The stand-in kept them before it answered, and the turn ends once it
    // has ended.
    const got = try turnFile(&turn.tmp, "got");
    defer testing.allocator.free(got);
    var lines = std.mem.splitScalar(u8, got, '\n');
    try expect(std.mem.indexOf(u8, lines.next().?, "\"method\":\"initialize\"") != null);
    try expect(std.mem.indexOf(u8, lines.next().?, "\"method\":\"initialized\"") != null);
    try expect(std.mem.indexOf(u8, lines.next().?, "\"method\":\"thread/start\"") != null);
    const turn_start = lines.next().?;
    try expect(std.mem.indexOf(u8, turn_start, "\"method\":\"turn/start\"") != null);
    try expect(std.mem.indexOf(u8, turn_start, prompt) != null);
}

test "an exec prompt Codex leaves unread never holds the frame, and reaches it whole" {
    // A folder not trusted runs `codex exec`, whose stdin is the prompt.
    const prompt = try bigPrompt();
    defer testing.allocator.free(prompt);
    var turn = try StandInTurn.open(
        "late-exec-codex",
        "#!/bin/sh\n" ++ sh_gate ++ "\ncat > got\n",
        ps_gate ++ "$text = [Console]::In.ReadToEnd()\r\n" ++ ps_keep,
        .{ .transport = .exec },
    );
    defer turn.deinit();
    // The stand-in reads nothing until released: a send that waited on the
    // pipe would never return.
    try turn.host.send(.{ .text = prompt });
    // Past what the pipe holds, the prompt waits in the writer.
    try expect(turn.host.stdin_writer.?.pendingBytes() > 64 * 1024);
    try turn.release();
    var ending: Ending = .{};
    try pollToEnd(turn.host, &ending);
    try expectEqual(@as(usize, 1), ending.results);
    // The turn ends once the stand-in has, so `got` is whole.
    const got = try turnFile(&turn.tmp, "got");
    defer testing.allocator.free(got);
    try expect(std.mem.indexOf(u8, got, prompt) != null);
}

/// A `result` event as the parser makes one, freed with `codex.freeEvent`.
fn testResult(ok: bool, text: []const u8, session_id: []const u8) !api.Event {
    const text_copy = try testing.allocator.dupe(u8, text);
    errdefer testing.allocator.free(text_copy);
    return .{ .result = .{
        .ok = ok,
        .text = text_copy,
        .num_turns = 1,
        .cost_usd = 0,
        .duration_ms = 17_000,
        .session_id = try testing.allocator.dupe(u8, session_id),
    } };
}

test "an approval request through the hook raises the approval card and waits for the person" {
    // Codex's PermissionRequest hook calls the engine's `approve` tool,
    // which reaches this host: the
    // request becomes the SAME `permission_request` a Claude prompt does, and
    // nothing is answered until the chat pane answers it.
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();

    const id = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"mkdir made-by-codex\"}", "[]");
    defer testing.allocator.free(id);
    try testing.expectError(error.Timeout, host.takeAnswer(testing.allocator, id, no_wait));

    const events = try drain(host);
    defer codex.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 1), events.len);
    const request = events[0].permission_request;
    try expectEqualStrings(id, request.id);
    try expectEqualStrings("Bash", request.tool_name);
    try expectEqualStrings("{\"command\":\"mkdir made-by-codex\"}", request.input_json);

    try host.host().answerPermission(id, .{ .allow = .{} });
    const answer = try host.takeAnswer(testing.allocator, id, no_wait);
    defer testing.allocator.free(answer);
    try expectEqualStrings("{\"behavior\":\"allow\"}", answer);
}

test "a denied hook request carries the person's words back to Codex" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    const id = try host.requestPermission(testing.allocator, "mcp__zigame__destroy", "{\"id\":3}", "[]");
    defer testing.allocator.free(id);
    try host.host().answerPermission(id, .{ .deny = .{ .message = "keep the crate" } });
    const answer = try host.takeAnswer(testing.allocator, id, no_wait);
    defer testing.allocator.free(answer);
    try expectEqualStrings("{\"behavior\":\"deny\",\"message\":\"keep the crate\"}", answer);
    const events = try drain(host);
    defer codex.freeEvents(testing.allocator, events);
}

test "Always allow is the same allow to Codex, and the host keeps no set of its own (the editor's store does, D33)" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    const first = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"ls\"}", "[]");
    defer testing.allocator.free(first);
    try host.host().answerPermission(first, .{ .allow = .{ .persist = true } });
    const first_answer = try host.takeAnswer(testing.allocator, first, no_wait);
    defer testing.allocator.free(first_answer);
    try expectEqualStrings("{\"behavior\":\"allow\"}", first_answer);
    const before = try drain(host);
    codex.freeEvents(testing.allocator, before);

    // The next Bash reaches the card at this level: remembering the answer is
    // the editor session's (`AgentSession.alwaysAllows`, before any card), so
    // a Remove in Settings is honoured on the very next call instead of
    // lingering in a host until the session ends.
    const second = try host.requestPermission(testing.allocator, "Bash", "{\"command\":\"mkdir x\"}", "[]");
    defer testing.allocator.free(second);
    try testing.expectError(error.Timeout, host.takeAnswer(testing.allocator, second, no_wait));
    const after = try drain(host);
    defer codex.freeEvents(testing.allocator, after);
    try expectEqual(@as(usize, 1), after.len);
}

test "the bridge never approves itself" {
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    // The model calling `approve` as a tool would be the agent asking itself.
    const own = try host.requestPermission(testing.allocator, "mcp__zigame__approve", "{}", "[]");
    defer testing.allocator.free(own);
    const own_answer = try host.takeAnswer(testing.allocator, own, no_wait);
    defer testing.allocator.free(own_answer);
    try expect(std.mem.indexOf(u8, own_answer, "\"deny\"") != null);
    const events = try drain(host);
    defer codex.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 0), events.len);
}

test "a question from the ask_person tool reaches the question card, and the person's answer goes back" {
    // Codex has no AskUserQuestion of its own: it asks through the engine's
    // `ask_person`, whose call reaches this host through the bridge. Until
    // 2026-10-15 the host refused it at once ("ask in plain text instead"),
    // so a Codex session could never put a choice in front of the person.
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    const questions = "[{\"question\":\"How long should the game be?\",\"header\":\"Scope\",\"options\":[{\"label\":\"Three short levels\"},{\"label\":\"One level\"}],\"multiSelect\":false}]";
    const id = try host.requestQuestion(testing.allocator, questions);
    defer testing.allocator.free(id);
    // Nothing is answered for the person: the call waits for the card.
    try testing.expectError(error.Timeout, host.takeAnswer(testing.allocator, id, no_wait));
    const events = try drain(host);
    defer codex.freeEvents(testing.allocator, events);
    try expectEqual(@as(usize, 1), events.len);
    try expectEqualStrings(id, events[0].question.id);
    try expectEqualStrings(questions, events[0].question.questions_json);

    // The card's answer, as the chat pane writes it, is handed back as the
    // allow the tool reads (`ask_ops.readReply`), exactly as Claude's host does.
    const answers = "{\"questions\":" ++ questions ++ ",\"answers\":{\"How long should the game be?\":\"One level\"}}";
    try host.host().answerQuestion(id, answers);
    const answer = try host.takeAnswer(testing.allocator, id, no_wait);
    defer testing.allocator.free(answer);
    try expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":" ++ answers ++ "}", answer);
    // And the session says so (`Capabilities.supports_questions`).
    try expect(codex.capabilities.supports_questions);
}

test "Codex lets one call to zigame's MCP server run longer than a question card waits" {
    // Codex's per-server tool timeout is 60 s by default (`tool_timeout_sec`,
    // in 0.155's own config schema): an `ask_person` waiting on its card would
    // fail after a minute while the card still waited its ten.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try codex.CodexHost.buildArgv(arena_state.allocator(), .{
        .provider = .codex,
        .executable = "codex",
        .cwd = "C:/game",
        .mcp_url = "http://127.0.0.1:4141/mcp",
    }, .workspace_write, null, &.{}, null);
    const prefix = "mcp_servers." ++ codex.mcp_server_name ++ ".tool_timeout_sec=";
    var seconds: ?u32 = null;
    for (argv, 0..) |word, index| {
        if (index == 0 or !std.mem.eql(u8, argv[index - 1], "-c")) continue;
        if (std.mem.startsWith(u8, word, prefix)) seconds = try std.fmt.parseInt(u32, word[prefix.len..], 10);
    }
    const timeout = seconds orelse {
        std.debug.print("no -c {s}<seconds> in the argv: Codex keeps its own 60 s\n", .{prefix});
        return error.NoToolTimeout;
    };
    // The question card waits ten minutes for the person.
    try expect(timeout > 10 * 60);
    try expectEqual(@as(u32, 15 * 60), timeout);
}

test "a read-only turn runs in the read-only sandbox whatever the session's is" {
    try expectEqual(codex.Sandbox.read_only, codex.CodexHost.turnSandbox(.workspace_write, .{ .text = "explain", .read_only = true }));
    try expectEqual(codex.Sandbox.workspace_write, codex.CodexHost.turnSandbox(.workspace_write, .{ .text = "fix it" }));
    // Never LOOSER than the session: a read-only session stays read-only.
    try expectEqual(codex.Sandbox.read_only, codex.CodexHost.turnSandbox(.read_only, .{ .text = "fix it" }));
    try expect(codex.capabilities.read_only_turns);
}

test "Codex has no plan step, so it declares none and refuses a plan turn" {
    // `codex exec` has no plan mode and no tool that asks to leave one: there
    // would be no plan to put in front of the person.
    try expect(!codex.capabilities.plan_turns);
    const host = try codex.CodexHost.create(testing.allocator, .{});
    defer host.destroy();
    try testing.expectError(error.PlanUnsupported, host.host().send(.{ .text = "plan it", .plan = true }));
}

// ─── The auto-compact limit ───────────────────────────────────────────
//
// `model_auto_compact_token_limit` measured against the real Codex 0.155 with
// a scripted model reporting its usage:
// a limit below the usage compacts before the next request, one above it does
// not, and a limit above the model's own is clamped to it.

/// The `-c` value after which `key=` starts, or null.
fn overrideValue(argv: []const []const u8, key: []const u8) ?[]const u8 {
    for (argv, 0..) |arg, index| {
        if (index == 0 or !std.mem.eql(u8, argv[index - 1], "-c")) continue;
        if (std.mem.startsWith(u8, arg, key) and arg.len > key.len and arg[key.len] == '=') return arg[key.len + 1 ..];
    }
    return null;
}

test "a turn asks Codex to compact at the editor's limit, as a per-invocation override" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try codex.CodexHost.buildTurnArgv(arena_state.allocator(), .{
        .provider = .codex,
        .executable = "C:/codex.exe",
        .cwd = "D:/proj",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .permission_mode = .default,
    }, .workspace_write, null, &.{}, null, 300_000);
    try expectEqualStrings("300000", overrideValue(argv, codex.auto_compact_key) orelse return error.NoLimit);
    // Still the stdin prompt last, and the project still the root.
    try expectEqualStrings("-", argv[argv.len - 1]);
    try expect(indexOfArg(argv, "-C") != null);
}

test "Auto passes Codex no compaction limit at all" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), null);
    try expect(overrideValue(argv, codex.auto_compact_key) == null);
    for (argv) |arg| try expect(std.mem.indexOf(u8, arg, codex.auto_compact_key) == null);
}

test "configSetsCompactLimit reads only a top-level key of the person's config.toml" {
    try expect(codex.configSetsCompactLimit("model = \"gpt-5.5\"\nmodel_auto_compact_token_limit = 500000\n"));
    try expect(codex.configSetsCompactLimit("  model_auto_compact_token_limit=180000\r\n[mcp_servers.x]\n"));
    try expect(codex.configSetsCompactLimit("\"model_auto_compact_token_limit\" = 200000\n"));
    // A comment, a longer key, or the key inside a table (a profile) is not theirs for every run.
    try expect(!codex.configSetsCompactLimit("# model_auto_compact_token_limit = 500000\n"));
    try expect(!codex.configSetsCompactLimit("model_auto_compact_token_limit_scale = 2\n"));
    try expect(!codex.configSetsCompactLimit("[profiles.fast]\nmodel_auto_compact_token_limit = 100000\n"));
    try expect(!codex.configSetsCompactLimit(""));
}

test "a limit in the person's own config.toml is kept; a project run without their config gets the editor's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "theirs.toml", .data = "model_auto_compact_token_limit = 500000\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain.toml", .data = "model = \"gpt-5.5\"\n" });
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try tmp.dir.realPath(testing.io, &cwd_buffer)];
    var theirs_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const theirs = theirs_buffer[0..try tmp.dir.realPathFile(testing.io, "theirs.toml", &theirs_buffer)];
    var plain_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plain = plain_buffer[0..try tmp.dir.realPathFile(testing.io, "plain.toml", &plain_buffer)];

    const kept = try codex.CodexHost.create(testing.allocator, .{ .auto_compact_tokens = 300_000, .user_config_path = theirs });
    defer kept.destroy();
    try kept.host().spawn(.{ .provider = .codex, .executable = "C:/codex.exe", .cwd = cwd, .mcp_url = "http://127.0.0.1:1/mcp" });
    try expectEqual(@as(?u32, null), kept.config.?.auto_compact_tokens);
    // An untrusted folder runs with --ignore-user-config: theirs is not read, so the editor's applies.
    try kept.host().spawn(.{ .provider = .codex, .executable = "C:/codex.exe", .cwd = cwd, .mcp_url = "http://127.0.0.1:1/mcp", .project_settings = false });
    try expectEqual(@as(?u32, 300_000), kept.config.?.auto_compact_tokens);

    const plain_host = try codex.CodexHost.create(testing.allocator, .{ .auto_compact_tokens = 300_000, .user_config_path = plain });
    defer plain_host.destroy();
    try plain_host.host().spawn(.{ .provider = .codex, .executable = "C:/codex.exe", .cwd = cwd, .mcp_url = "http://127.0.0.1:1/mcp" });
    try expectEqual(@as(?u32, 300_000), plain_host.config.?.auto_compact_tokens);
}

test "the person's Codex config: CODEX_HOME, else .codex in their home" {
    var environ = std.process.Environ.Map.init(testing.allocator);
    defer environ.deinit();
    try expect((try codex.userConfigPath(testing.allocator, &environ)) == null);
    try environ.put(if (@import("builtin").os.tag == .windows) "USERPROFILE" else "HOME", "/home/person");
    const in_home = (try codex.userConfigPath(testing.allocator, &environ)).?;
    defer testing.allocator.free(in_home);
    const expected_home = try std.fs.path.join(testing.allocator, &.{ "/home/person", ".codex", "config.toml" });
    defer testing.allocator.free(expected_home);
    try expectEqualStrings(expected_home, in_home);
    try environ.put("CODEX_HOME", "/elsewhere/codex");
    const configured = (try codex.userConfigPath(testing.allocator, &environ)).?;
    defer testing.allocator.free(configured);
    const expected_configured = try std.fs.path.join(testing.allocator, &.{ "/elsewhere/codex", "config.toml" });
    defer testing.allocator.free(expected_configured);
    try expectEqualStrings(expected_configured, configured);
}

// ─── A lane's own Codex session ──

test "a lane session's token is in Codex's environment, and its command line names only the variable" {
    const token = "4f2a9c1e0b7d4a6f8e3c2b1a0d9e8f7a4f2a9c1e0b7d4a6f8e3c2b1a0d9e8f7a";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const extra = try codex.CodexHost.turnExtraArgs(arena, &.{"--dev"}, token);
    const argv = try codex.CodexHost.buildArgv(arena, .{
        .provider = .codex,
        .executable = "C:/codex.exe",
        .cwd = "D:/proj/.claude/worktrees/red",
        .mcp_url = "http://127.0.0.1:51800/mcp",
    }, .workspace_write, null, extra, null);
    const bearer = indexOfArg(argv, "mcp_servers.zigame.bearer_token_env_var=\"" ++ codex.lane_token_variable ++ "\"").?;
    try expectEqualStrings("-c", argv[bearer - 1]);
    for (argv) |arg| try expect(std.mem.indexOf(u8, arg, token) == null);
    // Still the one zigame server, and the prompt still comes last.
    try expect(indexOfArg(argv, "mcp_servers.zigame.url=\"http://127.0.0.1:51800/mcp\"") != null);
    try expectEqualStrings("-", argv[argv.len - 1]);

    var environ = try codex.CodexHost.turnEnviron(testing.allocator, null, token);
    defer environ.deinit();
    try expectEqualStrings(token, environ.map.get(codex.lane_token_variable).?);

    // The main session: neither.
    const plain = try codex.CodexHost.turnExtraArgs(arena, &.{"--dev"}, null);
    try expectEqual(@as(usize, 1), plain.len);
    var main_environ = try codex.CodexHost.turnEnviron(testing.allocator, null, null);
    defer main_environ.deinit();
    try expect(main_environ.map.get(codex.lane_token_variable) == null);
}

test "the lane guide tells the main Codex agent how to start lanes and hear from them, that its own subagents are not lanes, and stays short" {
    try expect(std.mem.indexOf(u8, codex.lane_guide, "`lane_agent`") != null);
    try expect(std.mem.indexOf(u8, codex.lane_guide, "`lane_wait`") != null);
    try expect(std.mem.indexOf(u8, codex.lane_guide, "spawn_agent's agents share your copy: they are not lanes") != null);
    // The person names a lane as the view's Ask about this copy does.
    try expect(std.mem.indexOf(u8, codex.lane_guide, "`@<name>` in the person's message means that lane") != null);
    // The full pass goes to lanes part by part, once the look is approved, and each comes back.
    for ([_][]const u8{ "look approved", "layout, scenery and props, sound and music, menus and screens", "at once", "Say what runs where", "`merge_lane`" }) |needle| {
        if (std.mem.indexOf(u8, codex.lane_guide, needle) != null) continue;
        std.debug.print("the lane guide does not say \"{s}\":\n{s}\n", .{ needle, codex.lane_guide });
        return error.LanesNotTaught;
    }
    try expect(codex.lane_guide.len <= codex.lane_guide_budget_bytes);
}

test "a chosen effort is passed as Codex's model_reasoning_effort, and none leaves its own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const config: api.SpawnConfig = .{
        .provider = .codex,
        .executable = "codex",
        .cwd = "/p",
        .mcp_url = "http://127.0.0.1:1/mcp",
        .model = "gpt-6-astra",
        .effort = "high",
    };
    const argv = try codex.CodexHost.buildArgv(arena_state.allocator(), config, .workspace_write, null, &.{}, null);
    var found = false;
    for (argv, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "model_reasoning_effort=\"high\"")) {
            try expectEqualStrings("-c", argv[index - 1]);
            found = true;
        }
    }
    try expect(found);

    var plain = config;
    plain.effort = null;
    const none = try codex.CodexHost.buildArgv(arena_state.allocator(), plain, .workspace_write, null, &.{}, null);
    for (none) |arg| try expect(std.mem.indexOf(u8, arg, "model_reasoning_effort") == null);
}

test "a secret that comes in two pieces of a reasoning summary is hidden in the whole of it" {
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    var parsed = try Parsed.run(
        \\{"method":"item/reasoning/summaryTextDelta","params":{"threadId":"m","turnId":"t","itemId":"r1","summaryIndex":0,"delta":"The key is made-up"}}
        \\{"method":"item/reasoning/summaryTextDelta","params":{"threadId":"m","turnId":"t","itemId":"r1","summaryIndex":0,"delta":"-token."}}
    );
    defer parsed.deinit();
    try expectEqualStrings("The key is *************.", parsed.items()[parsed.items().len - 1].thinking.text);
}
