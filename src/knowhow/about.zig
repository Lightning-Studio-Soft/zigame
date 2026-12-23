//! **Questions about zigame itself**: "can I sell my game", "where are the
//! settings", "photo to 3d". What they are asked with is not what the API is
//! called, so they have a list of their own (`sources.about`: a row for every
//! feature and fact), ranked by the words the rows are written with and no
//! synonym of the API's. `merge` puts the rows and the API's own hits in one
//! list: the rows first when the question is about zigame, one of them near the
//! top when it could be either, none when a script or a component is meant.
//!
//! "What can it do" asks for no row but for all of them: `isOverview` and
//! `writeOverview`, the areas with the best of each. "It does not work" names
//! nothing either, and has two rows of its own: `troubleRows`.
const std = @import("std");
const words = @import("words.zig");
const search = @import("search.zig");
const sources = @import("sources.zig");
const spelling = @import("spelling.zig");
const features = @import("../project/features.zig");
const facts = @import("../project/facts.zig");
const offers = @import("../project/offers.zig");

const Allocator = std.mem.Allocator;
const Hit = search.Hit;

/// **Everything about zigame itself, ready to be asked.** Small beside the
/// index of the engine (its docs are 1.9 MB), so `/help` and `zigame features`
/// make one for a single question; `how_to` keeps one with its session.
pub const List = struct {
    index: search.Index,
    /// The words a misspelt one is looked for among.
    vocabulary: spelling.Vocabulary = .{},

    /// `arena` keeps it.
    pub fn build(arena: Allocator) error{OutOfMemory}!List {
        var list: List = .{ .index = try .buildSkipping(arena, try sources.about(arena), &words.isGrammar) };
        for (list.index.entries) |*row| {
            for ([_][]const u8{ row.name(), row.text, row.fields, row.also }) |text| try list.vocabulary.add(arena, text);
        }
        for (words.synonyms) |row| try list.vocabulary.add(arena, row[0]);
        return list;
    }
};

// ─── What is asked ──────────────────────────────────────────────────────────

/// What a word no row has weighs: the rarest one of a row weighs about 4.
const unknown_weight: f32 = 2;

/// The question's words as the rows know them.
pub fn ask(arena: Allocator, index: *const search.Index, text: []const u8) error{OutOfMemory}!search.Question {
    var asked: std.ArrayList(search.Asked) = .empty;
    var weak: std.ArrayList(search.Asked) = .empty;
    const total: f32 = @floatFromInt(index.entries.len);
    // Right after "like", or an article after it: "a game like Zelda".
    var likened = false;
    const slower = wantsSlower(text);
    var tokens: words.Tokens = .{ .text = text };
    while (tokens.next()) |written| {
        const token = if (slower and std.mem.startsWith(u8, written, "slow")) slow_motion else asWritten(written);
        if (words.isGrammar(token)) {
            likened = std.mem.eql(u8, token, "like") or (likened and isArticle(token));
            continue;
        }
        const list = if (words.isWeak(token)) &weak else &asked;
        const term = words.termOf(token);
        if (for (list.items) |earlier| {
            if (earlier.variants[0].term == term) break true;
        } else false) continue;
        const seen: f32 = @floatFromInt(index.known(term));
        // The name of another game is not what the rows lack.
        if (likened and seen == 0) continue;
        likened = false;
        try list.append(arena, .{
            .word = try arena.dupe(u8, token),
            .variants = try arena.dupe(search.Asked.Variant, &.{.{ .term = term, .share = 1 }}),
            // A word no row has says little about which row is meant.
            .weight = if (seen == 0) unknown_weight else @log(1 + (total - seen + 0.5) / (seen + 0.5)),
            .known = seen != 0,
        });
    }
    return .{ .words = if (asked.items.len != 0) asked.items else weak.items };
}

fn isArticle(token: []const u8) bool {
    return std.mem.eql(u8, token, "a") or std.mem.eql(u8, token, "an") or std.mem.eql(u8, token, "the");
}

/// A word as the rows have it.
fn asWritten(token: []const u8) []const u8 {
    return numberWord(token) orelse other_spellings.get(token) orelse token;
}

