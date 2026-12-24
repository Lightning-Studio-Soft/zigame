//! `zigame agent-setup <agent> install`, against a stand-in for the maker's installer:
//! it ends with the program found and what comes next, or with the reason.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../agent/api.zig");
const args = @import("args.zig");
const agent_setup_command = @import("agent_setup_command.zig");
const git_process = @import("../util/git_process.zig");
const maker_install = @import("../agent/maker_install.zig");
const program_path = @import("../util/program_path.zig");
const setup_git = @import("../agent/setup_git.zig");
const ctrl_c = @import("../util/ctrl_c.zig");
const ctrl_c_tests = @import("../util/ctrl_c_tests.zig");
const ThisComputer = @import("../ops/this_computer.zig");
const stand_ins = @import("../agent/setup_stand_ins.zig");
const StandIn = stand_ins.StandIn;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

fn expectSaid(said: []const u8, words: []const []const u8) !void {
    for (words) |one| if (std.mem.find(u8, said, one) == null) {
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ one, said });
        return error.NotSaid;
    };
}

fn install(computer: *StandIn, posix: []const u8, windows: []const u8, out: *std.Io.Writer) !u8 {
    return installOne(computer, .claude, posix, windows, out);
}

fn installOne(computer: *StandIn, provider: api.Provider, posix: []const u8, windows: []const u8, out: *std.Io.Writer) !u8 {
    try computer.tmp.dir.createDirPath(io, "temp");
    return agent_setup_command.install(testing.allocator, io, provider, .{
        .homes = computer.homes(),
        .argv = try computer.installer(posix, windows),
        .needs_free_mb = 1,
        .free_bytes = 1 << 40,
        .temp_dir = try computer.join("temp"),
    }, try computer.options(), out);
}

test "agent_setup: the installer runs, the program is found off the PATH, and its sign-in comes next" {
    var computer = try StandIn.init();
    defer computer.deinit();
    // What the installer brings, waiting in a folder nobody looks in.
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false, .folder = "stock" });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const code = try install(&computer,
        \\mkdir -p "$home_folder/.local/bin" && cp "$home_folder/stock/claude" "$home_folder/.local/bin/claude"
    ,
        \\New-Item -ItemType Directory -Force "$home_folder\.local\bin" | Out-Null; Copy-Item "$home_folder\stock\claude.cmd" "$home_folder\.local\bin\claude.cmd"
    , &out.writer);
    try testing.expectEqual(agent_setup_command.exit_ok, code);
    try expectSaid(out.written(), &.{ "https://claude.ai/install.", " MB", "Claude Code is installed: ", "2.1.357", "zigame agent-setup claude sign-in" });
}

test "agent_setup: one that is here already, or came another way, is not installed a second time" {
    for ([_]struct { provider: api.Provider = .claude, version: []const u8, broken: bool = false, code: u8, says: []const []const u8 }{
        .{ .version = "2.1.357 (Claude Code)", .code = agent_setup_command.exit_ok, .says = &.{ "Claude Code is here already: ", "Claude Code is ready." } },
        // Too old, in a folder no installer of its maker's writes to.
        .{ .provider = .codex, .version = "codex-cli 0.30.0", .code = agent_setup_command.exit_failure, .says = &.{ "too old for zigame", "update it the way it was installed" } },
        // The same, and it does not even start: still not ours to put a second one beside.
        .{ .provider = .codex, .version = "", .broken = true, .code = agent_setup_command.exit_failure, .says = &.{"does not start"} },
    }) |case| {
        errdefer std.debug.print("version {s}\n", .{case.version});
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.put(case.provider, .{ .version = case.version, .broken = case.broken });
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(case.code, try installOne(&computer, case.provider, "echo ran > \"$home_folder/ran\"", "Set-Content \"$home_folder\ran\" ran", &out.writer));
        try expectSaid(out.written(), case.says);
        try expect(!computer.exists("ran"));
    }
}

test "agent_setup: an installer that says it is done and brought nothing is told so" {
    var computer = try StandIn.init();
    defer computer.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(agent_setup_command.exit_failure, try install(&computer, "exit 0", "exit 0", &out.writer));
    try expectSaid(out.written(), &.{"the program is not where it should be"});
}

test "agent_setup: a failure ends with one sentence, and the installer's own words under it" {
    var computer = try StandIn.init();
    defer computer.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(agent_setup_command.exit_failure, try install(&computer, "echo 'curl: (6) Could not resolve host: x'; exit 1", "Write-Output 'curl: (6) Could not resolve host: x'; exit 1", &out.writer));
    try expectSaid(out.written(), &.{ "zigame could not reach claude.ai", "Its installer said:", "Could not resolve host" });
}

