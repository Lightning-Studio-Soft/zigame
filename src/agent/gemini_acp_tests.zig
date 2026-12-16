//! `gemini_acp`: the Agent Client Protocol as Gemini CLI 0.73.0 speaks it.
//!
//! The fixtures are the stdout of the published package, run whole on this
//! machine against a scripted model with no network and no account
//! (`tools/agent/gemini_fake_model.mjs`); only the project and home paths were
//! replaced. Line 1 of each answers `initialize`, line 2 opens the session.
const std = @import("std");
const acp = @import("gemini_acp.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// The tool call of the permission request in `fixture`.
fn askedCall(arena: std.mem.Allocator, fixture: []const u8) !acp.Call {
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    while (lines.next()) |line| switch (try acp.parse(arena, line)) {
        .request => |request| {
            try expectEqualStrings("session/request_permission", request.method);
            return (try acp.readCall(arena, acp.getObject(request.params, "toolCall").?, "/work/project")).?;
        },
        else => {},
    };
    return error.NothingAsked;
}

fn callFrom(arena: std.mem.Allocator, json: []const u8) !acp.Call {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    return (try acp.readCall(arena, value.object, "/work/project")).?;
}

test "captured: a shell call is the whole command line, under the name every card knows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const call = try askedCall(arena_state.allocator(), @embedFile("fixtures/gemini_shell.jsonl"));
    try expectEqualStrings("Bash", call.name);
    try expect(!call.unreadable);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), call.input_json, .{});
    try expectEqualStrings("mkdir made-by-gemini", input.object.get("command").?.string);
    try expect(std.mem.indexOf(u8, call.input_json, "Make a folder") != null);
}

test "captured: an engine tool is named as the editor names it, with the arguments the card shows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const call = try askedCall(arena_state.allocator(), @embedFile("fixtures/gemini_spawn.jsonl"));
    try expectEqualStrings("zigame__spawn", call.name);
    try expect(!call.unreadable);
    try expect(std.mem.indexOf(u8, call.input_json, "name: Cube, position: [0, 1, 2]") != null);
}

test "captured: a written file is the path and its new text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const call = try askedCall(arena_state.allocator(), @embedFile("fixtures/gemini_write.jsonl"));
    try expectEqualStrings("Write", call.name);
    try expect(!call.unreadable);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), call.input_json, .{});
    try expect(std.mem.startsWith(u8, input.object.get("file_path").?.string, "/work/project/"));
    try expect(input.object.get("content").?.string.len > 0);
}

test "captured: a replacement is only the part that changes, not the whole file twice" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const call = try askedCall(arena_state.allocator(), @embedFile("fixtures/gemini_replace.jsonl"));
    try expectEqualStrings("Edit", call.name);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), call.input_json, .{});
    try expect(std.mem.indexOf(u8, input.object.get("old_string").?.string, "scratch") != null);
    try expect(std.mem.indexOf(u8, input.object.get("new_string").?.string, "finished") != null);
}

test "a command that starts with a tool's name is shown whole, not taken for a call without arguments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = try callFrom(arena,
        \\{"toolCallId":"mcp_zigame_run_lua__1","title":"run_lua_and_delete()","content":[]}
    );
    try expectEqualStrings("zigame__run_lua", call.name);
    try expect(std.mem.indexOf(u8, call.input_json, "run_lua_and_delete()") != null);
    const bare = try callFrom(arena,
        \\{"toolCallId":"mcp_zigame_undo__1","title":"undo (zigame MCP Server)","content":[]}
    );
    try expectEqualStrings("{}", bare.input_json);
}

test "a call the CLI cut short is marked unreadable, so nobody is asked to allow what they cannot see" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cut = try callFrom(arena,
        \\{"toolCallId":"mcp_zigame_run_lua__1","title":"print(1)","content":[{"type":"content","content":{"type":"text","text":"[Payload omitted due to length: 900 characters]"}}]}
    );
    try expect(cut.unreadable);
    const no_diff = try callFrom(arena,
        \\{"toolCallId":"write_file__1","title":"Writing to notes.txt","content":[],"locations":[{"path":"/work/project/notes.txt"}]}
    );
    try expect(no_diff.unreadable);
    const no_command = try callFrom(arena,
        \\{"toolCallId":"run_shell_command__1","title":"","content":[]}
    );
    try expect(no_command.unreadable);
}

test "a call without an id the CLI builds is not a call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "{\"title\":\"x\"}", "{\"toolCallId\":\"plain\"}", "{\"toolCallId\":\"__1\"}", "{\"toolCallId\":7}" }) |json| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        try expectEqual(@as(?acp.Call, null), try acp.readCall(arena, value.object, "/work/project"));
    }
}

