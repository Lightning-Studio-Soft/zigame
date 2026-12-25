const std = @import("std");
const named_looks = @import("named_looks.zig");

const testing = std.testing;
const io = testing.io;
const Looks = named_looks.Looks;

fn read(files: []const [2][]const u8) !Looks {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file[0])) |folder| try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    return named_looks.read(testing.allocator, io, root);
}

test "a project names the looks of its scenes, prefabs, scripts, materials and models, wherever they are" {
    try testing.expectEqual(Looks{}, try read(&.{}));
    try testing.expectEqual(Looks{ .plain = true }, try read(&.{.{
        "scenes/main.json",
        \\{ "entities": [ { "components": { "Material": { "base_color": [1, 0, 0] } } } ] }
    }}));
    try testing.expectEqual(Looks{ .graded = true, .skinned = true }, try read(&.{.{
        "scenes/main.json",
        \\{ "entities": [ { "components": { "PostProcess": {}, "Animator": { "clip": "run" } } } ] }
    }}));
    // A second scene without post-processing is a picture of the other kind.
    try testing.expectEqual(Looks{ .graded = true, .plain = true, .toon = true }, try read(&.{
        .{ "scenes/main.json", "{ \"PostProcess\": {} }" },
        .{ "scenes/deep/cave.json", "{ \"Material\": { \"model\": \"toon\" } }" },
    }));
    try testing.expectEqual(Looks{ .translucent = true }, try read(&.{.{ "prefabs/glass.json", "{ \"Material\": { \"alpha\": 0.4 } }" }}));
    try testing.expectEqual(Looks{ .translucent = true }, try read(&.{.{ "scripts/ghost.lua", "material.alpha = 0.5" }}));
    try testing.expectEqual(Looks{ .double_sided = true }, try read(&.{.{ "materials/leaf.json", "{ \"double_sided\": true }" }}));
    try testing.expectEqual(Looks{ .graded = true }, try read(&.{.{ "project.json", "{ \"rendering\": { \"post_process\": {} } }" }}));
    // A film's or a talk's shot may blur in a scene without post-processing.
    try testing.expectEqual(Looks{ .graded = true, .plain = true }, try read(&.{.{ "scenes/end.json", "{ \"Timeline\": { \"source\": \"timelines/end.json\" } }" }}));
    try testing.expectEqual(Looks{ .graded = true }, try read(&.{.{ "prefabs/guard.json", "{ \"Talk\": {} }" }}));
    // The head of a model holds its materials.
    const model = "glTF\x02\x00\x00\x00{\"materials\":[{\"alphaMode\":\"BLEND\",\"doubleSided\":true}]}" ++ "\x00\x00\x00\x00";
    try testing.expectEqual(Looks{ .translucent = true, .double_sided = true }, try read(&.{.{ "assets/kit/window.glb", model }}));
}

test "what is no part of a game's look is not read, and neither is a folder that is not there" {
    try testing.expectEqual(Looks{}, try read(&.{
        .{ "notes/idea.json", "{ \"model\": \"toon\" }" },
        .{ ".zigame/scenes/old.json", "{ \"model\": \"toon\" }" },
        .{ "scenes/readme.md", "\"toon\"" },
    }));
    try testing.expectEqual(Looks{}, named_looks.read(testing.allocator, io, ""));
    try testing.expectEqual(Looks{}, named_looks.read(testing.allocator, io, "no-such-folder-here"));
}

test "a project with more models than are read still has its scenes read" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.createDirPath(io, "scenes");
    const model = try testing.allocator.alloc(u8, 256 << 10);
    defer testing.allocator.free(model);
    @memset(model, ' ');
    for (0..named_looks.most_bytes / model.len) |index| {
        var buffer: [32]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/{d}.glb", .{index}), .data = model });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "scenes/main.json", .data = "{ \"PostProcess\": {}, \"Material\": { \"model\": \"toon\" } }" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try testing.expectEqual(Looks{ .toon = true, .graded = true }, named_looks.read(testing.allocator, io, root));
}
