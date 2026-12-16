//! `assets/cooked.zig`: what is kept comes back, what was spoiled does not,
//! and nothing outside `.zigame/cooked/` is written.
const std = @import("std");
const cooked = @import("cooked.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

fn keyFor(text: []const u8) cooked.Key {
    var maker = cooked.KeyMaker.init("test 1");
    maker.add(text);
    return maker.key();
}

test "cooked: what is kept comes back under its key, spoiled bytes do not, and the project's files stay as they were" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/a.glb", .data = "model" });
    const absolute = try tmp.dir.realPathFileAlloc(io, "assets/a.glb", allocator);
    defer allocator.free(absolute);
    const store = cooked.Store.of(.{ .io = io, .allocator = allocator }, "assets/a.glb", absolute).?;
    // A path that is not this key's is no project's.
    try std.testing.expectEqual(null, cooked.Store.of(.{ .io = io, .allocator = allocator }, "assets/b.glb", absolute));
    try std.testing.expectEqual(null, cooked.Store.of(.{ .io = io, .allocator = allocator }, "ssets/a.glb", absolute));

    try std.testing.expectEqual(null, store.read(allocator, keyFor("one")));
    store.keep(allocator, keyFor("one"), "made of one");
    const back = store.read(allocator, keyFor("one")).?;
    defer allocator.free(back);
    try std.testing.expectEqualStrings("made of one", back);
    try std.testing.expectEqual(null, store.read(allocator, keyFor("two")));

    var names = tmp.dir.iterate();
    while (try names.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "assets") or std.mem.eql(u8, entry.name, ".zigame"));
    }
    const path = ".zigame/cooked/" ++ keyFor("one");
    const bytes = try tmp.dir.readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(bytes);
    for ([_]usize{ 0, 9, bytes.len - 1 }) |at| {
        bytes[at] ^= 1;
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        try std.testing.expectEqual(null, store.read(allocator, keyFor("one")));
        bytes[at] ^= 1;
    }
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes[0..10] });
    try std.testing.expectEqual(null, store.read(allocator, keyFor("one")));
}

test "cooked: a project's root is found whichever way its paths lean" {
    const rootOf = cooked.Store.rootOf;
    try std.testing.expectEqualStrings("/home/me/game/", rootOf("assets/a.glb", "/home/me/game/assets/a.glb", false).?);
    // Windows spells the same file with either separator, or both.
    for ([_][]const u8{ "D:\\game\\assets\\a.glb", "D:\\game\\assets/a.glb", "D:/game/assets/a.glb" }) |absolute| {
        const root = rootOf("assets/a.glb", absolute, true) orelse return error.NoRoot;
        try std.testing.expectEqual(@as(usize, "D:/game/".len), root.len);
    }
    // Elsewhere a backslash is part of a name.
    try std.testing.expectEqual(null, rootOf("assets/a.glb", "/game/assets\\a.glb", false));
    try std.testing.expectEqual(null, rootOf("assets/b.glb", "D:\\game\\assets\\a.glb", true));
    try std.testing.expectEqual(null, rootOf("ssets/a.glb", "D:\\game\\assets\\a.glb", true));
    try std.testing.expectEqual(null, rootOf("assets/a.glb", "assets/a.glb", true));
}

test "cooked: two parts are never one other, and the maker's version is part of the key" {
    var ab = cooked.KeyMaker.init("test 1");
    ab.add("a");
    ab.add("b");
    var joined = cooked.KeyMaker.init("test 1");
    joined.add("ab");
    joined.add("");
    var later = cooked.KeyMaker.init("test 2");
    later.add("a");
    later.add("b");
    const first = ab.key();
    try std.testing.expect(!std.mem.eql(u8, &first, &joined.key()));
    try std.testing.expect(!std.mem.eql(u8, &first, &later.key()));
}

test "cooked: the folder is held to its limit, the oldest first" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "0123456789" });
        try std.Io.sleep(io, .fromMilliseconds(15), .awake);
    }
    cooked.trim(allocator, io, path, 40);
    try tmp.dir.access(io, "a", .{});
    cooked.trim(allocator, io, path, 36);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "a", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "b", .{}));
    try tmp.dir.access(io, "c", .{});
    try tmp.dir.access(io, "d", .{});
}

test "cooked: a body is read to its end and not past it" {
    var walk = cooked.Walk{ .bytes = &.{ 1, 0, 0, 0, 7, 8 } };
    try std.testing.expectEqual(@as(?u32, 1), walk.number(u32));
    try std.testing.expectEqual(null, walk.slice(std.math.maxInt(usize)));
    try std.testing.expectEqual(null, walk.number(u32));
    try std.testing.expect(!walk.done());
    try std.testing.expectEqualSlices(u8, &.{ 7, 8 }, walk.slice(2).?);
    try std.testing.expect(walk.done());
}
