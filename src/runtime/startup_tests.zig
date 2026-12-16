//! `runtime/startup.zig`: the startup timeline marks its phases in order,
//! refuses one out of order, and says where the time went in one line.
const std = @import("std");
const startup = @import("startup.zig");

const ms: i96 = 1_000_000;

test "phases are marked in order and the line names each one" {
    var timeline = startup.Timeline.begin(1000 * ms);
    timeline.mark(.session, 1041 * ms);
    timeline.mark(.window, 1079 * ms);
    timeline.mark(.gpu, 1289 * ms);
    timeline.mark(.renderer, 1539 * ms);
    timeline.mark(.start, 1551 * ms);
    try std.testing.expect(!timeline.complete());
    timeline.mark(.frame, 1612 * ms);
    try std.testing.expect(timeline.complete());

    try std.testing.expectEqual(@as(f64, 612), timeline.totalMs());
    try std.testing.expectEqual(@as(f64, 210), timeline.phaseMs(.gpu));
    try std.testing.expectEqual(startup.Phase.renderer, timeline.slowest());

    var buffer: [160]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try timeline.write(&writer);
    try std.testing.expectEqualStrings(
        "612 ms to the first frame (session 41 · window 38 · gpu 210 · renderer 250 · start 12 · frame 61)",
        writer.buffered(),
    );
}

test "a Debug or ReleaseSafe build says what it means for a player; a release build says nothing" {
    const debug = startup.modeNote(.debug) orelse return error.NoNote;
    try std.testing.expect(std.mem.indexOf(u8, debug, "Debug build") != null);
    try std.testing.expect(std.mem.indexOf(u8, debug, "-Doptimize=ReleaseFast") != null);
    try std.testing.expect(startup.modeNote(.safe) != null);
    try std.testing.expectEqual(@as(?[]const u8, null), startup.modeNote(.fast));
    try std.testing.expectEqual(@as(?[]const u8, null), startup.modeNote(.small));
}

test "a phase marked out of order, or twice, is ignored rather than trusted" {
    var timeline = startup.Timeline.begin(0);
    // The gpu before the window: not the order a host passes through.
    timeline.mark(.gpu, 50 * ms);
    try std.testing.expectEqual(@as(f64, 0), timeline.totalMs());
    timeline.mark(.session, 10 * ms);
    timeline.mark(.session, 20 * ms);
    try std.testing.expectEqual(@as(f64, 10), timeline.totalMs());
    // A clock that stepped back counts nothing, never a wrapped number.
    timeline.mark(.window, 5 * ms);
    try std.testing.expectEqual(@as(f64, 0), timeline.phaseMs(.window));
}
