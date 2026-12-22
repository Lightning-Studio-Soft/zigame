//! Claude Code stream-json → `api.Event`: one line of the
//! CLI's `--output-format stream-json --verbose --include-partial-messages` stdout
//! becomes zero or more events. Provider-specific, pure and allocator-explicit,
//! so the host can parse on the frame loop with the caller's allocator and the
//! tests can replay captured lines.
//!
//! What maps to what (verified against Claude Code 2.1.258, 2026-09-02):
//! - `system/init` → `init` (session_id, model, mcp_servers[].status, tools.len)
//! - `system/api_retry` → `retry`
//! - `stream_event` `content_block_delta` + `text_delta` → `text_delta`
//! - `assistant` → `assistant_text` per text block, `tool_use` per tool_use block
//! - `user` → `tool_result` per tool_result block (replayed user turns carry none)
//! - `result` → `result` (`total_cost_usd` is the running total; `usage` the
//!   turn's main-loop tokens — `turn_usage.zig`)
//! - subagent traffic (`parent_tool_use_id` set; verified against 2.1.337,
//!   2026-12-10): its tool calls are `tool_use` / `tool_result` with
//!   `parent_id`, its words `subagent.said`, its deltas are dropped;
//!   `system/task_started|task_progress|task_notification` → `subagent`
//!   started / working / done or failed
//! - a `result` whose `origin.kind` is `task-notification` is a turn the CLI
//!   started itself when a background subagent finished (`result.background`)
//! - the answers to the host's two startup requests (`startup_requests`) are
//!   read by `parseStartupAnswer`, not here: Claude Code 2.1.346 says nothing,
//!   not even `system/init`, until it is sent something (checked 2026-12-14)
//! - everything else (`control_response`, other stream events, unknown types) is
//!   dropped with a debug log line.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");
const api = @import("api.zig");
const turn_usage = @import("turn_usage.zig");
const models_mod = @import("models.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const log = @import("../util/log.zig").scoped(.agent);

/// `result.text` of a turn the user interrupted (`terminal_reason: "aborted_streaming"`).
pub const interrupted_text = "interrupted";

pub const ParseError = error{
    OutOfMemory,
    /// The line is not a JSON object.
    InvalidJson,
};

/// Parses one stdout line and appends the events it carries to `out`. Every
/// string in an appended event is a copy owned by `allocator`; release it with
/// `freeEvent`. Blank lines produce nothing.
pub fn parseLine(allocator: Allocator, line: []const u8, out: *std.ArrayList(api.Event)) ParseError!void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A line nested past what re-serializing a tool input survives is not
    // an event (util/json_depth.zig): std.json.Stringify panics at depth 257.
    if (json_depth.exceeds(trimmed, json_depth.max_depth)) return error.InvalidJson;
    const root = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const object = switch (root) {
        .object => |value| value,
        else => return error.InvalidJson,
    };
    const kind = getString(object, "type") orelse return error.InvalidJson;
    const parent_id: []const u8 = getString(object, "parent_tool_use_id") orelse "";
    const from_subagent = if (object.get("parent_tool_use_id")) |parent| parent != .null else false;

    if (std.mem.eql(u8, kind, "system")) {
        return parseSystem(allocator, object, out);
    } else if (std.mem.eql(u8, kind, "stream_event")) {
        if (from_subagent) return;
        return parseStreamEvent(allocator, object, out);
    } else if (std.mem.eql(u8, kind, "assistant")) {
        return parseAssistant(allocator, arena, object, parent_id, from_subagent, out);
    } else if (std.mem.eql(u8, kind, "user")) {
        return parseUser(allocator, arena, object, parent_id, out);
    } else if (std.mem.eql(u8, kind, "result")) {
        return parseResult(allocator, object, out);
    } else if (std.mem.eql(u8, kind, "control_response")) {
        log.debug("control_response: {s}", .{trimmed[0..@min(trimmed.len, 200)]});
        return;
    }
    log.debug("ignored stream message of type {s}", .{kind});
}

/// The request ids of `startup_requests`; every one starts with this.
pub const startup_id_prefix = "zigame-startup-";
pub const startup_initialize_id = startup_id_prefix ++ "initialize";
pub const startup_mcp_status_id = startup_id_prefix ++ "mcp-status";

