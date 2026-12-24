//! Every fixture was made by `basisu` 1.16.4 from a picture drawn for it;
//! `sha` is the SHA-256 of the pixels the reference transcoder gave back as
//! plain red, green, blue and alpha.
const std = @import("std");
const bits = @import("bits.zig");
const ktx2 = @import("ktx2.zig");
const uastc = @import("basis_uastc.zig");
const Budget = @import("budget.zig").Budget;

const testing = std.testing;

const Fixture = struct { name: []const u8, width: u32, height: u32, sha: *const [64]u8 };

const fixtures = [_]Fixture{
    .{ .name = "uastc-plain", .width = 19, .height = 26, .sha = "e5dae190c4016dcc7bc284cf13e88e15d9ac110e9e1d68af6207abd545bd3abf" },
    .{ .name = "uastc-zstd", .width = 30, .height = 22, .sha = "99a2fa28e5a7bb06df231a944ffdc9a170666699b9ec9b0a63b3e1763a141e77" },
    .{ .name = "uastc-zstd-alpha", .width = 22, .height = 27, .sha = "0a6e1b9d0043d377415d3153506c0fcc266fa7a1c8b3df37b9a01d1a5440983d" },
    .{ .name = "uastc-packed-harder", .width = 24, .height = 20, .sha = "8045bf0fcdb1752e3890200d834257889775904b457997f08c7ee9ad0fd481a1" },
    .{ .name = "etc1s-smooth", .width = 17, .height = 26, .sha = "2fd9842a3556742b06867bd0a8a43b1aafc565faee7c7e356486fbfc60802a31" },
    .{ .name = "etc1s-gray", .width = 23, .height = 29, .sha = "6092845267d2027a6f4a49e1d84610f3e85ed34c6ecd446cb10d390403cc9915" },
    .{ .name = "etc1s-all-sizes", .width = 28, .height = 23, .sha = "41f0524b8439f0c2800bb5daf450190faa74dbba96c5395292547a1650b30710" },
    .{ .name = "etc1s-data", .width = 14, .height = 27, .sha = "f6cd6b22d7e133d6f5a8293a1896673847f46d51717f3d146d8f776e5e8a4913" },
    .{ .name = "etc1s-larger-1", .width = 60, .height = 101, .sha = "74f54d00baddde75825851243b20c88c000d5a853a3ce1f85160f7a0f19e018d" },
    .{ .name = "etc1s-larger-2", .width = 141, .height = 117, .sha = "bdfc7eb40876bb756c198133f9da3f43ecd519033c1fb98fb6c78bf0489d065b" },
    .{ .name = "etc1s-larger-3", .width = 145, .height = 87, .sha = "22a21bf8dcb41f3cfd038d65c4c84b557a3f5221ef149940f1c2a65838adc791" },
};

inline fn bytesOf(comptime name: []const u8) []const u8 {
    return comptime @embedFile("fixtures/ktx2/" ++ name ++ ".ktx2");
}