/// How the rows write a word. A plane is an airplane: without its last letter,
/// which `stem` takes, it is a plan.
const other_spellings = std.StaticStringMap([]const u8).initComptime(.{
    .{ "license", "licence" }, .{ "licenses", "licences" }, .{ "color", "colour" }, .{ "colors", "colours" }, .{ "gray", "grey" },
    .{ "plane", "airplane" },  .{ "planes", "airplanes" },
});

/// What a game is played in that somebody wants slower, by the word its row alone has.
const slow_motion = "slowmo";

/// **Whether `text` wants the game slower**: "make the game slower", "how do I slow it
/// down". "The game got slower", "do shadows make it slower" and "why does it slow
/// down" say that something is wrong, and "make the wolves slower" is about wolves.
fn wantsSlower(text: []const u8) bool {
    var wants: enum { nothing, to_make, to_slow } = .nothing;
    // Nothing stands before the wish, or whoever has it.
    var is_wish = true;
    var tokens: words.Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        switch (wants) {
            .nothing => if (is_wish and std.mem.eql(u8, token, "make")) {
                wants = .to_make;
            } else if (is_wish and std.mem.eql(u8, token, "slow")) {
                wants = .to_slow;
            },
            .to_make, .to_slow => {
                if (std.mem.eql(u8, token, if (wants == .to_make) "slower" else "down")) return true;
                const names_a_thing = !words.isGrammar(token) and !words.isWeak(token) and !std.mem.eql(u8, token, "time");
                if (names_a_thing) wants = .nothing;
            },
        }
        is_wish = wishers.has(token);
    }
    return false;
}

const wishers = std.StaticStringMap(void).initComptime(.{ .{"i"}, .{"you"}, .{"we"}, .{"me"}, .{"us"}, .{"to"}, .{"and"}, .{"please"} });

/// What a number says, or null for a word: "500 coins" asks for many, "2
/// players" for two; the 1 of "1.1" stays, and so does the 10 of "Windows 10".
fn numberWord(token: []const u8) ?[]const u8 {
    for (token) |char| if (!std.ascii.isDigit(char)) return null;
    if (token.len > 2 or (token.len == 2 and token[0] > '1')) return "many";
    return switch (token[0]) {
        '2' => "two",
        '3' => "three",
        else => token,
    };
}

/// Words that ask for everything, not for one thing.
const everything_words = std.StaticStringMap(void).initComptime(.{
    .{"zigame"},   .{"engine"},       .{"editor"},       .{"app"},        .{"application"},   .{"software"}, .{"tool"},  .{"feature"}, .{"features"},
    .{"able"},     .{"capable"},      .{"capabilities"}, .{"capability"}, .{"possibilities"}, .{"help"},     .{"start"}, .{"started"}, .{"starting"},
    .{"begin"},    .{"beginning"},    .{"beginner"},     .{"beginners"},  .{"basics"},        .{"work"},     .{"works"}, .{"show"},    .{"list"},
    .{"overview"}, .{"introduction"}, .{"intro"},        .{"learn"},      .{"teach"},         .{"know"},     .{"else"},  .{"explain"}, .{"everything"},
    .{"stuff"},    .{"here"},         .{"now"},          .{"tell"},       .{"guide"},         .{"tour"},     .{"step"},  .{"steps"},   .{"first"},
    .{"good"},     .{"useful"},       .{"point"},        .{"purpose"},    .{"kind"},          .{"kinds"},    .{"sort"},  .{"sorts"},   .{"type"},
    .{"types"},    .{"new"},          .{"exactly"},
});

/// Words that say something is wrong, or not so. An apostrophe parts "doesn't" into `doesn` and `t`.
const trouble_words = std.StaticStringMap(void).initComptime(.{
    .{"not"},   .{"no"},   .{"never"}, .{"nothing"}, .{"broken"}, .{"wrong"},  .{"cannot"},  .{"cant"},    .{"dont"},     .{"doesnt"}, .{"didnt"},
    .{"wont"},  .{"isnt"}, .{"arent"}, .{"wasnt"},   .{"hasnt"},  .{"havent"}, .{"couldnt"}, .{"wouldnt"}, .{"shouldnt"}, .{"t"},      .{"don"},
    .{"doesn"}, .{"didn"}, .{"aren"},  .{"wasn"},    .{"hasn"},   .{"haven"},  .{"couldn"},  .{"wouldn"},  .{"shouldn"},
});

