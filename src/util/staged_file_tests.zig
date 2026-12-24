//! `staged_file.create`: the folder it opened is closed again, whether the file
//! took its place, was given up or could never be made; and nothing in src/
//! calls the pinned std's `Dir.createFileAtomic`, which keeps it open.
const std = @import("std");
const builtin = @import("builtin");
const folder_walk = @import("folder_walk.zig");
const staged_file = @import("staged_file.zig");
const open_files = @import("../harness/open_files.zig");

const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;

/// Writes `bytes` and puts them in place, over another file or, with
/// `replace` off, where none is.
fn put(dir: Dir, path: []const u8, bytes: []const u8, replace: bool) !void {
    var staged = try staged_file.create(dir, io, path, .{ .make_path = true, .replace = replace });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, bytes);
    if (replace) try staged.replace(io) else try staged.link(io);
}

test "a file takes its place, in a folder that was not there, over another file or where none is, and its folder is closed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try open_files.expectNoneKept(8, tmp.dir, struct {
        fn all(dir: Dir) !void {
            try put(dir, "deep/down/list.txt", "the first", true);
            try put(dir, "deep/down/list.txt", "the second", true);
            try dir.deleteFile(io, "deep/down/list.txt");
            try put(dir, "deep/down/list.txt", "the third", false);
            try testing.expectError(error.PathAlreadyExists, put(dir, "deep/down/list.txt", "the fourth", false));
            try put(dir, "beside.txt", "no folder in its name", true);
        }
    }.all);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("the third", try tmp.dir.readFile(io, "deep/down/list.txt", &buffer));
    try testing.expectEqualStrings("no folder in its name", try tmp.dir.readFile(io, "beside.txt", &buffer));
    // Nothing is left beside it, and the folder above can have another name at
    // once: Windows refuses that above an open one.
    try tmp.dir.rename("deep", tmp.dir, "other", io);
    var folder = try tmp.dir.openDir(io, "other/down", .{ .iterate = true });
    defer folder.close(io);
    var iterator = folder.iterate();
    while (try iterator.next(io)) |entry| try testing.expectEqualStrings("list.txt", entry.name);
}

test "a folder that takes no new file is closed again each time a file is refused" {
    // Windows makes a file in a folder that may only be read, and root does
    // everywhere.
    if (builtin.os.tag == .windows or std.posix.system.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "read only");
    var folder = try tmp.dir.openDir(io, "read only", .{ .iterate = true });
    defer folder.close(io);
    try folder.setPermissions(io, .fromMode(0o555));
    defer folder.setPermissions(io, .fromMode(0o755)) catch {};
    try open_files.expectNoneKept(8, tmp.dir, struct {
        fn refused(dir: Dir) !void {
            try testing.expectError(error.AccessDenied, put(dir, "read only/list.txt", "", true));
        }
    }.refused);
}

test "nothing in src/ calls the pinned std's Dir.createFileAtomic, which leaves the folder open when it fails" {
    // A test binary runs at the build root.
    var dir = try Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.startsWith(u8, entry.basename, "staged_file")) continue;
        // The browser's stand-in for a game is a program of one file.
        if (std.mem.eql(u8, entry.basename, "stub_game.zig")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        scanned += 1;
        if (std.mem.indexOf(u8, source, ".createFileAtomic(") == null) continue;
        offenders += 1;
        std.debug.print("src/{s}: calls std's Dir.createFileAtomic; use util/staged_file.zig\n", .{entry.path});
    }
    // A green run that read nothing is not a green run.
    try testing.expect(scanned > 100);
    try testing.expectEqual(@as(usize, 0), offenders);
}
