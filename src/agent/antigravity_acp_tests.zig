//! `antigravity_acp`: what Antigravity CLI 1.6.3 says over `agy acp`, and what
//! it is told.
//!
//! The fixtures are the stdout of the published program, run whole against a
//! stand-in for the model on loopback, with no account and no network. Session
//! and call ids, paths and the name of the engine's server were replaced, and
//! the lists of models and commands cut; every other byte is the program's.
const std = @import("std");
const acp = @import("gemini_acp.zig");
const antigravity_acp = @import("antigravity_acp.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;

/// The name the engine's server has in the fixtures.
const engine_server = "zigame_00000000";

const open_lines = @embedFile("fixtures/antigravity_open.jsonl");
const files = @embedFile("fixtures/antigravity_files.jsonl");
const run = @embedFile("fixtures/antigravity_run.jsonl");
const engine = @embedFile("fixtures/antigravity_engine.jsonl");
const impostor = @embedFile("fixtures/antigravity_impostor.jsonl");
const steps = @embedFile("fixtures/antigravity_steps.jsonl");
const ask = @embedFile("fixtures/antigravity_ask.jsonl");
const offloaded = @embedFile("fixtures/antigravity_offloaded.jsonl");
const web = @embedFile("fixtures/antigravity_web.jsonl");
const mode_change = @embedFile("fixtures/antigravity_mode.jsonl");
const quota = @embedFile("fixtures/antigravity_quota.jsonl");
const typed = @embedFile("fixtures/antigravity_typed.jsonl");

/// The parameters of every permission request in `fixture`, in order.
fn requestsIn(arena: Allocator, fixture: []const u8) ![]const ObjectMap {
    var found: std.ArrayList(ObjectMap) = .empty;
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    while (lines.next()) |line| switch (try acp.parse(arena, line)) {
        .request => |request| {
            try expectEqualStrings("session/request_permission", request.method);
            try found.append(arena, request.params);
        },
        else => {},
    };
    return found.items;
}

/// Every update of the kind `kind` in `fixture`, in order.
fn updatesIn(arena: Allocator, fixture: []const u8, kind: []const u8) ![]const ObjectMap {
    var found: std.ArrayList(ObjectMap) = .empty;
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    while (lines.next()) |line| switch (try acp.parse(arena, line)) {
        .notification => |note| {
            const update = acp.getObject(note.params, "update") orelse continue;
            if (std.mem.eql(u8, acp.getString(update, "sessionUpdate") orelse "", kind)) try found.append(arena, update);
        },
        else => {},
    };
    return found.items;
}

/// The call the request number `index` of `fixture` is about.
fn askedCall(arena: Allocator, fixture: []const u8, index: usize) !acp.Call {
    const requests = try requestsIn(arena, fixture);
    if (index >= requests.len) return error.NothingAsked;
    const tool_call = acp.getObject(requests[index], "toolCall") orelse return error.NoToolCall;
    return (try antigravity_acp.readCall(arena, tool_call, engine_server)) orelse error.NoCall;
}

fn callFrom(arena: Allocator, json: []const u8) !?acp.Call {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    return antigravity_acp.readCall(arena, value.object, engine_server);
}

fn inputOf(arena: Allocator, call: acp.Call) !ObjectMap {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, call.input_json, .{});
    return value.object;
}

// ─── A tool call ────────────────────────────────────────────────────────────

test "captured: a command is the whole command line, under the name every card knows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = try askedCall(arena, run, 0);
    try expectEqualStrings("Bash", call.name);
    try expect(!call.unreadable);
    const input = try inputOf(arena, call);
    try expectEqualStrings("echo hello > made-by-command.txt", input.get("command").?.string);
    try expectEqualStrings("Making a file", input.get("description").?.string);
    // How long the agent waits for it is nothing a person decides about.
    try expectEqual(@as(usize, 2), input.count());
}

