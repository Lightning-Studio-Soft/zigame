//! **What is slow in a question.** The game, because somebody wants it so (`isWished`:
//! "make the game slower") or because something is wrong (`complaint`: "rain makes my
//! game slow"). Or a thing in it ("my car is too slow", "slow rain"), and then the
//! question is about that thing. Only plain sentences are read so; every other one is
//! ranked by all its words (`about.zig`).
const std = @import("std");
const words = @import("words.zig");

/// **Whether `text` wants the game slower**: "make the game slower", "how do I slow it
/// down", "make everything slow". "The game got slower" and "do shadows make it slower"
/// say that something is wrong, and "make the wolves slower" is about wolves.
pub fn isWished(text: []const u8) bool {
    // Nothing stands before the wish, or whoever has it.
    var may_wish = true;
    var makes = false;
    // "Make a slow game" is about a game.
    var names_the_game = false;
    var before: Word = .nothing;
    var tokens: words.Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        const word: Word = .of(token, before);
        if (makes) {
            switch (word) {
                .slow => if (names_the_game or std.mem.eql(u8, token, "slower")) return true else {
                    makes = false;
                },
                .nothing, .article, .inside, .joins => {},
                .game => names_the_game = true,
                // "I make a level and it is slow".
                .it => {
                    makes = !names_the_game;
                    names_the_game = true;
                },
                else => if (std.mem.eql(u8, token, "time")) {
                    names_the_game = true;
                } else if (!std.mem.eql(u8, token, "go")) {
                    makes = false;
                },
            }
        } else if (may_wish and std.mem.eql(u8, token, "make")) {
            makes = true;
            names_the_game = false;
        } else if (may_wish and std.mem.eql(u8, token, "slow") and slowsTheGame(tokens)) {
            return true;
        }
        may_wish = wishers.has(token);
        before = word;
    }
    return false;
}

/// "Slow the game", "slow it down", "slow time", "slow down when I aim", by what
/// follows the "slow".
fn slowsTheGame(after_slow: words.Tokens) bool {
    var tokens = after_slow;
    var has_article = false;
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "down") or std.mem.eql(u8, token, "time")) return true;
        switch (Word.of(token, .nothing)) {
            .article => has_article = true,
            .it => return true,
            .game => if (has_article) return true,
            else => return false,
        }
    }
    return false;
}

const wishers = std.StaticStringMap(void).initComptime(.{ .{"i"}, .{"you"}, .{"we"}, .{"me"}, .{"us"}, .{"to"}, .{"and"}, .{"please"}, .{"fast"} });

/// **What somebody asks who says that the game is slow**, whatever they blame: "slow"
/// for "rain makes my game slow" and "too many lights slow the game down", "lag" for
/// "since the storm it stutters". Null where a thing is slow ("the rain in my game is
/// too slow"), where slow is what they want ("a spell that slows everything"), and for
/// a lag between computers.
pub fn complaint(text: []const u8) ?[]const u8 {
    var asked: ?[]const u8 = null;
    // What the words so far are about, and what the last of them was.
    var about: Word = .nothing;
    var before: Word = .nothing;
    var tokens: words.Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        const word: Word = .of(token, before);
        switch (word) {
            .nothing, .inside, .joins => {},
            .article => continue,
            .network => return null,
            .describes => break,
            // "Horribly slow".
            .thing => if (!std.mem.endsWith(u8, token, "ly")) {
                about = .thing;
            },
            .rate => about = .rate,
            // Not "the rain in my game", nor "my boat floats but it is slow".
            .game => if (about != .thing or before != .inside) {
                about = .game;
            },
            .it => if (about != .thing or before != .joins) {
                about = .game;
            },
            .brings => if (about == .thing) {
                about = .nothing;
            },
            .slow, .lag, .freeze, .few => {
                const next: Word = .after(tokens);
                const is_the_game = switch (next) {
                    .game => word == .slow or word == .lag,
                    .rate => word == .few,
                    .thing => word == .lag and (about == .game or (about == .nothing and std.mem.eql(u8, token, "lag"))),
                    else => switch (word) {
                        .lag => about != .thing,
                        .few => about == .rate,
                        else => about == .game or about == .rate,
                    },
                };
                if (is_the_game and asked == null) asked = if (word == .few) "lag" else @tagName(word);
                if (!is_the_game and next == .thing) about = .thing;
            },
        }
        before = word;
    }
    return asked;
}