/// What else a complaint says that names nothing, and whether that is what fails:
/// "it won't start anymore".
const complaint_words = std.StaticStringMap(bool).initComptime(.{
    .{ "broken", true },   .{ "wrong", true },      .{ "nothing", true },   .{ "work", true },      .{ "works", true },       .{ "working", true },   .{ "worked", true },
    .{ "start", true },    .{ "starts", true },     .{ "started", true },   .{ "starting", true },  .{ "open", true },        .{ "opens", true },     .{ "opening", true },
    .{ "load", true },     .{ "loads", true },      .{ "loading", true },   .{ "show", true },      .{ "shows", true },       .{ "showing", true },   .{ "see", true },
    .{ "launch", true },   .{ "launches", true },   .{ "launching", true }, .{ "happen", true },    .{ "happens", true },     .{ "happening", true }, .{ "respond", true },
    .{ "responds", true }, .{ "responding", true }, .{ "good", true },      .{ "help", false },     .{ "everything", false }, .{ "stuff", false },    .{ "here", false },
    .{ "now", false },     .{ "anymore", false },   .{ "again", false },    .{ "suddenly", false }, .{ "today", false },
});

/// What zigame is called in one: "the editor won't start".
const own_names = std.StaticStringMap(void).initComptime(.{ .{"zigame"}, .{"engine"}, .{"editor"}, .{"app"}, .{"application"}, .{"software"}, .{"tool"}, .{"program"} });

/// **Whether a question says that something is wrong**, or not so.
const Trouble = enum {
    /// It does not.
    none,
    /// It asks what zigame cannot do, which everything at once ends with.
    limits,
    /// It says what is wrong, or what somebody does not want, and the rows are ranked by that.
    named,
    /// Something is wrong, and nobody says what: "it doesn't work".
    unnamed,
    /// The same of zigame itself.
    zigame,

    fn in(text: []const u8) Trouble {
        var is_wrong = false;
        var fails = false;
        var asks = false;
        var names = false;
        var is_zigame = false;
        var asks_what = false;
        var tokens: words.Tokens = .{ .text = text };
        var words_in: usize = 0;
        while (tokens.next()) |token| : (words_in += 1) {
            if (words_in == 0) asks_what = std.mem.startsWith(u8, token, "what") or std.mem.eql(u8, token, "which");
            const complaint = complaint_words.get(token);
            if (complaint orelse false) fails = true;
            if (trouble_words.has(token)) {
                is_wrong = true;
            } else if (own_names.has(token)) {
                is_zigame = true;
            } else if (complaint == null and !words.isWeak(token) and !words.isGrammar(token)) {
                if (everything_words.has(token)) asks = true else names = true;
            }
        }
        if (!is_wrong) return .none;
        if (asks_what and !fails and !names) return .limits;
        return if (names or asks or !fails) .named else if (is_zigame) .zigame else .unnamed;
    }
};

/// The rows for somebody who says that something is wrong and not what: how to
/// find out, and what to do when it is zigame itself, that one first when zigame is
/// named. Null for every other question.
pub fn troubleRows(arena: Allocator, index: *const search.Index, text: []const u8) error{OutOfMemory}!?[]const Hit {
    const keys: [2][]const u8 = switch (Trouble.in(text)) {
        .none, .limits, .named => return null,
        .unnamed => .{ "faults", "trouble" },
        .zigame => .{ "trouble", "faults" },
    };
    var rows: std.ArrayList(Hit) = .empty;
    for (keys) |key| for (index.entries) |*entry| {
        const own = switch (entry.source) {
            .feature => |feature| feature.key,
            .fact => |fact| fact.key,
            else => continue,
        };
        if (std.mem.eql(u8, own, key)) try rows.append(arena, .{ .entry = entry, .score = 1, .covered = 1 });
    };
    return rows.items;
}

