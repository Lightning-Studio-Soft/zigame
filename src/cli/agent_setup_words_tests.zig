//! The words of `zigame agent-setup` about an account: what each action takes, and that a
//! secret's value never stands among them.
const std = @import("std");
const account_mod = @import("../agent/account.zig");
const args = @import("args.zig");
const words_mod = @import("agent_setup_words.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

test "agent-setup words: the fields of an account, in either spelling" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = try args.parse(&.{ "agent-setup", "claude", "add", "--name", "Work", "--folder=~/.claude-work", "--variable", "ANTHROPIC_BASE_URL=https://gateway.example.com/a?b=c", "--secret", "ANTHROPIC_AUTH_TOKEN", "--arguments", "--verbose --settings 'a b.json'", "--model", "one", "--model", "two" });
    try expectEqual(args.SetupAction.add, line.setup_action.?);
    try expectEqual(.claude, line.setup_agent.?);
    const words = (try words_mod.read(arena, .add, line.setup_words)).words;
    const account = (try words_mod.accountFrom(arena, .{ .agent = .claude }, words)).?;
    try expectEqualStrings("Work", account.name);
    try expectEqualStrings("~/.claude-work", account.folder);
    try expectEqual(3, account.arguments.len);
    try expectEqualStrings("a b.json", account.arguments[2]);
    try expectEqualStrings("https://gateway.example.com/a?b=c", account.variables[0].value);
    try expect(!account.variables[0].secret and account.variables[1].secret);
    try expectEqualStrings("", account.variables[1].value);
    try expectEqual(2, account.models.len);
}

test "agent-setup words: a change keeps what it does not name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: account_mod.Account = .{ .id = "codex-2", .agent = .codex, .name = "Work", .folder = "/codex", .models = &.{"one"}, .variables = &.{ .{ .name = "KEEP", .value = "1" }, .{ .name = "GO", .value = "2" }, .{ .name = "KEY", .secret = true } } };
    const words = (try words_mod.read(arena, .change, &.{ "--without", "GO", "--variable", "KEEP=3", "--folder", "" })).words;
    const account = (try words_mod.accountFrom(arena, base, words)).?;
    try expectEqualStrings("codex-2", account.id);
    try expectEqualStrings("Work", account.name);
    try expectEqualStrings("", account.folder);
    try expectEqual(2, account.variables.len);
    try expectEqualStrings("KEY", account.variables[0].name);
    try expectEqualStrings("3", account.variables[1].value);
    try expectEqual(1, account.models.len);
}

test "agent-setup words: a wrong word is named, and a secret typed on the line is not said back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const secret = (try words_mod.read(arena, .add, &.{ "--secret", "TOKEN=marker-of-a-secret" })).wrong;
    try expect(std.mem.indexOf(u8, secret, "marker-of-a-secret") == null);
    try expect(std.mem.indexOf(u8, secret, "--secret TOKEN without its value") != null);
    try expectEqualStrings("agent-setup knows no --colour.", (try words_mod.read(arena, .add, &.{ "--colour", "blue" })).wrong);
    try expectEqualStrings("remove takes no --name.", (try words_mod.read(arena, .remove, &.{ "--name", "x" })).wrong);
    try expectEqualStrings("--name needs something after it.", (try words_mod.read(arena, .add, &.{"--name"})).wrong);
    try expect((try words_mod.accountFrom(arena, .{ .agent = .codex }, .{ .arguments = "-c 'open" })) == null);
    // Help is help, wherever it stands.
    try expectEqual(args.Command.help, (try args.parse(&.{ "agent-setup", "claude", "add", "--help" })).command);
    try expectEqual(args.SetupAction.accounts, (try args.parse(&.{ "agent-setup", "accounts", "--json" })).setup_action.?);
}
