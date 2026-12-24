//! `zigame agent-setup`'s accounts at a stand-in's terminal: what is added, listed, signed
//! in and out of and removed, and that no line ever says a secret.
const std = @import("std");
const accounts = @import("../agent/accounts.zig");
const api = @import("../agent/api.zig");
const command = @import("agent_accounts_command.zig");
const program_path = @import("../util/program_path.zig");
const StandIn = @import("../agent/setup_stand_ins.zig").StandIn;
const Action = @import("agent_setup_words.zig").Action;
const Project = @import("../project/project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A person at a terminal of the stand-in computer, who types `typed`.
pub const Person = struct {
    computer: *StandIn,
    typed: []const u8 = "",
    interactive: bool = true,

    fn place(self: Person) !accounts.Place {
        return .{ .folder = try self.computer.join("settings"), .home = self.computer.path };
    }

    /// Types the line, and answers what it printed; the test's arena keeps it.
    pub fn says(self: Person, wanted: u8, action: Action, provider: ?api.Provider, words: []const []const u8) ![]const u8 {
        const arena = self.computer.arena.allocator();
        var reader: std.Io.Reader = .fixed(try arena.dupe(u8, self.typed));
        var out: std.Io.Writer.Allocating = .init(arena);
        var around: command.Around = .{
            .place = try self.place(),
            .options = try self.computer.options(),
            .terminal = .{ .reader = &reader, .interactive = self.interactive },
            .output = .ignore,
            .input = .ignore,
        };
        const code = try command.run(allocator, io, action, provider, words, &around, &out.writer);
        if (code != wanted) std.debug.print("it said:\n{s}\n", .{out.written()});
        try expectEqual(wanted, code);
        try expect(std.mem.indexOf(u8, out.written(), "marker-of-a-secret") == null);
        return out.written();
    }
};

fn expectSaid(said: []const u8, needles: []const []const u8) !void {
    for (needles) |needle| if (std.mem.indexOf(u8, said, needle) == null) {
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ needle, said });
        return error.NotSaid;
    };
}

test "agent accounts: added, listed, signed in to and out of, and removed with its folder left" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .login = .browser });
    try computer.browserAnswers();
    const person: Person = .{ .computer = &computer, .typed = "marker-of-a-secret\n" };
    try expectSaid(try person.says(0, .add, .claude, &.{ "--name", "Work", "--folder", "~/.claude-work", "--secret", "EXTRA_TOKEN" }), &.{ "Work is set up.", "zigame agent-setup claude sign-in --account Work\n" });
    var listed = try person.says(0, .accounts, null, &.{});
    try expectSaid(listed, &.{ "Claude Code\n  Claude Code        ready, 2.1.357", "Work               not signed in", "config folder: ~/.claude-work", "variables: EXTRA_TOKEN (set)", "Codex\n  Codex              not installed" });
    try expectSaid(try person.says(0, .@"sign-in", .claude, &.{ "--account", "work" }), &.{"Work is ready."});
    try expect(computer.exists(".claude-work/signed-in"));
    listed = try person.says(0, .accounts, null, &.{"--json"});
    try expectSaid(listed, &.{ "\"name\": \"Work\"", "\"state\": \"ready\"", "\"EXTRA_TOKEN\"" });
    try expectSaid(try person.says(0, .@"sign-out", .claude, &.{ "--account", "Work" }), &.{"Work is signed out."});
    // The other account knows nothing of it.
    try expectSaid(try person.says(0, .accounts, null, &.{}), &.{ "Claude Code        ready", "Work               not signed in" });
    try expectSaid(try person.says(0, .remove, .claude, &.{ "--account", "Work" }), &.{ "Work is no longer set up", "Its folder ~/.claude-work is left as it is." });
    try expect(computer.exists(".claude-work"));
    try expectSaid(try person.says(1, .@"sign-in", .claude, &.{ "--account", "Work" }), &.{"Claude Code has no account \"Work\" here. It has: Claude Code."});
}

test "agent accounts: another way in is one of the table's, and a key goes to the program" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
    const person: Person = .{ .computer = &computer, .typed = "marker-of-a-secret\n" };
    try expectSaid(try person.says(1, .@"sign-in", .codex, &.{ "--way", "letter" }), &.{ "no way in called \"letter\"", "--way device", "--way key", "--way gateway" });
    // The stand-in says nothing of this one, as an older program would.
    try expectSaid(try person.says(1, .@"sign-in", .codex, &.{ "--way", "token" }), &.{"does not know that way"});
    try expectSaid(try person.says(0, .@"sign-in", .codex, &.{ "--way", "gateway" }), &.{ "an account of its own", "--secret GATEWAY_KEY", "put your gateway's address" });
    try expectSaid(try person.says(0, .@"sign-in", .codex, &.{ "--way", "key" }), &.{ "OpenAI API key, then Enter", "Codex is ready." });
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("marker-of-a-secret", std.mem.trim(u8, try computer.tmp.dir.readFile(io, "key-codex", &buffer), " \r\n"));
}

