//! **A misspelt word**, read as the one that was meant: "publsih", "setings",
//! "vidoe". Only a word that nothing here knows is looked at, only one slip of
//! the kind fingers make is forgiven, a real word stays what it is, and an answer
//! says how it read the word, so a wrong guess is seen.
const std = @import("std");
const words = @import("words.zig");

const Allocator = std.mem.Allocator;

/// The words a slip is looked for among.
pub const Vocabulary = struct {
    known: std.StringArrayHashMapUnmanaged(void) = .empty,

    /// Adds every word of `text`. `arena` keeps them.
    pub fn add(self: *Vocabulary, arena: Allocator, text: []const u8) error{OutOfMemory}!void {
        var tokens: words.Tokens = .{ .text = text };
        while (tokens.next()) |word| {
            if (word.len < shortest or self.known.contains(word)) continue;
            try self.known.put(arena, try arena.dupe(u8, word), {});
        }
    }

    /// The word `misspelt` was meant to be, or null.
    pub fn nearest(self: *const Vocabulary, misspelt: []const u8) ?[]const u8 {
        if (misspelt.len < shortest) return null;
        // Of two that fit, the longer: a letter left out is the usual slip.
        var best: ?[]const u8 = null;
        for (self.known.keys()) |word| {
            if (!isSlip(misspelt, word)) continue;
            if (best == null or word.len > best.?.len) best = word;
        }
        return best;
    }
};

/// The shortest word looked at: a slip in a shorter one makes another word.
const shortest = 5;
/// The shortest word one letter of which may be wrong: "snake" is no "shake".
const shortest_with_wrong_letter = 8;

/// **Words that mean themselves**, though a word of the rows is one slip away: "crouch"
/// is no "couch", "stream" no "steam". From the ten thousand commonest of English and what
/// people put in games. What is more often the slip is not here: "form" is "from".
const real_words = std.StaticStringMap(void).initComptime(.{
    .{"angel"},    .{"attacked"}, .{"auction"}, .{"beats"},      .{"bends"},      .{"bleeding"},  .{"boring"},   .{"bother"},    .{"brought"},    .{"chosen"},
    .{"compete"},  .{"contract"}, .{"crouch"},  .{"difficulty"}, .{"director"},   .{"directors"}, .{"diving"},   .{"driven"},    .{"farther"},    .{"featured"},
    .{"finder"},   .{"finger"},   .{"flight"},  .{"froze"},      .{"handling"},   .{"healthy"},   .{"heaven"},   .{"infinity"},  .{"inset"},      .{"modes"},
    .{"monkey"},   .{"moral"},    .{"movies"},  .{"multiply"},   .{"naive"},      .{"palace"},    .{"pants"},    .{"pierce"},    .{"plains"},     .{"plane"},
    .{"planes"},   .{"planks"},   .{"plant"},   .{"pointing"},   .{"precious"},   .{"prince"},    .{"printing"}, .{"programme"}, .{"programmes"}, .{"projected"},
    .{"rally"},    .{"relay"},    .{"reply"},   .{"reused"},     .{"revolution"}, .{"shard"},     .{"singing"},  .{"spelling"},  .{"spells"},     .{"spends"},
    .{"stars"},    .{"stats"},    .{"sticky"},  .{"stories"},    .{"stormy"},     .{"strand"},    .{"stream"},   .{"streaming"}, .{"stronger"},   .{"tables"},
    .{"thorough"}, .{"thrown"},   .{"tiers"},   .{"timber"},     .{"tired"},      .{"trial"},     .{"tribal"},   .{"tribes"},    .{"unloading"},  .{"waist"},
    .{"wherever"},
});

/// Whether `misspelt` is `word` with one slip: two letters swapped, one left
/// out, one too many or, in a long word, a wrong one. The first letter is right:
/// fingers begin well.
pub fn isSlip(misspelt: []const u8, word: []const u8) bool {
    if (misspelt.len == 0 or word.len == 0 or misspelt[0] != word[0]) return false;
    var same: usize = 0;
    while (same < misspelt.len and same < word.len and misspelt[same] == word[same]) same += 1;
    const left = misspelt[same..];
    const right = word[same..];
    if (left.len == 0 and right.len == 0) return false;
    if (left.len == right.len) {
        if (left.len >= 2 and left[0] == right[1] and left[1] == right[0] and std.mem.eql(u8, left[2..], right[2..])) return true;
        return word.len >= shortest_with_wrong_letter and std.mem.eql(u8, left[1..], right[1..]);
    }
    if (left.len + 1 == right.len) return std.mem.eql(u8, left, right[1..]);
    if (left.len == right.len + 1) return std.mem.eql(u8, left[1..], right);
    return false;
}

