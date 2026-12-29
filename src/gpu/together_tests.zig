//! What a frame waits for, made by several threads (`together.zig`).
const std = @import("std");
const pipeline_share = @import("pipeline_share.zig");
const together = @import("together.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Places = struct {
    made: *[40]std.atomic.Value(u32),
    there: *const [40]bool,
    ordered: *std.atomic.Value(u32),

    pub fn has(self: Places, place: usize) bool {
        return self.there[place];
    }

    pub fn make(self: Places, place: usize) void {
        _ = self.made[place].fetchAdd(1, .monotonic);
        if (pipeline_share.ordered) _ = self.ordered.fetchAdd(1, .monotonic);
    }
};

test "each place that is empty is made once, and counted once as what a frame made" {
    var made: [40]std.atomic.Value(u32) = @splat(.init(0));
    var there: [40]bool = @splat(false);
    for (&there, 0..) |*one, place| one.* = place % 3 == 0;
    var ordered: std.atomic.Value(u32) = .init(0);
    const work = Places{ .made = &made, .there = &there, .ordered = &ordered };

    const before = pipeline_share.pipelinesMade();
    together.ensure(made.len, work);
    for (&made, there) |*count, was_there| try expectEqual(@as(u32, if (was_there) 0 else 1), count.load(.monotonic));
    try expectEqual(@as(usize, 26), pipeline_share.pipelinesMade() - before);
    // None of them counts itself as well.
    try expectEqual(@as(u32, 26), ordered.load(.monotonic));
    try expect(!pipeline_share.ordered);

    there = @splat(true);
    together.ensure(made.len, work);
    try expectEqual(@as(usize, 26), pipeline_share.pipelinesMade() - before);
}