/// Whether `text` asks what zigame can do, or how to begin, and names nothing.
/// Whoever says that something is wrong never does.
pub fn isOverview(text: []const u8) bool {
    switch (Trouble.in(text)) {
        .none => {},
        .limits => return true,
        .named, .unnamed, .zigame => return false,
    }
    var asks = false;
    var says_new = false;
    var words_in: usize = 0;
    var makes = false;
    var begins = false;
    var tokens: words.Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        words_in += 1;
        // "Start over" and "begin again" go back.
        if (begins and (std.mem.eql(u8, token, "over") or std.mem.eql(u8, token, "again"))) return false;
        begins = begins or std.mem.eql(u8, token, "start") or std.mem.eql(u8, token, "begin");
        if (everything_words.has(token)) {
            // "What's new" asks for the news.
            if (std.mem.eql(u8, token, "new")) says_new = true else asks = true;
        } else if (words.isWeak(token)) {
            makes = true;
        } else if (!words.isGrammar(token)) return false;
    }
    if (words_in == 0) return false;
    return asks or !(makes or says_new);
}

/// Whether `text` is put the way a person asks about a program: "can I", "where
/// is", "does it", "my game", "Windows says ...". An agent that builds names what
/// it wants done.
pub fn isPersonal(text: []const u8) bool {
    var all: words.Tokens = .{ .text = text };
    var place: usize = 0;
    while (all.next()) |word| : (place += 1) {
        // Somebody read that on their screen; "what a voice says" is about a game.
        if (place < 3 and std.mem.eql(u8, word, "says")) return true;
        for ([_][]const u8{ "i", "my", "me", "im", "we", "us", "our", "its", "zigame", "cant", "dont", "don", "doesnt", "doesn", "wont", "support", "supports", "supported" }) |own| if (std.mem.eql(u8, own, word)) return true;
    }
    var tokens: words.Tokens = .{ .text = text };
    var first: [40]u8 = undefined;
    const opening = tokens.next() orelse return false;
    const length = @min(opening.len, first.len);
    @memcpy(first[0..length], opening[0..length]);
    const second = tokens.next() orelse return false;
    for (personal_openings) |pair| {
        if (!std.mem.eql(u8, pair[0], first[0..length])) continue;
        if (pair[1].len == 0) return true;
        var others = std.mem.tokenizeScalar(u8, pair[1], ' ');
        while (others.next()) |other| if (std.mem.eql(u8, other, second)) return true;
    }
    return false;
}

fn asksWhere(text: []const u8) bool {
    var tokens: words.Tokens = .{ .text = text };
    const first = tokens.next() orelse return false;
    return std.mem.eql(u8, first, "where") or std.mem.eql(u8, first, "wheres");
}

/// How such a question begins: its first word, and the second ones that go with
/// it (any when empty).
const personal_openings = [_][2][]const u8{
    .{ "can", "" },                    .{ "could", "" },                                .{ "do", "i you we they people" }, .{ "does", "it this zigame the" },
    .{ "is", "it this there zigame" }, .{ "are", "there" },                             .{ "will", "" },                   .{ "where", "" },
    .{ "how", "do can much many to" }, .{ "what", "is are does do about programming" }, .{ "which", "" },                  .{ "who", "" },
    .{ "why", "" },                    .{ "i", "" },                                    .{ "it", "" },                     .{ "im", "" },
    .{ "whats", "" },                  .{ "wheres", "" },                               .{ "hows", "" },                   .{ "zigame", "" },
};

// ─── The rows and the API's hits, in one list ───────────────────────────────

