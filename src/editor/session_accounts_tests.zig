//! Which of the person's accounts a project's agents run with, at the session: what a
//! project from before accounts does, whose conversation goes on, and what stops a start.
//! Every program is a stand-in, every file in a scratch folder.
const std = @import("std");
const builtin = @import("builtin");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const Project = @import("../project/project.zig").Project;
const CodexLanes = @import("../lanes/codex_lanes.zig").CodexLanes;

const AgentSession = agent_session.AgentSession;
const Account = agent.account.Account;
const accounts = agent.accounts;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;
const is_windows = builtin.os.tag == .windows;

/// The person's home and settings folder, and one project, all in a scratch folder.
pub const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    project: Project,

    pub fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try arena.allocator().dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
        const root = try std.fs.path.join(arena.allocator(), &.{ path, "game" });
        const project = try Project.createWithOptions(allocator, root, "empty", "Accounts", .{ .git = false });
        return .{ .tmp = tmp, .arena = arena, .path = path, .project = project };
    }

    pub fn deinit(self: *Fixture) void {
        self.project.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// `below` with this system's own slashes.
    fn join(self: *Fixture, below: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ self.path, below });
        std.mem.replaceScalar(u8, path, '/', std.fs.path.sep);
        return path;
    }

    fn place(self: *Fixture) !accounts.Place {
        return .{ .folder = try self.join("settings"), .home = try self.join("home") };
    }

    /// Keeps `account`; its id.
    pub fn save(self: *Fixture, account: Account) ![]const u8 {
        const saved = try accounts.save(allocator, io, try self.place(), account);
        if (saved == .problem) {
            std.debug.print("not kept: {t}\n", .{saved.problem});
            return error.NotKept;
        }
        defer allocator.free(saved.done);
        return self.arena.allocator().dupe(u8, saved.done);
    }

    /// The project opened, with every agent there and none started.
    pub fn open(self: *Fixture) !*AgentSession {
        return self.openWith("C:/fake/cli.exe");
    }

    fn openWith(self: *Fixture, executable: []const u8) !*AgentSession {
        var found: [agent_session.provider_count]agent.Discovery = undefined;
        for (std.enums.values(agent.Provider), &found) |provider, *one| one.* = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, executable),
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        };
        return AgentSession.createWithAll(allocator, &self.project, .{ .accounts_place = try self.place() }, found);
    }

    /// A project's own file.
    fn text(self: *Fixture, path: []const u8) ![]const u8 {
        return self.project.readFile(self.arena.allocator(), path, 1 << 16);
    }

    fn active(self: *Fixture) !agent.state_file.State {
        const parsed = try agent.state_file.parseState(self.arena.allocator(), try self.text(agent.state_file.state_file));
        return parsed.value;
    }
};

test "accounts: a project of 1.0.2 goes on with its old conversation, and a new one begins with the account used last" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile(agent.state_file.state_file,
        \\{"session_id":"old-one","provider":"claude","model":"a-model","cost_usd":0.5}
    );
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    try accounts.choose(allocator, io, try fixture.place(), try fixture.join("another-game"), .claude, work);
    {
        const session = try fixture.open();
        defer session.destroy();
        try expect(session.accountStopped() == null);
        try expect(session.accounts.idOf(.claude) == null);
        try expect(session.accounts.of(.claude) == null);
        var saved = session.loadState();
        defer saved.deinit();
        try expectEqualStrings("old-one", saved.session_id.?);
    }
    // The same project with nothing said in it yet.
    try fixture.project.writeFile(agent.state_file.state_file, "{\"provider\":\"claude\"}");
    const session = try fixture.open();
    defer session.destroy();
    try expectEqualStrings(work, session.accounts.idOf(.claude).?);
    try expectEqualStrings(try fixture.join("home/.claude-work"), session.accounts.of(.claude).?.account.folder);
    try expectEqualStrings("Work", session.accounts.nameOf(.claude));
}

