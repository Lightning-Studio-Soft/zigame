//! **Motion inputs** — the fighting kit's input buffer (roadmap Phase 24).
//!
//! A fighter reads its stick as a numpad direction relative to where it faces
//! (6 is forward, 4 is back, 2 is down, 5 is neutral), records every frame's
//! direction and buttons in a ring (`Buffer`), and a move's command — `236P`,
//! `623K`, `[4]6P` — is matched backwards from the current frame within timing
//! windows. Pure and deterministic: integers only, no clock but the frame, so
//! a rollback restores it by copying `Buffer` and re-running frames.
const std = @import("std");

/// A numpad direction: 1–9, 5 neutral.
pub const Direction = u4;

/// Buttons, one bit each (up to 8 per fighter).
pub const Buttons = u8;

/// The raw stick for one frame: which of the four directions are held.
pub const Stick = struct {
    up: bool = false,
    down: bool = false,
    left: bool = false,
    right: bool = false,
};

/// Which way the fighter faces: forward is +x when `right`.
pub const Facing = enum(u1) { right, left };

/// `stick` as a numpad direction relative to `facing`: holding toward the
/// opponent is always 6. Opposite directions cancel (left + right is neutral
/// horizontally), as every fighting game's SOCD rule has it.
pub fn direction(stick: Stick, facing: Facing) Direction {
    var horizontal: i8 = 0;
    if (stick.right) horizontal += 1;
    if (stick.left) horizontal -= 1;
    if (facing == .left) horizontal = -horizontal;
    var vertical: i8 = 0;
    if (stick.up) vertical += 1;
    if (stick.down) vertical -= 1;
    // Numpad: row by vertical (down 1-3, middle 4-6, up 7-9), column by horizontal.
    const row: i8 = vertical + 1; // 0, 1, 2
    const column: i8 = horizontal + 2; // 1, 2, 3
    return @intCast(row * 3 + column);
}

/// What one frame recorded.
pub const Frame = struct {
    direction: Direction = 5,
    /// Buttons down this frame.
    held: Buttons = 0,
    /// Buttons that went down this frame.
    pressed: Buttons = 0,
    /// Buttons that went up this frame (negative edge).
    released: Buttons = 0,
};

/// Frames kept: long enough for a charge (45+) and the slowest motion.
pub const capacity: usize = 64;

/// **The input buffer**: the last `capacity` frames, newest last. A plain
/// value — copying it is how a rollback saves it.
pub const Buffer = struct {
    frames: [capacity]Frame = @splat(.{}),
    /// Index of the newest frame in `frames`.
    head: usize = capacity - 1,
    /// Frames recorded since the start (saturating), so a young buffer never
    /// matches against frames that never happened.
    count: u32 = 0,
    /// The `count` of the newest frame whose press already started a move:
    /// presses on it or before it are spent, so one press starts one move.
    consumed: u32 = 0,

    /// Record one frame from the stick (already relative to facing) and the
    /// buttons held now; pressed/released come from the previous frame.
    pub fn push(self: *Buffer, dir: Direction, held: Buttons) void {
        const previous = self.at(0);
        self.head = (self.head + 1) % capacity;
        self.frames[self.head] = .{
            .direction = dir,
            .held = held,
            .pressed = held & ~previous.held,
            .released = previous.held & ~held,
        };
        self.count +|= 1;
    }

    /// The frame `back` frames ago (0 is the newest). Past what was recorded
    /// it answers a neutral, empty frame.
    pub fn at(self: *const Buffer, back: usize) Frame {
        if (back >= capacity or back >= self.count) return .{};
        return self.frames[(self.head + capacity - back) % capacity];
    }

    /// Spend the press `back` frames ago (and every press before it).
    pub fn consume(self: *Buffer, back: usize) void {
        if (back >= self.count) return;
        self.consumed = @max(self.consumed, self.count - @as(u32, @intCast(back)));
    }

    /// Whether the press `back` frames ago is already spent.
    pub fn spent(self: *const Buffer, back: usize) bool {
        if (back >= self.count) return true;
        return self.count - @as(u32, @intCast(back)) <= self.consumed;
    }
};

/// One step of a command: any of the listed directions, held for at least
/// `min_hold` frames (a charge), reached within `window` frames of the step
/// after it.
pub const Step = struct {
    /// Directions that count for this step (a bit per numpad direction 1–9).
    directions: u16,
    /// Frames the direction must be held (0 or 1: just reached). A charge is
    /// `[4]` held 40 frames.
    min_hold: u8 = 0,
    /// At most this many frames between this step and the next one.
    window: u8 = 10,
};

