//! **Whether somebody asks the agent for a 3D model**, from the words they write to
//! it: "a character for my game", "put a statue in the square", "make a dragon in
//! 3D", "use @fox.png as a model". Tripo is offered to them (`tips.zig`), once in
//! their life with zigame, so words that are only *about* a model must not use that
//! up: "make the character jump higher", "the table model is too dark", "figure out
//! why", "a character select screen". And whoever has a model is not sent to a
//! service that costs money.
//!
//! It is the grammar of such a sentence, made small: a word that asks ("make", "I
//! need"), then "a" or "some", then the thing, and nothing after it that makes it
//! something else. The words are data (`words`), in English as the answers are;
//! `tip_words_tests.zig` holds sentences of both kinds. When in doubt nothing is
//! offered: the agent offers Tripo as well (`project/offers.zig`).
const std = @import("std");

/// What a word does in such a sentence.
const Word = enum {
    /// "make": what comes next is asked for.
    ask,
    /// "I need": it too, and what is there already may be meant ("my logo in 3D").
    wish,
    /// "I would": asks with the "like" after it.
    would,
    /// "turn", "use": what stands after their "into" or "as" is.
    turn,
    into,
    to,
    /// "a", "some": one that is not there yet.
    one,
    /// "a row of": the thing itself comes after the "of".
    many,
    /// "the", "my": one that is there.
    the,
    thing,
    things,
    /// "model", which is what somebody does too: "model a chair".
    model,
    sculpt,
    /// "3D".
    solid,
    /// What only "3D" makes a thing: "a 3D version of it".
    object,
    /// A picture of theirs, by the name of its file.
    picture,
    in,
    /// "of", "for", "like": says more about the thing before it.
    of,
    /// "behind", "next to": what follows is where it stands.
    place,
    /// "and", "with": one more.
    also,
    /// "when", "that", "if": a sentence in the sentence, which asks for nothing.
    clause,
    /// "please", "here", "you".
    filler,
    /// "don't", "why did it": the sentence asks for none.
    not,
    /// "a data model", "a cheaper model", "a nav mesh".
    shapeless,
    /// "a game in 3D".
    whole,
    /// They have one, know where to get one, or want no solid one.
    has,
    /// The sentence is over.
    end,
    /// A name, an adjective, another verb.
    other,
};

const words = [_]struct { Word, []const u8 }{
    .{ .ask, "make create build generate add give put place spawn design replace" },
    .{ .wish, "want wants need needs" },
    .{ .would, "would i'd we'd" },
    .{ .turn, "turn convert change transform use" },
    .{ .into, "into" },
    .{ .to, "to as" },
    .{ .one, "a an another new some something more extra one two three four five several" },
    .{ .many, "row rows group groups line circle ring pair couple bunch crowd set lot lots" },
    .{ .the, "the this these those my our your his her its their every each all any no" },
    .{ .thing, "character statue sculpture figurine figure mesh npc" },
    .{ .things, "characters statues sculptures figurines figures meshes npcs models" },
    .{ .model, "model" },
    .{ .sculpt, "sculpt" },
    .{ .solid, "3d" },
    .{ .object, "object objects asset assets version shape prop props copy scan print" },
    .{ .in, "in" },
    .{ .of, "of for from like out based using called named" },
    .{ .place, "on at behind near beside by under over through around onto inside between next above below against along without about" },
    .{ .also, "and or plus with" },
    .{ .clause, "when if while whenever once after before until that which who whose where because since so but how what whether than" },
    .{ .filler, "please here there now too instead again first then thanks you me us can could just lets let's hi hey hello ok okay" },
    .{ .not, "don't dont not never cannot can't doesn't didn't won't isn't why did" },
    .{ .shapeless, "data language physics lighting shading damage economy pricing business mental ai llm cheaper faster smarter different nav navigation collision" },
    .{ .whole, "game games level levels world worlds scene scenes project map maps view camera mode menu text space grid effect effects sound sounds audio music engine graphics platformer runner shooter racer race racing puzzle maze adventure simulator rpg demo clone" },
    .{ .has, "import imports imported importing download downloads downloaded sketchfab mixamo kenney kit kits blender tripo 2d pixel sprite sprites" },
};

