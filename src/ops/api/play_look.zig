//! The ops contract's types for `play_look`: a drive through the game in one call
//! (docs/TESTING.md → "Play and look in one call"). A list of moments, each some input, the
//! frames to step and what to bring back; one answer with a row for each and the pictures.
//! An agent that called `inject_input`, `step`, `screenshot` and `events` in turn wrote four
//! calls and re-read four answers for every moment it wanted to see.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`. The short text form of a moment and of an input (the command
//! line, `/play_look`, the tool's `input` strings) is read here too, so every door reads it
//! the same way.
const std = @import("std");
const api = @import("../api.zig");

const Allocator = std.mem.Allocator;
const freeArena = api.freeArena;

/// The most moments one call holds.
pub const max_look_moments: usize = 24;

/// The most pictures one call renders.
pub const max_look_pictures: usize = 16;

/// The most memory the pictures of one sheet take: they wait for it uncompressed.
/// Sixteen of 3840 x 2160 fit.
pub const max_look_sheet_bytes: u64 = 512 << 20;

/// How long a moment with `until` and no `frames` waits: ten seconds of game time.
pub const default_until_frames: u32 = 600;

/// Where the drive begins.
pub const PlayLookFrom = enum {
    /// Stop, then Play, held at frame 0: the same moments give the same frames every time.
    start,
    /// The run as it stands (one that is stopped is started).
    here,
};

/// `play_look`: the moments, in order.
pub const PlayLookRequest = struct {
    moments: []const PlayMoment,
    from: PlayLookFrom = .start,
    /// How the game is left. Null: stopped after a drive from the start, and as it
    /// was found after one from here.
    end: ?api.PlayState = null,
    width: u32 = 640,
    height: u32 = 360,
    /// Every picture on one labelled sheet instead of a file each.
    sheet: bool = false,
    /// Where the pictures go, without the extension: `<out>-1.png`, `<out>-2-editor.png`,
    /// `<out>-sheet.png`. Inside the project, unless `allow_outside_project`.
    out: []const u8,
    /// The command line's `--out`: a path anywhere.
    allow_outside_project: bool = false,
};

/// One moment: input, then frames, then a look.
pub const PlayMoment = struct {
    /// What the picture is called ("" its number alone).
    name: []const u8 = "",
    /// Queued before the first frame, in order.
    input: []const api.InjectInputRequest = &.{},
    /// Frames to step. Null: 1, or `default_until_frames` with `until`.
    frames: ?u32 = null,
    /// Stop on the frame this happens: a kind of the event trace (`trigger_enter`), an
    /// event a script emits, or a variable that changed. "" steps every frame.
    until: []const u8 = "",
    /// The cameras to picture afterwards: `game`, `editor`, or a saved view's name or slot.
    look: []const []const u8 = &.{"game"},
    /// Fields to read afterwards: `Hero 1.Transform.position`, `12.Health.value`,
    /// `Hero 1.Transform`, `vars.score`.
    read: []const []const u8 = &.{},
    /// The frame's cost and what it drew.
    perf: bool = false,

    /// How many frames it steps at most.
    pub fn frameLimit(self: PlayMoment) u32 {
        return self.frames orelse if (self.until.len > 0) default_until_frames else 1;
    }
};

/// One thing that happened during a moment, however often.
pub const PlayLookEvent = struct {
    /// `trigger_enter Goal`, a script's `item_box`, `score = 3`.
    what: []const u8,
    count: u32,
    /// The frame it first happened on.
    frame: u64,
};

/// A warning or an error the log took during a moment.
pub const PlayLookLog = struct { level: []const u8, text: []const u8, count: u32 };

/// One field, as its JSON; `value` says why when there is none to read.
pub const PlayLookRead = struct { what: []const u8, value: []const u8 };

/// What the moment cost.
pub const PlayLookPerf = struct {
    /// The mean tick of this moment's frames.
    ms_per_frame: f64,
    /// The worst of them.
    worst_frame_ms: f64,
    /// What the moment's last frame draws from the game camera. Null: nothing here can draw it.
    draw_calls: ?u32 = null,
    triangles: ?u64 = null,
    entities: u32,
};

/// One picture: the camera it was taken from and its file ("" when it is on the sheet).
pub const PlayLookPicture = struct { camera: []const u8, path: []const u8 };

/// One moment of the answer.
pub const PlayLookRow = struct {
    name: []const u8,
    /// The frame the moment ended on, counted from Play.
    frame: u64,
    /// Frames it stepped.
    stepped: u32,
    /// Whether `until` happened; null when the moment had none.
    until_met: ?bool = null,
    until: []const u8 = "",
    events: []const PlayLookEvent = &.{},
    logs: []const PlayLookLog = &.{},
    reads: []const PlayLookRead = &.{},
    perf: ?PlayLookPerf = null,
    pictures: []const PlayLookPicture = &.{},
};