/// Ctrl+C as Windows' console hands it on, once `computer` has what the installer brought.
fn pressLater(computer: *StandIn) void {
    if (!is_windows) return;
    for (0..6000) |_| {
        if (computer.exists("began")) break;
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch return;
    }
    _ = ctrl_c.noteForTest(0);
}

test "agent_setup: Ctrl+C stops the installer and takes away what it brought" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, ".claude/downloads");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const heard: ctrl_c_tests.Heard = .begin();
    defer heard.restore();
    const presser = try std.Thread.spawn(.{}, pressLater, .{&computer});
    defer presser.join();
    // The terminal's Ctrl+C reaches zigame; the installer has a group of its own.
    const code = try install(&computer,
        \\hold "$home_folder/.claude/downloads/claude-9.9.9" 5
        \\kill -INT $PPID
        \\sleep 60
        \\echo late > "$home_folder/late"
    ,
        \\$loaded = hold "$home_folder\.claude\downloads\claude-9.9.9" 5; Set-Content "$home_folder\began" x; Start-Sleep 60; Set-Content "$home_folder\late" late
    , &out.writer);
    try testing.expectEqual(agent_setup_command.exit_failure, code);
    try expectSaid(out.written(), &.{"Nothing was installed"});
    try expect(!computer.exists(".claude/downloads/claude-9.9.9") and !computer.exists("late"));
    try expect(!ctrl_c.isFollowed());
}

test "agent_setup: the command line takes an agent and what to do with it" {
    const line = try args.parse(&.{ "agent-setup", "codex", "install" });
    try testing.expectEqual(args.Command.agent_setup, line.command);
    try testing.expectEqual(.codex, line.setup_agent.?);
    try testing.expectEqual(args.SetupAction.install, line.setup_action.?);
    try testing.expectEqual(args.SetupAction.@"sign-in", (try args.parse(&.{ "agent-setup", "agy", "sign-in" })).setup_action.?);
    try expect((try args.parse(&.{"agent-setup"})).setup_agent == null);
    try testing.expectError(error.UnknownSetupAgent, args.parse(&.{ "agent-setup", "copilot" }));
    try testing.expectError(error.UnknownSetupAction, args.parse(&.{ "agent-setup", "codex", "delete" }));
    try testing.expectError(error.UnknownCommand, args.parse(&.{"agent_setup"}));
    try testing.expectEqual(args.Command.doctor, (try args.parse(&.{ "doctor", "--json" })).command);
}

