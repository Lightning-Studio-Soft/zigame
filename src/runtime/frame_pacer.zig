//! **Holding a headless run to real time** — `zigame run --headless`
//! (docs/TESTING.md → "A headless run keeps real time").
//!
//! The loop used to sleep a fixed 16 ms after every frame. Two things were
//! wrong with that, and the Chrome trace showed both: the frame's own work
//! was added on top of the 16 ms, and on Windows a 16 ms sleep ends on the
//! first 15.625 ms timer tick AFTER it is due — two ticks, 31.25 ms. A
//! two-second run took 3.4 s, a median of 30.8 ms between frames.
//!
//! So the pacer keeps a DEADLINE per frame, one period after the last one's
//! (never after whenever the last one woke, which is how lateness adds up):
//!
//!   - far from the deadline it sleeps, stopping `spin_ns` short of it;
//!   - the last stretch is yielded (`std.Thread.yield`), so the frame starts
//!     on time without spinning for more than that stretch;
//!   - a frame that overran lets the frames it owes run at once (real time is
//!     kept), unless it is more than `max_lag_ns` behind — a breakpoint, a
//!     suspended laptop — when it starts again from now instead of paying the
//!     stall back with a burst, as the windowed loop's `max_frame_seconds`
//!     does.
//!
//! The sleep itself is the platform's finest: on Windows a high-resolution
//! waitable timer (Windows 10 1803 and later), which wakes within about half
//! a millisecond instead of on the next 15.6 ms tick; everywhere else the
//! `std.Io` sleep, which already is one. A coarse sleeper (an older Windows)
//! still keeps the pace on average — a late frame only shortens the wait for
//! the next one.
//!
//! The clock is a seam (`Clock`), so `frame_pacer_tests.zig` runs all of it on
//! a fake one that sleeps the way Windows' default timer does.
const std = @import("std");
const builtin = @import("builtin");

/// One simulation step at 60 Hz, in nanoseconds (`ops.Session.fixed_dt`).
pub const period_60hz_ns: u64 = 16_666_667;

/// What the pacer needs from a clock. `sleep` may overshoot; `yield` gives
/// the CPU back for a moment.
pub const Clock = struct {
    ctx: *anyopaque,
    nowFn: *const fn (ctx: *anyopaque) i96,
    sleepFn: *const fn (ctx: *anyopaque, nanoseconds: u64) error{Canceled}!void,
    yieldFn: *const fn (ctx: *anyopaque) void,

    /// Nanoseconds on a monotonic clock.
    pub fn now(self: Clock) i96 {
        return self.nowFn(self.ctx);
    }

    /// Sleep at least `nanoseconds`; `error.Canceled` ends the run.
    pub fn sleep(self: Clock, nanoseconds: u64) error{Canceled}!void {
        return self.sleepFn(self.ctx, nanoseconds);
    }

    /// Give the CPU back for a moment.
    pub fn yield(self: Clock) void {
        self.yieldFn(self.ctx);
    }
};

/// A frame deadline and the rule for waiting on it. Pure: the clock is
/// passed in.
pub const Pacer = struct {
    period_ns: u64,
    /// When the frame being waited for may start.
    deadline: i96,
    /// How far short of the deadline a sleep stops; the rest is yielded. The
    /// most CPU a wait spends not sleeping.
    spin_ns: u64 = default_spin_ns,
    /// Behind by more than this, the pacer stops catching up and starts again
    /// from now.
    max_lag_ns: u64 = default_max_lag_ns,

    /// Above the high-resolution timer's ~0.5 ms precision, well below a frame.
    pub const default_spin_ns: u64 = 1_500_000;
    /// The windowed loop's `max_frame_seconds`.
    pub const default_max_lag_ns: u64 = 250 * std.time.ns_per_ms;

    /// A pacer whose first frame is the one starting at `now`: the first
    /// `wait` ends one period later.
    pub fn start(now: i96, period_ns: u64) Pacer {
        return .{ .period_ns = period_ns, .deadline = now + period_ns };
    }

    /// What to do at `now` to reach the deadline.
    pub const Step = union(enum) {
        /// The deadline has passed: start the frame.
        go,
        /// Sleep this long first.
        sleep: u64,
        /// Close enough to spend the rest yielding.
        yield,
    };

    /// The next step toward the deadline, at `now`.
    pub fn next(self: *const Pacer, now: i96) Step {
        if (now >= self.deadline) return .go;
        const remaining: u64 = @intCast(self.deadline - now);
        if (remaining > self.spin_ns) return .{ .sleep = remaining - self.spin_ns };
        return .yield;
    }

    /// The frame is starting at `now`: the next deadline is one period after
    /// THIS one, so a late wake never delays every frame after it — unless the
    /// pacer is more than `max_lag_ns` behind, when it starts again from now.
    pub fn release(self: *Pacer, now: i96) void {
        self.deadline += self.period_ns;
        if (now - self.deadline > self.max_lag_ns) self.deadline = now + self.period_ns;
    }

    /// Wait out the rest of the frame on `clock`, then release the next one.
    pub fn wait(self: *Pacer, clock: Clock) error{Canceled}!void {
        while (true) switch (self.next(clock.now())) {
            .go => break,
            .sleep => |nanoseconds| try clock.sleep(nanoseconds),
            .yield => clock.yield(),
        };
        self.release(clock.now());
    }
};

