//! **Search**: a question's words against every entry, ranked (`how_to`).
//!
//! BM25 over weighted fields (a word in a name counts six times one in the
//! text), a question's word standing for its synonyms at a discount
//! (`words.synonyms`), a nudge for the kind the question names ("in a play
//! test"), and nothing else: no network, no model, the same answer for the same
//! question on every machine.
const std = @import("std");
const words = @import("words.zig");
const entry_mod = @import("entry.zig");

const Allocator = std.mem.Allocator;
const Entry = entry_mod.Entry;
const Kind = entry_mod.Kind;
const Term = words.Term;

const Posting = struct { entry: u32, weight: f32 };

/// Whether a word says nothing, so no entry is found by it.
pub const Skips = *const fn (word: []const u8) bool;

/// How much a word counts by where it stands.
const name_weight: f32 = 6;
const signature_weight: f32 = 1.5;
/// A doc's heading says what its paragraph is about; a function's says which
/// part of the reference it is in.
const doc_section_weight: f32 = 2.5;
const section_weight: f32 = 0.8;
const head_weight: f32 = 2;
const fields_weight: f32 = 2.5;
const text_weight: f32 = 1;
const also_weight: f32 = 0.7;

/// What a word of a component's fields adds to its entry's length.
const field_length: f32 = 0.2;

/// What a synonym is worth beside the word itself: the first of a row, the rest.
const synonym_share = [2]f32{ 0.8, 0.6 };

/// How far repeated and weighted words go on counting.
const k1: f32 = 3.5;
const length_share: f32 = 0.45;

pub const Index = struct {
    entries: []const Entry,
    postings: std.AutoHashMapUnmanaged(Term, std.ArrayList(Posting)) = .empty,
    lengths: []f32,
    average: f32,
    /// Every name in lower case, and the first entry that has it.
    names: std.StringHashMapUnmanaged(u32) = .empty,

    /// `arena` keeps the index and must outlive it, like `entries`.
    pub fn build(arena: Allocator, entries: []const Entry) error{OutOfMemory}!Index {
        return buildSkipping(arena, entries, &words.isStopWord);
    }

    /// `build` over every word but the ones `skips` answers true for.
    pub fn buildSkipping(arena: Allocator, entries: []const Entry, skips: Skips) error{OutOfMemory}!Index {
        var index: Index = .{ .entries = entries, .lengths = try arena.alloc(f32, entries.len), .average = 1 };
        var counts: std.AutoArrayHashMapUnmanaged(Term, f32) = .empty;
        var sum: f64 = 0;
        for (entries, 0..) |*entry, at| {
            counts.clearRetainingCapacity();
            var length: f32 = 0;
            for (entry.names) |name| {
                length += try count(arena, skips, &counts, name, name_weight);
                const slot = try index.names.getOrPut(arena, try std.ascii.allocLowerString(arena, name));
                if (!slot.found_existing) slot.value_ptr.* = @intCast(at);
            }
            length += try count(arena, skips, &counts, entry.signature, signature_weight);
            length += try count(arena, skips, &counts, entry.section, if (entry.kind == .doc) doc_section_weight else section_weight);
            const first = headEnd(entry.text);
            length += try count(arena, skips, &counts, entry.text[0..first], head_weight);
            length += try count(arena, skips, &counts, entry.text[first..], text_weight);
            // A component of forty fields is not a long text about nothing:
            // its fields' words count little towards its length.
            length += field_length * try countOnce(arena, skips, &counts, entry.fields, fields_weight);
            length += field_length * try count(arena, skips, &counts, entry.also, also_weight);
            index.lengths[at] = length;
            sum += length;
            for (counts.keys(), counts.values()) |term, weight| {
                const slot = try index.postings.getOrPut(arena, term);
                if (!slot.found_existing) slot.value_ptr.* = .empty;
                try slot.value_ptr.append(arena, .{ .entry = @intCast(at), .weight = weight });
            }
        }
        if (entries.len != 0) index.average = @floatCast(sum / @as(f64, @floatFromInt(entries.len)));
        return index;
    }

    /// The entry named `name`, any case, or null.
    pub fn named(self: *const Index, name: []const u8) ?u32 {
        var buffer: [128]u8 = undefined;
        if (name.len > buffer.len) return null;
        return self.names.get(std.ascii.lowerString(&buffer, name));
    }

    /// How many entries have `term`.
    pub fn known(self: *const Index, term: Term) usize {
        return if (self.postings.getPtr(term)) |list| list.items.len else 0;
    }
};