/// How much more a row counts when a person asks.
const personal_share: f32 = 1.7;
/// And when they look for something: "where is the save button".
const where_share: f32 = 3;
/// The best row over the best hit of the API (their scores): from here on the
/// question is about zigame, and a row opens the answer.
const about_zigame: f32 = 0.9;
/// A person who asks means zigame when a row has as much of the question as any of
/// the API's first hits, give or take this much: "who owns the game i make".
const near_covered: f32 = 0.15;
/// From here on it is about nothing else: rows alone, whoever asks.
const about_zigame_only: f32 = 2;
/// And from here on it could be about zigame: a row in a line of its own, third;
/// for a person two of them, after the best hit.
const about_either: f32 = 0.25;
/// With less of the question than this, only one: the API has the rest of it.
const second_covered: f32 = 0.5;
/// The hits of the API that a row is held against.
const first_hits = 3;
/// The share of the question the best row must have words for.
const least_covered: f32 = 0.34;
/// A row under this share of the best one's score is not shown.
const row_floor: f32 = 0.5;
/// The same where the API may be what is meant: only one as good as the best.
const row_beside_floor: f32 = 0.8;
/// Rows an answer opens with.
const most_rows = 3;

/// How much more a fact that says where counts for a question that asks it, and
/// how much less one that says something else: "where is the console" looks for
/// one in the editor, not for a PlayStation.
const says_where_share: f32 = 1.6;
const says_else_share: f32 = 0.6;

/// The rows the words of `text` reach, best first. A row that has all of them
/// comes before one that says half of them louder: these are short questions.
pub fn rank(arena: Allocator, index: *const search.Index, text: []const u8) error{OutOfMemory}![]Hit {
    const question = try ask(arena, index, text);
    const rows = try search.rank(arena, &.{index}, &question);
    const where = asksWhere(text);
    for (rows) |*row| {
        row.score *= (0.2 + 0.8 * row.covered) / (0.4 + 0.6 * row.covered);
        if (where and row.entry.kind == .fact) row.score *= if (std.mem.startsWith(u8, row.entry.name(), "Where")) says_where_share else says_else_share;
    }
    std.mem.sort(Hit, rows, {}, search.isBefore);
    return rows;
}

/// `rows` and `hits`, each best first, as the one list an answer is written
/// from; `most` is how many that will take. An agent at work loses nothing by it:
/// beside what it asked for stands one row in one line.
pub fn merge(arena: Allocator, text: []const u8, question: *const search.Question, rows: []const Hit, hits: []const Hit, most: usize) error{OutOfMemory}![]const Hit {
    if (rows.len == 0 or (rows[0].covered < least_covered and hits.len != 0)) return hits;
    const personal = isPersonal(text);
    var lean = if (hits.len == 0) std.math.inf(f32) else rows[0].score / hits[0].score;
    if (personal) lean *= if (asksWhere(text)) where_share else personal_share;
    var covered: f32 = 0;
    for (hits[0..@min(hits.len, first_hits)]) |hit| covered = @max(covered, hit.covered);
    const means_zigame = personal and hits.len != 0 and rows[0].covered + near_covered >= covered;
    if (means_zigame or hasWhatHitsLack(question, rows[0], hits)) lean = @max(lean, about_zigame);
    if (lean < about_either) return hits;
    var list: std.ArrayList(Hit) = .empty;
    if (lean >= about_zigame) {
        const floor = if (personal or lean >= about_zigame_only) row_floor else row_beside_floor;
        for (rows[0..@min(rows.len, most_rows)]) |row| {
            if (row.score >= rows[0].score * floor) try list.append(arena, row);
        }
        // For a person what the API has is a few names beside it.
        if (lean < about_zigame_only) try list.appendSlice(arena, hits[0..if (personal) @min(hits.len, most / 2) else hits.len]);
    } else {
        const before = @min(hits.len, @as(usize, if (personal) 1 else 2));
        const beside: usize = if (rows[0].covered < second_covered) 1 else 3 - before;
        try list.appendSlice(arena, hits[0..before]);
        for (rows[0..@min(rows.len, beside)]) |row| {
            if (row.score < rows[0].score * row_floor) break;
            try list.append(arena, row);
            list.items[list.items.len - 1].aside = true;
        }
        try list.appendSlice(arena, hits[before..]);
    }
    return list.items;
}

/// The weight of a word that tells: one entry of the API in thirty has it, or
/// fewer.
const telling_weight: f32 = 3.4;