/// A command: its direction steps (in order), then a button press.
pub const Command = struct {
    steps: []const Step,
    /// The button that completes it (any of these bits).
    buttons: Buttons,
    /// A release of the button also completes it (negative edge).
    negative_edge: bool = false,
    /// Several buttons pressed together (a throw's `LM`): every one of them
    /// held on the press frame, at least one newly pressed.
    all_buttons: bool = false,
    /// The last step must have been reached at most this many frames before
    /// the button (a late press after 236 still counts, within reason).
    press_window: u8 = 8,
};

/// A bit for numpad direction `dir`.
pub fn bit(dir: Direction) u16 {
    return @as(u16, 1) << dir;
}

/// **Whether `command` completes on the newest frame of `buffer`.** The
/// button must go down (or up, with negative edge) on the newest frame; the
/// steps are then found walking back in time, last step first, each within
/// its window.
pub fn matches(buffer: *const Buffer, command: Command) bool {
    return matchesAt(buffer, command, 0);
}

/// **The input buffer's leniency**: the newest unspent frame within the last
/// `leniency + 1` frames on which `command` completes, as frames back (0 is
/// the newest). A press made during hit-stop, or a frame before the fighter
/// could act, still comes out when it can. Spent presses never match twice.
pub fn find(buffer: *const Buffer, command: Command, leniency: usize) ?usize {
    var back: usize = 0;
    while (back <= leniency and back < buffer.count) : (back += 1) {
        if (buffer.spent(back)) return null;
        if (matchesAt(buffer, command, back)) return back;
    }
    return null;
}

/// Whether `command` completes on the frame `press` frames back.
pub fn matchesAt(buffer: *const Buffer, command: Command, press: usize) bool {
    if (press >= buffer.count) return false;
    const frame = buffer.at(press);
    var cursor: usize = press; // frames back from the newest
    var step_index: usize = command.steps.len;
    var allowed: usize = command.press_window;
    if (command.buttons == 0) {
        // Direction-only motion (`66`, `44`, `22`): must enter the final
        // direction on `press` (rising edge) so holding it does not repeat.
        if (command.steps.len < 2) return false;
        const last_step = command.steps[command.steps.len - 1];
        if ((last_step.directions & bit(frame.direction)) == 0) return false;
        if (press + 1 < buffer.count and (last_step.directions & bit(buffer.at(press + 1).direction)) != 0) return false;
        step_index = command.steps.len - 1;
        cursor = press + 1;
        allowed = command.steps[step_index - 1].window;
    } else {
        const edge = if (command.all_buttons)
            ((frame.held & command.buttons) == command.buttons and (frame.pressed & command.buttons) != 0) or
                (command.negative_edge and (frame.released & command.buttons) != 0)
        else
            (frame.pressed & command.buttons) != 0 or
                (command.negative_edge and (frame.released & command.buttons) != 0);
        if (!edge) return false;
        if (command.steps.len == 0) return true;
    }

    // Walk back from the press looking for each step, last one first.
    while (step_index > 0) {
        step_index -= 1;
        const step = command.steps[step_index];
        // Repeated identical directions (`66`, `44`, `22`) need at least one
        // separating non-matching frame between them so holding `6` never fires `66`.
        if (step_index + 1 < command.steps.len and step.min_hold <= 1 and
            step.directions == command.steps[step_index + 1].directions)
        {
            const sep_limit = @min(cursor + allowed + 1, @min(capacity, buffer.count));
            while (cursor < sep_limit and (step.directions & bit(buffer.at(cursor).direction)) != 0) : (cursor += 1) {}
            if (cursor >= sep_limit) return false;
        }
        const found = findStep(buffer, step, cursor, allowed) orelse return false;
        cursor = found + 1;
        allowed = step.window;
    }
    return true;
}

/// The frames-back index where `step` holds, searching from `from` for at
/// most `window` frames; the charge length is checked going further back.
fn findStep(buffer: *const Buffer, step: Step, from: usize, window: usize) ?usize {
    var back = from;
    const limit = @min(from + window + 1, capacity);
    while (back < limit) : (back += 1) {
        const frame = buffer.at(back);
        if (back >= buffer.count) return null;
        if ((step.directions & bit(frame.direction)) == 0) continue;
        if (step.min_hold <= 1) return back;
        // A charge: this direction held for min_hold frames ending here.
        var held: usize = 0;
        var probe = back;
        while (probe < capacity and probe < buffer.count and (step.directions & bit(buffer.at(probe).direction)) != 0) : (probe += 1) held += 1;
        if (held >= step.min_hold) return back;
    }
    return null;
}