test "agent_setup: git is looked for, brought by this system's way, and found" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, "temp");
    try computer.tmp.dir.createDirPath(io, "here");
    const where: git_process.Where = .{ .path = try computer.join("here"), .program_files = try computer.join("none"), .local_app_data = try computer.join("local") };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // Only looked for: what is lost, and the command that brings it. Nothing has run.
    try testing.expectEqual(agent_setup_command.exit_ok, try agent_setup_command.git(testing.allocator, io, false, .{ .way = .install, .where = where }, &out.writer));
    try expectSaid(out.written(), &.{ setup_git.lost, "MB from github.com", "zigame agent-setup git install" });
    // A Linux's own command is the person's to type.
    try testing.expectEqual(agent_setup_command.exit_failure, try agent_setup_command.git(testing.allocator, io, true, .{ .way = .command, .where = where }, &out.writer));
    try expectSaid(out.written(), &.{setup_git.any_manager});
    // Apple's window goes on by itself.
    try testing.expectEqual(agent_setup_command.exit_ok, try agent_setup_command.git(testing.allocator, io, true, .{ .way = .apple, .where = where, .options = .{ .argv = try computer.installer("exit 0", "exit 0") } }, &out.writer));
    try expectSaid(out.written(), &.{"press Install there"});
    // Without a window no window is spoken of: what macOS says is passed on.
    out.clearRetainingCapacity();
    const refuses = try computer.installer("echo 'xcode-select: note: Command line tools are already installed.' >&2; exit 1", "[Console]::Error.WriteLine('xcode-select: note: Command line tools are already installed.'); exit 1");
    try testing.expectEqual(agent_setup_command.exit_failure, try agent_setup_command.git(testing.allocator, io, true, .{ .way = .apple, .where = where, .options = .{ .argv = refuses } }, &out.writer));
    try expectSaid(out.written(), &.{ setup_git.apple_refused, "\n  Command line tools are already installed.\n" });
    try expect(std.mem.find(u8, out.written(), "press Install there") == null);

    const options: maker_install.Options = .{
        .homes = .{ .home = computer.path, .local_app_data = try computer.join("local") },
        .argv = try computer.installer(
            "printf '%s' \"$HTTPS_PROXY\" > \"$home_folder/seen\"; printf '#!/bin/sh\necho git version 2.50.1\n' > \"$home_folder/here/git\"; chmod +x \"$home_folder/here/git\"",
            "[IO.File]::WriteAllText(\"$home_folder\\seen\", $env:HTTPS_PROXY); Set-Content \"$home_folder\\here\\git.cmd\" '@echo git version 2.50.1'",
        ),
        .needs_free_mb = 1,
        .free_bytes = 1 << 40,
        .temp_dir = try computer.join("temp"),
    };
    program_path.forget();
    defer program_path.forget();
    const around: agent_setup_command.AroundGit = .{ .way = .install, .where = where, .options = options, .proxy = .{ .address = "http://proxy.example:8080" } };
    try testing.expectEqual(agent_setup_command.exit_ok, try agent_setup_command.git(testing.allocator, io, true, around, &out.writer));
    try expectSaid(out.written(), &.{ "Git is installed: ", "zigame start-history" });
    // It was loaded through the proxy that the system names.
    var environ = try program_path.readEnviron(testing.allocator);
    defer environ.deinit();
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings(environ.get("HTTPS_PROXY") orelse return error.NoProxy, try computer.tmp.dir.readFile(io, "seen", &buffer));
    try testing.expectEqual(agent_setup_command.exit_ok, try agent_setup_command.git(testing.allocator, io, true, around, &out.writer));
    try expectSaid(out.written(), &.{"Git is here: "});

    // One that is too old, or broken, is here and is not enough.
    for ([_][]const u8{ stand_ins.gitOf("2.17.1"), stand_ins.git_broken }, [_][]const u8{ "is version 2.17. ", "does not start" }) |text, said| {
        out.clearRetainingCapacity();
        try computer.write("here/" ++ stand_ins.git_name, text);
        try testing.expectEqual(agent_setup_command.exit_failure, try agent_setup_command.git(testing.allocator, io, true, around, &out.writer));
        try expectSaid(out.written(), &.{ said, "git-scm.com", "run this again", "here" ++ std.fs.path.sep_str ++ "git" });
        try expect(std.mem.find(u8, out.written(), "Git is here: ") == null);
    }
}

test "agent_setup: git takes install, and has nothing to sign in to" {
    const line = try args.parse(&.{ "agent-setup", "git", "install" });
    try expect(line.setup_git and line.setup_agent == null);
    try testing.expectEqual(args.SetupAction.install, line.setup_action.?);
    // What an account takes is nothing for Git, and never installs it.
    for (std.enums.values(args.SetupAction)) |action| {
        errdefer std.debug.print("agent-setup git {s}\n", .{@tagName(action)});
        if (action == .install) continue;
        // By hand: `expectError` prints a line that is taken, and crashes over its empty fields.
        if (args.parse(&.{ "agent-setup", "git", @tagName(action) })) |_| return error.Taken else |err| try testing.expectEqual(error.UnknownSetupAction, err);
    }
    // There is no agent in these words, so none of an agent's steps may take them.
    try expect(agent_setup_command.isAboutGit(line));
    try expect(agent_setup_command.isAboutGit(try args.parse(&.{ "agent-setup", "git", "install", "--json" })));
    try expect(agent_setup_command.isAboutGit(try args.parse(&.{ "agent-setup", "git" })));
    try expect(!agent_setup_command.isAboutGit(try args.parse(&.{ "agent-setup", "git", "--json" })));
    try expect(!agent_setup_command.isAboutGit(try args.parse(&.{ "agent-setup", "codex", "install" })));
}

test "agent_setup: doctor names what is missing with the same words" {
    var computer = try StandIn.init();
    defer computer.deinit();
    computer.git = .missing;
    var found = try computer.look();
    defer found.deinit();
    const around: ThisComputer = .{ .allocator = testing.allocator, .io = io, .program_folders = "", .blender = .{} };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try agent_setup_command.writeDoctor(testing.allocator, &out.writer, &found, &around);
    try expectSaid(out.written(), &.{ "Claude Code      not installed", "Git              not installed", "Without Git", "Which of these" });
}