/// **What the host writes to the CLI as soon as it starts**: `initialize`
/// (whose answer lists the models) and `mcp_status` (whose answer says whether
/// the engine's server connected). Claude Code prints nothing until it is
/// sent a line, so these answers are what tells the editor the session is up.
pub const startup_requests =
    "{\"type\":\"control_request\",\"request_id\":\"" ++ startup_initialize_id ++ "\",\"request\":{\"subtype\":\"initialize\"}}\n" ++
    mcp_status_request;

/// `mcp_status` alone: what the host writes again while the answer is
/// `.pending` (Claude Code answers before it has connected its servers).
pub const mcp_status_request =
    "{\"type\":\"control_request\",\"request_id\":\"" ++ startup_mcp_status_id ++ "\",\"request\":{\"subtype\":\"mcp_status\"}}\n";

/// For a test's stand-in CLI: shell (and cmd.exe) lines that wait for the
/// first stdin line that is not one of `startup_requests`, or for stdin to close.
pub const fake_cli_wait_sh = "while read line; do case \"$line\" in *" ++ startup_id_prefix ++ "*) ;; *) break;; esac; done\n";
/// The same, reading the line into `$l` (sh) or `$l` (PowerShell): a stand-in
/// that reads one turn reads past the startup requests first.
pub const fake_cli_read_sh = "while read l; do case \"$l\" in *" ++ startup_id_prefix ++ "*) ;; *) break;; esac; done\n";
pub const fake_cli_read_ps = "do { $l = [Console]::In.ReadLine() } while ($l -ne $null -and $l.Contains('" ++ startup_id_prefix ++ "'))\r\n";
/// For a stand-in that answers every line in a `while` loop over `$l`: the
/// first line of the loop's body, which passes over the startup requests.
pub const fake_cli_skip_sh = "  case \"$l\" in *" ++ startup_id_prefix ++ "*) continue;; esac\n";
pub const fake_cli_skip_ps = "  if ($l.Contains('" ++ startup_id_prefix ++ "')) { continue }\r\n";
/// `fake_cli_wait_sh` for a `.cmd`. PowerShell does the reading: `set /p` takes
/// both startup requests when they arrive together, and then finds no line.
pub const fake_cli_wait_cmd = "powershell -NoProfile -Command \"do { $l = [Console]::In.ReadLine() } while ($l -ne $null -and $l.Contains('" ++ startup_id_prefix ++ "'))\"\r\n";

/// What `initialize` answered.
pub const Initialized = struct {
    /// The model the session runs, owned by the caller's allocator, or null
    /// when the answer names none (or is an error).
    model: ?[]u8 = null,
    /// Every model the CLI offers, with its efforts (`models.fromClaudeModels`;
    /// empty for an error answer). The caller deinits it.
    models: models_mod.ModelList = .{},
};

/// The CLI's answer to one of `startup_requests`.
pub const StartupAnswer = union(enum) {
    /// The answer to `initialize`.
    initialized: Initialized,
    /// The answer to `mcp_status`.
    mcp_status: McpStatus,
};

/// What `mcp_status` says of the engine's server.
pub const McpStatus = enum {
    connected,
    /// Still connecting: ask again.
    pending,
    /// Refused, not listed, or an error answer.
    not_connected,
};