/// Adds each word of `text` to `counts` at `weight`; answers the length added.
fn count(arena: Allocator, skips: Skips, counts: *std.AutoArrayHashMapUnmanaged(Term, f32), text: []const u8, weight: f32) error{OutOfMemory}!f32 {
    var tokens: words.Tokens = .{ .text = text };
    var length: f32 = 0;
    while (tokens.next()) |word| {
        if (skips(word)) continue;
        const slot = try counts.getOrPutValue(arena, words.termOf(word), 0);
        slot.value_ptr.* += weight;
        length += 1;
    }
    return length;
}

/// `count`, each word once however often it is said: `glow_size`, `glow_color`
/// and `glow_strength` are one thing a Text does.
fn countOnce(arena: Allocator, skips: Skips, counts: *std.AutoArrayHashMapUnmanaged(Term, f32), text: []const u8, weight: f32) error{OutOfMemory}!f32 {
    var said: std.AutoHashMapUnmanaged(Term, void) = .empty;
    defer said.deinit(arena);
    var tokens: words.Tokens = .{ .text = text };
    var length: f32 = 0;
    while (tokens.next()) |word| {
        if (skips(word)) continue;
        const term = words.termOf(word);
        if ((try said.getOrPut(arena, term)).found_existing) continue;
        const slot = try counts.getOrPutValue(arena, term, 0);
        slot.value_ptr.* += weight;
        length += 1;
    }
    return length;
}

/// Where the clause `text` opens with ends: what the thing is, before what
/// else there is to say.
fn headEnd(text: []const u8) usize {
    var end = text.len;
    for ([_][]const u8{ ". ", ": ", "; ", " — ", " (" }) |mark| {
        // "Seeded: …" opens with a label, not a clause.
        if (std.mem.indexOfPos(u8, text, @min(text.len, 20), mark)) |at| end = @min(end, at);
    }
    return end;
}

/// Where `text`'s first sentence ends: after `. ` (or the text's end), not
/// inside `e.g.`.
pub fn sentenceEnd(text: []const u8) usize {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, ". ")) |dot| {
        const abbreviated = std.mem.endsWith(u8, text[0..dot], "e.g") or std.mem.endsWith(u8, text[0..dot], "i.e");
        if (!abbreviated) return dot + 1;
        at = dot + 2;
    }
    return text.len;
}

/// One word of a question with what it stands for.
pub const Asked = struct {
    /// As asked, lower case.
    word: []const u8,
    variants: []Variant,
    /// How much it tells entries apart, from how many have it.
    weight: f32,
    /// Whether the engine has the word or a synonym of it: a feature says it,
    /// or more than a passing mention in the docs.
    known: bool,

    fn in(self: *const Asked, text: []const u8) bool {
        var tokens: words.Tokens = .{ .text = text };
        while (tokens.next()) |word| {
            const term = words.termOf(word);
            for (self.variants) |variant| if (variant.term == term) return true;
        }
        return false;
    }

    pub const Variant = struct {
        term: Term,
        share: f32,
        /// False where another word of the question already counts the term:
        /// "rain and dust particles" is one thing asked for, not three.
        scores: bool = true,
    };
};

pub const Question = struct {
    words: []const Asked,
    /// The kinds the question names ("from a script", "in a play test").
    wants: std.EnumSet(Kind) = .empty,

    /// Whether `asked`, or a word it stands for, is anywhere in `entry`.
    pub fn covers(asked: *const Asked, entry: *const Entry) bool {
        for (entry.names) |name| if (asked.in(name)) return true;
        return asked.in(entry.signature) or asked.in(entry.section) or asked.in(entry.text) or
            asked.in(entry.fields) or asked.in(entry.also);
    }

    /// Whether any variant of any asked word is in `text`: how an answer picks
    /// the fields a question is about. The sum of the weights that are.
    pub fn score(self: *const Question, text: []const u8) f32 {
        var sum: f32 = 0;
        for (self.words) |asked| {
            var best: f32 = 0;
            var tokens: words.Tokens = .{ .text = text };
            while (tokens.next()) |word| {
                const term = words.termOf(word);
                for (asked.variants) |variant| {
                    if (variant.term == term) best = @max(best, variant.share);
                }
            }
            sum += best * asked.weight;
        }
        return sum;
    }
};

/// What such a word is worth as a word: "read a variable in a script" is about
/// variables.
const kind_word_share: f32 = 0.35;

