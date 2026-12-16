//! **Training mode** (roadmap Phase 24, docs/FIGHTING.md → "Training mode"):
//! a move's frame data measured by playing it, the live frame-advantage
//! readout, and the dummy — stand, crouch, block everything, or play back
//! what a person recorded on it.
const std = @import("std");
const motion = @import("motion.zig");
const frame_data = @import("frame_data.zig");
const match_mod = @import("match.zig");

const Match = match_mod.Match;
const Moveset = frame_data.Moveset;
const Input = match_mod.Input;

/// A move's frame data as the simulation actually plays it.
pub const Measured = struct {
    /// The first frame (1 = the press) a hit or throw box is out.
    startup: u16 = 0,
    /// Frames from the first active frame to the last one.
    active: u16 = 0,
    /// Frames after the last active one before the fighter can act.
    recovery: u16 = 0,
    /// Frames from the press until the fighter can act, not counting that frame.
    total: u16 = 0,
};

/// The inputs that perform `command` on a fighter facing right: each step's
/// direction for one frame (a charge for its hold), inserting a neutral frame
/// between consecutive identical directions (double-tap dashes like `66`, `44`),
/// and the button with the last step.
pub fn commandInputs(command: motion.Command, out: []Input) []Input {
    var count: usize = 0;
    var last_stick: motion.Stick = .{};
    var prev_dir: motion.Direction = 5;
    for (command.steps, 0..) |step, index| {
        const dir = firstDirection(step.directions);
        if (index > 0 and dir == prev_dir and dir != 5) {
            if (count == out.len) return out[0..count];
            out[count] = .{};
            count += 1;
        }
        prev_dir = dir;
        last_stick = stickOf(dir);
        const frames: usize = @max(1, step.min_hold);
        const is_last = index + 1 == command.steps.len;
        // A command normal reads its direction on the press frame itself.
        const repeat = if (is_last and command.press_window == 0) frames - 1 else frames;
        for (0..repeat) |_| {
            if (count == out.len) return out[0..count];
            out[count] = .{ .stick = last_stick };
            count += 1;
        }
    }
    if (count < out.len) {
        out[count] = .{ .stick = last_stick, .buttons = command.buttons };
        count += 1;
    }
    return out[0..count];
}

fn firstDirection(directions: u16) motion.Direction {
    // Prefer the plain direction of a set (6 over 3 and 9, 2 over 1 and 3).
    for ([_]motion.Direction{ 2, 4, 6, 8, 1, 3, 7, 9, 5 }) |dir| {
        if (directions & motion.bit(dir) != 0) return dir;
    }
    return 5;
}

/// A numpad direction as a stick for a fighter facing right.
pub fn stickOf(dir: motion.Direction) motion.Stick {
    return .{
        .up = dir >= 7,
        .down = dir <= 3,
        .left = dir == 1 or dir == 4 or dir == 7,
        .right = dir == 3 or dir == 6 or dir == 9,
    };
}

/// A numpad direction as a stick for a fighter facing `facing`.
pub fn stickFacing(dir: motion.Direction, facing: motion.Facing) motion.Stick {
    var stick = stickOf(dir);
    if (facing == .left) std.mem.swap(bool, &stick.left, &stick.right);
    return stick;
}

/// **Measure** move `index` of `set`: a lone fighter (the other far out of
/// reach) performs its command from neutral and every frame is watched.
pub fn measure(set: *const Moveset, index: u8) Measured {
    const move = set.moves[index];
    var stage: match_mod.Stage = .{ .half_width = 1_000_000, .max_distance = 2_000_000, .start_distance = 1_000_000 };
    stage.start_distance = 1_000_000;
    var fight = Match.start(.{ set, set }, stage);
    // A full meter, so a super is measured like any other move.
    fight.fighters[0].state.meter = set.meter_max;
    const sets = [2]*const Moveset{ set, set };
    // A few neutral frames so the buffer is not young.
    for (0..4) |_| fight.step(sets, .{ .{}, .{} });
    if (move.from.airborne and !move.from.standing and !move.from.crouching) {
        // Jump first, then press at the top.
        fight.step(sets, .{ .{ .stick = stickOf(8) }, .{} });
        for (0..6) |_| fight.step(sets, .{ .{}, .{} });
    }
    var inputs_buffer: [64]Input = undefined;
    const inputs = commandInputs(move.command, &inputs_buffer);
    var result: Measured = .{};
    var frame: u16 = 0;
    var started = false;
    var last_active: u16 = 0;
    var step_index: usize = 0;
    // Bounded in STEPS, not only in frames since the move began: a move the
    // fighter can never start (too little meter, an air-only throw, a command
    // an earlier move answers first) left `frame` at 0 and the read-only
    // `fighter_frames` tool looping forever (2026-11-18).
    const step_limit: usize = inputs.len + max_measured_frames + 64;
    while (frame < max_measured_frames and step_index < step_limit) {
        const input: Input = if (step_index < inputs.len) inputs[step_index] else .{};
        // A crouching move keeps down held until it is over.
        var held = input;
        if (step_index >= inputs.len and move.from.crouching and !move.from.standing) held.stick = stickOf(2);
        step_index += 1;
        fight.step(sets, .{ held, .{} });
        const state = fight.fighters[0].state;
        if (!started) {
            if (state.action == .attack and state.move == index) {
                started = true;
                frame = 1;
            } else continue;
        } else frame += 1;
        if (state.move == index and match_mod.attacking(state, set)) {
            if (result.startup == 0) result.startup = frame;
            last_active = frame;
        }
        if (state.action != .attack or state.move != index) {
            // A move settles to neutral at the end of its last frame.
            result.total = frame;
            break;
        }
    }
    // A move longer than the measure (or one cut off) ends where it was cut.
    if (started and result.total == 0) result.total = @max(frame, last_active);
    if (result.startup != 0) {
        result.active = last_active - result.startup + 1;
        result.recovery = result.total -| last_active;
    } else result.recovery = result.total;
    return result;
}

