//! **An old command or flag keeps working** (docs/PROJECT_FORMAT.md -> "When a
//! name changes"). Its row in `args.usage_lines` names it beside today's:
//!
//! ```zig
//! .{ .syntax = "zigame scene <dir> move <id> [--space world|local]", …,
//!    .old_commands = &.{.{ .word = "scene shift", .now = "scene move", .since = "1.2.0" }},
//!    .old_flags = &.{
//!        .{ .word = "--frame", .now = "--space", .since = "1.2.0" },
//!        .{ .word = "--space=global", .now = "--space=world", .since = "1.2.0" },
//!    } }
//! ```
//!
//! A command is its words without the placeholders, and is replaced word for
//! word. A flag's old name is good in every line of its command. Whoever
//! listens on this thread is told (`ecs/old_name.zig`): `commands.run` prints
//! it on stderr.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");
const old_name = @import("../ecs/old_name.zig");

const OldWord = old_name.OldWord;
const UsageLine = args.UsageLine;

const program = "zigame ";
/// `input haptics on`: the longest command there is.
pub const max_words = 3;

/// Whether any command or flag had another name.
pub fn any() bool {
    for (tables()) |lines| if (lines.len != 0) return true;
    return false;
}

/// `found`, a command line's words without its flags (`parseWords`), with an
/// old command's words replaced by today's.
pub fn commandToday(found: [][]const u8) void {
    if (found.len == 0) return;
    for (tables()) |lines| for (lines) |*line| for (line.old_commands) |old| {
        var now: [max_words][]const u8 = undefined;
        const now_words = split(&now, old.now);
        var was: [max_words][]const u8 = undefined;
        const at = placesOf(line.syntax, now_words, split(&was, old.word), found) orelse continue;
        for (at[0..now_words.len], now_words) |place, word| found[place] = word;
        old_name.tell(.{ .kind = .command, .was = old.word, .now = old.now, .since = old.since });
        return;
    };
}

/// `arg`, a flag as it was typed (`--memo`, `--memo=x`), by its name of today
/// when `command` (the command line's first word) once had it under that one:
/// the new flag alone. Null for any other word.
pub fn flagToday(command: []const u8, arg: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, arg, "--")) return null;
    const flag = arg[0 .. std.mem.indexOfScalar(u8, arg, '=') orelse arg.len];
    const old = oldOf(command, flag, null) orelse return null;
    old_name.tell(.{ .kind = .flag, .owner = commandOf(command), .was = old.word, .now = old.now, .since = old.since });
    return old.now;
}

/// `value`, what `--<key>` was given, in the word that means it today.
pub fn valueToday(command: []const u8, key: []const u8, value: []const u8) []const u8 {
    const old = oldOf(command, key, value) orelse return value;
    const now = old.now[(std.mem.indexOfScalar(u8, old.now, '=') orelse return value) + 1 ..];
    old_name.tell(.{ .kind = .flag, .owner = commandOf(command), .was = old.word, .now = old.now, .since = old.since });
    return now;
}

/// The row for `--<key>` (`key` with or without its dashes), or for its word
/// `value`, among the lines of `command`.
fn oldOf(command: []const u8, key: []const u8, value: ?[]const u8) ?OldWord {
    const today = commandOf(command);
    const bare = std.mem.trimStart(u8, key, "-");
    for (tables()) |lines| for (lines) |*line| {
        if (line.old_flags.len == 0 or !std.mem.eql(u8, firstWord(line.syntax), today)) continue;
        for (line.old_flags) |old| {
            const equals = std.mem.indexOfScalar(u8, old.word, '=');
            if ((equals == null) != (value == null)) continue;
            if (!std.mem.eql(u8, std.mem.trimStart(u8, old.word[0 .. equals orelse old.word.len], "-"), bare)) continue;
            if (value) |given| if (!std.mem.eql(u8, old.word[equals.? + 1 ..], given)) continue;
            return old;
        }
    };
    return null;
}

/// What the command whose first word is `word` is called today, told to nobody.
fn commandOf(word: []const u8) []const u8 {
    for (tables()) |lines| for (lines) |*line| for (line.old_commands) |old| {
        if (std.mem.eql(u8, first(old.word), word)) return first(old.now);
    };
    return word;
}

/// Where the words of `now` go in `found`, when `found` says `was` there: the
/// first is the command, and the others come after what `syntax` has before
/// them (`<dir>` is one word, `[dir]` none or one).
pub fn placesOf(syntax: []const u8, now: []const []const u8, was: []const []const u8, found: []const []const u8) ?[max_words]usize {
    if (now.len != was.len or !std.mem.eql(u8, found[0], was[0])) return null;
    var places: [max_words]usize = @splat(0);
    var tokens = std.mem.tokenizeScalar(u8, syntax[program.len..], ' ');
    if (!has(tokens.next() orelse return null, now[0])) return null;
    if (now.len == 1) return places;
    const Span = struct { fewest: usize, most: usize };
    var at: Span = .{ .fewest = 1, .most = 1 };
    // `version [dir] save <name> | list`: a pipe with room around it starts
    // over where the first action was.
    var first_action: ?Span = null;
    var word: usize = 1;
    var depth: usize = 0;
    var in_flags = false;
    while (tokens.next()) |token| {
        if (depth == 0 and std.mem.eql(u8, token, "|")) {
            at = first_action orelse at;
            word = 1;
            in_flags = false;
            continue;
        }
        for (token) |char| switch (char) {
            '[', '(' => depth += 1,
            ']', ')' => depth -|= 1,
            else => {},
        };
        if (std.mem.trimStart(u8, token, "[(")[0] == '-') in_flags = true;
        if (in_flags) continue;
        if (first_action == null and std.ascii.isLower(token[0])) first_action = at;
        if (!has(token, now[word])) {
            at.most += 1;
            if (token[0] != '[') at.fewest += 1;
            continue;
        }
        places[word] = for ([_]usize{ at.most, at.fewest }) |place| {
            if (place >= found.len or !std.mem.eql(u8, found[place], was[word])) continue;
            // `zigame version keep save 1.0`: the folder is called keep.
            if (place != at.most and at.most < found.len and has(token, found[at.most])) continue;
            break place;
        } else return null;
        at = .{ .fewest = places[word] + 1, .most = places[word] + 1 };
        word += 1;
        if (word == now.len) return places;
    }
    return null;
}

