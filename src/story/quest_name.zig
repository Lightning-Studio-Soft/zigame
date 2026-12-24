//! **What a screen may say about a quest** (docs/STORY.md → "Names on a screen"):
//! the words after `quest.` in `{quest.title}`, read into what they ask for. The
//! running game answers them (`ops/quest_ops.zig`) and `zigame check` judges them
//! (`project/ui_validate.zig`), both from here, so what one accepts the other shows.
const std = @import("std");
const facts = @import("facts.zig");

/// The names there are, as a finding lists them.
pub const known_words = "title, text, state, progress, step or steps.1, and of a step state, count, to or progress";

/// What a name after `quest.` asks for.
pub const Asked = struct {
    /// Which quest: the tracked one, or before a second `.` a row of the list
    /// (from 1) or its name.
    quest: union(enum) { tracked, row: usize, name: []const u8 } = .tracked,
    what: union(enum) {
        title,
        text,
        state,
        /// How many of the steps it waits for are done.
        progress,
        step: struct {
            /// The step that is shown in this place, from 0; the first there is to
            /// do when null.
            place: ?usize = null,
            what: enum { words, state, count, to, progress } = .words,
        },
    },

    /// Whether it is only words, so a `Bar` has nothing to show of it. A step by
    /// itself fills a bar with how far it is.
    pub fn isWords(self: *const Asked) bool {
        return switch (self.what) {
            .title, .text, .state => true,
            .progress => false,
            .step => |step| step.what == .state,
        };
    }
};

/// What `name` (`quest.title`, `quest.lamp.steps.2.count`) asks for; null when it
/// is no name about a quest, or one with a word nobody knows.
pub fn read(name: []const u8) ?Asked {
    if (!std.mem.startsWith(u8, name, facts.quest_word)) return null;
    var parts = std.mem.splitScalar(u8, name[facts.quest_word.len..], '.');
    var word = parts.next() orelse return null;
    var asked: Asked = .{ .what = .title };
    if (placeOf(word)) |place| {
        asked.quest = .{ .row = place };
        word = parts.next() orelse return null;
    } else if (!isKnown(word)) {
        if (word.len == 0 or std.mem.eql(u8, word, "0")) return null;
        asked.quest = .{ .name = word };
        word = parts.next() orelse return null;
    }
    if (std.mem.eql(u8, word, "step") or std.mem.eql(u8, word, "steps")) {
        asked.what = .{ .step = .{} };
        if (word.len > "step".len) asked.what.step.place = placeOf(parts.next() orelse return null) orelse return null;
        const what = parts.next() orelse return asked;
        inline for (.{ "state", "count", "to", "progress" }) |known| {
            if (std.mem.eql(u8, what, known)) asked.what.step.what = @field(@TypeOf(asked.what.step.what), known);
        }
        if (asked.what.step.what == .words) return null;
    } else inline for (.{ "title", "text", "state", "progress" }) |known| {
        if (std.mem.eql(u8, word, known)) {
            asked.what = @unionInit(@TypeOf(asked.what), known, {});
            break;
        }
    } else return null;
    return if (parts.next() == null) asked else null;
}

/// Whether `name` is one of a quest's, right or wrong: what the check looks at.
pub fn isMeant(name: []const u8) bool {
    return std.mem.startsWith(u8, name, facts.quest_word);
}

/// Whether a word after `quest.` says what is asked of the tracked quest, so it
/// is no quest's name there.
fn isKnown(word: []const u8) bool {
    for ([_][]const u8{ "title", "text", "state", "progress", "step", "steps" }) |known| {
        if (std.mem.eql(u8, word, known)) return true;
    }
    return false;
}

/// `1` is the first.
fn placeOf(word: []const u8) ?usize {
    const number = std.fmt.parseInt(usize, word, 10) catch return null;
    return if (number > 0) number - 1 else null;
}

test {
    _ = @import("quest_name_tests.zig");
}
