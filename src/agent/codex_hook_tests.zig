//! `codex_hook`: the PermissionRequest hook's config, its trust lookup and
//! its reply, against what the real codex-cli 0.155.0-alpha.9.2 printed.
const std = @import("std");
const codex_hook = @import("codex_hook.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;

/// `codex app-server`'s real answer to `hooks/list` for exactly
/// `codex_hook.config_arg` (cwd shortened to D:\proj).
const hooks_list = @embedFile("fixtures/codex_hooks_list.json");
/// The `tools/call` Codex made to the stand-in `approve` tool through that
/// hook, verbatim.
const approve_call = @embedFile("fixtures/codex_hook_approve_call.json");

test "the hook config is the one the real CLI hashed and ran" {
    // Byte for byte the override tools/agent/codex_fake_model.mjs passes and
    // fixtures/codex_hooks_list.json was listed for: a different string is a
    // different hook with a different hash, and an untrusted hook never runs.
    try expectEqualStrings(
        "hooks.PermissionRequest=[{hooks = [{type = \"mcp_tool\", server = \"zigame\", tool = \"approve\", timeout = 660, " ++
            "input = { tool_name = \"${tool_name}\", input = \"${tool_input}\", tool_use_id = \"${turn_id}\", hook_event_name = \"${hook_event_name}\" }}]}]",
        codex_hook.config_arg,
    );
    try expect(std.mem.indexOf(u8, hooks_list, "\"timeoutSec\":660") != null);
}

test "the call Codex makes through the hook is the Claude bridge's shape plus the event name" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, approve_call, .{});
    defer parsed.deinit();
    const params = parsed.value.object;
    try expectEqualStrings("approve", params.get("name").?.string);
    const arguments = params.get("arguments").?.object;
    try expectEqualStrings("Bash", arguments.get("tool_name").?.string);
    // `"${tool_input}"` arrived as the object itself, not as a string.
    try expectEqualStrings("mkdir made-by-codex", arguments.get("input").?.object.get("command").?.string);
    try expect(arguments.get("tool_use_id").? == .string);
    try expect(codex_hook.isHookCall(arguments.get("hook_event_name").?.string));
    try expect(!codex_hook.isHookCall(null));
    try expect(!codex_hook.isHookCall("PreToolUse"));
}

test "hooks/list's answer names the hook's key and Codex's own hash" {
    const answer = try codex_hook.parseTrust(testing.allocator, hooks_list);
    const trust = answer.found;
    defer trust.deinit(testing.allocator);
    try expectEqualStrings("C:\\<session-flags>\\config.toml:permission_request:0:0", trust.key);
    try expectEqualStrings("sha256:b18815615ac706af49383191af68d3ccb46727fec6cf06d82be3fbdd7f76d6bb", trust.hash);
}

test "only the hooks/list answer counts, and only a session hook calling approve on zigame" {
    try expect(try codex_hook.parseTrust(testing.allocator, "{\"id\":1,\"result\":{}}") == .other_line);
    try expect(try codex_hook.parseTrust(testing.allocator, "{\"method\":\"remoteControl/status/changed\",\"params\":{}}") == .other_line);
    try expect(try codex_hook.parseTrust(testing.allocator, "not json") == .other_line);
    try expect(try codex_hook.parseTrust(testing.allocator, "{\"id\":2,\"error\":{\"message\":\"no\"}}") == .no_hook);
    // The person's own hook from their config is not ours to trust.
    try expect(try codex_hook.parseTrust(testing.allocator,
        \\{"id":2,"result":{"data":[{"hooks":[{"key":"k","currentHash":"h","source":"user","eventName":"permissionRequest","handlerType":"mcpTool","server":"zigame","tool":"approve"}]}]}}
    ) == .no_hook);
    try expect(try codex_hook.parseTrust(testing.allocator,
        \\{"id":2,"result":{"data":[{"hooks":[{"key":"k","currentHash":"h","source":"sessionFlags","eventName":"permissionRequest","handlerType":"command","command":"x"}]}]}}
    ) == .no_hook);
}

test "the trust override names exactly that key and hash, escaped for TOML" {
    const arg = try codex_hook.trustArg(testing.allocator, .{
        .key = @constCast("C:\\<session-flags>\\config.toml:permission_request:0:0"),
        .hash = @constCast("sha256:b188"),
    });
    defer testing.allocator.free(arg);
    try expectEqualStrings(
        "hooks.state={ \"C:\\\\<session-flags>\\\\config.toml:permission_request:0:0\" = { trusted_hash = \"sha256:b188\" } }",
        arg,
    );
    const quoted = try codex_hook.trustArg(testing.allocator, .{ .key = @constCast("a\"b\n"), .hash = @constCast("h") });
    defer testing.allocator.free(quoted);
    try expect(std.mem.indexOf(u8, quoted, "\"a\\\"b\\n\"") != null);
}

test "the lookup request keeps the cwd a JSON string and asks hooks/list with id 2" {
    const request = try codex_hook.listRequest(testing.allocator, "D:\\proj");
    defer testing.allocator.free(request);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, request, "\n"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        if (count == 2) {
            try expectEqualStrings("hooks/list", parsed.value.object.get("method").?.string);
            try testing.expectEqual(@as(i64, codex_hook.list_request_id), parsed.value.object.get("id").?.integer);
            try expectEqualStrings("D:\\proj", parsed.value.object.get("params").?.object.get("cwds").?.array.items[0].string);
        }
    }
    try testing.expectEqual(@as(usize, 3), count);
}

test "every reply to a hook call is an explicit allow or deny in Codex's shape" {
    // An allow never carries updatedInput / updatedPermissions: Codex refuses
    // both in a PermissionRequest decision.
    const allow = try codex_hook.wrapReply(testing.allocator, "{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"ls\"},\"updatedPermissions\":[]}");
    defer testing.allocator.free(allow);
    try expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}", allow);

    const deny = try codex_hook.wrapReply(testing.allocator, "{\"behavior\":\"deny\",\"message\":\"no \\\"thanks\\\"\"}");
    defer testing.allocator.free(deny);
    try expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"no \\\"thanks\\\"\"}}}", deny);

    // The bridge's own denies (no host, a timeout) and anything unreadable are
    // denies too — never "no decision", which Codex hands to its reviewer.
    for ([_][]const u8{ "{\"behavior\":\"deny\",\"message\":\"no interactive host\"}", "", "garbage", "{}", "{\"behavior\":\"maybe\"}", "[]" }) |decision| {
        const reply = try codex_hook.wrapReply(testing.allocator, decision);
        defer testing.allocator.free(reply);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{});
        defer parsed.deinit();
        const output = parsed.value.object.get("hookSpecificOutput").?.object;
        try expectEqualStrings("PermissionRequest", output.get("hookEventName").?.string);
        try expectEqualStrings("deny", output.get("decision").?.object.get("behavior").?.string);
        try expect(output.get("decision").?.object.get("message").?.string.len > 0);
    }
}
