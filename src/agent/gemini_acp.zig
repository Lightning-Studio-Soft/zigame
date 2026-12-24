//! **What Gemini CLI says and is told over `gemini --acp`**:
//! the Agent Client Protocol, JSON-RPC 2.0 as one JSON object per
//! line. Everything here is pure — lines in, lines out — so it is held to the
//! captures of the published `@google/gemini-cli` 0.73.0 package
//! (`fixtures/gemini_*.jsonl`); the process, the threads and the permission
//! bridge are `gemini.zig`.
//!
//! ⚠ **The protocol never carries a tool's raw arguments.** A permission
//! request has a title ("spawn(name: Cube, position: [0, 1, 2])"), some
//! content and a kind, and that is all the engine's card can show.
//! `readCall` rebuilds an input from them in the shape the rest of the engine
//! reads (`{"command":…}`, `{"file_path":…}`), gives the exact argument
//! where the title can only mean one, and says when the CLI itself cut the
//! arguments short — such a call is refused, because nobody could see what
//! they allowed.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// The protocol version the adapter speaks (and 0.73.0 answers with).
pub const protocol_version: i64 = 1;

/// The published package the adapter was read against and checked with.
pub const verified_version = "0.73.0";

/// The name the engine's MCP server is given in a session, and so the
/// `mcp_zigame_<tool>` names the model sees.
pub const mcp_server_name = "zigame";
/// How Gemini names an engine tool in its registry.
pub const registry_prefix = "mcp_" ++ mcp_server_name ++ "_";
/// How the rest of the engine names one for this provider
/// (`Capabilities.tool_name_prefix`).
pub const tool_name_prefix = mcp_server_name ++ "__";

/// What Gemini's own tools are called everywhere else in the engine: the
/// person's always-allow and always-deny lists, a Turbo policy and the chat's
/// cards all speak Claude Code's names, so "Always deny the shell" means the
/// same thing whichever CLI runs.
pub const native_names = [_]struct { gemini: []const u8, ours: []const u8 }{
    .{ .gemini = "run_shell_command", .ours = "Bash" },
    .{ .gemini = "write_file", .ours = "Write" },
    .{ .gemini = "replace", .ours = "Edit" },
    .{ .gemini = "read_file", .ours = "Read" },
    .{ .gemini = "read_many_files", .ours = "Read" },
    .{ .gemini = "grep_search", .ours = "Grep" },
    .{ .gemini = "glob", .ours = "Glob" },
    .{ .gemini = "web_fetch", .ours = "WebFetch" },
    .{ .gemini = "google_web_search", .ours = "WebSearch" },
};

// ─── Lines to the CLI ────────────────────────────────────────────────────────

/// One request line, newline included. `params_json` is written as it is.
pub fn requestLine(allocator: Allocator, id: i64, method: []const u8, params_json: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params_json });
}

/// `initialize`: the editor reads and writes no file for the CLI and lends it
/// no terminal, so it uses its own (which ask).
pub fn initializeLine(allocator: Allocator, id: i64) Allocator.Error![]u8 {
    return requestLine(allocator, id, "initialize", "{\"protocolVersion\":1,\"clientInfo\":{\"name\":\"zigame\",\"title\":\"zigame editor\",\"version\":\"1\"}," ++
        "\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false},\"terminal\":false}}");
}

fn sessionParams(arena: Allocator, session_id: ?[]const u8, cwd: []const u8, mcp_url: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    writeSessionParams(&json, session_id, cwd, mcp_url) catch return error.OutOfMemory;
    return out.written();
}

fn writeSessionParams(json: *Stringify, session_id: ?[]const u8, cwd: []const u8, mcp_url: []const u8) Stringify.Error!void {
    try json.beginObject();
    if (session_id) |id| {
        try json.objectField("sessionId");
        try json.write(id);
    }
    try json.objectField("cwd");
    try json.write(cwd);
    try json.objectField("mcpServers");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("type");
    try json.write("http");
    try json.objectField("name");
    try json.write(mcp_server_name);
    try json.objectField("url");
    try json.write(mcp_url);
    try json.objectField("headers");
    try json.beginArray();
    try json.endArray();
    try json.endObject();
    try json.endArray();
    try json.endObject();
}

/// `session/new` with the engine as its only server.
pub fn newSessionLine(allocator: Allocator, id: i64, cwd: []const u8, mcp_url: []const u8) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    return requestLine(allocator, id, "session/new", try sessionParams(arena_state.allocator(), null, cwd, mcp_url));
}