test "every line of a real session is one of the protocol's four kinds" {
    const fixtures = [_][]const u8{
        @embedFile("fixtures/gemini_plain.jsonl"),     @embedFile("fixtures/gemini_shell.jsonl"),
        @embedFile("fixtures/gemini_loaded.jsonl"),    @embedFile("fixtures/gemini_noauth.jsonl"),
        @embedFile("fixtures/gemini_readonly.jsonl"),  @embedFile("fixtures/gemini_cancelled.jsonl"),
        @embedFile("fixtures/gemini_ratelimit.jsonl"),
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (fixtures) |fixture| {
        var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
        while (lines.next()) |line| _ = try acp.parse(arena_state.allocator(), line);
    }
}

test "a hostile line is refused, not followed: nesting, a bare value, an id that is not one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try std.mem.concat(arena, u8, &.{ "{\"id\":1,\"result\":", try repeated(arena, '[', 100_000) });
    for ([_][]const u8{ "", "42", "[]", "not json", "{\"id\":1", deep }) |line| {
        try testing.expectError(error.InvalidJson, acp.parse(arena, line));
    }
}

fn repeated(arena: std.mem.Allocator, byte: u8, count: usize) ![]u8 {
    const bytes = try arena.alloc(u8, count);
    @memset(bytes, byte);
    return bytes;
}

test "captured: a retry note is read for what went wrong and how often it was tried" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines = std.mem.tokenizeScalar(u8, @embedFile("fixtures/gemini_ratelimit.jsonl"), '\n');
    var retries: usize = 0;
    while (lines.next()) |line| switch (try acp.parse(arena, line)) {
        .notification => |note| {
            const update = acp.getObject(note.params, "update") orelse continue;
            const content = acp.getObject(update, "content") orelse continue;
            const retry = acp.readRetry(arena, acp.getString(content, "text") orelse continue) orelse continue;
            retries += 1;
            try expectEqual(@as(u32, @intCast(retries)), retry.attempt);
            try expectEqual(@as(u32, 10), retry.max);
            try expect(std.mem.indexOf(u8, retry.reason, "quota") != null);
            try expect(std.mem.indexOfScalar(u8, retry.reason, '{') == null);
        },
        else => {},
    };
    try expectEqual(@as(usize, 2), retries);
    try expectEqual(@as(?acp.Retry, null), acp.readRetry(arena, "**Retry**\nI will try again."));
}

test "a prompt keeps every byte of the person's words, and pictures go beside them" {
    const line = try acp.promptLine(testing.allocator, 5, "s\"1", "say \"hi\"\n\\o/", &.{.{ .mime_type = "image/png", .data = "AAAA" }});
    defer testing.allocator.free(line);
    try expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try expectEqual(@as(u8, '\n'), line[line.len - 1]);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
    const params = parsed.value.object.get("params").?.object;
    try expectEqualStrings("s\"1", params.get("sessionId").?.string);
    const blocks = params.get("prompt").?.array.items;
    try expectEqualStrings("say \"hi\"\n\\o/", blocks[0].object.get("text").?.string);
    try expectEqualStrings("image", blocks[1].object.get("type").?.string);
    try expectEqualStrings("AAAA", blocks[1].object.get("data").?.string);
}

test "a permission answer is allow once or cancelled, never an allow for the rest of the session" {
    const allow = try acp.permissionReplyLine(testing.allocator, "\"a-7\"", true);
    defer testing.allocator.free(allow);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"a-7\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"proceed_once\"}}}\n", allow);
    const refuse = try acp.permissionReplyLine(testing.allocator, "0", false);
    defer testing.allocator.free(refuse);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n", refuse);
}

test "the session gets the engine as its one MCP server" {
    const line = try acp.newSessionLine(testing.allocator, 2, "/work/project", "http://127.0.0.1:51800/mcp");
    defer testing.allocator.free(line);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
    const params = parsed.value.object.get("params").?.object;
    try expectEqualStrings("/work/project", params.get("cwd").?.string);
    const servers = params.get("mcpServers").?.array.items;
    try expectEqual(@as(usize, 1), servers.len);
    try expectEqualStrings("zigame", servers[0].object.get("name").?.string);
    try expectEqualStrings("http", servers[0].object.get("type").?.string);
    try expectEqualStrings("http://127.0.0.1:51800/mcp", servers[0].object.get("url").?.string);
}
