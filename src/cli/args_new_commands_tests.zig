//! Tests for the version a command came with (`new_commands.zig`): the table
//! against each release's frozen surface, and what a typed line says of it.
//!
//! Named after `args.zig`, which every new command and flag changes: the checks
//! of a change take the tests of its files' own names among the first
//! (docs/TESTING.md, "The tests nearest a change").
const std = @import("std");
const new_commands = @import("new_commands.zig");
const releases = @import("../surface/releases.zig");
const surface = @import("../surface/surface.zig");
const version = @import("../version.zig");

const New = new_commands.New;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Names = std.StringHashMapUnmanaged(void);

/// The names of a surface: its lines up to what they say of each.
fn namesOf(arena: std.mem.Allocator, text: []const u8) !Names {
    var names: Names = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try names.put(arena, line[0 .. std.mem.indexOfScalar(u8, line, '\t') orelse line.len], {});
    return names;
}

/// What every release took although its own `--help` did not name it, so its surface does not
/// either. A row for one would have a line turned down there that works.
const never_named = [_][]const u8{"flag aside list --json"};

fn wasNeverNamed(name: []const u8) bool {
    for (never_named) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

/// Whether the table says that release `engine` lacks `command`, or `flag` of it.
fn isSaid(engine: []const u8, command: []const u8, flag: ?[]const u8) bool {
    for (new_commands.table) |row| {
        if (!row.isLackedBy(engine) or !std.mem.startsWith(u8, command, row.command)) continue;
        if (command.len != row.command.len and command[row.command.len] != ' ') continue;
        if (row.alone and (command.len != row.command.len or flag == null)) continue;
        if (row.flag) |own| if (flag == null or !std.mem.eql(u8, own, flag.?)) continue;
        return true;
    }
    return false;
}

test "new_commands: each command and flag that a release lacks has its row, and nothing that the release has" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const today = try namesOf(arena, try surface.declared(arena));
    var wrong: usize = 0;
    for (releases.all) |release| {
        const had = try namesOf(arena, release.surface);
        var names = today.keyIterator();
        while (names.next()) |name| {
            var command: []const u8 = undefined;
            var flag: ?[]const u8 = null;
            if (std.mem.startsWith(u8, name.*, "command ")) {
                command = name.*["command ".len..];
            } else if (std.mem.startsWith(u8, name.*, "flag ")) {
                const last = std.mem.lastIndexOfScalar(u8, name.*, ' ').?;
                command = name.*["flag ".len..last];
                flag = name.*[last + 1 ..];
                // It came with its command.
                if (!had.contains(try std.fmt.allocPrint(arena, "command {s}", .{command}))) continue;
            } else continue;
            const lacks = !had.contains(name.*) and !wasNeverNamed(name.*);
            if (isSaid(release.version, command, flag) == lacks) continue;
            wrong += 1;
            std.debug.print("zigame {s} {s} `{s}{s}{s}`\n", .{ release.version, if (lacks) "lacks" else "has", command, if (flag != null) " " else "", flag orelse "" });
        }
    }
    if (wrong == 0) return;
    std.debug.print("Give a command or flag that a release lacks a row in src/cli/new_commands.zig, with the version it comes with, and one that the release has none.\n", .{});
    return error.WrongNewCommands;
}

test "new_commands: a row is a command or a flag of today's, from this version or one before it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const today = try namesOf(arena, try surface.declared(arena));
    var ours = version.semantic;
    ours.pre = null;
    for (new_commands.table) |row| {
        errdefer std.debug.print("the row of `{f}`\n", .{row});
        const name = if (row.flag) |flag| try std.fmt.allocPrint(arena, "flag {s} {s}", .{ row.command, flag }) else try std.fmt.allocPrint(arena, "command {s}", .{row.command});
        try expect(today.contains(name));
        const since = try std.SemanticVersion.parse(row.since);
        try expect(since.order(ours) != .gt);
        if (row.not_yet_in) |last| {
            var without = try std.SemanticVersion.parse(last);
            try expect(without.pre != null and without.order(since) == .lt);
            without.pre = null;
            try expectEqual(.eq, without.order(since));
        }
    }
}

fn expectLacked(wanted: ?[]const u8, engine: []const u8, typed: []const []const u8) !void {
    errdefer std.debug.print("zigame {s}, asked for {s} …\n", .{ engine, typed[0] });
    const found = new_commands.lackedBy(&new_commands.table, engine, typed) orelse return expectEqual(null, wanted);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings(wanted orelse "", try std.fmt.bufPrint(&buffer, "{f}", .{found}));
}

