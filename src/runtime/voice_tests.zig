//! What is on the screen, made to be heard (`voice.zig`).
const std = @import("std");
const voice = @import("voice.zig");

const Line = voice.Line;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn heard(line: *Line, texts: []const []const u8) []const u8 {
    line.* = .{};
    for (texts) |text| line.add(text);
    return line.slice();
}

test "voice: each widget is a sentence, and what is only for the eye is left out" {
    var line: Line = .{};
    const cases = [_]struct { said: []const u8, of: []const []const u8 }{
        .{ .said = "Paused. Resume", .of = &.{ "Paused", "Resume" } },
        // It has its own end already.
        .{ .said = "Really? Yes", .of = &.{ "Really?", "Yes" } },
        .{ .said = "Wait… Ready", .of = &.{ "Wait…", "Ready" } },
        // A button in brackets, the dot of a changed row, the dash of an empty one.
        .{ .said = "Jump. LB", .of = &.{ "Jump •", "[LB]", "—" } },
        .{ .said = "Hold LS then D-pad up", .of = &.{"Hold [LS] then [D-pad up]"} },
        // Lines of one widget belong together.
        .{ .said = "Slot 1, Level 3, 12:04", .of = &.{"Slot 1\nLevel 3\n12:04\n"} },
        .{ .said = "Yes. No", .of = &.{ "", " \n ", "Yes", "\t", "No" } },
        // A gap in a line is a pause.
        .{ .said = "Enter change, Delete clear", .of = &.{"[Enter] change   [Delete] clear   "} },
        .{ .said = "A. B", .of = &.{"A.    B"} },
        .{ .said = "Musik. 80 %. Über alles", .of = &.{ "  Musik ", "80  %", "Über\u{a0}alles" } },
        .{ .said = "Volume, louder", .of = &.{"Volume ▮▮▮▯ , louder →"} },
        .{ .said = "", .of = &.{ "• • •", "[]", "…", " ... " } },
        .{ .said = "So. and then", .of = &.{ "So", "…and then" } },
    };
    for (cases) |case| try expectEqualStrings(case.said, heard(&line, case.of));
}

test "voice: a line that is too long ends at a word, and nothing comes after it" {
    var line: Line = .{};
    line.add("First");
    var long: [voice.max_words + 40]u8 = undefined;
    for (&long, 0..) |*letter, index| letter.* = if (index % 8 == 7) ' ' else 'w';
    line.add(&long);
    line.add("Last");
    try expect(line.full);
    try expect(line.len > voice.max_words - 12 and line.len <= voice.max_words);
    try expect(std.mem.endsWith(u8, line.slice(), " wwwwwww"));
    // One endless word that does not fit is left out whole.
    line = .{};
    line.add("First");
    line.add(&@as([voice.max_words]u8, @splat('w')));
    try expectEqualStrings("First", line.slice());
}

test "voice: broken text is said as far as it is text" {
    var line: Line = .{};
    try expectEqualStrings("a b (c", heard(&line, &.{"a \xff\xfeb\x00\x01 \xc3(c\xe2\x82"}));
    var random = std.Random.DefaultPrng.init(7);
    for (0..200) |_| {
        var noise: [700]u8 = undefined;
        random.random().bytes(&noise);
        const words = heard(&line, &.{ noise[0..random.random().uintLessThan(usize, noise.len)], "end" });
        try expect(std.unicode.utf8ValidateSlice(words));
        try expect(std.mem.indexOfAny(u8, words, "\n\r\x00[]") == null);
    }
}

test "voice: the one for tests keeps the last of what it was told, in order" {
    var recording: voice.RecordingVoice = .{};
    const speaker = recording.voice();
    speaker.say("", .now);
    try expectEqual(@as(usize, 0), recording.count);
    try expectEqualStrings("", recording.last());
    speaker.say("one", .now);
    speaker.say("two", .after);
    speaker.stop();
    speaker.pump();
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("one\n+ two\n", recording.since(0, &buffer));
    try expectEqualStrings("+ two\n", recording.since(1, &buffer));
    try expectEqualStrings("two", recording.last());
    try expectEqual(@as(usize, 1), recording.stops);
    for (0..40) |_| speaker.say("again", .now);
    try expectEqual(@as(usize, 42), recording.count);
    try expectEqualStrings("again", recording.last());
}
