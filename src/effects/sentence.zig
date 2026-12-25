//! **A sentence, word by word** (docs/EFFECTS.md -> "Making one"): what each
//! word is by itself (a colour, a number, an amount), what the sentence says
//! with it (what the effect is, what it has, what it goes without, where it
//! stands, when it happens), and which ready effect it speaks of. `words.zig`
//! makes the effect of it.
const std = @import("std");
const curve = @import("curve.zig");
const ready_mod = @import("ready.zig");
const tables = @import("word_tables.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Allocator = std.mem.Allocator;
const Color = curve.Color;

/// The most words of a sentence that are looked at.
const most_words = 256;

/// What the sentence says with a word.
pub const Role = enum {
    /// What the effect is: everything before the first "with", "that" or place.
    is,
    /// What it has or does.
    has,
    /// What it goes without.
    without,
    /// Where it stands: "on a stone wall". The game puts it there.
    place,
    /// When it happens, and out of what: "when a robot falls over". That is
    /// the game's to choose as well.
    occasion,
};

pub const Word = struct {
    text: []const u8,
    number: ?f32 = null,
    color: ?Color = null,
    /// It says one colour with the words before it: "navy blue".
    same_color: bool = false,
    /// What stands between it and the word before.
    before: enum { space, comma, stop } = .space,
    role: Role = .is,
    /// Something came of it, or it says nothing (`the`, `with`).
    used: bool = false,
    /// Nothing can come of it any more, and whoever asked is told: it goes
    /// with a word this has no use for ("a blue core").
    left: bool = false,

    /// Whether something may still be made of it for the effect as a whole.
    pub fn isOpen(self: *const Word) bool {
        return !self.used and !self.left and (self.role == .is or self.role == .has);
    }
};

/// What a sentence says, word by word.
pub const Heard = struct {
    words: []Word = &.{},
    /// What stands after the last word that is looked at.
    rest: []const u8 = "",
    /// The ready effect nearest to it; null when none is.
    like: ?[]const u8 = null,
    /// Once applied: the words nothing was made of, in their order.
    unused: []const u8 = "",
};

/// Read `sentence`.
pub fn read(arena: Allocator, sentence: []const u8) error{OutOfMemory}!Heard {
    var heard = try split(arena, sentence);
    heard.words = try joined(arena, heard.words);
    for (heard.words) |*word| {
        if (word.number == null) word.number = numberOf(word.text);
        if (word.color == null) word.color = colorOf(word.text);
    }
    giveRoles(heard.words);
    heard.like = nearest(heard.words);
    joinColors(heard.words);
    return heard;
}

/// Colours side by side are one: navy blue is navy, an icy blue as pale as ice,
/// and blue white lies between the two.
fn joinColors(words: []Word) void {
    // The first of those that make one, and whether a colour's name is among
    // them.
    var first: ?*Word = null;
    var named = false;
    for (words) |*word| {
        const color = word.color orelse {
            first = null;
            continue;
        };
        const name = isColorName(word.text);
        if (first) |one| if (word.before == .space and word.role == one.role and blend(one, color, .{ named, name })) {
            word.color = null;
            word.same_color = true;
            named = named or name;
            continue;
        };
        first = word;
        named = name;
    }
}

/// Give `word` the colour that it makes with the `color` said after it; whether
/// they make one. `named` is which of the two is a colour's name.
fn blend(word: *Word, color: Color, named: [2]bool) bool {
    const own = word.color.?;
    if (named[0] == named[1]) {
        // Red blue is two colours, and so is black red.
        if (if (curve.huesApart(own, color)) |degrees| degrees > 80 else isBlack(own) or isBlack(color)) return false;
        if (!curve.isShadeOf(own, color)) word.color = curve.between(own, color);
    } else if (named[1] and !curve.isShadeOf(own, color)) {
        // An evil red is red, whatever colour evil has.
        word.color = color;
    }
    return true;
}

fn split(arena: Allocator, sentence: []const u8) error{OutOfMemory}!Heard {
    var words: std.ArrayList(Word) = .empty;
    var before: @FieldType(Word, "before") = .space;
    var at: usize = 0;
    while (at < sentence.len and words.items.len < most_words) {
        const start = at;
        const first = sentence[at];
        var word: Word = .{ .text = "" };
        if (first == '#') {
            at += 1;
            while (at < sentence.len and std.ascii.isHex(sentence[at])) at += 1;
            word.text = sentence[start..at];
            word.color = curve.parseHex(word.text);
        } else if (std.ascii.isDigit(first)) {
            while (at < sentence.len and (std.ascii.isDigit(sentence[at]) or (sentence[at] == '.' and at + 1 < sentence.len and std.ascii.isDigit(sentence[at + 1])))) at += 1;
            word.text = sentence[start..at];
            word.number = std.fmt.parseFloat(f32, word.text) catch null;
        } else if (first != '\'' and letterAt(sentence, at) == 1) {
            while (letterAt(sentence, at) > 0) at += letterAt(sentence, at);
            word.text = try plainly(arena, sentence[start..at]);
        } else {
            const sign = signAt(sentence, at);
            at += if (sign == null) 1 else 3;
            // What stands before the first word separates nothing.
            if (words.items.len == 0) continue;
            const stops = if (sign) |last| std.mem.findScalar(u8, "\x93\x94\xa6", last) != null else std.mem.findScalar(u8, ":;.!?", first) != null;
            if (stops) before = .stop else if (first == ',' and before == .space) before = .comma;
            continue;
        }
        word.before = before;
        before = .space;
        try words.append(arena, word);
    }
    return .{ .words = words.items, .rest = std.mem.trim(u8, sentence[at..], " \t\r\n,.;:!?") };
}

/// How many bytes of a word stand at `at`; none where it ends. A word of
/// another language stays whole: every byte past ASCII is one of its letters.
fn letterAt(sentence: []const u8, at: usize) usize {
    if (at >= sentence.len) return 0;
    if (signAt(sentence, at)) |sign| return if (sign == 0x99) 3 else 0;
    const byte = sentence[at];
    return @intFromBool(std.ascii.isAlphabetic(byte) or byte >= 0x80 or byte == '\'');
}

/// The last byte of a sign that text programs put in by themselves, which is
/// three bytes long: quotes, the apostrophe (0x99), dashes (0x93, 0x94) and
/// the three dots (0xa6).
fn signAt(sentence: []const u8, at: usize) ?u8 {
    const left = sentence[at..];
    return if (left.len >= 3 and left[0] == 0xe2 and left[1] == 0x80) left[2] else null;
}

/// `text` in small letters, without the apostrophe that ends it: "dragon's".
fn plainly(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const out = try std.mem.replaceOwned(u8, arena, text, "\u{2019}", "'");
    for (out) |*byte| byte.* = std.ascii.toLower(byte.*);
    const bare = std.mem.trimEnd(u8, out, "'");
    return if (std.mem.endsWith(u8, bare, "'s")) bare[0 .. bare.len - 2] else bare;
}

/// "camp fire", "one shot" and "ball of fire" are one word each, and "hardly
/// any" is another way to say few.
fn joined(arena: Allocator, words: []Word) error{OutOfMemory}![]Word {
    var out: std.ArrayList(Word) = .empty;
    var index: usize = 0;
    while (index < words.len) {
        const left = words[index..];
        var word = left[0];
        var taken: usize = 1;
        if (phraseAt(left)) |phrase| {
            word.text = phrase.means;
            taken = phrase.count;
        } else if (left.len > 1 and left[1].before == .space) {
            const both = try std.mem.concat(arena, u8, &.{ left[0].text, left[1].text });
            if (isWhole(both)) {
                word = .{ .text = both, .before = left[0].before };
                taken = 2;
            } else if (left.len > 2 and std.mem.eql(u8, left[1].text, "of") and left[2].before == .space) {
                const turned = try std.mem.concat(arena, u8, &.{ left[2].text, left[0].text });
                if (isWhole(turned)) {
                    word = .{ .text = turned, .before = left[0].before };
                    taken = 3;
                }
            }
        }
        try out.append(arena, word);
        index += taken;
    }
    return out.items;
}

fn phraseAt(words: []const Word) ?struct { means: []const u8, count: usize } {
    phrases: for (&tables.phrases) |*phrase| {
        var each = std.mem.tokenizeScalar(u8, phrase.said, ' ');
        var count: usize = 0;
        while (each.next()) |text| : (count += 1) {
            if (count == words.len or !std.mem.eql(u8, words[count].text, text)) continue :phrases;
            if (count > 0 and words[count].before != .space) continue :phrases;
        }
        return .{ .means = phrase.means, .count = count };
    }
    return null;
}

fn isWhole(word: []const u8) bool {
    if (isAny(tables.once, word) or isAny(tables.forever, word)) return true;
    for (&ready_mod.all) |*one| {
        for ([_][]const u8{ one.words.names, one.words.loose, one.words.stuff, one.words.hints }) |list| if (isAny(list, word)) return true;
    }
    return false;
}

// ─── What the sentence says with it ─────────────────────────────────────────

fn giveRoles(words: []Word) void {
    // What a place, an occasion and a "without" fall back to where they end.
    var base: Role = .is;
    var role: Role = .is;
    for (words, 0..) |*word, index| {
        // A comma and an "and" may go on with the same, or begin with more.
        const next: ?usize = if (word.before == .comma) index else if (std.mem.eql(u8, word.text, "and")) index + 1 else null;
        if (word.before == .stop) {
            // "A portal: sparks in a ring" names it before the colon.
            base = .has;
            role = .has;
        } else if (next) |more| {
            if (!goesOn(words, index, more, role)) role = base;
            // The first is what it is: "fire and lightning".
            if (role == .is and isPartAt(words, more)) {
                base = .has;
                role = .has;
            }
        }
        word.role = role;
        word.used = true;
        if (isNegation(word.text)) {
            base = .has;
            role = .without;
        } else if (isOneOf(tables.having, word.text)) {
            base = .has;
            role = .has;
        } else if (std.mem.eql(u8, word.text, "of") and isMadeOf(words, index)) {
            base = .has;
            role = .has;
        } else if (isOneOf(tables.occasions, word.text)) {
            base = .has;
            role = .occasion;
        } else if (isOneOf(tables.places, word.text)) {
            if (isPlace(words[index..])) {
                // What is hit is no place: "an impact on stone".
                const struck = index > 0 and isAny(tables.strikes, words[index - 1].text) and isOneOf(tables.struck_on, word.text);
                if (!struck) role = .place;
            } else role = if (std.mem.eql(u8, word.text, "in")) .has else base;
        } else word.used = isOneOf(tables.joins, word.text) or isOneOf(tables.silent, word.text);
    }
}

fn isNegation(word: []const u8) bool {
    return isOneOf(tables.without, word) or std.mem.endsWith(u8, word, "n't");
}

fn isLink(word: []const u8) bool {
    return isNegation(word) or isOneOf(tables.joins, word) or isOneOf(tables.having, word) or isOneOf(tables.occasions, word) or isOneOf(tables.places, word);
}

/// Whether the comma or the "and" at `join` only goes on with what `role` is
/// about: "no smoke, sparks or sound", "when a huge, blue robot falls". The
/// word it goes on with is at `next`.
fn goesOn(words: []const Word, join: usize, next: usize, role: Role) bool {
    if (role == .is or role == .has) return true;
    if (join == 0 or next >= words.len) return true;
    const first = passed(words, next, tables.fillers);
    const how = first < words.len and isHow(&words[first]);
    if (how and isHow(&words[join - 1])) return true;
    return switch (role) {
        .is, .has => true,
        .without => isBare(words, next),
        // "on a crate and a barrel", but "on a crate and lots of smoke".
        .place, .occasion => join != next and !how,
    };
}

/// The first word from `from` on that is none of `list`.
pub fn passed(words: []const Word, from: usize, list: []const u8) usize {
    var at = from;
    while (at < words.len and isOneOf(list, words[at].text)) at += 1;
    return at;
}

fn isPart(word: []const u8) bool {
    return extraOf(word) != null or isKind(word);
}

/// Whether at `from` a part is named: "sparks", "lots of thick smoke". Not in
/// "a red and smoky explosion", where it says how the thing after it is.
fn isPartAt(words: []const Word, from: usize) bool {
    var at = from;
    while (at < words.len and (isOneOf(tables.fillers, words[at].text) or isHow(&words[at]))) at += 1;
    if (at == words.len or !isPart(words[at].text)) return false;
    for (words[at + 1 ..]) |*word| {
        if (word.before != .space) return true;
        if (!isHow(word)) return !isEffect(word.text);
    }
    return true;
}

/// Whether a ready effect is called `word`.
fn isEffect(word: []const u8) bool {
    for (&ready_mod.all) |*one| if (isAny(one.words.names, word)) return true;
    return false;
}

/// Whether the "of" at `index` stands between an effect and what it has: "a
/// shield of blue lightning". A cloud of dust is dust, and an explosion of it
/// is no fire.
fn isMadeOf(words: []const Word, index: usize) bool {
    if (index == 0) return false;
    const whole = words[index - 1].text;
    if (!isEffect(whole) or isAny(tables.heaps, whole)) return false;
    var at = index + 1;
    while (at < words.len and isHow(&words[at])) at += 1;
    if (at == words.len or extraOf(words[at].text) == null) return false;
    return !isAny(tables.blasts, whole) or isAny(tables.burns, words[at].text) or !isEffect(words[at].text);
}

/// Whether at `from` a part stands on its own, with nothing said of it.
fn isBare(words: []const Word, from: usize) bool {
    const at = passed(words, from, "any the its");
    if (at >= words.len or !isPart(words[at].text)) return false;
    return at + 1 == words.len or words[at + 1].before != .space or isLink(words[at + 1].text);
}

/// Whether the first of `words`, one of `places`, is followed by a place:
/// "over 3 seconds", "in dark red" and "in a ring of sparks" are none.
fn isPlace(words: []const Word) bool {
    if (words.len < 2 or words[1].number != null) return false;
    if (!std.mem.eql(u8, words[0].text, "in")) return true;
    var colored = false;
    for (words[1..], 0..) |*word, index| {
        if (index > 0 and word.before != .space) break;
        if (isAny(tables.shapes, word.text)) return false;
        if (isLink(word.text)) break;
        if (isShade(word.text) or isOneOf(tables.fillers, word.text) or isOneOf(tables.silent, word.text)) continue;
        if (!isColorName(word.text)) return true;
        colored = true;
    }
    return !colored;
}

// ─── Which effect it speaks of ──────────────────────────────────────────────

/// The ready effect `words` are nearest to. What it is weighs more than what
/// it has or where it stands, and in "a fire portal" the last word says what
/// it is, in "a burning fire portal" too. One word that only hints at it is
/// not enough: "a warm welcome".
pub fn nearest(words: []const Word) ?[]const u8 {
    return nearestBy(words, false) orelse nearestBy(words, true);
}

/// The one `words` are nearest to: by what it is called, or `loosely`, by what
/// happens too.
fn nearestBy(words: []const Word, loosely: bool) ?[]const u8 {
    // Stone, wood, water: hit, they are the effect; else it stands on them.
    const struck = for (words) |*word| {
        if (word.role == .without or !isAny(tables.strikes, word.text)) continue;
        if (word.role != .has or !isAny(tables.pieces, word.text)) break true;
    } else false;
    var best: ?[]const u8 = null;
    var best_score: f32 = 0;
    for (&ready_mod.all) |*one| {
        var score: f32 = 0;
        // What it is called counts once, however often it is said.
        var called: f32 = 0;
        var named = false;
        var hints: usize = 0;
        // What it would strike is only where it stands, and what happens there.
        var stands = false;
        var happens = false;
        for (words, 0..) |*word, index| {
            if (word.role == .without) continue;
            const about = word.role == .is or word.role == .has;
            const by_role: f32 = switch (word.role) {
                .is => 1 + 0.04 * @as(f32, @floatFromInt(@min(index, 25))),
                else => 0.35,
            };
            var weight: f32 = 1;
            if (isAny(one.words.names, word.text)) {
                called = @max(called, 3 * by_role);
                named = true;
                continue;
            } else if (isAny(one.words.stuff, word.text)) {
                if (struck) weight = 3;
                if (struck or word.role == .is or (loosely and about)) named = true else stands = true;
            } else if (loosely and about and isAny(one.words.loose, word.text)) {
                named = true;
            } else if (isAny(one.words.hints, word.text)) {
                // "big" and "one" are said of everything.
                if (amountOf(word.text) == null and !isOneOf(tables.silent, word.text)) {
                    hints += 1;
                    happens = happens or about;
                }
            } else continue;
            score += weight * by_role;
        }
        score += called;
        // "The hero jumps into the water."
        if (loosely and stands and happens) named = true;
        if (score <= best_score or (!named and hints < 2)) continue;
        best_score = score;
        best = one.name;
    }
    return best;
}

/// The name nearest to a word of `words` that is written wrongly: "expolsion".
pub fn meant(words: []const Word) ?[]const u8 {
    for (words) |*word| {
        if (word.used or word.role == .without or word.text.len < 5) continue;
        var near: Nearest = .init(word.text);
        for (&ready_mod.all) |*one| {
            var each = std.mem.tokenizeScalar(u8, one.words.names, ' ');
            // A tower is no power: hardly anybody gets the first letter wrong.
            while (each.next()) |name| if (name.len >= 5 and name[0] == word.text[0]) near.consider(name);
        }
        if (near.best) |best| return best;
    }
    return null;
}

// ─── What a word is by itself ───────────────────────────────────────────────

/// Whether `word` is one of the words of `list` (spaces between them), in any
/// of the shapes a word takes: smoke, smoky, smoking.
pub fn isAny(list: []const u8, word: []const u8) bool {
    var each = std.mem.tokenizeScalar(u8, list, ' ');
    while (each.next()) |one| if (isSame(one, word)) return true;
    return false;
}

/// The same, letter by letter: "notes" are no "not".
pub fn isOneOf(list: []const u8, word: []const u8) bool {
    var each = std.mem.tokenizeScalar(u8, list, ' ');
    while (each.next()) |one| if (std.mem.eql(u8, one, word)) return true;
    return false;
}

pub fn isSame(one: []const u8, other: []const u8) bool {
    // Nearly all differ in the first letter, and no ending changes that one.
    if (one.len == 0 or other.len == 0 or one[0] != other[0]) return false;
    if (std.mem.eql(u8, one, other)) return true;
    if (one.len < 4 and other.len < 5) return false;
    return std.mem.eql(u8, stemOf(one), stemOf(other));
}

/// `word` without the ending that only says how it is used.
fn stemOf(word: []const u8) []const u8 {
    const stem = for ([_][]const u8{ "ing", "ed", "es", "y", "s", "e" }) |ending| {
        if (!std.mem.endsWith(u8, word, ending) or word.len < ending.len + 3) continue;
        if (ending[0] == 's' and std.mem.endsWith(u8, word, "ss")) continue;
        break word[0 .. word.len - ending.len];
    } else return word;
    // "flames" loses "es", "flame" its "e"; "sparked" and "spark" meet too.
    return stem;
}

fn numberOf(word: []const u8) ?f32 {
    const names = [_][]const u8{ "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "twelve", "twenty", "thirty", "half", "double", "twice", "triple", "thrice" };
    const values = [_]f32{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 20, 30, 0.5, 2, 2, 3, 3 };
    for (names, values) |name, value| if (std.mem.eql(u8, name, word)) return value;
    return null;
}

/// A colour by its name, or that of stuff which is known by its colour.
fn colorOf(word: []const u8) ?Color {
    for ([_][]const tables.Tint{ &tables.colors, &tables.tints }) |list| {
        for (list) |*row| if (isAny(row.words, word)) return curve.parseHex(row.color).?;
    }
    return null;
}

/// Whether `word` is a colour and nothing else: "blue", not "icy".
pub fn isColorName(word: []const u8) bool {
    if (word[0] == '#') return true;
    for (&tables.colors) |*row| if (isAny(row.words, word)) return true;
    return false;
}

/// Whether `color` is what "black" says.
pub fn isBlack(color: Color) bool {
    return std.mem.eql(f32, &color, &curve.parseHex(tables.black).?);
}

/// Whether `word` turns the colour after it: "dark red".
pub fn isShade(word: []const u8) bool {
    return isAny(tables.darker, word) or isAny(tables.paler, word) or isAny(tables.brighter, word);
}

/// How many times as large, as fast or as much `word` asks for.
pub fn amountOf(word: []const u8) ?struct { of: enum { size, speed, strength }, factor: f32 } {
    for (&tables.sizes) |*row| if (isAny(row.words, word)) return .{ .of = .size, .factor = row.factor };
    for (&tables.speeds) |*row| if (isAny(row.words, word)) return .{ .of = .speed, .factor = row.factor };
    for (&tables.strengths) |*row| if (isAny(row.words, word)) return .{ .of = .strength, .factor = row.factor };
    return null;
}

/// Whether `word` says how a thing is. "light" is more often a lamp.
pub fn isHow(word: *const Word) bool {
    if (isSame("light", word.text)) return false;
    return word.color != null or word.same_color or amountOf(word.text) != null or isShade(word.text);
}

/// The same of a word that stands alone.
pub fn saysHow(word: []const u8) bool {
    return isHow(&.{ .text = word, .color = colorOf(word) });
}

/// What an effect can have besides, by one of the words for it. Stones are,
/// but stone is what something is made of.
pub fn extraOf(word: []const u8) ?*const tables.Extra {
    for (&tables.extras) |*row| if (isOneOf(row.words, word)) return row;
    for (&ready_mod.all) |*one| if (isOneOf(one.words.stuff, word)) return null;
    for (&tables.extras) |*row| if (isAny(row.words, word)) return row;
    return null;
}

/// Whether `word` names a kind of part: light, sound, shake.
pub fn isKind(word: []const u8) bool {
    return isAny(tables.kinds, word);
}

test {
    _ = @import("sentence_tests.zig");
}