/// `session/load`: the CLI replays the whole conversation as updates before
/// it answers (the host drops them: the chat has its own transcript).
pub fn loadSessionLine(allocator: Allocator, id: i64, session_id: []const u8, cwd: []const u8, mcp_url: []const u8) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    return requestLine(allocator, id, "session/load", try sessionParams(arena_state.allocator(), session_id, cwd, mcp_url));
}

pub const Mode = enum {
    /// Asks before it writes.
    default,
    /// Reads only; the policy file (`gemini_policy.zig`) closes what plan
    /// mode itself leaves open.
    plan,
};

pub fn setModeLine(allocator: Allocator, id: i64, session_id: []const u8, mode: Mode) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const params = try Stringify.valueAlloc(arena_state.allocator(), .{ .sessionId = session_id, .modeId = @tagName(mode) }, .{});
    return requestLine(allocator, id, "session/set_mode", params);
}

/// One picture of a prompt, already base64.
pub const Picture = struct { mime_type: []const u8, data: []const u8 };

pub fn promptLine(allocator: Allocator, id: i64, session_id: []const u8, text: []const u8, pictures: []const Picture) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };
    writePromptParams(&json, session_id, text, pictures) catch return error.OutOfMemory;
    return requestLine(allocator, id, "session/prompt", out.written());
}

fn writePromptParams(json: *Stringify, session_id: []const u8, text: []const u8, pictures: []const Picture) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("sessionId");
    try json.write(session_id);
    try json.objectField("prompt");
    try json.beginArray();
    try json.write(.{ .type = "text", .text = text });
    for (pictures) |picture| try json.write(.{ .type = "image", .mimeType = picture.mime_type, .data = picture.data });
    try json.endArray();
    try json.endObject();
}

/// `session/cancel` (a notification): the running prompt answers `cancelled`.
pub fn cancelLine(allocator: Allocator, session_id: []const u8) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const params = try Stringify.valueAlloc(arena_state.allocator(), .{ .sessionId = session_id }, .{});
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{s}}}\n", .{params});
}

/// The answer to `session/request_permission`. ⚠ **Only ever "this once" or
/// "no"**: the CLI also offers `proceed_always…`, which would make it stop
/// asking for the rest of the session; the engine's own store is what
/// remembers an "Always allow". `request_id` is the raw JSON of the id.
pub fn permissionReplyLine(allocator: Allocator, request_id: []const u8, allowed: bool) Allocator.Error![]u8 {
    const outcome = if (allowed) "{\"outcome\":\"selected\",\"optionId\":\"proceed_once\"}" else "{\"outcome\":\"cancelled\"}";
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{s}}}}}\n", .{ request_id, outcome });
}

/// The answer to a request the editor does not serve (files, terminals).
pub fn notSupportedLine(allocator: Allocator, request_id: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"the zigame editor does not offer this\"}}}}\n", .{request_id});
}

// ─── Lines from the CLI ──────────────────────────────────────────────────────

pub const RpcError = struct { code: i64, message: []const u8 };

pub const Message = union(enum) {
    /// The answer to one of the host's own requests.
    result: struct { id: i64, result: ObjectMap },
    failure: struct { id: i64, failure: RpcError },
    /// The CLI asks something (`id` is the raw JSON of its id).
    request: struct { id: []const u8, method: []const u8, params: ObjectMap },
    notification: struct { method: []const u8, params: ObjectMap },
};

/// One stdout line as a message, its slices in `arena`. `error.InvalidJson`
/// for anything that is not one JSON-RPC object.
pub fn parse(arena: Allocator, line: []const u8) error{ InvalidJson, OutOfMemory }!Message {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (json_depth.exceeds(trimmed, json_depth.max_depth)) return error.InvalidJson;
    const root = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    if (root != .object) return error.InvalidJson;
    const object = root.object;
    const params = getObject(object, "params") orelse ObjectMap.empty;
    if (getString(object, "method")) |method| {
        const id = object.get("id") orelse return .{ .notification = .{ .method = method, .params = params } };
        switch (id) {
            .integer, .string => {},
            else => return error.InvalidJson,
        }
        return .{ .request = .{ .id = try Stringify.valueAlloc(arena, id, .{}), .method = method, .params = params } };
    }
    const id = object.get("id") orelse return error.InvalidJson;
    if (id != .integer) return error.InvalidJson;
    if (getObject(object, "error")) |failure| {
        const code = failure.get("code") orelse Value{ .integer = 0 };
        return .{ .failure = .{ .id = id.integer, .failure = .{
            .code = if (code == .integer) code.integer else 0,
            .message = getString(failure, "message") orelse "no reason given",
        } } };
    }
    return .{ .result = .{ .id = id.integer, .result = getObject(object, "result") orelse ObjectMap.empty } };
}

