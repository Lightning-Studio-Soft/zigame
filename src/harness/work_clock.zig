//! **What the game's own thread took** (docs/TESTING.md → "On a busy
//! computer"): a clock that stands still while the thread is ready to go on
//! and other programs have the processor. With many programs at work a wall
//! clock says 85 ms of a script that needs 26, and what comes out as the
//! dearest is whatever happened to wait the most.
//!
//! What the thread waits for by itself, a file or the graphics card, is the
//! game's own and stays in.
//!
//! Linux counts that wait for every thread (`/proc/thread-self/schedstat`).
//! Windows and macOS do not: there this is the wall clock, and no time is said
//! to be another program's.
const std = @import("std");
const builtin = @import("builtin");
const bench = @import("bench.zig");

const linux = std.os.linux;

/// The count is asked for again once this much time went by. Asking is a call
/// into the system, and nobody waited long in less than this.
pub const ask_again_ns = 50 * std.time.ns_per_us;

/// The count and the wall's time read this close together are of one moment.
/// A thread that was put in line between the two was away for longer: then
/// they are read again, a few times at most.
const one_moment_ns = 20 * std.time.ns_per_us;
const most_readings = 4;

pub const WorkClock = struct {
    wall: bench.Clock,
    /// Where the system counts what this thread waits. Null: it does not.
    count: ?linux.fd_t = null,
    /// What it said when this clock was made.
    count_before: u64 = 0,
    /// When it was last asked, and what the thread had waited by then.
    asked_ns: i96,
    waited_ns: u64 = 0,
    /// The last time read: no clock goes back.
    latest_ns: i96,

    /// A clock for the thread that calls this, and for no other. Close it with
    /// `deinit`.
    pub fn init(wall: bench.Clock) WorkClock {
        const now_ns = wall.now();
        var made: WorkClock = .{ .wall = wall, .asked_ns = now_ns, .latest_ns = now_ns };
        if (comptime builtin.os.tag == .linux) if (wall == .real) {
            const opened = linux.open("/proc/thread-self/schedstat", .{ .CLOEXEC = true }, 0);
            if (linux.errno(opened) == .SUCCESS) made.count = @intCast(opened);
        };
        made.count_before = made.ask() orelse 0;
        return made;
    }

    pub fn deinit(self: *WorkClock) void {
        if (comptime builtin.os.tag == .linux) if (self.count) |file| {
            _ = linux.close(file);
        };
        self.* = undefined;
    }

    /// For whatever reads a clock. `self` stays where it is for as long.
    pub fn clock(self: *WorkClock) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }

    /// Nanoseconds the thread stood ready since `init` while other programs
    /// had the processor.
    pub fn waited(self: *WorkClock) u64 {
        _ = self.follow();
        return self.waited_ns;
    }

    fn read(ctx: *anyopaque) i96 {
        const self: *WorkClock = @ptrCast(@alignCast(ctx));
        const now_ns = self.follow();
        self.latest_ns = @max(self.latest_ns, now_ns - self.waited_ns);
        return self.latest_ns;
    }

    /// The wall's time, and `waited_ns` of the same moment.
    fn follow(self: *WorkClock) i96 {
        var now_ns = self.wall.now();
        if (now_ns - self.asked_ns < ask_again_ns) return now_ns;
        for (0..most_readings) |_| {
            const said = self.ask() orelse break;
            self.waited_ns = @max(self.waited_ns, said -| self.count_before);
            const before_ns = now_ns;
            now_ns = self.wall.now();
            if (now_ns - before_ns < one_moment_ns) break;
        }
        self.asked_ns = now_ns;
        return now_ns;
    }

    /// The system's count for this thread. Null: it gives none.
    fn ask(self: *const WorkClock) ?u64 {
        switch (self.wall) {
            .virtual => |virtual| return if (virtual.waited) |said| said(virtual.ctx) else null,
            .real => {},
        }
        if (comptime builtin.os.tag != .linux) return null;
        var text: [96]u8 = undefined;
        const len = linux.pread(self.count orelse return null, &text, text.len, 0);
        return if (linux.errno(len) == .SUCCESS) parse(text[0..len]) else null;
    }
};

/// The second number of a `schedstat` line: nanoseconds run, nanoseconds
/// waited for a processor, turns. Null: it is no such line.
pub fn parse(line: []const u8) ?u64 {
    var numbers = std.mem.tokenizeAny(u8, line, " \n");
    _ = numbers.next() orelse return null;
    return std.fmt.parseInt(u64, numbers.next() orelse return null, 10) catch null;
}

test {
    _ = @import("work_clock_tests.zig");
}
