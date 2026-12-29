//! What a saved game keeps of changed fur (`pack.zig`, `codec.zig`, `save.over`).
const std = @import("std");
const codec = @import("codec.zig");
const edits = @import("edits.zig");
const pack = @import("pack.zig");
const save = @import("../save/save.zig");
const steady_memory = @import("../util/steady_memory.zig");
const alloc = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const flate = std.compress.flate;

/// Fur with some of its squares changed: a slow slope, and on it strands that are up to `grain` lighter than others.
fn coat(width: u32, height: u32, grain: u8, every: usize) !edits.Patch {
    var patch = try edits.Patch.init(alloc, width, height, 0x1234_5678_9abc_def0);
    errdefer patch.deinit(alloc);
    var random = std.Random.DefaultPrng.init(width + grain);
    const values = random.random();
    for (patch.tiles, 0..) |*slot, at| {
        if (at % every != 0) continue;
        const tile = try alloc.create(edits.Tile);
        slot.* = tile;
        tile.* = .{ .revision = 1, .pixels = undefined };
        const map, const left, const top = patch.location(at);
        for (&tile.pixels, 0..) |*texel, index| {
            const x = left + index % 16;
            const y = top + index / 16;
            const slope: usize = (x + y) / 6 + map * 40;
            // A strand is lighter or darker in all three colours at once.
            const strand = std.hash.int((x + y / 4) * 64 + y / 16) % (@as(u32, grain) + 1) / @as(u32, if (map == 1) 1 else 4);
            for (texel[0..3], 0..) |*value, channel| value.* = @truncate(slope + channel * 20 + strand + values.uintAtMost(u8, 2));
            texel[3] = if (map == 0) @truncate(slope) else 255;
        }
    }
    return patch;
}

fn expectSame(one: *const edits.Patch, other: *const edits.Patch) !void {
    try expectEqual(one.width, other.width);
    try expectEqual(one.height, other.height);
    try expectEqual(one.key, other.key);
    try expectEqual(one.tiles.len, other.tiles.len);
    for (one.tiles, other.tiles) |first, second| {
        try expectEqual(first == null, second == null);
        if (first) |tile| try std.testing.expectEqualSlices(u8, std.mem.asBytes(&tile.pixels), std.mem.asBytes(&second.?.pixels));
    }
}

test "fur pack: every square comes back as it was, whatever its size, its grain and its neighbours" {
    for ([_][4]u32{ .{ 64, 64, 12, 1 }, .{ 64, 48, 255, 1 }, .{ 40, 23, 30, 1 }, .{ 1, 1, 9, 1 }, .{ 128, 64, 12, 3 }, .{ 96, 96, 0, 7 }, .{ 256, 16, 3, 50 } }) |row| {
        var patch = try coat(row[0], row[1], @intCast(row[2]), row[3]);
        defer patch.deinit(alloc);
        const text = try codec.encode(alloc, &patch);
        defer alloc.free(text);
        var budget: usize = 1 << 20;
        var again = try codec.decode(alloc, text, patch.key, &budget);
        defer again.deinit(alloc);
        try expectSame(&patch, &again);
        try expectEqual((1 << 20) - codec.unpackedBytes(text), budget);
        const twice = try codec.encode(alloc, &again);
        defer alloc.free(twice);
        try std.testing.expectEqualStrings(text, twice);
    }
}

/// What a save had before fur was packed: the squares behind their length, and deflate alone.
fn formerText(patch: *const edits.Patch) ![]u8 {
    const raw = try codec.snapshot(alloc, patch);
    defer alloc.free(raw);
    return formerOf(raw);
}

fn formerOf(raw: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.ensureUnusedCapacity(64);
    try out.writer.writeInt(u32, @intCast(raw.len), .little);
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    const compressor = try alloc.create(flate.Compress);
    defer alloc.destroy(compressor);
    compressor.* = try flate.Compress.init(&out.writer, window, .zlib, .fastest);
    try compressor.writer.writeAll(raw);
    try compressor.finish();
    const text = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(out.written().len));
    _ = std.base64.standard.Encoder.encode(text, out.written());
    return text;
}

