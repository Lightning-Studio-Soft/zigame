//! **Codex's PermissionRequest hook**, the one approval hook `codex exec` has
//! (verified against codex-cli
//! 0.155.0-alpha.9.2 on 2026-09-26 with a scripted model): what lets a person
//! approve a Codex tool call with the same card the Claude `approve` bridge
//! shows.
//!
//! `codex exec` forces `approval_policy="never"` except under
//! `--approve-for-me`, which asks Codex's own model reviewer. A trusted
//! PermissionRequest hook runs BEFORE that reviewer, and its allow/deny is
//! final. The hook here is an `mcp_tool` hook: Codex calls the engine's own
//! `approve` tool over the MCP connection it already has, with the event
//! substituted into the arguments (a whole-string `"${tool_input}"` becomes the
//! object itself), so the call arrives in the Claude bridge's own shape —
//! `tool_name`, `input`, `tool_use_id` — plus `hook_event_name`.
//!
//! Three pure pieces, the host does the rest:
//! - `config_arg`, the `-c hooks.PermissionRequest=[…]` override.
//! - `parseTrust` / `trustArg`: Codex runs a session hook only once it is
//!   TRUSTED, and the hash it trusts is Codex's own (not reproducible from
//!   outside), so the host asks `codex app-server`'s `hooks/list` for the
//!   hook's key and hash (`listRequest`) and passes them back as
//!   `hooks.state` — which trusts exactly this hook and none of the person's
//!   others, unlike `--dangerously-bypass-hook-trust`.
//! - `wrapReply`: the decision in the shape Codex reads.
//!
//! ⚠ **A hook that answers nothing hands the approval to a model.** Codex reads
//! a reply without a decision — an empty one, a Claude-shaped one, a failed
//! call — as "no decision" and falls through to its reviewer (captured: a
//! crashing hook and an empty one both got three reviewer requests). So every
//! reply to a hook call goes through `wrapReply`, which only ever says allow or
//! deny, and the hook's timeout (`timeout_seconds`) outlasts the editor's own
//! ten-minute answer so the editor's deny always arrives first.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The MCP server name Codex is given (`codex.mcp_server_name`).
pub const server_name = "zigame";
/// The engine tool the hook calls.
pub const tool_name = "approve";
/// The event, as Codex names it in the config, in the `approve` call's
/// `hook_event_name` and in its reply.
pub const event_name = "PermissionRequest";
/// Seconds Codex waits for the hook: a minute longer than the editor's own
/// answer timeout (`AgentSession.answer_timeout_seconds`, ten minutes).
pub const timeout_seconds = 660;

/// The `-c` override that installs the hook for one invocation (the
/// `${…}` are Codex's placeholders, filled from the event).
pub const config_arg = std.fmt.comptimePrint(
    "hooks.{s}=[{{hooks = [{{type = \"mcp_tool\", server = \"{s}\", tool = \"{s}\", timeout = {d}, " ++
        "input = {{ tool_name = \"${{tool_name}}\", input = \"${{tool_input}}\", tool_use_id = \"${{turn_id}}\", hook_event_name = \"${{hook_event_name}}\" }}}}]}}]",
    .{ event_name, server_name, tool_name, timeout_seconds },
);

/// Whether an `approve` call came from this hook (its `hook_event_name`).
pub fn isHookCall(hook_event_name: ?[]const u8) bool {
    const name = hook_event_name orelse return false;
    return std.mem.eql(u8, name, event_name);
}

/// The hook's identity in Codex's trust store: `hooks/list`'s `key` and
/// `currentHash`. Owned by the allocator given to `parseTrust`.
pub const Trust = struct {
    key: []u8,
    hash: []u8,

    pub fn deinit(self: Trust, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.hash);
    }
};

/// The JSON-RPC id `listRequest` gives `hooks/list`.
pub const list_request_id = 2;

/// What the host writes to `codex app-server`'s stdin: `initialize`, the
/// `initialized` notification and `hooks/list` for `cwd`, one per line. ⚠
/// stdin must stay open until the `hooks/list` answer arrives: closed early,
/// the app-server answers `initialize` and exits (captured).
pub fn listRequest(allocator: Allocator, cwd: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"clientInfo":{{"name":"zigame","title":"zigame editor","version":"1"}}}}}}
        \\{{"jsonrpc":"2.0","method":"initialized"}}
        \\{{"jsonrpc":"2.0","id":{d},"method":"hooks/list","params":{{"cwds":[{f}]}}}}
        \\
    , .{ list_request_id, std.json.fmt(cwd, .{}) });
}

