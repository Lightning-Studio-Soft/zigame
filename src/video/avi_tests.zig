//! The video file, taken apart again: its lists nest and add up, the index
//! points at every picture and block of sound, the totals say what went in, and
//! the pictures read back.
const std = @import("std");
const avi = @import("avi.zig");
const jpeg = @import("../image/jpeg.zig");
const jpeg_encode = @import("../image/jpeg_encode.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn wordAt(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

/// Where the chunk or list named `id` starts, searched from `from`.
fn find(bytes: []const u8, from: usize, id: []const u8) !usize {
    return std.mem.indexOfPos(u8, bytes, from, id) orelse {
        std.debug.print("no {s}\n", .{id});
        return error.NoChunk;
    };
}

/// A recording of `count` pictures at `fps` with a tone; the file's bytes.
fn record(tmp: *std.testing.TmpDir, options: avi.Options, count: u32) ![]u8 {
    {
        const file = try tmp.dir.createFile(io, "clip.avi", .{});
        defer file.close(io);
        var writer: avi.Writer = try .init(allocator, io, file, options);
        defer writer.deinit();
        const encoder: jpeg_encode.Encoder = try .init(options.width, options.height, 85);
        const pixels = try allocator.alloc(u8, @as(usize, options.width) * options.height * 4);
        defer allocator.free(pixels);
        var picture: std.ArrayList(u8) = .empty;
        defer picture.deinit(allocator);
        const sound = options.sound orelse avi.Sound{};
        const samples = try allocator.alloc(i16, sound.rate / options.fps * sound.channels);
        defer allocator.free(samples);
        for (0..count) |index| {
            // Brighter with every picture, so their order shows.
            @memset(pixels, @intCast(40 + index * 20));
            picture.clearRetainingCapacity();
            try encoder.encode(allocator, pixels, &picture);
            try writer.picture(picture.items);
            for (samples, 0..) |*sample, position| sample.* = @intCast(@mod(position * 97 + index, 2000));
            try writer.samples(samples);
        }
        try writer.finish();
    }
    return tmp.dir.readFileAlloc(io, "clip.avi", allocator, .limited(1 << 24));
}

test "the file's lists add up, and the index finds every picture and block of sound" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try record(&tmp, .{ .width = 64, .height = 48, .fps = 30 }, 7);
    defer allocator.free(bytes);

    try expectEqualStrings("RIFF", bytes[0..4]);
    try expectEqual(bytes.len - 8, wordAt(bytes, 4));
    try expectEqualStrings("AVI LIST", bytes[8..16]);
    // The header list ends exactly where `movi`'s begins, and that where the index does.
    const movi_list = 20 + wordAt(bytes, 16);
    try expectEqualStrings("LIST", bytes[movi_list..][0..4]);
    try expectEqualStrings("movi", bytes[movi_list + 8 ..][0..4]);
    const index_at = movi_list + 8 + wordAt(bytes, movi_list + 4);
    try expectEqualStrings("idx1", bytes[index_at..][0..4]);
    try expectEqual(bytes.len, index_at + 8 + wordAt(bytes, index_at + 4));

    const main = try find(bytes, 0, "avih") + 8;
    try expectEqual(@as(u32, 33_333), wordAt(bytes, main));
    try expectEqual(@as(u32, 7), wordAt(bytes, main + 16));
    try expectEqual(@as(u32, 2), wordAt(bytes, main + 24));
    const video = try find(bytes, 0, "vidsMJPG");
    try expectEqual(@as(u32, 30), wordAt(bytes, video + 24) / wordAt(bytes, video + 20));
    try expectEqual(@as(u32, 7), wordAt(bytes, video + 32));
    // As long as the pictures: 7 thirtieths of a second.
    const sound = try find(bytes, 0, "auds");
    try expectEqual(@as(u32, 48_000 / 30 * 7), wordAt(bytes, sound + 32));

    var pictures: usize = 0;
    var row: usize = index_at + 8;
    while (row < bytes.len) : (row += 16) {
        const at = movi_list + 8 + wordAt(bytes, row + 8);
        const size = wordAt(bytes, row + 12);
        try expectEqualStrings(bytes[row..][0..4], bytes[at..][0..4]);
        try expectEqual(size, wordAt(bytes, at + 4));
        try expect(at % 2 == 0);
        if (bytes[row + 2] != 'd') continue;
        var image = try jpeg.decode(allocator, bytes[at + 8 ..][0..size]);
        defer image.deinit(allocator);
        try expectEqual(@as(u32, 64), image.width);
        try expect(@abs(@as(i32, image.rgba[0]) - @as(i32, @intCast(40 + pictures * 20))) <= 2);
        pictures += 1;
    }
    try expectEqual(@as(usize, 7), pictures);
}

test "a file with no sound has one stream" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try record(&tmp, .{ .width = 32, .height = 32, .fps = 60, .sound = null }, 3);
    defer allocator.free(bytes);
    try expectEqual(@as(u32, 1), wordAt(bytes, try find(bytes, 0, "avih") + 8 + 24));
    try expect(std.mem.indexOf(u8, bytes, "auds") == null and std.mem.indexOf(u8, bytes, "01wb") == null);
    const movi_list = 20 + wordAt(bytes, 16);
    try expectEqualStrings("movi", bytes[movi_list + 8 ..][0..4]);
}

test "a full file takes no more and still ends well" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "clip.avi", .{});
    defer file.close(io);
    var writer: avi.Writer = try .init(allocator, io, file, .{ .width = 16, .height = 16, .fps = 30 });
    defer writer.deinit();
    try writer.picture("a picture");
    const at = writer.at;
    writer.at = avi.max_bytes;
    try expect(writer.isFull());
    try writer.picture("one too many");
    try writer.samples(&.{ 1, 2 });
    try expectEqual(@as(u32, 1), writer.pictures);
    writer.at = at;
    try writer.finish();
}
