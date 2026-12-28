//! **What a thread with a window does while it waits for a pipeline**
//! (docs/RENDERING.md → "Spikes"): it answers its system, so that no window is
//! called dead for the seconds in which a slow driver compiles what a frame
//! cannot go on without.
//!
//! Such a wait goes on another thread, and the window's own calls `hook` every
//! few milliseconds until it is over. A thread without a hook waits as ever.
const std = @import("std");
const builtin = @import("builtin");
const blocking_io = @import("../util/blocking_io.zig");

/// What this thread does every few milliseconds of a wait; null: nothing. It is
/// called in the middle of a frame, so it asks nothing of the renderer.
pub threadlocal var hook: ?*const fn () void = null;

const pace: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } };

/// `work.run()`, and back when it is done.
pub fn apart(work: anytype) void {
    if (comptime builtin.single_threaded) return work.run();
    if (hook == null) return work.run();
    const Apart = struct {
        work: @TypeOf(work),
        done: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.work.run();
            self.done.set(blocking_io.io());
        }
    };
    var here: Apart = .{ .work = work };
    const helper = std.Thread.spawn(.{}, Apart.run, .{&here}) catch return work.run();
    waitFor(&here.done);
    helper.join();
}

/// Back when `done` is set, by whichever thread.
pub fn waitFor(done: *std.Io.Event) void {
    const io = blocking_io.io();
    const answer = hook orelse return done.waitUncancelable(io);
    while (true) {
        done.waitTimeout(io, pace) catch {
            answer();
            continue;
        };
        return;
    }
}

/// `waitFor`, but no longer than `most_ms`: whether `done` is set.
pub fn waitAtMost(done: *std.Io.Event, most_ms: u32) bool {
    if (done.isSet()) return true;
    if (most_ms == 0) return false;
    const io = blocking_io.io();
    const ends = std.Io.Timestamp.now(io, .awake).toMilliseconds() + most_ms;
    while (true) {
        done.waitTimeout(io, pace) catch {
            if (hook) |answer| answer();
            if (std.Io.Timestamp.now(io, .awake).toMilliseconds() < ends) continue;
            return done.isSet();
        };
        return true;
    }
}