/// What `play_look` did. Free with `deinit`.
pub const PlayLookResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// The moments that ran, the failed one included.
    rows: []const PlayLookRow = &.{},
    /// How many were asked for.
    asked: usize = 0,
    /// The frame the drive began on.
    first_frame: u64 = 0,
    /// How the game was left.
    play_state: api.PlayState = .stopped,
    /// The contact sheet's file, and its columns ("" without one).
    sheet: []const u8 = "",
    sheet_columns: u32 = 0,
    /// Whether a picture lacks light that the scene asks for (`ScreenshotRequest.lacks_light`).
    lacks_light: bool = false,
    /// The moment that failed, from 0; null when all ran or nothing did.
    failed: ?usize = null,
    /// Why it failed, or why nothing ran ("" when all went well).
    problem: []const u8 = "",

    /// Free everything it holds.
    pub fn deinit(self: PlayLookResult) void {
        freeArena(self.arena);
    }
};

// ─── The short text form ─────────────────────────────────────────────

pub const TextError = error{ BadMoment, OutOfMemory };

/// **One input as a word**: `jump` (down for one frame), `jump:20` (twenty), `up:hold`,
/// `up:release`, `key:F9`, `key:Left Shift:hold`, `gamepad_button:south`. The word before
/// the first colon is a kind when it names one that needs no number of its own; an axis
/// and the pointer are `inject_input`'s own arguments. Null: not one of these.
pub fn parseInput(text: []const u8) ?api.InjectInputRequest {
    var request: api.InjectInputRequest = .{ .kind = .action };
    var rest = std.mem.trim(u8, text, " \t");
    if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
        if (std.meta.stringToEnum(api.InputKind, rest[0..colon])) |kind| {
            switch (kind) {
                .mouse_move, .gamepad_axis, .action_axis => return null,
                else => {},
            }
            request.kind = kind;
            rest = rest[colon + 1 ..];
        }
    }
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| {
        const how = rest[colon + 1 ..];
        if (std.meta.stringToEnum(api.InputPhase, how)) |phase| {
            request.phase = phase;
        } else {
            request.frames = std.fmt.parseInt(u32, how, 10) catch return null;
            if (request.frames == 0) return null;
        }
        rest = rest[0..colon];
    }
    if (rest.len == 0) return null;
    request.name = rest;
    return request;
}

/// **One moment as a line of words**, what `zigame play-look` and `/play_look` take: a
/// number is the frames, `until=goal`, `look=game,editor` (`look=none`),
/// `read="Hero 1.Transform.position"`, `name=landing` and `perf` are what they say, and
/// any other word is an input (`parseInput`). A word in double quotes keeps its spaces.
/// `bad` is the word that was none of these.
pub fn parseMoment(arena: Allocator, text: []const u8, bad: *[]const u8) TextError!PlayMoment {
    var moment: PlayMoment = .{};
    var input: std.ArrayList(api.InjectInputRequest) = .empty;
    var read: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (try nextWord(arena, text, &at)) |word| {
        bad.* = word;
        if (std.fmt.parseInt(u32, word, 10)) |frames| {
            if (moment.frames != null) return error.BadMoment;
            moment.frames = frames;
        } else |_| if (valueOf(word, "until=")) |value| {
            moment.until = value;
        } else if (valueOf(word, "name=")) |value| {
            moment.name = value;
        } else if (valueOf(word, "read=")) |value| {
            try read.append(arena, value);
        } else if (valueOf(word, "look=")) |value| {
            moment.look = try cameraList(arena, value);
        } else if (std.mem.eql(u8, word, "perf")) {
            moment.perf = true;
        } else {
            try input.append(arena, parseInput(word) orelse return error.BadMoment);
        }
    }
    bad.* = "";
    moment.input = input.items;
    moment.read = read.items;
    return moment;
}

fn valueOf(word: []const u8, comptime key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, word, key) or word.len == key.len) return null;
    return word[key.len..];
}

/// `game,editor` as a list; `none` is no picture.
fn cameraList(arena: Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    if (std.mem.eql(u8, text, "none")) return &.{};
    var cameras: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, text, ',');
    while (parts.next()) |part| try cameras.append(arena, std.mem.trim(u8, part, " "));
    return cameras.items;
}

/// The next word from `at`, its quotes taken off; null at the end.
fn nextWord(arena: Allocator, text: []const u8, at: *usize) error{OutOfMemory}!?[]const u8 {
    while (at.* < text.len and std.ascii.isWhitespace(text[at.*])) at.* += 1;
    if (at.* >= text.len) return null;
    var word: std.ArrayList(u8) = .empty;
    var quoted = false;
    while (at.* < text.len) : (at.* += 1) {
        const char = text[at.*];
        if (char == '"') {
            quoted = !quoted;
        } else if (!quoted and std.ascii.isWhitespace(char)) {
            break;
        } else try word.append(arena, char);
    }
    return word.items;
}

test {
    _ = @import("play_look_tests.zig");
}
