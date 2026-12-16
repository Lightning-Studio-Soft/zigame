//! The read-only script view (`script_sheet.zig`):
//! the syntax-light tokenizer, the sheet opened on a failure —
//! its lines, the line it points at, the two prompts — and a file that cannot
//! be read. The pane half is `errors_for_humans_tests.zig`.
const std = @import("std");
const script_sheet = @import("script_sheet.zig");
const Project = @import("../project/project.zig").Project;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn kinds(line: []const u8, state: *script_sheet.LexState, out: []script_sheet.Span) []const script_sheet.Span {
    return script_sheet.tokenizeLine(line, state, out);
}

fn textOf(line: []const u8, span: script_sheet.Span) []const u8 {
    return line[span.start..span.end];
}

test "a line is split into keywords, strings, numbers, comments and the rest" {
    var state: script_sheet.LexState = .code;
    var spans: [32]script_sheet.Span = undefined;
    const line = "local speed = 2.5 -- metres per second";
    const found = kinds(line, &state, &spans);
    try expectEqual(script_sheet.TokenKind.keyword, found[0].kind);
    try expectEqualStrings("local", textOf(line, found[0]));
    var saw_number = false;
    var saw_comment = false;
    for (found) |span| {
        if (span.kind == .number) {
            saw_number = true;
            try expectEqualStrings("2.5", textOf(line, span));
        }
        if (span.kind == .comment) {
            saw_comment = true;
            try expectEqualStrings("-- metres per second", textOf(line, span));
        }
    }
    try expect(saw_number and saw_comment);
    // The spans cover the line exactly, in order, with nothing twice.
    try expectEqual(@as(usize, 0), found[0].start);
    try expectEqual(line.len, found[found.len - 1].end);
    for (found[1..], 0..) |span, index| try expectEqual(found[index].end, span.start);
}

test "a string keeps a quote it escapes, and a keyword inside it is not a keyword" {
    var state: script_sheet.LexState = .code;
    var spans: [32]script_sheet.Span = undefined;
    const line = "zigame.log(\"say \\\"end\\\" if\") end";
    const found = kinds(line, &state, &spans);
    var strings: usize = 0;
    var keywords: usize = 0;
    for (found) |span| switch (span.kind) {
        .string => {
            strings += 1;
            try expectEqualStrings("\"say \\\"end\\\" if\"", textOf(line, span));
        },
        .keyword => {
            keywords += 1;
            try expectEqualStrings("end", textOf(line, span));
        },
        else => {},
    };
    try expectEqual(@as(usize, 1), strings);
    try expectEqual(@as(usize, 1), keywords);
}

test "a block comment runs across lines until it closes" {
    var state: script_sheet.LexState = .code;
    var spans: [32]script_sheet.Span = undefined;
    const first = "x = 1 --[[ this starts";
    _ = kinds(first, &state, &spans);
    try expectEqual(script_sheet.LexState.block_comment, state);
    const middle = "  local not_code = true";
    const inside = kinds(middle, &state, &spans);
    try expectEqual(@as(usize, 1), inside.len);
    try expectEqual(script_sheet.TokenKind.comment, inside[0].kind);
    const last = "ends here ]] return x";
    const after = kinds(last, &state, &spans);
    try expectEqual(script_sheet.LexState.code, state);
    try expectEqual(script_sheet.TokenKind.comment, after[0].kind);
    try expectEqualStrings("ends here ]]", textOf(last, after[0]));
    var saw_return = false;
    for (after) |span| {
        if (span.kind == .keyword and std.mem.eql(u8, textOf(last, span), "return")) saw_return = true;
    }
    try expect(saw_return);
}

test "the sheet opens on the file, points at the failing line, and carries both prompts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "Sheet", .{ .git = false });
    defer project.deinit();
    try project.writeFile("scripts/broken.lua", "function on_update(self, dt)\n  local missing = nil\n  missing.field = 1\nend\n");

    var sheet = try script_sheet.Sheet.open(allocator, &project, .{
        .path = "scripts/broken.lua",
        .line = 3,
        .message = "attempt to index a nil value (local 'missing')",
        .context = "update · Crate",
        .entity = 7,
        .entity_name = "Crate",
        .prompt = "Fix this script error: scripts/broken.lua:3: …",
    });
    defer sheet.deinit();
    try expect(!sheet.missing);
    try expectEqual(@as(usize, 4), sheet.lines.len);
    try expectEqualStrings("  missing.field = 1", sheet.lines[2]);
    try expectEqual(@as(?u32, 3), sheet.line);
    try expectEqualStrings("Fix this script error: scripts/broken.lua:3: …", sheet.prompt);

    // Explain: two sentences, no edit — and the failing line and the message
    // are in it, so the agent need not go and read the file.
    const explain = try sheet.explainPrompt(allocator);
    defer allocator.free(explain);
    try expect(std.mem.indexOf(u8, explain, "two sentences") != null);
    try expect(std.mem.indexOf(u8, explain, "Do not change anything") != null);
    try expect(std.mem.indexOf(u8, explain, "missing.field = 1") != null);
    try expect(std.mem.indexOf(u8, explain, "attempt to index a nil value") != null);
    try expect(std.mem.indexOf(u8, explain, "scripts/broken.lua:3") != null);
}

test "a script that cannot be read opens as a sheet that says so, not as an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "Sheet", .{ .git = false });
    defer project.deinit();
    var sheet = try script_sheet.Sheet.open(allocator, &project, .{
        .path = "scripts/gone.lua",
        .line = 1,
        .message = "FileNotFound",
        .context = "load",
        .entity = 1,
        .entity_name = "",
        .prompt = "",
    });
    defer sheet.deinit();
    try expect(sheet.missing);
    try expectEqual(@as(usize, 0), sheet.lines.len);
}
