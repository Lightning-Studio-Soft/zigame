//! The ops contract's types for time lines (docs/STORY.md → "From the command
//! line and the agent"): `get_timeline` reads one, or says which story files there
//! are; `set_timeline` changes one, or writes one from shots in words;
//! `timeline_strip` plays one on its own and takes pictures of it; `play_timeline`
//! plays, holds and moves one in the running game.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public
//! name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

/// What each of the four answers. Free with `deinit`.
pub const TimelineAnswer = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was done, in words ("" when it was).
    refused: []const u8 = "",
    /// The answer, in words.
    text: []const u8 = "",
    /// The time line's file, from the project's folder.
    path: []const u8 = "",
    /// The picture of a strip, from the project's folder; "" for none.
    picture: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,

    pub fn deinit(self: TimelineAnswer) void {
        api.freeArena(self.arena);
    }
};

pub const GetTimelineRequest = struct {
    /// `intro`, or the file's path. "" says which time lines, conversations and
    /// quests the project has, and who plays them.
    name: []const u8 = "",
    /// Say what is on at this moment, in seconds, instead of the rows.
    at: ?f64 = null,
    /// The rows of this list alone (`keys`).
    list: []const u8 = "",
    /// Rows from this one on, in the order of time.
    from: u32 = 0,
    /// Every row, however many.
    detail: bool = false,
    /// Say what a row of this list can hold instead (`shots`), or a whole `file`.
    fields: []const u8 = "",
};

/// One change of a time line's file.
pub const TimelineEdit = struct {
    pub const Op = enum { set, add, remove };

    op: Op = .set,
    /// `keys[3].at`, `shots[yard]`, `keys` to add to, `length`.
    path: []const u8,
    value: std.json.Value = .null,
    /// The value as somebody typed it in a shell, in place of `value`: JSON, or a
    /// word, which is text.
    typed: ?[]const u8 = null,
};

pub const SetTimelineRequest = struct {
    /// `intro`, or the file's path; one that is not there is made.
    name: []const u8,
    /// The shots in words, one a line: they take the place of the file's.
    shots: []const u8 = "",
    /// What to change, after the shots. All of it is done, or none.
    edits: []const TimelineEdit = &.{},
    /// One `edit:` checkpoint afterwards: what a person's own doors ask for.
    checkpoint: bool = false,
};

pub const TimelineStripRequest = struct {
    name: []const u8,
    /// The moments, in seconds; none takes them by the shots.
    at: []const f64 = &.{},
    /// How many pictures, evenly over its length; 0 takes them by the shots.
    count: u32 = 0,
    width: u32 = 480,
    height: u32 = 270,
    /// Where the picture goes, from the project's folder; "" is
    /// `.zigame/timelines/<name>.png`.
    out: []const u8 = "",
    /// A person's own door may write anywhere.
    allow_outside_project: bool = false,
    /// False plays it and takes no pictures.
    pictures: bool = true,
};

/// Most pictures on one strip, and the largest side of one.
pub const max_strip_pictures: usize = 24;
pub const max_strip_side: u32 = 1920;

pub const PlayTimelineRequest = struct {
    pub const Action = enum { play, pause, @"resume", skip, stop, seek };

    /// `intro`, the file's path, or the entity that plays it.
    name: []const u8,
    action: Action = .play,
    /// Seconds into it: where `play` begins, and where `seek` goes.
    at: ?f64 = null,
    speed: ?f64 = null,
};
