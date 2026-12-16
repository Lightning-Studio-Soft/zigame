const std = @import("std");
const content_hash = @import("content_hash.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn rootOf(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const length = try tmp.dir.realPath(io, buffer);
    return buffer[0..length];
}

test "a folder hashes like the same files in memory, in any order, and a hash is well formed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "package.json", "{\"name\":\"kit\"}\n");
    try write(tmp.dir, "scripts/a.lua", "print(1)\n");
    try write(tmp.dir, "scripts/b.lua", "print(2)\n");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &buffer);

    const on_disk = try content_hash.ofDir(allocator, io, root);
    const in_memory = try content_hash.ofFiles(allocator, &.{
        .{ .path = "scripts/b.lua", .contents = "print(2)\n" },
        .{ .path = "package.json", .contents = "{\"name\":\"kit\"}\n" },
        .{ .path = "scripts/a.lua", .contents = "print(1)\n" },
    });
    try expectEqualStrings(&in_memory, &on_disk);
    try expect(content_hash.isWellFormed(&on_disk));
    try expect(!content_hash.isWellFormed("sha256-XYZ"));
    try expect(!content_hash.isWellFormed("md5-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"));

    const listed = try content_hash.listFiles(allocator, io, root);
    defer content_hash.freeList(allocator, listed);
    try expectEqual(@as(usize, 3), listed.len);
    try expectEqualStrings("package.json", listed[0]);
    try expectEqualStrings("scripts/a.lua", listed[1]);
}

test "one changed byte, a renamed file or an added file changes the hash; a CRLF checkout does not" {
    const base = try content_hash.ofFiles(allocator, &.{.{ .path = "a.lua", .contents = "x = 1\ny = 2\n" }});
    const changed = try content_hash.ofFiles(allocator, &.{.{ .path = "a.lua", .contents = "x = 1\ny = 3\n" }});
    const renamed = try content_hash.ofFiles(allocator, &.{.{ .path = "b.lua", .contents = "x = 1\ny = 2\n" }});
    const added = try content_hash.ofFiles(allocator, &.{
        .{ .path = "a.lua", .contents = "x = 1\ny = 2\n" },
        .{ .path = "c.lua", .contents = "" },
    });
    const crlf = try content_hash.ofFiles(allocator, &.{.{ .path = "a.lua", .contents = "x = 1\r\ny = 2\r\n" }});
    try expect(!std.mem.eql(u8, &base, &changed));
    try expect(!std.mem.eql(u8, &base, &renamed));
    try expect(!std.mem.eql(u8, &base, &added));
    try expectEqualStrings(&base, &crlf);
    // A lone CR is content: only the pair is a line ending.
    const lone_cr = try content_hash.ofFiles(allocator, &.{.{ .path = "a.lua", .contents = "x = 1\ry = 2\n" }});
    try expect(!std.mem.eql(u8, &base, &lone_cr));
}

test "a nested .git folder is never part of a package" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "package.json", "{}");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &buffer);
    const before = try content_hash.ofDir(allocator, io, root);
    try write(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try write(tmp.dir, "sub/.git/config", "[core]\n");
    const after = try content_hash.ofDir(allocator, io, root);
    try expectEqualStrings(&before, &after);
}

test "a folder that is not there cannot be hashed" {
    try std.testing.expectError(error.ReadFailed, content_hash.ofDir(allocator, io, "Z:/definitely/not/a/package"));
}
