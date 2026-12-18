/// Tests for entity_pages.zig
const std = @import("std");
const EntityPages = @import("entity_pages.zig").EntityPages;
const Entity = @import("entity_pages.zig").Entity;

const allocator = std.testing.allocator;
const page_len = EntityPages.page_len;

fn create(pages: *EntityPages, entity: Entity, born: u64) !void {
    try pages.reserve(allocator, entity);
    pages.markAlive(entity, born);
}

fn expectAlive(pages: *const EntityPages, expected: []const Entity) !void {
    var iterator = pages.iterator(0);
    for (expected) |entity| try std.testing.expectEqual(@as(?Entity, entity), iterator.next());
    try std.testing.expectEqual(@as(?Entity, null), iterator.next());
    try std.testing.expectEqual(expected.len, pages.count);
}

test "a far id makes its own page and no other" {
    var pages: EntityPages = .{};
    defer pages.deinit(allocator);
    try create(&pages, 3, 7);
    try create(&pages, 900_000, 8);
    try std.testing.expectEqual(@as(usize, 2), pages.page_count);
    try std.testing.expect(pages.isAlive(3) and pages.isAlive(900_000));
    try std.testing.expect(!pages.isAlive(4) and !pages.isAlive(899_999) and !pages.isAlive(5_000_000));
    try std.testing.expectEqual(@as(u64, 8), pages.birth(900_000));
    try std.testing.expectEqual(@as(u64, 0), pages.birth(899_999));
    try std.testing.expectEqual(@as(usize, 900_001), pages.limit);
    try expectAlive(&pages, &.{ 3, 900_000 });
    // A page and a pointer per page below the far id, never a slot per id.
    try std.testing.expect(pages.storageBytes() < 64 * 1024);
}

test "the limit comes down past pages with nobody alive in them" {
    var pages: EntityPages = .{};
    defer pages.deinit(allocator);
    try create(&pages, 1, 1);
    try create(&pages, 2 * page_len + 5, 1);
    try create(&pages, 2 * page_len + 9, 1);
    try create(&pages, 7 * page_len, 1);
    pages.markDead(7 * page_len);
    try std.testing.expectEqual(@as(usize, 2 * page_len + 10), pages.limit);
    pages.markDead(2 * page_len + 9);
    try std.testing.expectEqual(@as(usize, 2 * page_len + 6), pages.limit);
    pages.markDead(2 * page_len + 5);
    try std.testing.expectEqual(@as(usize, 2), pages.limit);
    try expectAlive(&pages, &.{1});
    pages.markDead(1);
    try std.testing.expectEqual(@as(usize, 0), pages.limit);
    try expectAlive(&pages, &.{});
}

test "clear kills every id and keeps the births and the pages" {
    var pages: EntityPages = .{};
    defer pages.deinit(allocator);
    try create(&pages, 0, 11);
    try create(&pages, page_len + 1, 12);
    const held = pages.storageBytes();
    pages.clear();
    try expectAlive(&pages, &.{});
    try std.testing.expectEqual(@as(usize, 0), pages.limit);
    try std.testing.expectEqual(@as(u64, 12), pages.birth(page_len + 1));
    try std.testing.expectEqual(held, pages.storageBytes());
    try create(&pages, page_len + 1, 13);
    try expectAlive(&pages, &.{page_len + 1});
}

test "the alive bytes a snapshot keeps put the same ids back" {
    var pages: EntityPages = .{};
    defer pages.deinit(allocator);
    for ([_]Entity{ 0, 2, page_len - 1, 3 * page_len + 4 }) |entity| try create(&pages, entity, 5);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try pages.appendAliveBytes(allocator, &bytes, 0);
    try std.testing.expectEqual(pages.limit, bytes.items.len);
    for (bytes.items, 0..) |byte, index| {
        try std.testing.expectEqual(@intFromBool(pages.isAlive(@intCast(index))), byte);
    }

    var restored: EntityPages = .{};
    defer restored.deinit(allocator);
    try restored.restoreAliveBytes(allocator, bytes.items, 0);
    try expectAlive(&restored, &.{ 0, 2, page_len - 1, 3 * page_len + 4 });
    try std.testing.expectEqual(pages.limit, restored.limit);
    // Pages 1 and 2 hold nobody: the restore made none for them.
    try std.testing.expectEqual(@as(usize, 2), restored.page_count);
}

test "the alive bytes from a page start, and back to the same ids" {
    var pages: EntityPages = .{};
    defer pages.deinit(allocator);
    try create(&pages, 4 * page_len + 2, 1);
    try create(&pages, 6 * page_len + 7, 1);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try pages.appendAliveBytes(allocator, &bytes, 4 * page_len);
    try std.testing.expectEqual(2 * page_len + 8, bytes.items.len);

    var restored: EntityPages = .{};
    defer restored.deinit(allocator);
    try restored.restoreAliveBytes(allocator, bytes.items, 4 * page_len);
    try expectAlive(&restored, &.{ 4 * page_len + 2, 6 * page_len + 7 });
    try std.testing.expectEqual(pages.limit, restored.limit);
    var from = restored.iterator(5 * page_len);
    try std.testing.expectEqual(@as(?Entity, 6 * page_len + 7), from.next());
}

test "a page taken away leaves the others, and the limit when nobody is left" {
    var pages: EntityPages = .{};
    defer pages.deinit(allocator);
    try create(&pages, 1, 1);
    try create(&pages, 3 * page_len, 1);
    allocator.destroy(pages.takePage(0));
    try std.testing.expectEqual(@as(usize, 1), pages.count);
    try std.testing.expectEqual(@as(usize, 3 * page_len + 1), pages.limit);
    allocator.destroy(pages.takePage(3));
    try std.testing.expectEqual(@as(usize, 0), pages.limit);
    try std.testing.expectEqual(@as(usize, 0), pages.page_count);
    try expectAlive(&pages, &.{});
}
