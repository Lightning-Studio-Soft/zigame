//! The `subtitles` op's request and answer (docs/AUDIO.md -> "Subtitles").
//! Re-exported from `ops/api.zig`.
const std = @import("std");
const api = @import("../api.zig");
const asset_path = @import("../../assets/asset_path.zig");
const file = @import("../../project/subtitles.zig");

/// Where on the window the lines are.
pub const SubtitlesPlace = file.Place;

/// `subtitles`: the words of the project's sounds (`subtitles.json`), after
/// changing what the request names: all of it, or nothing with `refused`
/// saying why.
pub const SubtitlesRequest = struct {
    /// The sound: its file in the project (`assets/voice/gate.wav`).
    sound: []const u8 = "",
    /// What it says; `@key` looks the words up in `strings.json`.
    text: ?[]const u8 = null,
    /// Who says it; not said, whoever said it before. Without a sound, whom
    /// `name`, `color` and `remove` are about.
    speaker: ?[]const u8 = null,
    /// How long the words stay; 0 goes by how long they take to read.
    seconds: ?f32 = null,
    /// Seconds after the sound starts: one line among several. Null is all
    /// the sound says.
    at: ?f32 = null,
    /// Take the sound's words away (with `at` only the line that comes then),
    /// or without a sound the speaker.
    remove: bool = false,
    /// What the player reads for `speaker`; `@key` works.
    name: ?[]const u8 = null,
    /// `#rrggbb` for `speaker`.
    color: ?[]const u8 = null,
    place: ?SubtitlesPlace = null,
};

/// One line of a sound, or one that is up.
pub const SubtitleLine = struct {
    /// Seconds after the sound starts.
    at: f32 = 0,
    text: []const u8,
    speaker: []const u8 = "",
    /// 0 goes by how long it takes to read.
    seconds: f32 = 0,
};

pub const SubtitleSound = struct {
    sound: []const u8,
    /// Whether the project has no such file (yet).
    missing: bool,
    lines: []const SubtitleLine,
};

pub const SubtitleSpeaker = struct {
    /// What a line calls them by.
    speaker: []const u8,
    /// What the player reads.
    name: []const u8,
    /// `#rrggbb`: the file's, or the one they have without.
    color: []const u8,
};

/// Free it with `deinit`.
pub const Subtitles = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why the change was not made, in words; empty when it was, or when
    /// nothing was asked. The rest says how everything still is.
    refused: []const u8 = "",
    place: SubtitlesPlace = .bottom,
    speakers: []const SubtitleSpeaker = &.{},
    /// By file.
    sounds: []const SubtitleSound = &.{},
    /// The project's sounds that have no words.
    without: []const []const u8 = &.{},
    /// The lines that are up in the running game, the oldest first, as a
    /// player reads them.
    now: []const SubtitleLine = &.{},
    /// What the file has wrong, a sentence each (`zigame check`).
    problems: []const []const u8 = &.{},

    pub fn deinit(self: Subtitles) void {
        api.freeArena(self.arena);
    }

    /// The sound a request named (`gate.wav` is `assets/gate.wav`), or null
    /// when it has no words.
    pub fn soundOf(self: *const Subtitles, asked: []const u8) ?*const SubtitleSound {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, asked) orelse return null;
        for (self.sounds) |*sound| if (std.mem.eql(u8, sound.sound, path)) return sound;
        return null;
    }
};