test "accounts: each keeps its own conversation, and one that shares the folder goes on with the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    const quiet = try fixture.save(.{ .agent = .claude, .name = "Quiet", .variables = &.{.{ .name = "DISABLE_TELEMETRY", .value = "1" }} });
    const session = try fixture.open();
    defer session.destroy();
    try session.rememberSessionId("the-usual-one");
    try session.saveState();

    try expectEqual(.its_own, try session.switchAccount(.claude, work));
    try expect(session.session_id == null);
    try expect(session.looking);
    try session.rememberSessionId("the-one-at-work");
    try session.saveState();
    // Another zigame, which knows no accounts, finds no conversation it can't go on with:
    // the usual one's is where it always was.
    const active = try fixture.active();
    try expect(active.session_id == null and active.model == null and active.model_choice == null);
    try expectEqualStrings("claude", active.provider);
    try expectEqualStrings(work, active.account.?);
    try expect(std.mem.indexOf(u8, try fixture.text(".zigame/agent-claude.json"), "the-usual-one") != null);

    try expectEqual(.its_own, try session.switchAccount(.claude, "claude"));
    try expectEqualStrings("the-usual-one", session.session_id.?);
    try expectEqual(.nothing, try session.switchAccount(.claude, "claude"));
    try expectEqual(.same_conversation, try session.switchAccount(.claude, quiet));
    try expectEqualStrings("the-usual-one", session.session_id.?);
    // And back at work its own is still there.
    try expectEqual(.its_own, try session.switchAccount(.claude, work));
    try expectEqualStrings("the-one-at-work", session.session_id.?);
}

test "accounts: a chosen account that is gone starts nothing until the person chooses" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work" });
    {
        const session = try fixture.open();
        defer session.destroy();
        _ = try session.switchAccount(.claude, work);
        try session.rememberSessionId("the-one-at-work");
        try session.saveState();
    }
    try accounts.remove(allocator, io, try fixture.place(), work);
    const session = try fixture.open();
    defer session.destroy();
    try session.setMcpUrl("http://127.0.0.1:9/mcp");
    try expectEqualStrings("Work is no longer set up. Choose which account Claude Code uses here.", session.accountStopped().?);
    try expectError(error.AccountStopped, session.spawn());
    try expectError(error.AccountStopped, session.restart());
    try expect(session.spawns == 0);
    // Codex has nothing to do with it.
    try expect(session.accounts.stopped(.codex) == null);
    _ = try session.switchAccount(.claude, "claude");
    try expect(session.accountStopped() == null);
    try expect(session.session_id == null);
    try expect(!session.accounts.canStillBeChosen(.claude));
}

test "accounts: one that is removed while its project is open takes its conversation along, not the next account's place" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    const session = try fixture.open();
    defer session.destroy();
    try session.rememberSessionId("the-usual-one");
    try session.saveState();
    _ = try session.switchAccount(.claude, work);
    session.looking = false;
    _ = session.followAccounts(false);
    try session.rememberSessionId("the-one-at-work");
    try session.saveState();
    try expect(session.hasConversation());

    try accounts.remove(allocator, io, try fixture.place(), work);
    try expect(session.followAccounts(false));
    try expectEqual(.its_own, try session.switchAccount(.claude, "claude"));
    try expectEqualStrings("the-usual-one", session.session_id.?);
    var saved = session.loadState();
    defer saved.deinit();
    try expectEqualStrings("the-usual-one", saved.session_id.?);
}

