//! `copy_file.copyFile`: a copy that cannot be written fails with the reason,
//! never a panic, and leaves nothing under the name; and nothing in src/
//! calls the pinned std's `Dir.copyFile`, nor its `Dir.copyFileAbsolute`.
const std = @import("std");
const builtin = @import("builtin");
const copy_file = @import("copy_file.zig");
const folder_walk = @import("folder_walk.zig");

const allocator = std.testing.allocator;

test "a copy that runs out of room fails with why and leaves nothing behind, instead of a panic" {
    // A file-size limit fails the copy's write the way a full disk does: the
    // kernel answers the same sendfile with EFBIG where a full disk answers
    // ENOSPC (the 2026-11-13 Linux verify: a /publish Build on a full disk
    // panicked in std's copyFile, "attempt to use null value"). Linux only:
    // there the copy is a sendfile the limit stops; macOS copied the whole
    // file under the same limit ("expected error.FileTooBig, found void",
    // the Mac's verify), so the limit cannot stand in for a full disk there.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [64 * 1024]u8 = undefined;
    @memset(&bytes, 'z');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = &bytes });

    const posix = std.posix;
    // Past the limit the kernel also sends SIGXFSZ, which ends the process
    // unless it is ignored.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    var previous_action: posix.Sigaction = undefined;
    posix.sigaction(.XFSZ, &ignore, &previous_action);
    defer posix.sigaction(.XFSZ, &previous_action, null);
    const previous_limit = try posix.getrlimit(.FSIZE);
    try posix.setrlimit(.FSIZE, .{ .cur = 4096, .max = previous_limit.max });
    const result = copy_file.copyFile(tmp.dir, "big.bin", tmp.dir, "copy.bin", io, .{});
    try posix.setrlimit(.FSIZE, previous_limit);

    try std.testing.expectError(error.FileTooBig, result);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "copy.bin", .{}));
}

test "a copy that can be written is the same bytes, with the source's permissions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "the same bytes\n" });
    try copy_file.copyFile(tmp.dir, "a.txt", tmp.dir, "deeper/b.txt", io, .{ .make_path = true });
    const copied = try tmp.dir.readFileAlloc(io, "deeper/b.txt", allocator, .limited(1024));
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("the same bytes\n", copied);
    // Over an existing file by default, as std's does.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "newer\n" });
    try copy_file.copyFile(tmp.dir, "a.txt", tmp.dir, "deeper/b.txt", io, .{});
    const replaced = try tmp.dir.readFileAlloc(io, "deeper/b.txt", allocator, .limited(1024));
    defer allocator.free(replaced);
    try std.testing.expectEqualStrings("newer\n", replaced);
}

/// Whether `source` calls a `copyFile` or `copyFileAbsolute` other than this
/// module's.
fn callsStdCopyFile(source: []const u8) bool {
    var rest = source;
    while (std.mem.indexOf(u8, rest, ".copyFile")) |at| {
        const after = rest[at + ".copyFile".len ..];
        const called = std.mem.startsWith(u8, after, "(") or std.mem.startsWith(u8, after, "Absolute(");
        const line_start = if (std.mem.lastIndexOfScalar(u8, rest[0..at], '\n')) |newline| newline + 1 else 0;
        const before = std.mem.trimStart(u8, rest[line_start..at], " \t");
        const ours = std.mem.endsWith(u8, rest[0..at], "copy_file");
        if (called and !ours and !std.mem.startsWith(u8, before, "//")) return true;
        rest = after;
    }
    return false;
}

test "the scan tells std's copyFile from ours and from a comment" {
    try std.testing.expect(callsStdCopyFile("    try Dir.cwd().copyFile(a, Dir.cwd(), b, io, .{});"));
    try std.testing.expect(callsStdCopyFile("from.copyFile(rel, to, rel, io, .{}) catch return error.IoFailed;"));
    try std.testing.expect(callsStdCopyFile("    std.Io.Dir.copyFileAbsolute(source, destination, io, .{}) catch |err| {"));
    try std.testing.expect(!callsStdCopyFile("    try copy_file.copyFile(Dir.cwd(), a, Dir.cwd(), b, io, .{});"));
    try std.testing.expect(!callsStdCopyFile("    // never Dir.copyFile(...): it panics"));
}

test "nothing in src/ calls the pinned std's Dir.copyFile, which panics when a copy cannot be written" {
    // A test binary runs at the build root.
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(std.testing.io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, std.testing.io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        if (std.mem.eql(u8, entry.path, "util/copy_file.zig") or std.mem.eql(u8, entry.path, "util\\copy_file.zig")) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        if (!callsStdCopyFile(source)) continue;
        offenders += 1;
        std.debug.print("src/{s}: calls std's Dir.copyFile; use util/copy_file.zig\n", .{entry.path});
    }
    // A green run that read nothing is not a green run.
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
