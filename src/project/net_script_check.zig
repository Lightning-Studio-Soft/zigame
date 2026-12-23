//! **What a script says about itself in a networked game**, read from its
//! words (`lua_words.zig`) and never run: what it changes on a player's own
//! machine by itself, what a handler takes from that machine without a look,
//! which fields of its own entity it writes, and which cues it names. What of
//! it is worth a word depends on the scene, so `net_check.zig` says it.
//!
//! **Read, not proved.** A script is judged by what stands in it: a callback
//! (`on_start`, `on_update`), an event's listener and an action's handler are
//! known to run where they run; a function of the script's own could be called
//! from anywhere, so what is in it is left alone. A condition that asks for the
//! host (`zigame.net.is_host()`, or a name that says so) keeps what is under it
//! to the host. One that asks whose machine this is (`zigame.net.local_slot()`,
//! a name the script gave such an answer, a function of its own that asks) is
//! somebody who knows what they do: nothing is said of what stands under it.
//! What is written to a thing is worth a word only when the script says which
//! thing it is (`zigame.world.find`, `find_by_tag`). A comment with `net-ok` on
//! a line, or right above it, says that the line is meant.
const std = @import("std");
const lua_words = @import("lua_words.zig");

const Allocator = std.mem.Allocator;
const Word = lua_words.Word;

/// The comment that says a line is meant.
pub const mark = "net-ok";
/// Of each kind, no more than this a script: the first ones say it.
const max_found: usize = 64;
/// Blocks in blocks; Lua itself takes 200.
const max_depth: usize = 200;
/// Names one handler gives what it was told.
const max_aliases: usize = 16;
/// Words read of one `{ … }` a script writes a component with.
const max_table: usize = 1024;
/// A handler inside this many blocks is read for what it does, no more: each
/// is read again for what it trusts.
const deepest_handler: usize = 4;
/// Words back from an answer of `zigame.net`'s to the name it is given.
const max_back: usize = 64;
/// Words of a function's name: `function M.shop.buy(`.
const max_path: usize = 16;

/// What a script knows a thing by: the name or the tag it asked for. Nothing
/// when it does not say, or gives one name to two things.
pub const Thing = struct {
    by: enum { nothing, name, tag } = .nothing,
    text: []const u8 = "",

    fn is(self: Thing, other: Thing) bool {
        return self.by == other.by and std.mem.eql(u8, self.text, other.text);
    }
};

/// Something a script does wherever it runs.
pub const Change = struct {
    line: u32,
    what: enum {
        /// `zigame.world.spawn`, `spawn_prefab`.
        makes,
        /// `:destroy()`, `zigame.world.destroy`.
        takes_away,
        /// `zigame.vars.set`, `add`.
        counts,
        /// `:set` on another entity.
        writes,
    },
    /// The variable, the component or the prefab, when it is written there.
    name: []const u8,
    /// Whose it is: what is taken away or written to.
    of: Thing = .{},
    /// What is made here is given a `Replicated` right there.
    sent: bool = false,
};

/// Whose word it is: `action.data`, the thing an action is about, or a
/// `net_message`'s text.
pub const From = enum { action, target, message };

/// Something a handler takes from a player's machine and uses as it is.
pub const Trust = struct {
    line: u32,
    from: From,
    /// `action.data.<name>`; empty for all of it.
    name: []const u8,
};

/// A field of its own entity a script writes. `own`: in a function of the
/// script's own, which may be called for one's own screen only.
pub const Written = struct { line: u32, component: []const u8, field: []const u8, own: bool = false };

/// A cue or a prefab a script names; `own` as above.
pub const Named = struct { line: u32, name: []const u8, own: bool = false };

pub const Reading = struct {
    changes: []const Change = &.{},
    trusts: []const Trust = &.{},
    written: []const Written = &.{},
    cues: []const Named = &.{},
    /// The prefabs it makes things from.
    prefabs: []const Named = &.{},
    /// Whether it writes any of the game's numbers.
    counts: bool = false,
    /// Whether it writes one from what a `net_message` tells it.
    hears_numbers: bool = false,
    /// Whether it opens the game to others, and the sync models it names: one
    /// where every machine runs the whole game, and state sync.
    hosts: bool = false,
    names_whole: bool = false,
    names_state_sync: bool = false,
    /// Whether it moves its own entity, and whether it takes it away.
    moves: bool = false,
    leaves: bool = false,
};

/// Read `source`; what comes back points into it and into `arena`.
pub fn read(arena: Allocator, source: []const u8) error{OutOfMemory}!Reading {
    var walk = Walk{ .arena = arena, .words = try lua_words.read(arena, source, mark) };
    walk.elsewhere = try .initEmpty(arena, walk.words.list.len);
    try walk.nameAll();
    while (walk.at < walk.words.list.len) {
        // A stray `end` ends nothing here.
        const before = walk.at;
        _ = try walk.block(.{}, 0);
        if (walk.at == before) walk.at += 1;
    }
    return .{
        .changes = walk.changes.items,
        .trusts = walk.trusts.items,
        .written = walk.written.items,
        .cues = walk.cues.items,
        .prefabs = walk.prefabs.items,
        .counts = walk.counts,
        .hears_numbers = walk.hears_numbers,
        .hosts = walk.hosts,
        .names_whole = walk.words.says("lockstep") or walk.words.says("rollback"),
        .names_state_sync = walk.words.says("state_sync"),
        .moves = walk.moves,
        .leaves = walk.leaves,
    };
}