test "accounts: one that is chosen for an open project at another door goes on with its own conversation, or with the same in one folder" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    const home = try fixture.save(.{ .agent = .claude, .name = "Home", .folder = "~/.claude-home" });
    const quiet = try fixture.save(.{ .agent = .claude, .name = "Quiet", .folder = "~/.claude-home", .variables = &.{.{ .name = "DISABLE_TELEMETRY", .value = "1" }} });
    const session = try fixture.open();
    defer session.destroy();
    for ([_][2][]const u8{ .{ home, "the-one-at-home" }, .{ work, "the-one-at-work" } }) |one| {
        _ = try session.switchAccount(.claude, one[0]);
        try session.rememberSessionId(one[1]);
        try session.saveState();
    }
    _ = session.followAccounts(false);
    // `zigame agent-setup claude use --account Home`, or another window with this project.
    for ([_][2][]const u8{ .{ home, "the-one-at-home" }, .{ quiet, "the-one-at-home" }, .{ work, "the-one-at-work" } }) |one| {
        try accounts.choose(allocator, io, try fixture.place(), session.project.root, .claude, one[0]);
        changedElsewhere(session);
        try expect(session.followAccounts(false));
        try expectEqualStrings(one[0], session.accounts.idOf(.claude).?);
        try expectEqualStrings(one[1], session.session_id.?);
        // It is what the agent resumes, and no other account's file is written over.
        var saved = session.loadState();
        defer saved.deinit();
        try expectEqualStrings(one[1], saved.session_id.?);
    }
}

/// As if what was changed last had been changed by another zigame: this one has counted
/// nothing, and only the files are others.
fn changedElsewhere(session: *AgentSession) void {
    session.accounts.generation = accounts.generation();
    session.accounts.look_every_ms = 0;
}

test "accounts: one that another window removes or gives another key is not used on in this one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const token: [1]agent.account.Variable = .{.{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "a-secret-value", .secret = true }};
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .variables = &token });
    const session = try fixture.open();
    defer session.destroy();
    _ = try session.switchAccount(.claude, work);
    session.looking = false;
    _ = session.followAccounts(false);
    changedElsewhere(session);
    try expect(!session.followAccounts(false));

    // The key alone: only the file of the secrets says something else.
    var other = token;
    other[0].value = "another-value";
    _ = try fixture.save(.{ .id = work, .agent = .claude, .name = "Work", .variables = &other });
    changedElsewhere(session);
    try expect(!session.followAccounts(true));
    try expect(session.followAccounts(false));
    try expect(!session.followAccounts(false));

    // By a hand, which leaves the file of the accounts as it is.
    const secrets_file = "settings/" ++ accounts.secrets_name;
    const secrets = try fixture.tmp.dir.readFileAlloc(io, secrets_file, fixture.arena.allocator(), .limited(1 << 16));
    try expect(std.mem.indexOf(u8, secrets, "another-value") != null);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = secrets_file, .data = try std.mem.replaceOwned(u8, fixture.arena.allocator(), secrets, "another-value", "a-value-typed-in") });
    changedElsewhere(session);
    try expect(session.followAccounts(false));

    try accounts.remove(allocator, io, try fixture.place(), work);
    changedElsewhere(session);
    try expect(session.followAccounts(false));
    try expect(std.mem.startsWith(u8, session.accountStopped().?, "Work is no longer set up."));
    try expect(session.accounts.of(.claude) == null);
    // Looked at now and then, not in every frame.
    session.accounts.look_every_ms = 1000 * 60 * 60;
    _ = try fixture.save(.{ .agent = .claude, .name = "Home" });
    session.accounts.generation = accounts.generation();
    try expect(!session.accounts.isBehind());
}

test "accounts: a project that is open and has said nothing yet keeps its account when another project chooses one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work" });
    const home = try fixture.save(.{ .agent = .claude, .name = "Home" });
    try accounts.choose(allocator, io, try fixture.place(), try fixture.join("another-game"), .claude, work);
    const session = try fixture.open();
    defer session.destroy();
    try expectEqualStrings(work, session.accounts.idOf(.claude).?);
    for ([_][]const u8{ home, "claude" }) |chosen| {
        try accounts.choose(allocator, io, try fixture.place(), try fixture.join("another-game"), .claude, chosen);
        changedElsewhere(session);
        try expect(!session.followAccounts(false));
        try expectEqualStrings(work, session.accounts.idOf(.claude).?);
    }
    // Removed, it is not replaced by another either.
    try accounts.remove(allocator, io, try fixture.place(), work);
    changedElsewhere(session);
    try expect(session.followAccounts(false));
    try expect(std.mem.startsWith(u8, session.accountStopped().?, "Work is no longer set up."));
}