/// What one line of the app-server's stdout says about the hook.
pub const ListAnswer = union(enum) {
    /// Not the `hooks/list` answer (another id, a notification, not JSON).
    other_line,
    /// The answer, and it lists no hook of ours (or it is an error).
    no_hook,
    /// The answer and our hook's identity (owned).
    found: Trust,
};

/// Reads one line of `codex app-server`'s stdout (`listRequest`'s answer).
pub fn parseTrust(allocator: Allocator, line: []const u8) Allocator.Error!ListAnswer {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), std.mem.trim(u8, line, " \t\r\n"), .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .other_line,
    };
    if (root != .object) return .other_line;
    const id = root.object.get("id") orelse return .other_line;
    if (id != .integer or id.integer != list_request_id) return .other_line;
    const result = objectField(root.object, "result") orelse return .no_hook;
    const data = result.get("data") orelse return .no_hook;
    if (data != .array) return .no_hook;
    for (data.array.items) |entry| {
        if (entry != .object) continue;
        const hooks = entry.object.get("hooks") orelse continue;
        if (hooks != .array) continue;
        for (hooks.array.items) |hook| {
            if (hook != .object) continue;
            const fields = hook.object;
            if (!stringIs(fields, "source", "sessionFlags")) continue;
            if (!stringIs(fields, "eventName", "permissionRequest")) continue;
            if (!stringIs(fields, "handlerType", "mcpTool")) continue;
            if (!stringIs(fields, "server", server_name) or !stringIs(fields, "tool", tool_name)) continue;
            const key = stringField(fields, "key") orelse continue;
            const hash = stringField(fields, "currentHash") orelse continue;
            const key_copy = try allocator.dupe(u8, key);
            errdefer allocator.free(key_copy);
            return .{ .found = .{ .key = key_copy, .hash = try allocator.dupe(u8, hash) } };
        }
    }
    return .no_hook;
}

/// The `-c hooks.state={ "<key>" = { trusted_hash = "<hash>" } }` override
/// that trusts exactly the hook `trust` names. Caller frees.
pub fn trustArg(allocator: Allocator, trust: Trust) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    writer.writeAll("hooks.state={ ") catch return error.OutOfMemory;
    writeTomlString(writer, trust.key) catch return error.OutOfMemory;
    writer.writeAll(" = { trusted_hash = ") catch return error.OutOfMemory;
    writeTomlString(writer, trust.hash) catch return error.OutOfMemory;
    writer.writeAll(" } }") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A TOML basic string: quotes, backslashes and control characters escaped
/// (the key is a Windows path, `C:\<session-flags>\config.toml:…`).
fn writeTomlString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11, 12, 14...31, 127 => try writer.print("\\u{X:0>4}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

/// What a deny says when the decision could not be read.
pub const unreadable_message = "the zigame editor could not answer this request, so it was denied";

/// **The approve tool's answer in the shape a Codex hook reads**:
/// `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":
/// {"behavior":"allow"}}}` or `… {"behavior":"deny","message":…}`, from any
/// decision the bridge produced — the host's own, the Claude-shaped deny of a
/// timeout or a read-only turn, "no interactive host". Codex refuses
/// `updatedInput` and `updatedPermissions` in this decision, so they are never
/// passed on; anything that is not an allow is a deny. Caller frees.
pub fn wrapReply(allocator: Allocator, decision_json: []const u8) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var allow = false;
    var message: []const u8 = unreadable_message;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), decision_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (parsed) |root| if (root == .object) {
        if (stringField(root.object, "behavior")) |behavior| {
            allow = std.mem.eql(u8, behavior, "allow");
            if (std.mem.eql(u8, behavior, "deny")) message = stringField(root.object, "message") orelse "denied in the zigame editor";
        }
    };
    if (allow) {
        return std.fmt.allocPrint(allocator, "{{\"hookSpecificOutput\":{{\"hookEventName\":\"{s}\",\"decision\":{{\"behavior\":\"allow\"}}}}}}", .{event_name});
    }
    return std.fmt.allocPrint(allocator, "{{\"hookSpecificOutput\":{{\"hookEventName\":\"{s}\",\"decision\":{{\"behavior\":\"deny\",\"message\":{f}}}}}}}", .{ event_name, std.json.fmt(message, .{}) });
}

fn objectField(object: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn stringIs(object: std.json.ObjectMap, key: []const u8, wanted: []const u8) bool {
    const value = stringField(object, key) orelse return false;
    return std.mem.eql(u8, value, wanted);
}

test {
    _ = @import("codex_hook_tests.zig");
}