/// Whether `row` has a word of the question that tells and none of the best hits
/// of the API has: "export to ios" is about ios.
fn hasWhatHitsLack(question: *const search.Question, row: Hit, hits: []const Hit) bool {
    for (question.words) |*word| {
        if (word.weight < telling_weight or !search.Question.covers(word, row.entry)) continue;
        for (hits[0..@min(hits.len, first_hits)]) |hit| {
            if (search.Question.covers(word, hit.entry)) break;
        } else return true;
    }
    return false;
}

// ─── How a row reads ────────────────────────────────────────────────────────

/// **What this computer has** of what a feature needs, looked up only when an
/// answer is about to say it.
pub const Here = struct {
    context: ?*anyopaque = null,
    /// What a look for it finds (its words may be `arena`'s); null when nothing here can tell.
    look: *const fn (context: ?*anyopaque, arena: Allocator, need: features.Need) ?features.Need.Look = &unknown,
    /// The project's `DESIGN.md`, which keeps what the person said to an offer
    /// (`offers.zig`). Empty where nothing is offered.
    design: []const u8 = "",

    fn unknown(_: ?*anyopaque, _: Allocator, _: features.Need) ?features.Need.Look {
        return null;
    }
};

/// Who reads the answer. An agent has an agent; a person may have none, and then
/// "Ask for one" is a door they cannot open.
pub const Reader = enum { agent, person };

/// A feature in a few lines: what it is, where to click, what it needs and
/// whether that is here, and something to say. `whole` is the first answer; the
/// ones after it leave out what to say.
pub fn writeFeature(arena: Allocator, out: *std.ArrayList(u8), feature: *const features.Feature, here: Here, reader: Reader, whole: bool) error{OutOfMemory}!void {
    try out.print(arena, "{s}{s}: {s}\n   Where: {s}\n", .{
        feature.name, if (std.mem.eql(u8, feature.since, facts.newest)) " (new in " ++ facts.newest ++ ")" else "", feature.what, feature.how,
    });
    for (feature.needs) |need| {
        if (try needText(arena, need, here, reader)) |text| try out.print(arena, "   Needs: {s}\n", .{text});
    }
    if (whole) try out.print(arena, "   Say: \"{s}\"\n", .{feature.ask});
}

/// What a need is, whether this computer has it, and what the person said to an
/// offer of it. Null for what `reader` has.
pub fn needText(arena: Allocator, need: features.Need, here: Here, reader: Reader) error{OutOfMemory}!?[]const u8 {
    if (need == .agent and reader == .agent) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}.", .{need.says()});
    const look = here.look(here.context, arena, need);
    if (look) |found| {
        const says = try need.saysHere(arena, found);
        if (says.len != 0) try out.print(arena, " On this computer: {s}.", .{says});
    }
    const is_here = if (look) |found| found.is_here else false;
    if (offers.said(here.design, need)) |said| {
        // What is here needs no offer; a no stands all the same, and a yes is no leave to spend.
        if (!is_here or said == .no or (said == .yes and need.isPaid())) try out.appendSlice(arena, offers.note(said));
    }
    return out.items;
}

/// A feature in a line, beside hits that may be what was asked for: where a
/// person finds it.
pub fn writeAside(arena: Allocator, out: *std.ArrayList(u8), feature: *const features.Feature) error{OutOfMemory}!void {
    try out.print(arena, "in the editor, {s}: {s}\n", .{ feature.name, feature.how });
}

/// A fact: its name and its answer.
pub fn writeFact(arena: Allocator, out: *std.ArrayList(u8), fact: *const facts.Fact) error{OutOfMemory}!void {
    try out.print(arena, "{s}: {s}\n", .{ fact.name, fact.answer });
}

/// Rows of an area the overview names.
const area_examples = 3;

/// How the overview is written.
pub const Overview = struct {
    /// Where all of it is listed.
    whole: []const u8,
    /// In Markdown: what goes around an area's title, and what parts paragraphs.
    strong: []const u8 = "",
    gap: []const u8 = "",
};

