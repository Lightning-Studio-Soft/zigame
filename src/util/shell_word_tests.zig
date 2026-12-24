//! How a word of a printed command is written, and that `src/cli/` prints no
//! command with a bare one.
const std = @import("std");
const shell_word = @import("shell_word.zig");

const testing = std.testing;
const io = std.testing.io;
const expect = std.testing.expect;

test "a folder is one word of a command, in quotes only where a shell would take it apart" {
    const Case = struct { text: []const u8, posix: []const u8, windows: []const u8 };
    for ([_]Case{
        .{ .text = ".", .posix = ".", .windows = "." },
        .{ .text = "games/moon-run_2.0", .posix = "games/moon-run_2.0", .windows = "games/moon-run_2.0" },
        .{ .text = "spiele/Mondläufer", .posix = "spiele/Mondläufer", .windows = "spiele/Mondläufer" },
        .{ .text = "Moon Run", .posix = "\"Moon Run\"", .windows = "\"Moon Run\"" },
        .{ .text = "Tom's Game (2)", .posix = "\"Tom's Game (2)\"", .windows = "\"Tom's Game (2)\"" },
        .{ .text = "rock&roll", .posix = "\"rock&roll\"", .windows = "\"rock&roll\"" },
        .{ .text = "~backup", .posix = "\"~backup\"", .windows = "\"~backup\"" },
        .{ .text = "", .posix = "\"\"", .windows = "\"\"" },
        .{ .text = "C:\\games\\moon", .posix = "'C:\\games\\moon'", .windows = "C:\\games\\moon" },
        .{ .text = ".\\Moon Run\\", .posix = "'.\\Moon Run\\'", .windows = "\".\\Moon Run\\\\\"" },
        .{ .text = "win $100 now", .posix = "'win $100 now'", .windows = "\"win $100 now\"" },
        .{ .text = "Tom's $5 Game!", .posix = "'Tom'\\''s $5 Game!'", .windows = "\"Tom's $5 Game!\"" },
    }) |case| {
        for ([_]bool{ false, true }) |windows| {
            var buffer: [64]u8 = undefined;
            const word: shell_word.Word = .{ .text = case.text, .windows = windows };
            try testing.expectEqualStrings(if (windows) case.windows else case.posix, try std.fmt.bufPrint(&buffer, "{f}", .{word}));
        }
    }
}

/// A command in a line of source that is printed with a bare `{s}` in it: from
/// "zigame <word>" in backticks, or after two spaces or a colon, to its end.
fn bareIn(line: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, "zigame ")) |start| {
        from = start + "zigame ".len;
        if (from == line.len or !std.ascii.isLower(line[from])) continue;
        const before = line[0..start];
        const quoted = std.mem.endsWith(u8, before, "`");
        if (!quoted and !std.mem.endsWith(u8, before, "  ") and !std.mem.endsWith(u8, before, ": ")) continue;
        const rest = line[from..];
        const end = if (quoted) std.mem.indexOfScalar(u8, rest, '`') else std.mem.indexOf(u8, rest, "\\n");
        const command = rest[0 .. end orelse rest.len];
        // A version of zigame is no person's word.
        if (std.mem.startsWith(u8, command, "engine fetch {s}")) continue;
        var word = std.mem.indexOf(u8, command, "{s}") orelse continue;
        // Nor is the port behind an address.
        while (word > 0 and command[word - 1] == ':') word = std.mem.indexOfPos(u8, command, word + 1, "{s}") orelse break;
        if (word == 0 or command[word - 1] != ':') return line[start .. from + command.len];
    }
    return null;
}

test "every command that src/cli/ prints has its folder and its names as a shell takes them" {
    try testing.expectEqualStrings("zigame undo {s}", bareIn("    try out.print(\"Undo it with `zigame undo {s}`.\\n\", .{dir});").?);
    try testing.expectEqualStrings("zigame build {s} --update <url>", bareIn("    \"next: zigame build {s} --update <url>\\n\",").?);
    try testing.expectEqualStrings("zigame editor {s}   (or that)", bareIn("    \"  next:     zigame editor {s}   (or that)\\n\",").?);
    try testing.expectEqualStrings("zigame net join <address>:{s} {s}", bareIn("    \"join with: zigame net join <address>:{s} {s}\\n\",").?);
    for ([_][]const u8{
        "    \"Undo it with `zigame undo {f}`.\\n\"",
        "    \"{s} is not a zigame project (no {s})\\n\"",
        "    \"zigame upgrade: {s} to {s}\\n\"",
        "    \"no recordings in {s} yet (`zigame run . --record x.replay` makes one in {s})\\n\"",
        "    \"  zigame engine fetch {s}\\n\"",
        "    \"others join with: zigame net join <dir> <address>:{s}\"",
    }) |line| try expect(bareIn(line) == null);

    // A test binary runs at the build root.
    var dir = try std.Io.Dir.cwd().openDir(io, "src/cli", .{ .iterate = true });
    defer dir.close(io);
    var scanned: usize = 0;
    var bare: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig") or std.mem.endsWith(u8, entry.name, "_tests.zig")) continue;
        const source = try dir.readFileAlloc(io, entry.name, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        scanned += 1;
        var number: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            number += 1;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//")) continue;
            const command = bareIn(line) orelse continue;
            bare += 1;
            std.debug.print("src/cli/{s}:{d}: `{s}` is taken apart at a space; print the word with {{f}} and util/shell_word.zig\n", .{ entry.name, number, command });
        }
    }
    // A green run that read nothing is not a green run.
    try expect(scanned > 20);
    try testing.expectEqual(@as(usize, 0), bare);
}
