//! **Timeline** — plays a scene from a file (docs/STORY.md → "Time lines"):
//! `timelines/<name>.timeline.json` says which camera sees what, who moves
//! where, what is heard, and when; this says where its clock is.
//!
//! What the file does to the world depends on the file and `time` alone, so
//! everything worth keeping is one number: a save, a rollback, a player who
//! joins late and a jump to the end all come out the same. In a match run in
//! state sync the host's clock is the clock, and every machine plays the file
//! by it.
//!
//! A time line with shots films through its own entity: give it an entity of
//! its own (the engine adds the `Transform` and the `Camera` it films with).
//! That camera is on while a shot is, over every other camera, and off when
//! the picture goes back to the player's.
//!
//! The runner is `story/timeline_runner.zig`.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const input = @import("../scripting/input.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Bytes of a file's path, the NUL included.
pub const path_capacity: usize = 128;
/// Bytes of an action's name, the NUL included.
pub const action_capacity: usize = 32;
/// How fast its clock can run, either way.
pub const max_speed: f32 = 20;
/// Players whose hold on the skip button is kept.
pub const max_players: usize = input.max_players;

pub const State = enum(u8) {
    /// It does nothing: not started, or stopped by the game.
    stopped = 0,
    /// Its clock runs.
    playing = 1,
    /// Its clock stands still, and what it does to the world stays.
    paused = 2,
    /// It has played to its end, and the world is as it left it.
    done = 3,
};

/// What skipping does.
pub const Skip = enum(u8) {
    /// It can't be skipped.
    no = 0,
    /// The rest is played at once, unseen: the world is what it would have
    /// been, falling crates and scripts included. In a match it jumps.
    run = 1,
    /// The clock goes to the end: everything the file does is done, and the
    /// rest of the world has not moved on meanwhile.
    jump = 2,
};

/// Who has to want it skipped.
pub const SkipBy = enum(u8) {
    /// One player is enough.
    any = 0,
    /// Every player in the match.
    all = 1,
    /// The host's own player (`hostOf`).
    host = 2,
};

/// Whose word is the host's, a bit of `here`: the first player who is there. A host who
/// plays is always that one; on a server nobody plays at the first seat may be empty.
pub fn hostOf(here: u32) u32 {
    return here & (~here +% 1);
}

