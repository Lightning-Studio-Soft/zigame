const std = @import("std");
const behaviours = @import("behaviours.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

fn write(dir: std.Io.Dir, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = "-- a behaviour\n" });
}

test "the project's own scripts come first, then each package's, each sorted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "scripts/zebra.lua");
    try write(tmp.dir, "scripts/apple.lua");
    try write(tmp.dir, "scripts/notes.txt");
    try write(tmp.dir, "packages/walkers/scripts/walker.lua");
    try write(tmp.dir, "packages/coins/scripts/coin.lua");
    try write(tmp.dir, "packages/coins/prefabs/coin.json");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];

    var listed = try behaviours.list(allocator, io, root);
    defer listed.deinit();
    try expectEqual(@as(usize, 4), listed.items.len);
    try expectEqualStrings("scripts/apple.lua", listed.items[0].path);
    try expectEqualStrings("", listed.items[0].package);
    try expectEqualStrings("apple", listed.items[0].name);
    try expectEqualStrings("scripts/zebra.lua", listed.items[1].path);
    try expectEqualStrings("packages/coins/scripts/coin.lua", listed.items[2].path);
    try expectEqualStrings("coins", listed.items[2].package);
    try expectEqualStrings("coin", listed.items[2].name);
    try expectEqualStrings("packages/walkers/scripts/walker.lua", listed.items[3].path);
}

test "a project with no scripts and no packages lists nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var listed = try behaviours.list(allocator, io, root);
    defer listed.deinit();
    try expectEqual(@as(usize, 0), listed.items.len);
}