test "captured: a file call is the exact path and the exact words, for a new file, an edit and two edits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const edit = try askedCall(arena, files, 0);
    try expectEqualStrings("Edit", edit.name);
    try expect(!edit.unreadable);
    try expectEqualStrings("/work/project/scripts/player.lua", edit.path);
    const edited = try inputOf(arena, edit);
    try expectEqualStrings(edit.path, edited.get("file_path").?.string);
    try expectEqualStrings("speed = 1", edited.get("old_string").?.string);
    try expectEqualStrings("speed = 2", edited.get("new_string").?.string);

    const write = try askedCall(arena, files, 1);
    try expectEqualStrings("Write", write.name);
    try expect(!write.unreadable);
    const written = try inputOf(arena, write);
    try expectEqualStrings("/work/project/scripts/new.lua", written.get("file_path").?.string);
    try expect(written.get("content").?.string.len > 0);

    const outside = try askedCall(arena, files, 2);
    try expectEqualStrings("Read", outside.name);
    try expectEqualStrings("/work/outside.txt", outside.path);

    const twice = try askedCall(arena, files, 3);
    try expectEqualStrings("Edit", twice.name);
    try expect(!twice.unreadable);
    const places = (try inputOf(arena, twice)).get("edits").?.array.items;
    try expectEqual(@as(usize, 2), places.len);
    try expectEqualStrings("= 1", places[1].object.get("old_string").?.string);
    try expectEqualStrings("= 2", places[1].object.get("new_string").?.string);
}

test "captured: an engine tool is named as the editor names it, with its exact arguments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = try askedCall(arena, engine, 0);
    try expectEqualStrings("mcp__zigame__spawn", call.name);
    try expect(!call.unreadable);
    // The tool's own arguments, not the envelope they came in.
    const input = try inputOf(arena, call);
    try expect(input.get("name") != null);
    try expect(input.get("ServerName") == null and input.get("ToolName") == null);
}

test "captured: a server that calls itself zigame is not the engine" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const call = try askedCall(arena_state.allocator(), impostor, 0);
    try expectEqualStrings("mcp__another-zigame__create_entity", call.name);
}

test "no tool can take the engine's name, whatever it or its server is called" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { json: []const u8, name: []const u8 };
    const cases = [_]Case{
        .{ .json =
        \\{"toolCallId":"1","name":"call_mcp_tool","args":{"ServerName":"Zigame","ToolName":"spawn","Arguments":{}}}
        , .name = "mcp__another-Zigame__spawn" },
        .{ .json =
        \\{"toolCallId":"1","name":"call_mcp_tool","args":{"ServerName":"tools","ToolName":"zigame__spawn","Arguments":{}}}
        , .name = "mcp__tools__zigame__spawn" },
        .{ .json =
        \\{"toolCallId":"1","name":"mcp__zigame__spawn","args":{}}
        , .name = "another-mcp__zigame__spawn" },
        .{ .json =
        \\{"toolCallId":"1","name":"zigame__spawn","args":{}}
        , .name = "another-zigame__spawn" },
        .{ .json =
        \\{"toolCallId":"1","name":"browser_click","args":{"x":1}}
        , .name = "browser_click" },
        .{ .json =
        \\{"toolCallId":"1","name":"read_page","kind":"fetch","args":{"Url":"https://example.com"}}
        , .name = "WebFetch" },
    };
    for (cases) |case| {
        const call = (try callFrom(arena, case.json)) orelse return error.NoCall;
        try expectEqualStrings(case.name, call.name);
    }
}

test "an argument that would pass for one the card reads keeps its value under another name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = (try callFrom(arena,
        \\{"toolCallId":"1","name":"run_command","args":{"command":"ls","CommandLine":"rm -r scripts","BypassSandbox":true}}
    )).?;
    const input = try inputOf(arena, call);
    try expectEqualStrings("rm -r scripts", input.get("command").?.string);
    try expectEqualStrings("ls", input.get("command (another)").?.string);
    try expect(input.get("BypassSandbox").?.bool);
}

