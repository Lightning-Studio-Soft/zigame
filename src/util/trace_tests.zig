//! `util/trace.zig` off — the only way a test binary ever has it (its root is
//! the test runner, which sets no `zigame_tracy`): a zone is nothing at all.
//! The on side is checked by building `zigame` with `-Dtracy=true`
//! (docs/TESTING.md).
const std = @import("std");
const trace = @import("trace.zig");
const bench = @import("../harness/bench.zig");

test "off, a zone is zero bytes and every call compiles to nothing" {
    try std.testing.expect(!trace.enabled);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(trace.Zone));
    const zone = trace.zone(@src(), "test");
    zone.name("renamed");
    zone.end();
    trace.frameMark();
}

test "the tick's timings keep their zone state at zero size when off" {
    // `SystemTimings` carries the open zone between laps; off, that costs no
    // byte, so the accumulator a Session embeds is the size it always was.
    const timings: bench.SystemTimings = .{};
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(timings.trace_zone)));
}
