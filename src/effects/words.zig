//! **A sentence into an effect** (docs/EFFECTS.md -> "Making one"): what a
//! sentence, read by `sentence.zig`, wants different in the ready effect it
//! speaks of: the colour, the size, how fast, how strong, how long, what it
//! goes without and what it has besides.
//!
//! Nothing here guesses. A word it has no use for is handed back (`unused`),
//! so whoever asked knows what is left to do in the file, and the strip of
//! pictures shows what came of the rest.
const std = @import("std");
const definition_mod = @import("definition.zig");
const format = @import("format.zig");
const settings_mod = @import("settings.zig");
const ready_mod = @import("ready.zig");
const curve = @import("curve.zig");
const compile_mod = @import("compile.zig");
const manner_mod = @import("manner.zig");
const params = @import("params.zig");
const played = @import("played.zig");
const sentence_mod = @import("sentence.zig");
const tables = @import("word_tables.zig");

const Allocator = std.mem.Allocator;
const Definition = definition_mod.Definition;
const Color = curve.Color;
const Word = sentence_mod.Word;
const Manner = manner_mod.Manner;
const Home = manner_mod.Home;
const bend = manner_mod.bend;
const isAny = sentence_mod.isAny;
const isOneOf = sentence_mod.isOneOf;
const isHow = sentence_mod.isHow;
const amountOf = sentence_mod.amountOf;
const extraOf = sentence_mod.extraOf;

pub const Heard = sentence_mod.Heard;
pub const read = sentence_mod.read;

