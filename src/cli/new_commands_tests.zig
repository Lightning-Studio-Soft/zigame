//! Tests for the version a command came with (`new_commands.zig`): the table
//! against each release's frozen surface, and what a typed line says of it.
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
            const lacks = !had.contains(name.*);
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
        try expect((try std.SemanticVersion.parse(row.since)).order(ours) != .gt);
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
    try expectLacked("perf <dir>", "1.0.0", &.{ "perf", "--memory", "game", "--frames", "600", "--json" });
    // What that version has, and a folder called like a new command.
    try expectLacked(null, "1.0.0", &.{ "screenshot", "game", "--debug", "all" });
    try expectLacked(null, "1.0.0", &.{ "perf", "game", "ls" });
    try expectLacked(null, "1.0.0", &.{ "perf", "game", "set", "{\"budget_ms\":33.3}" });
    try expectLacked(null, "1.0.0", &.{ "rumble", "game", "--low", "0.5" });
    try expectLacked(null, "1.0.0", &.{ "scene", "edit", "ls" });
    try expectLacked(null, "1.0.0", &.{ "input", "context", "ls" });
    try expectLacked(null, "1.0.0", &.{ "check", "checkpoint" });
}

test "new_commands: the version it came with has it, a pre-release of that one may, and one nobody can read is asked itself" {
    const typed: []const []const u8 = &.{ "checkpoint", "game", "before the boss" };
    try expectLacked("checkpoint", "0.9.0", typed);
    try expectLacked("checkpoint", "1.0.9-rc.1", typed);
    for ([_][]const u8{ "1.1.0", "1.1.1", "1.2.0", "2.0.0", "1.1.0-rc.1", "yesterday" }) |engine| try expectLacked(null, engine, typed);
}

test "new_commands: a renamed command is new by its new name only" {
    const rows = [_]New{.{ .command = "scene move", .since = "1.2.0" }};
    try expect(new_commands.lackedBy(&rows, "1.1.0", &.{ "scene", "game", "move", "3", "1", "0", "2" }) != null);
    try expect(new_commands.lackedBy(&rows, "1.1.0", &.{ "scene", "game", "shift", "3", "1", "0", "2" }) == null);
}
