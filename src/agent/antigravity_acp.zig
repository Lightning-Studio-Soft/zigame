//! **What Antigravity CLI says and is told over `agy acp`, where it differs
//! from Gemini CLI.** Both speak the Agent Client Protocol, version 1, so the
//! lines they share are written and read in `gemini_acp.zig`; this file is the
//! rest. Pure, lines in and lines out, and held to recordings of the published
//! program (`fixtures/antigravity_*.jsonl`): 1.6.3 ran whole turns against a
//! stand-in for the model on loopback, with nobody signed in.
//!
//! What is its own:
//! - A call carries its exact arguments (`readCall`).
//! - A permission request brings its own answers (`readChoices`); `cancelled`
//!   is only for a stop. ⚠ Any no ends the whole turn there, drops the calls
//!   that waited behind it, and tells the model neither who said it nor why
//!   (`acp_cli.Cli.refused_words`).
//! - ⚠ **A turn that failed ends like one that went well** (`end_turn`): what
//!   went wrong arrives as the model's last message, which opens with a
//!   warning sign (`isNotice`, `readFailure`).
//! - The model and its level are set in the open session (`setOptionLine`).
//!
//! What only a signed-in account can show is a guess, and every one is in
//! `guesses`.
const std = @import("std");
const acp = @import("gemini_acp.zig");
const api = @import("api.zig");
const permissions = @import("../project/permissions.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// The published program the adapter was recorded with.
pub const verified_version = "1.6.3";
/// The first version that takes the engine's MCP server from the editor.
/// Outside: `agy changelog` (1.5.0 has the first `agy acp`, 1.5.26 the first
/// one that takes HTTP servers), checked 2026-12-23.
pub const oldest_version = "1.5.26";

/// How the rest of the engine names a tool of its own server for this
/// provider: Claude Code's way, which every reader of a tool's name knows.
pub const tool_name_prefix = "mcp__zigame__";

/// **Guesses**: what no recording could show without an account. The first
/// signed-in session settles each.
pub const guesses = struct {
    /// Words that mean a quota is used up. A stand-in for the model gave the
    /// first three; a person's own account may say it another way.
    pub const quota_words = [_][]const u8{ "exhausted your quota", "exhausted your capacity", "RESOURCE_EXHAUSTED", "Error 429", "quota will reset", "quota exceeded", "usage limit" };
    /// Words that mean paid credits are used up.
    /// Outside: `agy changelog`, checked 2026-12-23.
    pub const credit_words = [_][]const u8{ "credits balance is too low", "prepaid balance is insufficient", "credits are depleted" };
    /// Words that mean nobody is signed in any more, in the middle of a session.
    pub const sign_in_words = [_][]const u8{ "API key not valid", "UNAUTHENTICATED", "Error 401", "Authentication required", "not signed in" };
    /// The protocol's kind of a tool that reads a web page. The program's
    /// pages name no such tool, only the permission for one (`read_url`).
    pub const web_page_kind = "fetch";
};

/// What the program's own tools are called everywhere else in the engine
/// (`gemini_acp.native_names` has the why).
/// Outside: https://antigravity.google/docs/hooks.md, checked 2026-12-23.
const native_names = [_]struct { theirs: []const u8, ours: []const u8 }{
    .{ .theirs = "run_command", .ours = "Bash" },
    .{ .theirs = "write_file", .ours = "Write" },
    .{ .theirs = "edit_file", .ours = "Edit" },
    .{ .theirs = "read_file", .ours = "Read" },
    .{ .theirs = "search_web", .ours = "WebSearch" },
};

/// How the program calls a tool of an MCP server.
const server_call = "call_mcp_tool";
/// Its tool for the commands that are still running.
const task_call = "manage_task";
/// Its own question. The words arrive as the model's text and the next message
/// answers it, so it gets no card.
const question_call = "ask_question";
/// Its checklist: the whole list every time (`readSteps`).
pub const steps_call = "update_steps";

// ─── Lines to the CLI ────────────────────────────────────────────────────────

/// What a session is opened with.
pub const Session = struct {
    cwd: []const u8,
    mcp_url: []const u8,
    /// The name the engine's server goes by in this session.
    server_name: []const u8,
    /// Added to the program's own instructions ("" adds none).
    standing_words: []const u8 = "",
};

/// `session/new` with the engine as the server the editor adds.
pub fn newSessionLine(allocator: Allocator, id: i64, session: Session) Allocator.Error![]u8 {
    return sessionLine(allocator, id, "session/new", null, session);
}

/// `session/resume`: goes on with a conversation without sending it again.
/// (`session/load` replays all of it first.)
pub fn resumeSessionLine(allocator: Allocator, id: i64, session_id: []const u8, session: Session) Allocator.Error![]u8 {
    return sessionLine(allocator, id, "session/resume", session_id, session);
}

fn sessionLine(allocator: Allocator, id: i64, method: []const u8, session_id: ?[]const u8, session: Session) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };
    writeSession(&json, session_id, session) catch return error.OutOfMemory;
    return acp.requestLine(allocator, id, method, out.written());
}

