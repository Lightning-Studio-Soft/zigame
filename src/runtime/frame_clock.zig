//! **The host's clock, without the compositor's jitter** (docs/RENDERING.md ->
//! "Smooth motion").
//!
//! A window host feeds `Session.advance` the real time since its last frame,
//! and the frame then shows the world that far along (between the last two
//! steps, `scene/smooth_motion.zig`). On a fixed-refresh display each frame
//! is shown on one refresh, so the time between two SHOWN frames is the
//! refresh period — but the time between two turns of the loop is not. On a
//! machine with a 60 Hz panel beside a 144 Hz one (Windows composes
//! at 144 Hz) the loop wakes 13.9 or 20.8 ms apart, two or three compositor
//! ticks, while every frame still lands on one 60 Hz refresh. Fed raw, those
//! intervals make the drawn motion speed up and slow down by a quarter, five
//! times a second; and without interpolation they decide between 0, 1 and 2
//! steps whenever the accumulator's phase sits near a step boundary — which
//! it drifts into every few seconds, because the panel's 16.69 ms is not the
//! step's 16.67: "laggy at times".
//!
//! `FrameClock.next(real)` answers the seconds the frame should simulate:
//!
//! - **jitter is filtered**: the period is a running mean of the intervals,
//!   and a frame takes one period plus a tenth of how far the filtered time
//!   has drifted from real time — so the game is never fast or slow for more
//!   than a few frames, and over a run it keeps real time exactly;
//! - **a hitch is passed through**: an interval longer than one and a half
//!   periods (a missed refresh, a load, a window drag) is time the display
//!   really lost, and the frame takes all of it, as it always did;
//! - the first frames, and any frame after the filtered time strayed a whole
//!   period from real time (the window moved to a faster display), take real
//!   time too while the period follows — a quarter of the way a frame;
//! - a run of `rerate_frames` "hitches" is no hitch: the window moved to a
//!   slower display, or the game settled at a lower rate (30 fps on a 60 Hz
//!   panel), and the period becomes the new interval.
//!
//! It changes how many fixed steps a frame runs, never a step: the
//! simulation, the digest and every replay are what they were. Pure (the host
//! passes the seconds in), so it is in the fast tier.
const std = @import("std");

/// A window host's clock filter.
pub const FrameClock = struct {
    /// The display's period as the intervals say (seconds); 0 until the
    /// first frame.
    period: f64 = 0,
    /// Frames seen.
    frames: u64 = 0,
    /// Real seconds since the first frame, and the filtered seconds handed
    /// out over the same frames.
    real_total: f64 = 0,
    shown_total: f64 = 0,
    /// Hitches in a row.
    hitches: u32 = 0,

    /// Frames that take real time while the period settles.
    pub const settle_frames: u64 = 8;
    /// How fast the period follows the intervals (one 32nd of a frame's
    /// difference: about half a second at 60 Hz).
    pub const period_weight: f64 = 1.0 / 32.0;
    /// How much of the drift from real time a frame pays back.
    pub const correction: f64 = 0.1;
    /// An interval this many periods long is a hitch, passed through.
    pub const hitch_periods: f64 = 1.5;
    /// This many hitches in a row are a new period.
    pub const rerate_frames: u32 = 4;
    /// How far toward the interval a resync pulls the period.
    pub const resync_weight: f64 = 0.25;

    /// The seconds the frame whose real interval was `real_seconds` should
    /// simulate. A negative or non-finite interval counts as none.
    pub fn next(self: *FrameClock, real_seconds: f64) f64 {
        const real: f64 = if (std.math.isFinite(real_seconds) and real_seconds > 0) real_seconds else 0;
        self.real_total += real;
        self.frames += 1;
        if (self.frames <= settle_frames or self.period <= 0) {
            self.period = if (self.period <= 0) real else self.period + (real - self.period) * resync_weight;
            return self.resync();
        }
        // A missed refresh or a stall: real time the display lost. A run of
        // them is the display's (or the game's) new rate.
        if (real > hitch_periods * self.period) {
            self.hitches += 1;
            if (self.hitches >= rerate_frames) self.period = real;
            return self.resync();
        }
        self.hitches = 0;
        self.period += (real - self.period) * period_weight;
        const drift = self.real_total - (self.shown_total + self.period);
        // A whole period astray (the window moved to a faster display): real
        // time again while the period follows.
        if (@abs(drift) > self.period) {
            self.period += (real - self.period) * resync_weight;
            return self.resync();
        }
        const seconds = @max(self.period + drift * correction, 0);
        self.shown_total += seconds;
        return seconds;
    }

    /// Hand out exactly the real time not yet handed out.
    fn resync(self: *FrameClock) f64 {
        const seconds = self.real_total - self.shown_total;
        self.shown_total = self.real_total;
        return @max(seconds, 0);
    }
};

test {
    _ = @import("frame_clock_tests.zig");
}
