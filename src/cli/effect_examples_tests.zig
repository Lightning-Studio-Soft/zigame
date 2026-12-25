//! **Every command line for effects that the documents and the help show is
//! one the parser takes**, with each of its flags: an example that is refused
//! is worse than none.
const std = @import("std");
const args = @import("args.zig");
const docs_bundle = @import("docs_bundle");

const Allocator = std.mem.Allocator;
const testing = std.testing;

fn docNamed(comptime path: []const u8) []const u8 {
    return comptime for (docs_bundle.files) |file| {
        if (std.mem.eql(u8, file.path, path)) break file.bytes;
    } else @compileError("the engine has no " ++ path);
}

/// What `<name>`, `N` and their like stand for.
const stand_ins = [_][2][]const u8{
    .{ "<dir>", "game" },
    .{ "<project>", "game" },
    .{ "<name>", "fire" },
    .{ "<one sentence>", "a small fire" },
    .{ "WxH", "320x240" },
    .{ "N", "3" },
    .{ "S", "2" },
    .{ "M", "1.5" },
    .{ "F", "flames" },
};

fn standIn(word: []const u8) []const u8 {
    for (stand_ins) |one| if (std.mem.eql(u8, one[0], word)) return one[1];
    // One of several: `auto|day|dusk|night`.
    return word[0 .. std.mem.findScalar(u8, word, '|') orelse word.len];
}

/// The words of `line`, as a terminal splits them, with something in the place
/// of each name that stands for another.
fn wordsOf(arena: Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < line.len) {
        if (line[at] == ' ') {
            at += 1;
            continue;
        }
        const quoted = line[at] == '"';
        const from = at + @intFromBool(quoted);
        const end = std.mem.findScalarPos(u8, line, from, if (quoted) '"' else ' ') orelse line.len;
        try out.append(arena, standIn(line[from..end]));
        at = end + 1;
    }
    return out.items;
}

/// Parse `line`, which is one a person could type.
fn take(arena: Allocator, line: []const u8) !args.Invocation {
    errdefer std.debug.print("refused: zigame {s}\n", .{line});
    const invocation = try args.parse(try wordsOf(arena, line));
    try testing.expect(!invocation.implicit and invocation.dir != null);
    return invocation;
}

/// Parse a line of usage (`effect <dir> ls | show <name> [--json]`): each of
/// the commands in it with nothing of what may be left out, and with all of it.
fn takeUsage(arena: Allocator, line: []const u8) !usize {
    const start = "effect <dir> ";
    try testing.expect(std.mem.startsWith(u8, line, start));
    var count: usize = 0;
    var each = std.mem.splitSequence(u8, line[start.len..], " | ");
    while (each.next()) |one| {
        var bare: std.ArrayList(u8) = .empty;
        var full: std.ArrayList(u8) = .empty;
        var depth: usize = 0;
        for (one) |byte| switch (byte) {
            '[' => depth += 1,
            ']' => depth -= 1,
            else => {
                try full.append(arena, byte);
                if (depth == 0) try bare.append(arena, byte);
            },
        };
        _ = try take(arena, try std.mem.concat(arena, u8, &.{ start, bare.items }));
        const all = try take(arena, try std.mem.concat(arena, u8, &.{ start, full.items }));
        // Each flag of the line was taken for what it is.
        try testing.expectEqual(std.mem.find(u8, one, "--json") != null, all.json);
        for (std.enums.values(@import("effect_args.zig").Flag)) |flag| {
            var buffer: [16]u8 = undefined;
            const typed = try std.fmt.bufPrint(&buffer, "[--{s}", .{if (flag == .no_strip) "no-strip" else @tagName(flag)});
            errdefer std.debug.print("{s} of: zigame {s}\n", .{ typed, line });
            try testing.expectEqual(std.mem.find(u8, one, typed) != null, all.effect.given(flag));
        }
        count += 1;
    }
    return count;
}

test "effects: every command line in docs/EFFECTS.md is one the parser takes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = comptime docNamed("docs/EFFECTS.md");
    var count: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, "zigame ")) |at| {
        from = at + "zigame ".len;
        // A line of a block, or a few words in backticks.
        const alone = at == 0 or text[at - 1] == '\n';
        if (!alone and text[at - 1] != '`') continue;
        const line = text[from..std.mem.findScalarPos(u8, text, from, if (alone) '\n' else '`').?];
        // `zigame check` in a sentence names a command, and is no line of one.
        if (std.mem.find(u8, line, "<project>") == null) continue;
        _ = try take(arena.allocator(), line);
        count += 1;
    }
    try testing.expect(count >= 8);
}

test "effects: every line of the effects in docs/COMMANDS.md and in the help is one the parser takes, with all its flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = comptime docNamed("docs/COMMANDS.md");
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const start = "zig-out/bin/zigame ";
        if (std.mem.startsWith(u8, line, start ++ "effect ")) count += try takeUsage(arena.allocator(), line[start.len..]);
    }
    // ls, show, make, strip, bake, check, sprites.
    try testing.expectEqual(@as(usize, 7), count);
    count = 0;
    for (args.usage_lines) |line| {
        const start = "zigame ";
        if (std.mem.startsWith(u8, line.syntax, start ++ "effect ")) count += try takeUsage(arena.allocator(), line.syntax[start.len..]);
    }
    try testing.expectEqual(@as(usize, 7), count);
}
