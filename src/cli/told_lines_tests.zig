//! **A command line zigame tells somebody to type is one it takes**: each
//! `zigame …` in the rows, the answers and the agent's recipes is read by the
//! command line's own tables (`args.parse`). A command that was renamed, an option
//! that went, an argument that is missing: named here, with the text that says it.
const std = @import("std");
const args = @import("args.zig");
const agent_recipes = @import("../project/agent_recipes.zig");
const facts = @import("../project/facts.zig");
const features = @import("../project/features.zig");
const video_capture = @import("../ops/video_capture.zig");

const testing = std.testing;

/// What stands in for each `<…>` of a line.
const stand_ins = [_][2][]const u8{
    .{ "<project>", "game" },         .{ "<folder>", "game" }, .{ "<dir>", "game" },     .{ "<recording>", "fall.replay" },
    .{ "<address>", "192.168.0.20" }, .{ "<port>", "7777" },   .{ "<words>", "camera" }, .{ "<name>", "boss" },
};

/// The words after one `zigame`, as far as they can be of a command line: up to
/// the end of the clause or of the code around it.
const Said = struct {
    words: [24][]const u8 = undefined,
    count: usize = 0,

    fn of(arena: std.mem.Allocator, text: []const u8) !Said {
        var said: Said = .{};
        const end = std.mem.indexOfAny(u8, text, "`\"\n") orelse text.len;
        var tokens = std.mem.tokenizeScalar(u8, text[0..end], ' ');
        while (tokens.next()) |written| {
            const word = std.mem.trimEnd(u8, written, ".,;:)");
            if (word.len == 0 or said.count == said.words.len) break;
            var filled = word;
            for (stand_ins) |pair| filled = try std.mem.replaceOwned(u8, arena, filled, pair[0], pair[1]);
            said.words[said.count] = filled;
            said.count += 1;
            if (word.len != written.len) break;
        }
        return said;
    }

    /// "zigame is free" is a sentence; `zigame build` and `zigame --help` are lines.
    fn isLine(self: *const Said) bool {
        if (self.count == 0) return false;
        if (self.words[0][0] == '-' or args.commandFromName(self.words[0]) != null) return true;
        return self.count > 1 and (self.words[1][0] == '<' or std.mem.startsWith(u8, self.words[1], "--") or std.mem.eql(u8, self.words[1], "game"));
    }
};

/// The longest beginning of `words` that the command line takes, and why it takes
/// no more.
const Taken = struct {
    line: ?args.Invocation = null,
    length: usize,
    refused: ?args.ParseError = null,

    fn of(words: []const []const u8) Taken {
        var taken: Taken = .{ .length = words.len };
        while (taken.length > 0) : (taken.length -= 1) {
            taken.line = args.parse(words[0..taken.length]) catch |err| {
                taken.refused = taken.refused orelse err;
                continue;
            };
            break;
        }
        return taken;
    }
};

const Checked = struct {
    arena: std.mem.Allocator,
    lines: usize = 0,
    problems: usize = 0,

    fn wrong(self: *Checked, where: []const u8, line: []const []const u8, comptime format: []const u8, values: anytype) !void {
        self.problems += 1;
        std.debug.print("{s} says \"zigame {s}\": " ++ format ++ "\n", .{ where, try std.mem.join(self.arena, " ", line) } ++ values);
    }

    /// Every line `text` tells somebody to type. In a sentence the words after it go
    /// on: the line is as long as the command line takes it, and nothing that looks
    /// like an argument may be left over. People get whole lines; a recipe may call a
    /// command by its name, without the project ("`zigame build --web` links it").
    fn read(self: *Checked, where: []const u8, text: []const u8, for_people: bool) !void {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, "zigame ")) |found| {
            at = found + "zigame ".len;
            const said: Said = try .of(self.arena, text[at..]);
            if (!said.isLine()) continue;
            self.lines += 1;
            const whole = said.words[0..said.count];
            var words: []const []const u8 = whole;
            var taken: Taken = .of(words);
            if (!for_people and taken.line == null and taken.refused.? == error.MissingArgument) {
                const options = for (whole, 0..) |word, index| {
                    if (word[0] == '-') break index;
                } else whole.len;
                words = try std.mem.concat(self.arena, []const u8, &.{ whole[0..options], &.{"game"}, whole[options..] });
                taken = .of(words);
            }
            const line = taken.line orelse {
                try self.wrong(where, whole, "{s}", .{args.describeError(taken.refused.?)});
                continue;
            };
            if (taken.length < words.len and words[taken.length][0] == '-') {
                try self.wrong(where, whole, "{s} is not taken ({s})", .{ words[taken.length], args.describeError(taken.refused.?) });
            }
            if (for_people and line.command == .capture and line.replay != null and !video_capture.isVideoPath(line.out orelse "")) {
                try self.wrong(where, whole, "without --out and the name of a video it writes loose pictures, and no sound", .{});
            }
        }
    }
};

test "told lines: every zigame line a row, an answer or a recipe says is one the command line takes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var checked: Checked = .{ .arena = arena };
    for (features.all) |*feature| {
        for ([_][]const u8{ feature.what, feature.how }) |text| try checked.read(try std.fmt.allocPrint(arena, "the row \"{s}\"", .{feature.key}), text, true);
    }
    for (facts.all) |*fact| try checked.read(try std.fmt.allocPrint(arena, "the answer \"{s}\"", .{fact.key}), fact.answer, true);
    const rows_said = checked.lines;
    for (&agent_recipes.all) |*recipe| {
        const where = try std.fmt.allocPrint(arena, "the recipe \"{s}\"", .{recipe.key});
        for ([_][]const u8{ recipe.when, recipe.intro, recipe.outro }) |text| try checked.read(where, text, false);
        for (recipe.example) |*step| try checked.read(where, step.note, false);
        for (recipe.verify) |*step| try checked.read(where, step.note, false);
    }
    try testing.expectEqual(0, checked.problems);
    // The lists are read, not skipped over.
    if (rows_said < 7 or checked.lines - rows_said < 5) {
        std.debug.print("{d} lines in the rows and answers, {d} in the recipes\n", .{ rows_said, checked.lines - rows_said });
        return error.LinesNotRead;
    }
}
