//! What `zigame agent-setup` and `zigame doctor` print: every line that names a command
//! names one that is taken, and each state ends with what comes next.
const std = @import("std");
const api = @import("api.zig");
const setup_report = @import("setup_report.zig");
const setup_offers = @import("setup_offers.zig");
const StandIn = @import("setup_stand_ins.zig").StandIn;

const testing = std.testing;
const expect = testing.expect;

fn next(computer: *StandIn, chosen: ?api.Provider) ![]u8 {
    var found = try computer.look();
    defer found.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try setup_report.writeNext(&out.writer, &found, chosen);
    return out.toOwnedSlice();
}

fn expectSaid(said: []const u8, words: []const []const u8) !void {
    for (words) |one| if (std.mem.find(u8, said, one) == null) {
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ one, said });
        return error.NotSaid;
    };
}

test "setup_report: with nothing there it asks which account one has, and each answer is a command" {
    var computer = try StandIn.init();
    defer computer.deinit();
    computer.git = .missing;
    const said = try next(&computer, null);
    defer testing.allocator.free(said);
    try expectSaid(said, &.{ setup_offers.question, "zigame agent-setup claude", "zigame agent-setup codex", "zigame agent-setup antigravity", "None of these", "Without Git" });
}

test "setup_report: an agent's name says what it costs, when that was looked up, and what would be run" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const said = try next(&computer, .claude);
    defer testing.allocator.free(said);
    try expectSaid(said, &.{ "Anthropic", "$20 a month", "Looked up on 23 December 2026", "https://claude.com/pricing", "No administrator is needed", "zigame agent-setup claude install" });
}

test "setup_report: an agent asked for by name is what the answer is about, whatever else is there" {
    for ([_]bool{ true, false }) |signed_in| {
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = signed_in });
        const said = try next(&computer, .codex);
        defer testing.allocator.free(said);
        try expectSaid(said, &.{ "Codex, by OpenAI", "zigame agent-setup codex install" });
        try testing.expect(std.mem.find(u8, said, "Claude Code") == null);
    }
}

test "setup_report: signed out, too old and ready each say what comes next" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false });
    const signed_out = try next(&computer, null);
    defer testing.allocator.free(signed_out);
    try expectSaid(signed_out, &.{"zigame agent-setup claude sign-in"});

    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    const ready = try next(&computer, null);
    defer testing.allocator.free(ready);
    try testing.expectEqualStrings("Claude Code is ready.\n", ready);

    try computer.put(.codex, .{ .version = "codex-cli 0.30.0" });
    const old = try next(&computer, .codex);
    defer testing.allocator.free(old);
    try expectSaid(old, &.{ "0.30.0", "0.122.0", "then run this command again" });
}

test "setup_report: a program reads the same as JSON" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
    var found = try computer.look();
    defer found.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try setup_report.writeJson(&out.writer, &found, null);
    const Read = struct { agents: []const struct { agent: []const u8, state: []const u8 }, git: bool, next: []const u8, next_agent: ?[]const u8 };
    var parsed = try std.json.parseFromSlice(Read, testing.allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(api.offered_providers.len, parsed.value.agents.len);
    try testing.expectEqualStrings("sign_in", parsed.value.next);
    try testing.expectEqualStrings("codex", parsed.value.next_agent.?);
    try expect(parsed.value.git);
}

test "setup_report: an agent answers to its own name, its program's and its account's" {
    try testing.expectEqual(api.Provider.antigravity, setup_report.providerOf("agy").?);
    try testing.expectEqual(api.Provider.codex, setup_report.providerOf("ChatGPT").?);
    try testing.expectEqual(api.Provider.claude, setup_report.providerOf("claude").?);
    try expect(setup_report.providerOf("copilot") == null);
}