/// The common commands, as steps. Each direction accepts only itself: the
/// windows give the leniency.
pub const quarter_circle_forward = [_]Step{ .{ .directions = bit(2) }, .{ .directions = bit(3) }, .{ .directions = bit(6) } };
pub const quarter_circle_back = [_]Step{ .{ .directions = bit(2) }, .{ .directions = bit(1) }, .{ .directions = bit(4) } };
pub const dragon_punch = [_]Step{ .{ .directions = bit(6) }, .{ .directions = bit(2) }, .{ .directions = bit(3) } };
pub const half_circle_forward = [_]Step{ .{ .directions = bit(4) }, .{ .directions = bit(1) }, .{ .directions = bit(2) }, .{ .directions = bit(3) }, .{ .directions = bit(6) } };
/// `[4]6`: back (any of 1, 4, 7) charged for 40 frames, then forward.
pub const charge_back_forward = [_]Step{ .{ .directions = bit(1) | bit(4) | bit(7), .min_hold = 40, .window = 10 }, .{ .directions = bit(3) | bit(6) | bit(9) } };

/// Parse a command in numpad notation: `236P`, `623K`, `[4]6P`, `41236S`,
/// `5P` or `P` (a plain button), `2M` (a direction held on the press), `LM`
/// (two buttons together). The trailing letters name buttons through
/// `buttons_from.buttonBit(letter) ?Buttons`; `~` before the button letters
/// turns on negative edge.
pub fn parse(notation: []const u8, steps_out: []Step, buttons_from: anytype) error{ BadCommand, TooManySteps }!Command {
    var count: usize = 0;
    var index: usize = 0;
    while (index < notation.len) {
        const char = notation[index];
        if (char == '[') {
            // A charge: [d] held min 40 frames.
            if (index + 2 >= notation.len or notation[index + 2] != ']') return error.BadCommand;
            const dir = digit(notation[index + 1]) orelse return error.BadCommand;
            if (count == steps_out.len) return error.TooManySteps;
            steps_out[count] = .{ .directions = chargeSet(dir), .min_hold = 40, .window = 10 };
            count += 1;
            index += 3;
            continue;
        }
        if (digit(char)) |dir| {
            if (count == steps_out.len) return error.TooManySteps;
            // A bare 5 is "no motion" (5P): nothing to match.
            if (dir != 5) {
                steps_out[count] = .{ .directions = bit(dir) };
                count += 1;
            }
            index += 1;
            continue;
        }
        break;
    }
    var negative_edge = false;
    if (index < notation.len and notation[index] == '~') {
        negative_edge = true;
        index += 1;
    }
    if (index >= notation.len) {
        // Double-tap direction-only motions (`66`, `44`, `22`) are allowed for dashes,
        // while incomplete quarter-circles (`236` missing a button) stay `BadCommand`.
        if (negative_edge or count != 2 or steps_out[0].min_hold != 0 or steps_out[1].min_hold != 0 or
            steps_out[0].directions != steps_out[1].directions)
        {
            return error.BadCommand;
        }
        return .{ .steps = steps_out[0..count], .buttons = 0 };
    }
    var buttons: Buttons = 0;
    var letters: usize = 0;
    while (index < notation.len) : (index += 1) {
        buttons |= buttons_from.buttonBit(notation[index]) orelse return error.BadCommand;
        letters += 1;
    }
    var command: Command = .{ .steps = steps_out[0..count], .buttons = buttons, .negative_edge = negative_edge, .all_buttons = letters > 1 };
    if (count == 1 and steps_out[0].min_hold == 0) {
        // A command normal (`2M`, `6H`): the direction is held ON the press
        // frame, and down or up means the whole row (2 is 1, 2 or 3).
        command.press_window = 0;
        steps_out[0].directions = rowSet(steps_out[0].directions);
    }
    return command;
}

/// Down or up alone widens to its row; any other direction stays itself.
fn rowSet(directions: u16) u16 {
    if (directions == bit(2)) return bit(1) | bit(2) | bit(3);
    if (directions == bit(8)) return bit(7) | bit(8) | bit(9);
    return directions;
}

fn digit(char: u8) ?Direction {
    if (char < '1' or char > '9') return null;
    return @intCast(char - '0');
}

/// A charge accepts the direction's whole column or row: [4] is 1, 4 or 7;
/// [2] is 1, 2 or 3.
fn chargeSet(dir: Direction) u16 {
    return switch (dir) {
        4 => bit(1) | bit(4) | bit(7),
        6 => bit(3) | bit(6) | bit(9),
        2 => bit(1) | bit(2) | bit(3),
        8 => bit(7) | bit(8) | bit(9),
        else => bit(dir),
    };
}

test {
    _ = @import("motion_tests.zig");
}
