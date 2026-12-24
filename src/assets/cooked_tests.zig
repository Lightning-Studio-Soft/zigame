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

test "cooked: a name read from a file is a key only when it cannot lead out of the folder" {
    try std.testing.expectEqual(keyFor("one"), cooked.keyOf(keyFor("one")));
    for ([_][]const u8{ "../", "/", "\\", ".", "C:", "A", " ", "\x00" }) |part| {
        var name = keyFor("one");
        @memcpy(name[0..part.len], part);
        try std.testing.expectEqual(null, cooked.keyOf(name));
    }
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

const day: i96 = 24 * std.time.ns_per_hour;

/// Ten bytes, last read that many days ago.
fn put(dir: std.Io.Dir, name: []const u8, days: i96) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = "0123456789" });
    const file = try dir.openFile(io, name, .{ .mode = .read_write });
    defer file.close(io);
    const then = std.Io.Timestamp.now(io, .real).nanoseconds - days * day;
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(then) } });
}

fn there(dir: std.Io.Dir, buffer: []u8) ![]const u8 {
    var length: usize = 0;
    for ("abcdefgh") |name| {
        dir.access(io, &.{name}, .{}) catch continue;
        buffer[length] = name;
        length += 1;
    }
    return buffer[0..length];
}

test "cooked: what a project uses stays however large the folder is; what nobody read for a month goes, the oldest first" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    var buffer: [8]u8 = undefined;
    // `c` was read yesterday, and `d` just now.
    for ([_]struct { []const u8, i96 }{ .{ "a", 90 }, .{ "b", 50 }, .{ "c", 2 }, .{ "d", 0 } }) |file| try put(tmp.dir, file[0], file[1]);
    cooked.trim(allocator, io, path, .{ .room = 40 });
    try std.testing.expectEqualStrings("abcd", try there(tmp.dir, &buffer));
    cooked.trim(allocator, io, path, .{ .room = 39 });
    try std.testing.expectEqualStrings("cd", try there(tmp.dir, &buffer));
    // Over what it may hold, and all of it in use.
    cooked.trim(allocator, io, path, .{ .room = 10 });
    try std.testing.expectEqualStrings("cd", try there(tmp.dir, &buffer));
    // Unless it is over that as well.
    cooked.trim(allocator, io, path, .{ .room = 10, .most = 19 });
    try std.testing.expectEqualStrings("d", try there(tmp.dir, &buffer));

    // Opened after half a year: a month is counted from the last day it was
    // used, and what it needs is still there when it asks.
    for ([_]struct { []const u8, i96 }{ .{ "a", 300 }, .{ "b", 190 }, .{ "c", 185 }, .{ "d", 0 } }) |file| try put(tmp.dir, file[0], file[1]);
    cooked.trim(allocator, io, path, .{ .room = 15 });
    try std.testing.expectEqualStrings("bcd", try there(tmp.dir, &buffer));
}

test "cooked: a file that is read is marked with the day" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const absolute = try std.fs.path.join(allocator, &.{ root, "assets/a.png" });
    defer allocator.free(absolute);
    var store = cooked.Store.of(.{ .io = io, .allocator = allocator }, "assets/a.png", absolute).?;
    const path = ".zigame/cooked/" ++ keyFor("one");
    try std.testing.expect(store.keepParts(allocator, keyFor("one"), &.{ "made ", "of one" }));
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    for ([_]bool{ true, false }) |read_only| {
        const file = try tmp.dir.openFile(io, path, .{ .mode = .read_write });
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(now - 9 * day) } });
        file.close(io);
        store.source.prepare.read_only = read_only;
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqualStrings("made of one", buffer[0..store.readAt(allocator, keyFor("one"), &buffer, 0).?]);
        try std.testing.expectEqualStrings("one", buffer[0..store.readAt(allocator, keyFor("one"), &buffer, 8).?]);
        try std.testing.expectEqual(@as(?usize, 0), store.readAt(allocator, keyFor("one"), &buffer, 80));
        const age = now - (try tmp.dir.statFile(io, path, .{})).mtime.nanoseconds;
        // A packaged game writes nothing into its own folder.
        try std.testing.expectEqual(read_only, age > day);
    }
    try std.testing.expectEqual(null, store.readAt(allocator, keyFor("two"), &.{}, 0));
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
