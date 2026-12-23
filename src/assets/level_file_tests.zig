//! `assets/level_file.zig`: where each level lies, and that a header that is not
//! one is refused whatever is wrong with it.
const std = @import("std");
const level_file = @import("level_file.zig");
const mip_chain = @import("mip_chain.zig");

const Table = level_file.Table;
const expectEqual = std.testing.expectEqual;

fn tableOf(width: u32, height: u32, coding: mip_chain.Coding) Table {
    return .{ .width = width, .height = height, .count = @intCast(mip_chain.levelCount(width, height)), .coding = coding };
}

test "level_file: the levels lie one after the other, the smallest first, and end where the file does" {
    for ([_]Table{ tableOf(4096, 4096, .bc7), tableOf(1024, 256, .bc5), tableOf(1000, 600, .bc7), tableOf(301, 77, .rgba8), tableOf(16384, 16384, .bc7) }) |table| {
        var at: u64 = table.headerBytes();
        var level: usize = table.count;
        while (level > 0) {
            level -= 1;
            try expectEqual(at, table.offsetOf(level));
            at += table.bytesAt(level);
        }
        try expectEqual(at, table.fileBytes());
    }
    // 4096 x 4096 in blocks: 16 MB, and a third more for the rest of them.
    const large = tableOf(4096, 4096, .bc7);
    try expectEqual(@as(usize, 16 << 20), large.bytesAt(0));
    try expectEqual(@as(u64, 22_369_648), large.bytesFrom(0));
    // All it starts with is one short read.
    try std.testing.expect(large.offsetOf(large.lastFirst()) + large.bytesAt(large.lastFirst()) < 24 * 1024);
}

test "level_file: a texture starts at 128 pixels, or at the last level that is whole blocks" {
    try expectEqual(@as(u8, 5), tableOf(4096, 4096, .bc7).lastFirst());
    try expectEqual(@as(u8, 5), tableOf(4096, 1024, .bc7).lastFirst());
    // 1000 x 600, 500 x 300, and 250 is no multiple of four.
    try expectEqual(@as(u8, 1), tableOf(1000, 600, .bc7).lastFirst());
    try expectEqual(@as(u8, 3), tableOf(1000, 600, .rgba8).lastFirst());
    try expectEqual(@as(u8, 0), tableOf(128, 128, .bc7).lastFirst());
    // One level is all there is of a picture without mip levels.
    var single = tableOf(4096, 4096, .bc7);
    single.count = 1;
    try expectEqual(@as(u8, 0), single.lastFirst());

    const large = tableOf(4096, 2048, .bc7);
    try expectEqual(@as(u8, 0), large.firstWithin(std.math.maxInt(u32)));
    try expectEqual(@as(u8, 0), large.firstWithin(4096));
    try expectEqual(@as(u8, 2), large.firstWithin(1024));
    try expectEqual(@as(u8, 3), large.firstWithin(1000));
    try expectEqual(large.lastFirst(), large.firstWithin(0));
}

test "level_file: a header comes back as it was written; cut short, changed or of an impossible picture it is refused" {
    var table = tableOf(1024, 512, .bc7);
    for (&table.sums, 0..) |*sum, level| sum.* = if (level < table.count) level * 77 else 0;
    var buffer: [level_file.most_header]u8 = undefined;
    const bytes = table.write(&buffer);
    try expectEqual(table, Table.read(bytes).?);
    for (0..bytes.len) |length| try std.testing.expect(Table.read(bytes[0..length]) == null);
    for (0..bytes.len) |index| {
        buffer[index] ^= 0x10;
        try std.testing.expect(Table.read(bytes) == null);
        buffer[index] ^= 0x10;
    }
    try expectEqual(table, Table.read(bytes).?);

    // A stranger's header has a checksum that fits it.
    var wide = table;
    wide.width = 1 << 20;
    try std.testing.expect(Table.read(wide.write(&buffer)) == null);
    var none = table;
    none.height = 0;
    try std.testing.expect(Table.read(none.write(&buffer)) == null);
    var odd = tableOf(1022, 512, .bc7);
    try std.testing.expect(Table.read(odd.write(&buffer)) == null);
    odd.coding = .rgba8;
    try expectEqual(odd, Table.read(odd.write(&buffer)).?);
    var fewer = table;
    fewer.count -= 1;
    try std.testing.expect(Table.read(fewer.write(&buffer)) == null);
    fewer.count = 0;
    try std.testing.expect(Table.read(fewer.write(&buffer)) == null);
}

test "level_file: levels of another picture, place, format or length are not those there is room for" {
    const allocator = std.testing.allocator;
    var chains: [3]mip_chain.Chain = undefined;
    for (&chains, [_][2]u32{ .{ 256, 128 }, .{ 512, 128 }, .{ 256, 64 } }) |*chain, size| {
        const rgba = try allocator.alloc(u8, @as(usize, size[0]) * size[1] * 4);
        @memset(rgba, 90);
        chain.* = try mip_chain.build(allocator, rgba, size[0], size[1], .linear, true);
    }
    defer for (&chains) |*chain| chain.deinit(allocator);
    const table = Table.sizesOf(&chains[0]);
    try std.testing.expect(table.describes(&chains[0], 0, 9));
    try std.testing.expect(!table.describes(&chains[0], 0, 8));
    try std.testing.expect(!table.describes(&chains[1], 0, chains[1].built));
    try std.testing.expect(!table.describes(&chains[2], 0, 9));
    var blocks = table;
    blocks.coding = .bc7;
    try std.testing.expect(!blocks.describes(&chains[0], 0, 9));
    // The smaller levels alone, of this picture and of the one twice as wide:
    // from its second level on that has this one's width.
    chains[0].drop(allocator, 2);
    try std.testing.expect(table.describes(&chains[0], 2, 9));
    try std.testing.expect(!table.describes(&chains[0], 1, 8));
    chains[1].drop(allocator, 1);
    try std.testing.expect(!table.describes(&chains[1], 1, chains[1].built + 1));
    // A level that is not as long as its size says.
    const last = &chains[0].slots[0].rgba;
    last.len -= 4;
    try std.testing.expect(!table.describes(&chains[0], 2, 9));
    last.len += 4;
}

test "level_file: a level that is not the one kept is known by its checksum" {
    const allocator = std.testing.allocator;
    const rgba = try allocator.alloc(u8, 256 * 128 * 4);
    for (rgba, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    var chain = try mip_chain.build(allocator, rgba, 256, 128, .linear, true);
    defer chain.deinit(allocator);
    const table = Table.of(&chain);
    for (chain.levels(), 0..) |level, index| {
        try std.testing.expect(table.holds(index, level.rgba));
        try std.testing.expect(!table.holds(index, level.rgba[0 .. level.rgba.len - 1]));
        level.rgba[level.rgba.len / 2] ^= 1;
        try std.testing.expect(!table.holds(index, level.rgba));
    }
}