pub const Timeline = struct {
    /// The file it plays.
    file: [path_capacity]u8 = @splat(0),
    file_len: u8 = 0,
    /// `playing` in a scene starts it with the game.
    state: State = .stopped,
    /// Seconds into it.
    time: f64 = 0,
    /// How fast the clock runs; below 0 it runs back to the start.
    speed: f32 = 1,
    /// Start again at the end.
    loop: bool = false,
    /// Stay on the last picture at the end, until it is stopped.
    hold: bool = false,
    /// The players' own actions do nothing while it films.
    takes_input: bool = true,
    skip: Skip = .run,
    skip_by: SkipBy = .any,
    /// The action that skips it, held for `skip_seconds`.
    skip_action: [action_capacity]u8 = component_meta.fixedString(action_capacity, "ui_back"),
    skip_action_len: u8 = "ui_back".len,
    skip_seconds: f32 = 0.6,
    /// Its camera's priority over the others while a shot is on.
    priority: i32 = 1000,
    /// Its clock stands still until the talk it started is over. Set by the engine.
    waiting: bool = false,

    /// Runtime only (never serialised), with everything below: what the last
    /// step left. A clock, a state or a file that is not what it left was set by
    /// somebody else, by a load or by the network: who is there and what is on
    /// is then put right, not told again.
    seen_time: f64 = -1,
    seen_state: State = .stopped,
    seen_file: u64 = 0,
    /// The time of the last picture its camera took, below 0 for none.
    pictured: f64 = -1,
    /// The rest is being played unseen.
    skipping: bool = false,
    /// How long each player has held the skip button, seconds.
    held: [max_players]f32 = @splat(0),
    /// The players who asked for the skip, a bit each.
    asked: u32 = 0,
    /// A saved game has just put it back: whoever the save holds itself is where
    /// the save says.
    loaded: bool = false,
    /// Which of those that are on began last, for whose picture it is: the highest.
    /// 0 until that is asked.
    began: u32 = 0,

    pub fn getFile(self: *const Timeline) []const u8 {
        return self.file[0..self.file_len];
    }

    pub fn setFile(self: *Timeline, path: []const u8) void {
        self.file_len = store(&self.file, path);
    }

    pub fn getSkipAction(self: *const Timeline) []const u8 {
        return self.skip_action[0..self.skip_action_len];
    }

    pub fn setSkipAction(self: *Timeline, action: []const u8) void {
        self.skip_action_len = store(&self.skip_action, action);
    }

    /// Whether it does anything to the world this step.
    pub fn isOn(self: *const Timeline) bool {
        return self.state == .playing or self.state == .paused;
    }

    /// Put the clock at `seconds`. What lies between is not told: the world is
    /// put as it is at that moment.
    pub fn seek(self: *Timeline, seconds: f64) void {
        self.time = seconds;
        self.waiting = false;
    }

    /// Play from the start, or back from the end for one that runs backwards.
    pub fn restart(self: *Timeline, length: f64) void {
        self.seek(if (self.speed < 0) length else 0);
        self.state = .playing;
        self.seen_state = .stopped;
        self.skipping = false;
        self.forgetSkip();
    }

    /// Nobody is asking for the skip any more.
    pub fn forgetSkip(self: *Timeline) void {
        self.held = @splat(0);
        self.asked = 0;
    }

    /// How far the skip is held, 0 to 1: the furthest of the players'.
    pub fn skipProgress(self: *const Timeline) f32 {
        if (self.skip == .no) return 0;
        var most: f32 = 0;
        for (self.held) |seconds| most = @max(most, seconds);
        return if (self.skip_seconds > 0) @min(most / self.skip_seconds, 1) else @min(most * 60, 1);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "file", .display_name = "File", .field_type = .string, .len_field = "file_len", .tooltip = "The time line: a JSON file under timelines/ (timelines/intro.timeline.json)." },
    .{ .name = "state", .display_name = "State", .field_type = .enum_field, .tooltip = "playing starts it (in a scene, with the game); paused keeps its picture; stopped takes the camera away and leaves the rest where it is; done is set at its end." },
    // No most: a number with one is rounded on its way to a guest, who would stand
    // a hair before the shot the host stands at.
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = 0.0, .speed = 0.05, .omit_default = true, .tooltip = "Seconds into it. Everything the file does depends on this alone." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = -max_speed, .max = max_speed, .speed = 0.05, .omit_default = true, .tooltip = "How fast the clock runs; below 0 it runs back to the start." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .bool, .omit_default = true, .tooltip = "Start again at the end." },
    .{ .name = "hold", .display_name = "Hold", .field_type = .bool, .omit_default = true, .tooltip = "Stay on the last picture at the end, until it is stopped." },
    .{ .name = "takes_input", .display_name = "Takes Input", .field_type = .bool, .omit_default = true, .tooltip = "The players' own actions do nothing while it films." },
    .{ .name = "skip", .display_name = "Skip", .field_type = .enum_field, .omit_default = true, .tooltip = "no: it can't be skipped. run: the rest is played at once, unseen, so the world is what it would have been. jump: the clock goes to the end and only what the file does is done." },
    .{ .name = "skip_by", .display_name = "Skip By", .field_type = .enum_field, .omit_default = true, .tooltip = "Who has to want it: any player, all of them, or the host's." },
    .{ .name = "skip_action", .display_name = "Skip Action", .field_type = .string, .len_field = "skip_action_len", .omit_default = true, .tooltip = "The input action that skips it." },
    .{ .name = "skip_seconds", .display_name = "Skip Hold", .field_type = .float, .min = 0.0, .max = 5.0, .speed = 0.05, .omit_default = true, .tooltip = "Seconds that action is held before it counts." },
    .{ .name = "priority", .display_name = "Priority", .field_type = .int, .omit_default = true, .tooltip = "Its camera's priority over the others while a shot is on." },
    .{ .name = "waiting", .display_name = "Waiting", .field_type = .bool, .omit_default = true, .tooltip = "Its clock stands still until the talk it started is over. Set by the engine." },
};

pub const meta = component_meta.describe(Timeline, .{
    .name = "Timeline",
    .also = "cutscene cinematic film movie sequence story",
    .category = "Animation",
    .description = "Plays a cutscene from a time line file: cameras, moves, clips, sounds, subtitles and events on one clock. Skipped, saved or joined late, it leaves the same world.",
}, &fields);

fn store(buffer: []u8, text: []const u8) u8 {
    const length = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..length], text[0..length]);
    @memset(buffer[length..], 0);
    return @intCast(length);
}

test {
    _ = @import("timeline_tests.zig");
}