/// Where the words being read run.
const Place = struct {
    /// On a player's own machine too, by themselves.
    client: bool = false,
    /// Only where the host decides, or in a handler, which is taken back.
    safe: bool = false,
    /// The script asked whose machine this is, and means it.
    meant: bool = false,
    /// Only where the host does not decide: what is heard is the host's word.
    guest: bool = false,
    /// In a `net_message`'s listener.
    told: bool = false,
    /// In a function of the script's own.
    own: bool = false,
};

const Ended = struct {
    how: enum { end, branch, file },
    /// Its last statement is a `return`.
    left: bool = false,
};

const Walk = struct {
    arena: Allocator,
    words: lua_words.Words,
    at: usize = 0,
    changes: std.ArrayList(Change) = .empty,
    trusts: std.ArrayList(Trust) = .empty,
    written: std.ArrayList(Written) = .empty,
    cues: std.ArrayList(Named) = .empty,
    prefabs: std.ArrayList(Named) = .empty,
    moves: bool = false,
    leaves: bool = false,
    counts: bool = false,
    hears_numbers: bool = false,
    hosts: bool = false,
    /// Names for whose machine this is, and the script's functions that ask.
    whose: std.StringHashMapUnmanaged(void) = .empty,
    /// The things it names, by what it calls them.
    things: std.StringHashMapUnmanaged(Thing) = .empty,
    /// The words that run where the host does not decide, or where the script
    /// means one machine.
    elsewhere: std.DynamicBitSetUnmanaged = .{},

    // ─── What its names stand for ────────────────────────────────────────

    /// Every name the script gives an answer of `zigame.net`'s, or a thing it
    /// looked for.
    fn nameAll(self: *Walk) error{OutOfMemory}!void {
        const Opened = struct { name: []const u8 = "", function: bool = false };
        var open: [max_depth]Opened = undefined;
        var depth: usize = 0;
        for (self.words.list, 0..) |word, index| {
            if (word.is("function")) {
                const name = self.nameOfFunction(index);
                if (depth < open.len) open[depth] = .{ .name = name, .function = true };
                depth += 1;
                try self.nameParameters(index);
            } else if (word.is("if") or word.is("do") or word.is("repeat")) {
                if (depth < open.len) open[depth] = .{};
                depth += 1;
            } else if (word.is("end") or word.is("until")) {
                depth -|= 1;
            } else if (word.is("=")) {
                try self.nameThing(index);
            } else if (word.is("in")) {
                try self.nameEach(index);
            } else if (word.is("host") and self.isOfNet(index) and self.words.at(index + 1).is("(")) {
                self.hosts = true;
            } else if (isOneOf(word, &whose_askers) and self.isOfNet(index)) {
                try self.nameAnswer(index);
                var above = @min(depth, open.len);
                while (above > 0) {
                    above -= 1;
                    if (!open[above].function) continue;
                    const name = open[above].name;
                    if (name.len > 0 and !isCallback(name) and !startsHost(name)) try self.whose.put(self.arena, name, {});
                    break;
                }
            }
        }
    }

    /// Whether the word at `index` is one of `zigame.net`'s.
    fn isOfNet(self: *const Walk, index: usize) bool {
        return index > 1 and self.words.at(index - 1).is(".") and self.words.at(index - 2).is("net");
    }

    /// `function name(`, `function M.name(`, `name = function(`.
    fn nameOfFunction(self: *const Walk, at: usize) []const u8 {
        var name: []const u8 = "";
        for (at + 1..at + 1 + max_path) |index| {
            const word = self.words.at(index);
            if (word.kind == .name) name = word.text else if (!word.is(".") and !word.is(":")) break;
        }
        if (name.len > 0 or at < 2 or !self.words.at(at - 1).is("=")) return name;
        return if (self.words.at(at - 2).kind == .name) self.words.at(at - 2).text else "";
    }

    /// What the answer at `index` is given to: `self.mine = self.slot ==
    /// zigame.net.local_slot()`. A name that says host is known by itself.
    fn nameAnswer(self: *Walk, index: usize) error{OutOfMemory}!void {
        var back = index;
        const furthest = index -| max_back;
        while (back > furthest) {
            back -= 1;
            const word = self.words.at(back);
            if (isOneOf(word, &starters)) return;
            if (!word.is("=")) continue;
            while (back > 0 and self.words.at(back - 1).kind == .name) {
                const name = self.words.at(back - 1).text;
                if (!startsHost(name)) try self.whose.put(self.arena, name, {});
                if (back < 2 or !self.words.at(back - 2).is(",")) return;
                back -= 2;
            }
            return;
        }
    }

    fn remember(self: *Walk, name: []const u8, thing: Thing) error{OutOfMemory}!void {
        const place = try self.things.getOrPut(self.arena, name);
        if (!place.found_existing) {
            place.value_ptr.* = thing;
        } else if (!place.value_ptr.is(thing)) place.value_ptr.* = .{};
    }

    /// `door = zigame.world.find("Door")`, at its `=`.
    fn nameThing(self: *Walk, index: usize) error{OutOfMemory}!void {
        const name = self.pathTo(index -| 1) orelse return;
        if (self.words.at(index + 1).is("nil")) return;
        // Of two at once neither is followed.
        const alone = index < 2 or !self.words.at(index - 2).is(",");
        try self.remember(name, if (alone) self.found(index + 1) else .{});
    }

    /// `for _, coin in ipairs(zigame.world.find_by_tag("coin")) do`, at its `in`.
    fn nameEach(self: *Walk, index: usize) error{OutOfMemory}!void {
        if (index == 0) return;
        const listed = isOneOf(self.words.at(index + 1), &.{ "ipairs", "pairs" }) and self.words.at(index + 2).is("(");
        try self.remember(self.words.at(index - 1).text, if (listed) self.found(index + 3) else .{});
    }

    /// A function is given anything at all.
    fn nameParameters(self: *Walk, at: usize) error{OutOfMemory}!void {
        var index = at + 1;
        while (index < at + max_path and !self.words.at(index).is("(")) index += 1;
        index += 1;
        while (self.words.at(index).kind == .name) : (index += 2) {
            try self.remember(self.words.at(index).text, .{});
            if (!self.words.at(index + 1).is(",")) return;
        }
    }

    /// The name that ends at `last`, as the script writes it: `door`, or
    /// `self.door`, which is another. Null for a field of what is asked for.
    fn pathTo(self: *const Walk, last: usize) ?[]const u8 {
        if (self.words.at(last).kind != .name) return null;
        var first = last;
        while (first > 1 and self.words.at(first - 1).is(".")) {
            if (self.words.at(first - 2).kind != .name) return null;
            first -= 2;
        }
        const from = self.words.at(first).text;
        const to = self.words.at(last).text;
        // Both point into the script.
        return from.ptr[0 .. @intFromPtr(to.ptr) + to.len - @intFromPtr(from.ptr)];
    }

    /// The thing that begins at `index`: a name of the script's own, or a
    /// question to the world.
    fn found(self: *const Walk, index: usize) Thing {
        var last = index;
        if (self.words.at(last).kind != .name) return .{};
        while (self.words.at(last + 1).is(".") and self.words.at(last + 2).kind == .name) last += 2;
        var next = last + 1;
        const thing = if (self.words.at(next).is("(")) asked: {
            const closed = self.closing(next) orelse return .{};
            next = closed + 1;
            break :asked self.askedOf(last, closed);
        } else self.thingAt(last);
        // One of a list.
        if (self.words.at(next).is("[")) next = (self.closing(next) orelse return .{}) + 1;
        // What is asked of it is another thing, and so is one or the other.
        return if (isOneOf(self.words.at(next), &.{ ":", ".", "or", "and", ".." })) .{} else thing;
    }

    /// What `world.find("Door")` finds: `last` is its last name, `closed` its `)`.
    fn askedOf(self: *const Walk, last: usize, closed: usize) Thing {
        if (last < 2 or !self.words.at(last - 1).is(".") or !self.words.at(last - 2).is("world")) return .{};
        const word = self.words.at(last);
        const given = self.words.at(closed - 1);
        if (given.kind != .text) return .{};
        const alone = closed == last + 3;
        if (word.is("find") and alone) return .{ .by = .name, .text = given.text };
        if (word.is("find_by_tag") and alone) return .{ .by = .tag, .text = given.text };
        if (word.is("find_in_radius") and self.words.at(closed - 2).is(",")) return .{ .by = .tag, .text = given.text };
        return .{};
    }

    /// Whose method the word at `index` is: what stands before its `:`.
    fn owner(self: *const Walk, index: usize) Thing {
        var last = index -| 2;
        if (self.words.at(last).is("]")) last = (self.opening(last) orelse return .{}) -| 1;
        if (self.words.at(last).is(")")) return self.askedOf((self.opening(last) orelse return .{}) -| 1, last);
        return self.thingAt(last);
    }

    /// The thing the name that ends at `last` was given.
    fn thingAt(self: *const Walk, last: usize) Thing {
        return self.things.get(self.pathTo(last) orelse return .{}) orelse .{};
    }

    /// The bracket that closes the one at `index`, and the one it closes.
    fn closing(self: *const Walk, index: usize) ?usize {
        var depth: usize = 0;
        for (index..@min(self.words.list.len, index + max_table)) |at| {
            const word = self.words.at(at);
            if (word.is("(") or word.is("[") or word.is("{")) depth += 1;
            if (!word.is(")") and !word.is("]") and !word.is("}")) continue;
            depth -|= 1;
            if (depth == 0) return at;
        }
        return null;
    }

    fn opening(self: *const Walk, index: usize) ?usize {
        var depth: usize = 0;
        var at = index + 1;
        while (at > index -| max_table) {
            at -= 1;
            const word = self.words.at(at);
            if (word.is(")") or word.is("]") or word.is("}")) depth += 1;
            if (!word.is("(") and !word.is("[") and !word.is("{")) continue;
            depth -|= 1;
            if (depth == 0) return at;
        }
        return null;
    }

    // ─── The shape of a script ───────────────────────────────────────────

    /// Read to the word that ends this block: past an `end`, up to an `else`,
    /// an `elseif` or an `until`.
    fn block(self: *Walk, outer: Place, depth: usize) error{OutOfMemory}!Ended {
        if (depth > max_depth) self.at = self.words.list.len;
        var place = outer;
        var left = false;
        while (self.at < self.words.list.len) {
            const word = self.words.at(self.at);
            if (word.is("end")) {
                self.at += 1;
                return .{ .how = .end, .left = left };
            }
            if (word.is("else") or word.is("elseif") or word.is("until")) return .{ .how = .branch, .left = left };
            if (word.is("return")) left = true;
            if (word.is("if")) {
                try self.branches(&place, depth);
            } else if (word.is("do")) {
                self.at += 1;
                _ = try self.block(place, depth + 1);
            } else if (word.is("repeat")) {
                self.at += 1;
                const ended = try self.block(place, depth + 1);
                if (ended.how == .branch) self.at += 1;
            } else if (word.is("for") or word.is("while")) {
                self.at += 1;
                try self.upTo("do", place, depth);
                self.at += 1;
                _ = try self.block(place, depth + 1);
            } else try self.one(place, depth);
        }
        return .{ .how = .file, .left = left };
    }

    /// One word that opens no block, or a whole function.
    fn one(self: *Walk, place: Place, depth: usize) error{OutOfMemory}!void {
        if (self.words.at(self.at).is("function")) return self.function(place, depth);
        if (place.guest or place.meant) self.elsewhere.set(self.at);
        try self.look(place);
        self.at += 1;
    }

    /// Read a condition or a `for`'s list, up to the word that ends it.
    fn upTo(self: *Walk, last: []const u8, place: Place, depth: usize) error{OutOfMemory}!void {
        while (self.at < self.words.list.len and !self.words.at(self.at).is(last)) try self.one(place, depth);
    }

    /// `if … then … elseif … then … else … end`.
    fn branches(self: *Walk, place: *Place, depth: usize) error{OutOfMemory}!void {
        // What a later branch knows: none of the conditions before it held.
        var rest = place.*;
        var after = place.*;
        while (true) {
            self.at += 1;
            const start = self.at;
            try self.upTo("then", rest, depth);
            const asked = self.asks(start, self.at);
            self.at += 1;
            var inside = rest;
            switch (asked) {
                .nothing => {},
                .host => inside.safe = true,
                .others => inside.guest = true,
                .whose => inside.meant = true,
            }
            const ended = try self.block(inside, depth + 1);
            for ([_]*Place{ &rest, &after }, [_]bool{ true, ended.left }) |place_of, holds| {
                if (!holds) continue;
                switch (asked) {
                    .nothing => {},
                    .host => place_of.guest = true,
                    .others => place_of.safe = true,
                    .whose => place_of.meant = true,
                }
            }
            const word = self.words.at(self.at);
            if (ended.how == .branch and word.is("elseif")) continue;
            if (ended.how == .branch and word.is("else")) {
                self.at += 1;
                _ = try self.block(rest, depth + 1);
            }
            break;
        }
        place.* = after;
    }

    const Asked = enum { nothing, host, others, whose };

    /// Whom a condition lets through: the host alone, everybody else alone,
    /// whoever the script means by asking whose machine it is, or it does not
    /// say.
    fn asks(self: *const Walk, start: usize, end: usize) Asked {
        for (start..end) |index| {
            const word = self.words.at(index);
            if (word.is("local_slot") or (word.kind == .name and self.whose.contains(word.text))) return .whose;
        }
        var denied = false;
        for (start..end) |index| {
            const word = self.words.at(index);
            if (word.is("not") or word.is("~=")) denied = true;
            if (word.is("and") or word.is("or")) denied = false;
            const whom: Asked = if (saysHost(word))
                .host
            else if (word.kind == .text and std.mem.eql(u8, word.text, "client"))
                .others
            else if (word.is("is_networked")) (if (denied) return .host else continue) else continue;
            if (self.isFalse(index, end)) denied = !denied;
            if (!denied) return whom;
            return if (whom == .host) .others else .host;
        }
        return .nothing;
    }

    /// `… == false` behind the word at `index`, past a call's brackets.
    fn isFalse(self: *const Walk, index: usize, end: usize) bool {
        var next = index + 1;
        if (self.words.at(next).is("(") and self.words.at(next + 1).is(")")) next += 2;
        return next + 1 < end and self.words.at(next).is("==") and self.words.at(next + 1).is("false");
    }

    /// A function from its `function` to behind its `end`.
    fn function(self: *Walk, place: Place, depth: usize) error{OutOfMemory}!void {
        const began = self.at;
        self.at += 1;
        var name: []const u8 = "";
        while (self.at < self.words.list.len and !self.words.at(self.at).is("(")) : (self.at += 1) {
            if (self.words.at(self.at).kind == .name) name = self.words.at(self.at).text;
        }
        const parameter = self.words.at(self.at + 1);
        while (self.at < self.words.list.len and !self.words.at(self.at).is(")")) self.at += 1;
        self.at += 1;
        const start = self.at;
        const role = self.roleOf(began, name);
        const inside: Place = switch (role) {
            .callback => .{ .client = true },
            .handler => .{ .client = true, .safe = true },
            .listener, .messages => .{ .client = true, .safe = place.safe, .meant = place.meant, .guest = place.guest, .told = role == .messages },
            .part => place,
            .named => .{ .own = true },
        };
        _ = try self.block(inside, depth + 1);
        if (parameter.kind != .name or depth > deepest_handler) return;
        switch (role) {
            .handler => {
                try self.judge(start, self.at, parameter.text, .action);
                try self.judge(start, self.at, parameter.text, .target);
            },
            .messages => try self.judge(start, self.at, parameter.text, .message),
            else => {},
        }
    }

    const Role = enum {
        /// The engine calls it on every machine that runs the script.
        callback,
        /// `zigame.on("…", function(event)`.
        listener,
        /// `zigame.on("net_message", function(message)`.
        messages,
        /// `zigame.net.on_action("…", function(action)`.
        handler,
        /// Given to a call or put in a table: it belongs to where it stands.
        part,
        /// The script's own, called from who knows where.
        named,
    };

    fn roleOf(self: *const Walk, at: usize, name: []const u8) Role {
        if (name.len > 0) return if (isCallback(name)) .callback else .named;
        const call = self.callAround(at) orelse return .part;
        const called = self.words.at(call -| 1);
        if (called.is("on_action")) return .handler;
        if (!called.is("on")) return .part;
        const event = self.words.at(call + 1);
        return if (event.kind == .text and std.mem.eql(u8, event.text, "net_message")) .messages else .listener;
    }

    /// The `(` of the call that the word at `index` is given to.
    fn callAround(self: *const Walk, index: usize) ?usize {
        // An event's name or an action's, and a comma: never far.
        const furthest = index -| 24;
        var back = index;
        var closed: usize = 0;
        while (back > furthest) {
            back -= 1;
            const word = self.words.at(back);
            if (word.is(")")) closed += 1;
            if (!word.is("(")) continue;
            if (closed == 0) return if (back > 0) back else null;
            closed -= 1;
        }
        return null;
    }

    // ─── What it does ────────────────────────────────────────────────────

    /// Whatever begins at the word being read.
    fn look(self: *Walk, place: Place) error{OutOfMemory}!void {
        const word = self.words.at(self.at);
        if (word.kind != .name) return;
        if (word.is("zigame") and self.words.at(self.at + 1).is(".")) return self.lookAtEngine(place, word.line);
        if (self.at < 2 or !self.words.at(self.at - 1).is(":") or !self.words.at(self.at + 1).is("(")) return;
        const own = self.words.at(self.at - 2).is("self") and !(self.at > 2 and self.words.at(self.at - 3).is("."));
        const of = if (own) Thing{} else self.owner(self.at);
        if (word.is("destroy") or word.is("destroy_tree")) {
            if (own) self.leaves = true else try self.change(place, .{ .what = .takes_away, .line = word.line, .name = "", .of = of });
        } else if (word.is("set")) {
            const component = self.words.at(self.at + 2);
            const named = if (component.kind == .text) component.text else "";
            if (own) try self.wrote(place, named, word.line) else try self.change(place, .{ .what = .writes, .line = word.line, .name = named, .of = of });
            if (own and std.mem.eql(u8, named, "Transform")) self.moves = true;
        } else if (isOneOf(word, &placers)) {
            if (own) self.moves = true else try self.change(place, .{ .what = .writes, .line = word.line, .name = "Transform", .of = of });
        }
    }

    /// `zigame.…` at the word being read.
    fn lookAtEngine(self: *Walk, place: Place, line: u32) error{OutOfMemory}!void {
        const module = self.words.at(self.at + 2);
        const given = self.words.at(self.at + 4);
        if (module.is("cue") and self.words.at(self.at + 3).is("(") and given.kind == .text) {
            if (!self.words.at(self.at + 5).is("..")) try self.note(&self.cues, .{ .line = line, .name = given.text });
            return;
        }
        const call = given;
        const first = self.words.at(self.at + 6);
        if (!self.words.at(self.at + 5).is("(")) return;
        const name = if (first.kind == .text and !self.words.at(self.at + 7).is("..")) first.text else "";
        if (module.is("vars") and (call.is("set") or call.is("add"))) {
            if (!place.meant) self.counts = true;
            if (place.told) self.hears_numbers = true;
            try self.change(place, .{ .what = .counts, .line = line, .name = name });
        } else if (module.is("world")) {
            if (call.is("spawn")) try self.change(place, .{ .what = .makes, .line = line, .name = name, .sent = self.isGiven(self.at + 5, "Replicated") });
            if (call.is("spawn_prefab")) {
                try self.change(place, .{ .what = .makes, .line = line, .name = name });
                if (name.len > 0 and !place.meant) try self.note(&self.prefabs, .{ .line = line, .name = name, .own = place.own });
            }
            if (call.is("destroy")) {
                if (self.isOwn(self.at + 6)) self.leaves = true else try self.change(place, .{ .what = .takes_away, .line = line, .name = "", .of = self.found(self.at + 6) });
            }
            if (call.is("set_many")) {
                const component = self.words.at(self.behind(self.at + 6));
                try self.change(place, .{ .what = .writes, .line = line, .name = if (component.kind == .text) component.text else "", .of = self.found(self.at + 6) });
            }
        } else if (module.is("physics") and isOneOf(call, &movers) and self.isOwn(self.at + 6)) {
            self.moves = true;
        }
    }

    /// Whether the argument at `index` is the script's own thing: `self` or
    /// `self.id`, and not what it holds (`self.sword`).
    fn isOwn(self: *const Walk, index: usize) bool {
        if (!self.words.at(index).is("self")) return false;
        const next = self.words.at(index + 1);
        if (next.is("[") or next.is(":")) return false;
        return !next.is(".") or (self.words.at(index + 2).is("id") and !self.words.at(index + 3).is("."));
    }

    /// Whether the call whose `(` is at `index` is given something of that name.
    fn isGiven(self: *const Walk, index: usize, name: []const u8) bool {
        const closed = self.closing(index) orelse return false;
        for (index..closed) |at| {
            if (std.mem.eql(u8, self.words.at(at).text, name)) return true;
        }
        return false;
    }

    /// The word behind the comma that ends the argument at `index`.
    fn behind(self: *const Walk, index: usize) usize {
        var at = index;
        while (at < @min(self.words.list.len, index + max_table)) : (at += 1) {
            const word = self.words.at(at);
            if (word.is(",")) return at + 1;
            if (word.is("(") or word.is("[") or word.is("{")) at = self.closing(at) orelse break;
        }
        return self.words.list.len;
    }

    /// One more of a kind, unless its line says it is meant.
    fn note(self: *Walk, list: *std.ArrayList(Named), named: Named) error{OutOfMemory}!void {
        if (list.items.len == max_found or self.words.isMeant(named.line)) return;
        try list.append(self.arena, named);
    }

    fn change(self: *Walk, place: Place, made: Change) error{OutOfMemory}!void {
        if (!place.client or place.safe or place.meant or self.changes.items.len == max_found) return;
        if (self.words.isMeant(made.line)) return;
        try self.changes.append(self.arena, made);
    }

    /// `self:set("<component>", { field = …, … })`, at its `set`.
    fn wrote(self: *Walk, place: Place, component: []const u8, line: u32) error{OutOfMemory}!void {
        if (place.meant or component.len == 0 or !self.words.at(self.at + 4).is("{") or self.words.isMeant(line)) return;
        var index = self.at + 5;
        var depth: usize = 0;
        while (index < @min(self.words.list.len, self.at + max_table)) : (index += 1) {
            const word = self.words.at(index);
            if (word.is("{") or word.is("(") or word.is("[")) depth += 1;
            if (word.is("}") or word.is(")") or word.is("]")) {
                if (depth == 0) return;
                depth -= 1;
            }
            if (depth != 0 or word.kind != .name or !self.words.at(index + 1).is("=")) continue;
            const opens = self.words.at(index - 1);
            if (!opens.is("{") and !opens.is(",") and !opens.is(";")) continue;
            if (self.written.items.len == max_found) return;
            try self.written.append(self.arena, .{ .line = word.line, .component = component, .field = word.text, .own = place.own });
        }
    }

    // ─── What it takes a player's word for ───────────────────────────────

    /// One thing a player's machine says: whether the handler uses it, and
    /// whether it looks at it first.
    const Told = struct {
        name: []const u8,
        line: u32 = 0,
        used: bool = false,
        looked_at: bool = false,

        fn isAbove(_: void, left: Told, right: Told) bool {
            return left.line < right.line;
        }
    };
    /// A name of the script's own for one.
    const Alias = struct { name: []const u8, of: []const u8 };
    const Spoken = struct { name: []const u8, len: usize };

    /// How the words from `start` to `end`, a handler of `parameter`, use what
    /// it holds of the player's.
    fn judge(self: *Walk, start: usize, end: usize, parameter: []const u8, from: From) error{OutOfMemory}!void {
        var aliases: [max_aliases]Alias = undefined;
        var alias_count: usize = 0;
        var told: [32]Told = undefined;
        var told_count: usize = 0;
        // The brackets open where the reading is, the innermost last.
        var open: [32]usize = undefined;
        var open_count: usize = 0;
        // In the words of a question: what is reckoned there is looked at.
        var asking = false;
        var index = start;
        while (index < end) : (index += 1) {
            const word = self.words.at(index);
            if (word.is("if") or word.is("elseif") or word.is("while")) asking = true;
            if (word.is("then") or word.is("do")) asking = false;
            if (word.is("(") or word.is("{") or word.is("[")) {
                if (open_count < open.len) open[open_count] = index;
                open_count += 1;
            }
            if (word.is(")") or word.is("}") or word.is("]")) open_count -|= 1;
            if (word.is("local")) {
                self.nameThem(index, end, parameter, from, &aliases, &alias_count);
                continue;
            }
            const spoken = self.spokenAt(index, parameter, from, aliases[0..alias_count]) orelse continue;
            // What a client hears is the host's word.
            if (from == .message and self.elsewhere.isSet(index)) continue;
            const entry = for (told[0..told_count]) |*known| {
                if (std.mem.eql(u8, known.name, spoken.name)) break known;
            } else add: {
                if (told_count == told.len) return;
                told[told_count] = .{ .name = spoken.name };
                told_count += 1;
                break :add &told[told_count - 1];
            };
            const use = self.useOf(index, spoken.len, open[0..@min(open_count, open.len)], from);
            if (use == .looks or (asking and use == .uses)) {
                entry.looked_at = true;
            } else if (use == .uses and !entry.used) {
                entry.used = true;
                entry.line = word.line;
            }
            index += spoken.len - 1;
        }
        // Who looks at all of it looks at each.
        const all_seen = for (told[0..told_count]) |entry| {
            if (entry.name.len == 0 and entry.looked_at) break true;
        } else false;
        std.mem.sort(Told, told[0..told_count], {}, Told.isAbove);
        for (told[0..told_count]) |entry| {
            if (!entry.used or entry.looked_at or all_seen or self.trusts.items.len == max_found) continue;
            if (self.words.isMeant(entry.line)) continue;
            try self.trusts.append(self.arena, .{ .line = entry.line, .from = from, .name = entry.name });
        }
    }

    const Use = enum {
        /// Compared, held to a range, looked up in a list, or handed to a
        /// function of the script's own, which may do any of it.
        looks,
        /// Reckoned with, or written into the game.
        uses,
        /// Neither: a name for it, a question whether it is there.
        bare,
    };

    fn useOf(self: *const Walk, index: usize, len: usize, open: []const usize, from: From) Use {
        const before = self.words.at(index -| 1);
        const after = self.words.at(index + len);
        for (open) |bracket| {
            if (self.isCallTo(bracket, &holders)) return .looks;
        }
        if (isOneOf(after, &comparisons)) return if (self.words.at(index + len + 1).is("nil")) .bare else .looks;
        if (isOneOf(before, &comparisons)) return if (self.words.at(index -| 2).is("nil")) .bare else .looks;
        if (before.is("[") and after.is("]")) return .looks;
        if (from == .target) {
            if (after.is(":")) return if (isOneOf(self.words.at(index + len + 1), &changers)) .uses else .looks;
            if (after.is(".")) return .looks;
        } else if (isOneOf(before, &reckonings) or isOneOf(after, &reckonings)) return .uses;
        if (open.len == 0) return .bare;
        const nearest = open[open.len - 1];
        if (self.words.at(nearest).is("{")) {
            if (open.len < 2 or !self.isCallTo(open[open.len - 2], &writers)) return .bare;
            // What somebody typed is theirs to say.
            if (before.is("=") and isOneOf(self.words.at(index -| 2), &wordings)) return .bare;
            return .uses;
        }
        if (self.isCallTo(nearest, &writers)) return .uses;
        const called = self.words.at(nearest -| 1);
        if (called.kind != .name or isOneOf(called, &askers)) return .bare;
        return .looks;
    }

    /// `local a, b = action.data.a, tonumber(message.data)`: the names a
    /// handler gives what it was told, from its `local`.
    fn nameThem(self: *const Walk, local: usize, end: usize, parameter: []const u8, from: From, aliases: *[max_aliases]Alias, count: *usize) void {
        var names: [8][]const u8 = undefined;
        var named: usize = 0;
        var index = local + 1;
        while (index < end and self.words.at(index).kind == .name) : (index += 2) {
            if (named < names.len) names[named] = self.words.at(index).text;
            named += 1;
            if (!self.words.at(index + 1).is(",")) break;
        }
        if (!self.words.at(index + 1).is("=")) return;
        index += 2;
        for (names[0..@min(named, names.len)]) |name| {
            const wrapped = self.words.at(index).is("tonumber") and self.words.at(index + 1).is("(");
            const start = if (wrapped) index + 2 else index;
            if (self.spokenAt(start, parameter, from, aliases[0..count.*])) |spoken| {
                const after = self.words.at(start + spoken.len + @intFromBool(wrapped));
                const alone = after.kind != .sign or after.is(",") or after.is(";");
                if (alone and count.* < aliases.len) {
                    aliases[count.*] = .{ .name = name, .of = spoken.name };
                    count.* += 1;
                }
            }
            // To the next of the list.
            var depth: usize = 0;
            while (index < end) : (index += 1) {
                const word = self.words.at(index);
                if (word.is("(") or word.is("{") or word.is("[")) depth += 1;
                if (word.is(")") or word.is("}") or word.is("]")) depth -|= 1;
                if (depth == 0 and word.is(",")) break;
                if (word.is("local") or word.is("function")) return;
            }
            index += 1;
        }
    }

    /// What the player's machine says at `index`: the handler's own word for
    /// it, or a name it gave it, with the fields asked of it.
    fn spokenAt(self: *const Walk, index: usize, parameter: []const u8, from: From, aliases: []const Alias) ?Spoken {
        const word = self.words.at(index);
        if (word.kind != .name) return null;
        if (index > 0 and (self.words.at(index - 1).is(".") or self.words.at(index - 1).is(":"))) return null;
        var spoken = Spoken{ .name = "", .len = 1 };
        if (word.is(parameter)) {
            const field = self.words.at(index + 2);
            if (!self.words.at(index + 1).is(".") or !field.is(if (from == .target) "target" else "data")) return null;
            spoken.len = 3;
        } else for (aliases) |alias| {
            if (!word.is(alias.name)) continue;
            spoken.name = alias.of;
            break;
        } else return null;
        if (from != .action) return spoken;
        while (self.words.at(index + spoken.len).is(".") and self.words.at(index + spoken.len + 1).kind == .name) {
            if (spoken.name.len == 0) spoken.name = self.words.at(index + spoken.len + 1).text;
            spoken.len += 2;
        }
        return spoken;
    }

    /// Whether the `(` at `index` calls one of `names`.
    fn isCallTo(self: *const Walk, index: usize, names: []const []const u8) bool {
        return index > 0 and self.words.at(index).is("(") and isOneOf(self.words.at(index - 1), names);
    }
};