const Applying = struct {
    arena: Allocator,
    made: *Definition,
    words: []Word,
    /// What the effect is called.
    own: ready_mod.Words,
    changes: std.ArrayList([]const u8) = .empty,
    /// The parts that were asked for in a colour of their own.
    painted: std.ArrayList([]const u8) = .empty,
    /// Whether all of it was given a colour.
    colored: bool = false,
    /// The colour of the first thing it is made of.
    made_of: ?Color = null,

    fn say(self: *Applying, comptime text: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.changes.append(self.arena, try std.fmt.allocPrint(self.arena, text, args));
    }

    fn isName(self: *const Applying, word: []const u8) bool {
        return isNameOf(&self.own, word);
    }

    /// Whether the effect has a part that `word` means.
    fn hasPart(self: *const Applying, word: []const u8) bool {
        return hasOne(self.made, word);
    }

    /// Whether an effect that the particles of `definition` play has one: a
    /// meteor's blast has the shockwave, a firework's stars the glitter.
    /// `depth` others led there.
    fn isPlayed(self: *const Applying, definition: *const Definition, word: []const u8, depth: u32) error{OutOfMemory}!bool {
        if (depth == played.most_deep) return false;
        var others: played.Names = .of(definition);
        while (others.next()) |name| {
            const other = try readyOne(self.arena, name) orelse continue;
            if (hasOne(other, word) or try self.isPlayed(other, word, depth + 1)) return true;
        }
        return false;
    }

    /// Bend every part that `word` means. One that is given a colour keeps it,
    /// whatever colour the rest gets, here or in a game.
    fn bendParts(self: *Applying, word: []const u8, manner: *const Manner) error{OutOfMemory}!void {
        const before = self.painted.items.len;
        inline for (definition_mod.part_lists) |list| {
            for (@field(self.made, list)) |*part| {
                if (!isCalled(list, part, word)) continue;
                bend(@TypeOf(part.*), part, manner);
                if (manner.color != null) try self.painted.append(self.arena, part.name.slice());
            }
        }
        const painted = self.painted.items[before..];
        for (self.made.settings) |*setting| {
            if (setting.color == null) continue;
            var others: std.ArrayList(definition_mod.Path) = .empty;
            for (setting.drives) |path| if (!isAmong(painted, std.mem.sliceTo(path.slice(), '.'))) try others.append(self.arena, path);
            if (others.items.len == setting.drives.len) continue;
            // Smoke is all that has a plume's colour, and gives it to the plume.
            if (others.items.len > 0) setting.drives = others.items else setting.color = manner.color;
        }
    }

    /// Whether a word is left that says what colour all of it is.
    fn saysColor(self: *const Applying) bool {
        for (self.words) |*word| if (word.role == .is and word.color != null and word.isOpen()) return true;
        return false;
    }

    /// Whether word `index` is what all of it is made of: "a fire portal", "a
    /// shield of lightning", "a slash of fire and green lightning".
    fn isStuff(self: *const Applying, index: usize) bool {
        if (self.words[index].role == .is) return true;
        var at = index;
        while (at > 1 and self.words[at].role == .has) {
            at -= 1;
            while (at > 1 and isHow(&self.words[at])) at -= 1;
            const link = self.words[at].text;
            at -= 1;
            if (std.mem.eql(u8, link, "of")) return self.isName(self.words[at].text);
            if (!std.mem.eql(u8, link, "and")) return false;
        }
        return false;
    }

    /// The setting that is its main colour.
    fn mainSetting(self: *const Applying) ?*const definition_mod.Setting {
        for (self.made.settings) |*setting| if (setting.color != null) return setting;
        return null;
    }

    /// Whether it gives light of its own.
    fn isBright(self: *const Applying) bool {
        return manner_mod.shines(self.made, self.mainSetting() orelse return false);
    }

    fn isGrey(self: *const Applying) bool {
        const setting = self.mainSetting() orelse return true;
        const color = setting.color.?;
        const high = @max(color[0], @max(color[1], color[2]));
        const low = @min(color[0], @min(color[1], color[2]));
        return high - low < 0.2 * @max(high, 1e-3);
    }

    /// What the effect is called says nothing new, and neither does what only
    /// hints at it, unless it says how much of it: "heavy rain".
    fn names(self: *Applying) void {
        for (self.words, 0..) |*word, index| {
            // "no" before the effect's own name has nothing to take away.
            if (word.role == .without) continue;
            const hint = word.role == .is and amountOf(word.text) == null and isAny(self.own.hints, word.text);
            if (!hint and !self.isName(word.text)) continue;
            word.used = true;
            // "kicked up by a heavy landing" speaks of the effect itself.
            var at = index;
            while (at > 0 and word.role == .place) {
                at -= 1;
                const before = &self.words[at];
                if (before.role != .place or amountOf(before.text) == null) break;
                before.role = .has;
            }
        }
    }

    /// Whether word `index` is "light" as in "light rain" and "a light blue
    /// smoke": how much of it, or how pale, and no lamp.
    fn isLightly(self: *const Applying, index: usize) bool {
        if (!sentence_mod.isSame("light", self.words[index].text) or index + 1 == self.words.len) return false;
        const next = &self.words[index + 1];
        if (next.before != .space) return false;
        return next.color != null or self.isName(next.text) or self.hasPart(next.text) or extraOf(next.text) != null;
    }

    /// Whether word `index` says how the effect itself is: "a red and smoky
    /// explosion". What stands before it is no matter of the smoke then.
    fn isSaidOfAll(self: *const Applying, index: usize) bool {
        for (self.words[index + 1 ..]) |*word| {
            if (word.before != .space) return false;
            if (!isHow(word)) return self.isName(word.text);
        }
        return false;
    }

    /// Take the words right before `index` that say how the thing there is.
    fn mannerBefore(self: *Applying, index: usize) Manner {
        var manner: Manner = .{};
        if (self.isSaidOfAll(index)) return manner;
        var at = index;
        while (at > 0) {
            at -= 1;
            const word = &self.words[at];
            // (The word before "blue" in "navy blue" has its colour.)
            if (isOneOf(tables.fillers, word.text) or word.same_color) continue;
            if (word.used or word.role != self.words[index].role) break;
            if (isAny(tables.upwards, word.text)) {
                manner.way = 1;
            } else if (isAny(tables.downwards, word.text)) {
                manner.way = -1;
            } else if (isAny(tables.darker, word.text)) {
                manner.shade = 0.35;
            } else if (word.color != null and manner.color != null) {
                // One colour is all that a part takes.
                word.left = true;
                continue;
            } else if (!self.takes(at, &manner)) break;
            word.used = true;
        }
        return manner;
    }

    /// Nothing can be made of how the thing at `index` is asked to be.
    fn leaveBefore(self: *Applying, index: usize) void {
        if (self.isSaidOfAll(index)) return;
        var at = index;
        while (at > 0) {
            at -= 1;
            const word = &self.words[at];
            if (isOneOf(tables.fillers, word.text)) continue;
            if (word.used or word.role != self.words[index].role or !isHow(word)) return;
            word.left = true;
        }
    }

    /// Whether word `at` says how something is; what it says goes in `manner`.
    fn takes(self: *Applying, at: usize, manner: *Manner) bool {
        const word = &self.words[at];
        if (word.color) |color| {
            manner.color = shaded(self.words[0..at], color);
            return true;
        }
        var amount = amountOf(word.text) orelse return false;
        if (at + 1 < self.words.len and self.words[at + 1].before == .space) {
            const next = &self.words[at + 1];
            // "more violent" and "less bright" are one amount, "light blue"
            // is a colour.
            if (isOneOf(tables.stressed ++ " " ++ tables.reversed, word.text) and amountOf(next.text) != null) return false;
            if (isAny(tables.paler, word.text) and next.color != null) return false;
        }
        if (at > 0 and self.words[at - 1].isOpen()) {
            const before = &self.words[at - 1];
            if (isOneOf(tables.reversed, before.text)) amount.factor = 1 / amount.factor;
            if (isOneOf(tables.stressed ++ " " ++ tables.reversed, before.text)) before.used = true;
        }
        switch (amount.of) {
            .size => manner.size *= amount.factor,
            .speed => manner.speed *= amount.factor,
            .strength => manner.strength *= amount.factor,
        }
        return true;
    }

    /// Whether what word `index` says goes with a word nothing here knows:
    /// "with a blue core".
    fn isAnothers(self: *const Applying, index: usize) bool {
        if (self.words[index].role != .has or !isHow(&self.words[index])) return false;
        var at = index + 1;
        while (at < self.words.len and self.words[at].before == .space and (isHow(&self.words[at]) or isOneOf("of the", self.words[at].text))) at += 1;
        if (at == self.words.len) return false;
        const next = &self.words[at];
        return next.before == .space and !next.used and next.role == .has and next.number == null and
            !isAny(tables.shapes, next.text) and !isAny(self.own.hints, next.text);
    }

    /// The colour that comes next from word `from` on, if nothing else does.
    fn colorAt(self: *const Applying, from: usize) ?usize {
        var at = from;
        while (at < self.words.len and self.words[at].color == null) at += 1;
        if (at == self.words.len) return null;
        for (self.words[from..at]) |*word| if (!isOneOf("a an the", word.text) and !sentence_mod.isShade(word.text)) return null;
        return at;
    }

    /// Whether word `index` was used, or the colour that it says with the words
    /// before it.
    fn isUsed(self: *const Applying, index: usize) bool {
        var at = index;
        while (self.words[at].same_color) at -= 1;
        return self.words[at].used;
    }

    /// The words nothing was made of, and what came after the last that was
    /// looked at.
    fn leftOver(self: *const Applying, rest: []const u8) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.words, 0..) |*word, index| {
            if (self.isUsed(index)) continue;
            // An occasion is the game's to choose; "after 3 seconds" is not.
            const timed = word.number != null or (index > 0 and self.words[index - 1].number != null);
            if (word.role == .occasion and !timed and !word.left) continue;
            // Nothing took it, and the effect is like that already.
            const own = word.role == .is or word.role == .has;
            if (own and !word.left and amountOf(word.text) == null and isAny(self.own.hints, word.text)) continue;
            if (out.items.len > 0) try out.append(self.arena, ' ');
            try out.appendSlice(self.arena, word.text);
        }
        if (rest.len == 0) return out.items;
        var end = @min(rest.len, 200);
        while (end > 0 and !std.unicode.utf8ValidateSlice(rest[0..end])) end -= 1;
        try out.print(self.arena, "{s}{s}{s}", .{ if (out.items.len > 0) " " else "", rest[0..end], if (end < rest.len) "…" else "" });
        return out.items;
    }
};