test "new_commands: a typed line lacks what its command or one of its flags lacks, wherever they stand in it" {
    try expectLacked("checkpoint", "1.0.1", &.{ "checkpoint", "game", "before the boss" });
    try expectLacked("checkpoint", "1.0.1", &.{ "--json", "checkpoint", "game", "before the boss" });
    try expectLacked("player", "1.0.0", &.{ "player", "game", "set", "difficulty", "easy" });
    try expectLacked("scene edit", "1.0.0", &.{ "scene", "game", "edit", "-" });
    try expectLacked("input rumble", "1.0.0", &.{ "input", "game", "rumble", "hit", "rm" });
    try expectLacked("capture --progress", "1.0.0", &.{ "capture", "game", "--fps", "30", "--progress" });
    try expectLacked("rumble --left", "1.0.0", &.{ "rumble", "game", "--left=0.5" });
    try expectLacked("ui lint --live", "1.0.0", &.{ "ui", "lint", "game", "--live" });
    try expectLacked("screenshot --view", "1.0.0", &.{ "screenshot", "game", "--view", "overdraw" });
    try expectLacked("perf <dir>", "1.0.0", &.{ "perf", "game" });
    try expectLacked("aside delete", "1.0.0", &.{ "aside", "game", "delete", "ffa9c72", "--json" });
    try expectLacked("perf <dir>", "1.0.0", &.{ "perf", "--memory", "game", "--frames", "600", "--json" });
    // What that version has, and a folder called like a new command.
    try expectLacked(null, "1.0.0", &.{ "screenshot", "game", "--debug", "all" });
    try expectLacked(null, "1.0.0", &.{ "perf", "game", "ls" });
    try expectLacked(null, "1.0.0", &.{ "aside", "game", "list", "--json" });
    try expectLacked(null, "1.0.0", &.{ "perf", "game", "set", "{\"budget_ms\":33.3}" });
    try expectLacked(null, "1.0.0", &.{ "rumble", "game", "--low", "0.5" });
    try expectLacked(null, "1.0.0", &.{ "scene", "edit", "ls" });
    try expectLacked(null, "1.0.0", &.{ "input", "context", "ls" });
    try expectLacked(null, "1.0.0", &.{ "check", "checkpoint" });
}

test "new_commands: what came after the first pre-release of 1.1.0 says the last one without it" {
    // All that 1.1.0-rc.1 had already. It is out, so nothing is added here.
    const had = [_][]const u8{
        "animation",       "engine",            "limbs",
        "scene edit",      "scene read",        "scene unpack",
        "ui dump --live",  "ui lint --live",    "ui shots --live",
        "update apply",    "update finish-msi", "update new-key",
        "update rollback", "update sign",       "upgrade",
    };
    var left: usize = had.len;
    var buffer: [64]u8 = undefined;
    for (new_commands.table) |row| {
        if (row.not_yet_in != null or !std.mem.eql(u8, row.since, "1.1.0")) continue;
        const name = try std.fmt.bufPrint(&buffer, "{f}", .{row});
        for (had) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else {
            std.debug.print("1.1.0-rc.1 did not have `{s}`: give its row the last pre-release without it (`.not_yet_in`)\n", .{name});
            return error.NoLastPreRelease;
        }
        left -= 1;
    }
    try expectEqual(0, left);
}

test "new_commands: a pre-release that did not have it yet lacks it, and one after that may have it" {
    const checkpoint: []const []const u8 = &.{ "checkpoint", "game", "before the boss" };
    for ([_][]const u8{ "1.1.0-rc.1", "1.1.0-rc.2" }) |engine| try expectLacked("checkpoint", engine, checkpoint);
    for ([_][]const u8{ "1.1.0-rc.3", "1.1.0-rc.4", "1.1.0" }) |engine| try expectLacked(null, engine, checkpoint);
    const player: []const []const u8 = &.{ "player", "game", "ls" };
    for ([_][]const u8{ "1.1.0-rc.1", "1.1.0-rc.3" }) |engine| try expectLacked("player", engine, player);
    for ([_][]const u8{ "1.1.0-rc.4", "1.1.0-rc.10", "1.1.0" }) |engine| try expectLacked(null, engine, player);
    // What the first of them had.
    try expectLacked(null, "1.1.0-rc.1", &.{ "scene", "game", "read" });
    try expectLacked(null, "1.1.0-rc.1", &.{ "ui", "lint", "game", "--live" });
}

test "new_commands: the version it came with has it, and one nobody can read is asked itself" {
    const typed: []const []const u8 = &.{ "checkpoint", "game", "before the boss" };
    try expectLacked("checkpoint", "0.9.0", typed);
    try expectLacked("checkpoint", "1.0.9-rc.1", typed);
    for ([_][]const u8{ "1.1.0", "1.1.1", "1.2.0", "2.0.0", "yesterday" }) |engine| try expectLacked(null, engine, typed);
}

test "new_commands: a renamed command is new by its new name only" {
    const rows = [_]New{.{ .command = "scene move", .since = "1.2.0" }};
    try expect(new_commands.lackedBy(&rows, "1.1.0", &.{ "scene", "game", "move", "3", "1", "0", "2" }) != null);
    try expect(new_commands.lackedBy(&rows, "1.1.0", &.{ "scene", "game", "shift", "3", "1", "0", "2" }) == null);
}
