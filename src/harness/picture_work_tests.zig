//! What of a picture is timed, and what is not (`picture_work.zig`).
const std = @import("std");
const bench = @import("bench.zig");
const PictureWork = @import("picture_work.zig").PictureWork;

const expectEqual = std.testing.expectEqual;

/// Every look at it takes a millisecond.
const Looked = struct {
    looks: u32 = 0,

    fn clock(self: *Looked) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }

    fn read(ctx: *anyopaque) i96 {
        const self: *Looked = @ptrCast(@alignCast(ctx));
        self.looks += 1;
        return @as(i96, self.looks) * std.time.ns_per_ms;
    }
};

test "a picture's work is timed kind by kind, and a kind that comes again adds up" {
    var looked: Looked = .{};
    var work: PictureWork = .{ .clock = looked.clock() };
    for (0..2) |_| work.end(.drawn_particles, work.begin(true));
    work.end(.waves, work.begin(true));
    try expectEqual(2 * std.time.ns_per_ms, work.times.get(.drawn_particles));
    try expectEqual(std.time.ns_per_ms, work.times.get(.waves));
    try expectEqual(0, work.times.get(.sprites));
}

test "no clock is read for what the scene has none of, nor when nobody asks" {
    var looked: Looked = .{};
    var work: PictureWork = .{ .clock = looked.clock() };
    work.end(.waves, work.begin(false));
    try expectEqual(0, looked.looks);

    work = .{};
    work.end(.waves, work.begin(true));
    work.endWhole(.probes, work.beginWhole(true));
    try expectEqual(0, work.times.get(.waves));
}

test "what is made for a probe's own pictures is the probe's time alone" {
    var looked: Looked = .{};
    var work: PictureWork = .{ .clock = looked.clock() };
    const probes = work.beginWhole(true);
    work.end(.waves, work.begin(true));
    work.endWhole(.probes, probes);
    try expectEqual(0, work.times.get(.waves));
    try expectEqual(std.time.ns_per_ms, work.times.get(.probes));
    // The scene's own is timed again.
    work.end(.waves, work.begin(true));
    try expectEqual(std.time.ns_per_ms, work.times.get(.waves));
}
