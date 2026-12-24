//! **The fixed steps a game window's frame runs** (docs/RENDERING.md ->
//! "Smooth motion"): the window's accumulator holds the real time the frame
//! owes the simulation, and every whole `Session.fixed_dt` in it is one
//! `Session.tick` — until the steps have cost a step's worth of real time.
//!
//! A game whose step costs more than the 16.7 ms it simulates can never pay
//! what it owes: each frame's steps make the next frame owe more, up to the
//! 0.25 s the window keeps after a stall, so every frame ran fourteen steps
//! and the picture came every 0.4 s (the 100,000-sprite bunnymark,
//! 2026-12-08). Past the budget the frame stops and drops the whole steps it
//! still owes: the game slows down instead, and keeps drawing.
//!
//! A recording that is watched there runs its own steps (`watch`). After either
//! a frame plays what is left of a film the player skipped
//! (`Session.playSkipped`, docs/STORY.md -> "Skipping").
//!
//! Split from `standalone.zig`'s loop so a test can run it on a session timed
//! by a virtual clock: whether a frame catches up, and how far, is then an
//! exact number on any machine.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const replay_watch = @import("../ops/replay_watch.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;

/// What one frame's steps did.
pub const Stepped = struct {
    /// Steps run, the unseen rest of a skipped film among them.
    steps: u32 = 0,
    /// Whole steps the frame owed and dropped, past the budget.
    dropped: u32 = 0,
    /// `limit_seconds` was reached: the run is over.
    over_time: bool = false,
};

/// Real time a frame's steps may take before it stops catching up: a step's
/// own length. Steps that cost less than the time they simulate catch up on
/// a stall in one frame (fourteen cheap steps); dearer ones run as many as
/// fit, at least one.
pub const budget_ns: u64 = @intFromFloat(@as(f64, Session.fixed_dt) * std.time.ns_per_s);

/// Take `real_seconds` since the last picture, run the whole steps
/// `accumulator` then holds, taking each step's time out of it, and add each
/// step's seconds to `simulated_seconds`; stop at `limit_seconds` of simulated
/// time (`zigame run --seconds`). Each step is timed on the session's perf
/// clock; once the frame's steps have cost `budget_ns`, the whole steps left
/// are dropped and less than a step is kept (where between two steps the frame
/// draws). What is played of a skipped film is nobody's time: no seconds are added
/// for it.
pub fn run(session: *Session, real_seconds: f64, accumulator: *f64, simulated_seconds: *f64, limit_seconds: ?f64) Stepped {
    owe(session, accumulator, real_seconds);
    var stepped: Stepped = .{};
    const clock = session.perfClock();
    const started = clock.now();
    while (accumulator.* >= Session.fixed_dt) {
        if (stepped.steps > 0 and clock.now() - started >= budget_ns) {
            // At most the fourteen steps 0.25 s holds.
            while (accumulator.* >= Session.fixed_dt) {
                accumulator.* -= Session.fixed_dt;
                stepped.dropped += 1;
            }
            break;
        }
        session.tick(Session.fixed_dt);
        accumulator.* -= Session.fixed_dt;
        stepped.steps += 1;
        simulated_seconds.* += Session.fixed_dt;
        if (limit_seconds) |limit| {
            if (simulated_seconds.* >= limit) {
                stepped.over_time = true;
                return stepped;
            }
        }
    }
    stepped.steps += session.playSkipped(null);
    return stepped;
}

/// **A recording that is watched in a game's window** (`zigame run --replay …
/// --watch`): where it is.
pub const Watching = struct {
    recording: *const harness.Replay,
    /// The next frame whose rows go in: each frame's once, even when a frame
    /// takes more than one step.
    next_frame: u64 = 0,
    /// Every frame it holds was played.
    over: bool = false,
    /// The step that could not be taken.
    failed: ?api.Error = null,

    /// The recording's rows for this frame, then the `replay` op's own step, so
    /// a watched run is the same game as the headless re-run of the same file.
    /// False when there is no step left.
    fn step(self: *Watching, session: *Session) bool {
        if (self.over or self.failed != null) return false;
        if (session.frame > self.recording.lastFrame()) {
            self.over = true;
            return false;
        }
        if (session.frame >= self.next_frame) {
            replay_watch.inject(session, self.recording, session.frame);
            self.next_frame = session.frame + 1;
        }
        session.ops().step(1) catch |err| {
            self.failed = err;
            return false;
        };
        return true;
    }

    fn stepAny(ctx: *anyopaque, session: *Session) bool {
        const self: *Watching = @ptrCast(@alignCast(ctx));
        return self.step(session);
    }
};

/// `run`, for a recording that is watched: until its last frame, and every step
/// the frame owes.
pub fn watch(session: *Session, watching: *Watching, real_seconds: f64, accumulator: *f64, simulated_seconds: *f64) api.Error!Stepped {
    owe(session, accumulator, real_seconds);
    var stepped: Stepped = .{};
    while (accumulator.* >= Session.fixed_dt) {
        if (!watching.step(session)) break;
        accumulator.* -= Session.fixed_dt;
        stepped.steps += 1;
        simulated_seconds.* += Session.fixed_dt;
    }
    stepped.steps += session.playSkipped(.{ .ctx = watching, .step = Watching.stepAny });
    if (watching.failed) |err| return err;
    return stepped;
}

/// The steps `run` takes for `real_seconds`, when their cost allows: asked before the input they
/// share is read (`input_map.Look`).
pub fn due(session: *const Session, accumulator: f64, real_seconds: f64) u32 {
    var owed = accumulator;
    owe(session, &owed, real_seconds);
    return @intFromFloat(@max(0, @floor(owed / Session.fixed_dt)));
}

/// **Real time as the game's**: at the speed the player and the scripts chose
/// (`Session.windowScale`), as `Session.advance` counts it for the editor and
/// the browser. A watched recording goes as fast as it did for who played it.
/// A match has everybody's time instead, and `advance` counts that.
pub fn owe(session: *const Session, accumulator: *f64, real_seconds: f64) void {
    accumulator.* += real_seconds * session.windowScale();
}

test {
    _ = @import("frame_steps_tests.zig");
}