fn writeSession(json: *Stringify, session_id: ?[]const u8, session: Session) Stringify.Error!void {
    try json.beginObject();
    if (session_id) |given| {
        try json.objectField("sessionId");
        try json.write(given);
    }
    try json.objectField("cwd");
    try json.write(session.cwd);
    try json.objectField("mcpServers");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("type");
    try json.write("http");
    try json.objectField("name");
    try json.write(session.server_name);
    try json.objectField("url");
    try json.write(session.mcp_url);
    try json.objectField("headers");
    try json.beginArray();
    try json.endArray();
    try json.endObject();
    try json.endArray();
    if (session.standing_words.len > 0) {
        try json.objectField("_meta");
        try json.write(.{ .antigravity = .{ .systemPrompt = .{ .append = session.standing_words } } });
    }
    try json.endObject();
}

/// One setting of an open session.
pub const Option = enum {
    model,
    /// The level, under the program's own word for it.
    thought_level,
};

/// `session/set_config_option`.
pub fn setOptionLine(allocator: Allocator, id: i64, session_id: []const u8, option: Option, value: []const u8) Allocator.Error![]u8 {
    const params = Stringify.valueAlloc(allocator, .{ .sessionId = session_id, .configId = @tagName(option), .value = value }, .{}) catch return error.OutOfMemory;
    defer allocator.free(params);
    return acp.requestLine(allocator, id, "session/set_config_option", params);
}

/// The answer to `session/request_permission`: the id of one of the answers
/// the request brought, or null for `cancelled`. ⚠ That one ends the whole
/// turn, so it is for a turn the person stopped.
pub fn permissionReplyLine(allocator: Allocator, request_id: []const u8, option_id: ?[]const u8) Allocator.Error![]u8 {
    const chosen = option_id orelse
        return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"cancelled\"}}}}}}\n", .{request_id});
    const quoted = Stringify.valueAlloc(allocator, chosen, .{}) catch return error.OutOfMemory;
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":{s}}}}}}}\n", .{ request_id, quoted });
}

// ─── A permission request ────────────────────────────────────────────────────

/// The two answers of a permission request the editor ever gives; "" for one
/// the request does not offer. An answer that lasts ("always") is never read:
/// the engine's own store is what remembers.
pub const Choices = struct {
    /// "This once."
    once: []const u8 = "",
    no: []const u8 = "",
};

/// The answers `params` brings, by what each one means and not by its name.
pub fn readChoices(params: ObjectMap) Choices {
    var found: Choices = .{};
    const options = params.get("options") orelse return found;
    if (options != .array) return found;
    for (options.array.items) |option| {
        if (option != .object) continue;
        const kind = acp.getString(option.object, "kind") orelse continue;
        const id = acp.getString(option.object, "optionId") orelse continue;
        if (found.once.len == 0 and std.mem.eql(u8, kind, "allow_once")) found.once = id;
        if (found.no.len == 0 and std.mem.eql(u8, kind, "reject_once")) found.no = id;
    }
    return found;
}