test "fur pack: fur changed all over takes under three quarters of what it took, and what was saved before still loads" {
    var patch = try coat(256, 256, 12, 1);
    defer patch.deinit(alloc);
    const text = try codec.encode(alloc, &patch);
    defer alloc.free(text);
    const former = try formerText(&patch);
    defer alloc.free(former);
    std.debug.print("fur in a save: {d} characters for {d} squares, {d} before\n", .{ text.len, pack.countOf(&patch), former.len });
    try expect(text.len * 4 < former.len * 3);
    // At 1024 pixels sixteen times as much: ten of them have room in a save, and some to spare.
    try expect(text.len * 16 * 12 < save.max_bytes);

    var budget: usize = save.max_coat_bytes;
    var again = try codec.decode(alloc, former, patch.key, &budget);
    defer again.deinit(alloc);
    try expectSame(&patch, &again);
    try expectEqual(save.max_coat_bytes - codec.unpackedBytes(text), budget);
    try expect(codec.unpackedBytes(text) * 16 * 20 < save.max_coat_bytes);
}

test "fur pack: a damaged, cut or foreign text is refused, and so is more than there is room for" {
    var patch = try coat(64, 64, 12, 2);
    defer patch.deinit(alloc);
    const data = try pack.pack(alloc, &patch);
    defer alloc.free(data);
    const read = struct {
        fn read(bytes: []const u8, key: u64, room: usize) !void {
            const text = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
            defer alloc.free(text);
            _ = std.base64.standard.Encoder.encode(text, bytes);
            var budget = room;
            var made = try codec.decode(alloc, text, key, &budget);
            defer made.deinit(alloc);
            try std.testing.expectEqual(whole, made.digest());
        }
        var whole: u64 = 0;
    };
    read.whole = patch.digest();
    try read.read(data, patch.key, 1 << 20);
    try expectError(error.OtherPictures, read.read(data, patch.key +% 1, 1 << 20));
    try expectError(error.TooManyCoats, read.read(data, patch.key, 1000));
    for ([_]usize{ 24, 40, data.len / 2, data.len - 5, data.len - 1 }) |len| try expectError(error.Malformed, read.read(data[0..len], patch.key, 1 << 20));
    // Every byte counts: the head against what follows it, and all that follows against its sum. Only the bits that fill up
    // the last byte of the packed values say nothing, and change nothing.
    for (4..data.len) |at| {
        if (at > 64 and at % 97 != 0 and at + 6 < data.len) continue;
        data[at] ^= 0x10;
        defer data[at] ^= 0x10;
        if (read.read(data, patch.key, 1 << 30)) |_| try expectEqual(data.len - pack.footer - 1, at) else |err| switch (err) {
            error.Malformed => {},
            error.OtherPictures => try expect(at >= 8 and at < 16),
            else => return err,
        }
    }
}

test "fur pack: a coat takes its room before it is unpacked, once, also one that turns out damaged" {
    var patch = try coat(64, 64, 12, 1);
    defer patch.deinit(alloc);
    const good = try codec.encode(alloc, &patch);
    defer alloc.free(good);
    const former = try formerText(&patch);
    defer alloc.free(former);
    const bytes = codec.unpackedBytes(good);
    var budget = bytes * 10;
    for (0..5) |_| for ([_][]const u8{ good, former }) |text| {
        var made = try codec.decode(alloc, text, patch.key, &budget);
        made.deinit(alloc);
    };
    try expectEqual(0, budget);

    // One whose sum is another, and one from before with a square that comes after itself.
    const data = try pack.pack(alloc, &patch);
    defer alloc.free(data);
    data[data.len - 1] ^= 1;
    const damaged = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    defer alloc.free(damaged);
    _ = std.base64.standard.Encoder.encode(damaged, data);
    const raw = try codec.snapshot(alloc, &patch);
    defer alloc.free(raw);
    @memset(raw[raw.len - 1028 ..][0..4], 0);
    const former_damaged = try formerOf(raw);
    defer alloc.free(former_damaged);
    for ([_][]const u8{ damaged, former_damaged }) |text| {
        budget = bytes * 3 + bytes / 2;
        var counted = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        for (0..3) |_| try expectError(error.Malformed, codec.decode(counted.allocator(), text, patch.key, &budget));
        for (0..20) |_| try expectError(error.TooManyCoats, codec.decode(counted.allocator(), text, patch.key, &budget));
        // Each square is one of its own. Of the twenty not one was unpacked.
        try expect(counted.allocations < 3 * pack.countOf(&patch) + 23 * 5);
    }
}

