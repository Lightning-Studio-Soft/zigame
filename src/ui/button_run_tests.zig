//! Tests for a button's picture inside a line of words (`button_run.zig`).
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const button_names = @import("../runtime/button_names.zig");
const button_run = @import("button_run.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `binding` as `family` shows it, as pictures and then as words.
fn shown(source: action_map.Source, name: []const u8, sign: i8, family: button_names.Family, buffer: []u8, out: []u8) ![]const u8 {
    const binding = action_map.Binding.init(source, name, sign).?;
    var writer: std.Io.Writer = .fixed(buffer);
    try button_run.writeBinding(&writer, &binding, family, .{});
    return button_run.plain(writer.buffered(), .{}, out);
}

test "a binding is a picture in the line, and its words where it is read" {
    var line: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    const cases = [_]struct { source: action_map.Source, name: []const u8, sign: i8 = 1, family: button_names.Family, words: []const u8 }{
        .{ .source = .key, .name = "Space", .family = .keyboard, .words = "[Space]" },
        .{ .source = .key, .name = "Left Ctrl+S", .family = .keyboard, .words = "[Ctrl] + [S]" },
        .{ .source = .key, .name = "Up", .family = .keyboard, .words = "[Up arrow]" },
        .{ .source = .mouse, .name = "Mouse1", .family = .keyboard, .words = "[Left click]" },
        .{ .source = .button, .name = "south", .family = .xbox, .words = "[A]" },
        .{ .source = .button, .name = "south", .family = .playstation, .words = "[Cross]" },
        .{ .source = .button, .name = "start", .family = .nintendo, .words = "[Plus]" },
        .{ .source = .axis, .name = "lefty", .sign = -1, .family = .deck, .words = "[Left stick up]" },
        .{ .source = .axis, .name = "righttrigger", .family = .xbox, .words = "[RT]" },
        .{ .source = .button, .name = "dpleft", .family = .xbox, .words = "[D-pad left]" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} on {t}\n", .{ case.name, case.family });
        try expectEqualStrings(case.words, try shown(case.source, case.name, case.sign, case.family, &line, &out));
    }
}

test "the pieces of a line come out in order, and a line without a picture is one piece" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.writeAll("Press ");
    try button_run.write(&writer, button_names.lookOf("Space", false, .keyboard, .{}));
    try writer.writeAll(" to jump");
    const line = writer.buffered();
    try expect(button_run.has(line));
    var runs = button_run.iterate(line);
    try expectEqualStrings("Press ", runs.next().?.words);
    const picture = runs.next().?.picture;
    try expectEqual(button_names.Shape.key, picture.shape);
    try expectEqual(button_names.Mark.none, picture.mark);
    try expectEqualStrings("Space", picture.legend);
    try expectEqualStrings(" to jump", runs.next().?.words);
    try expect(runs.next() == null);

    var whole = button_run.iterate("No buttons — “none”.");
    try expectEqualStrings("No buttons — “none”.", whole.next().?.words);
    try expect(whole.next() == null);
    try expect(!button_run.has("No buttons — “none”."));
    var nothing = button_run.iterate("");
    try expect(nothing.next() == null);
}

test "a stick keeps its letter beside the way it is pushed, and a sign its own" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try button_run.write(&writer, button_names.lookOf("leftx", true, .xbox, .{}));
    var runs = button_run.iterate(writer.buffered());
    const stick = runs.next().?.picture;
    try expectEqual(button_names.Shape.stick, stick.shape);
    try expectEqual(button_names.Mark.left, stick.mark);
    try expectEqualStrings("L", stick.legend);

    writer.end = 0;
    try button_run.write(&writer, button_names.lookOf("south", false, .playstation, .{}));
    runs = button_run.iterate(writer.buffered());
    const cross = runs.next().?.picture;
    try expectEqual(button_names.Mark.cross, cross.mark);
    try expectEqualStrings("", cross.legend);
}

test "nothing breaks a line inside a picture" {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.writeAll("é");
    try button_run.write(&writer, button_names.lookOf("Right Shift", false, .keyboard, .{}));
    try writer.writeAll("x");
    const line = writer.buffered();
    const picture = button_run.next(line, 0);
    try expectEqual(@as(usize, 2), picture);
    const after = button_run.next(line, picture);
    try expectEqual(line.len - 1, after);
    try expectEqual(line.len, button_run.next(line, after));
}

test "a mouse that is moved has nothing on it and is a picture all the same" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try button_run.write(&writer, button_names.wholeStick("MouseDX", .{}).?);
    try button_run.write(&writer, button_names.wholeStick("MouseWheel", .{}).?);
    var plain: [64]u8 = undefined;
    try expectEqualStrings("[Mouse][Mouse wheel]", button_run.plain(writer.buffered(), .{}, &plain));
    // A key with nothing on it is none.
    writer.end = 0;
    try button_run.write(&writer, .{ .shape = .key });
    try expectEqualStrings("", writer.buffered());
}

test "a line is as wide as its words and what is drawn between them" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.writeAll("Hold ");
    try button_run.write(&writer, .{ .shape = .key, .legend = "E" });
    try writer.writeAll(" on");
    const key = @import("button_picture.zig").of(.key, .none);
    try std.testing.expectApproxEqAbs(8 * 0.5 + key.advance(0.5), button_run.width(writer.buffered(), 0.5), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 4 * 0.5), button_run.width("Hold", 0.5), 0.0001);
}

test "private characters that are no picture of ours stay in the words" {
    const lines = [_][]const u8{
        // An icon of a font of the project's own.
        "\u{E001} settings",
        // A picture that never ends, one that only ends, and a shape there is not.
        "press \u{E0A0}Space",
        "press Space\u{E0BF}",
        "\u{E0AF}Space\u{E0BF}",
        // A sign with no end, a sign there is not.
        "\u{E0A1}\u{E0C1}",
        "\u{E0A0}\u{E0C0}",
        // Cut in the middle of a character.
        "x\u{E0A0}"[0..3],
        "\u{E0A0}a word that is a good deal longer than anything on a key\u{E0BF}",
    };
    for (lines) |line| {
        errdefer std.debug.print("line: {s}\n", .{line});
        try expect(!button_run.has(line));
        var runs = button_run.iterate(line);
        try expectEqualStrings(line, runs.next().?.words);
        try expect(runs.next() == null);
        var at: usize = 0;
        while (at < line.len) {
            const then = button_run.next(line, at);
            try expect(then > at and then <= line.len);
            at = then;
        }
    }
}

test "a legend too long for a key is cut between two letters" {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try button_run.write(&writer, .{ .legend = "Leertaste mit Überlängen", .word = "" });
    try expect(writer.buffered().len <= button_run.max_len);
    var runs = button_run.iterate(writer.buffered());
    try expect(std.unicode.utf8ValidateSlice(runs.next().?.picture.legend));
}