/// What hands a number back held to a range.
const holders = [_][]const u8{ "min", "max", "clamp" };
const comparisons = [_][]const u8{ "<", ">", "<=", ">=", "==", "~=" };
const reckonings = [_][]const u8{ "+", "-", "*", "/", "//", "%", "^" };
/// The engine's calls that change the game with what they are given.
const writers = [_][]const u8{ "set", "add", "spawn", "spawn_prefab", "destroy", "set_many", "set_position", "set_rotation", "set_scale", "set_velocity", "apply_impulse", "apply_force", "move" };
/// …those of an entity that are its `Transform`…
const placers = [_][]const u8{ "set_position", "set_rotation", "set_scale" };
/// …and those that push or carry a body.
const movers = [_][]const u8{ "move", "jump", "teleport", "set_velocity", "set_angular_velocity", "apply_impulse", "apply_impulse_at_point", "apply_angular_impulse", "apply_force", "apply_force_at_point", "apply_torque" };
/// …and those of an entity itself.
const changers = [_][]const u8{ "set", "add", "remove", "destroy", "destroy_tree", "set_position", "set_rotation", "set_scale", "set_parent" };
/// Fields that hold somebody's words.
const wordings = [_][]const u8{ "text", "name", "message", "title" };
/// Before a `(` that calls nothing, and calls that only ask what a thing is.
const askers = [_][]const u8{ "if", "elseif", "while", "until", "and", "or", "not", "return", "in", "type", "tonumber", "tostring", "print", "log" };

fn isOneOf(word: Word, names: []const []const u8) bool {
    for (names) |name| {
        if (word.is(name)) return true;
    }
    return false;
}

/// What of `zigame.net` says whose machine this is.
const whose_askers = [_][]const u8{ "is_host", "role", "local_slot", "is_networked" };
/// Where a statement begins, or another part of one: no `=` before it is its.
const starters = [_][]const u8{ "then", "do", "else", "elseif", "if", "while", "until", "repeat", "return", "function", "end", "for", ";" };

/// What the engine calls on every machine that runs the script.
fn isCallback(name: []const u8) bool {
    return std.mem.eql(u8, name, "on_start") or std.mem.eql(u8, name, "on_update") or std.mem.eql(u8, name, "on_destroy");
}

/// A name that says the host decides here.
fn saysHost(word: Word) bool {
    if (word.kind == .sign or word.kind == .number) return false;
    if (word.kind == .text) return std.mem.eql(u8, word.text, "host");
    return startsHost(word.text);
}

fn startsHost(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "host") or std.mem.endsWith(u8, name, "_host") or std.mem.endsWith(u8, name, "is_server");
}

test {
    _ = @import("net_script_check_tests.zig");
}