/// What a word is to a sentence about something slow.
const Word = enum {
    /// That it is: a row is asked for by these names.
    slow,
    lag,
    freeze,
    /// The game itself, and what may stand for it.
    game,
    it,
    /// How many pictures a second there are, and that they are few.
    rate,
    few,
    /// Whatever else has a name.
    thing,
    /// It names nothing.
    nothing,
    article,
    inside,
    joins,
    /// What follows is not said of what came before: "rain causes lag".
    brings,
    /// What follows is one of many, or wanted: "a spell that slows everything".
    describes,
    /// Between computers a lag has other reasons.
    network,

    fn list(self: Word) []const u8 {
        return switch (self) {
            .slow => "slow slower slows slowed slowing slowly",
            .lag => "lag lags lagged lagging laggy stutter stutters stuttered stuttering choppy jerky janky sluggish",
            .freeze => "freezes freezing froze hangs",
            .game => "game level scene world map",
            .it => "it everything",
            .rate => "fps framerate frame frames performance",
            .few => "drop drops dropped dropping low bad poor worse kill kills",
            .thing => "",
            .nothing => "rate got getting goes becomes became feels seems starts started keeps running always sometimes often now again today anymore " ++
                "much bit lot super pretty big huge random whole entire since after because during whenever near once",
            .article => "a an the my down",
            .inside => "in of",
            .joins => "and but",
            .brings => "has have with without no not less fix reduce remove stop avoid prevent cause causes causing gives",
            .describes => "that where",
            .network => "online multiplayer network internet server connection ping",
        };
    }

    /// `before` is the word it follows: "it runs slowly" says that it is slow, "it slowly
    /// gets dark" does not.
    fn of(token: []const u8, before: Word) Word {
        if (before != .nothing and std.mem.eql(u8, token, "slowly")) return .nothing;
        for (std.enums.values(Word)) |word| {
            var each = std.mem.tokenizeScalar(u8, word.list(), ' ');
            while (each.next()) |own| if (std.mem.eql(u8, own, token)) return word;
        }
        return if (words.isGrammar(token) or words.isWeak(token)) .nothing else .thing;
    }

    /// What stands right after a word: "slow doors", "slows the game down".
    fn after(from: words.Tokens) Word {
        var tokens = from;
        var has_article = false;
        while (tokens.next()) |token| {
            const word: Word = .of(token, .nothing);
            return switch (word) {
                .article => {
                    has_article = true;
                    continue;
                },
                .it => .game,
                // "A slow game" is one that somebody makes.
                .game => if (has_article) .game else .thing,
                else => word,
            };
        }
        return .nothing;
    }
};

test "slow: whoever says that the game is slow asks why, whatever they blame" {
    for ([_][2][]const u8{
        .{ "rain makes my game slow", "slow" },
        .{ "too many lights slow the game down", "slow" },
        .{ "is rain slowing down my game", "slow" },
        .{ "the game is slow when it rains", "slow" },
        .{ "it is slow since I added the rain", "slow" },
        .{ "my game gets a lot slower with fog", "slow" },
        .{ "the game is horribly slow near the sea", "slow" },
        .{ "my game runs slowly in the forest", "slow" },
        .{ "the smoke slows everything down", "slow" },
        .{ "the crowd makes it lag", "lag" },
        .{ "since the storm the game stutters", "lag" },
        .{ "how do I fix the lag in the forest", "lag" },
        .{ "a huge lag spike when enemies spawn", "lag" },
        .{ "rain causes lag", "lag" },
        .{ "fps drops in the rain", "lag" },
        .{ "bad performance with many enemies", "lag" },
        .{ "the rain kills the frame rate", "lag" },
        .{ "the game freezes when a zombie spawns", "freeze" },
    }) |row| {
        errdefer std.debug.print("\"{s}\" asks for {s}\n", .{ row[0], complaint(row[0]) orelse "all its words" });
        try std.testing.expect(!isWished(row[0]));
        try std.testing.expectEqualStrings(row[1], complaint(row[0]) orelse "");
    }
}

test "slow: a slow thing, slow as somebody wants it, and a lag between computers are no complaint" {
    for ([_][]const u8{
        "my car is too slow",
        "slow rain",
        "make the rain slower",
        "the rain in my game is too slow",
        "my boat floats but it is slow",
        "my game has slow doors",
        "a slow game about farming",
        "the mud makes the car slow",
        "the wind slows the boat down",
        "it slowly gets dark",
        "time slows down when I stand still",
        "a spell that slows everything down",
        "the camera lags behind the hero",
        "choppy water in a storm",
        "lag in online matches",
        "the fire rate is too low",
        "an fps with bad guys",
        "freeze the game on a hit",
    }) |text| {
        errdefer std.debug.print("\"{s}\" asks for {s}\n", .{ text, complaint(text) orelse "all its words" });
        try std.testing.expect(!isWished(text) and complaint(text) == null);
    }
}

test "slow: the game is wanted slower, or everything in it, and not the wolves" {
    for ([_][]const u8{
        "make the game slower",
        "make it a bit slower",
        "it is too fast, make it slower",
        "how do I make everything slow when I aim",
        "make the game run slowly",
        "make time go slower",
        "how do I slow it down",
        "slow the game while I aim",
        "can I slow time",
    }) |text| {
        errdefer std.debug.print("\"{s}\" is no wish\n", .{text});
        try std.testing.expect(isWished(text));
    }
    for ([_][]const u8{
        "make the wolves slower",
        "make a slow game",
        "make it slowly get dark",
        "how do I make my game less slow",
        "I make a level and it is slow",
        "what makes the game slow",
        "slow the car down",
    }) |text| {
        errdefer std.debug.print("\"{s}\" is a wish\n", .{text});
        try std.testing.expect(!isWished(text));
    }
}
