//! The paged stamps (`change_stamps.zig`): what a reader sees after a stamp.
const std = @import("std");
const change_stamps = @import("change_stamps.zig");
const steady_memory = @import("../util/steady_memory.zig");

const ChangeStamps = change_stamps.ChangeStamps;
const Entity = change_stamps.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What `stamps` answers after `stamp`, as a list (`error.Everything` for all).
fn listed(stamps: *const ChangeStamps, stamp: u64, into: *std.ArrayList(Entity)) ![]const Entity {
    into.clearRetainingCapacity();
    var changes = stamps.since(stamp);
    switch (changes) {
        .none => {},
        .all => return error.Everything,
        .some => |*some| while (some.next()) |entity| try into.append(allocator, entity),
    }
    return into.items;
}

test "a reader sees each id noted after its stamp, once, in ascending order" {
    var stamps: ChangeStamps = .{};
    defer stamps.deinit(allocator);
    var found: std.ArrayList(Entity) = .empty;
    defer found.deinit(allocator);

    try expect(stamps.since(0) == .none);
    stamps.note(allocator, 5000, 1);
    stamps.note(allocator, 7, 2);
    stamps.note(allocator, 7, 3);
    stamps.note(allocator, 1023, 4);
    stamps.note(allocator, 1024, 5);
    try std.testing.expectEqualSlices(Entity, &.{ 7, 1023, 1024, 5000 }, try listed(&stamps, 0, &found));
    // Two readers, each at its own place in time.
    try std.testing.expectEqualSlices(Entity, &.{ 7, 1023, 1024 }, try listed(&stamps, 2, &found));
    try std.testing.expectEqualSlices(Entity, &.{1024}, try listed(&stamps, 4, &found));
    try expect(stamps.since(5) == .none);
    try expect(stamps.since(9) == .none);
    // Ids 0.. , 1024.. and 4096.. : three pages, not five.
    try expectEqual(@as(usize, 3), stamps.page_count);
    try expectEqual(@as(u64, 3), stamps.stampOf(7));
    try expectEqual(@as(u64, 0), stamps.stampOf(8));
    try expectEqual(@as(u64, 0), stamps.stampOf(900_000));
}

test "noting everything answers all to whoever looked before it, and a list to whoever looked after" {
    var stamps: ChangeStamps = .{};
    defer stamps.deinit(allocator);
    var found: std.ArrayList(Entity) = .empty;
    defer found.deinit(allocator);
    stamps.note(allocator, 3, 1);
    stamps.noteAll(2);
    stamps.note(allocator, 4, 3);
    try std.testing.expectError(error.Everything, listed(&stamps, 1, &found));
    try std.testing.expectEqualSlices(Entity, &.{4}, try listed(&stamps, 2, &found));
    try expectEqual(@as(u64, 2), stamps.stampOf(3));
    try expectEqual(@as(u64, 2), stamps.stampOf(70_000));
}

test "one entity is asked for by its id, wherever the list stands" {
    var stamps: ChangeStamps = .{};
    defer stamps.deinit(allocator);
    try expect(!stamps.since(0).has(7));
    stamps.note(allocator, 7, 1);
    stamps.note(allocator, 5000, 2);
    var changes = stamps.since(0);
    try expectEqual(@as(?Entity, 7), changes.some.next());
    try expect(changes.has(7) and changes.has(5000));
    // A neighbour, one of a page nobody made, one past every page.
    try expect(!changes.has(8) and !changes.has(2000) and !changes.has(900_000));
    try expect(!stamps.since(1).has(7) and stamps.since(1).has(5000));
    try expect(!stamps.since(2).has(5000));
    // Noted all at once, any of them may be another.
    stamps.noteAll(3);
    try expect(stamps.since(2).has(8) and stamps.since(2).has(900_000));
    try expect(!stamps.since(3).has(8));
}

test "with no memory for a page, everything is noted instead of nothing" {
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = 0 });
    var stamps: ChangeStamps = .{};
    defer stamps.deinit(failing.allocator());
    stamps.note(failing.allocator(), 12, 1);
    try expect(stamps.since(0) == .all);
    try expect(stamps.since(1) == .none);
}

test "it agrees with a flat list of stamps through a long random run" {
    var stamps: ChangeStamps = .{};
    defer stamps.deinit(allocator);
    var found: std.ArrayList(Entity) = .empty;
    defer found.deinit(allocator);
    var reference: [6000]u64 = @splat(0);
    var prng = std.Random.DefaultPrng.init(0x57a3);
    const random = prng.random();
    var stamp: u64 = 0;
    for (0..60) |_| {
        const looked = stamp;
        for (0..random.uintLessThan(usize, 400)) |_| {
            stamp += 1;
            const entity = random.uintLessThan(u32, reference.len);
            stamps.note(allocator, entity, stamp);
            reference[entity] = stamp;
        }
        const seen = try listed(&stamps, looked, &found);
        var next: usize = 0;
        for (reference, 0..) |latest, entity| {
            if (latest <= looked) continue;
            try expect(next < seen.len);
            try expectEqual(@as(Entity, @intCast(entity)), seen[next]);
            next += 1;
        }
        try expectEqual(next, seen.len);
    }
}
