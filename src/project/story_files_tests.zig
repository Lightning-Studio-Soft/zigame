//! The story files of a project: listed by their folders, read once, and a bad
//! one kept with its reason.
const std = @import("std");
const story_files = @import("story_files.zig");
const Project = @import("project.zig").Project;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the files of each kind are listed in order, and read with what they hold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Stories", .{ .git = false });
    defer project.deinit();
    var files = story_files.Files.init(allocator, &project);
    defer files.deinit();
    try expectEqual(@as(usize, 0), (try files.list(.talk)).len);
    try expect((try files.talk("talks/guard.talk.json")).missing);

    try project.writeFile("timelines/inner.timeline.json", "{ \"length\": 2 }");
    try project.writeFile("timelines/intro.timeline.json", "{ \"timelines\": [ { \"at\": 1, \"timeline\": \"timelines/inner.timeline.json\", \"for\": 2 } ] }");
    try project.writeFile("timelines/broken.timeline.json", "{ \"shotz\": [] }");
    try project.writeFile("timelines/holder.timeline.json", "{ \"timelines\": [ { \"timeline\": \"timelines/broken.timeline.json\" } ] }");
    try project.writeFile("timelines/notes.txt", "not one");
    try project.writeFile("quests/harbour.quest.json", "{ \"title\": \"To the harbour\", \"steps\": [ { \"text\": \"Go\" } ] }");

    var again = story_files.Files.init(allocator, &project);
    defer again.deinit();
    const timelines = try again.list(.timeline);
    try expectEqual(@as(usize, 4), timelines.len);
    try expectEqualStrings("timelines/broken.timeline.json", timelines[0]);
    try expectEqualStrings("timelines/intro.timeline.json", timelines[3]);
    try expectEqual(@as(f64, 3), (try again.plan("timelines/intro.timeline.json")).file.?.length);
    const broken = try again.timeline("timelines/broken.timeline.json");
    try expect(broken.file == null and std.mem.indexOf(u8, broken.why, "shotz") != null);
    // One that holds a bad one says which.
    const holder = try again.plan("timelines/holder.timeline.json");
    try expect(holder.file == null);
    try expect(std.mem.indexOf(u8, holder.why, "timelines/broken.timeline.json") != null);
    try expectEqualStrings("To the harbour", (try again.quest("harbour")).file.?.file.title);
    try expect((try again.quest("a_name_that_is_much_too_long_for_a_row")).missing);
    // Read once: the same one is answered again.
    try expectEqual((try again.quest("harbour")).file.?, (try again.questAt("quests/harbour.quest.json")).file.?);
}
