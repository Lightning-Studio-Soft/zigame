const std = @import("std");
const Sentence = @import("sentence.zig").Sentence;

test "a sentence holds what was said last" {
    var why = Sentence(64){};
    try std.testing.expectEqualStrings("", why.message());
    why.set("row {d} is too long", .{7});
    why.set("no such key: {s}", .{"speed"});
    try std.testing.expectEqualStrings("no such key: speed", why.message());
}

test "a sentence that is too long is cut, never lost" {
    const why = Sentence(16).of("{s}", .{"twenty letters are too many"});
    try std.testing.expectEqualStrings("twenty letter...", why.message());
}

test "a cut never leaves half a character" {
    // The two bytes of the last "é" that fits would straddle the cut.
    const why = Sentence(10).of("{s}", .{"abcdefé and more"});
    try std.testing.expectEqualStrings("abcdef...", why.message());
}
