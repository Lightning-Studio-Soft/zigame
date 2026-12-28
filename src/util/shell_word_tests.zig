//! How a word of a printed command is written, and that nothing which suggests a
//! command has a bare one in it.
const std = @import("std");
const folder_walk = @import("folder_walk.zig");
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

test "what a project says is one word in every shell, or isn't in the command at all" {
    const no = "<name>";
    for ([_][2][]const u8{
        .{ "assets/robot.glb", "assets/robot.glb" },
        .{ "1.0.0", "1.0.0" },
        .{ "Boss (2).glb", "\"Boss (2).glb\"" },
        .{ "Tom's & Ann’s", "\"Tom's & Ann’s\"" },
        .{ "a; b | c > d", "\"a; b | c > d\"" },
        .{ "Mondläufer", "\"Mondläufer\"" },
        .{ "月", "\"月\"" },
        .{ "~backup", "\"~backup\"" },
        .{ "C:\\games\\old.replay", "\"C:\\games\\old.replay\"" },
        .{ "", no },
        // A quote ends the word; PowerShell takes the curly ones for it too.
        .{ "a\" b \"", no },
        .{ "a” b “", no },
        .{ "a„ b", no },
        // These are filled in, or run, inside of quotes.
        .{ "a$(b)", no },
        .{ "$HOME", no },
        .{ "a`b`", no },
        .{ "%PATH%", no },
        .{ "a!b", no },
        // An option, a quote that is taken along, the end of a line, and what nobody sees.
        .{ "--out", no },
        .{ "games\\", no },
        .{ "a\nb", no },
        .{ "a\rb", no },
        .{ "a\x1b[2Kb", no },
        .{ "a\u{85}b", no },
        .{ "a\u{202e}b", no },
        .{ "a\u{200b}b", no },
        .{ "a\xffb", no },
    }) |case| {
        errdefer std.debug.print("of \"{f}\"\n", .{std.zig.fmtString(case[0])});
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buffer, "{f}", .{shell_word.ofProject(case[0], no)}));
    }
}

/// Where commands are put together for somebody to run, a person or an agent.
const suggesting = [_][]const u8{ "src/cli", "src/ops", "src/mcp", "src/project", "src/editor", "src/assets", "src/packages" };

/// A command in a line of source that is printed with a bare `{s}` in it: one in
/// backticks, to its end; one after two spaces or a colon, or in the middle of a
/// sentence, up to that word; and a piece of one, " --option {s}". `args` is the
/// source of `src/cli/args.zig`, which says what is a command inside of a sentence.
fn bareIn(line: []const u8, args: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, "zigame ")) |start| {
        from = start + "zigame ".len;
        if (from == line.len or !std.ascii.isLower(line[from])) continue;
        const before = line[0..start];
        const rest = line[from..];
        if (std.mem.endsWith(u8, before, "`")) {
            const command = rest[0 .. std.mem.indexOfScalar(u8, rest, '`') orelse rest.len];
            if (hasBare(command)) return line[start .. from + command.len];
            continue;
        }
        const marked = std.mem.endsWith(u8, before, "  ") or std.mem.endsWith(u8, before, ": ");
        if (!marked and !isCommand(rest, args)) continue;
        const end = bareEnd(rest) orelse continue;
        return line[start .. from + end];
    }
    const piece = std.mem.indexOf(u8, line, "\" --") orelse return null;
    const option = line[piece + 1 ..];
    const name = std.mem.indexOfAny(u8, option[3..], " =") orelse return null;
    for (option[3..][0..name]) |byte| if (!std.ascii.isLower(byte) and byte != '-') return null;
    const value = option[3 + name + 1 ..];
    if (!std.mem.startsWith(u8, value, "{s}") and !std.mem.startsWith(u8, value, "\\\"{s}")) return null;
    return option[0 .. std.mem.indexOf(u8, option, "{s}").? + "{s}".len];
}

/// Whether one of the words is a bare one, and not the port behind an address.
fn hasBare(command: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, command, from, "{s}")) |word| : (from = word + 1) {
        if (word == 0 or command[word - 1] != ':') return true;
    }
    return false;
}

/// Whether `rest`, what stands after "zigame ", begins with the name of a command:
/// "zigame screen <dir>" does, and "zigame reads {s}" doesn't.
fn isCommand(rest: []const u8, args: []const u8) bool {
    var buffer: [48]u8 = undefined;
    const name = rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse return false];
    return std.mem.indexOf(u8, args, std.fmt.bufPrint(&buffer, "= \"zigame {s} ", .{name}) catch return false) != null;
}

