//! Folders for one run (`scratch_dir.zig`): their names, and which of them the
//! next one deletes.
const std = @import("std");
const scratch_dir = @import("scratch_dir.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expectEqual = std.testing.expectEqual;

test "a new name says when it was made, and no two are the same" {
    const before = std.Io.Timestamp.now(io, .real).toSeconds();
    const one = try scratch_dir.newName(allocator, io, "saves");
    defer allocator.free(one);
    const other = try scratch_dir.newName(allocator, io, "saves");
    defer allocator.free(other);
    const made = scratch_dir.madeAt(one, "saves").?;
    try std.testing.expect(made >= before and made <= std.Io.Timestamp.now(io, .real).toSeconds());
    try std.testing.expect(!std.mem.eql(u8, one, other));
}

test "only a name that was made here says when" {
    try expectEqual(@as(?i64, 1000), scratch_dir.madeAt("replay-1000-0011223344556677", "replay"));
    for ([_][]const u8{
        "",
        "replay",
        "replay-",
        "replay-1000",
        "replay-1000-",
        "replay-1000-00112233",
        "replay-1000-001122334455667z",
        "replay-1000-0011223344556677-1",
        "replay-soon-0011223344556677",
        "replay-99999999999999999999-0011223344556677",
        "replays-1000-0011223344556677",
        "my-replay-1000-0011223344556677",
        "saves-1000-0011223344556677",
    }) |name| try expectEqual(@as(?i64, null), scratch_dir.madeAt(name, "replay"));
}

test "a folder of a day ago and more goes; a young one, a file, a link and anything else stays" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const parent = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const young = try scratch_dir.newName(allocator, io, "replay");
    defer allocator.free(young);
    // A clock that was ahead made this one.
    const ahead = "replay-99999999999-0011223344556677";
    const old = [_][]const u8{ "replay-1000-0011223344556677", "replay-2000-8899aabbccddeeff" };
    const kept = [_][]const u8{ young, ahead, "replay-1000", "replay-mine", "saves-1000-0011223344556677" };
    for (old ++ kept) |name| {
        try tmp.dir.createDirPath(io, name);
        var folder = try tmp.dir.openDir(io, name, .{});
        defer folder.close(io);
        try folder.createDirPath(io, "copy/scenes");
        try folder.writeFile(io, .{ .sub_path = "copy/project.json", .data = "{}" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "replay-3000-0011223344556677", .data = "a file" });
    // Making a link needs a right of its own on Windows.
    const linked = if (tmp.dir.symLink(io, "replay-mine", "replay-4000-0011223344556677", .{ .is_directory = true })) |_| true else |_| false;

    scratch_dir.clearLeft(io, parent, "replay");
    for (old) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, name, .{}));
    for (kept) |name| {
        var folder = try tmp.dir.openDir(io, name, .{});
        defer folder.close(io);
        try folder.access(io, "copy/project.json", .{});
    }
    try tmp.dir.access(io, "replay-3000-0011223344556677", .{});
    if (linked) try tmp.dir.access(io, "replay-4000-0011223344556677/copy/project.json", .{});
    // A folder that is not there has nothing left in it.
    scratch_dir.clearLeft(io, "/no/such/folder", "replay");
}