/// Reads `line` as the answer to one of `startup_requests`, or null for any
/// other line. `chosen_model` is the `--model` the CLI was started with: the
/// answer's entry for it (or for `default` when there is none) says which
/// model that is; a chosen one the list does not name is itself the model.
pub fn parseStartupAnswer(allocator: Allocator, line: []const u8, chosen_model: ?[]const u8) Allocator.Error!?StartupAnswer {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (std.mem.indexOf(u8, trimmed, startup_id_prefix) == null) return null;
    if (json_depth.exceeds(trimmed, json_depth.max_depth)) return null;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(Value, arena_state.allocator(), trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (root != .object) return null;
    if (!std.mem.eql(u8, getString(root.object, "type") orelse "", "control_response")) return null;
    const response = getObject(root.object, "response") orelse return null;
    const id = getString(response, "request_id") orelse return null;
    const ok = std.mem.eql(u8, getString(response, "subtype") orelse "", "success");
    const body = getObject(response, "response");
    if (std.mem.eql(u8, id, startup_initialize_id)) {
        const model = if (ok) (if (body) |answer| modelOf(answer, chosen_model) else chosen_model) else chosen_model;
        const listed: ?Value = if (ok) (if (body) |answer| answer.get("models") else null) else null;
        var offered = if (listed) |value| try models_mod.fromClaudeModels(allocator, value) else models_mod.ModelList{};
        errdefer offered.deinit();
        return .{ .initialized = .{
            .model = if (model) |name| try allocator.dupe(u8, name) else null,
            .models = offered,
        } };
    }
    if (std.mem.eql(u8, id, startup_mcp_status_id)) {
        const servers: ?Value = if (ok) (if (body) |answer| answer.get("mcpServers") else null) else null;
        return .{ .mcp_status = if (servers) |list| mcpStatus(list) else .not_connected };
    }
    return null;
}

/// The model `initialize`'s `models` list resolves `chosen` (or `default`) to.
fn modelOf(answer: ObjectMap, chosen: ?[]const u8) ?[]const u8 {
    const wanted = chosen orelse "default";
    if (answer.get("models")) |models| if (models == .array) {
        for (models.array.items) |entry| {
            if (entry != .object) continue;
            if (!std.mem.eql(u8, getString(entry.object, "value") orelse "", wanted)) continue;
            if (getString(entry.object, "resolvedModel")) |resolved| if (resolved.len > 0) return resolved;
            return wanted;
        }
    };
    return chosen;
}

/// What a list of MCP servers says of the engine's: the one named `zigame`
/// decides; without one, any connected server counts.
fn mcpStatus(servers: Value) McpStatus {
    if (servers == .array) for (servers.array.items) |server| {
        if (server != .object) continue;
        if (!std.mem.eql(u8, getString(server.object, "name") orelse "", "zigame")) continue;
        if (std.mem.eql(u8, getString(server.object, "status") orelse "", "pending")) return .pending;
    };
    return if (mcpConnected(servers)) .connected else .not_connected;
}

/// Whether a list of MCP servers says the engine's is connected: the one named
/// `zigame` decides; without one, any connected server counts.
fn mcpConnected(servers: Value) bool {
    if (servers != .array) return false;
    var any_connected = false;
    for (servers.array.items) |server| {
        if (server != .object) continue;
        const connected = std.mem.eql(u8, getString(server.object, "status") orelse "", "connected");
        if (std.mem.eql(u8, getString(server.object, "name") orelse "", "zigame")) return connected;
        any_connected = any_connected or connected;
    }
    return any_connected;
}

/// Releases the strings of one event produced by `parseLine` (or by the host,
/// which uses the same layout for the events it synthesises).
pub fn freeEvent(allocator: Allocator, event: api.Event) void {
    switch (event) {
        .init => |init| {
            allocator.free(init.session_id);
            allocator.free(init.model);
        },
        .text_delta => |text| allocator.free(text),
        .assistant_text => |text| allocator.free(text),
        .tool_use => |tool_use| {
            allocator.free(tool_use.id);
            allocator.free(tool_use.name);
            allocator.free(tool_use.input_json);
            allocator.free(tool_use.parent_id);
        },
        .tool_result => |tool_result| {
            allocator.free(tool_result.tool_use_id);
            allocator.free(tool_result.content);
            allocator.free(tool_result.image);
            allocator.free(tool_result.image_caption);
            freeImages(allocator, tool_result.more_images);
            allocator.free(tool_result.parent_id);
        },
        .permission_request => |request| {
            allocator.free(request.id);
            allocator.free(request.tool_name);
            allocator.free(request.input_json);
            allocator.free(request.suggestions_json);
        },
        .question => |question| {
            allocator.free(question.id);
            allocator.free(question.questions_json);
        },
        .result => |result| {
            allocator.free(result.text);
            allocator.free(result.session_id);
        },
        .retry => |retry| allocator.free(retry.error_kind),
        .stderr_line => |text| allocator.free(text),
        .thinking => |thinking| {
            allocator.free(thinking.id);
            allocator.free(thinking.text);
        },
        .todo => |todo| {
            allocator.free(todo.id);
            for (todo.items) |item| allocator.free(item.text);
            allocator.free(todo.items);
        },
        .subagent => |subagent| {
            allocator.free(subagent.parent_id);
            allocator.free(subagent.agent_id);
            allocator.free(subagent.text);
            allocator.free(subagent.kind);
        },
        .exited => |exit| allocator.free(exit.reason),
    }
}

/// Frees a slice of events and the slice itself.
pub fn freeEvents(allocator: Allocator, events: []api.Event) void {
    for (events) |event| freeEvent(allocator, event);
    allocator.free(events);
}

fn parseSystem(allocator: Allocator, object: ObjectMap, out: *std.ArrayList(api.Event)) ParseError!void {
    const subtype = getString(object, "subtype") orelse "";
    if (std.mem.eql(u8, subtype, "init")) {
        const mcp_connected = if (object.get("mcp_servers")) |servers| mcpConnected(servers) else false;
        var tool_count: u32 = 0;
        if (object.get("tools")) |tools| if (tools == .array) {
            tool_count = @intCast(tools.array.items.len);
        };
        const session_id = try allocator.dupe(u8, getString(object, "session_id") orelse "");
        errdefer allocator.free(session_id);
        const model = try allocator.dupe(u8, getString(object, "model") orelse "");
        errdefer allocator.free(model);
        try out.append(allocator, .{ .init = .{
            .session_id = session_id,
            .model = model,
            .mcp_connected = mcp_connected,
            .tool_count = tool_count,
        } });
        return;
    }
    if (std.mem.eql(u8, subtype, "api_retry")) {
        const error_kind = try allocator.dupe(u8, getString(object, "error") orelse "");
        errdefer allocator.free(error_kind);
        try out.append(allocator, .{ .retry = .{
            .attempt = getU32(object, "attempt") orelse 0,
            .max_retries = getU32(object, "max_retries") orelse 0,
            .error_kind = error_kind,
        } });
        return;
    }
    if (std.mem.eql(u8, subtype, "task_started")) return appendSubagent(allocator, object, .started, getString(object, "description") orelse "", out);
    if (std.mem.eql(u8, subtype, "task_progress")) return appendSubagent(allocator, object, .working, getString(object, "last_tool_name") orelse "", out);
    if (std.mem.eql(u8, subtype, "task_notification")) {
        // "completed" is the only good end; "failed", "killed" and whatever
        // comes later are not.
        const completed = std.mem.eql(u8, getString(object, "status") orelse "", "completed");
        return appendSubagent(allocator, object, if (completed) .done else .failed, getString(object, "summary") orelse "", out);
    }
    log.debug("ignored system message of subtype {s}", .{subtype});
}

/// One `subagent` event from a `system/task_*` line: `tool_use_id` is the
/// Agent call it runs under, `task_id` its own id. A line naming no Agent call
/// is not about a subagent of this chat.
fn appendSubagent(allocator: Allocator, object: ObjectMap, what: api.SubagentWhat, text: []const u8, out: *std.ArrayList(api.Event)) ParseError!void {
    const parent = getString(object, "tool_use_id") orelse return;
    if (parent.len == 0) return;
    try appendSubagentEvent(allocator, .{
        .parent_id = parent,
        .agent_id = getString(object, "task_id") orelse "",
        .what = what,
        .text = text,
        .kind = if (what == .started) getString(object, "subagent_type") orelse "" else "",
    }, out);
}

/// Appends `news` with every string copied.
fn appendSubagentEvent(allocator: Allocator, news: api.Subagent, out: *std.ArrayList(api.Event)) ParseError!void {
    const parent_id = try allocator.dupe(u8, news.parent_id);
    errdefer allocator.free(parent_id);
    const agent_id = try allocator.dupe(u8, news.agent_id);
    errdefer allocator.free(agent_id);
    const text = try allocator.dupe(u8, news.text);
    errdefer allocator.free(text);
    const kind = try allocator.dupe(u8, news.kind);
    errdefer allocator.free(kind);
    try out.append(allocator, .{ .subagent = .{ .parent_id = parent_id, .agent_id = agent_id, .what = news.what, .text = text, .kind = kind } });
}

fn parseStreamEvent(allocator: Allocator, object: ObjectMap, out: *std.ArrayList(api.Event)) ParseError!void {
    const event = getObject(object, "event") orelse return;
    const event_type = getString(event, "type") orelse return;
    if (!std.mem.eql(u8, event_type, "content_block_delta")) return;
    const delta = getObject(event, "delta") orelse return;
    const delta_type = getString(delta, "type") orelse return;
    if (!std.mem.eql(u8, delta_type, "text_delta")) return;
    const text = getString(delta, "text") orelse return;
    const copy = try allocator.dupe(u8, text);
    errdefer allocator.free(copy);
    try out.append(allocator, .{ .text_delta = copy });
}

fn parseAssistant(allocator: Allocator, arena: Allocator, object: ObjectMap, parent_id: []const u8, from_subagent: bool, out: *std.ArrayList(api.Event)) ParseError!void {
    const message = getObject(object, "message") orelse return;
    const content = message.get("content") orelse return;
    if (content != .array) return;
    for (content.array.items) |block_value| {
        if (block_value != .object) continue;
        const block = block_value.object;
        const block_type = getString(block, "type") orelse continue;
        if (std.mem.eql(u8, block_type, "text")) {
            const text = getString(block, "text") orelse continue;
            // A subagent's words are its own, folded under its Agent call.
            if (from_subagent) {
                try appendSubagentEvent(allocator, .{ .parent_id = parent_id, .agent_id = getString(object, "agent_id") orelse "", .what = .said, .text = text }, out);
                continue;
            }
            const copy = try allocator.dupe(u8, text);
            errdefer allocator.free(copy);
            try out.append(allocator, .{ .assistant_text = copy });
        } else if (std.mem.eql(u8, block_type, "tool_use")) {
            const id = try allocator.dupe(u8, getString(block, "id") orelse "");
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, getString(block, "name") orelse "");
            errdefer allocator.free(name);
            const input_json = try stringifyMember(allocator, arena, block, "input", "{}");
            errdefer allocator.free(input_json);
            const parent = try allocator.dupe(u8, parent_id);
            errdefer allocator.free(parent);
            try out.append(allocator, .{ .tool_use = .{ .id = id, .name = name, .input_json = input_json, .parent_id = parent } });
        }
    }
}