test "agent accounts: signing in and out goes through the proxy that the system names" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    program_path.forget();
    defer program_path.forget();
    {
        // A computer whose environment names one keeps that.
        var environ = try program_path.readEnviron(allocator);
        defer environ.deinit();
        if (environ.get("HTTPS_PROXY") != null) return error.SkipZigTest;
    }
    var computer = try StandIn.init();
    defer computer.deinit();
    computer.proxy = .{ .address = "http://proxy.example:8080" };
    try computer.write("bin/claude", try std.fmt.allocPrint(computer.arena.allocator(),
        \\#!/bin/sh
        \\cd '{s}'
        \\case "$*" in
        \\  --version) echo '2.1.357 (Claude Code)'; exit 0 ;;
        \\  'auth status'*) if [ -e in ]; then echo '{{"loggedIn": true}}'; else echo '{{"loggedIn": false}}'; exit 1; fi; exit 0 ;;
        \\  'auth login'*) : > in ;;
        \\  'auth logout'*) rm in ;;
        \\esac
        \\printf '%s' "${{HTTPS_PROXY:-none}}" > seen
        \\
    , .{computer.path}));
    const person: Person = .{ .computer = &computer };
    for ([_]Action{ .@"sign-in", .@"sign-out" }) |action| {
        errdefer std.debug.print("at the {s}\n", .{@tagName(action)});
        program_path.forget();
        _ = try person.says(0, action, .claude, &.{});
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("http://proxy.example:8080", try computer.tmp.dir.readFile(io, "seen", &buffer));
        try computer.tmp.dir.deleteFile(io, "seen");
    }
}

test "agent accounts: nothing changes without a person at a terminal, and what is wrong is said at once" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    const script: Person = .{ .computer = &computer, .interactive = false };
    for ([_]Action{ .add, .change, .remove, .use, .@"sign-out" }) |action| {
        try expectSaid(try script.says(1, action, .claude, &.{}), &.{"yours alone to change"});
    }
    try expect(!computer.exists("settings/agents.json"));
    _ = try script.says(0, .accounts, null, &.{});

    const person: Person = .{ .computer = &computer };
    try expectSaid(try person.says(1, .add, .claude, &.{}), &.{"Give it a name"});
    try expectSaid(try person.says(1, .add, .claude, &.{ "--name", "Work", "--program", "claude" }), &.{"Write the whole path"});
    try expectSaid(try person.says(1, .add, .claude, &.{ "--name", "Work", "--variable", "CLAUDE_CONFIG_DIR=/x" }), &.{"belongs in the field \"Config folder\""});
    try expectSaid(try person.says(1, .add, .claude, &.{ "--name", "Work", "--secret", "TOKEN" }), &.{"Nothing was typed"});
    try expectSaid(try person.says(1, .add, .claude, &.{ "--name", "Work" }), &.{ "the same account again", "~/.claude-work" });
    try expectSaid(try person.says(1, .add, .codex, &.{ "--name", "Work", "--arguments", "-c model_providers.gateway.base_url=https://gateway.example.com/v1" }), &.{"Put your gateway's address in place of"});
    try expectSaid(try person.says(1, .add, .claude, &.{ "--name", "Work", "--variable", "ANTHROPIC_API_KEY=on-the-command-line" }), &.{"Give it as --secret ANTHROPIC_API_KEY"});
    try expect(!computer.exists("settings/agents.json"));
}

test "agent accounts: one that has the folder of another does not sign that one out" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    const person: Person = .{ .computer = &computer };
    const added = try person.says(0, .add, .claude, &.{ "--name", "Quiet", "--variable", "DISABLE_TELEMETRY=1" });
    try expectSaid(added, &.{"Pick it in the chat"});
    try expect(std.mem.indexOf(u8, added, "sign-in") == null);
    _ = try person.says(0, .add, .claude, &.{ "--name", "Work", "--folder", "~/.claude-work" });
    _ = try person.says(0, .add, .claude, &.{ "--name", "Work too", "--folder", "~/.claude-work", "--variable", "DISABLE_TELEMETRY=1" });
    for ([_]Action{ .@"sign-out", .@"sign-in" }) |action| {
        const said = try person.says(1, action, .claude, &.{ "--account", "Quiet" });
        try expectSaid(said, &.{ "Quiet has no sign-in of its own: it has the folder of Claude Code.", if (action == .@"sign-in") "agent-setup claude sign-in\n" else "agent-setup claude sign-out\n" });
    }
    try expectSaid(try person.says(1, .@"sign-out", .claude, &.{ "--account", "Work too" }), &.{"agent-setup claude sign-out --account Work\n"});
    // A name of more than one word is one word of the command.
    try expectSaid(try person.says(0, .add, .claude, &.{ "--name", "My second", "--folder", "~/.claude-second" }), &.{"agent-setup claude sign-in --account \"My second\"\n"});
    try expectSaid(try person.says(0, .accounts, null, &.{}), &.{"Claude Code        ready"});
}

test "agent accounts: a project is given its account by hand" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const person: Person = .{ .computer = &computer };
    var project = try Project.createWithOptions(allocator, try computer.join("game"), "empty", "My Game", .{ .git = false });
    defer project.deinit();
    _ = try person.says(0, .add, .codex, &.{ "--name", "Work", "--folder", "~/.codex-work" });
    try expectSaid(try person.says(1, .use, .codex, &.{ "--account", "Work", "--project", try computer.join("nothing-here") }), &.{"is not a zigame project"});
    try expectSaid(try person.says(0, .use, .codex, &.{ "--account", "Work", "--project", project.root }), &.{"My Game uses Work for Codex"});
    var book = try accounts.read(allocator, io, try person.place());
    defer book.deinit();
    try expectEqualStrings("Work", book.choiceFor(project.root, .codex, .usual).account.account.name);
}