/// A tool call as the rest of the engine reads one.
pub const Call = struct {
    /// The CLI's `toolCallId`.
    id: []const u8,
    /// "Bash", "Write", "zigame__spawn", or Gemini's own name for a tool
    /// nothing else in the engine knows.
    name: []const u8,
    input_json: []const u8,
    /// **The CLI left part of the arguments out**, or a file tool did not say
    /// which file: there is nothing complete to show, so it is refused.
    unreadable: bool = false,
    /// The file a file tool names, from a CLI that says it exactly
    /// (Antigravity CLI); "" for every other call.
    path: []const u8 = "",
};

/// The tool call in a `tool_call`, a `tool_call_update` or a permission
/// request, its slices in `arena`; null when it does not say which tool.
/// `cwd` is the project folder the CLI runs in.
pub fn readCall(arena: Allocator, tool_call: ObjectMap, cwd: []const u8) Allocator.Error!?Call {
    const id = getString(tool_call, "toolCallId") orelse return null;
    // `<registry name>__<the model's call id>`, which the CLI builds itself.
    const name_end = std.mem.indexOf(u8, id, "__") orelse return null;
    const registry_name = id[0..name_end];
    if (registry_name.len == 0) return null;
    const title = getString(tool_call, "title") orelse "";
    const note = try contentText(arena, tool_call);

    if (engineTool(tool_call, registry_name)) |tool| {
        const name = try std.fmt.allocPrint(arena, "{s}{s}", .{ tool_name_prefix, tool });
        const input = try engineInput(arena, tool, title, note);
        return .{ .id = id, .name = name, .input_json = input.json, .unreadable = input.unreadable };
    }
    const name = for (native_names) |pair| {
        if (std.mem.eql(u8, pair.gemini, registry_name)) break pair.ours;
    } else registry_name;

    if (std.mem.eql(u8, name, "Bash")) {
        return .{ .id = id, .name = name, .input_json = try shellInput(arena, title, note, cwd), .unreadable = title.len == 0 };
    }
    if (std.mem.eql(u8, name, "Write") or std.mem.eql(u8, name, "Edit")) {
        const diff = findDiff(tool_call);
        const path = if (diff) |found| getString(found, "path") else firstLocation(tool_call);
        const file_path = path orelse return .{ .id = id, .name = name, .input_json = try describe(arena, title, note), .unreadable = true };
        const new_text = if (diff) |found| getString(found, "newText") orelse "" else "";
        const old_text = if (diff) |found| getString(found, "oldText") orelse "" else "";
        const json = if (std.mem.eql(u8, name, "Write"))
            try Stringify.valueAlloc(arena, .{ .file_path = file_path, .content = new_text }, .{})
        else edit: {
            const part = changedPart(old_text, new_text);
            break :edit try Stringify.valueAlloc(arena, .{ .file_path = file_path, .old_string = part.old, .new_string = part.new }, .{});
        };
        return .{ .id = id, .name = name, .input_json = json, .unreadable = diff == null };
    }
    if (std.mem.eql(u8, name, "Read")) {
        const json = try Stringify.valueAlloc(arena, .{ .file_path = firstLocation(tool_call) orelse title }, .{});
        return .{ .id = id, .name = name, .input_json = json };
    }
    if (std.mem.eql(u8, name, "Grep") or std.mem.eql(u8, name, "Glob")) {
        return .{ .id = id, .name = name, .input_json = try Stringify.valueAlloc(arena, .{ .pattern = title }, .{}) };
    }
    return .{ .id = id, .name = name, .input_json = try describe(arena, title, note), .unreadable = isOmitted(note) };
}

/// The engine's own name of the tool ("spawn"), or null for any other. A
/// permission request names the server and the tool apart; every other
/// message has only the registry's name.
fn engineTool(tool_call: ObjectMap, registry_name: []const u8) ?[]const u8 {
    if (getObject(tool_call, "_meta")) |meta| if (getObject(meta, "gemini-cli")) |cli| if (getObject(cli, "mcp")) |mcp| {
        const server = getString(mcp, "server_name") orelse return null;
        if (!std.mem.eql(u8, server, mcp_server_name)) return null;
        return getString(mcp, "tool_name");
    };
    if (!std.mem.startsWith(u8, registry_name, registry_prefix)) return null;
    const tool = registry_name[registry_prefix.len..];
    return if (tool.len > 0) tool else null;
}

