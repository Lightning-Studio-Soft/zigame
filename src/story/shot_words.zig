//! **Shots in words, turned into rows of a time line** (docs/STORY.md → "Shots in
//! words"):
//!
//! ```
//! 1. Wide of the gate from above, slow push in, 4 s. Fade in.
//! 2. Two-shot of Guard and Hero, handheld.
//!    Guard: "Nobody goes through here after dark."
//! 3. Over Hero's shoulder on Guard, focus on Guard, 3 s
//! 4. Close on Hero from the left. Hero: "Then I will wait."
//! 5. Back to the player over 1.5 s
//! ```
//!
//! A line is a shot; a line that only says something belongs to the shot above it.
//! It knows the words film people have for how much a picture shows, from where, how
//! it moves and how it follows the one before (`shot_vocabulary.zig`), and the names
//! of the scene. The rest is description: the shot keeps all of its words as its
//! `note`, and `Told` says which of them came to nothing.
const std = @import("std");
const file_mod = @import("timeline_file.zig");
const camera_rig = @import("camera_rig.zig");
const story_json = @import("story_json.zig");
const vocabulary = @import("shot_vocabulary.zig");

const Allocator = std.mem.Allocator;
const Shot = file_mod.Shot;
const Line = file_mod.Line;
const Fade = file_mod.Fade;
const Meaning = vocabulary.Meaning;
const Diag = story_json.Diag;
pub const Error = error{ OutOfMemory, InvalidField };

/// Somebody or something of the scene that a shot can be about.
pub const Name = struct {
    name: []const u8,
    /// It has a `Camera`: a shot is what it sees, not of it.
    is_camera: bool = false,
};

/// What came of the words, times in seconds.
pub const Shots = struct {
    shots: []const Shot = &.{},
    lines: []const Line = &.{},
    fades: []const Fade = &.{},
    bars: ?f32 = null,
    /// When the last shot is over.
    length: f64 = 0,
    told: []const Told = &.{},
};

/// The words of a shot that came to nothing.
pub const Told = struct { shot: usize, words: []const u8 };

/// Most shots one text makes, and the longest text that is read.
pub const max_shots = 200;
pub const max_text = 32 * 1024;

/// Seconds of a shot that does not say and in which nobody speaks.
const usual_seconds = 3;
const wide_seconds = 4;
/// Seconds of a glide that does not say, and of the way back to the player.
const usual_glide = 1;
const home_glide = 1.5;
/// How long a fade is.
const usual_fade = 1;
/// Degrees round somebody seen from their left or right: far enough that it is seen to
/// be from there, and their face still is.
const slant: f32 = 60;

/// Read `text`. `names` are the scene's; everything lives on `arena`.
pub fn read(arena: Allocator, text: []const u8, names: []const Name, diag: *Diag) Error!Shots {
    if (text.len > max_text) {
        diag.set("the words are {d} bytes; {d} is the most", .{ text.len, max_text });
        return error.InvalidField;
    }
    var reader: Reader = .{ .arena = arena, .text = text, .cast = try .init(arena, names) };
    var maker: Maker = .{ .arena = arena, .diag = diag, .text = text, .names = names };
    var scenes: std.ArrayList(Scene) = .empty;
    var pieces: Pieces = .{ .text = text };
    while (pieces.next()) |piece| {
        const items = try reader.itemsOf(piece);
        if (items.len < 2) continue;
        for (items) |item| if (item.is == .name) try addTo(arena, &maker.all, item.is.name);
        if (scenes.items.len > 0 and onlySpeaks(items)) {
            const last = &scenes.items[scenes.items.len - 1];
            last.items = try std.mem.concat(arena, Item, &.{ last.items, items });
            continue;
        }
        if (scenes.items.len == max_shots) {
            diag.set("more than {d} shots", .{max_shots});
            return error.InvalidField;
        }
        try scenes.append(arena, .{ .words = piece, .items = items });
    }
    for (scenes.items) |scene| try maker.shoot(&scene);
    if (maker.shots.items.len == 0) {
        diag.set("there is no shot in these words", .{});
        return error.InvalidField;
    }
    return .{
        .shots = maker.shots.items,
        .lines = maker.lines.items,
        .fades = maker.fades.items,
        .bars = maker.bars,
        .length = maker.now,
        .told = maker.told.items,
    };
}