/// Where the first bare word ends in `rest`, if it is still a command there: after
/// its name come `<dir>`, `.`, options and other values, and two plain words in a row
/// at most.
fn bareEnd(rest: []const u8) ?usize {
    var words = std.mem.splitScalar(u8, rest, ' ');
    var end = words.first().len;
    var plain: usize = 0;
    while (words.next()) |word| {
        const start = end + 1;
        end = start + word.len;
        if (hasBare(word)) return start + std.mem.lastIndexOf(u8, word, "{s}").? + "{s}".len;
        if (word.len == 0) return null;
        // The sentence, or what it has in brackets, ends here.
        if (word.len > 1 and std.mem.indexOfScalar(u8, ".,;:)", word[word.len - 1]) != null) return null;
        const is_value = std.mem.indexOfScalar(u8, "<.-{", word[0]) != null or std.mem.indexOfAny(u8, word, "./") != null;
        plain = if (is_value) 0 else plain + 1;
        if (plain > 2 or !is_value and !std.ascii.isLower(word[0])) return null;
    }
    return null;
}

test "a command with a bare word is found in backticks, on a line of its own, in a sentence and in pieces" {
    const args = ".{ .syntax = \"zigame screen <dir> check <name>\" }, .{ .syntax = \"zigame engine fetch <version>\" }, .{ .syntax = \"zigame theme <dir>\" }, .{ .syntax = \"zigame editor <dir>\" }";
    for ([_][2][]const u8{
        .{ "    try out.print(\"Undo it with `zigame undo {s}`.\\n\", .{dir});", "zigame undo {s}" },
        .{ "    \"next: zigame build {s} --update <url>\\n\",", "zigame build {s}" },
        .{ "    \"  next:     zigame editor {s}   (or that)\\n\",", "zigame editor {s}" },
        .{ "    \"join with: zigame net join <address>:{s} {s}\\n\",", "zigame net join <address>:{s} {s}" },
        .{ "    \"  zigame engine fetch {s}\\n\"", "zigame engine fetch {s}" },
        .{ "    \"no way there; zigame screen <dir> check {s} says why\"", "zigame screen <dir> check {s}" },
        .{ "    \"it is not here (zigame engine fetch {s}: {d} MB)\"", "zigame engine fetch {s}" },
        .{ "    \"see it with zigame theme . --replay old.replay --out {s}\"", "zigame theme . --replay old.replay --out {s}" },
        .{ "    \"add it with zigame theme <dir> fonts add \\\"{s}\\\"\"", "zigame theme <dir> fonts add \\\"{s}" },
        .{ "    try std.fmt.allocPrint(arena, \" --camera \\\"{s}\\\"\", .{name})", " --camera \\\"{s}" },
        .{ "    try out.print(\" --secret {s}\", .{name})", " --secret {s}" },
    }) |case| try testing.expectEqualStrings(case[1], bareIn(case[0], args) orelse "nothing");
    for ([_][]const u8{
        "    \"Undo it with `zigame undo {f}`.\\n\"",
        "    \"{s} is not a zigame project (no {s})\\n\"",
        "    \"zigame upgrade: {s} to {s}\\n\"",
        "    \"no recordings in {s} yet (`zigame run . --record x.replay` makes one in {s})\\n\"",
        "    \"others join with: zigame net join <dir> <address>:{s}\"",
        "    \"no way there; zigame screen <dir> check {f} says why, and {s} too\"",
        "    \"what zigame reads {s} for\"",
        "    \"see zigame screen <dir>, which {s} is of\"",
        "    \"cut short: zigame was closed while it wrote {s}\"",
        "    \"sent: zigame asks Tripo again for {s}\"",
        "    \"the zigame editor does not answer {s}\"",
        "    try out.print(\" --camera {d}\", .{slot})",
    }) |line| try testing.expectEqualStrings("nothing", bareIn(line, args) orelse "nothing");
}

test "nothing that suggests a command has a bare folder or name in it" {
    // A test binary runs at the build root.
    const cwd = std.Io.Dir.cwd();
    const args = try cwd.readFileAlloc(io, "src/cli/args.zig", testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(args);
    var bare: usize = 0;
    for (suggesting) |folder| {
        var dir = try cwd.openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(testing.allocator);
        defer folder_walk.end(&walker, io);
        var scanned: usize = 0;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig") or std.mem.endsWith(u8, entry.path, "_tests.zig")) continue;
            // A program of its own that makes a test's files, for whoever builds zigame.
            if (std.mem.eql(u8, entry.path, "fixtures_main.zig")) continue;
            const source = try dir.readFileAlloc(io, entry.path, testing.allocator, .limited(4 * 1024 * 1024));
            defer testing.allocator.free(source);
            scanned += 1;
            var number: usize = 0;
            var lines = std.mem.splitScalar(u8, source, '\n');
            while (lines.next()) |line| {
                number += 1;
                if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//")) continue;
                const command = bareIn(line, args) orelse continue;
                bare += 1;
                std.debug.print("{s}/{s}:{d}: `{s}`: a shell takes that word apart, or runs it; print it with {{f}} and util/shell_word.zig\n", .{ folder, entry.path, number, command });
            }
        }
        // A green run that read nothing is not a green run.
        try expect(scanned > 5);
    }
    try testing.expectEqual(@as(usize, 0), bare);
}