/// The most frames one move is measured for.
pub const max_measured_frames: u16 = 1000;

/// **The frame-advantage readout**: after a hit or a block, the frames the
/// defender stays stuck minus the frames the attacker does, counted as the
/// match plays (hit-stop does not count).
pub const Advantage = struct {
    watching: bool = false,
    attacker: u1 = 0,
    frames: u32 = 0,
    attacker_ready: u32 = 0,
    defender_ready: u32 = 0,
    /// The last measured advantage (positive: the attacker acts first).
    last: ?i32 = null,

    /// Call once after every `Match.step`.
    pub fn observe(self: *Advantage, fight: *const Match) void {
        for (fight.frameEvents()) |event| {
            if (event.kind == .hit or event.kind == .block) {
                self.* = .{ .watching = true, .attacker = event.attacker, .last = self.last };
                return;
            }
        }
        if (!self.watching or fight.hitstop > 0) return;
        self.frames += 1;
        const attacker = fight.fighters[self.attacker].state;
        const defender = fight.fighters[1 - self.attacker].state;
        if (self.attacker_ready == 0 and attacker.actionable()) self.attacker_ready = self.frames;
        if (self.defender_ready == 0 and defender.actionable()) self.defender_ready = self.frames;
        if (self.attacker_ready != 0 and self.defender_ready != 0) {
            self.last = @as(i32, @intCast(self.defender_ready)) - @as(i32, @intCast(self.attacker_ready));
            self.watching = false;
        }
        if (self.frames > 600) self.watching = false;
    }
};

/// Frames a dummy recording holds (10 s at 60 Hz).
pub const max_recording: usize = 600;

/// **The training dummy.**
pub const Dummy = struct {
    pub const Mode = enum(u8) { stand, crouch, jump, block_all, record, playback };

    mode: Mode = .stand,
    /// Recorded frames: numpad direction (relative to facing) + buttons, so
    /// a recording plays back the same from either side.
    directions: [max_recording]motion.Direction = @splat(5),
    buttons: [max_recording]motion.Buttons = @splat(0),
    length: u16 = 0,
    cursor: u16 = 0,

    /// Start recording: what `live` says from now on is kept.
    pub fn startRecording(self: *Dummy) void {
        self.mode = .record;
        self.length = 0;
    }

    /// Play the recording back from its start, looping.
    pub fn startPlayback(self: *Dummy) void {
        self.mode = .playback;
        self.cursor = 0;
    }

    /// This frame's input for the dummy, fighter `index` of `fight`. `live`
    /// is the controls a person drives it with while recording.
    pub fn input(self: *Dummy, fight: *const Match, sets: [2]*const Moveset, index: u1, live: Input) Input {
        const facing = fight.fighters[index].state.facing;
        switch (self.mode) {
            .stand => return .{},
            .crouch => return .{ .stick = stickFacing(2, facing) },
            .jump => return .{ .stick = stickFacing(8, facing) },
            .block_all => {
                // Hold back while the other one attacks — low against a low —
                // and stand still otherwise, so the dummy never walks away.
                const attacker = fight.fighters[1 - index].state;
                if (attacker.action != .attack or attacker.move == match_mod.no_move) return .{};
                const dir: motion.Direction = if (sets[1 - index].moves[attacker.move].hit.guard == .low) 1 else 4;
                return .{ .stick = stickFacing(dir, facing) };
            },
            .record => {
                if (self.length < max_recording) {
                    self.directions[self.length] = motion.direction(live.stick, facing);
                    self.buttons[self.length] = live.buttons;
                    self.length += 1;
                }
                return live;
            },
            .playback => {
                if (self.length == 0) return .{};
                const at = self.cursor;
                self.cursor = (self.cursor + 1) % self.length;
                return .{ .stick = stickFacing(self.directions[at], facing), .buttons = self.buttons[at] };
            },
        }
    }
};

test {
    _ = @import("training_tests.zig");
}