const Input = struct { json: []const u8, unreadable: bool = false };

/// An engine tool's input from its title and content (`formatToolDisplayTitle`
/// in the package): `tool(key: value, …)` with the values unquoted, the bare
/// value of a `command` argument, or just a name when there are none. The
/// content holds the rest of a `command` call, and the words of arguments
/// like `description` and `reason`.
fn engineInput(arena: Allocator, tool: []const u8, title: []const u8, note: []const u8) Allocator.Error!Input {
    const arguments: ?[]const u8 = blk: {
        if (title.len < tool.len + 2 or !std.mem.startsWith(u8, title, tool)) break :blk null;
        if (title[tool.len] != '(' or title[title.len - 1] != ')') break :blk null;
        break :blk title[tool.len + 1 .. title.len - 1];
    };
    const unreadable = isOmitted(note);
    const listed = arguments orelse {
        // No arguments: the title is the tool's name or its display name,
        // exactly (a `command` value may well start with the tool's name).
        if (note.len == 0 and (std.mem.eql(u8, title, tool) or isDisplayName(title, tool))) return .{ .json = "{}" };
        return .{ .json = try describe(arena, title, note), .unreadable = unreadable };
    };
    if (note.len == 0) if (singleArgument(listed)) |pair| return .{ .json = try argumentJson(arena, pair.key, pair.value) };
    if (note.len == 0) return .{ .json = try Stringify.valueAlloc(arena, .{ .arguments = listed }, .{}) };
    return .{ .json = try Stringify.valueAlloc(arena, .{ .arguments = listed, .description = note }, .{}), .unreadable = unreadable };
}

/// "spawn (zigame MCP Server)", the CLI's display name for an engine tool.
fn isDisplayName(title: []const u8, tool: []const u8) bool {
    return std.mem.startsWith(u8, title, tool) and std.mem.eql(u8, title[tool.len..], " (" ++ mcp_server_name ++ " MCP Server)");
}

/// `key: value` when the list can only be that one argument: a plain key, and
/// a value that holds nothing a second argument or a nested one would need.
fn singleArgument(listed: []const u8) ?struct { key: []const u8, value: []const u8 } {
    const colon = std.mem.indexOf(u8, listed, ": ") orelse return null;
    const key = listed[0..colon];
    const value = listed[colon + 2 ..];
    if (key.len == 0) return null;
    for (key) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return null;
    if (std.mem.indexOf(u8, value, ", ") != null) return null;
    if (value.len > 0 and (value[0] == '[' or value[0] == '(')) return null;
    return .{ .key = key, .value = value };
}

/// A number or a bool is written as one (the title drops the quotes that
/// would tell "1" from 1), anything else as text.
fn argumentJson(arena: Allocator, key: []const u8, value: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    const literal = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false") or
        (std.fmt.parseInt(i64, value, 10) catch null) != null;
    writeArgument(&json, key, value, literal) catch return error.OutOfMemory;
    return out.written();
}

fn writeArgument(json: *Stringify, key: []const u8, value: []const u8, literal: bool) Stringify.Error!void {
    try json.beginObject();
    try json.objectField(key);
    if (literal) try json.print("{s}", .{value}) else try json.write(value);
    try json.endObject();
}

/// `{"command":…,"description":…}` from a shell call's title (the whole
/// command) and content (`[current working directory X] (why) [background]`).
/// A command that runs anywhere but the project folder, or in the
/// background, says so in its description.
fn shellInput(arena: Allocator, command: []const u8, note: []const u8, cwd: []const u8) Allocator.Error![]u8 {
    const usual = try std.fmt.allocPrint(arena, "[current working directory {s}]", .{cwd});
    var why = std.mem.trim(u8, if (std.mem.startsWith(u8, note, usual)) note[usual.len..] else note, " ");
    if (why.len > 2 and why[0] == '(' and why[why.len - 1] == ')') why = why[1 .. why.len - 1];
    if (why.len == 0) return Stringify.valueAlloc(arena, .{ .command = command }, .{});
    return Stringify.valueAlloc(arena, .{ .command = command, .description = why }, .{});
}