/// Whether `token` of a usage line is `word`, or a choice with it (`move|rotate`).
fn has(token: []const u8, word: []const u8) bool {
    var choices = std.mem.splitScalar(u8, std.mem.trim(u8, token, "[]"), '|');
    while (choices.next()) |choice| if (std.mem.eql(u8, choice, word)) return true;
    return false;
}

/// The words of a command, in `buffer`.
pub fn split(buffer: *[max_words][]const u8, words: []const u8) []const []const u8 {
    var parts = std.mem.tokenizeScalar(u8, words, ' ');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count == max_words) break;
        buffer[count] = part;
    }
    return buffer[0..count];
}

fn first(words: []const u8) []const u8 {
    return words[0 .. std.mem.indexOfScalar(u8, words, ' ') orelse words.len];
}

fn firstWord(syntax: []const u8) []const u8 {
    return std.mem.trim(u8, first(syntax[program.len..]), "[]");
}

/// The lines an old name is looked for in: the table's, and a test's.
fn tables() [2][]const UsageLine {
    const ours = comptime ours: {
        @setEvalBranchQuota(10_000);
        var list: []const UsageLine = &.{};
        for (args.usage_lines) |line| {
            if (line.old_commands.len != 0 or line.old_flags.len != 0) list = list ++ &[_]UsageLine{line};
        }
        break :ours list;
    };
    return .{ ours, if (builtin.is_test) pretended else &.{} };
}

/// The usage lines a test adds.
var pretended: []const UsageLine = &.{};

/// Pretend `lines`, until the answer is handed to `pretend` again. Only a
/// test build looks at them.
pub fn pretend(lines: []const UsageLine) []const UsageLine {
    defer pretended = lines;
    return pretended;
}

/// Say what `heard` has from `from` on, a line each: for a command's stderr.
/// The answer is where the next saying starts.
pub fn say(writer: *std.Io.Writer, name: []const u8, heard: *const old_name.Heard, from: usize) usize {
    for (heard.uses()[from..]) |use| writer.print("{s}: {f}\n", .{ name, use }) catch {};
    writer.flush() catch {};
    return heard.len;
}

/// What is wrong with a line's old names, or null: each stands for a command
/// or a flag the line has, word for word.
pub fn problem(buffer: []u8, line: *const UsageLine) ?[]const u8 {
    for (line.old_commands) |old| {
        var was: [max_words][]const u8 = undefined;
        var now: [max_words][]const u8 = undefined;
        const was_words = split(&was, old.word);
        const now_words = split(&now, old.now);
        if (was_words.len != now_words.len) return say1(buffer, "\"{s}\" and \"{s}\" are not word for word", .{ old.word, old.now });
        if (!isCommand(line.syntax, now_words)) return say1(buffer, "\"{s}\" is no command of this line", .{old.now});
        for (args.usage_lines) |other| {
            if (isCommand(other.syntax, was_words)) return say1(buffer, "\"{s}\" is still a command, so it is no old name", .{old.word});
        }
    }
    for (line.old_flags) |old| {
        const flag = old.now[0 .. std.mem.indexOfScalar(u8, old.now, '=') orelse old.now.len];
        if (!hasFlag(line.syntax, flag)) return say1(buffer, "{s} is no flag of this line", .{flag});
        if ((std.mem.indexOfScalar(u8, old.word, '=') == null) != (std.mem.indexOfScalar(u8, old.now, '=') == null)) return say1(buffer, "{s} and {s}: a flag for a flag, or a word for a word", .{ old.word, old.now });
        if (std.mem.indexOfScalar(u8, old.word, '=') != null) continue;
        for (args.usage_lines) |other| {
            if (std.mem.eql(u8, firstWord(other.syntax), firstWord(line.syntax)) and hasFlag(other.syntax, old.word)) return say1(buffer, "{s} is still a flag of the command, so it is no old name", .{old.word});
        }
    }
    return null;
}

fn say1(buffer: []u8, comptime format: []const u8, values: anytype) []const u8 {
    return std.fmt.bufPrint(buffer, format, values) catch "an old name of nothing";
}

fn isCommand(syntax: []const u8, words: []const []const u8) bool {
    var tokens = std.mem.tokenizeScalar(u8, syntax[program.len..], ' ');
    var word: usize = 0;
    while (tokens.next()) |token| {
        if (word < words.len and has(token, words[word])) word += 1;
        if (word == words.len) return true;
        if (word == 0) return false;
    }
    return false;
}

fn hasFlag(syntax: []const u8, flag: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, syntax, " []()|");
    while (tokens.next()) |token| if (std.mem.eql(u8, token, flag)) return true;
    return false;
}

test {
    _ = @import("old_commands_tests.zig");
}
