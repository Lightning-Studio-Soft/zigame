//! `parts.zig`: what is timed for itself inside a system's slice.
const std = @import("std");
const parts_mod = @import("parts.zig");

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "parts: each adds up by itself, and its steps that stood out are left out" {
    var parts: parts_mod.Parts = .{};
    defer parts.deinit(testing.allocator);
    for (0..90) |step| {
        parts.beginStep(false);
        parts.add(testing.allocator, .native, "movers", 2 * ms);
        parts.add(testing.allocator, .native, "movers", 1 * ms);
        // A load, once.
        parts.add(testing.allocator, .native, "doors", if (step == 80) 200 * ms else ms / 2);
        parts.add(testing.allocator, .cloth, "", 4 * ms);
        parts.endStep();
    }
    try testing.expectEqual(3, parts.rows.items.len);
    for (parts.rows.items, [_]f64{ 3, 0.5, 4 }) |*part, expected| try testing.expectApproxEqAbs(expected, parts.ms(part), 0.001);
    try testing.expectEqualStrings("movers", parts.dearest(.behaviours).?.name.slice());
    try testing.expectEqual(.cloth, parts.dearest(.particles).?.kind);
    try testing.expectEqual(null, parts.dearest(.physics));
    // One that is no more is told until its last second is over.
    for (0..60) |_| {
        parts.beginStep(false);
        parts.endStep();
    }
    try testing.expectEqual(0, parts.ms(&parts.rows.items[0]));
    try testing.expectEqual(null, parts.dearest(.behaviours));
    parts.reset();
    try testing.expectEqual(0, parts.rows.items.len);
}

test "parts: one that takes many seconds a step has all of them" {
    var parts: parts_mod.Parts = .{};
    defer parts.deinit(testing.allocator);
    for (0..3) |_| {
        parts.beginStep(false);
        parts.add(testing.allocator, .native, "maze", 20 * std.time.ns_per_s);
        parts.endStep();
    }
    try testing.expectApproxEqAbs(20_000, parts.ms(&parts.rows.items[0]), 1e-6);
}

test "parts: the frame of a window has the time of all its steps" {
    var parts: parts_mod.Parts = .{};
    defer parts.deinit(testing.allocator);
    for ([_]bool{ false, true, true }, [_]u64{ 5, 2, 1 }) |of_same_frame, took| {
        parts.beginStep(of_same_frame);
        parts.add(testing.allocator, .cloth, "", took * ms);
        parts.add(testing.allocator, .native, "movers", ms);
        parts.endStep();
    }
    try testing.expectEqual(8 * ms, parts.dearest(.particles).?.frame_ns);
    try testing.expectEqual(3 * ms, parts.dearest(.behaviours).?.frame_ns);
    try testing.expectEqual(1 * ms, parts.dearest(.particles).?.step_ns);
    parts.beginStep(false);
    try testing.expectEqual(null, parts.dearest(.particles));
}

test "parts: where there is nothing to time the clock is not read" {
    const Counting = struct {
        reads: u32 = 0,

        fn now(ctx: *anyopaque) i96 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reads += 1;
            return self.reads * 1000;
        }
    };
    var counting: Counting = .{};
    var parts: parts_mod.Parts = .{};
    defer parts.deinit(testing.allocator);
    const timing: parts_mod.Timing = .{ .parts = &parts, .allocator = testing.allocator, .clock = .{ .virtual = .{ .ctx = &counting, .read = Counting.now } } };
    timing.end(.fights, "", timing.begin(false));
    try testing.expectEqual(0, counting.reads);
    try testing.expectEqual(0, parts.rows.items.len);
    timing.end(.fights, "", timing.begin(true));
    try testing.expectEqual(2, counting.reads);
    try testing.expectEqual(1000, parts.rows.items[0].step_ns);
}