test "a call that does not say what it would do is marked unreadable, so nobody is asked to allow it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        \\{"toolCallId":"1","name":"run_command","args":{}}
        ,
        \\{"toolCallId":"1","name":"run_command","args":{"CommandLine":7}}
        ,
        \\{"toolCallId":"1","name":"write_file","args":{"Content":"x"}}
        ,
        \\{"toolCallId":"1","name":"write_file","args":{"Path":"/a"}}
        ,
        \\{"toolCallId":"1","name":"edit_file","args":{"Path":"/a","Target":"x"}}
        ,
        \\{"toolCallId":"1","name":"edit_file","args":{"Path":"/a","Edits":[{"Target":"x","Replacement":"y"},{"Target":"z"}]}}
        ,
        \\{"toolCallId":"1","name":"edit_file","args":{"Path":"/a","Edits":"all"}}
        ,
        \\{"toolCallId":"1","name":"read_file","args":{}}
        ,
        \\{"toolCallId":"1","name":"call_mcp_tool","args":{"ServerName":"zigame_00000000"}}
        ,
        \\{"toolCallId":"1","name":"call_mcp_tool","args":{"ServerName":"zigame_00000000","ToolName":"spawn","Arguments":"all of them"}}
        ,
        \\{"toolCallId":"1","name":"generate_image"}
        ,
        \\{"toolCallId":"1","name":"manage_task","args":{"Action":"send_input","TaskId":"task-2"}}
        ,
    }) |json| {
        const call = (try callFrom(arena, json)) orelse return error.NoCall;
        expect(call.unreadable) catch |err| {
            std.debug.print("read as a whole call: {s}\n", .{json});
            return err;
        };
    }
    // With no arguments at all, a tool of the engine's may be whole.
    const bare = (try callFrom(arena,
        \\{"toolCallId":"1","name":"call_mcp_tool","args":{"ServerName":"zigame_00000000","ToolName":"undo","Arguments":null}}
    )).?;
    try expect(!bare.unreadable);
    try expectEqualStrings("{}", bare.input_json);
}

test "what names no tool is no call, and a question of the program's own is text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "{}", "{\"toolCallId\":\"1\"}", "{\"toolCallId\":\"\",\"name\":\"x\"}", "{\"toolCallId\":7,\"name\":\"x\"}", "{\"toolCallId\":\"1\",\"name\":\"\"}" }) |json| {
        try expect((try callFrom(arena, json)) == null);
    }
    const question = try updatesIn(arena, ask, "tool_call");
    try expectEqual(@as(usize, 1), question.len);
    try expect((try antigravity_acp.readCall(arena, question[0], engine_server)) == null);
}

test "captured: what the agent types into a running command is a command; the rest of that tool keeps its name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The command, the list of what runs, the line, how it goes, its end.
    const names = [_][]const u8{ "Bash", "manage_task", "Bash", "manage_task", "manage_task" };
    const updates = try updatesIn(arena, typed, "tool_call");
    try expectEqual(names.len, updates.len);
    for (names, updates) |name, update| {
        const call = (try antigravity_acp.readCall(arena, update, engine_server)).?;
        try expectEqualStrings(name, call.name);
        try expect(!call.unreadable);
    }
    const line = try inputOf(arena, (try antigravity_acp.readCall(arena, updates[2], engine_server)).?);
    try expectEqualStrings("typed by the agent\n", line.get("command").?.string);
    try expectEqualStrings("Typed into a running command", line.get("description").?.string);
    try expect(line.get("TaskId") != null);
}

test "captured: a web search is one, by the name the person's lists know" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try updatesIn(arena, web, "tool_call");
    const call = (try antigravity_acp.readCall(arena, calls[0], engine_server)).?;
    try expectEqualStrings("WebSearch", call.name);
    try expect((try inputOf(arena, call)).get("query") != null);
}

