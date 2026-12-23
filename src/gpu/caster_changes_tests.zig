//! What a kept shadow map hears of the casters: every box written down after
//! its mark, in order, and "all" as soon as one of them is no longer known.
const std = @import("std");
const culling = @import("culling.zig");
const caster_changes = @import("caster_changes.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Log = caster_changes.Log;

fn numbered(number: usize) culling.Box {
    const place: f32 = @floatFromInt(number);
    return .{ .min = .{ place, 0, 0 }, .max = .{ place, 1, 1 } };
}

fn expectHeard(log: *const Log, mark: u64, first: usize, count: usize) !void {
    const heard = log.since(mark);
    try expect(!heard.all);
    try expectEqual(count, heard.count());
    var number = first;
    for (heard.boxes) |part| for (part) |box| {
        try expectEqual(@as(f32, @floatFromInt(number)), box.min[0]);
        number += 1;
    };
}

test "caster changes: every box since the mark, in order, over the end of the list and again" {
    var log = Log{};
    defer log.deinit(allocator);
    try expect(log.since(0).none());
    for (0..Log.most * 3) |number| {
        log.note(allocator, numbered(number));
        try expect(log.since(log.count).none());
        if (number % 97 != 0) continue;
        for ([_]usize{ 1, 2, 500, Log.most - 1, Log.most }) |back| if (number + 1 >= back) try expectHeard(&log, log.count - back, number + 1 - back, back);
        // One more than are remembered.
        if (number + 1 > Log.most) try expect(log.since(log.count - Log.most - 1).all);
    }
}

test "caster changes: after everything was made again nothing before it is known" {
    var log = Log{};
    defer log.deinit(allocator);
    log.note(allocator, numbered(0));
    const mark = log.count;
    log.lose();
    try expect(log.since(mark).all);
    try expect(log.since(mark - 1).all);
    const after = log.count;
    try expect(log.since(after).none());
    log.note(allocator, numbered(1));
    try expect(!log.since(after).all);
    try expectEqual(1, log.since(after).count());
    try expect(log.since(mark).all);
}

test "caster changes: without the memory to write one down, all are said to have changed" {
    var log = Log{};
    log.note(std.testing.failing_allocator, numbered(0));
    try expect(log.since(0).all);
    try expect(log.since(log.count).none());
}