fn parseUser(allocator: Allocator, arena: Allocator, object: ObjectMap, parent_id: []const u8, out: *std.ArrayList(api.Event)) ParseError!void {
    const message = getObject(object, "message") orelse return;
    const content = message.get("content") orelse return;
    // A replayed user turn (`--replay-user-messages`) carries a string or text
    // blocks; only tool results become events.
    if (content != .array) return;
    // The `Agent` call's own result names how its subagent went on; so does
    // the `SendMessage` that set a finished one to work again.
    const launched = if (getObject(object, "tool_use_result")) |use_result|
        std.mem.eql(u8, getString(use_result, "status") orelse "", "async_launched") or getString(use_result, "resumedAgentId") != null
    else
        false;
    for (content.array.items) |block_value| {
        if (block_value != .object) continue;
        const block = block_value.object;
        const block_type = getString(block, "type") orelse continue;
        if (!std.mem.eql(u8, block_type, "tool_result")) continue;
        const tool_use_id = try allocator.dupe(u8, getString(block, "tool_use_id") orelse "");
        errdefer allocator.free(tool_use_id);
        const result_content = try resultContentText(allocator, arena, block.get("content"));
        errdefer allocator.free(result_content);
        var images = try resultImages(allocator, block.get("content"));
        errdefer {
            for (images.items) |one| freeImage(allocator, one);
            images.deinit(allocator);
        }
        // The first is the result's own `image`; the rest follow it.
        const first: api.ResultImage = if (images.items.len > 0) images.orderedRemove(0) else .{ .image = &.{} };
        errdefer freeImage(allocator, first);
        const more = try images.toOwnedSlice(allocator);
        errdefer freeImages(allocator, more);
        const is_error = if (block.get("is_error")) |flag| flag == .bool and flag.bool else false;
        const parent = try allocator.dupe(u8, parent_id);
        errdefer allocator.free(parent);
        try out.append(allocator, .{ .tool_result = .{ .tool_use_id = tool_use_id, .content = result_content, .is_error = is_error, .image = first.image, .image_caption = first.caption, .more_images = more, .parent_id = parent, .async_launched = launched } });
    }
}