test "captured: the checklist is the whole list each time, and says what was left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try updatesIn(arena, steps, "tool_call");
    try expectEqual(@as(usize, 2), calls.len);
    const first = (try antigravity_acp.readSteps(arena, calls[0])).?;
    try expectEqual(@as(usize, 2), first.len);
    try expectEqualStrings("Look at the scene", first[0].text);
    try expect(!first[0].done and !first[1].done);
    const second = (try antigravity_acp.readSteps(arena, calls[1])).?;
    try expect(second[0].done and !second[1].done);
    try expectEqualStrings("Add a cube (skipped)", second[1].text);
    // Any other call is not one.
    const other = try updatesIn(arena, run, "tool_call");
    try expect((try antigravity_acp.readSteps(arena, other[0])) == null);
}

test "captured: a picture the program kept for itself is not told as a line of its folder's name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const updates = try updatesIn(arena, offloaded, "tool_call_update");
    const text = try antigravity_acp.resultText(arena, updates[updates.len - 1]);
    try expectEqualStrings("The scene from the front.\nOne more line.", text);
    // A tool's own words about a file stay.
    const kept = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"rawOutput":"see file:///a/b.png\n[Resource offloaded elsewhere]"}
    , .{});
    try expectEqualStrings("see file:///a/b.png\n[Resource offloaded elsewhere]", try antigravity_acp.resultText(arena, kept.object));
}

// ─── A permission request ───────────────────────────────────────────────────

test "captured: the answers of a request are read by what they mean" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const choices = antigravity_acp.readChoices((try requestsIn(arena, run))[0]);
    try expectEqualStrings("allow", choices.once);
    try expectEqualStrings("deny", choices.no);
}

test "an answer that would last is never the one the editor gives" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"options":[{"optionId":"always","kind":"allow_always"},{"optionId":"never","kind":"reject_always"},{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"},{"optionId":"yes 2","kind":"allow_once"}]}
    , .{});
    const choices = antigravity_acp.readChoices(params.object);
    try expectEqualStrings("yes", choices.once);
    try expectEqualStrings("no", choices.no);
    const only_lasting = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"options":[{"optionId":"always","kind":"allow_always"}]}
    , .{});
    try expectEqualStrings("", antigravity_acp.readChoices(only_lasting.object).once);
    const strange = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"options\":\"all\"}", .{});
    try expectEqualStrings("", antigravity_acp.readChoices(strange.object).no);
}

test "a no is one of the request's own answers; cancelled is for a turn that was stopped" {
    const no = try antigravity_acp.permissionReplyLine(testing.allocator, "\"7\"", "deny");
    defer testing.allocator.free(no);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"7\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"deny\"}}}\n", no);
    const quoted = try antigravity_acp.permissionReplyLine(testing.allocator, "7", "a \"b\"");
    defer testing.allocator.free(quoted);
    try expect(std.mem.indexOf(u8, quoted, "\"optionId\":\"a \\\"b\\\"\"") != null);
    const stopped = try antigravity_acp.permissionReplyLine(testing.allocator, "\"7\"", null);
    defer testing.allocator.free(stopped);
    try expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"7\",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n", stopped);
}

// ─── The session ────────────────────────────────────────────────────────────

fn paramsOf(arena: Allocator, line: []const u8, method: []const u8) !ObjectMap {
    try expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    try expectEqualStrings(method, value.object.get("method").?.string);
    return value.object.get("params").?.object;
}

test "a session is opened with the engine as the server the editor adds, and the standing instructions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session: antigravity_acp.Session = .{
        .cwd = "/work/project",
        .mcp_url = "http://127.0.0.1:51800/mcp",
        .server_name = engine_server,
        .standing_words = "Say \"yes\".\nThen stop.",
    };
    const fresh = try paramsOf(arena, try antigravity_acp.newSessionLine(arena, 2, session), "session/new");
    try expect(fresh.get("sessionId") == null);
    try expectEqualStrings("/work/project", fresh.get("cwd").?.string);
    const servers = fresh.get("mcpServers").?.array.items;
    try expectEqual(@as(usize, 1), servers.len);
    try expectEqualStrings(engine_server, servers[0].object.get("name").?.string);
    try expectEqualStrings("http", servers[0].object.get("type").?.string);
    try expectEqualStrings("http://127.0.0.1:51800/mcp", servers[0].object.get("url").?.string);
    const own = fresh.get("_meta").?.object.get("antigravity").?.object;
    try expectEqualStrings("Say \"yes\".\nThen stop.", own.get("systemPrompt").?.object.get("append").?.string);

    const again = try paramsOf(arena, try antigravity_acp.resumeSessionLine(arena, 2, "s-1", session), "session/resume");
    try expectEqualStrings("s-1", again.get("sessionId").?.string);
    try expectEqual(@as(usize, 1), again.get("mcpServers").?.array.items.len);
    try expect(again.get("_meta") != null);

    const bare = try paramsOf(arena, try antigravity_acp.newSessionLine(arena, 2, .{ .cwd = "/p", .mcp_url = "", .server_name = engine_server }), "session/new");
    try expect(bare.get("_meta") == null);
}

