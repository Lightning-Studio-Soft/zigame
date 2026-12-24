//! Every fixture was made by libwebp 1.6.0's encoder from a picture drawn for
//! it; `sha` is the SHA-256 of the pixels its decoder gave back as plain red,
//! green, blue and alpha.
const std = @import("std");
const webp = @import("webp.zig");
const Budget = @import("budget.zig").Budget;

const testing = std.testing;

const Fixture = struct { name: []const u8, width: u32, height: u32, sha: *const [64]u8 };

const fixtures = [_]Fixture{
    .{ .name = "lossless-colours", .width = 6, .height = 32, .sha = "845a01419dc06eef6dc4be1b087e5fde750f0e842b596a277e2c47a0e43c724d" },
    .{ .name = "lossless-palette", .width = 4, .height = 11, .sha = "020e6f9413b02638c14f157f7140660da2afdc68394cbb761e895b833ffc5981" },
    .{ .name = "lossless-palette-two-codes", .width = 3, .height = 18, .sha = "15f601da3c790dbb3666820be79d3ec12ca02339d89b6b0c847f4e68f203f1f5" },
    .{ .name = "lossless-three-codes", .width = 17, .height = 10, .sha = "5f988924f037595a2fd1102351a06fba27591e5fcd277b122f8451de9ed6e317" },
    .{ .name = "lossless-larger", .width = 57, .height = 38, .sha = "b0c95a89798ed12820e2beef70e1e1641d7ca9a6338603ba41fb0d69e5a7ac00" },
    .{ .name = "lossy-simple-edges", .width = 20, .height = 12, .sha = "ccd5b8f634a83ab3a6f097326d736c396a40826da0eb75789cc62dc2fffe6c53" },
    .{ .name = "lossy-strong-edges", .width = 26, .height = 40, .sha = "8a65b492657fed2fa9bbd94bc3726ca4a9ad744db8ea988061668f58c54eb099" },
    .{ .name = "lossy-alpha-gradient", .width = 14, .height = 28, .sha = "7deaf173acf0a7f213da6d33aef00865c0d421bac9bb53fbdd44f92febc9347e" },
    .{ .name = "lossy-alpha-plain", .width = 16, .height = 3, .sha = "2517241111eaa3297353f57478ad1afb8a50f078f1c1af5e32df70eeb174b5af" },
    .{ .name = "lossy-eight-parts", .width = 29, .height = 40, .sha = "430eaed3d7eeb68f1c40846fe436053ee4f36bf936a9e6c993b1a101288b1911" },
    .{ .name = "lossy-larger", .width = 43, .height = 60, .sha = "b75dd60a46a0fc2ca40c5fd22eca8ff3faa60a6711f6c94ee50fe198a4c4e060" },
};

inline fn bytesOf(comptime name: []const u8) []const u8 {
    return comptime @embedFile("fixtures/webp/" ++ name ++ ".webp");
}