/// A tool result's `content` is a string, or an array of blocks; the text
/// blocks are joined with newlines and anything else (an image block) is
/// summarised by its type so the chat card has something to show.
fn resultContentText(allocator: Allocator, arena: Allocator, content: ?Value) ParseError![]u8 {
    const value = content orelse return allocator.dupe(u8, "");
    switch (value) {
        .string => |text| return allocator.dupe(u8, text),
        .array => |blocks| {
            var joined: std.Io.Writer.Allocating = .init(allocator);
            errdefer joined.deinit();
            var first = true;
            for (blocks.items) |block_value| {
                if (block_value != .object) continue;
                const block = block_value.object;
                const block_type = getString(block, "type") orelse "";
                if (!first) joined.writer.writeByte('\n') catch return error.OutOfMemory;
                first = false;
                if (std.mem.eql(u8, block_type, "text")) {
                    joined.writer.writeAll(getString(block, "text") orelse "") catch return error.OutOfMemory;
                } else {
                    joined.writer.print("[{s}]", .{block_type}) catch return error.OutOfMemory;
                }
            }
            return joined.toOwnedSlice();
        },
        else => {
            const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
            return allocator.dupe(u8, text);
        },
    }
}

/// The most bytes of base64 a tool result's pictures may carry together (a 4K
/// PNG is a few MiB); one past it is shown as the text "[image]" only.
pub const max_result_image_base64: usize = 48 * 1024 * 1024;