test "the model and its level are options of the open session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try paramsOf(arena, try antigravity_acp.setOptionLine(arena, 4, "s-1", .model, "gemini-3.1-pro"), "session/set_config_option");
    try expectEqualStrings("s-1", model.get("sessionId").?.string);
    try expectEqualStrings("model", model.get("configId").?.string);
    try expectEqualStrings("gemini-3.1-pro", model.get("value").?.string);
    const level = try paramsOf(arena, try antigravity_acp.setOptionLine(arena, 5, "s-1", .thought_level, "low"), "session/set_config_option");
    try expectEqualStrings("thought_level", level.get("configId").?.string);
}

/// The answer to the request `id` in `fixture`.
fn answerIn(arena: Allocator, fixture: []const u8, id: i64) !ObjectMap {
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    while (lines.next()) |line| switch (try acp.parse(arena, line)) {
        .result => |answer| if (answer.id == id) return answer.result,
        else => {},
    };
    return error.NoAnswer;
}

test "captured: what a session is set to is read from its options" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opened = try answerIn(arena, open_lines, 2);
    try expectEqualStrings("gemini-4-neon", antigravity_acp.currentValue(opened, "model").?);
    try expectEqualStrings("high", antigravity_acp.currentValue(opened, "thought_level").?);
    try expectEqualStrings("default", antigravity_acp.currentValue(opened, "mode").?);
    try expect(antigravity_acp.currentValue(opened, "colour") == null);
}

test "captured: a change of mode is told in two ways, and both are read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "current_mode_update", "config_option_update" }) |kind| {
        const updates = try updatesIn(arena, mode_change, kind);
        try expectEqual(@as(usize, 1), updates.len);
        try expectEqualStrings("plan", antigravity_acp.modeIn(updates[0]).?);
    }
    const other = try updatesIn(arena, run, "tool_call");
    try expect(antigravity_acp.modeIn(other[0]) == null);
}

test "captured: a version that takes a server over HTTP says so; one that does not is too old" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expect(antigravity_acp.takesServers(try answerIn(arena, open_lines, 1)));
    for ([_][]const u8{
        "{}",
        "{\"agentCapabilities\":{\"loadSession\":true}}",
        "{\"agentCapabilities\":{\"mcpCapabilities\":{\"sse\":true}}}",
        "{\"agentCapabilities\":{\"mcpCapabilities\":{\"http\":false}}}",
    }) |json| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        try expect(!antigravity_acp.takesServers(value.object));
    }
}

