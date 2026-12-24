//! **Talk** — a conversation from a file (docs/STORY.md → "Talk"):
//! `talks/<name>.talk.json` says who says what, what the players may answer and
//! where each answer leads; this says which line is on.
//!
//! What everybody hears and sees comes from the file and these few fields, so a
//! save, a rollback and a player who joins late all find the conversation where
//! it is. In a match run in state sync the host decides which line is on and
//! what may be answered; a guest's machine shows it.
//!
//! It may sit on whoever speaks, on an entity of its own, or beside a
//! `Timeline`. The runner is `story/talk_runner.zig`.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const input = @import("../scripting/input.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Bytes of a file's path, the NUL included.
pub const path_capacity: usize = 128;
/// Players who may answer.
pub const max_players: usize = input.max_players;
/// Most answers to one line (`talk_file.max_choices`).
pub const max_choices: usize = 8;
/// Rows of one file that are said or offered once (`talk_file.max_onces`).
pub const max_onces: usize = 128;
/// Letters `said` takes: four rows each.
const said_letters: usize = max_onces / 4;
/// Nobody's answer.
pub const no_pick: u8 = 255;

pub const State = enum(u8) {
    /// Nobody speaks.
    off = 0,
    /// A line is on.
    on = 1,
    /// The last word is said and the picture is on its way back to the player's.
    leaving = 2,
};

/// What a camera saw, kept to glide from.
pub const Picture = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    fov: f32 = 45,
    focus: f32 = 10,
    blur: f32 = 0,
    flat: f32 = 0,
    shape: f32 = 4.0 / 3.0,
    film: f32 = 1,
    look: u32 = @import("../ecs/world.zig").null_entity,
    /// What of it is the hand that held the camera, or a shake.
    swing: [3]f32 = .{ 0, 0, 0 },
    lean: [4]f32 = .{ 0, 0, 0, 1 },
};