/// `text` with each word that nothing knows read as the one it is a slip of, and
/// `read_as` saying so in a line. `known` tells: `hasTerm(term)` whether a word is
/// known, `says(word)` whether one known by its ending alone ("multiplyer" is no
/// "multiply") is written so anywhere.
pub fn correct(arena: Allocator, vocabulary: *const Vocabulary, text: []const u8, known: anytype, read_as: *[]const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var said: std.ArrayList(u8) = .empty;
    var tokens: words.Tokens = .{ .text = text };
    var copied: usize = 0;
    while (tokens.next()) |word| {
        const start = tokens.at - @min(tokens.at, word.len);
        // An identifier is written as it is meant.
        if (std.mem.indexOfAny(u8, text[start..tokens.at], "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") != null) continue;
        if (real_words.has(word) or words.isStopWord(word) or words.isGrammar(word) or words.synonymsOf(word) != null) continue;
        const term = words.termOf(word);
        const unknown = !known.hasTerm(term);
        const little = if (unknown) grammarOf(word) else null;
        const meant = little orelse vocabulary.nearest(word) orelse continue;
        if (!unknown and (known.says(word) or words.termOf(meant) == term)) continue;
        try out.appendSlice(arena, text[copied..start]);
        try out.appendSlice(arena, meant);
        copied = tokens.at;
        if (little == null) try said.print(arena, "{s}\"{s}\" as \"{s}\"", .{ if (said.items.len == 0) "" else ", ", word, meant });
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    if (said.items.len != 0) read_as.* = try std.fmt.allocPrint(arena, "(Read {s}.)\n", .{said.items});
    return out.items;
}

/// The little word of a question that `word` is a slip of, or null: `hwo`,
/// `waht`, `teh`, `wher`.
pub fn grammarOf(word: []const u8) ?[]const u8 {
    if (word.len < 3) return null;
    return for (words.grammarWords()) |little| {
        if (little.len < 3) continue;
        // In a word this short only a swap, or a letter left out of a longer one.
        const swapped = little.len == word.len and isSlip(word, little) and !std.mem.eql(u8, word[0 .. word.len - 1], little[0 .. word.len - 1]);
        const left_out = little.len == word.len + 1 and word.len >= 4 and isSlip(word, little);
        if ((swapped and isSwap(word, little)) or left_out) break little;
    } else null;
}

fn isSwap(left: []const u8, right: []const u8) bool {
    var same: usize = 0;
    while (same < left.len and left[same] == right[same]) same += 1;
    return same + 1 < left.len and left[same] == right[same + 1] and left[same + 1] == right[same];
}

test "spelling: one slip is read as the word that was meant, another word is not" {
    for ([_][2][]const u8{
        .{ "publsih", "publish" },        .{ "setings", "settings" },   .{ "vidoe", "video" },         .{ "multiplyer", "multiplayer" },
        .{ "enviroment", "environment" }, .{ "charcter", "character" }, .{ "anamation", "animation" }, .{ "controlller", "controller" },
    }) |pair| try std.testing.expect(isSlip(pair[0], pair[1]));
    for ([_][2][]const u8{
        .{ "snake", "shake" }, .{ "house", "mouse" }, .{ "publish", "publish" }, .{ "dialogue", "dialog" }, .{ "sword", "words" }, .{ "boat", "coat" },
    }) |pair| try std.testing.expect(!isSlip(pair[0], pair[1]));
}

test "spelling: the little words of a question may be misspelt too" {
    for ([_][]const u8{ "hwo", "waht", "teh", "wher", "shoud", "somthing" }) |word| try std.testing.expect(grammarOf(word) != null);
    for ([_][]const u8{ "dome", "two", "gate", "ice", "wall", "moss", "time" }) |word| try std.testing.expect(grammarOf(word) == null);
    try std.testing.expectEqualStrings("where", grammarOf("wher").?);
}