/// The text cut into its shots, at the end of a line or a semicolon, never inside
/// quotes. A line that begins with `#` is nobody's.
const Pieces = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Pieces) ?[]const u8 {
        while (self.at < self.text.len) {
            const start = self.at;
            var in_quotes = false;
            while (self.at < self.text.len) : (self.at += 1) switch (self.text[self.at]) {
                '"' => in_quotes = !in_quotes,
                ';' => if (!in_quotes) break,
                // A quote nobody closed ends with its line.
                '\n' => break,
                else => {},
            };
            const piece = std.mem.trim(u8, self.text[start..self.at], " \t\r");
            self.at += 1;
            if (piece.len > 0 and piece[0] != '#') return piece;
        }
        return null;
    }
};

const Scene = struct { words: []const u8, items: []const Item };

/// A part of a shot's words that means something, or a word nobody knows, and where
/// in the text it is.
const Item = struct {
    is: union(enum) {
        name: []const u8,
        camera: []const u8,
        quote: []const u8,
        seconds: f32,
        /// From when to when.
        span: [2]f32,
        number: f32,
        /// A `\n` is where a line starts.
        mark: u8,
        mean: Meaning,
        word: []const u8,
    },
    from: usize,
    to: usize,

    fn means(self: Item, meaning: std.meta.Tag(Meaning)) bool {
        return self.is == .mean and self.is.mean == meaning;
    }

    fn isMark(self: Item, byte: u8) bool {
        return self.is == .mark and self.is.mark == byte;
    }
};

/// Whether a line belongs to the shot above it: words somebody says, and who.
fn onlySpeaks(items: []const Item) bool {
    var speaks = false;
    for (items) |item| switch (item.is) {
        .quote => speaks = true,
        .name, .mark, .word => {},
        .mean => |meaning| if (meaning != .says and meaning != .also) return false,
        else => return false,
    };
    return speaks;
}

/// Who and what the scene has, as somebody writes about it.
const Cast = struct {
    /// By the whole name, without its spaces, dashes and capitals: "Old Gate",
    /// "old-gate" and "OldGate" are one.
    whole: std.StringHashMapUnmanaged(Name) = .empty,
    /// By one word of it, where only one name has that word: "the gate". Null when
    /// more have.
    part: std.StringHashMapUnmanaged(?Name) = .empty,

    const max_words = 6;

    fn init(arena: Allocator, names: []const Name) Error!Cast {
        var self: Cast = .{};
        for (names) |name| {
            const slot = try self.whole.getOrPut(arena, try plain(arena, name.name));
            // The first of two that are called the same, as everywhere.
            if (!slot.found_existing) slot.value_ptr.* = name;
        }
        for (names) |name| if (!name.is_camera) {
            var words: Words = .{ .text = name.name };
            while (words.next()) |word| {
                const low = try plain(arena, word);
                if (low.len < 3 or vocabulary.begins(low) or self.whole.contains(low)) continue;
                const slot = try self.part.getOrPut(arena, low);
                if (!slot.found_existing) {
                    slot.value_ptr.* = name;
                } else if (slot.value_ptr.*) |other| {
                    if (!std.mem.eql(u8, other.name, name.name)) slot.value_ptr.* = null;
                }
            }
        };
        return self;
    }

    /// The words of a name: "OldGate_2" has three.
    const Words = struct {
        text: []const u8,
        at: usize = 0,

        fn next(self: *Words) ?[]const u8 {
            while (self.at < self.text.len and !isLetter(self.text[self.at])) self.at += 1;
            const start = self.at;
            while (self.at < self.text.len and isLetter(self.text[self.at])) : (self.at += 1) {
                if (self.at > start and std.ascii.isUpper(self.text[self.at]) and !std.ascii.isUpper(self.text[self.at - 1])) break;
            }
            return if (self.at > start) self.text[start..self.at] else null;
        }
    };

    fn plain(arena: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (name) |byte| if (isLetter(byte) or std.ascii.isDigit(byte)) try out.append(arena, std.ascii.toLower(byte));
        return out.items;
    }

    const Found = struct { name: Name, count: usize };

    /// The longest name that starts here.
    fn at(self: *const Cast, arena: Allocator, tokens: []const Token) Error!?Found {
        var joined: std.ArrayList(u8) = .empty;
        var ends: [max_words]usize = undefined;
        var counts: [max_words]usize = undefined;
        var words: usize = 0;
        for (tokens, 0..) |token, index| {
            if (token.isDash()) continue;
            if (words == max_words or (token.kind != .word and token.kind != .number)) break;
            try joined.appendSlice(arena, try plain(arena, token.text));
            ends[words] = joined.items.len;
            counts[words] = index + 1;
            words += 1;
        }
        while (words > 0) {
            words -= 1;
            const name = self.whole.get(joined.items[0..ends[words]]) orelse continue;
            // "The camera" is the picture itself, whatever the scene has.
            if (name.is_camera and std.mem.eql(u8, joined.items[0..ends[words]], "camera")) return null;
            return .{ .name = name, .count = counts[words] };
        }
        const name = (self.part.get(tokens[0].low) orelse return null) orelse return null;
        return .{ .name = name, .count = 1 };
    }
};