/// **What zigame can do**, area by area with the best of each, and how to begin.
pub fn writeOverview(arena: Allocator, out: *std.ArrayList(u8), set: Overview) error{OutOfMemory}!void {
    try out.appendSlice(arena, "zigame makes games: you say what you want in the chat, an agent builds it, and you play it beside the chat while it grows. What it can do:\n");
    for (std.enums.values(features.Area)) |area| {
        var named: usize = 0;
        var rows: usize = 0;
        for (features.all) |*feature| {
            if (feature.area != area) continue;
            rows += 1;
            if (named == area_examples) continue;
            if (named == 0) try out.print(arena, "- {s}{s}{s}: ", .{ set.strong, area.title(), set.strong }) else try out.appendSlice(arena, "; ");
            try out.appendSlice(arena, feature.name);
            named += 1;
        }
        if (rows > named) try out.print(arena, "; and {d} more", .{rows - named});
        if (rows != 0) try out.appendSlice(arena, ".\n");
    }
    try out.print(arena,
        \\It makes no apps for phones, no games for consoles and none for VR. It is free; the agent that builds is your own (Claude Code, Codex or Gemini CLI), and its maker sets the price. Your game is yours to sell.
        \\{s}To begin: say in a sentence or two what game you want, or open an example game from the first screen.
        \\{s}Ask about any of these in plain words ("photo to 3d", "how do I publish"). All of them: {s}
        \\
    , .{ set.gap, set.gap, set.whole });
}

test "about: a question that names nothing asks for everything, one that names a thing does not" {
    for ([_][]const u8{
        "what can it do", "what can this engine do", "help", "help me get started", "im new here where do i start", "list all features", "what else can i do with this", "what kind of games can i make",
    }) |text| try std.testing.expect(isOverview(text));
    for ([_][]const u8{
        "whats new",                              "how do i make a game", "help with blender", "i dont like what it did", "does it work offline", "how do i start a new project", "", "?",
        "how do i start over from the beginning", "can i begin again",
    }) |text| try std.testing.expect(!isOverview(text));
    // Everything ends with what zigame does not do.
    for ([_][]const u8{ "what can it not do", "what can't it do", "which features does it not have" }) |text| try std.testing.expect(isOverview(text));
    // What is wrong is never answered with everything zigame can do.
    for ([_][]const u8{
        "it does not work", "it doesn't work", "nothing works", "why does it never start", "zigame can't start", "this is not good", "help, it's broken",
    }) |text| try std.testing.expect(!isOverview(text));
}

test "about: whoever tells what they see asks as a person, an agent that builds does not" {
    for ([_][]const u8{
        "can i sell it", "where is the console", "does it work offline", "the mac says the app is damaged", "windows says this is dangerous", "do we need a server", "how do our players update",
    }) |text| try std.testing.expect(isPersonal(text));
    for ([_][]const u8{
        "subtitles for what a voice says", "make a door open when the player is near", "voice chat between players", "what the guard says when it sees the player",
    }) |text| try std.testing.expect(!isPersonal(text));
}

test "about: a number says how many, and the 10 of Windows 10 stays what it is" {
    for ([_][2][]const u8{ .{ "2", "two" }, .{ "3", "three" }, .{ "20", "many" }, .{ "500", "many" }, .{ "1", "1" }, .{ "10", "10" } }) |pair| try std.testing.expectEqualStrings(pair[1], numberWord(pair[0]).?);
    try std.testing.expect(numberWord("two") == null);
}

test "about: who says that something is wrong is heard, with its name and without" {
    const expectEqual = std.testing.expectEqual;
    for ([_][]const u8{
        "it does not work", "it doesn't work", "It doesn\u{2019}t work!", "nothing works", "why is nothing happening", "something is wrong", "my game wont start anymore", "i can't see anything", "help it's broken",
    }) |text| try expectEqual(Trouble.unnamed, Trouble.in(text));
    for ([_][]const u8{ "zigame does not start", "the editor won't open", "this app is broken" }) |text| try expectEqual(Trouble.zigame, Trouble.in(text));
    for ([_][]const u8{ "the door does not open", "there is no sound", "i don't know how to start", "can i use it with no code" }) |text| try expectEqual(Trouble.named, Trouble.in(text));
    for ([_][]const u8{ "what can it do", "how do i start", "does it work on a mac", "" }) |text| try expectEqual(Trouble.none, Trouble.in(text));
}