/// The most pictures one tool result may carry into the chat.
pub const max_result_images: usize = 64;
/// The longest line of text before a picture that is its caption.
const max_image_caption: usize = 400;

/// Every image block of a tool result's `content`, in order, each as its
/// file's bytes with the line of text right before it (caller frees each and
/// the list; empty when there is none; one that is not valid base64 is left
/// out). Claude writes
/// `{"type":"image","source":{"type":"base64","data":…}}`; an MCP server's own
/// shape is `{"type":"image","data":…,"mimeType":…}`.
fn resultImages(allocator: Allocator, content: ?Value) ParseError!std.ArrayList(api.ResultImage) {
    var out: std.ArrayList(api.ResultImage) = .empty;
    errdefer {
        for (out.items) |one| freeImage(allocator, one);
        out.deinit(allocator);
    }
    const value = content orelse return out;
    if (value != .array) return out;
    var room: usize = max_result_image_base64;
    var before: []const u8 = "";
    for (value.array.items) |block_value| {
        if (block_value != .object) continue;
        const block = block_value.object;
        const block_type = getString(block, "type") orelse continue;
        const caption = before;
        before = "";
        if (std.mem.eql(u8, block_type, "text")) {
            before = imageCaption(getString(block, "text") orelse "");
            continue;
        }
        if (!std.mem.eql(u8, block_type, "image")) continue;
        const data = if (getObject(block, "source")) |source| getString(source, "data") else getString(block, "data");
        const encoded = data orelse continue;
        if (encoded.len == 0 or encoded.len > room or out.items.len == max_result_images) continue;
        room -= encoded.len;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(encoded) catch continue;
        const bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);
        decoder.decode(bytes, encoded) catch {
            allocator.free(bytes);
            continue;
        };
        const words = try allocator.dupe(u8, caption);
        errdefer allocator.free(words);
        try out.append(allocator, .{ .image = bytes, .caption = words });
    }
    return out;
}

/// The text block before a picture when it says what the picture is: one short
/// line of words, not a report or a tool's JSON. "" otherwise.
fn imageCaption(text: []const u8) []const u8 {
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (line.len == 0 or line.len > max_image_caption or line[0] == '{' or line[0] == '[') return "";
    return if (std.mem.findScalar(u8, line, '\n') == null) line else "";
}

fn freeImage(allocator: Allocator, one: api.ResultImage) void {
    allocator.free(one.image);
    allocator.free(one.caption);
}

fn freeImages(allocator: Allocator, images: []const api.ResultImage) void {
    for (images) |one| freeImage(allocator, one);
    allocator.free(images);
}