test "accounts: a file that is damaged while Work's chat is open leaves the usual one its own conversation" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    const session = try fixture.open();
    defer session.destroy();
    try session.rememberSessionId("the-usual-one");
    try session.saveState();
    _ = try session.switchAccount(.claude, work);
    try session.rememberSessionId("the-one-at-work");
    try session.saveState();
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "settings/" ++ accounts.file_name, .data = "{\"zigame_agents\":1,\"accounts\":[" });
    session.readAccounts();
    try expect(session.accountStopped() != null);
    try session.switchProvider(.codex);
    const kept = try fixture.text(".zigame/agent-claude.json");
    try expect(std.mem.indexOf(u8, kept, "the-usual-one") != null and std.mem.indexOf(u8, kept, "the-one-at-work") == null);
}

test "accounts: a secret without its value stops the start, and the line names the variable" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "a-secret-value", .secret = true }} });
    try accounts.choose(allocator, io, try fixture.place(), fixture.project.root, .claude, work);
    try std.Io.Dir.cwd().deleteFile(io, try fixture.join("settings/" ++ accounts.secrets_name));
    const session = try fixture.open();
    defer session.destroy();
    try session.setMcpUrl("http://127.0.0.1:9/mcp");
    try expectEqualStrings("Work can't start. The secret value of ANTHROPIC_AUTH_TOKEN is not on this computer. Enter it again.", session.accountStopped().?);
    try expectError(error.AccountStopped, session.spawn());
    try expect(session.accounts.of(.claude) == null);
}

test "accounts: a project's file can't choose one, and the account zigame began with itself is known again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work" });
    try fixture.project.writeFile(agent.state_file.state_file, try std.fmt.allocPrint(fixture.arena.allocator(), "{{\"provider\":\"claude\",\"account\":\"{s}\"}}", .{work}));
    {
        const session = try fixture.open();
        defer session.destroy();
        try expect(std.mem.startsWith(u8, session.accountStopped().?, "This project's files name your account Work"));
        // Nothing is wrong with it: it stands among the answers.
        try expect(session.accounts.canStillBeChosen(.claude));
    }
    // A new project that begins with the account used last, and has said something.
    try accounts.choose(allocator, io, try fixture.place(), try fixture.join("another-game"), .claude, work);
    try fixture.project.writeFile(agent.state_file.state_file, "{\"provider\":\"claude\"}");
    {
        const session = try fixture.open();
        defer session.destroy();
        try session.rememberSessionId("the-one-at-work");
        try session.saveState();
    }
    // Used elsewhere since, with the usual account.
    try accounts.choose(allocator, io, try fixture.place(), try fixture.join("another-game"), .claude, "claude");
    const session = try fixture.open();
    defer session.destroy();
    try expect(session.accountStopped() == null);
    try expectEqualStrings(work, session.accounts.idOf(.claude).?);
    var saved = session.loadState();
    defer saved.deinit();
    try expectEqualStrings("the-one-at-work", saved.session_id.?);
}

test "accounts: one that is changed counts once its agent is idle, and one that is removed ends it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const work = try fixture.save(.{ .agent = .claude, .name = "Work" });
    const session = try fixture.open();
    defer session.destroy();
    _ = try session.switchAccount(.claude, work);
    session.looking = false;
    _ = session.followAccounts(false);
    try expect(!session.followAccounts(false));

    // A name starts nothing anew.
    _ = try fixture.save(.{ .id = work, .agent = .claude, .name = "At work" });
    try expect(!session.followAccounts(false));
    try expectEqualStrings("At work", session.accounts.nameOf(.claude));

    const program = if (is_windows) "own.exe" else "own";
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = program, .data = "", .flags = .{ .permissions = .executable_file } });
    _ = try fixture.save(.{ .id = work, .agent = .claude, .name = "At work", .program = try fixture.join(program) });
    try expect(!session.followAccounts(true));
    try expect(!session.looking);
    try expect(session.followAccounts(false));
    try expect(session.looking);
    try expectEqualStrings(try fixture.join(program), session.discovery().executable.?);

    try accounts.remove(allocator, io, try fixture.place(), work);
    try expect(session.followAccounts(false));
    try expect(std.mem.startsWith(u8, session.accountStopped().?, "At work is no longer set up."));
    // Its program is nobody's now: the one that is found is looked for.
    try expect(session.discovery().executable == null);
}