/// The real clock: `std.Io`'s monotonic time, the finest sleep the platform
/// has, and `std.Thread.yield`.
pub const SystemClock = struct {
    io: std.Io,
    /// The high-resolution waitable timer (Windows), or null to sleep through
    /// `std.Io` — every other OS, and a Windows too old to have one.
    timer: ?windows.Handle = null,

    pub fn init(io: std.Io) SystemClock {
        var made = SystemClock{ .io = io };
        if (builtin.os.tag == .windows) made.timer = windows.createTimer();
        return made;
    }

    pub fn deinit(self: *SystemClock) void {
        if (builtin.os.tag == .windows) {
            if (self.timer) |timer| windows.close(timer);
        }
        self.timer = null;
    }

    /// The seam `Pacer.wait` takes. Valid while `self` stays put.
    pub fn clock(self: *SystemClock) Clock {
        return .{ .ctx = self, .nowFn = now, .sleepFn = sleep, .yieldFn = yield };
    }

    fn now(ctx: *anyopaque) i96 {
        const self: *SystemClock = @ptrCast(@alignCast(ctx));
        return std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    }

    fn sleep(ctx: *anyopaque, nanoseconds: u64) error{Canceled}!void {
        const self: *SystemClock = @ptrCast(@alignCast(ctx));
        if (builtin.os.tag == .windows) {
            if (self.timer) |timer| {
                if (windows.wait(timer, nanoseconds)) return;
            }
        }
        std.Io.sleep(self.io, .fromNanoseconds(@intCast(nanoseconds)), .awake) catch return error.Canceled;
    }

    fn yield(_: *anyopaque) void {
        std.Thread.yield() catch {};
    }
};

/// The Windows half. `std.Io`'s sleep parks the thread with a timeout, which
/// ends on the system timer's next tick — 15.625 ms apart unless some process
/// has asked for more — so a frame-sized sleep is only ever one or two ticks.
/// A high-resolution waitable timer is not bound to that tick and changes
/// nothing for any other process (`timeBeginPeriod` would).
const windows = struct {
    const Handle = *anyopaque;
    const create_waitable_timer_high_resolution: u32 = 0x0000_0002;
    const timer_all_access: u32 = 0x001F_0003;
    const infinite: u32 = 0xFFFF_FFFF;
    const wait_object_0: u32 = 0;

    extern "kernel32" fn CreateWaitableTimerExW(attributes: ?*anyopaque, name: ?[*:0]const u16, flags: u32, access: u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetWaitableTimer(timer: Handle, due: *const i64, period: i32, routine: ?*anyopaque, argument: ?*anyopaque, wake_system: i32) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(handle: Handle, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) i32;

    /// Null before Windows 10 1803, which does not know the flag.
    fn createTimer() ?Handle {
        return CreateWaitableTimerExW(null, null, create_waitable_timer_high_resolution, timer_all_access);
    }

    /// Sleep `nanoseconds` on the timer; false when it could not, so the
    /// caller falls back to a plain sleep.
    fn wait(timer: Handle, nanoseconds: u64) bool {
        // Negative is relative, in 100 ns units.
        const due: i64 = -@as(i64, @intCast(@max(nanoseconds / 100, 1)));
        if (SetWaitableTimer(timer, &due, 0, null, null, 0) == 0) return false;
        return WaitForSingleObject(timer, infinite) == wait_object_0;
    }

    fn close(timer: Handle) void {
        _ = CloseHandle(timer);
    }
};

test {
    _ = @import("frame_pacer_tests.zig");
}