fn shaOf(pixels: []const [4]u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(pixels), &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Decode with a small allowance, and keep only how it went.
fn outcome(bytes: []const u8) ktx2.Error!void {
    var budget = Budget.init(testing.allocator);
    budget.bytes_left = 32 << 20;
    budget.work_left = 4_000_000;
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    _ = try ktx2.decode(arena.allocator(), &budget, bytes);
}

test "a KTX2 texture gives the reference transcoder's every pixel" {
    inline for (fixtures) |fixture| {
        var budget = Budget.init(testing.allocator);
        var arena = std.heap.ArenaAllocator.init(budget.allocator());
        defer arena.deinit();
        errdefer std.debug.print("in {s}\n", .{fixture.name});
        const picture = try ktx2.decode(arena.allocator(), &budget, bytesOf(fixture.name));
        try testing.expectEqual(fixture.width, picture.width);
        try testing.expectEqual(fixture.height, picture.height);
        try testing.expectEqualStrings(fixture.sha, &shaOf(picture.pixels));
    }
}

test "400 blocks of noise unpack as the reference unpacks them, in every UASTC mode" {
    const blocks = @embedFile("fixtures/ktx2/uastc-blocks.bin");
    var pixels: [400 * 16][4]u8 = @splat(@splat(0));
    var refused: usize = 0;
    for (0..400) |index| {
        const block = uastc.decodeBlock(blocks[index * 16 ..][0..16]) catch {
            refused += 1;
            continue;
        };
        pixels[index * 16 ..][0..16].* = block;
    }
    try testing.expectEqualStrings("3601dbfe730b3b152384042f29d240068e4545775554928d5534f94c24cda3a9", &shaOf(&pixels));
    try testing.expect(refused > 0 and refused < 40);
}

test "a red and green KTX2 texture keeps green in its place" {
    // The same file, named as one whose second channel is green.
    const bytes = try testing.allocator.dupe(u8, bytesOf("uastc-zstd-alpha"));
    defer testing.allocator.free(bytes);
    var budget = Budget.init(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    const before = try ktx2.decode(arena.allocator(), &budget, bytes);
    const descriptor = std.mem.readInt(u32, bytes[48..52], .little);
    bytes[descriptor + 31] = bytes[descriptor + 31] & 0xF0 | 5;
    const after = try ktx2.decode(arena.allocator(), &budget, bytes);
    for (before.pixels, after.pixels) |was, now| try testing.expectEqual([4]u8{ was[0], was[3], 0, 255 }, now);
}

test "a KTX2 texture cut short is refused" {
    inline for (fixtures) |fixture| {
        // What comes after the largest picture is the smaller ones or nothing.
        const bytes = bytesOf(fixture.name);
        const end: usize = @intCast(std.mem.readInt(u64, bytes[80..88], .little) + std.mem.readInt(u64, bytes[88..96], .little));
        errdefer std.debug.print("in {s}\n", .{fixture.name});
        var length: usize = 0;
        while (length < end) : (length += 1 + length / 40) {
            try testing.expect(if (outcome(bytes[0..length])) |_| false else |_| true);
        }
    }
}

test "a KTX2 texture whose pixels are not those of the size it says is refused, or is of that size" {
    inline for (fixtures) |fixture| {
        const bytes = try testing.allocator.dupe(u8, bytesOf(fixture.name));
        defer testing.allocator.free(bytes);
        errdefer std.debug.print("in {s}\n", .{fixture.name});
        // Four rows more than there are blocks for, and four fewer.
        std.mem.writeInt(u32, bytes[24..28], fixture.height + 4, .little);
        try testing.expect(if (outcome(bytes)) |_| false else |_| true);
        std.mem.writeInt(u32, bytes[24..28], fixture.height - 4, .little);
        var budget = Budget.init(testing.allocator);
        var arena = std.heap.ArenaAllocator.init(budget.allocator());
        defer arena.deinit();
        if (ktx2.decode(arena.allocator(), &budget, bytes)) |picture| {
            try testing.expectEqual(fixture.height - 4, picture.height);
            try testing.expectEqual(@as(usize, fixture.width) * (fixture.height - 4), picture.pixels.len);
        } else |_| {}
    }
}

test "a KTX2 texture with any one byte changed ends in pixels or an error" {
    inline for (.{ "uastc-zstd", "etc1s-data", "etc1s-larger-1" }) |name| {
        const bytes = try testing.allocator.dupe(u8, bytesOf(name));
        defer testing.allocator.free(bytes);
        var at: usize = 0;
        while (at < bytes.len) : (at += 1 + bytes.len / 700) {
            const kept = bytes[at];
            for ([_]u8{ 0x00, 0xFF, kept ^ 0x10 }) |other| {
                bytes[at] = other;
                outcome(bytes) catch {};
            }
            bytes[at] = kept;
        }
    }
}

test "a small KTX2 file that says it is enormous is refused before its pixels are made" {
    const bytes = try testing.allocator.dupe(u8, bytesOf("etc1s-data"));
    defer testing.allocator.free(bytes);
    std.mem.writeInt(u32, bytes[20..24], 16384, .little);
    std.mem.writeInt(u32, bytes[24..28], 16384, .little);
    try testing.expectError(error.TooComplex, outcome(bytes));
    std.mem.writeInt(u32, bytes[20..24], std.math.maxInt(u32), .little);
    try testing.expectError(error.TooComplex, outcome(bytes));
}

test "what is not a Basis KTX2 file is named" {
    try testing.expectError(error.NotKtx2, outcome("not a texture"));
    const bytes = try testing.allocator.dupe(u8, bytesOf("uastc-plain"));
    defer testing.allocator.free(bytes);
    std.mem.writeInt(u32, bytes[12..16], 37, .little);
    try testing.expectError(error.Unsupported, outcome(bytes));
}

test "a prefix code that leaves bits without a symbol is refused" {
    var budget = Budget.init(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    try testing.expectError(error.BadData, bits.Code.init(arena.allocator(), &budget, &.{ 1, 2 }, .nothing));
    try testing.expectError(error.BadData, bits.Code.init(arena.allocator(), &budget, &.{ 1, 1, 1 }, .nothing));
    try testing.expectEqual(null, try bits.Code.init(arena.allocator(), &budget, &.{ 0, 0 }, .nothing));
}