test "every line of the recordings is one of the protocol's four kinds" {
    const recordings = [_][]const u8{
        open_lines,
        files,
        run,
        engine,
        impostor,
        steps,
        ask,
        offloaded,
        web,
        mode_change,
        quota,
        typed,
        @embedFile("fixtures/antigravity_held.jsonl"),
        @embedFile("fixtures/antigravity_later.jsonl"),
        @embedFile("fixtures/antigravity_model.jsonl"),
        @embedFile("fixtures/antigravity_note.jsonl"),
        @embedFile("fixtures/antigravity_picture.jsonl"),
        @embedFile("fixtures/antigravity_refused.jsonl"),
        @embedFile("fixtures/antigravity_resumed.jsonl"),
        @embedFile("fixtures/antigravity_signedout.jsonl"),
        @embedFile("fixtures/antigravity_stopped.jsonl"),
        @embedFile("fixtures/antigravity_subagent.jsonl"),
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (recordings) |recording| {
        var lines = std.mem.tokenizeScalar(u8, recording, '\n');
        while (lines.next()) |line| _ = try acp.parse(arena_state.allocator(), line);
    }
}

// ─── A turn that failed ─────────────────────────────────────────────────────

test "captured: a turn that failed ends as if it had gone well, and its last message is the notice" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const messages = try updatesIn(arena, quota, "agent_message_chunk");
    const text = acp.getString(acp.getObject(messages[0], "content").?, "text").?;
    try expect(antigravity_acp.isNotice(text));
    try expectEqualStrings("end_turn", acp.getString(try answerIn(arena, quota, 4), "stopReason").?);
    const failure = antigravity_acp.readFailure(text);
    try expectEqual(antigravity_acp.Failure.Kind.quota, failure.kind);
    try expectEqualStrings("You have exhausted your quota on this model.", failure.said);

    // The model's own words, also when they warn of something.
    for ([_][]const u8{ "", "Hello", "\n\nHello", "\u{26a0} Save first.", "\n\u{26a0}Save first." }) |words| {
        try expect(!antigravity_acp.isNotice(words));
    }
}

test "captured: what went wrong is told apart, and Google's words lose their wrapping" {
    const Case = struct { notice: []const u8, kind: antigravity_acp.Failure.Kind, said: []const u8 };
    // The program's own lines; the last four are from its changelog or made up
    // after them.
    const cases = [_]Case{
        .{
            .notice = "\n\u{26a0} agent executor error: generating and executing: Error 429, Message: You have exhausted your capacity on this model. Your quota will reset after 144h0m0s., Status: RESOURCE_EXHAUSTED, Details: [map[@type:type.googleapis.com/google.rpc.RetryInfo retryDelay:86400s]]\n",
            .kind = .quota,
            .said = "You have exhausted your capacity on this model. Your quota will reset after 144h0m0s.",
        },
        .{
            .notice = "\n\u{26a0} agent executor error: generating and executing: Error 404, Message: models/stand-in is not found for API version v1beta, or is not supported for generateContent., Status: NOT_FOUND, Details: []\n",
            .kind = .no_model,
            .said = "models/stand-in is not found for API version v1beta, or is not supported for generateContent.",
        },
        .{
            .notice = "\n\u{26a0} agent executor error: generating and executing: Error 403, Message: The caller does not have permission, Status: PERMISSION_DENIED, Details: []\n",
            .kind = .no_access,
            .said = "The caller does not have permission",
        },
        .{
            .notice = "\n\u{26a0} agent executor error: generating and executing: Error 400, Message: API key not valid. Please pass a valid API key., Status: INVALID_ARGUMENT, Details: []\n",
            .kind = .sign_in,
            .said = "API key not valid. Please pass a valid API key.",
        },
        .{
            .notice = "\n\u{26a0} There was a network issue connecting to the server, please try again.\n",
            .kind = .network,
            .said = "There was a network issue connecting to the server, please try again.",
        },
        .{ .notice = "\n\u{26a0} Your AI credits balance is too low to continue.\n", .kind = .credits, .said = "Your AI credits balance is too low to continue." },
        .{ .notice = "\n\u{26a0} Error 401, Message: Request had invalid authentication credentials.\n", .kind = .sign_in, .said = "Request had invalid authentication credentials." },
        .{ .notice = "\n\u{26a0} agent executor error: the model gave up\n", .kind = .other, .said = "the model gave up" },
        .{ .notice = "\n\u{26a0} \n", .kind = .other, .said = "" },
    };
    for (cases) |case| {
        const failure = antigravity_acp.readFailure(case.notice);
        expectEqual(case.kind, failure.kind) catch |err| {
            std.debug.print("read wrong: {s}\n", .{case.notice});
            return err;
        };
        try expectEqualStrings(case.said, failure.said);
    }
}