fn describe(arena: Allocator, title: []const u8, note: []const u8) Allocator.Error![]u8 {
    if (note.len == 0) return Stringify.valueAlloc(arena, .{ .description = title }, .{});
    const whole = try std.fmt.allocPrint(arena, "{s}\n{s}", .{ title, note });
    return Stringify.valueAlloc(arena, .{ .description = whole }, .{});
}

/// What the CLI prints instead of arguments it found too long.
fn isOmitted(note: []const u8) bool {
    return std.mem.indexOf(u8, note, "[Payload omitted due to length") != null;
}

const Part = struct { old: []const u8, new: []const u8 };

/// The lines a whole-file diff changes: what is the same at the start and at
/// the end is left off, so the card shows the edit and not the file.
fn changedPart(old: []const u8, new: []const u8) Part {
    var start: usize = 0;
    const shorter = @min(old.len, new.len);
    var index: usize = 0;
    while (index < shorter and old[index] == new[index]) : (index += 1) {
        if (old[index] == '\n') start = index + 1;
    }
    var old_end = old.len;
    var new_end = new.len;
    // Walk back over the same bytes, and cut only at the start of a line.
    var old_cut = old.len;
    var new_cut = new.len;
    while (old_end > start and new_end > start and old[old_end - 1] == new[new_end - 1]) {
        old_end -= 1;
        new_end -= 1;
        const at_line = (old_end == 0 or old[old_end - 1] == '\n') and (new_end == 0 or new[new_end - 1] == '\n');
        if (at_line) {
            old_cut = old_end;
            new_cut = new_end;
        }
    }
    return .{ .old = old[start..old_cut], .new = new[start..new_cut] };
}

/// Every text block of a call's (or an update's) content, joined by newlines.
pub fn contentText(arena: Allocator, object: ObjectMap) Allocator.Error![]const u8 {
    const content = object.get("content") orelse return "";
    if (content != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const inner = getObject(block.object, "content") orelse continue;
        const text = getString(inner, "text") orelse continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, text);
    }
    return out.items;
}

fn findDiff(tool_call: ObjectMap) ?ObjectMap {
    const content = tool_call.get("content") orelse return null;
    if (content != .array) return null;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const kind = getString(block.object, "type") orelse continue;
        if (std.mem.eql(u8, kind, "diff")) return block.object;
    }
    return null;
}

fn firstLocation(tool_call: ObjectMap) ?[]const u8 {
    const locations = tool_call.get("locations") orelse return null;
    if (locations != .array or locations.array.items.len == 0) return null;
    const first = locations.array.items[0];
    if (first != .object) return null;
    return getString(first.object, "path");
}

/// "[Retry 1/10] {"error":{…}}. Retrying in 5s..." — the CLI's note that the
/// API refused and it is waiting (it arrives as a thought).
pub const Retry = struct { attempt: u32, max: u32, reason: []const u8 };

pub fn readRetry(arena: Allocator, thought: []const u8) ?Retry {
    const prefix = "[Retry ";
    if (!std.mem.startsWith(u8, thought, prefix)) return null;
    const close = std.mem.indexOfScalar(u8, thought, ']') orelse return null;
    const counts = thought[prefix.len..close];
    const slash = std.mem.indexOfScalar(u8, counts, '/') orelse return null;
    const attempt = std.fmt.parseInt(u32, counts[0..slash], 10) catch return null;
    const max = std.fmt.parseInt(u32, counts[slash + 1 ..], 10) catch return null;
    const rest = std.mem.trim(u8, thought[close + 1 ..], " ");
    const detail = rest[0 .. std.mem.lastIndexOf(u8, rest, ". Retrying in ") orelse rest.len];
    return .{ .attempt = attempt, .max = max, .reason = apiErrorText(arena, detail) };
}

/// The words of a Gemini API error, which the CLI passes on as JSON
/// (`{"error":{"code":429,"status":…,"message":…}}`), or the text itself.
pub fn apiErrorText(arena: Allocator, text: []const u8) []const u8 {
    if (json_depth.exceeds(text, json_depth.max_depth)) return text;
    const root = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return text;
    if (root != .object) return text;
    const failure = getObject(root.object, "error") orelse root.object;
    return getString(failure, "message") orelse text;
}

pub fn getObject(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

pub fn getString(object: ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

/// A token count; 0 for anything that is not one.
pub fn getCount(object: ObjectMap, key: []const u8) u64 {
    const value = object.get(key) orelse return 0;
    return if (value == .integer and value.integer > 0) @intCast(value.integer) else 0;
}

pub fn getFlag(object: ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}

test {
    _ = @import("gemini_acp_tests.zig");
}
