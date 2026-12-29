//! The render scale that holds a frame rate (docs/RENDERING.md → "Render
//! scale" → "Holding a frame rate"): from how long the GPU worked on the last
//! frames, how large the next one is drawn. Numbers only, no GPU and no clock:
//! the window's host says what each frame took (`WorldRenderer.frame_clock`).
//!
//! A frame that comes late is seen; a picture a little less sharp is not, once
//! it is rebuilt over time. So the scale goes down as soon as the GPU has fallen
//! a frame behind, as far as the last frames' times say, and up only after a
//! second in which a larger picture would have fitted. A scale that turned out
//! too large is left alone for longer each time, so a view on the edge does not
//! swing.
const std = @import("std");

/// The part of a frame's time the GPU may work on the game's picture: what is
/// drawn after it, the desktop's own work and a frame dearer than the others
/// need the rest.
const share: f32 = 0.85;

/// How much of that a new scale is chosen to take, so frames that are a little
/// dearer do not move it again.
const aim: f32 = 0.95;

/// How far behind one frame can put the GPU, in frames: three take it as far as
/// it may fall. So a single late one never does, however late, and nor does the
/// first of a new size, which makes its pictures anew.
const one_frame: f32 = 1.0 / 3.0;

/// The smallest step, down or up.
const least_step: f32 = 1.05;

/// The largest step up. What a frame will take is worked out from its pixels,
/// and the further away the less that is worth.
const most_step: f32 = 1.2;

/// Seconds without a step before one up.
const calm: f32 = 1;

/// A scale that has held for so many seconds was not too large, whatever comes
/// after.
const trial: f32 = 10;

/// How long a scale that was too large is left alone, in seconds: at first, and
/// after many times.
const first_wait: f32 = 2;
const longest_wait: f32 = 60;

pub const ScaleHold = struct {
    /// The scale the next frame is drawn at; 0 before the first `begin`.
    scale: f32 = 0,
    /// The frame rate it holds, and between which scales.
    asked: Asked = .{ .frame_rate = 0, .least = 0, .most = 0, .start = 0 },
    /// Another one for every scale. The GPU answers a few frames late, and a
    /// frame drawn at the scale before says nothing about this one.
    number: u32 = 0,
    /// The answers about this scale, and the last three's times in
    /// milliseconds, the newest last.
    heard: u32 = 0,
    recent: [3]f32 = @splat(0),
    /// How far the GPU has fallen behind, in frames: what one takes longer than
    /// it may adds to it, what one takes less makes up for it.
    behind: f32 = 0,
    /// The answers since the scale last changed or was last looked at, and
    /// their milliseconds together.
    stretch: u32 = 0,
    together: f32 = 0,
    /// Whether the last step went up.
    went_up: bool = false,
    /// The scale that was too large the last time, for how long it is left
    /// alone, and what is left of that, in seconds.
    too_large: f32 = 0,
    wait: f32 = first_wait,
    left: f32 = 0,

    /// What to hold.
    pub const Asked = struct {
        /// Frames a second.
        frame_rate: f32,
        /// The smallest and the largest scale.
        least: f32,
        most: f32,
        /// Where it starts.
        start: f32,
    };

    /// The scale for the next frame. Another rate or other limits start afresh.
    pub fn begin(self: *ScaleHold, asked: Asked) f32 {
        if (!std.meta.eql(asked, self.asked)) self.* = .{
            .asked = asked,
            .scale = std.math.clamp(asked.start, asked.least, asked.most),
            .number = self.number +% 1,
        };
        return self.scale;
    }

    /// The milliseconds the GPU may take for a frame.
    pub fn budget(self: *const ScaleHold) f32 {
        return 1000 / self.asked.frame_rate * share;
    }

    /// What a frame of this scale takes now, in milliseconds: the middle one of
    /// the last three. Null while there are too few answers about it.
    pub fn usual(self: *const ScaleHold) ?f32 {
        if (self.heard < self.recent.len) return null;
        const last = self.recent;
        return @max(@min(last[0], last[1]), @min(@max(last[0], last[1]), last[2]));
    }

    /// The GPU worked `milliseconds` on a frame that was drawn while `number`
    /// was the scale's.
    pub fn heardOf(self: *ScaleHold, milliseconds: f32, number: u32) void {
        if (self.scale == 0 or number != self.number or !(milliseconds > 0)) return;
        self.heard +|= 1;
        self.recent = .{ self.recent[1], self.recent[2], milliseconds };
        self.left = @max(self.left - 1 / self.asked.frame_rate, 0);

        self.behind = @max(self.behind + @min(milliseconds / self.budget() - 1, one_frame), 0);
        if (self.behind > 0.99) return self.lower();
        self.stretch +|= 1;
        self.together += @min(milliseconds, 2 * self.budget());
        if (self.inSeconds(self.stretch) >= calm) self.raise();
    }

    /// Frames take longer than there is time.
    fn lower(self: *ScaleHold) void {
        if (self.scale <= self.asked.least) return self.rest();
        // Had it only just gone up, that was too soon; had it only just come
        // down, it had not come down far enough.
        if (self.inSeconds(self.heard) >= trial) {
            self.wait = first_wait;
        } else if (self.went_up) {
            self.wait = @min(self.wait * 2, longest_wait);
        }
        self.too_large = self.scale;
        self.left = self.wait;
        self.went_up = false;
        // What a pixel costs goes with the square of the side; what does not
        // depend on it makes this fall short, and the next step goes on.
        const takes = self.usual() orelse self.budget();
        self.change(@min(self.scale * @sqrt(self.budget() * aim / takes), self.scale / least_step));
    }

    /// Nothing was late for a while: as large as is sure to fit.
    fn raise(self: *ScaleHold) void {
        const takes = self.together / @as(f32, @floatFromInt(self.stretch));
        self.rest();
        if (self.scale >= self.asked.most) return;
        var next = @min(self.scale * @min(@sqrt(self.budget() * aim / takes), most_step), self.asked.most);
        if (self.left > 0) next = @min(next, self.too_large / least_step);
        if (next < self.scale * least_step and next < self.asked.most) return;
        self.went_up = true;
        self.change(next);
    }

    /// What a frame takes is another matter from here on: only those drawn from now on count.
    pub fn again(self: *ScaleHold) void {
        self.number +%= 1;
        self.heard = 0;
        self.rest();
    }

    /// Whether this scale will do: the last three frames were in time, it has held for a
    /// second although they were a little over, or none is smaller.
    pub fn fits(self: *const ScaleHold) bool {
        const takes = self.usual() orelse return false;
        return takes <= self.budget() or self.inSeconds(self.heard) >= calm or self.scale <= self.asked.least;
    }

    /// Listen afresh from here on, at the same scale.
    fn rest(self: *ScaleHold) void {
        self.behind = 0;
        self.stretch = 0;
        self.together = 0;
    }

    fn change(self: *ScaleHold, wanted: f32) void {
        self.scale = std.math.clamp(wanted, self.asked.least, self.asked.most);
        self.number +%= 1;
        self.heard = 0;
        self.rest();
    }

    fn inSeconds(self: *const ScaleHold, answers: u32) f32 {
        return @as(f32, @floatFromInt(answers)) / self.asked.frame_rate;
    }
};

test {
    _ = @import("scale_hold_tests.zig");
}
