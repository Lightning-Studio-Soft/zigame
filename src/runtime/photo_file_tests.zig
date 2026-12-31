const std = @import("std");
const testing = std.testing;
const files = @import("photo_file.zig");
const png = @import("../image/png.zig");

test "player photo: a synced folder may have an unknown kind, but a file or link is never opened" {
    try testing.expect(files.allowsOpen(.directory));
    try testing.expect(files.allowsOpen(.unknown));
    try testing.expect(!files.allowsOpen(.sym_link));
    try testing.expect(!files.allowsOpen(.file));
}

test "player photo: privacy docs name both ways a game can reach Pictures" {
    for (@import("docs_bundle").files) |file| {
        if (!std.mem.eql(u8, file.path, "docs/PRIVACY.md")) continue;
        for ([_][]const u8{ "Pictures", "zigame.photo.take", "zigame.photo.open_folder", ".zigame/test-out/photos" }) |word| {
            try testing.expect(std.mem.indexOf(u8, file.bytes, word) != null);
        }
        return;
    }
    return error.MissingPrivacyDoc;
}

test "player photo: the album describes the two pictures side by side" {
    const description = std.mem.sliceTo(@embedFile("photo_album.zig"), '\n');
    try testing.expect(std.mem.indexOf(u8, description, "two pictures side by side") != null);
    try testing.expectEqual(2, @import("photo_album.zig").names.len);
}

test "player photo: a computer or a program that cannot draw, and a card that refuses to, is named in words, not by an error's name" {
    for ([_]anyerror{ error.CardRefused, error.NoRenderer, error.NoGpuAdapter, error.FailedToCreateInstance, error.FailedToGetDevice }) |err| {
        const words = files.reason(err);
        try testing.expect(!std.mem.eql(u8, words, @errorName(err)));
        try testing.expect(std.mem.indexOfScalar(u8, words, ' ') != null);
    }
}

test "player photo: where nothing can draw, one sentence, whichever program plays the game" {
    // Two processes of one play-test run may meet two of these.
    for ([_]anyerror{ error.NoGpuAdapter, error.FailedToCreateInstance, error.FailedToGetDevice }) |err| {
        try testing.expectEqualStrings(files.reason(error.NoRenderer), files.reason(err));
    }
}

test "player photo: only one safe game folder, including accented titles" {
    var buffer: [@import("../package/name.zig").max_len]u8 = undefined;
    try testing.expectEqualStrings("Café & Sea", files.gameFolder(&buffer, "Café & Sea"));
    for ([_][]const u8{ "../..", "a/b", "a\\b", "foo:bar", "C:\\", "nul", "con.png", "\x00", " ..", "" }) |title| {
        const folder = files.gameFolder(&buffer, title);
        try testing.expect(folder.len > 0 and std.mem.indexOfAny(u8, folder, "./\\:\x00") == null);
        try testing.expect(!@import("../package/name.zig").isReserved(folder));
    }
}

test "player photo: same second gives two different PNGs and an occupied file survives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(testing.io, &path)];
    const location = files.Location{ .base = root, .game = "Studio" };
    var name: files.Name = undefined;
    const orange = [_]u8{ 250, 104, 25, 255 };
    const white: [4]u8 = @splat(255);
    try testing.expectEqualStrings("1970-01-01_000000-001.png", try files.write(testing.io, location, 1, 1, &orange, 0, &name));
    try testing.expectEqualStrings("1970-01-01_000000-002.png", try files.write(testing.io, location, 1, 1, &white, 0, &name));
    const first = try tmp.dir.readFileAlloc(testing.io, "Studio/1970-01-01_000000-001.png", testing.allocator, .limited(4096));
    defer testing.allocator.free(first);
    var image = try png.decode(testing.allocator, first);
    defer image.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &orange, image.rgba);
    const missing = try std.fs.path.join(testing.allocator, &.{ root, "missing" });
    defer testing.allocator.free(missing);
    try testing.expectError(error.FileNotFound, files.write(testing.io, .{ .base = missing, .game = "Studio" }, 1, 1, &white, 0, &name));
    try testing.expectEqualStrings("The disk is full", files.reason(error.NoSpaceLeft));
}

test "player photo: a link cannot redirect either the game's album or test output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(testing.io, &path)];
    try tmp.dir.createDir(testing.io, "elsewhere", .default_dir);
    tmp.dir.symLink(testing.io, "elsewhere", ".zigame", .{ .is_directory = true }) catch return error.SkipZigTest;
    for ([_]?[]const u8{ ".zigame", null }) |game| {
        const location = files.Location{ .base = root, .game = game };
        if (location.open(testing.io)) |opened| {
            opened.close(testing.io);
            return error.FollowedLink;
        } else |_| {}
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "elsewhere/test-out", .{}));
}
