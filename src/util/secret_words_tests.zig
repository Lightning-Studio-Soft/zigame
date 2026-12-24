//! `secret_words`: a held value is gone from a text wherever it stands, and only while it
//! is held.
const std = @import("std");
const secret_words = @import("secret_words.zig");

const expectEqualStrings = std.testing.expectEqualStrings;

fn hidden(comptime text: []const u8) [text.len]u8 {
    var copy: [text.len]u8 = text[0..text.len].*;
    secret_words.hide(&copy);
    return copy;
}

test "secret_words: a held value becomes stars everywhere in a text, until the last who held it lets go" {
    const before = secret_words.count();
    try secret_words.hold("made-up-token");
    try secret_words.hold("made-up-token");
    try expectEqualStrings("sent ************* twice: *************!", &hidden("sent made-up-token twice: made-up-token!"));
    secret_words.letGo("made-up-token");
    try expectEqualStrings("still *************", &hidden("still made-up-token"));
    secret_words.letGo("made-up-token");
    try expectEqualStrings("then made-up-token", &hidden("then made-up-token"));
    try std.testing.expectEqual(before, secret_words.count());
}

test "secret_words: a word a text breaks off in is hidden on both sides of the cut" {
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    var first = "it is made-up-t".*;
    var second = "oken, and more".*;
    const missing = secret_words.hideCut(&first);
    try expectEqualStrings("it is *********", &first);
    try std.testing.expectEqual(@as(usize, 0), secret_words.hideRest(&second, missing));
    try expectEqualStrings("****, and more", &second);
    // One that is whole at the end is done with, and too few letters could be anything.
    var whole = "it is made-up-token".*;
    try std.testing.expectEqual(@as(usize, 0), secret_words.hideCut(&whole));
    try expectEqualStrings("it is *************", &whole);
    var few = "it is made-".*;
    try std.testing.expectEqual(@as(usize, 0), secret_words.hideCut(&few));
    try expectEqualStrings("it is made-", &few);
}

test "secret_words: a word that comes in pieces is hidden once it is there" {
    try secret_words.hold("made-up-token");
    defer secret_words.letGo("made-up-token");
    var text = "so made-up-token it is".*;
    secret_words.hideAdded(text[0..10], 10);
    try expectEqualStrings("so made-up", text[0..10]);
    secret_words.hideAdded(text[0..18], 8);
    try expectEqualStrings("so ************* i", text[0..18]);
}

test "secret_words: a word as short as an everyday one is left alone, and one inside another leaves nothing of that one" {
    try secret_words.hold("true");
    defer secret_words.letGo("true");
    try expectEqualStrings("it is true", &hidden("it is true"));
    try secret_words.hold("made-up-one");
    defer secret_words.letGo("made-up-one");
    try secret_words.hold("made-up-one-and-more");
    defer secret_words.letGo("made-up-one-and-more");
    try expectEqualStrings("a ******************** b ***********", &hidden("a made-up-one-and-more b made-up-one"));
}