fn shaOf(pixels: []const [4]u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(pixels), &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Decode with a small allowance, and keep only how it went.
fn outcome(bytes: []const u8) webp.Error![64]u8 {
    var budget = Budget.init(testing.allocator);
    budget.bytes_left = 32 << 20;
    budget.work_left = 8_000_000;
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    const picture = try webp.decode(arena.allocator(), &budget, bytes);
    return shaOf(picture.pixels);
}

test "a WebP texture gives libwebp's every pixel, lossy and lossless" {
    inline for (fixtures) |fixture| {
        var budget = Budget.init(testing.allocator);
        var arena = std.heap.ArenaAllocator.init(budget.allocator());
        defer arena.deinit();
        errdefer std.debug.print("in {s}\n", .{fixture.name});
        const picture = try webp.decode(arena.allocator(), &budget, bytesOf(fixture.name));
        try testing.expectEqual(fixture.width, picture.width);
        try testing.expectEqual(fixture.height, picture.height);
        try testing.expectEqualStrings(fixture.sha, &shaOf(picture.pixels));
    }
}

test "a WebP texture's plain alpha is read in each order libwebp reads" {
    const bytes = try testing.allocator.dupe(u8, bytesOf("lossy-alpha-plain"));
    defer testing.allocator.free(bytes);
    const at = std.mem.find(u8, bytes, "ALPH").? + 8;
    // What libwebp makes of the same three changed files.
    const wanted = [_]*const [64]u8{
        "6e5c6eaaece24d9787e9289dac70b54b5a8949396b4c964982bd95963a22647a",
        "55492cb2c3921b7db38f57e3b886cc0600a89ce5c02b52b4a586ef9a4efff7f0",
        "4a074610f3b29e383b23cc5b21987a0a16779a15379b3a44aad4157297a81383",
    };
    for (wanted, 1..) |sha, order| {
        bytes[at] = @intCast(order << 2);
        try testing.expectEqualStrings(sha, &try outcome(bytes));
    }
    bytes[at] = 2;
    try testing.expectError(error.BadData, outcome(bytes));
}

test "a WebP texture whose canvas is not the size of its picture is refused, as libwebp refuses it" {
    const lossy = try testing.allocator.dupe(u8, bytesOf("lossy-alpha-plain"));
    defer testing.allocator.free(lossy);
    // The same box, put around a picture that has none.
    const bare = bytesOf("lossless-palette");
    const box = "VP8X\x0a\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x03\x00\x00" ++ "\x0a\x00\x00";
    const lossless = try std.mem.concat(testing.allocator, u8, &.{ bare[0..12], box, bare[12..] });
    defer testing.allocator.free(lossless);
    for ([_][]u8{ lossy, lossless }) |bytes| {
        _ = try outcome(bytes);
        // Its width and its height, each less one, in three bytes.
        const canvas = std.mem.find(u8, bytes, "VP8X").? + 12;
        for (0..6) |at| {
            bytes[canvas + at] +%= 1;
            try testing.expectError(error.BadData, outcome(bytes));
            bytes[canvas + at] -%= 2;
            try testing.expectError(error.BadData, outcome(bytes));
            bytes[canvas + at] +%= 1;
        }
    }
    // The box ends before it said it.
    lossless[16] = 8;
    try testing.expect(if (outcome(lossless)) |_| false else |_| true);
}

test "a WebP texture says its canvas once" {
    const bare = bytesOf("lossless-palette");
    const right = "VP8X\x0a\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x03\x00\x00" ++ "\x0a\x00\x00";
    const wrong = "VP8X\x0a\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\xff\xff\x00" ++ "\xff\xff\x00";
    for ([_][2][]const u8{ .{ wrong, right }, .{ right, wrong }, .{ right, right } }) |boxes| {
        const bytes = try std.mem.concat(testing.allocator, u8, &.{ bare[0..12], boxes[0], boxes[1], bare[12..] });
        defer testing.allocator.free(bytes);
        try testing.expectError(error.BadData, outcome(bytes));
    }
}

test "a WebP texture cut short is refused" {
    inline for (fixtures) |fixture| {
        // The last bytes may be padding nothing needs.
        const bytes = bytesOf(fixture.name);
        errdefer std.debug.print("in {s}\n", .{fixture.name});
        var length: usize = 0;
        while (length + 4 < bytes.len) : (length += 1 + length / 40) {
            try testing.expect(if (outcome(bytes[0..length])) |_| false else |_| true);
        }
    }
}

test "a WebP texture with any one byte changed ends in pixels or an error" {
    inline for (.{ "lossless-larger", "lossless-colours", "lossy-larger", "lossy-alpha-gradient" }) |name| {
        const bytes = try testing.allocator.dupe(u8, bytesOf(name));
        defer testing.allocator.free(bytes);
        var at: usize = 0;
        while (at < bytes.len) : (at += 1 + bytes.len / 700) {
            const kept = bytes[at];
            for ([_]u8{ 0x00, 0xFF, kept ^ 0x10 }) |other| {
                bytes[at] = other;
                _ = outcome(bytes) catch {};
            }
            bytes[at] = kept;
        }
    }
}

test "a small WebP file that says it is enormous is refused before its pixels are made" {
    const bytes = try testing.allocator.dupe(u8, bytesOf("lossy-eight-parts"));
    defer testing.allocator.free(bytes);
    const at = std.mem.find(u8, bytes, "\x9d\x01\x2a").? + 3;
    std.mem.writeInt(u16, bytes[at..][0..2], 0x3FFF, .little);
    std.mem.writeInt(u16, bytes[at + 2 ..][0..2], 0x3FFF, .little);
    try testing.expectError(error.TooComplex, outcome(bytes));
}

test "what is not a still WebP picture is named" {
    try testing.expectError(error.NotWebp, outcome("\x89PNG\r\n\x1a\n and more"));
    try testing.expectError(error.Truncated, outcome("RIFF\x04\x00\x00\x00WEBP"));
    try testing.expectError(error.Unsupported, outcome("RIFF\x12\x00\x00\x00WEBPANIM\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00"));
}