test "fur pack: a coat that promises more than its bytes can hold is refused before any of it is made" {
    var budget: usize = save.max_coat_bytes;
    for ([_][2]u32{ .{ 4096, 3 * 256 * 256 }, .{ 4096, 1 }, .{ 256, 3 * 16 * 16 } }) |row| {
        var data: [120]u8 = @splat(0);
        data[0..4].* = pack.magic.*;
        for ([_]usize{ 4, 6 }) |at| std.mem.writeInt(u16, data[at..][0..2], @intCast(row[0]), .little);
        std.mem.writeInt(u64, data[8..16], 77, .little);
        std.mem.writeInt(u32, data[16..20], row[1], .little);
        var text: [160]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&text, &data);
        var counted = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        try expectError(error.Malformed, codec.decode(counted.allocator(), &text, 77, &budget));
        try expect(counted.allocated_bytes < 1000);
    }
    // And nothing is taken for it.
    try expectEqual(save.max_coat_bytes, budget);

    // Fur changed all over to one colour is the least that can be told of so many squares, and it is read.
    var patch = try edits.Patch.init(alloc, 512, 512, 77);
    defer patch.deinit(alloc);
    for (patch.tiles) |*slot| {
        const tile = try alloc.create(edits.Tile);
        tile.* = .{ .revision = 1, .pixels = @splat(.{ 9, 9, 9, 255 }) };
        slot.* = tile;
    }
    const text = try codec.encode(alloc, &patch);
    defer alloc.free(text);
    try expect(text.len < 2 * patch.tiles.len);
    var again = try codec.decode(alloc, text, 77, &budget);
    defer again.deinit(alloc);
    try expectSame(&patch, &again);
}

test "a save's size: what is written can be read, and only changed fur may go past eight mebibytes" {
    const head = "{\"zigame_save\":1,\"entities\":[{\"id\":1,\"fur\": \"";
    const text = try alloc.alloc(u8, save.max_plain_bytes + 4000);
    defer alloc.free(text);
    @memset(text, 'A');
    @memcpy(text[0..head.len], head);
    @memcpy(text[text.len - 4 ..], "\"}]}");
    try expectEqual(null, save.over(text));
    // The same behind any other key.
    for ([_][]const u8{ "fun", "Fur", "a\\\"" }) |key| {
        @memcpy(text[head.len - 7 ..][0..3], key);
        try expectEqual(save.Over.without_coats, save.over(text));
    }
    // A word `fur` that is no key frees nothing.
    @memcpy(text[head.len - 8 ..][0..8], "\"fur\",\" ");
    try expectEqual(save.Over.without_coats, save.over(text));
    try expectError(error.TooLarge, save.parse(alloc, text));
    try expectError(error.TooLarge, save.summarize(alloc, text));

    const short = "{\"zigame_save\":1,\"fur\":\"";
    try expectEqual(null, save.over(short));
    try expectEqual(null, save.over("\"fur\":"));
    try expectEqual(null, save.over(""));

    // Coats that unpack to more than there is room for.
    var start: [24]u8 = @splat(0);
    @memcpy(start[0..4], pack.magic);
    std.mem.writeInt(u32, start[16..20], 100_000, .little);
    var encoded: [32]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, &start);
    var buffer: [300]u8 = undefined;
    const two = try std.fmt.bufPrint(&buffer, "{{\"entities\":[{{\"fur\":\"{s}\"}},{{\"fur\" : \"{s}\"}}]}}", .{ encoded, encoded });
    try expectEqual(null, save.over(two));
    const three = try std.fmt.bufPrint(&buffer, "{{\"entities\":[{{\"fur\":\"{s}\"}},{{\"fur\":\"{s}\"}},{{\"fur\":\"{s}\"}}]}}", .{ encoded, encoded, encoded });
    try expectEqual(save.Over.coats, save.over(three));
}
