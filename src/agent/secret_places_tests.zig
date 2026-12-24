//! **One marker word in a secret, looked for wherever a person or an agent can read**: the
//! log, a crash report, the list of accounts, an error's words, a project's files, what a
//! program prints, and the environment of whatever else zigame starts. (The editor's own
//! screen: `editor/accounts_settings_tests.zig`.)
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const accounts = @import("accounts.zig");
const api = @import("api.zig");
const claude = @import("claude.zig");
const crash_report = @import("../util/crash_report.zig");
const folder_walk = @import("../util/folder_walk.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const program_path = @import("../util/program_path.zig");
const stand_ins = @import("setup_stand_ins.zig");
const Patience = @import("../harness/patience.zig").Patience;
const Person = @import("../cli/agent_accounts_command_tests.zig").Person;
const Project = @import("../project/project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

const marker = "marker-of-a-secret";

/// Prints its key where a chat's lines and where its errors come from.
const teller = if (is_windows)
    "@echo off\r\necho the key is %EXTRA_TOKEN%\r\necho the key is %EXTRA_TOKEN%>&2\r\n"
else
    "#!/bin/sh\necho \"the key is $EXTRA_TOKEN\"\necho \"the key is $EXTRA_TOKEN\" >&2\nwhile read line; do :; done\n";

fn expectHidden(what: []const u8, text: []const u8) !void {
    if (std.mem.indexOf(u8, text, marker) == null) return;
    std.debug.print("{s} says the secret\n", .{what});
    return error.SecretIsRead;
}

test "the value of a secret stands in nothing that can be read" {
    var computer = try stand_ins.StandIn.init();
    defer computer.deinit();
    const arena = computer.arena.allocator();
    const below = try std.fs.path.join(arena, &.{ "bin", stand_ins.nameOf(.claude) });
    try computer.write(below, teller);
    const executable = try computer.join(below);
    const place: accounts.Place = .{ .folder = try computer.join("settings"), .home = computer.path };
    const saved = try accounts.save(allocator, io, place, .{ .agent = .claude, .name = "Work", .program = executable, .variables = &.{.{ .name = "EXTRA_TOKEN", .value = marker, .secret = true }} });
    defer allocator.free(saved.done);
    var project = try Project.createWithOptions(allocator, try computer.join("game"), "empty", "My Game", .{ .git = false });
    defer project.deinit();
    try accounts.choose(allocator, io, place, project.root, .claude, saved.done);
    var book = try accounts.read(allocator, io, place);
    defer book.deinit();
    const ready = try accounts.ready(allocator, io, place, book.find(saved.done).?);
    const set_up = ready.set_up;
    defer set_up.release();

    // What the program prints, as the chat gets it.
    {
        const host = try claude.ClaudeHost.create(allocator, .{});
        defer host.destroy();
        try host.host().spawn(.{ .provider = .claude, .executable = executable, .cwd = project.root, .mcp_url = "http://127.0.0.1:1/mcp", .set_up = set_up });
        var patience: Patience = .start(io, "what the program prints");
        var heard = false;
        while (!heard) : (try std.Io.sleep(io, .fromMilliseconds(10), .awake)) {
            const events = try host.host().poll(allocator);
            defer host.host().freeEvents(allocator, events);
            for (events) |event| switch (event) {
                .stderr_line => |line| {
                    try expectHidden("a line of the program", line);
                    heard = heard or std.mem.indexOf(u8, line, "the key is ******") != null;
                },
                else => {},
            };
            _ = patience.due();
        }
    }

    // zigame's own log, which the agent reads too.
    log_buffer.record(.warn, .agent, "it answered {s}", .{marker});
    {
        const lines = log_buffer.lock();
        defer lines.unlock();
        for (0..lines.len()) |index| {
            const entry = lines.get(index);
            try expectHidden("the log", entry.text[0..entry.len]);
        }
        try expect(lines.len() > 0);
    }

    // A crash report.
    var report: std.Io.Writer.Allocating = .init(allocator);
    defer report.deinit();
    try crash_report.writeReport(&report.writer, .{ .message = "the key is " ++ marker, .os = "test", .when = "now", .stack = marker ++ " at a line\n" }, &.{});
    try expectHidden("a crash report", report.written());
    try expect(std.mem.indexOf(u8, report.written(), "****** at a line") != null);

    // `zigame agent-setup accounts`, in both forms.
    const person: Person = .{ .computer = &computer };
    for ([_][]const []const u8{ &.{}, &.{"--json"} }) |words| {
        const said = try person.says(0, .accounts, null, words);
        try expectHidden("the list of accounts", said);
        try expect(std.mem.indexOf(u8, said, "EXTRA_TOKEN") != null);
    }

    // What is said of a value that can't be kept.
    const refused = try accounts.save(allocator, io, place, .{ .agent = .claude, .name = "Two", .variables = &.{.{ .name = "EXTRA_TOKEN", .value = marker ++ "\n" ++ marker, .secret = true }} });
    var sentence: [account_mod.max_sentence]u8 = undefined;
    try expectHidden("an error", refused.problem.sentence(&sentence));

    // What a game, and any other program zigame starts, inherits.
    var environ = try program_path.readEnviron(allocator);
    defer environ.deinit();
    for (environ.values()) |value| try expectHidden("the environment", value);

    // The project's files, and the person's list of accounts.
    var game = try computer.tmp.dir.openDir(io, "game", .{ .iterate = true });
    defer game.close(io);
    var walker = try game.walk(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| if (entry.kind == .file) {
        const text = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(1 << 24));
        defer allocator.free(text);
        try expectHidden(entry.path, text);
    };
    try expectHidden("the list's own file", try computer.tmp.dir.readFileAlloc(io, "settings/" ++ accounts.file_name, arena, .limited(1 << 20)));
}