fn parseResult(allocator: Allocator, object: ObjectMap, out: *std.ArrayList(api.Event)) ParseError!void {
    // `--resume` of a conversation Claude Code no longer has: it answers with a
    // failed result before any turn (2.1.346), then exits. The exit is the
    // news; a result would be shown as a turn nobody asked for.
    if (std.mem.eql(u8, getString(object, "startup_failure_reason") orelse "", "resume_target_not_found")) return;
    const subtype = getString(object, "subtype") orelse "";
    const is_error = if (object.get("is_error")) |flag| flag == .bool and flag.bool else false;
    const ok = !is_error and std.mem.eql(u8, subtype, "success");
    var text: []const u8 = getString(object, "result") orelse "";
    // An interrupted turn ends in `error_during_execution` with
    // `terminal_reason: "aborted_streaming"` and a diagnostic string in `errors`
    // (verified 2026-09-02); the chat pane wants "interrupted", not the diagnostic.
    const terminal_reason = getString(object, "terminal_reason") orelse "";
    if (std.mem.eql(u8, terminal_reason, "aborted_streaming")) text = interrupted_text;
    if (text.len == 0) {
        if (object.get("errors")) |errors| if (errors == .array and errors.array.items.len > 0 and errors.array.items[0] == .string) {
            text = errors.array.items[0].string;
        };
    }
    if (text.len == 0 and !ok) text = subtype;
    const text_copy = try allocator.dupe(u8, text);
    errdefer allocator.free(text_copy);
    const session_id = try allocator.dupe(u8, getString(object, "session_id") orelse "");
    errdefer allocator.free(session_id);
    try out.append(allocator, .{
        .result = .{
            .ok = ok,
            .text = text_copy,
            .num_turns = getU32(object, "num_turns") orelse 0,
            // The conversation's RUNNING total, not this turn's (`api.Event.result`).
            .cost_usd = getF64(object, "total_cost_usd") orelse 0,
            .duration_ms = getU64(object, "duration_ms") orelse 0,
            .session_id = session_id,
            // Everything since the last result, subagents included (2.1.337);
            // an older CLI's `usage` is the main loop's alone.
            .usage = turn_usage.readModelUsage(object) orelse if (getObject(object, "usage")) |usage| turn_usage.readUsage(usage, turn_usage.claude_fields) else null,
            // `--max-turns` ran out: a budget, not a failure.
            .turn_limit = std.mem.eql(u8, subtype, "error_max_turns"),
            // `--max-budget-usd` ran out (a Turbo run's money limit).
            .budget_limit = std.mem.eql(u8, subtype, "error_max_budget_usd"),
            // A finished background subagent started this turn.
            .background = if (getObject(object, "origin")) |origin| std.mem.eql(u8, getString(origin, "kind") orelse "", "task-notification") else false,
            .subagents = subagentsWorking(object),
        },
    });
}

/// Subagents still working at a result: `subagent_stats` counts the session's
/// spawned, completed and failed ones (2.1.337).
fn subagentsWorking(object: ObjectMap) u32 {
    const stats = getObject(object, "subagent_stats") orelse return 0;
    const spawned = getU32(stats, "spawned") orelse return 0;
    const ended = (getU32(stats, "completed") orelse 0) +| (getU32(stats, "failed") orelse 0);
    return spawned -| ended;
}

fn stringifyMember(allocator: Allocator, arena: Allocator, object: ObjectMap, key: []const u8, fallback: []const u8) ParseError![]u8 {
    const value = object.get(key) orelse return allocator.dupe(u8, fallback);
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
    return allocator.dupe(u8, text);
}

fn getObject(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => |inner| inner,
        else => null,
    };
}

fn getString(object: ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn getU32(object: ObjectMap, key: []const u8) ?u32 {
    const value = getU64(object, key) orelse return null;
    return std.math.cast(u32, value);
}

fn getU64(object: ObjectMap, key: []const u8) ?u64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        .float => |float| if (float >= 0 and float < 1.8e19) @intFromFloat(float) else null,
        else => null,
    };
}

fn getF64(object: ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => null,
    };
}

test {
    _ = @import("stream_tests.zig");
}