test "accounts: a file of a later zigame is left alone, and the agent as it is found can still be chosen" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const later = "{\"zigame_agents\":2,\"something\":\"new\"}";
    try fixture.tmp.dir.createDirPath(io, "settings");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "settings/" ++ accounts.file_name, .data = later });
    const session = try fixture.open();
    defer session.destroy();
    try expect(std.mem.startsWith(u8, session.accountStopped().?, "A newer zigame keeps your accounts"));
    _ = try session.switchAccount(.claude, "claude");
    try expect(session.accountStopped() == null);
    try expect(session.accounts.of(.claude) == null);
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, try fixture.join("settings/" ++ accounts.file_name), fixture.arena.allocator(), .limited(4096));
    try expectEqualStrings(later, kept);
}

test "accounts: the agent that starts is the chosen account's: its folder and its variables" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const script = if (is_windows)
        "@echo off\r\n>\"%STAND_IN_ANSWER%\" echo %CLAUDE_CONFIG_DIR% %STAND_IN_TOKEN%\r\n"
    else
        "#!/bin/sh\necho \"$CLAUDE_CONFIG_DIR $STAND_IN_TOKEN\" > \"$STAND_IN_ANSWER\"\n";
    const program = if (is_windows) "claude.cmd" else "claude";
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = program, .data = script, .flags = .{ .permissions = .executable_file } });
    const answer = try fixture.join("answer.txt");
    const work = try fixture.save(.{ .agent = .claude, .name = "Work", .folder = "~/.claude-work", .variables = &.{
        .{ .name = "STAND_IN_ANSWER", .value = answer },
        .{ .name = "STAND_IN_TOKEN", .value = "token-of-work", .secret = true },
    } });
    const session = try fixture.openWith(try fixture.join(program));
    defer session.destroy();
    try session.setMcpUrl("http://127.0.0.1:9/mcp");
    _ = try session.switchAccount(.claude, work);
    try session.spawn();
    const wanted = try std.fmt.allocPrint(fixture.arena.allocator(), "{s} token-of-work", .{try fixture.join("home/.claude-work")});
    for (0..6000) |_| {
        const said = std.Io.Dir.cwd().readFileAlloc(io, answer, fixture.arena.allocator(), .limited(4096)) catch "";
        if (std.mem.trim(u8, said, " \r\n").len > 0) {
            try expectEqualStrings(wanted, std.mem.trim(u8, said, " \r\n"));
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.NeverStarted;
}

test "accounts: Codex's helpers in lanes run with the account of the chat" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const script = if (is_windows) "@echo off\r\n" else "#!/bin/sh\n";
    const program = if (is_windows) "codex.cmd" else "codex";
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = program, .data = script, .flags = .{ .permissions = .executable_file } });
    const work = try fixture.save(.{ .agent = .codex, .name = "Work", .folder = "~/.codex-work" });
    // None is started here, so neither the engine nor a lane's worker is ever called.
    const lanes = try CodexLanes.create(allocator, io, .{
        .ops = .{ .ctx = undefined, .vtable = undefined },
        .router = .{ .ctx = undefined, .vtable = undefined },
        .project_root = fixture.project.root,
    });
    defer lanes.destroy();
    const session = try fixture.openWith(try fixture.join(program));
    defer session.destroy();
    session.useCodexLanes(lanes);
    try session.setMcpUrl("http://127.0.0.1:9/mcp");
    _ = try session.switchAccount(.codex, work);
    try session.spawn();
    const theirs = lanes.base.?.set_up orelse return error.HelpersHaveNoAccount;
    try expectEqualStrings(work, theirs.account.id);
    try expectEqualStrings(try fixture.join("home/.codex-work"), theirs.account.folder);
}