// ─── A tool call ─────────────────────────────────────────────────────────────

/// The tool call in a `tool_call`, a `tool_call_update` or a permission
/// request, its slices in `arena`; null when it does not say which tool, and
/// for a question, which is text. `engine_server` is the name the engine's own
/// server has in this session: ⚠ a call to any other server is that server's,
/// whatever it calls itself.
pub fn readCall(arena: Allocator, tool_call: ObjectMap, engine_server: []const u8) Allocator.Error!?acp.Call {
    const id = acp.getString(tool_call, "toolCallId") orelse return null;
    const theirs = acp.getString(tool_call, "name") orelse return null;
    if (id.len == 0 or theirs.len == 0 or std.mem.eql(u8, theirs, question_call)) return null;
    const given = acp.getObject(tool_call, "args") orelse acp.getObject(tool_call, "rawInput");
    const arguments = given orelse ObjectMap.empty;
    if (std.mem.eql(u8, theirs, server_call)) return try serverCall(arena, id, arguments, engine_server);
    if (std.mem.eql(u8, theirs, task_call) and std.mem.eql(u8, acp.getString(arguments, "Action") orelse "", "send_input")) {
        return try typedCall(arena, id, arguments);
    }

    const name = ourName(theirs) orelse
        if (std.mem.eql(u8, acp.getString(tool_call, "kind") orelse "", guesses.web_page_kind)) "WebFetch" else try strangeName(arena, theirs);
    if (std.mem.eql(u8, name, "Bash")) {
        return .{
            .id = id,
            .name = name,
            .input_json = try renamed(arena, arguments, &.{
                .{ .from = "CommandLine", .to = "command" },
                .{ .from = "toolSummary", .to = "description" },
                .{ .from = "IsDaemon", .to = "run_in_background" },
                // How long the agent waits for it changes nothing it does.
                .{ .from = "WaitMsBeforeAsync", .to = null },
                .{ .from = "NotificationTimeoutSeconds", .to = null },
            }),
            .unreadable = !hasText(arguments, "CommandLine"),
        };
    }
    if (std.mem.eql(u8, name, "Write")) {
        return .{
            .id = id,
            .name = name,
            .input_json = try renamed(arena, arguments, &.{
                .{ .from = "Path", .to = "file_path" },
                .{ .from = "Content", .to = "content" },
                .{ .from = "Append", .to = "append" },
                .{ .from = "Overwrite", .to = "overwrite" },
            }),
            .unreadable = !hasText(arguments, "Path") or acp.getString(arguments, "Content") == null,
            .path = acp.getString(arguments, "Path") orelse "",
        };
    }
    if (std.mem.eql(u8, name, "Edit")) return try editCall(arena, id, arguments);
    if (std.mem.eql(u8, name, "Read")) {
        return .{
            .id = id,
            .name = name,
            .input_json = try renamed(arena, arguments, &.{.{ .from = "Path", .to = "file_path" }}),
            .unreadable = !hasText(arguments, "Path"),
            .path = acp.getString(arguments, "Path") orelse "",
        };
    }
    return .{ .id = id, .name = name, .input_json = try jsonText(arena, .{ .object = arguments }), .unreadable = given == null };
}

fn ourName(theirs: []const u8) ?[]const u8 {
    for (native_names) |pair| {
        if (std.mem.eql(u8, pair.theirs, theirs)) return pair.ours;
    }
    return null;
}

/// A tool nothing else in the engine knows keeps its own name, unless that
/// would read as one of the engine's.
fn strangeName(arena: Allocator, theirs: []const u8) Allocator.Error![]const u8 {
    if (!readsAsEngine(theirs)) return theirs;
    return std.fmt.allocPrint(arena, "another-{s}", .{theirs});
}

