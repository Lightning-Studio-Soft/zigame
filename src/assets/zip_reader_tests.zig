//! `assets/zip_reader.zig`: a kit's archive reads back byte for byte, and every
//! way an archive can lie — a name that climbs out, two entries with one name,
//! a size or a CRC that is not true, more than it may hold — is refused before
//! anything is written.
const std = @import("std");
const zip = @import("zip_reader.zig");
const fixtures = @import("zip_fixtures.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `text` `count` times over (`"a" ** n` is gone on this Zig master: the
/// tokenizer reads `* *`).
fn repeated(comptime text: []const u8, comptime count: usize) [text.len * count]u8 {
    var out: [text.len * count]u8 = undefined;
    for (0..count) |index| @memcpy(out[index * text.len ..][0..text.len], text);
    return out;
}

fn openOk(bytes: []const u8) !zip.Archive {
    var diag = zip.Diag{};
    return zip.Archive.open(allocator, bytes, .{}, &diag) catch |err| {
        std.debug.print("unexpected refusal: {s}: {s}\n", .{ @errorName(err), diag.message() });
        return err;
    };
}

test "stored and deflated entries read back byte for byte; folders carry no file" {
    const text: []const u8 = &comptime repeated("the quick brown fox jumps over the lazy dog ", 40);
    const bytes = try fixtures.build(allocator, &.{
        .{ .name = "kenney_kit/", .bytes = "" },
        .{ .name = "kenney_kit/License.txt", .bytes = "CC0" },
        .{ .name = "kenney_kit/Models/GLB format/block.glb", .bytes = text, .deflate = true },
        .{ .name = "kenney_kit\\Textures\\colormap.png", .bytes = "pixels" },
    });
    defer allocator.free(bytes);
    var archive = try openOk(bytes);
    defer archive.deinit();
    try expectEqual(@as(usize, 3), archive.entries.len);
    try expectEqualStrings("kenney_kit/License.txt", archive.entries[0].name);
    // A back slash is a folder separator, as unzippers on Windows read it.
    try expectEqualStrings("kenney_kit/Textures/colormap.png", archive.entries[2].name);

    const index = archive.find("kenney_kit/Models/GLB format/block.glb").?;
    try expectEqual(zip.Method.deflate, archive.entries[index].method);
    try expect(archive.entries[index].compressed_size < text.len);
    const inflated = try archive.read(allocator, index, .{});
    defer allocator.free(inflated);
    try expectEqualStrings(text, inflated);
    const stored = try archive.read(allocator, archive.find("kenney_kit/Textures/colormap.png").?, .{});
    defer allocator.free(stored);
    try expectEqualStrings("pixels", stored);
}

test "a name that could leave the folder refuses the whole archive, naming the entry" {
    const hostile = [_][]const u8{
        "../secret.txt",
        "kit/../../secret.txt",
        "..\\secret.txt",
        "/etc/passwd",
        "\\\\server\\share\\x.png",
        "C:/Windows/x.png",
        "C:x.png",
        "kit/./x.png",
        "kit//x.png",
        "kit/.. /x.png",
        "kit/x.png.",
        "kit/x\x00.png",
        "kit/\x01.png",
        "kit/\xff\xfe.png",
    };
    for (hostile) |name| {
        const bytes = try fixtures.build(allocator, &.{
            .{ .name = "kit/fine.png", .bytes = "fine" },
            .{ .name = name, .bytes = "evil" },
        });
        defer allocator.free(bytes);
        var diag = zip.Diag{};
        if (zip.Archive.open(allocator, bytes, .{}, &diag)) |opened| {
            var archive = opened;
            archive.deinit();
            std.debug.print("\naccepted an entry named \"{f}\"\n", .{std.zig.fmtString(name)});
            return error.TestExpectedError;
        } else |err| try expectEqual(error.RefusedName, err);
        try expect(std.mem.indexOf(u8, diag.message(), "entry") != null);
    }
}

test "two entries with one name refuse the archive: which wins would be the unzipper's guess" {
    const bytes = try fixtures.build(allocator, &.{
        .{ .name = "kit/colormap.png", .bytes = "first" },
        .{ .name = "kit\\colormap.png", .bytes = "second" },
    });
    defer allocator.free(bytes);
    var diag = zip.Diag{};
    try std.testing.expectError(error.RefusedName, zip.Archive.open(allocator, bytes, .{}, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "two entries") != null);
}

test "an entry whose size or CRC lies is corrupt, never a short or a long file" {
    const text: []const u8 = &comptime repeated("abcdefghijklmnopqrstuvwxyz", 20);
    // A deflated entry claiming fewer bytes than it inflates to (a bomb's
    // trick), more than it holds, and a CRC that is not its own.
    const cases = [_]fixtures.File{
        .{ .name = "short.bin", .bytes = text, .deflate = true, .claimed_size = 100 },
        .{ .name = "long.bin", .bytes = text, .deflate = true, .claimed_size = text.len + 50 },
        .{ .name = "crc.bin", .bytes = text, .deflate = true, .claimed_crc = 12345 },
        .{ .name = "stored-crc.bin", .bytes = text, .claimed_crc = 1 },
    };
    for (cases) |case| {
        const bytes = try fixtures.build(allocator, &.{case});
        defer allocator.free(bytes);
        var archive = try openOk(bytes);
        defer archive.deinit();
        try std.testing.expectError(error.Corrupt, archive.read(allocator, 0, .{}));
    }
    // A stored entry whose two sizes disagree is refused when listed.
    const stored = try fixtures.build(allocator, &.{.{ .name = "s.bin", .bytes = text, .claimed_size = 3 }});
    defer allocator.free(stored);
    var diag = zip.Diag{};
    try std.testing.expectError(error.Corrupt, zip.Archive.open(allocator, stored, .{}, &diag));
}

test "more entries or more bytes than the limits allow are refused" {
    const bytes = try fixtures.build(allocator, &.{
        .{ .name = "a.bin", .bytes = "1234" },
        .{ .name = "b.bin", .bytes = "5678" },
        .{ .name = "c.bin", .bytes = "9012" },
    });
    defer allocator.free(bytes);
    var diag = zip.Diag{};
    try std.testing.expectError(error.TooLarge, zip.Archive.open(allocator, bytes, .{ .max_entries = 2 }, &diag));
    try std.testing.expectError(error.TooLarge, zip.Archive.open(allocator, bytes, .{ .max_total_bytes = 10 }, &diag));
    var archive = try openOk(bytes);
    defer archive.deinit();
    try std.testing.expectError(error.TooLarge, archive.read(allocator, 0, .{ .max_entry_bytes = 3 }));
}

test "a file that is not a ZIP, and every truncation of one, is refused without a crash" {
    var diag = zip.Diag{};
    try std.testing.expectError(error.NotZip, zip.Archive.open(allocator, "not a zip at all, just words", .{}, &diag));
    try std.testing.expectError(error.NotZip, zip.Archive.open(allocator, "", .{}, &diag));

    const bytes = try fixtures.build(allocator, &.{
        .{ .name = "kit/a.png", .bytes = &comptime repeated("aaaa", 30), .deflate = true },
        .{ .name = "kit/b.png", .bytes = "bbbb" },
    });
    defer allocator.free(bytes);
    var length: usize = 0;
    while (length < bytes.len) : (length += 1) {
        // A prefix ends the end record early or names data past its end: an
        // error, or (never here) a smaller archive — never a read past it.
        if (zip.Archive.open(allocator, bytes[0..length], .{}, &diag)) |opened| {
            var archive = opened;
            defer archive.deinit();
            for (0..archive.entries.len) |index| {
                const data = archive.read(allocator, index, .{}) catch continue;
                allocator.free(data);
            }
        } else |_| {}
    }
}