fn isLetter(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte >= 0x80;
}

const Token = struct {
    kind: enum { word, number, quote, mark },
    /// As written; a quote without its marks.
    text: []const u8,
    /// In small letters.
    low: []const u8 = "",
    number: f32 = 0,
    from: usize,
    to: usize,

    fn isMark(self: Token, byte: u8) bool {
        return self.kind == .mark and self.text[0] == byte;
    }

    fn isDash(self: Token) bool {
        return self.isMark('-');
    }
};

/// Letters to words, and words to what they mean.
const Reader = struct {
    arena: Allocator,
    text: []const u8,
    cast: Cast,

    fn itemsOf(self: *Reader, piece: []const u8) Error![]const Item {
        const start = @intFromPtr(piece.ptr) - @intFromPtr(self.text.ptr);
        const tokens = afterNumber(try self.tokensOf(start, start + piece.len));
        var out: std.ArrayList(Item) = .empty;
        const first = if (tokens.len > 0) tokens[0].from else start;
        try out.append(self.arena, .{ .is = .{ .mark = '\n' }, .from = first, .to = first });
        var at: usize = 0;
        while (at < tokens.len) {
            var count: usize = 1;
            const is: ?@FieldType(Item, "is") = switch (tokens[at].kind) {
                .quote => .{ .quote = tokens[at].text },
                .mark => .{ .mark = tokens[at].text[0] },
                .number => self.numberAt(tokens[at..], &count),
                .word => try self.wordAt(tokens[at..], &count),
            };
            if (is) |said| try out.append(self.arena, .{ .is = said, .from = tokens[at].from, .to = tokens[at + count - 1].to });
            at += count;
        }
        return out.items;
    }

    /// `4 s`, `4-second`, `0-4 s`, `2.39:1`, or a number of nothing.
    fn numberAt(_: *Reader, tokens: []const Token, count: *usize) @FieldType(Item, "is") {
        const number = tokens[0].number;
        const dash: usize = @intFromBool(tokens.len > 1 and tokens[1].isDash());
        if (isSecond(tokens[1 + dash ..])) {
            count.* = 2 + dash;
            return .{ .seconds = number };
        }
        if (dash == 1 and tokens.len > 3 and tokens[2].kind == .number) {
            // `0-4 s` and `0 s - 4 s` are both written.
            if (isSecond(tokens[3..])) {
                count.* = 4;
                return .{ .span = .{ number, tokens[2].number } };
            }
        }
        if (tokens.len > 2 and tokens[1].isMark(':') and tokens[2].kind == .number and tokens[2].number == 1) count.* = 3;
        return .{ .number = number };
    }

    fn isSecond(tokens: []const Token) bool {
        if (tokens.len == 0 or tokens[0].kind != .word) return false;
        for ([_][]const u8{ "s", "sec", "secs", "second", "seconds" }) |unit| if (std.mem.eql(u8, tokens[0].low, unit)) return true;
        return false;
    }

    /// Null for a word that says nothing of its own.
    fn wordAt(self: *Reader, tokens: []const Token, count: *usize) Error!?@FieldType(Item, "is") {
        for (vocabulary.of_the_player) |phrase| {
            count.* = lengthOf(phrase, tokens) orelse continue;
            return .{ .mean = .game };
        }
        if (try self.cast.at(self.arena, tokens)) |found| {
            count.* = found.count;
            return if (found.name.is_camera) .{ .camera = found.name.name } else .{ .name = found.name.name };
        }
        for (vocabulary.phrases) |phrase| {
            count.* = lengthOf(phrase[0], tokens) orelse continue;
            return .{ .mean = phrase[1] };
        }
        count.* = 1;
        return if (vocabulary.filler.has(tokens[0].low)) null else .{ .word = tokens[0].text };
    }

    /// How many tokens `phrase` takes when they begin with it. A dash between two
    /// words is as good as a space.
    fn lengthOf(phrase: []const u8, tokens: []const Token) ?usize {
        var at: usize = 0;
        var words = std.mem.splitScalar(u8, phrase, ' ');
        while (words.next()) |word| {
            while (at > 0 and at < tokens.len and tokens[at].isDash()) at += 1;
            if (at == tokens.len or tokens[at].kind != .word or !std.mem.eql(u8, tokens[at].low, word)) return null;
            at += 1;
        }
        return at;
    }

    /// Past what only counts the shot: `1.`, `2)`, `Shot 3:`, `-`.
    fn afterNumber(tokens: []const Token) []const Token {
        var start: usize = 0;
        while (start < tokens.len and tokens[start].kind == .mark) start += 1;
        var at = start;
        if (at < tokens.len and tokens[at].kind == .word and std.mem.eql(u8, tokens[at].low, "shot")) at += 1;
        if (at + 1 < tokens.len and tokens[at].kind == .number) {
            for (".):") |mark| if (tokens[at + 1].isMark(mark)) {
                // `2.39:1` is no count.
                if (mark == ':' and at + 2 < tokens.len and tokens[at + 2].kind == .number) break;
                return tokens[at + 2 ..];
            };
        }
        return tokens[start..];
    }

    fn tokensOf(self: *Reader, start: usize, end: usize) Error![]const Token {
        const text = self.text[0..end];
        var out: std.ArrayList(Token) = .empty;
        var at = start;
        while (at < end) {
            const rest = text[at..];
            const from = at;
            if (std.ascii.isWhitespace(rest[0])) {
                at += 1;
            } else if (apostropheAt(rest)) |length| {
                at += length;
            } else if (quoteAt(rest)) |quote| {
                at += quote.length;
                try out.append(self.arena, .{ .kind = .quote, .text = quote.text, .from = from, .to = at });
            } else if (dashAt(rest)) |length| {
                at += length;
                try out.append(self.arena, .{ .kind = .mark, .text = "-", .from = from, .to = at });
            } else if (std.ascii.isDigit(rest[0])) {
                while (at < end and (std.ascii.isDigit(text[at]) or (text[at] == '.' and at + 1 < end and std.ascii.isDigit(text[at + 1])))) at += 1;
                const number = std.fmt.parseFloat(f32, text[from..at]) catch 0;
                try out.append(self.arena, .{ .kind = .number, .text = text[from..at], .number = if (number < 1e6) number else 0, .from = from, .to = at });
            } else if (isLetter(rest[0])) {
                while (at < end and (isLetter(text[at]) or text[at] == '_') and !isSign(text[at..])) at += 1;
                const word = text[from..at];
                try out.append(self.arena, .{ .kind = .word, .text = word, .low = try std.ascii.allocLowerString(self.arena, word), .from = from, .to = at });
            } else {
                at += 1;
                try out.append(self.arena, .{ .kind = .mark, .text = rest[0..1], .from = from, .to = at });
            }
        }
        return out.items;
    }

    /// Whether what comes is a sign that is no letter, though its bytes look like one.
    fn isSign(rest: []const u8) bool {
        return apostropheAt(rest) != null or quoteAt(rest) != null or dashAt(rest) != null;
    }

    fn apostropheAt(rest: []const u8) ?usize {
        if (rest[0] == '\'') return 1;
        return if (std.mem.startsWith(u8, rest, "\u{2019}")) 3 else null;
    }

    fn dashAt(rest: []const u8) ?usize {
        if (rest[0] == '-') return 1;
        return if (std.mem.startsWith(u8, rest, "\u{2013}") or std.mem.startsWith(u8, rest, "\u{2014}")) 3 else null;
    }

    const Quote = struct { text: []const u8, length: usize };

    /// Words in quotes, straight or curly. One nobody closed goes to the end.
    fn quoteAt(rest: []const u8) ?Quote {
        const kinds = [_][2][]const u8{ .{ "\"", "\"" }, .{ "\u{201C}", "\u{201D}" } };
        for (kinds) |kind| {
            if (!std.mem.startsWith(u8, rest, kind[0])) continue;
            const inside = rest[kind[0].len..];
            const end = std.mem.find(u8, inside, kind[1]) orelse return .{ .text = inside, .length = rest.len };
            return .{ .text = inside[0..end], .length = kind[0].len + end + kind[1].len };
        }
        return null;
    }
};

