//! `carried_files.zig`: what a build would carry, told without one. That it is
//! what a build does carry is `web_archive_tests.zig`'s, which has both.
const std = @import("std");
const carried_files = @import("carried_files.zig");

const testing = std.testing;

fn write(tmp: *std.testing.TmpDir, path: []const u8, bytes: usize) !void {
    if (std.fs.path.dirname(path)) |folder| try tmp.dir.createDirPath(testing.io, folder);
    const data = try testing.allocator.alloc(u8, bytes);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "carried files: the largest first, two alike by name, and nothing of the workshop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(&tmp, "project.json", 10);
    try write(&tmp, "assets/b.png", 700);
    try write(&tmp, "assets/a.png", 700);
    try write(&tmp, "assets/kits/deep/down/theme.wav", 5000);
    try write(&tmp, "empty.txt", 0);
    // A game may have called a table of its own that before there were any
    // measurements beside a recording.
    try write(&tmp, "data/engine.perf.json", 20);
    // None of these ships, however large.
    for ([_][]const u8{ "dist/My Game/game", ".zigame/cooked/a.png", ".git/objects/ab", "assets/hero.blend", "studio.pfx", "bug.replay.perf.json", "AGENTS.md", ".env", "server/.env.local" }) |path| try write(&tmp, path, 90_000);

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const files = try carried_files.list(arena, testing.io, root);
    const expected = [_]carried_files.File{
        .{ .path = "assets/kits/deep/down/theme.wav", .bytes = 5000 },
        .{ .path = "assets/a.png", .bytes = 700 },
        .{ .path = "assets/b.png", .bytes = 700 },
        .{ .path = "data/engine.perf.json", .bytes = 20 },
        .{ .path = "project.json", .bytes = 10 },
        .{ .path = "empty.txt", .bytes = 0 },
    };
    try testing.expectEqual(expected.len, files.len);
    for (expected, files) |want, got| {
        try testing.expectEqualStrings(want.path, got.path);
        try testing.expectEqual(want.bytes, got.bytes);
    }
    // A folder that is not there carries nothing.
    try testing.expectEqual(@as(usize, 0), (try carried_files.list(arena, testing.io, try std.fs.path.join(arena, &.{ root, "gone" }))).len);
}