pub const Talk = struct {
    /// The file it speaks.
    file: [path_capacity]u8 = @splat(0),
    file_len: u8 = 0,
    /// `on` in a scene starts it with the game.
    state: State = .off,
    /// The line that is on, counted from 0 as the file lists them. Below 0 it
    /// has yet to begin: −1 from the top, −2 from the second line on.
    line: i32 = -1,
    /// Seconds that line has been on.
    time: f64 = 0,
    /// The answers offered now, a bit each: the host says, for everybody.
    offered: i32 = 0,
    /// The players who are done with the line, a bit each.
    ready: i32 = 0,
    /// Which answer each player is on, a digit each.
    focus: [max_players + 1]u8 = @splat(0),
    focus_len: u8 = 0,
    /// Which rows with `once` are used up, in hex.
    said: [said_letters + 1]u8 = @splat(0),
    said_len: u8 = 0,

    /// Runtime only (never serialised), with everything below: what the last
    /// step left. A line that is not the one it left was set by somebody else,
    /// by a load or by the network.
    seen_state: State = .off,
    seen_line: i32 = -1,
    seen_file: u64 = 0,
    /// What each player answered.
    picked: [max_players]u8 = @splat(no_pick),
    /// How long each player has held the button that hurries it, seconds.
    held: [max_players]f32 = @splat(0),
    /// The players who asked for that, a bit each.
    asked: u32 = 0,
    /// It goes on to the next answer, or its end, at once.
    hurried: bool = false,
    /// The clip a line begins with has played.
    clip_done: bool = false,
    /// Seconds its camera has had the picture, below 0 while it has not.
    filmed: f32 = -1,
    /// The line that picture is of.
    filmed_line: i32 = -1,
    /// The last picture it took; what of it is its own, before any of the
    /// player's was mixed in; and the one it glides from.
    picture: Picture = .{},
    own: Picture = .{},
    from: Picture = .{},
    /// How long that glide takes, seconds, and how far it is.
    glide: f32 = 0,
    glided: f32 = 0,
    /// The picture was back at the player's own when it was over.
    landed: bool = false,

    pub fn getFile(self: *const Talk) []const u8 {
        return self.file[0..self.file_len];
    }

    pub fn setFile(self: *Talk, path: []const u8) void {
        const length = @min(path.len, self.file.len - 1);
        @memcpy(self.file[0..length], path[0..length]);
        @memset(self.file[length..], 0);
        self.file_len = @intCast(length);
    }

    /// The line that is on, as an index, or null before the first.
    pub fn current(self: *const Talk) ?usize {
        return if (self.state == .on and self.line >= 0) @intCast(self.line) else null;
    }

    /// Whether answer `choice` is offered now.
    pub fn isOffered(self: *const Talk, choice: usize) bool {
        return choice < max_choices and self.offered & (@as(i32, 1) << @intCast(choice)) != 0;
    }

    /// The answer player `player` (from 0) is on, or null when none is offered.
    pub fn focusOf(self: *const Talk, player: usize) ?u8 {
        if (self.offered == 0) return null;
        const kept: usize = if (player < self.focus_len and self.focus[player] >= '0') self.focus[player] - '0' else 0;
        for (0..max_choices) |step| {
            const choice = (kept + step) % max_choices;
            if (self.isOffered(choice)) return @intCast(choice);
        }
        return null;
    }

    pub fn setFocus(self: *Talk, player: usize, choice: u8) void {
        if (player >= max_players or choice >= max_choices) return;
        while (self.focus_len <= player) : (self.focus_len += 1) self.focus[self.focus_len] = '0';
        self.focus[player] = '0' + choice;
    }

    /// Put a player on the next answer that is offered, up (−1) or down (1).
    pub fn moveFocus(self: *Talk, player: usize, way: i8) void {
        var choice: i32 = self.focusOf(player) orelse return;
        while (true) {
            choice += way;
            if (choice < 0 or choice >= max_choices) return;
            if (self.isOffered(@intCast(choice))) return self.setFocus(player, @intCast(choice));
        }
    }

    /// Whether the row with this bit was said, or answered, already.
    pub fn wasSaid(self: *const Talk, once: u8) bool {
        const letter = once / 4;
        if (letter >= self.said_len) return false;
        const digit = std.fmt.charToDigit(self.said[letter], 16) catch return false;
        return digit & (@as(u8, 1) << @intCast(once % 4)) != 0;
    }

    pub fn noteSaid(self: *Talk, once: u8) void {
        const letter = once / 4;
        if (letter >= said_letters) return;
        while (self.said_len <= letter) : (self.said_len += 1) self.said[self.said_len] = '0';
        const digit = std.fmt.charToDigit(self.said[letter], 16) catch 0;
        self.said[letter] = std.fmt.digitToChar(digit | (@as(u8, 1) << @intCast(once % 4)), .lower);
    }

    /// A new line: nobody has answered it, and nobody is done with it.
    pub fn openLine(self: *Talk) void {
        self.time = 0;
        self.ready = 0;
        self.offered = 0;
        self.focus_len = 0;
        self.focus = @splat(0);
        self.picked = @splat(no_pick);
        self.clip_done = false;
    }

    /// Nobody asks for it to hurry any more.
    pub fn forgetHurry(self: *Talk) void {
        self.held = @splat(0);
        self.asked = 0;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "file", .display_name = "File", .field_type = .string, .len_field = "file_len", .tooltip = "The conversation: a JSON file under talks/ (talks/gate.talk.json)." },
    .{ .name = "state", .display_name = "State", .field_type = .enum_field, .tooltip = "on starts it (in a scene, with the game); leaving is set while the picture goes back to the player; off is nobody speaking." },
    .{ .name = "line", .display_name = "Line", .field_type = .int, .omit_default = true, .tooltip = "The line that is on, counted from 0 as the file lists them; -1 begins at the top." },
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = 0.0, .max = 3600.0, .omit_default = true, .tooltip = "Seconds that line has been on. Set by the engine." },
    .{ .name = "offered", .display_name = "Offered", .field_type = .int, .omit_default = true, .tooltip = "The answers offered now, a bit each. Set by the engine." },
    .{ .name = "ready", .display_name = "Ready", .field_type = .int, .omit_default = true, .tooltip = "The players who are done with the line, a bit each. Set by the engine." },
    .{ .name = "focus", .display_name = "Focus", .field_type = .string, .len_field = "focus_len", .omit_default = true, .tooltip = "Which answer each player is on, a digit each. Set by the engine." },
    .{ .name = "said", .display_name = "Said", .field_type = .string, .len_field = "said_len", .omit_default = true, .tooltip = "Which rows with once are used up, in hex. Empty it to hear them again." },
};

pub const meta = component_meta.describe(Talk, .{
    .name = "Talk",
    .also = "dialogue dialog conversation speech npc choices story",
    .category = "Game",
    .description = "Speaks a conversation file: lines, answers picked with keys, a pad or the mouse, conditions and effects on the game's variables, and a camera of its own.",
}, &fields);

test {
    _ = @import("talk_tests.zig");
}