fn readsAsEngine(name: []const u8) bool {
    for (permissions.engine_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

/// ⚠ **What the agent types into a running command is a command**, in the chat
/// and for the person's lists: the program asked about the one it started, and
/// asks about nothing typed after that.
fn typedCall(arena: Allocator, id: []const u8, arguments: ObjectMap) Allocator.Error!acp.Call {
    var typed = try arguments.clone(arena);
    try typed.put(arena, "Action", .{ .string = "Typed into a running command" });
    return .{
        .id = id,
        .name = "Bash",
        .input_json = try renamed(arena, typed, &.{
            .{ .from = "Input", .to = "command" },
            .{ .from = "Action", .to = "description" },
        }),
        .unreadable = !hasText(arguments, "Input"),
    };
}

/// A tool of an MCP server: `mcp__zigame__spawn` for the engine's own,
/// `mcp__<server>__<tool>` for any other.
fn serverCall(arena: Allocator, id: []const u8, arguments: ObjectMap, engine_server: []const u8) Allocator.Error!acp.Call {
    const server = acp.getString(arguments, "ServerName") orelse "";
    const tool = acp.getString(arguments, "ToolName") orelse "";
    const given = arguments.get("Arguments") orelse Value{ .object = .empty };
    const input: Value = if (given == .null) .{ .object = .empty } else given;
    const name = if (std.mem.eql(u8, server, engine_server))
        try std.fmt.allocPrint(arena, "{s}{s}", .{ tool_name_prefix, tool })
    else other: {
        const theirs = try std.fmt.allocPrint(arena, "mcp__{s}__{s}", .{ server, tool });
        if (!readsAsEngine(theirs)) break :other theirs;
        break :other try std.fmt.allocPrint(arena, "mcp__another-{s}__{s}", .{ server, tool });
    };
    return .{
        .id = id,
        .name = name,
        // What is no object is shown whole, and refused.
        .input_json = try jsonText(arena, if (input == .object) input else .{ .object = arguments }),
        .unreadable = server.len == 0 or tool.len == 0 or input != .object,
    };
}

/// One place to change is `old_string` and `new_string`, several are `edits`,
/// a list of the same.
fn editCall(arena: Allocator, id: []const u8, arguments: ObjectMap) Allocator.Error!acp.Call {
    const names = [_]Rename{
        .{ .from = "Path", .to = "file_path" },
        .{ .from = "Target", .to = "old_string" },
        .{ .from = "Replacement", .to = "new_string" },
    };
    var readable = hasText(arguments, "Path");
    var shown = arguments;
    if (arguments.get("Edits")) |edits| {
        if (edits == .array and edits.array.items.len > 0) {
            var places = try std.json.Array.initCapacity(arena, edits.array.items.len);
            for (edits.array.items) |place| {
                if (place != .object or !changes(place.object)) readable = false;
                places.appendAssumeCapacity(if (place == .object) .{ .object = try renamedObject(arena, place.object, &names) } else place);
            }
            shown = try arguments.clone(arena);
            _ = shown.orderedRemove("Edits");
            try shown.put(arena, "edits", .{ .array = places });
        } else readable = false;
    } else readable = readable and changes(arguments);
    return .{
        .id = id,
        .name = "Edit",
        .input_json = try renamed(arena, shown, &names),
        .unreadable = !readable,
        .path = acp.getString(arguments, "Path") orelse "",
    };
}

fn changes(place: ObjectMap) bool {
    return hasText(place, "Target") and acp.getString(place, "Replacement") != null;
}

fn hasText(object: ObjectMap, key: []const u8) bool {
    const text = acp.getString(object, key) orelse return false;
    return text.len > 0;
}

/// An argument under the name the rest of the engine reads; null leaves it out.
const Rename = struct { from: []const u8, to: ?[]const u8 };

/// `arguments` with the names of `names` first, then every other argument as
/// it came: a card shows all of it (`editor/approval_text.zig`), also what a
/// later version adds.
fn renamed(arena: Allocator, arguments: ObjectMap, names: []const Rename) Allocator.Error![]const u8 {
    return jsonText(arena, .{ .object = try renamedObject(arena, arguments, names) });
}

fn renamedObject(arena: Allocator, arguments: ObjectMap, names: []const Rename) Allocator.Error!ObjectMap {
    var out: ObjectMap = .empty;
    for (names) |name| {
        const value = arguments.get(name.from) orelse continue;
        if (name.to) |to| try out.put(arena, to, value);
    }
    var entries = arguments.iterator();
    while (entries.next()) |entry| {
        const known = for (names) |name| {
            if (std.mem.eql(u8, name.from, entry.key_ptr.*)) break true;
        } else false;
        if (known) continue;
        // An argument may not pass for one the card reads by its name.
        const key = entry.key_ptr.*;
        const shown = if (out.contains(key)) try std.fmt.allocPrint(arena, "{s} (another)", .{key}) else key;
        try out.put(arena, shown, entry.value_ptr.*);
    }
    return out;
}

fn jsonText(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return try Stringify.valueAlloc(arena, value, .{});
}

/// The steps of an `update_steps` call, or null for any other: the whole list
/// every time. A step left out or failed says so in its words, since the
/// chat's list knows only done and not done.
pub fn readSteps(arena: Allocator, tool_call: ObjectMap) Allocator.Error!?[]const api.TodoItem {
    if (!std.mem.eql(u8, acp.getString(tool_call, "name") orelse "", steps_call)) return null;
    const arguments = acp.getObject(tool_call, "args") orelse return null;
    const given = arguments.get("steps") orelse return null;
    if (given != .array) return null;
    var steps: std.ArrayList(api.TodoItem) = .empty;
    for (given.array.items) |step| {
        if (step != .object) continue;
        const title = acp.getString(step.object, "title") orelse continue;
        const status = acp.getString(step.object, "status") orelse "";
        const untouched = std.mem.eql(u8, status, "skipped") or std.mem.eql(u8, status, "failed");
        try steps.append(arena, .{
            .text = if (untouched) try std.fmt.allocPrint(arena, "{s} ({s})", .{ title, status }) else title,
            .done = std.mem.eql(u8, status, "done"),
        });
    }
    return steps.items;
}

/// What a finished call said. The program keeps a picture a tool answered with
/// in a file of its own and puts that file's address in the text; it means
/// nothing to a person and names their home folder, so the line is left out.
pub fn resultText(arena: Allocator, update: ObjectMap) Allocator.Error![]const u8 {
    const blocks = try acp.contentText(arena, update);
    const text = if (blocks.len > 0) blocks else acp.getString(update, "rawOutput") orelse "";
    const mark = "[Resource offloaded to file:";
    if (std.mem.indexOf(u8, text, mark) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        const bare = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, bare, mark) and std.mem.endsWith(u8, bare, "]")) continue;
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, line);
    }
    return std.mem.trimEnd(u8, out.items, "\r\n");
}