/// Words that name the kind of thing wanted as well as a subject.
const kind_words = [_]struct { word: []const u8, kinds: []const Kind }{
    .{ .word = "script", .kinds = &.{.lua} },
    .{ .word = "lua", .kinds = &.{.lua} },
    .{ .word = "function", .kinds = &.{.lua} },
    .{ .word = "test", .kinds = &.{.play_test} },
    .{ .word = "tests", .kinds = &.{.play_test} },
    .{ .word = "event", .kinds = &.{.event} },
    .{ .word = "events", .kinds = &.{.event} },
    .{ .word = "component", .kinds = &.{.component} },
    .{ .word = "tool", .kinds = &.{.tool} },
    .{ .word = "command", .kinds = &.{.command} },
    .{ .word = "recipe", .kinds = &.{.recipe} },
    .{ .word = "template", .kinds = &.{.game} },
};

/// The question's words, each with its synonyms and its weight over `indexes`.
pub fn ask(arena: Allocator, indexes: []const *const Index, text: []const u8) error{OutOfMemory}!Question {
    var asked: std.ArrayList(Asked) = .empty;
    var question: Question = .{ .words = &.{} };
    var total: f32 = 0;
    for (indexes) |index| total += @floatFromInt(index.entries.len);
    var tokens: std.ArrayList([]const u8) = .empty;
    var split: words.Tokens = .{ .text = text };
    while (split.next()) |token| try tokens.append(arena, try arena.dupe(u8, token));
    var at: usize = 0;
    while (at < tokens.items.len) : (at += 1) {
        const token = tokens.items[at];
        // "check if two things touch" is about touching.
        if (at + 1 < tokens.items.len and words.isAskingWhether(token, tokens.items[at + 1])) continue;
        var names_kind = false;
        for (kind_words) |row| {
            if (!std.mem.eql(u8, row.word, token)) continue;
            names_kind = true;
            for (row.kinds) |kind| question.wants.insert(kind);
        }
        var word = token;
        var variants: std.ArrayList(Asked.Variant) = .empty;
        const phrase = if (at + 1 < tokens.items.len) words.phrase(token, tokens.items[at + 1]) else null;
        if (phrase != null) {
            word = try std.fmt.allocPrint(arena, "{s} {s}", .{ token, tokens.items[at + 1] });
            at += 1;
        } else {
            if (words.isStopWord(token)) continue;
            const own = words.termOf(token);
            if (for (asked.items) |earlier| {
                if (earlier.variants[0].term == own) break true;
            } else false) continue;
            try variants.append(arena, .{ .term = own, .share = 1 });
        }
        if (phrase orelse words.synonymsOf(token)) |others| {
            var list = std.mem.tokenizeScalar(u8, others, ' ');
            var place: usize = 0;
            while (list.next()) |other| {
                const term = words.termOf(other);
                for (variants.items) |variant| {
                    if (variant.term == term) break;
                } else {
                    try variants.append(arena, .{ .term = term, .share = if (phrase != null and place == 0) 1 else synonym_share[@min(place, 1)] });
                    place += 1;
                }
            }
        }
        // The word itself sets the weight when the engine uses it.
        var frequency: usize = 0;
        for (variants.items) |variant| {
            for (indexes) |index| frequency += index.known(variant.term);
            if (frequency != 0 and variant.share == 1) break;
        }
        const seen: f32 = @floatFromInt(frequency);
        try asked.append(arena, .{
            .word = word,
            .variants = variants.items,
            .weight = @log(1 + (total - seen + 0.5) / (seen + 0.5)) * @as(f32, if (names_kind) kind_word_share else 1),
            .known = isKnown(indexes, variants.items),
        });
    }
    // "press a button in a play test" is not about playing.
    if (question.wants.contains(.play_test)) for (asked.items) |*word| {
        if (std.mem.eql(u8, word.word, "play")) word.weight *= kind_word_share;
    };
    for (asked.items, 0..) |*word, own_at| {
        for (word.variants) |*variant| variant.scores = for (asked.items, 0..) |*other, other_at| {
            if (other_at == own_at) continue;
            for (other.variants) |taken| {
                if (taken.term == variant.term and (taken.share > variant.share or (taken.share == variant.share and other_at < own_at))) break;
            } else continue;
            break false;
        } else true;
    }
    question.words = asked.items;
    return question;
}

/// Docs paragraphs that make a word the engine's when no feature says it.
const known_mentions = 3;

