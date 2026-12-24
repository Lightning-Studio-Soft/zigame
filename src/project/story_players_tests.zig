//! Tests for who plays the story files of a project (`story_players.zig`).
const std = @import("std");
const testing = std.testing;
const Project = @import("project.zig").Project;
const story_players = @import("story_players.zig");

test "everybody who has a story file is found, in the scenes and then in the prefabs; what does not read is passed over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    const root = try std.fs.path.join(testing.allocator, &.{ buffer[0..length], "game" });
    defer testing.allocator.free(root);
    var project = try Project.createWithOptions(testing.allocator, root, "empty", "Players", .{ .git = false });
    defer project.deinit();
    try project.writeFile("scenes/yard.json",
        \\{ "entities": [
        \\  { "id": 1, "name": "Film", "components": { "Timeline": { "file": "timelines/intro.timeline.json" } } },
        \\  { "id": 2, "name": "Guard", "components": { "Talk": { "file": "talks/gate.talk.json" }, "Timeline": {} } },
        \\  { "id": 3, "components": { "Quests": { "quests": [ { "name": "harbour" }, { "name": "" }, { "name": "key" } ] } } },
        \\  { "id": 4, "name": "Nobody", "components": { "Transform": {} } }, 7 ] }
    );
    try project.writeFile("scenes/zz_broken.json", "{ \"entities\": [ { \"Timeline\": ");
    try project.writeFile("scenes/a_list.json", "[ \"Talk\" ]");
    try project.writeFile("prefabs/rider.json",
        \\{ "entities": [ { "id": 1, "name": "Rider", "components": { "Talk": { "file": "talks/rider.talk.json" } } } ] }
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const players = try story_players.read(arena_state.allocator(), &project);
    const wanted = [_][3][]const u8{
        .{ "timelines/intro.timeline.json", "Film", "scenes/yard.json" },
        .{ "talks/gate.talk.json", "Guard", "scenes/yard.json" },
        .{ "quests/harbour.quest.json", "", "scenes/yard.json" },
        .{ "quests/key.quest.json", "", "scenes/yard.json" },
        .{ "talks/rider.talk.json", "Rider", "prefabs/rider.json" },
    };
    try testing.expectEqual(wanted.len, players.len);
    for (wanted, players) |want, player| {
        try testing.expectEqualStrings(want[0], player.file);
        try testing.expectEqualStrings(want[1], player.entity);
        try testing.expectEqualStrings(want[2], player.place);
    }
}