fn addTo(arena: Allocator, list: *std.ArrayList([]const u8), name: []const u8) Error!void {
    for (list.items) |known| if (std.mem.eql(u8, known, name)) return;
    try list.append(arena, name);
}

/// What the words of one shot say, before it is one.
const Said = struct {
    shot: Shot = .{},
    size: ?file_mod.Size = null,
    subjects: std.ArrayList([]const u8) = .empty,
    /// Named, but not what the shot is of: whom somebody looks at.
    aside: std.ArrayList([]const u8) = .empty,
    speakers: std.ArrayList([]const u8) = .empty,
    height: vocabulary.Height = .level,
    /// Which way round them.
    left: ?bool = null,
    /// Nearer or further.
    move: ?bool = null,
    pace: ?vocabulary.Pace = null,
    held: bool = false,
    little: bool = false,
    both: bool = false,
    glides: bool = false,
    shallow: bool = false,
    /// A shoulder was named, and not yet whose.
    shoulder: bool = false,
    seconds: ?f64 = null,
    fade_in: bool = false,
    fade_out: bool = false,
    white: bool = false,
    /// It says something of a picture, not only of the whole.
    is_shot: bool = false,
    unknown: std.ArrayList(u8) = .empty,
};

/// What the words mean to a time line.
const Maker = struct {
    arena: Allocator,
    diag: *Diag,
    text: []const u8,
    names: []const Name,
    shots: std.ArrayList(Shot) = .empty,
    lines: std.ArrayList(Line) = .empty,
    fades: std.ArrayList(Fade) = .empty,
    told: std.ArrayList(Told) = .empty,
    bars: ?f32 = null,
    /// When the next shot starts.
    now: f64 = 0,
    /// Everybody named anywhere, in the order they are.
    all: std.ArrayList([]const u8) = .empty,
    /// Whom the shot before is of.
    before: []const []const u8 = &.{},
    /// The picture is dark when the next shot starts, and how long it takes to come.
    dark: f64 = 0,
    color: [3]f32 = .{ 0, 0, 0 },

    fn shoot(self: *Maker, scene: *const Scene) Error!void {
        const speech = try self.speechOf(scene.items);
        var said: Said = .{};
        var at: usize = 0;
        while (at < scene.items.len) : (at += 1) if (!speech.used[at]) try self.take(scene.items, &at, &said);
        for (speech.lines) |line| if (line.entity.len > 0) try addTo(self.arena, &said.speakers, line.entity);
        if (said.is_shot or speech.lines.len > 0) return self.settle(scene, &said, speech.lines);
        // A line about the whole: how wide the picture is, or the dark before the first
        // shot and after the last.
        if (said.unknown.items.len > 0) {
            self.diag.set("\"{s}\" is no shot: say how much it shows and of whom (\"close on {s}\"), or begin the line with # when it is a note", .{
                shortOf(scene.words, 120), if (self.names.len > 0) self.names[0].name else "somebody",
            });
            return error.InvalidField;
        }
        if (said.fade_in) {
            self.dark = usual_fade;
            self.color = colorOf(&said);
        }
        if (said.fade_out and self.shots.items.len > 0) try self.goDark(&said, self.now);
    }

    fn colorOf(said: *const Said) [3]f32 {
        return if (said.white) .{ 1, 1, 1 } else .{ 0, 0, 0 };
    }

    fn goDark(self: *Maker, said: *const Said, end: f64) Error!void {
        self.color = colorOf(said);
        try self.fades.append(self.arena, .{ .at = @max(end - usual_fade, 0), .from = 0, .to = 1, .color = self.color });
        // Nothing is seen of the next shot unless the dark goes.
        self.dark = usual_fade * 0.5;
    }

    /// One thing the words say; `at` is left on the last item it took.
    fn take(self: *Maker, items: []const Item, at: *usize, said: *Said) Error!void {
        const rest = items[at.* + 1 ..];
        switch (items[at.*].is) {
            .name => |name| {
                said.is_shot = true;
                if (said.shoulder) {
                    said.shoulder = false;
                    said.shot.over = name;
                } else try addTo(self.arena, &said.subjects, name);
            },
            .camera => |name| {
                said.is_shot = true;
                said.shot.camera = name;
            },
            .seconds => |seconds| said.seconds = seconds,
            .span => |span| {
                if (self.shots.items.len > 0) self.now = @max(self.now, span[0]);
                said.seconds = @max(span[1] - span[0], 0.1);
            },
            .number, .quote, .mark => {},
            .word => |word| {
                if (said.unknown.items.len > 0) try said.unknown.append(self.arena, ' ');
                try said.unknown.appendSlice(self.arena, word);
            },
            .mean => |meaning| try self.takeMeaning(meaning, rest, at, said),
        }
    }

    fn takeMeaning(self: *Maker, meaning: Meaning, rest: []const Item, at: *usize, said: *Said) Error!void {
        const name: ?[]const u8 = if (rest.len > 0 and rest[0].is == .name) rest[0].is.name else null;
        switch (meaning) {
            .size => |size| said.size = size,
            .side => |side| said.shot.side = side,
            .left => |left| said.left = left,
            .height => |height| said.height = height,
            .move => |nearer| said.move = nearer,
            .pace => |pace| said.pace = pace,
            .held => said.held = true,
            .little => said.little = true,
            .cut => said.shot.blend = 0,
            .glide => said.glides = true,
            .over => if (rest.len > 0 and rest[0].is == .seconds) {
                said.shot.blend = rest[0].is.seconds;
                said.glides = true;
                at.* += 1;
            } else if (name) |shoulder| {
                said.shot.over = shoulder;
                at.* += 1;
                if (rest.len > 1 and rest[1].means(.shoulder)) at.* += 1;
            },
            .shoulder => said.shoulder = true,
            .focus => if (name) |sharp| {
                said.shot.focus = sharp;
                at.* += 1;
            } else {
                said.shallow = true;
            },
            .in_focus => if (said.subjects.getLastOrNull()) |sharp| {
                said.shot.focus = sharp;
            } else {
                said.shallow = true;
            },
            .shallow => said.shallow = true,
            .look => if (name) |other| {
                try addTo(self.arena, &said.aside, other);
                at.* += 1;
            },
            // Behind one of them is past that one at the others.
            .behind => {
                said.shot.side = 180;
                if (name) |other| {
                    said.shot.over = other;
                    at.* += 1;
                }
            },
            .game => said.shot.camera = Shot.game_camera,
            .both => said.both = true,
            .fade_in => said.fade_in = true,
            .fade_out => said.fade_out = true,
            .white => said.white = true,
            .bars => {
                self.bars = self.bars orelse 2.39;
                if (rest.len > 0 and rest[0].is == .number) self.bars = rest[0].is.number;
            },
            .says, .also => {},
        }
        switch (meaning) {
            .size, .side, .left, .height, .move, .over, .focus, .shallow, .behind, .game, .both => said.is_shot = true,
            else => {},
        }
    }

    /// The words of a shot are read: make its rows.
    fn settle(self: *Maker, scene: *const Scene, said: *Said, lines: []const Line) Error!void {
        var shot = said.shot;
        shot.at = self.now;
        shot.note = shortOf(scene.words, 160);
        if (shot.camera.len == 0) try self.aim(scene, said, &shot);
        if (self.shots.items.len == 0) {
            shot.blend = 0;
        } else if (shot.blend == 0) {
            if (shot.isGame()) shot.blend = home_glide else if (said.glides) shot.blend = usual_glide;
        }
        if (said.held) shot.handheld = if (said.little) 0.5 else 1;
        if (said.move) |nearer| {
            const times: f32 = if (said.pace == .fast) 1.6 else if (said.pace == .slow) 1.15 else 1.3;
            shot.zoom = if (nearer) null else times;
            shot.zoom_end = if (nearer) times else 1;
        }

        // Long enough for what is said in it.
        var spoken: f64 = 0.4;
        for (lines) |line| {
            var row = line;
            row.at = self.now + spoken;
            spoken += file_mod.readingTime(row.text) + 0.2;
            try self.lines.append(self.arena, row);
        }
        const usual: f64 = if (shot.isGame()) shot.blend else if (shot.size == .wide) wide_seconds else usual_seconds;
        const seconds = said.seconds orelse if (lines.len > 0) spoken + 0.2 else usual;
        const end = self.now + @max(seconds, shot.blend);

        if (said.fade_in and !(self.dark > 0)) self.color = colorOf(said);
        if (said.fade_in or self.dark > 0) try self.fades.append(self.arena, .{ .at = self.now, .@"for" = if (said.fade_in) usual_fade else self.dark, .from = 1, .to = 0, .color = self.color });
        self.dark = 0;
        if (said.fade_out) try self.goDark(said, end);

        if (said.unknown.items.len > 0) try self.told.append(self.arena, .{ .shot = self.shots.items.len, .words = said.unknown.items });
        try self.shots.append(self.arena, shot);
        self.now = end;
    }

    /// Whom the shot is of, how much of them and from where.
    fn aim(self: *Maker, scene: *const Scene, said: *Said, shot: *Shot) Error!void {
        const subjects = &said.subjects;
        if (subjects.items.len == 0) {
            // Nobody in so many words: whom somebody looks at, who speaks, the same as
            // before. A wide picture is of everybody.
            const others = if (said.aside.items.len > 0)
                said.aside.items
            else if (said.speakers.items.len > 0)
                said.speakers.items
            else if (said.size == .wide or self.before.len == 0)
                self.all.items
            else
                self.before;
            for (others) |name| if (!std.mem.eql(u8, name, shot.over)) try addTo(self.arena, subjects, name);
        }
        if (said.both) for ([_][]const []const u8{ said.aside.items, self.before, self.all.items }) |list| for (list) |name| {
            if (subjects.items.len < 2) try addTo(self.arena, subjects, name);
        };
        // "From behind Hero" and "over the shoulder of Hero" are of the hero, from the
        // back, when they are of nobody else.
        if (subjects.items.len == 0 and shot.over.len > 0) {
            try subjects.append(self.arena, shot.over);
            shot.over = "";
            shot.side = shot.side orelse 180;
        }
        if (subjects.items.len == 0) {
            self.diag.set("\"{s}\" names nobody to film; the scene has {s}", .{ shortOf(scene.words, 120), try listOf(self.arena, self.names) });
            return error.InvalidField;
        }
        shot.frame = subjects.items[0..@min(subjects.items.len, camera_rig.max_framed)];
        self.before = shot.frame;
        if (shot.over.len > 0) {
            shot.side = null;
        } else if (said.left) |left| {
            // Two are seen from beside the line between them.
            const round = @abs(shot.side orelse if (shot.frame.len > 1) 90 else slant);
            shot.side = if (left or round == 0) round else -round;
        }
        shot.size = said.size orelse .medium;
        shot.height = heightOf(said.height, shot.size);
        if (said.shallow and shot.focus.len == 0) shot.focus = shot.frame[0];
    }

    /// Metres above their eyes: the further away, the more it takes.
    fn heightOf(height: vocabulary.Height, size: file_mod.Size) f32 {
        return switch (height) {
            .level => 0,
            .high => switch (size) {
                .wide => 5,
                .full => 2.5,
                .medium => 1.4,
                .close => 0.7,
                .detail => 0.35,
            },
            .top => switch (size) {
                .wide => 14,
                .full => 7,
                else => 4,
            },
            .low => switch (size) {
                .wide, .full => -1.3,
                .medium => -0.9,
                .close => -0.45,
                .detail => -0.2,
            },
        };
    }

    const Speech = struct { lines: []const Line, used: []const bool };

    /// What is said in a shot and by whom, and which items that took.
    fn speechOf(self: *Maker, items: []const Item) Error!Speech {
        const used = try self.arena.alloc(bool, items.len);
        @memset(used, false);
        var lines: std.ArrayList(Line) = .empty;
        for (items, 0..) |item, at| {
            if (item.is != .quote) continue;
            used[at] = true;
            var line: Line = .{ .text = item.is.quote };
            const start = speakerStart(items, at);
            if (start < at) {
                // Its name, or the words as they are: "A voice behind the door".
                line.who = std.mem.trim(u8, self.text[items[start - 1].to..items[at - 1].from], " \t");
                for (items[start..at]) |word| if (word.is == .name) {
                    line.entity = word.is.name;
                    line.who = line.entity;
                };
                @memset(used[start..at], true);
            } else if (at + 2 < items.len and items[at + 1].means(.says) and items[at + 2].is == .name) {
                // "Nobody goes through here," says the guard.
                line.entity = items[at + 2].is.name;
                @memset(used[at + 1 .. at + 3], true);
            } else {
                // Whom the words were about last.
                var before = at;
                while (before > 0 and line.entity.len == 0) {
                    before -= 1;
                    if (items[before].is == .name) line.entity = items[before].is.name;
                }
            }
            if (line.who.len == 0) line.who = line.entity;
            if (line.text.len > 0) try lines.append(self.arena, line);
        }
        return .{ .lines = lines.items, .used = used };
    }

    /// Where the words that say who speaks begin: `Guard:`, `A voice behind the door:`,
    /// `the guard says`. The quote itself when there are none.
    fn speakerStart(items: []const Item, quote: usize) usize {
        if (!items[quote - 1].isMark(':') and !items[quote - 1].means(.says)) return quote;
        var start = quote - 1;
        // The start of the line is a mark.
        while (items[start - 1].is != .mark and items[start - 1].is != .quote) start -= 1;
        return start;
    }
};

/// The start of some words, whole letters of it, in at most `most` bytes.
pub fn shortOf(words: []const u8, most: usize) []const u8 {
    if (words.len <= most) return words;
    var end = most;
    while (end > 0 and words[end] & 0xC0 == 0x80) end -= 1;
    return words[0..end];
}

/// The first names of the scene, for a message.
fn listOf(arena: Allocator, names: []const Name) error{OutOfMemory}![]const u8 {
    if (names.len == 0) return "nobody in it";
    var out: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, index| {
        if (index == 8) {
            try out.appendSlice(arena, " and more");
            break;
        }
        if (index > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, shortOf(name.name, 24));
    }
    return out.items;
}

test {
    _ = @import("shot_words_tests.zig");
}