fn isKnown(indexes: []const *const Index, variants: []const Asked.Variant) bool {
    var mentions: usize = 0;
    for (indexes) |index| for (variants) |variant| {
        const list = index.postings.getPtr(variant.term) orelse continue;
        for (list.items) |posting| {
            if (index.entries[posting.entry].kind != .doc) return true;
            mentions += 1;
        }
    };
    return mentions >= known_mentions;
}

pub const Hit = struct {
    entry: *const Entry,
    score: f32,
    /// The share of the question's weight its words cover, 0 to 1.
    covered: f32,
    /// A row about zigame in an answer about something else: said in a line.
    aside: bool = false,
};

/// What one kind is worth beside another at the same match: the thing that
/// does it first, then what explains it.
fn kindShare(kind: Kind) f32 {
    return switch (kind) {
        .component => 1.35,
        .lua => 1.25,
        .project_file => 1.2,
        .tool => 1.1,
        .event => 1.0,
        .recipe => 1.0,
        .play_test => 0.85,
        .game => 0.8,
        .command => 0.75,
        .doc => 0.7,
        // Ranked among themselves (`about.zig`).
        .feature, .fact => 1.0,
    };
}

/// What naming the kind adds.
const wanted_share: f32 = 1.8;

/// What being called by its whole name adds: `Door` for "a door that opens".
const named_share: f32 = 0.5;

/// How much of the entry's name the question says itself, 0 to 1: the best of
/// its names.
pub fn nameCover(entry: *const Entry, question: *const Question) f32 {
    var best: f32 = 0;
    for (entry.names) |name| {
        var tokens: words.Tokens = .{ .text = name };
        var size: f32 = 0;
        var said: f32 = 0;
        while (tokens.next()) |word| {
            if (words.isStopWord(word)) continue;
            size += 1;
            const term = words.termOf(word);
            for (question.words) |asked| {
                if (asked.variants[0].term == term and asked.variants[0].share == 1) {
                    said += 1;
                    break;
                }
            }
        }
        if (size != 0) best = @max(best, said / size);
    }
    return best;
}

/// Every entry any of the question's words reaches, best first; ties keep the
/// entries' own order.
pub fn rank(arena: Allocator, indexes: []const *const Index, question: *const Question) error{OutOfMemory}![]Hit {
    var hits: std.ArrayList(Hit) = .empty;
    var asked_weight: f32 = 0;
    for (question.words) |asked| asked_weight += asked.weight;
    if (asked_weight == 0) return &.{};
    for (indexes) |index| {
        const scores = try arena.alloc(f32, index.entries.len);
        const covers = try arena.alloc(f32, index.entries.len);
        const best = try arena.alloc(f32, index.entries.len);
        const shares = try arena.alloc(f32, index.entries.len);
        @memset(scores, 0);
        @memset(covers, 0);
        for (question.words) |asked| {
            @memset(best, 0);
            @memset(shares, 0);
            for (asked.variants) |variant| {
                const list = index.postings.getPtr(variant.term) orelse continue;
                for (list.items) |posting| {
                    const norm = k1 * (1 - length_share + length_share * index.lengths[posting.entry] / index.average);
                    const value = variant.share * posting.weight * (k1 + 1) / (posting.weight + norm);
                    if (variant.scores and value > best[posting.entry]) best[posting.entry] = value;
                    shares[posting.entry] = @max(shares[posting.entry], variant.share);
                }
            }
            for (best, shares, scores, covers) |value, share, *score, *cover| {
                score.* += value * asked.weight;
                cover.* += share * asked.weight;
            }
        }
        for (scores, covers, index.entries) |score, cover, *entry| {
            if (score == 0) continue;
            const covered = cover / asked_weight;
            var share = kindShare(entry.kind);
            if (question.wants.contains(entry.kind)) share *= wanted_share;
            // The engine's own workings, in a doc an agent of a game reads.
            if (entry.kind == .doc and std.mem.indexOf(u8, entry.text, ".zig") != null) share *= 0.6;
            share *= 1 + named_share * nameCover(entry, question);
            try hits.append(arena, .{ .entry = entry, .score = score * share * (0.4 + 0.6 * covered), .covered = covered });
        }
    }
    std.mem.sort(Hit, hits.items, {}, isBefore);
    return hits.items;
}

/// Whether `left` is the better hit.
pub fn isBefore(_: void, left: Hit, right: Hit) bool {
    return left.score > right.score;
}
