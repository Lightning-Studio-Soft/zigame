const std = @import("std");
const install = @import("install.zig");
const content_hash = @import("content_hash.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

fn exists(root: []const u8, rel: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ root, rel }) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

test "a package laid down from memory or from a checkout lands whole, without .git, and hashes as its files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];

    const files = [_]content_hash.File{
        .{ .path = "package.json", .contents = "{}" },
        .{ .path = "scripts/a.lua", .contents = "return 1\n" },
    };
    const from_memory = try install.layDown(allocator, io, root, "kit", .{ .files = &files });
    try expectEqualStrings(&(try content_hash.ofFiles(allocator, &files)), &from_memory);
    try expect(exists(root, "packages/kit/scripts/a.lua"));

    // A checkout: its .git stays behind.
    try tmp.dir.createDirPath(io, "checkout/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/.git/HEAD", .data = "ref" });
    try tmp.dir.createDirPath(io, "checkout/scripts");
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/package.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/scripts/b.lua", .data = "return 2\n" });
    const checkout = try std.fs.path.join(allocator, &.{ root, "checkout" });
    defer allocator.free(checkout);
    // Replacing: the old files go, the new ones come.
    _ = try install.layDown(allocator, io, root, "kit", .{ .dir = checkout });
    try expect(!exists(root, "packages/kit/scripts/a.lua"));
    try expect(exists(root, "packages/kit/scripts/b.lua"));
    try expect(!exists(root, "packages/kit/.git"));

    // No staging folder is left behind.
    const scratch = try std.fs.path.join(allocator, &.{ root, ".zigame", "packages" });
    defer allocator.free(scratch);
    var scratch_dir = try std.Io.Dir.cwd().openDir(io, scratch, .{ .iterate = true });
    defer scratch_dir.close(io);
    var iterator = scratch_dir.iterate();
    try expect((try iterator.next(io)) == null);

    // Removing the last package takes `packages/` with it; another stays.
    _ = try install.layDown(allocator, io, root, "other", .{ .files = &files });
    try install.remove(allocator, io, root, "kit");
    try expect(!exists(root, "packages/kit"));
    try expect(exists(root, "packages/other"));
    try install.remove(allocator, io, root, "other");
    try expect(!exists(root, "packages"));
    // Removing what is not there is nothing.
    try install.remove(allocator, io, root, "never");
}

test "the folder names are project-relative and forward-slashed" {
    const rel = try install.relativeFolder(allocator, "kit");
    defer allocator.free(rel);
    try expectEqualStrings("packages/kit", rel);
}