// ─── The session's settings ──────────────────────────────────────────────────

/// What the option `id` ("model", "thought_level", "mode") is set to in an
/// answer or an update that lists the session's options, or null when it does
/// not say.
pub fn currentValue(object: ObjectMap, id: []const u8) ?[]const u8 {
    const options = object.get("configOptions") orelse return null;
    if (options != .array) return null;
    for (options.array.items) |entry| {
        if (entry != .object) continue;
        const given = acp.getString(entry.object, "id") orelse continue;
        if (std.mem.eql(u8, given, id)) return acp.getString(entry.object, "currentValue");
    }
    return null;
}

/// The mode an update says the session is in now, or null when it is no news
/// of one.
pub fn modeIn(update: ObjectMap) ?[]const u8 {
    const kind = acp.getString(update, "sessionUpdate") orelse return null;
    if (std.mem.eql(u8, kind, "current_mode_update")) return acp.getString(update, "currentModeId");
    if (std.mem.eql(u8, kind, "config_option_update")) return currentValue(update, "mode");
    return null;
}

/// Whether this version takes the engine's server over HTTP, from its answer
/// to `initialize`. One that cannot is too old (`oldest_version`).
pub fn takesServers(result: ObjectMap) bool {
    const can = acp.getObject(result, "agentCapabilities") orelse return false;
    const servers = acp.getObject(can, "mcpCapabilities") orelse return false;
    return acp.getFlag(servers, "http");
}