const picture_files = [_][]const u8{ ".png", ".jpg", ".jpeg", ".webp" };
const model_files = [_][]const u8{ ".glb", ".gltf", ".fbx", ".obj", ".blend", ".stl", ".dae" };

/// Whether `text`, a message to the agent as it stands in the chat box, asks for a
/// 3D model of something.
pub fn asksForModel(text: []const u8) bool {
    var reader: Reader = .{ .picture = namesPicture(text) };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var chunks = std.mem.tokenizeAny(u8, line, " \t");
        while (chunks.next()) |chunk| if (!reader.read(chunk)) return false;
        reader.take(.end);
    }
    return reader.asked;
}

const Reader = struct {
    /// The message names a picture: "make it 3D" then means what is on it.
    picture: bool,
    asking: enum {
        nothing,
        /// Nobody asked yet: "a statue of a king" is a whole message.
        start,
        ask,
        wish,
        turn,
    } = .start,
    /// Whether what comes next is what they ask for.
    door: enum { shut, ajar, open } = .open,
    article: enum { none, one, the } = .none,
    shapeless: bool = false,
    whole: bool = false,
    negated: bool = false,
    before: Word = .end,
    /// What was read that they may ask for: the next words decide.
    found: enum {
        nothing,
        /// "a character".
        thing,
        /// "model", "sculpt".
        verb,
        /// "a 3D", and its name is still to come.
        solid,
        /// "a 3D dragon", "a dragon in 3D".
        solid_thing,
    } = .nothing,
    asked: bool = false,

    /// The words of `chunk`, which stood between two spaces, and the stop after
    /// them. False when the message asks for no model, whatever else it says.
    fn read(self: *Reader, chunk: []const u8) bool {
        const quotes = "()[]{}\"'`*_";
        const stops = ".,;:!?";
        const inner = std.mem.trim(u8, std.mem.trimStart(u8, chunk, quotes ++ "@"), quotes ++ stops);
        if (endsWithAny(inner, &model_files)) return false;
        if (endsWithAny(inner, &picture_files)) {
            self.take(.picture);
        } else if (std.mem.findAny(u8, inner, "/\\") != null) {
            self.take(.other);
        } else {
            // "low-poly", "3D-model".
            var parts = std.mem.tokenizeScalar(u8, inner, '-');
            while (parts.next()) |part| {
                const word = wordOf(part);
                if (word == .has) return false;
                const is_wish = self.before == .would and std.ascii.eqlIgnoreCase(part, "like");
                self.take(if (is_wish) .wish else word);
            }
        }
        const stop = chunk[std.mem.trimEnd(u8, chunk, quotes ++ stops).len..];
        if (std.mem.findAny(u8, stop, ".;:!?") != null) {
            self.take(.end);
        } else if (std.mem.findScalar(u8, stop, ',') != null) {
            self.take(.also);
        }
        return true;
    }

    fn take(self: *Reader, word: Word) void {
        defer self.before = word;
        self.decide(word);
        // "in the hall" is where, "in 3D" is what.
        if (self.before == .in and word != .solid) self.door = .shut;
        if (self.door == .ajar) self.door = if (word == .one or word == .solid) .open else .shut;
        switch (word) {
            .ask => self.begin(.ask, .open),
            .wish => self.begin(.wish, .open),
            .turn => self.begin(.turn, .shut),
            .into => self.door = if (self.asking == .turn or self.asking == .ask) .ajar else .shut,
            .to => self.door = if (self.asking == .turn or (self.asking != .nothing and self.picture)) .ajar else .shut,
            .one => {
                if (self.asking == .start and self.article != .none) self.asking = .nothing;
                self.article = .one;
                self.shapeless = false;
            },
            .the => {
                if (self.asking == .start) self.asking = .nothing;
                self.article = .the;
            },
            .thing, .things, .model => self.name(word),
            .sculpt => if (!self.negated) {
                self.found = .verb;
            },
            .solid => {
                if (self.isAskedFor() and !self.whole) {
                    if (self.solidIsIt()) self.found = .solid_thing else if (self.article != .the) self.found = .solid;
                }
                if (self.article == .none) self.article = .one;
            },
            .object => if (self.before == .solid) self.name(.thing),
            .of => if (self.before != .many) {
                self.door = .shut;
            },
            .place => self.door = .shut,
            .also => if (self.asking == .ask or self.asking == .wish) {
                self.door = .open;
            },
            .clause => self.asking = .nothing,
            .not => {
                self.negated = true;
                self.asking = .nothing;
            },
            .shapeless => self.shapeless = true,
            .whole => self.whole = true,
            .other => if (self.asking == .start and self.article == .none) {
                self.asking = .nothing;
            },
            .end => {
                const next: Reader = .{ .picture = self.picture, .asked = self.asked };
                self.* = next;
            },
            .would, .many, .picture, .in, .filler, .has => {},
        }
    }

    /// Whether what was read before `word` is asked for, now that `word` comes.
    fn decide(self: *Reader, word: Word) void {
        const stands = switch (self.found) {
            .nothing, .solid => false,
            .thing, .solid_thing => self.letsItBe(word),
            .verb => word == .one or word == .the or word == .picture or word == .filler,
        };
        if (stands) self.asked = true;
        // "a 3D racing game" is no thing until its last word.
        const goes_on = word == .other and (self.found == .solid or self.found == .solid_thing);
        self.found = if (goes_on) .solid_thing else .nothing;
    }

    fn begin(self: *Reader, asking: @FieldType(Reader, "asking"), door: @FieldType(Reader, "door")) void {
        if (self.negated) return;
        self.asking = asking;
        self.door = door;
        self.article = .none;
        self.shapeless = false;
        self.whole = false;
    }

    /// The name of a thing, or "model" as what somebody shall do.
    fn name(self: *Reader, word: Word) void {
        const is_new = switch (self.article) {
            .one => !self.shapeless,
            .none => word == .things and self.asking != .start,
            .the => false,
        };
        if (is_new and self.isAskedFor()) {
            self.found = .thing;
        } else if (word == .model and self.article == .none and !self.negated) switch (self.before) {
            .end, .also, .filler, .to => self.found = .verb,
            else => {},
        };
    }

    fn isAskedFor(self: *const Reader) bool {
        return self.asking != .nothing and self.door == .open;
    }

    /// Whether "3D" is what they want a thing to be, whose name may follow or not:
    /// "a dragon in 3D", "turn my drawing into 3D", "make fox.png 3D".
    fn solidIsIt(self: *const Reader) bool {
        if (self.picture) return true;
        return switch (self.before) {
            .in, .into, .to => self.article == .one or (self.article == .the and self.asking != .ask),
            else => false,
        };
    }

    /// Whether a thing stays what it is before `word`: "a character for", never "a
    /// character select screen" or "a character falls".
    fn letsItBe(self: *const Reader, word: Word) bool {
        return switch (word) {
            .end, .of, .picture, .filler => true,
            .in, .into, .to, .place, .also, .clause => self.asking != .start,
            else => false,
        };
    }
};

fn wordOf(text: []const u8) Word {
    for (&words) |*row| {
        var each = std.mem.tokenizeScalar(u8, row[1], ' ');
        while (each.next()) |word| if (std.ascii.eqlIgnoreCase(word, text)) return row[0];
    }
    return .other;
}

fn namesPicture(text: []const u8) bool {
    for (picture_files) |ending| if (std.ascii.findIgnoreCase(text, ending) != null) return true;
    return false;
}

fn endsWithAny(text: []const u8, endings: []const []const u8) bool {
    for (endings) |ending| if (std.ascii.endsWithIgnoreCase(text, ending)) return true;
    return false;
}

test {
    _ = @import("tip_words_tests.zig");
}
