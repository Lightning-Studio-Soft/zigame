//! Which edits are over a place (`edit_squares.zig`): all that are, in the log's
//! order, after digs, after some were taken back and after memory ran out.
const std = @import("std");
const edits_mod = @import("edits.zig");
const EditSquares = @import("edit_squares.zig").EditSquares;
const steady_memory = @import("../util/steady_memory.zig");

const Edit = edits_mod.Edit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const base = [2]f32{ -32.25, 7.5 };
const wide: f32 = 64;
const reach: f32 = 0.375;

/// Digs, heaps and smoothed places, over the window, on its edges and past them.
fn someEdits(comptime count: usize) [count]Edit {
    var random = std.Random.DefaultPrng.init(0x5EED);
    const source = random.random();
    var edits: [count]Edit = undefined;
    for (&edits, 0..) |*edit, index| {
        edit.* = .{
            .op = @fromBackingInt(@intCast(index % 3)),
            .shape = if (index % 4 == 0) .box else .sphere,
            .center = .{ base[0] + wide * (source.float(f32) * 1.3 - 0.15), source.float(f32) * 20 - 10, base[1] + wide * (source.float(f32) * 1.3 - 0.15) },
            .radius = 0.2 + source.float(f32) * 3,
            .half_extents = .{ 0.2 + source.float(f32) * 2, 1, 0.2 + source.float(f32) * 6 },
        };
    }
    return edits;
}

fn covers(edit: Edit, at: [2]f32) bool {
    const box = edit.bounds(reach);
    return box.min[0] <= at[0] and box.max[0] >= at[0] and box.min[2] <= at[1] and box.max[2] >= at[1];
}

test "edit_squares: a place has every edit over it, in the log's order, and few more" {
    const log = someEdits(900);
    var squares = EditSquares.init(base, wide, reach);
    defer squares.deinit(allocator);
    // As they come: one at a time, and many at once.
    for (0..40) |count| squares.follow(allocator, log[0..count]);
    squares.follow(allocator, &log);
    var random = std.Random.DefaultPrng.init(3);
    var listed: usize = 0;
    var over: usize = 0;
    for (0..2000) |index| {
        // The corners of the window and the lines between its squares as well.
        const part = [2]f32{ random.random().float(f32), random.random().float(f32) };
        const at: [2]f32 = switch (index % 4) {
            0 => .{ base[0] + wide * @round(part[0]), base[1] + wide * @round(part[1]) },
            1 => .{ base[0] + wide * @round(part[0] * 32) / 32, base[1] + wide * part[1] },
            else => .{ base[0] + wide * part[0], base[1] + wide * part[1] },
        };
        const numbers = squares.over(log.len, at) orelse return error.TestUnexpectedResult;
        listed += numbers.len;
        var next: usize = 0;
        for (log, 0..) |edit, number| {
            const is_listed = next < numbers.len and numbers[next] == number;
            if (is_listed) next += 1;
            if (!covers(edit, at)) continue;
            over += 1;
            try expect(is_listed);
        }
        try expectEqual(numbers.len, next);
    }
    errdefer std.debug.print("{d} listed for {d} that are over a place, of {d} a place in the log\n", .{ listed, over, log.len });
    try expect(over > 2000);
    try expect(listed < 2000 * log.len / 50);
}

test "edit_squares: what was taken back is gone, and another log is another" {
    const log = someEdits(300);
    var squares = EditSquares.init(base, wide, reach);
    defer squares.deinit(allocator);
    squares.follow(allocator, &log);
    for ([_]usize{ 299, 120, 0 }) |count| {
        squares.cut(log[0..squares.count], count);
        var fresh = EditSquares.init(base, wide, reach);
        defer fresh.deinit(allocator);
        fresh.follow(allocator, log[0..count]);
        try expectEqual(count, squares.count);
        for (squares.squares, 0..) |square, index| try expectEqualSlices(u32, if (count > 0) fresh.squares[index].items else &.{}, square.items);
    }
    // Not of a log it does not know all of.
    squares.follow(allocator, log[0..50]);
    try expectEqual(@as(?[]const u32, null), squares.over(51, base));
    squares.clear();
    try expectEqual(@as(?[]const u32, null), squares.over(50, base));
    try expectEqual(@as(usize, 0), squares.over(0, base).?.len);
}

test "edit_squares: without the memory for it there is no answer, and later there is" {
    const log = someEdits(60);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var squares = EditSquares.init(base, wide, reach);
        defer squares.deinit(allocator);
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = fail_index });
        squares.follow(failing.allocator(), log[0..20]);
        squares.follow(failing.allocator(), &log);
        if (!failing.has_induced_failure) break;
        const middle = [2]f32{ base[0] + wide / 2, base[1] + wide / 2 };
        if (squares.count != log.len) try expectEqual(@as(?[]const u32, null), squares.over(log.len, middle));
        squares.follow(allocator, &log);
        var fresh = EditSquares.init(base, wide, reach);
        defer fresh.deinit(allocator);
        fresh.follow(allocator, &log);
        for (squares.squares, fresh.squares) |square, wanted| try expectEqualSlices(u32, wanted.items, square.items);
    }
    try expect(fail_index > 20);
}
