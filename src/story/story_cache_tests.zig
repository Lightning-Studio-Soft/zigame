//! Talk and quest files by path: read once, warned about once, read again when
//! they change.
const std = @import("std");
const story_cache = @import("story_cache.zig");
const talk_file = @import("talk_file.zig");

const Talks = story_cache.Cache(talk_file.Script, talk_file);
const expect = std.testing.expect;

test "a file is read once, kept, and read again when it changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "talks");
    const path = "talks/a.talk.json";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "{ \"lines\": [ { \"say\": \"One\" } ] }" });

    var talks = Talks.init(std.testing.allocator, root);
    defer talks.deinit();
    try expect(talks.peek(path) == null);
    const first = talks.get(path).?;
    try expect(talks.get(path).? == first and talks.peek(path).? == first);
    try std.testing.expectEqualStrings("One", first.file.lines[0].say);

    // Another kind of file does not matter; one of these does, and one that is
    // broken is what it was until it changes again.
    const before = talks.digestOf(path);
    try expect(before != 0 and talks.digestOf("talks/b.talk.json") == 0);
    talks.invalidate("timelines/a.timeline.json");
    try expect(talks.get(path).? == first);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "{ \"lines\": 3 }" });
    talks.invalidate(path);
    try expect(talks.get(path).? == first and talks.peek(path).? == first and talks.digestOf(path) == before);
    var diag: talk_file.Diag = .{};
    try std.testing.expectError(error.InvalidField, talks.load(path, &diag));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "{ \"lines\": [ { \"say\": \"Two\" } ] }" });
    try expect(talks.get(path).? == first);
    talks.invalidate(path);
    try std.testing.expectEqualStrings("Two", talks.get(path).?.file.lines[0].say);
    try expect(talks.digestOf(path) != before);
    // For the next run one that is broken is not there.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "{" });
    talks.invalidate(path);
    try expect(talks.get(path) != null);
    talks.forgetOld();
    try expect(talks.get(path) == null and talks.peek(path) == null);
}

test "a path out of the project is not read" {
    var talks = Talks.init(std.testing.allocator, "/tmp");
    defer talks.deinit();
    for ([_][]const u8{ "../etc/a.talk.json", "/etc/a.talk.json", "" }) |path| {
        var diag: talk_file.Diag = .{};
        try std.testing.expectError(error.InvalidField, talks.load(path, &diag));
        try expect(std.mem.indexOf(u8, diag.message(), "leaves the project's folder") != null);
    }
}
