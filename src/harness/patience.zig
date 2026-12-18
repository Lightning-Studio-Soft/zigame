//! **How a test waits for another thread.** A test that waits on a worker, a
//! child process, a socket or a GPU job waits for that event itself, with no
//! deadline: a busy machine runs the other side seconds or minutes late, and
//! a clock, or a count of frames or tries, would fail the test for that
//! alone. CI's hang stop ends a wait that never does; `Patience` says every
//! minute what the test still waits for, so the hang names its wait
//! (docs/TESTING.md → "Counts gate; the clock informs").
//!
//! ```
//! var patience: Patience = .start(io, "the worker's build");
//! while (!done()) {
//!     _ = patience.due();
//!     std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
//! }
//! ```
const std = @import("std");

pub const Patience = struct {
    io: std.Io,
    what: []const u8,
    started_ms: i64,
    reported_ms: i64,

    /// How often a wait says it still waits.
    pub const report_ms: i64 = 60 * 1000;

    pub fn start(io: std.Io, what: []const u8) Patience {
        const now = nowMs(io);
        return .{ .io = io, .what = what, .started_ms = now, .reported_ms = now };
    }

    /// Once per look at the event: when a minute has passed since the last
    /// line, prints "still waiting for <what>, N s on" and answers true, so
    /// the caller can add where things stood.
    pub fn due(self: *Patience) bool {
        return self.dueAt(nowMs(self.io));
    }

    /// `due` at a given time (milliseconds of the awake clock).
    pub fn dueAt(self: *Patience, now_ms: i64) bool {
        if (now_ms - self.reported_ms < report_ms) return false;
        self.reported_ms = now_ms;
        std.debug.print("still waiting for {s}, {d} s on\n", .{ self.what, @divTrunc(now_ms - self.started_ms, 1000) });
        return true;
    }

    fn nowMs(io: std.Io) i64 {
        return std.Io.Timestamp.now(io, .awake).toMilliseconds();
    }
};

test {
    _ = @import("patience_tests.zig");
}