// ─── A turn that failed ──────────────────────────────────────────────────────

/// U+26A0, the warning sign in front of what the program says of a failed
/// turn. It is bytes because it is only looked for: a string is words for a
/// person, and the editor's fonts cannot draw it (`editor/chat_glyph_tests.zig`).
const warning_sign: []const u8 = &.{ 0xe2, 0x9a, 0xa0 };

/// Whether a message is the program's own word that the turn failed. It comes
/// as the model's, after a line break and a warning sign, and nothing follows
/// it; a message that only opens like one is told apart by what comes after.
pub fn isNotice(text: []const u8) bool {
    const words = std.mem.trimStart(u8, text, "\r\n");
    return words.len < text.len and std.mem.startsWith(u8, words, warning_sign ++ " ");
}

/// Why a turn failed, as far as its notice tells.
pub const Failure = struct {
    kind: Kind,
    /// Google's own words, without the program's wrapping.
    said: []const u8,

    /// What a person can do about it differs for each; `other` has Google's
    /// words alone.
    pub const Kind = enum { quota, credits, sign_in, no_access, no_model, network, other };
};

/// What went wrong in a turn, from its notice (`isNotice`).
pub fn readFailure(notice: []const u8) Failure {
    const said = failureWords(notice);
    const kind: Failure.Kind = if (saysOneOf(notice, &guesses.credit_words))
        .credits
    else if (saysOneOf(notice, &guesses.quota_words))
        .quota
    else if (saysOneOf(notice, &guesses.sign_in_words))
        .sign_in
    else if (saysOneOf(notice, &.{ "Error 403", "PERMISSION_DENIED" }))
        .no_access
    else if (saysOneOf(notice, &.{ "Error 404", "NOT_FOUND" }))
        .no_model
    else if (saysOneOf(notice, &.{ "network issue", "connection refused", "no such host", "i/o timeout" }))
        .network
    else
        .other;
    return .{ .kind = kind, .said = said };
}

fn saysOneOf(text: []const u8, words: []const []const u8) bool {
    for (words) |one| {
        if (std.ascii.findIgnoreCase(text, one) != null) return true;
    }
    return false;
}

/// `agent executor error: generating and executing: Error 404, Message: …,
/// Status: NOT_FOUND, Details: […]` down to its message, and any other notice
/// without its warning sign.
fn failureWords(notice: []const u8) []const u8 {
    const spaces = " \t\r\n";
    var words = std.mem.trim(u8, notice, spaces);
    if (std.mem.startsWith(u8, words, warning_sign)) words = std.mem.trimStart(u8, words[warning_sign.len..], spaces);
    const from = ", Message: ";
    if (std.mem.indexOf(u8, words, from)) |at| {
        const message = words[at + from.len ..];
        const end = std.mem.indexOf(u8, message, ", Status: ") orelse message.len;
        return std.mem.trim(u8, message[0..end], spaces);
    }
    const wrapping = "agent executor error: ";
    if (std.mem.startsWith(u8, words, wrapping)) words = words[wrapping.len..];
    return words;
}

test {
    _ = @import("antigravity_acp_tests.zig");
}
