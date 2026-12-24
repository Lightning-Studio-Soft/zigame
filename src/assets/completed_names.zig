//! **File names the engine completes** (docs/ASSETS.md → "Where-used"): a row
//! `win` of a `Screens` is `ui/win.json`, `zigame.require("util")` is
//! `scripts/util.lua`, a play test's `load_snapshot("boss")` is
//! `snapshots/boss.json`, `zigame.talk.start("guard")` is `talks/guard.talk.json`. A
//! game says one word there, and uses a file.
//!
//! It guesses wide, as `built_names.zig` does: where a script hands such a
//! function something else than a text, each text of that script can be the
//! name.
const std = @import("std");
const asset_path = @import("asset_path.zig");

/// One kind of name, and what makes a path of it.
pub const Completion = struct {
    /// The function that takes the name, or what the names are listed under.
    word: []const u8,
    /// Whose function that is, when its word alone says little: `zigame.talk`.
    of: []const u8 = "",
    folder: []const u8,
    ending: []const u8,
    /// The name may have its folder already: `lib/util`.
    with_folder: bool = false,
    is_function: bool = true,

    /// Which texts of a file can be such a name.
    pub const Where = enum {
        nowhere,
        /// The one that the function is called with.
        called,
        /// All of them.
        anywhere,
    };

    /// Which texts of `code`, a whole Lua file, can be one.
    pub fn in(self: *const Completion, code: []const u8) Where {
        if (self.of.len > 0) return self.inWhose(code);
        var where: Where = .nowhere;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, self.word)) |at| {
            from = at + self.word.len;
            // A row of `Screens` can be made anywhere.
            if (!self.is_function) return .anywhere;
            if (from < code.len and (std.ascii.isAlphanumeric(code[from]) or code[from] == '_')) continue;
            where = .called;
            const rest = std.mem.trimStart(u8, code[from..], " \t\r\n");
            const is_called = rest.len != 0 and rest[0] == '(';
            const handed = if (is_called) std.mem.trimStart(u8, rest[1..], " \t\r\n") else rest;
            if (handed.len != 0 and std.mem.indexOfScalar(u8, "\"'[", handed[0]) != null) continue;
            // Prose says the word alone; `pcall(zigame.require, name)` hands it on.
            if (is_called or (at != 0 and (code[at - 1] == '.' or code[at - 1] == ':'))) return .anywhere;
        }
        return where;
    }

    /// The same for a function that is only meant as `of`'s.
    fn inWhose(self: *const Completion, code: []const u8) Where {
        var where: Where = .nowhere;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, self.of)) |at| {
            from = at + self.of.len;
            const rest = code[from..];
            if (rest.len > 0 and (std.ascii.isAlphanumeric(rest[0]) or rest[0] == '_')) continue;
            // `local talk = zigame.talk`: under any name from here on.
            if (rest.len == 0 or rest[0] != '.') return .anywhere;
            if (!std.mem.startsWith(u8, rest[1..], self.word)) continue;
            const after = rest[1 + self.word.len ..];
            // `zigame.timeline.playing`.
            if (after.len > 0 and (std.ascii.isAlphanumeric(after[0]) or after[0] == '_')) continue;
            const handed = std.mem.trimStart(u8, after, " \t\r\n(");
            where = .called;
            if (handed.len == 0 or std.mem.indexOfScalar(u8, "\"'[", handed[0]) == null) return .anywhere;
        }
        return where;
    }

    /// The longest path there is.
    pub const max_len = asset_path.max_path_len + 32;

    /// The paths `name` can become, in small letters, or none when it says
    /// nothing of a file, as `%d` does.
    pub fn paths(self: *const Completion, name: []const u8) Paths {
        const says_nothing = name.len > asset_path.max_path_len or std.mem.indexOfNone(u8, name, "*/. ") == null;
        return .{ .completion = self, .name = name, .left = if (says_nothing) 0 else if (self.with_folder) 2 else 1 };
    }

    pub const Paths = struct {
        completion: *const Completion,
        name: []const u8,
        left: u8,
        buffer: [max_len]u8 = undefined,

        /// The next one, good until the next call.
        pub fn next(self: *Paths) ?[]const u8 {
            if (self.left == 0) return null;
            const folder = if (self.left == 1) self.completion.folder else "";
            self.left -= 1;
            const path = std.fmt.bufPrint(&self.buffer, "{s}{s}{s}", .{ folder, self.name, self.completion.ending }) catch unreachable;
            return std.ascii.lowerString(&self.buffer, path);
        }
    };
};

/// A row of a `Screens` with a name and no path (`components/screens.zig`).
pub const screen: Completion = .{ .word = "Screens", .folder = "ui/", .ending = ".json", .is_function = false };

/// A time line, a conversation and a quest, each by the name of its file (docs/STORY.md).
pub const timeline: Completion = .{ .word = "play", .of = "zigame.timeline", .folder = "timelines/", .ending = ".timeline.json" };
pub const talk: Completion = .{ .word = "start", .of = "zigame.talk", .folder = "talks/", .ending = ".talk.json" };
pub const quest: Completion = .{ .word = "start", .of = "zigame.quest", .folder = "quests/", .ending = ".quest.json" };

/// What the `target` of a row that does `action` is the name of.
pub fn targetOf(action: []const u8) ?*const Completion {
    if (std.mem.eql(u8, action, "play_timeline")) return &timeline;
    if (std.mem.eql(u8, action, "start_talk")) return &talk;
    if (std.mem.eql(u8, action, "start_quest")) return &quest;
    return null;
}

/// What a line of a conversation or a quest names when it `do`es `text`: `play gate`,
/// `start harbour`. A game's own words can begin the same: then no such file is there.
pub fn done(text: []const u8) ?struct { *const Completion, []const u8 } {
    inline for (.{ .{ "play ", &timeline }, .{ "start ", &quest } }) |known| {
        if (std.mem.startsWith(u8, text, known[0])) return .{ known[1], std.mem.trim(u8, text[known[0].len..], " ") };
    }
    return null;
}

/// What a script says such names to.
pub const in_code = [_]Completion{
    screen,
    timeline,
    talk,
    quest,
    // `zigame.require` tries both (docs/SCRIPTING.md).
    .{ .word = "require", .folder = "scripts/", .ending = ".lua", .with_folder = true },
    .{ .word = "load_snapshot", .folder = "snapshots/", .ending = ".json" },
};
