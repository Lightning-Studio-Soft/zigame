//! `gemini_policy`: what the policy file of a Gemini session says, and when a
//! session may not count on it. That the real 0.73.0 reads it this way (asks
//! over a person's own allow rule, plan mode, denied tools) was checked with
//! the published package.
const std = @import("std");
const policy = @import("gemini_policy.zig");
const acp = @import("gemini_acp.zig");

const testing = std.testing;
const expect = testing.expect;

fn rule(text: []const u8, name: []const u8) ?[]const u8 {
    var rules = std.mem.splitSequence(u8, text, "[[rule]]");
    _ = rules.next();
    var needle_buffer: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buffer, "\"{s}\"", .{name}) catch return null;
    while (rules.next()) |one| if (std.mem.indexOf(u8, one, needle) != null) return one;
    return null;
}

test "everything that writes, runs or reaches the network asks" {
    const text = try policy.text(testing.allocator, &.{});
    defer testing.allocator.free(text);
    const asking = std.mem.lastIndexOf(u8, text, "[[rule]]").?;
    for ([_][]const u8{ "run_shell_command", "write_file", "replace", "web_fetch", "google_web_search", "activate_skill", "mcp_*" }) |name| {
        try expect(std.mem.indexOf(u8, text[asking..], name) != null);
    }
    try expect(std.mem.indexOf(u8, text[asking..], "decision = \"ask_user\"") != null);
    // Nothing in the file allows anything.
    try expect(std.mem.indexOf(u8, text, "\"allow\"") == null);
}

test "the engine's approve, the subagents and the plan switch are not the model's to call" {
    const text = try policy.text(testing.allocator, &.{});
    defer testing.allocator.free(text);
    for ([_][]const u8{ "mcp_zigame_approve", "invoke_agent", "enter_plan_mode", "exit_plan_mode" }) |name| {
        const found = rule(text, name) orelse return error.NoRule;
        try expect(std.mem.indexOf(u8, found, "decision = \"deny\"") != null);
    }
}

test "an Explain turn writes nothing and runs nothing" {
    const text = try policy.text(testing.allocator, &.{});
    defer testing.allocator.free(text);
    const plan = std.mem.indexOf(u8, text, "modes = [\"plan\"]") orelse return error.NoPlanRule;
    const start = std.mem.lastIndexOf(u8, text[0..plan], "[[rule]]").?;
    for ([_][]const u8{ "write_file", "replace", "run_shell_command", "decision = \"deny\"" }) |part| {
        try expect(std.mem.indexOf(u8, text[start..plan], part) != null);
    }
}

test "what the person always denies is denied under the CLI's own names" {
    const text = try policy.text(testing.allocator, &.{ "Bash", "zigame__run_lua", "Read", "MultiEdit", "list_directory" });
    defer testing.allocator.free(text);
    const denied = text[std.mem.indexOf(u8, text, "ask_user").?..];
    for ([_][]const u8{ "run_shell_command", "mcp_zigame_run_lua", "read_file", "read_many_files", "replace", "list_directory" }) |name| {
        const found = rule(denied, name) orelse {
            std.debug.print("no deny rule for {s}\n", .{name});
            return error.NoRule;
        };
        try expect(std.mem.indexOf(u8, found, "decision = \"deny\"") != null);
    }
}

test "every rule names its tools: one that does not makes the CLI drop the whole file" {
    const text = try policy.text(testing.allocator, &.{ "Bash", "zigame__spawn", "", "a \"quoted\" name", "line\nbreak", "zigame__", "Bash(git *)" });
    defer testing.allocator.free(text);
    var rules = std.mem.splitSequence(u8, text, "[[rule]]");
    _ = rules.next();
    var count: usize = 0;
    while (rules.next()) |one| {
        count += 1;
        try expect(std.mem.startsWith(u8, std.mem.trimStart(u8, one, "\n"), "toolName = "));
        try expect(std.mem.indexOf(u8, one, "mcpName") == null);
        // Only names the file can hold.
        try expect(std.mem.indexOf(u8, one, "quoted") == null and std.mem.indexOf(u8, one, "git") == null);
    }
    try testing.expectEqual(@as(usize, 5), count);
}

test "the CLI's word that it dropped the file is recognised" {
    try expect(policy.rejected("[ADMIN] Policy file error in gemini-policy.toml:"));
    try expect(!policy.rejected("[USER] Policy file error in mine.toml:"));
    try expect(!policy.rejected("Loaded cached credentials."));
}

test "an administrator's policy file is seen, whatever its case; an empty or missing folder is none" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try expect(!policy.systemPolicies(testing.io, folder));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "readme.txt", .data = "" });
    try expect(!policy.systemPolicies(testing.io, folder));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Company.TOML", .data = "" });
    try expect(policy.systemPolicies(testing.io, folder));
    const missing = try std.fs.path.join(testing.allocator, &.{ folder, "nowhere" });
    defer testing.allocator.free(missing);
    try expect(!policy.systemPolicies(testing.io, missing));
}
