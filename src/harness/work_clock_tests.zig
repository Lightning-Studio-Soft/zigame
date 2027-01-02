//! Tests for `work_clock.zig`: what other programs take is not the game's, what
//! it waits for itself is, and reading the clock often costs little.
const std = @import("std");
const builtin = @import("builtin");
const bench = @import("bench.zig");
const work_clock = @import("work_clock.zig");

const testing = std.testing;
const WorkClock = work_clock.WorkClock;
const ms = std.time.ns_per_ms;

/// A computer with other programs on it: the wall's time, and how much of it
/// this thread stood in line for a processor.
const Computer = struct {
    wall_ns: i96 = 40 * std.time.ns_per_s,
    waited_ns: u64 = 9 * std.time.ns_per_s,
    asked: u32 = 0,
    /// The next question for the count is interrupted this long, before the
    /// answer or after it.
    interrupts_ns: u64 = 0,
    answers_first: bool = false,

    fn clock(self: *Computer) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = now, .waited = waited } };
    }

    fn work(self: *Computer, ns: u64) void {
        self.wall_ns += ns;
    }

    fn standInLine(self: *Computer, ns: u64) void {
        self.wall_ns += ns;
        self.waited_ns += ns;
    }

    fn now(ctx: *anyopaque) i96 {
        const self: *Computer = @ptrCast(@alignCast(ctx));
        return self.wall_ns;
    }

    fn waited(ctx: *anyopaque) u64 {
        const self: *Computer = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        const before_ns = self.waited_ns;
        self.standInLine(self.interrupts_ns);
        self.interrupts_ns = 0;
        return if (self.answers_first) before_ns else self.waited_ns;
    }
};

test "work clock: a script that other programs interrupt takes what it takes alone" {
    var computer: Computer = .{};
    var work: WorkClock = .init(computer.clock());
    defer work.deinit();
    var watch = bench.Stopwatch.startOn(work.clock());
    computer.work(20 * ms);
    computer.standInLine(59 * ms);
    computer.work(6 * ms);
    try testing.expectEqual(26 * ms, watch.lap());
    try testing.expectEqual(59 * ms, work.waited());
    // The wall clock beside it has all of it.
    computer.standInLine(3 * ms);
    try testing.expectEqual(0, watch.lap());
    try testing.expectEqual(62 * ms, work.waited());
}

test "work clock: the count is not asked for at every reading, and what was missed comes with the next" {
    var computer: Computer = .{};
    var work: WorkClock = .init(computer.clock());
    defer work.deinit();
    const clock = work.clock();
    const began = clock.now();
    const asked = computer.asked;
    // A thousand scripts of three microseconds each.
    for (0..1000) |_| {
        computer.work(3 * std.time.ns_per_us);
        _ = clock.now();
    }
    try testing.expect(computer.asked - asked <= 3000 * std.time.ns_per_us / work_clock.ask_again_ns);
    computer.standInLine(5 * std.time.ns_per_us);
    try testing.expectEqual(3005 * std.time.ns_per_us, clock.now() - began);
    computer.work(ms);
    try testing.expectEqual(4 * ms, clock.now() - began);
}

test "work clock: a thread put in line while the clock is read costs the game nothing" {
    for ([_]bool{ false, true }) |answers_first| {
        var computer: Computer = .{ .answers_first = answers_first };
        var work: WorkClock = .init(computer.clock());
        defer work.deinit();
        const clock = work.clock();
        const began = clock.now();
        computer.work(5 * ms);
        computer.interrupts_ns = 20 * ms;
        try testing.expectEqual(5 * ms, clock.now() - began);
        try testing.expectEqual(20 * ms, work.waited());
    }
}

test "work clock: it never goes back, whatever the system's count says" {
    var computer: Computer = .{};
    var work: WorkClock = .init(computer.clock());
    defer work.deinit();
    const clock = work.clock();
    computer.work(ms);
    const before = clock.now();
    // A count that is ahead of the wall's time.
    computer.waited_ns += 30 * ms;
    computer.work(ms);
    try testing.expectEqual(before, clock.now());
    computer.wall_ns += 30 * ms;
    try testing.expectEqual(before + ms, clock.now());
    // A count that starts over takes nothing back.
    computer.waited_ns = 0;
    computer.work(ms);
    try testing.expectEqual(before + 2 * ms, clock.now());
}

test "work clock: a clock without a count of waits is followed as it is" {
    var computer: Computer = .{};
    var alone = computer.clock();
    alone.virtual.waited = null;
    var work: WorkClock = .init(alone);
    defer work.deinit();
    const began = work.clock().now();
    computer.standInLine(12 * ms);
    try testing.expectEqual(12 * ms, work.clock().now() - began);
    try testing.expectEqual(0, work.waited());
}

test "work clock: the wait is the second number of the system's line" {
    try testing.expectEqual(4_196_000_123, work_clock.parse("817000456 4196000123 2384\n").?);
    try testing.expectEqual(0, work_clock.parse("0 0 0\n").?);
    try testing.expectEqual(null, work_clock.parse(""));
    try testing.expectEqual(null, work_clock.parse("817000456"));
    try testing.expectEqual(null, work_clock.parse("a line of something else"));
}

test "work clock: what the thread waits for by itself is the game's, on the real clock" {
    var work: WorkClock = .init(.{ .real = testing.io });
    defer work.deinit();
    const clock = work.clock();
    const began = clock.now();
    // As a read from a slow disk would. Windows wakes a sleeper at a beat of its timer, which may
    // come sooner than it asked for: on until the wall's clock says that the time is over.
    const wall: bench.Clock = .{ .real = testing.io };
    const slept = wall.now();
    while (wall.now() - slept < 5 * ms) try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    try testing.expect(clock.now() - began >= 5 * ms - ms);
    // The system's own count was read, where there is one.
    if (builtin.os.tag == .linux and work.count != null) {
        var text: [96]u8 = undefined;
        const len = std.os.linux.pread(work.count.?, &text, text.len, 0);
        try testing.expect(work_clock.parse(text[0..len]).? >= work.count_before);
    } else try testing.expectEqual(0, work.waited());
}