/// The ready effect called `name`, read anew.
fn readyOne(arena: Allocator, name: []const u8) error{OutOfMemory}!?*Definition {
    const source = ready_mod.find(name) orelse return null;
    var why: format.Diag = .{};
    return format.parse(arena, source.text, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEffect => return null,
    };
}

/// Whether an effect that is called `own` is called `word`.
fn isNameOf(own: *const ready_mod.Words, word: []const u8) bool {
    return isAny(own.names, word) or isAny(own.loose, word) or isAny(own.stuff, word);
}

fn isAmong(names: []const []const u8, name: []const u8) bool {
    for (names) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

/// `color` as the word before it wants it: "dark red", "pale blue".
fn shaded(before: []Word, color: Color) Color {
    if (before.len == 0) return color;
    const word = &before[before.len - 1];
    const toward: Color, const share: f32 = if (isAny(tables.darker, word.text)) .{ .{ 0, 0, 0, 1 }, 0.6 } else if (isAny(tables.paler, word.text)) .{ curve.white, 0.45 } else if (isAny(tables.brighter, word.text)) .{ curve.white, 0.12 } else return color;
    word.used = true;
    var out = color;
    for (out[0..3], toward[0..3]) |*lane, end| lane.* += (end - lane.*) * share;
    // One that can be written down, here and in the file.
    return curve.nearestHex(out);
}

/// Change `made`, a copy of the effect called `like`, to what was heard; what
/// was changed, one short sentence each.
pub fn apply(arena: Allocator, made: *Definition, heard: *Heard, like: []const u8) error{OutOfMemory}![]const []const u8 {
    var self: Applying = .{
        .arena = arena,
        .made = made,
        .words = heard.words,
        .own = if (ready_mod.find(like)) |one| one.words else .{ .names = like },
    };
    self.names();
    try takeAway(&self);
    try multiply(&self);
    try castShadows(&self);
    try turnInTime(&self);
    try addBesides(&self);
    try whole(&self);
    try howLong(&self);
    heard.unused = try self.leftOver(heard.rest);
    return self.changes.items;
}

/// "no smoke", "without light", "silent".
fn takeAway(self: *Applying) error{OutOfMemory}!void {
    for (self.words) |*word| {
        const mute = word.isOpen() and isAny("silent soundless mute quiet", word.text);
        if (word.role != .without and !mute) continue;
        const what: []const u8 = if (mute) "sound" else word.text;
        var count: usize = 0;
        inline for (definition_mod.part_lists) |list| {
            const parts = &@field(self.made, list);
            var left: usize = 0;
            for (parts.*) |part| {
                if (isCalled(list, &part, what)) {
                    count += 1;
                    continue;
                }
                parts.*[left] = part;
                left += 1;
            }
            parts.* = parts.*[0..left];
        }
        // What its particles play keeps it: that is another file.
        if (!word.used and try self.isPlayed(self.made, what, 0)) {
            word.left = true;
            if (count > 0) try self.say("no {s} of its own", .{what});
            continue;
        }
        if (count == 0) {
            // It never had any: what was asked for is so.
            word.used = word.used or extraOf(what) != null or sentence_mod.isKind(what);
            continue;
        }
        word.used = true;
        try self.say("no {s}", .{what});
    }
    // "without bright sparks": how they were goes with them.
    var index = self.words.len -| 1;
    while (index > 0) : (index -= 1) {
        const word = &self.words[index - 1];
        const next = &self.words[index];
        if (word.role == .without and next.role == .without and next.used and isHow(word)) word.used = true;
    }
    try tidy(self.arena, self.made);
}

/// Whether `definition` has a part that `word` means.
fn hasOne(definition: *const Definition, word: []const u8) bool {
    inline for (definition_mod.part_lists) |list| {
        for (@field(definition, list)) |*part| if (isCalled(list, part, word)) return true;
    }
    return false;
}

/// Whether `part`, one of `list`, is what `word` means.
fn isCalled(comptime list: []const u8, part: anytype, word: []const u8) bool {
    if (std.mem.eql(u8, list, "lights") and isAny("light glow lighting", word)) return true;
    if (std.mem.eql(u8, list, "sounds") and isAny("sound noise audio", word)) return true;
    if (std.mem.eql(u8, list, "shakes") and isAny("shake shaking tremble rumble quake", word)) return true;
    if (std.mem.eql(u8, list, "decals") and isAny("mark stain scorch crater decal", word)) return true;
    if (std.mem.eql(u8, list, "screens") and isAny("flash blur screen", word)) return true;
    const name = part.name.slice();
    if (isWordOf(name, word)) return true;
    const extra = extraOf(word) orelse return false;
    // The ring round a portal is there all the time, and no wave.
    if (@TypeOf(part.*) == definition_mod.Emitter) if (extra.bursts and part.rate > 0) return false;
    var each = std.mem.tokenizeScalar(u8, extra.words, ' ');
    while (each.next()) |one| if (isWordOf(name, one)) return true;
    return false;
}

/// Whether `word` is one of the words of the part's name `back_sparks`.
fn isWordOf(name: []const u8, word: []const u8) bool {
    var each = std.mem.tokenizeAny(u8, name, "_-");
    while (each.next()) |one| if (sentence_mod.isSame(one, word)) return true;
    return false;
}

/// Drop what named a part that is gone: a setting's field, an emitter that
/// came from it, a fluid's stand-in.
fn tidy(arena: Allocator, made: *Definition) error{OutOfMemory}!void {
    var again = true;
    while (again) {
        again = false;
        var left: usize = 0;
        for (made.emitters) |emitter| {
            if (emitter.parent) |*parent| if (settings_mod.emitterNamed(made, parent.emitter.slice()) == null) {
                again = true;
                continue;
            };
            made.emitters[left] = emitter;
            left += 1;
        }
        made.emitters = made.emitters[0..left];
    }
    for (made.fluids) |*fluid| {
        if (fluid.instead.len > 0 and settings_mod.emitterNamed(made, fluid.instead.slice()) == null) fluid.instead = .{};
    }
    var kept: usize = 0;
    for (made.settings) |*setting| {
        var drives: std.ArrayList(definition_mod.Path) = .empty;
        for (setting.drives) |path| {
            if (settings_mod.find(made, path.slice())) |_| try drives.append(arena, path) else |_| {}
        }
        setting.drives = drives.items;
        if (setting.drives.len == 0 and !settings_mod.handsOn(made)) continue;
        made.settings[kept] = setting.*;
        kept += 1;
    }
    made.settings = made.settings[0..kept];
}

/// "3 times faster", "twice as big", "half the smoke".
fn multiply(self: *Applying) error{OutOfMemory}!void {
    for (self.words, 0..) |*word, index| {
        const times = word.number orelse continue;
        if (word.used or word.role == .without or word.role == .occasion or !(times > 0)) continue;
        var from = index + 1;
        if (!isOneOf("half double twice triple thrice", word.text)) {
            if (from == self.words.len or !isOneOf("times x", self.words[from].text)) continue;
            from += 1;
        }
        const at = sentence_mod.passed(self.words, from, "as the a its of many much more");
        const what: []const u8 = if (at < self.words.len) self.words[at].text else if (from > index + 1 and std.mem.eql(u8, self.words[from - 1].text, "x")) "size" else "";
        // "half a second" is a time.
        if (isAny(seconds, what)) continue;
        const more: f32 = if (isOneOf("slow slower small smaller weak weaker dim dimmer", what)) 1 / times else times;
        if (isOneOf("speed fast faster quick quicker slow slower", what)) {
            self.made.speed = std.math.clamp(self.made.speed * more, 0.01, 32);
            try self.say("{d} times as fast", .{tidied(more)});
        } else if (isOneOf("size big bigger large larger tall taller high higher wide wider small smaller", what)) {
            self.made.size = std.math.clamp(self.made.size * more, 0.001, 1000);
            try self.say("{d} times as large", .{tidied(more)});
        } else if (isOneOf("strong stronger bright brighter intense dense weak weaker dim dimmer", what)) {
            try stronger(self, more);
        } else if (what.len > 0 and self.hasPart(what)) {
            try self.bendParts(what, &.{ .strength = more });
            try self.say("{d} times the {s}", .{ tidied(more), what });
        } else {
            // "that repeats 3 times" is nothing a file says.
            for (self.words[index..from]) |*one| one.left = true;
            continue;
        }
        for (self.words[index..@min(at + 1, self.words.len)]) |*one| one.used = true;
    }
}

/// "that casts shadows": its lights do.
fn castShadows(self: *Applying) error{OutOfMemory}!void {
    for (self.words, 0..) |*word, index| {
        const thrown = index > 0 and isAny("cast throw", self.words[index - 1].text);
        if (word.role != .has and word.role != .without) continue;
        if (!std.mem.eql(u8, word.text, "shadows") and !(thrown and std.mem.eql(u8, word.text, "shadow"))) continue;
        if (self.made.lights.len == 0) {
            word.used = word.role == .without;
            word.left = !word.used;
            continue;
        }
        for (self.made.lights) |*light| light.shadows = word.role == .has;
        word.used = true;
        if (thrown) self.words[index - 1].used = true;
        try self.say("its light casts {s}", .{if (word.role == .has) "shadows" else "no shadows"});
    }
}

/// "from blue to red": what comes is born in the one and grows old in the
/// other.
fn turnInTime(self: *Applying) error{OutOfMemory}!void {
    for (self.words, 0..) |*word, index| {
        if (!std.mem.eql(u8, word.text, "from")) continue;
        const born = self.colorAt(index + 1) orelse continue;
        var to = born + 1;
        while (to < self.words.len and self.words[to].same_color) to += 1;
        if (to == self.words.len or !isOneOf("to into", self.words[to].text)) continue;
        const dies = self.colorAt(to + 1) orelse continue;
        const first = shaded(self.words[0..born], self.words[born].color.?);
        const second = shaded(self.words[0..dies], self.words[dies].color.?);
        self.words[born].used = try recolored(self, first, null) > 0;
        if (index > 0 and isAny("fade turn change shift run", self.words[index - 1].text)) self.words[index - 1].used = true;
        const count = manner_mod.turnOver(self.made, first, second);
        self.words[dies].used = count > 0;
        self.words[dies].left = count == 0;
        var buffer: [9]u8 = undefined;
        if (count > 0) try self.say("then {s}", .{curve.hexOf(second, &buffer) orelse "the other"});
        return;
    }
}

/// "with sparks", "with thick black smoke": a part it has is made so, one it
/// has not comes from another ready effect.
fn addBesides(self: *Applying) error{OutOfMemory}!void {
    const host: manner_mod.Host = try .of(self.arena, self.made);
    for (self.words, 0..) |*word, index| {
        if (word.used or word.left or word.role == .without or word.role == .occasion or self.isLightly(index)) continue;
        // (Confetti has a part called `blue`, and "blue confetti" is blue.)
        if (sentence_mod.isColorName(word.text)) continue;
        if (self.hasPart(word.text)) {
            word.used = true;
            var manner = self.mannerBefore(index);
            try madeOf(self, index, &manner);
            if (manner.isPlain()) continue;
            try self.bendParts(word.text, &manner);
            try self.say("its {s} as asked", .{word.text});
            continue;
        }
        // What the place has is not the effect's: "rain on a campfire".
        if (word.role == .place) continue;
        if (try self.isPlayed(self.made, word.text, 0)) {
            word.used = true;
            self.leaveBefore(index);
            continue;
        }
        const row = extraOf(word.text) orelse continue;
        const from = if (row.soon.len > 0 and !self.made.loop and self.made.length <= 1) row.soon else row.from;
        const donor = try readyOne(self.arena, from) orelse continue;
        const home: Home = try .of(self.arena, self.made, &host, donor, row.parts);
        if (home.isLost()) continue;
        word.used = true;
        var manner = self.mannerBefore(index);
        const said = manner.color != null;
        try madeOf(self, index, &manner);
        // Fire and lightning that it has besides stay what they are: white
        // flames in a pale hit are none, and blue arcs are seen in a fireball.
        if (manner.color == null and !self.isStuff(index)) manner.color = curve.parseHex(row.color);
        // The colour of fire is no news to flames, of whatever orange they are.
        const its_own = curve.parseHex(row.color);
        const asked = manner.color orelse self.made_of;
        const natural = !said and its_own != null and asked != null and std.mem.eql(f32, &asked.?, &its_own.?);
        var taken: usize = 0;
        inline for (definition_mod.part_lists) |list| {
            const Part = @typeInfo(@FieldType(Definition, list)).pointer.child;
            var parts: std.ArrayList(Part) = .empty;
            try parts.appendSlice(self.arena, @field(self.made, list));
            for (@field(home.lent, list)) |*part| {
                if (parts.items.len == definition_mod.max_parts) break;
                var one = part.*;
                home.fit(Part, &one);
                const has_it = natural and manner_mod.hasColor(Part, &one, its_own.?);
                if (manner.color != null) {
                    try self.painted.append(self.arena, part.name.slice());
                } else if (!manner_mod.isLit(Part, part) or self.saysColor()) {
                    // (Dust at the foot of a blue portal is dust.)
                    try home.color(self.arena, Part, &one, has_it);
                }
                var its = manner;
                if (has_it) its.color = null;
                bend(Part, &one, &its);
                try parts.append(self.arena, one);
                taken += 1;
            }
            @field(self.made, list) = parts.items;
        }
        if (taken > 0) try self.say("{s} from `{s}`", .{ word.text, from });
    }
}

/// "A fire portal" is as orange as fire and "a shield of green lightning" is
/// green, unless they say another colour or have nearly that one as they are.
/// The lightning in "a slash of fire and lightning" keeps its own.
fn madeOf(self: *Applying, index: usize, manner: *Manner) error{OutOfMemory}!void {
    const row = extraOf(self.words[index].text) orelse return;
    const own = curve.parseHex(row.color) orelse return;
    if (!self.isStuff(index)) return;
    if (self.made_of) |first| {
        if (manner.color == null and !curve.isShadeOf(first, own)) manner.color = own;
        return;
    }
    if (self.colored or self.saysColor()) return;
    const color = manner.color orelse own;
    self.made_of = color;
    if (self.mainSetting()) |setting| if (curve.isShadeOf(setting.color.?, color)) return;
    _ = try recolored(self, color, null);
}

/// What is left says how all of it is.
fn whole(self: *Applying) error{OutOfMemory}!void {
    var manner: Manner = .{};
    // The words of its colour, and of the second a file may have.
    var asked: [2]?usize = .{ null, null };
    var colors: [2]?Color = .{ null, null };
    for (self.words, 0..) |*word, index| {
        if (!word.isOpen()) continue;
        if (self.isAnothers(index)) {
            word.left = true;
        } else if (word.color) |color| {
            const place: usize = if (asked[0] == null) 0 else if (asked[1] == null) 1 else continue;
            asked[place] = index;
            const black = sentence_mod.isBlack(color) and word.text[0] != '#';
            colors[place] = if (black and self.isBright()) curve.parseHex(tables.black_light).? else shaded(self.words[0..index], color);
        } else word.used = self.takes(index, &manner);
    }
    for (self.words) |*word| {
        // Alone it is a colour of its own: the shade of a grey one, violet
        // on what has a colour.
        if (!word.isOpen() or asked[0] != null or !std.mem.eql(u8, word.text, "dark")) continue;
        word.used = true;
        colors[0] = curve.parseHex(if (self.isGrey()) "#27272b" else "#6a3ab8").?;
        break;
    }
    if (colors[0]) |color| {
        const taken = try recolored(self, color, colors[1]);
        for (asked, 0..) |word, place| if (word) |index| {
            self.words[index].used = place < taken;
        };
    }
    if (manner.size != 1) {
        self.made.size = std.math.clamp(self.made.size * manner.size, 0.001, 1000);
        try self.say("{d} times as large", .{tidied(manner.size)});
    }
    if (manner.speed != 1) {
        self.made.speed = std.math.clamp(self.made.speed * manner.speed, 0.01, 32);
        try self.say("{d} times as fast", .{tidied(manner.speed)});
    }
    if (manner.strength != 1) try stronger(self, manner.strength);
}

/// The words for seconds, and for sixty of them.
const seconds = "s sec secs second seconds";
const minutes = "min mins minute minutes";

/// "for 3 seconds", "once", "endless", "never stops".
fn howLong(self: *Applying) error{OutOfMemory}!void {
    for (self.words, 0..) |*word, index| {
        if (word.used or word.left or word.role == .occasion) continue;
        const gone = word.role == .without;
        const endless = isAny(tables.forever, word.text);
        if (if (gone) isOneOf("stop stops stopping end ends ending", word.text) else endless) {
            word.used = true;
            if (self.made.loop) continue;
            self.made.loop = true;
            try self.say("it goes on until it is stopped", .{});
        } else if (if (gone) endless else isAny(tables.once, word.text)) {
            word.used = true;
            if (!self.made.loop) continue;
            self.made.loop = false;
            self.made.warm = 0;
            try self.say("it ends by itself after {d} s", .{tidied(self.made.length / self.made.speed)});
        } else if (!gone and (isOneOf(seconds, word.text) or isOneOf(minutes, word.text))) {
            // "3 seconds", "half a second", "one second" and "for a second",
            // but not "a second explosion".
            var at = index;
            var one_of_them = false;
            while (at > 0 and isOneOf("a one", self.words[at - 1].text)) : (at -= 1) {
                one_of_them = one_of_them or std.mem.eql(u8, self.words[at - 1].text, "one");
            }
            const number = if (at > 0) self.words[at - 1].number else null;
            if (number == null and !one_of_them) {
                if (at == index or at == 0 or !isOneOf("for in over within last lasts lasting", self.words[at - 1].text)) continue;
            }
            const start = if (number != null) at - 1 else at;
            if (start > 0 and isOneOf("every each per", self.words[start - 1].text)) {
                // Nothing in a file comes back every so often by itself.
                for (self.words[start - 1 .. index + 1]) |*one| one.left = true;
                continue;
            }
            const asked = (number orelse 1) * @as(f32, if (isOneOf(minutes, word.text)) 60 else 1);
            if (!(asked > 0)) continue;
            for (self.words[start .. index + 1]) |*one| one.used = true;
            try lastFor(self, std.math.clamp(asked, 0.05, 600));
        }
    }
}

/// What goes on does so for `length` seconds, and then dies down. What ends by
/// itself is seen for that long: it is as much faster, or slower.
fn lastFor(self: *Applying, length: f32) error{OutOfMemory}!void {
    const made = self.made;
    if (made.loop) {
        made.loop = false;
        made.warm = 0;
        made.length = std.math.clamp(length * made.speed, 0.05, 600);
        return self.say("it goes on for {d} s", .{length});
    }
    made.speed = std.math.clamp(try seenFor(self.arena, made) / length, 0.01, 32);
    try self.say("it lasts {d} s", .{length});
}

/// Seconds of its own time until nothing of `definition` moves any more.
fn seenFor(arena: Allocator, definition: *Definition) error{OutOfMemory}!f32 {
    const compiled = try compile_mod.compile(arena, definition);
    return @as(f32, @floatFromInt(compiled.length + compiled.moves)) / params.steps_per_second;
}

fn tidied(number: f32) f32 {
    return @round(number * 100) / 100;
}

/// The file's first colour setting, and its second, become these; how many of
/// the two were taken.
fn recolored(self: *Applying, first: Color, second: ?Color) error{OutOfMemory}!usize {
    self.colored = true;
    const wanted = [_]?Color{ first, second };
    var buffer: [9]u8 = undefined;
    var next: usize = 0;
    for (self.made.settings) |*setting| {
        if (setting.color == null or next == wanted.len) continue;
        const color = wanted[next] orelse break;
        const name = setting.name.slice();
        settings_mod.settle(self.made, name, .{ .color = color }) catch continue;
        next += 1;
        try self.say("{s} {s}", .{ name, curve.hexOf(setting.color.?, &buffer) orelse "set" });
    }
    if (next > 0) return next;
    // Rain, snow, confetti: the file names no colour of its own.
    const manner: Manner = .{ .color = first };
    inline for (definition_mod.part_lists) |list| {
        for (@field(self.made, list)) |*part| if (!isAmong(self.painted.items, part.name.slice())) bend(@TypeOf(part.*), part, &manner);
    }
    try self.say("all of it {s}", .{curve.hexOf(first, &buffer) orelse "of that colour"});
    return 1;
}

/// More or less of it: by the file's own setting for that, or by how many
/// particles come and how bright its lights are.
fn stronger(self: *Applying, factor: f32) error{OutOfMemory}!void {
    for ([_][]const u8{ "strength", "amount", "density" }) |name| {
        const index = settings_mod.indexOf(self.made, name) orelse continue;
        const own = self.made.settings[index].number orelse continue;
        settings_mod.settle(self.made, name, .{ .number = own * factor }) catch continue;
        try self.say("{s} times {d}", .{ name, tidied(factor) });
        return;
    }
    const manner: Manner = .{ .strength = factor };
    for (self.made.emitters) |*emitter| bend(definition_mod.Emitter, emitter, &manner);
    for (self.made.lights) |*light| bend(definition_mod.Light, light, &manner);
    try self.say("{d} times as much of it", .{tidied(factor)});
}

/// Settings given by name become the file's own. While a game plays, a number
/// too large is the largest there is; whoever writes a file is told.
pub fn settle(made: *Definition, set: []const settings_mod.Named, why: *format.Diag) format.Error!void {
    for (set) |*one| {
        const own = std.meta.stringToEnum(enum { size, speed, seed }, one.name);
        if (own) |which| {
            const number = if (one.value == .number) one.value.number else {
                why.set("`{s}` is a number", .{one.name});
                return error.InvalidEffect;
            };
            switch (which) {
                .size => made.size = try timesAsMuch(made.size, number, .{ 0.001, 1000 }, "size", why),
                .speed => made.speed = try timesAsMuch(made.speed, number, .{ 0.01, 32 }, "speed", why),
                .seed => {
                    why.set("`seed` is given when an effect is played, not kept in its file", .{});
                    return error.InvalidEffect;
                },
            }
            continue;
        }
        if (settings_mod.indexOf(made, one.name)) |index| if (one.value == .number) {
            const setting = &made.settings[index];
            const number = one.value.number;
            if (setting.number != null and !(number >= setting.least and number <= setting.most)) {
                why.set("`{s}` goes from {d} to {d}, not {d}", .{ one.name, setting.least, setting.most, number });
                return error.InvalidEffect;
            }
        };
        settings_mod.settle(made, one.name, one.value) catch |err| return settings_mod.explain(made, one.name, err, why);
    }
}

/// `own` times `number`, when that is a size or a speed a file can have.
fn timesAsMuch(own: f32, number: f32, limits: [2]f32, name: []const u8, why: *format.Diag) format.Error!f32 {
    const out = own * number;
    if (out >= limits[0] and out <= limits[1]) return out;
    why.set("`{s}` is how many times as much of it there is, 1 as it is; {d} makes {d}, and a file goes from {d} to {d}", .{ name, number, out, limits[0], limits[1] });
    return error.InvalidEffect;
}

/// A file name of the words that say most: "a small blue fire" is
/// `small_blue_fire`.
pub fn nameFor(arena: Allocator, sentence: []const u8, like: []const u8) error{OutOfMemory}![]const u8 {
    const own: ready_mod.Words = if (ready_mod.find(like)) |one| one.words else .{ .names = like };
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    // Whether more than a colour or a size stands there by now, and whether
    // what it is does.
    var says_what = false;
    var says_name = false;
    var each = std.mem.tokenizeAny(u8, try std.ascii.allocLowerString(arena, sentence), between_words);
    while (each.next()) |word| {
        if (isOneOf(tables.links, word) or isOneOf(tables.without, word) or isAnotherWith(word)) {
            // Not yet at the "and" of "a red and smoky explosion", nor at that
            // of "a fire and lightning portal".
            const goes_on = !says_name and std.mem.eql(u8, word, "and") and saysName(&own, each.rest());
            if (says_what and !goes_on) break;
            continue;
        }
        if (isOneOf(tables.silent, word) or isOneOf(tables.fillers, word) or isOneOf(tables.places, word)) continue;
        const plain = for (word) |byte| {
            if (!std.ascii.isAlphanumeric(byte)) break false;
        } else true;
        if (!plain or out.items.len + word.len + 1 > 31) continue;
        if (count > 0) try out.append(arena, '_');
        try out.appendSlice(arena, word);
        says_what = says_what or !sentence_mod.saysHow(word);
        says_name = says_name or isNameOf(&own, word);
        count += 1;
        if (count == 3) break;
    }
    if (count > 0) return out.items;
    return if (like.len > 0) std.fmt.allocPrint(arena, "my_{s}", .{std.fs.path.basenamePosix(like)}) else "effect";
}

/// Whether `text`, in small letters, says what an effect that is called `own`
/// is called.
fn saysName(own: *const ready_mod.Words, text: []const u8) bool {
    var each = std.mem.tokenizeAny(u8, text, between_words);
    while (each.next()) |word| if (isNameOf(own, word)) return true;
    return false;
}

const between_words = " \t\r\n,.;:!?\"'()-_/\\";

/// Whether `word` begins another way to say "with": "surrounded by".
fn isAnotherWith(word: []const u8) bool {
    for (&tables.phrases) |*phrase| {
        if (std.mem.eql(u8, phrase.means, "with") and std.mem.eql(u8, std.mem.sliceTo(phrase.said, ' '), word)) return true;
    }
    return false;
}

test {
    _ = @import("words_tests.zig");
}
