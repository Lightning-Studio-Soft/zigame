//! One letter as a person sees it: `src/ui/graphemes.zig`.
const std = @import("std");
const testing = std.testing;
const graphemes = @import("graphemes.zig");

test "one letter is what a person sees as one, whatever it is made of" {
    for ([_][]const u8{
        "a",
        "é",
        "e\u{301}",
        "\u{1F600}",
        "\u{1F44D}\u{1F3FD}",
        "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}",
        "\u{1F1EB}\u{1F1F7}",
        "\u{2764}\u{FE0F}",
        "한",
        "\u{1112}\u{1161}\u{11AB}",
        "นี้",
        "\r\n",
        "כּ",
        "字",
        "\xFF",
    }) |letter| {
        try testing.expectEqual(letter.len, graphemes.next(letter, 0));
        try testing.expectEqual(@as(usize, 0), graphemes.previous(letter, letter.len));
        try testing.expectEqual(@as(usize, 1), graphemes.count(letter));
    }
    // Two flags are four signs in a row, and two letters.
    try testing.expectEqual(@as(usize, 2), graphemes.count("\u{1F1EB}\u{1F1F7}\u{1F1E7}\u{1F1F7}"));
    try testing.expectEqual(@as(usize, 6), graphemes.count("Zoë\n\u{1F600}!"));
    try testing.expectEqualStrings("Zoë", graphemes.beginning("Zoë the brave", 3));
    try testing.expectEqualStrings("Zoë", graphemes.beginning("Zoë", 30));
}

test "going back over a text stops where going forward does" {
    const text = "Ab e\u{301}\u{1F468}\u{200D}\u{1F469}\u{1F1EB}\u{1F1F7}\r\nשָׁלוֹם 한글 \xE9\x80 end";
    var stops: [64]usize = undefined;
    var found: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (found += 1) {
        stops[found] = index;
        index = graphemes.next(text, index);
    }
    index = text.len;
    while (found > 0) {
        found -= 1;
        index = graphemes.previous(text, index);
        try testing.expectEqual(stops[found], index);
    }
    try testing.expectEqual(@as(usize, 0), index);
}

test "a place inside a letter is the end of that letter" {
    const text = "e\u{301}\u{1F468}\u{200D}\u{1F469}\u{1F1EB}\u{1F1F7}\u{1F1E9}x";
    var stop: usize = 0;
    for (0..text.len + 1) |index| {
        if (index > stop) stop = graphemes.next(text, stop);
        try testing.expectEqual(stop, graphemes.boundaryAt(text, index));
    }
    try testing.expectEqual(text.len, graphemes.boundaryAt(text, text.len + 9));
    try testing.expectEqual(@as(usize, 0), graphemes.boundaryAt("", 3));
}

test "a letter far into a long line is found without reading the whole line" {
    const line: [5000]u8 = @splat('a');
    try testing.expectEqual(@as(usize, 4998), graphemes.previous(&line, 4999));
}

test "a word is a run of letters, and the spaces behind it go with it" {
    const text = "Hello, brave  Zoë!\nNext_1 line";
    var index: usize = 0;
    for ([_]usize{ 5, 7, 14, 18, 19, 20, 27, 31 }) |stop| {
        index = graphemes.nextWord(text, index);
        try testing.expectEqual(stop, index);
    }
    for ([_]usize{ 27, 20, 19, 18, 14, 7, 5, 0 }) |stop| {
        index = graphemes.previousWord(text, index);
        try testing.expectEqual(stop, index);
    }
    try testing.expectEqual([2]usize{ 7, 12 }, graphemes.wordAround(text, 9));
    try testing.expectEqual([2]usize{ 12, 14 }, graphemes.wordAround(text, 13));
    // At the end of a line it is the word before.
    try testing.expectEqual([2]usize{ 18, 19 }, graphemes.wordAround(text, 19));
    try testing.expectEqual([2]usize{ 27, 31 }, graphemes.wordAround(text, 31));
    try testing.expectEqual([2]usize{ 0, 0 }, graphemes.wordAround("", 0));
}
