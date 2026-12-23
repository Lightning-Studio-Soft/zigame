//! **The search of "What zigame can do"**: the features a few typed words mean,
//! best first. It answers while a word is still being typed ("trip" finds
//! Tripo), and knows the words the agent's own search knows for a thing
//! (`knowhow/words.zig`: "gamepad" is a controller). Pure: no window, no allocator.
const std = @import("std");
const features = @import("../project/features.zig");
const vocabulary = @import("../knowhow/words.zig");

const Feature = features.Feature;

/// The most rows a search shows.
pub const max_found = 12;
/// The most words of a query that count.
const max_words = 8;

/// What a search found, best first.
pub const Found = struct {
    buffer: [max_found]*const Feature = undefined,
    count: usize = 0,

    pub fn slice(self: *const Found) []const *const Feature {
        return self.buffer[0..self.count];
    }
};

/// How much a word counts by where it stands.
const Place = struct { text: []const u8, weight: u32 };

/// What a row has of a query.
const Worth = struct {
    score: u32 = 0,
    /// How many of its words the row has as they were typed: "faster", where
    /// another row has "fast".
    typed: u32 = 0,

    fn isBefore(self: Worth, other: Worth) bool {
        return self.score > other.score or (self.score == other.score and self.typed > other.typed);
    }
};

fn placesOf(feature: *const Feature) [6]Place {
    return .{
        .{ .text = feature.name, .weight = 12 },
        .{ .text = feature.key, .weight = 12 },
        .{ .text = feature.also, .weight = 5 },
        .{ .text = feature.what, .weight = 5 },
        .{ .text = feature.how, .weight = 2 },
        .{ .text = feature.ask, .weight = 1 },
    };
}

/// The features `query` means, of `list`. A word counts by where the row has it,
/// its name first, and the rows that have far less than the best are left out;
/// words like "how" and "the" do not count. Between equals, the row that has the
/// words as they were typed.
pub fn find(list: []const Feature, query: []const u8) Found {
    var words: [max_words][]const u8 = undefined;
    var lower_buffer: [128]u8 = undefined;
    const lower = std.ascii.lowerString(&lower_buffer, query[0..@min(query.len, lower_buffer.len)]);
    const asked = wordsOf(lower, &words);
    if (asked.len == 0) return .{};

    var worths: [max_found]Worth = undefined;
    var found: Found = .{};
    for (list) |*feature| {
        const worth = worthOf(feature, asked);
        if (worth.score == 0) continue;
        // Kept in order; the list's own order decides between equals.
        var at = found.count;
        while (at > 0 and worth.isBefore(worths[at - 1])) at -= 1;
        if (at == max_found) continue;
        const last = @min(found.count, max_found - 1);
        std.mem.copyBackwards(Worth, worths[at + 1 .. last + 1], worths[at..last]);
        std.mem.copyBackwards(*const Feature, found.buffer[at + 1 .. last + 1], found.buffer[at..last]);
        worths[at] = worth;
        found.buffer[at] = feature;
        found.count = last + 1;
    }
    // Less than half of what the best row has is an answer to another question.
    while (found.count > 0 and worths[found.count - 1].score * 2 < worths[0].score) found.count -= 1;
    return found;
}

/// The words of `query` that say something, as the answers read them
/// (`knowhow/about.zig`): "fast" does, and "run" or "make a game" where nothing
/// else is said. "zigame" says nothing here, where every row is about it.
fn wordsOf(query: []const u8, buffer: *[max_words][]const u8) []const []const u8 {
    for ([_]bool{ false, true }) |weak| {
        var tokens = std.mem.tokenizeAny(u8, query, " \t\n,.;:!?\"'()/");
        var count: usize = 0;
        while (tokens.next()) |word| {
            if (count == max_words) break;
            if (std.mem.eql(u8, word, "zigame")) continue;
            if (vocabulary.isStopWord(word) and (vocabulary.isGrammar(word) or vocabulary.isWeak(word) != weak)) continue;
            buffer[count] = word;
            count += 1;
        }
        if (count > 0) return buffer[0..count];
    }
    return &.{};
}

/// What a matching word is worth wherever it stands. Little: the one word that
/// is a row's name says more than three that are somewhere in its sentences.
const per_word: u32 = 3;

fn worthOf(feature: *const Feature, asked: []const []const u8) Worth {
    var worth: Worth = .{};
    for (asked) |word| {
        var best = weightOf(feature, word) * 2;
        if (vocabulary.synonymsOf(word)) |others| {
            var tokens = std.mem.tokenizeScalar(u8, others, ' ');
            while (tokens.next()) |other| best = @max(best, weightOf(feature, other));
        }
        if (best > 0) worth.score += per_word + best;
        const as_typed = for (placesOf(feature)) |place| {
            if (startsAWord(place.text, word)) break true;
        } else false;
        if (as_typed) worth.typed += 1;
    }
    return worth;
}

/// Where `word` stands best in the row, as the start of a word there.
fn weightOf(feature: *const Feature, word: []const u8) u32 {
    // As long as `words.stem` asks for.
    var stem_buffer: [40]u8 = undefined;
    const stem = if (word.len <= stem_buffer.len) vocabulary.stem(&stem_buffer, word) else word;
    var best: u32 = 0;
    for (placesOf(feature)) |place| {
        if (place.weight > best and (startsAWord(place.text, word) or (stem.len >= 3 and startsAWord(place.text, stem)))) best = place.weight;
    }
    return best;
}

/// Whether a word of `text` starts with `start`, in any case.
fn startsAWord(text: []const u8, start: []const u8) bool {
    if (start.len == 0 or start.len > text.len) return false;
    for (0..text.len - start.len + 1) |at| {
        if (at > 0 and std.ascii.isAlphanumeric(text[at - 1])) continue;
        if (std.ascii.eqlIgnoreCase(text[at..][0..start.len], start)) return true;
    }
    return false;
}

test {
    _ = @import("feature_find_tests.zig");
}
