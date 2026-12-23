//! An old command and an old flag (docs/PROJECT_FORMAT.md -> "When a name
//! changes"). The renames are made up: `scene move` was `scene shift`,
//! `version save` was `version keep`, `input haptics` was `input rumbling`,
//! `screenshot` was `picture`, and some of their flags had other names.
const std = @import("std");
const args = @import("args.zig");
const old_commands = @import("old_commands.zig");
const old_name = @import("../ecs/old_name.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const since = "1.2.0";
const made_up = [_]args.UsageLine{
    .{
        .syntax = "zigame scene <dir> move|rotate|scale <id> <x> <y> <z> [--absolute] [--space world|local]",
        .old_commands = &.{.{ .word = "scene shift", .now = "scene move", .since = since }},
        .old_flags = &.{
            .{ .word = "--fixed", .now = "--absolute", .since = since },
            .{ .word = "--frame", .now = "--space", .since = since },
            .{ .word = "--space=global", .now = "--space=world", .since = since },
        },
    },
    .{
        .syntax = "zigame version [dir] save <name> [--at <id>] | list | delete <name> [--json]",
        .old_commands = &.{ .{ .word = "version keep", .now = "version save", .since = since }, .{ .word = "version drop", .now = "version delete", .since = since } },
    },
    .{ .syntax = "zigame input <dir> haptics on|off", .old_commands = &.{.{ .word = "input rumbling on", .now = "input haptics on", .since = since }} },
    .{ .syntax = "zigame screenshot <dir> [--out <path>]", .old_commands = &.{.{ .word = "picture", .now = "screenshot", .since = since }}, .old_flags = &.{.{ .word = "--into-file", .now = "--out", .since = since }} },
    .{ .syntax = "zigame [editor] [dir] [--port N]", .old_flags = &.{.{ .word = "--listen", .now = "--port", .since = since }} },
};

/// What `line` parses to, and what was heard of it.
fn parse(comptime line: []const u8, heard: *old_name.Heard) !args.Invocation {
    const pretended = old_commands.pretend(&made_up);
    defer _ = old_commands.pretend(pretended);
    heard.* = .{};
    const before = old_name.listen(heard);
    defer _ = old_name.listen(before);
    const words = comptime words: {
        var list: []const []const u8 = &.{};
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        while (parts.next()) |part| list = list ++ &[_][]const u8{part};
        break :words list;
    };
    return args.parse(words);
}

fn expectSaid(heard: *const old_name.Heard, comptime said: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try expectEqual(heard.len, old_commands.say(&writer, "zigame", heard, 0));
    try expectEqualStrings(said, writer.buffered());
}

test "old_commands: an old command and old flags run as today's, and each is said" {
    var heard: old_name.Heard = .{};
    const moved = try parse("scene game shift 3 1 0 2 --fixed --frame=global", &heard);
    try expectEqual(args.Command.scene, moved.command);
    try expectEqual(args.SceneAction.move, moved.scene_action.?);
    try expectEqualStrings("game", moved.dir.?);
    try expect(moved.absolute);
    try expectSaid(&heard,
        \\zigame: --fixed is called --absolute since zigame 1.2.0
        \\zigame: --frame is called --space since zigame 1.2.0
        \\zigame: --space=global is called --space=world since zigame 1.2.0
        \\zigame: `zigame scene shift` is `zigame scene move` since zigame 1.2.0
        \\
    );

    const shot = try parse("picture game --into-file out.png", &heard);
    try expectEqual(args.Command.screenshot, shot.command);
    try expectEqualStrings("out.png", shot.out.?);
    try expectEqual(@as(usize, 2), heard.len);

    const haptics = try parse("input game rumbling on", &heard);
    try expectEqual(args.Command.input, haptics.command);
    try expectEqual(@as(usize, 1), heard.len);

    // A bare `zigame` is the editor.
    try expectEqual(@as(u16, 0), (try parse("--listen 0", &heard)).port.?);
    try expectEqual(@as(usize, 1), heard.len);
}

test "old_commands: an optional folder may be there or not, and one of an old name's name is a folder" {
    var heard: old_name.Heard = .{};
    const without = try parse("version keep 1.0", &heard);
    try expectEqual(args.VersionAction.save, without.version_action.?);
    try expect(without.dir == null);
    try expectEqual(@as(usize, 1), heard.len);
    const with = try parse("version game keep 1.0", &heard);
    try expectEqual(args.VersionAction.save, with.version_action.?);
    try expectEqualStrings("game", with.dir.?);
    try expectEqual(@as(usize, 1), heard.len);
    // The third of a line's commands is where the first is.
    const dropped = try parse("version game drop 1.0", &heard);
    try expectEqual(args.VersionAction.delete, dropped.version_action.?);
    try expectEqual(@as(usize, 1), heard.len);
    const folder = try parse("version keep save 1.0", &heard);
    try expectEqualStrings("keep", folder.dir.?);
    try expectEqual(@as(usize, 0), heard.len);
    // `<dir>` is always there, so what is in its place is a folder.
    const shift = try parse("scene shift move 3 1 0 2", &heard);
    try expectEqualStrings("shift", shift.dir.?);
    try expectEqual(@as(usize, 0), heard.len);
}

test "old_commands: today's words are nobody's old name, and an unknown one stays unknown" {
    var heard: old_name.Heard = .{};
    const today = try parse("scene game move 3 1 0 2 --absolute --space world", &heard);
    try expectEqual(args.SceneAction.move, today.scene_action.?);
    try expectEqual(@as(usize, 0), heard.len);
    try std.testing.expectError(error.UnknownCommand, parse("pictures game", &heard));
    // An old flag is its own command's: another one never had it.
    try std.testing.expectError(error.UnknownOption, parse("check game --into-file x", &heard));
    // The chat's `/` commands read their words with the same parser, with no
    // command to them.
    const pretended = old_commands.pretend(&made_up);
    defer _ = old_commands.pretend(pretended);
    try std.testing.expectError(error.UnknownOption, args.parseWords(&.{ "--listen", "0" }));
}

test "old_commands: every old name in the table stands for a command or a flag of its line" {
    var buffer: [256]u8 = undefined;
    for (args.usage_lines ++ made_up) |line| if (old_commands.problem(&buffer, &line)) |text| {
        std.debug.print("{s}: {s}\n", .{ line.syntax, text });
        return error.OldNameOfNothing;
    };
    // …and the look finds one that does not.
    const wrong = [_]struct { line: args.UsageLine, says: []const u8 }{
        .{ .line = .{ .syntax = "zigame scene <dir> move <id>", .old_commands = &.{.{ .word = "scene shift", .now = "scene push", .since = since }} }, .says = "\"scene push\" is no command of this line" },
        .{ .line = .{ .syntax = "zigame scene <dir> move <id>", .old_commands = &.{.{ .word = "shift", .now = "scene move", .since = since }} }, .says = "\"shift\" and \"scene move\" are not word for word" },
        .{ .line = .{ .syntax = "zigame scene <dir> move <id>", .old_commands = &.{.{ .word = "scene rotate", .now = "scene move", .since = since }} }, .says = "\"scene rotate\" is still a command, so it is no old name" },
        .{ .line = .{ .syntax = "zigame scene <dir> move <id> [--space world]", .old_flags = &.{.{ .word = "--frame", .now = "--room", .since = since }} }, .says = "--room is no flag of this line" },
        .{ .line = .{ .syntax = "zigame scene <dir> move <id> [--space world]", .old_flags = &.{.{ .word = "--absolute", .now = "--space", .since = since }} }, .says = "--absolute is still a flag of the command, so it is no old name" },
    };
    for (&wrong) |*row| try expectEqualStrings(row.says, old_commands.problem(&buffer, &row.line).?);
}
