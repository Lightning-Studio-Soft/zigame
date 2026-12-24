//! Tests for `clip_file.zig`: what one model borrows from another, read,
//! written, and made one of its clips.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const clip_file = @import("clip_file.zig");
const figures = @import("figure_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const two =
    \\{
    \\  "assets/models/hero.glb": {
    \\    "clips": {
    \\      "Go": "Walk",
    \\      "Idle": "Idle"
    \\    },
    \\    "bones": {
    \\      "spine_02": "Spine",
    \\      "ball_l": ""
    \\    },
    \\    "turns": {
    \\      "upperarm_l": [0, 0, -6.5]
    \\    },
    \\    "stride": 0.46,
    \\    "feet": false,
    \\    "hands": false
    \\  },
    \\  "assets/models/fox.glb": {}
    \\}
    \\
;

test "what is read is written back letter for letter" {
    var problem: clip_file.Problem = .{};
    var file = try clip_file.parse(allocator, two, &problem);
    defer file.deinit();
    try expectEqual(@as(usize, 2), file.lenders.len);
    const hero = file.find("assets/models/hero.glb").?;
    try expectEqualStrings("Go", hero.clips.?[0].name);
    try expectEqualStrings("Walk", hero.clips.?[0].from);
    try expectEqualStrings("", hero.options.bones[1].from);
    try expectEqual([3]f32{ 0, 0, -6.5 }, hero.options.turns[0].turn);
    try expectEqual(@as(?f32, 0.46), hero.options.stride);
    try expect(!hero.options.feet and !hero.options.hands);
    const fox = file.find("assets/models/fox.glb").?;
    try expect(fox.clips == null and fox.options.stride == null and fox.options.feet and fox.options.hands);
    const text = try clip_file.encode(allocator, file.lenders);
    defer allocator.free(text);
    try expectEqualStrings(two, text);
    const none = try clip_file.encode(allocator, &.{});
    defer allocator.free(none);
    var empty = try clip_file.parse(allocator, none, &problem);
    defer empty.deinit();
    try expectEqual(@as(usize, 0), empty.lenders.len);
}

test "what is wrong is said, with where it is" {
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "{", "", "not JSON" },
        .{ "[]", "", "a file of borrowed clips is an object: {\"assets/models/other.glb\": {\"clips\": {\"Walk\": \"walk\"}}}" },
        .{ "{\"assets/a.png\": {}}", "\"assets/a.png\"", "a .glb or .gltf is what has clips to lend" },
        .{ "{\"../a.glb\": {}}", "\"../a.glb\"", "a model in this project, from its root" },
        .{ "{\"\": {}}", "\"\"", "the model's path has 1 to 255 letters" },
        .{ "{\"assets/a.glb\": [\"Walk\"]}", "\"assets/a.glb\"", "what is borrowed: {\"clips\": {\"Walk\": \"walk\"}}, or {} for every clip" },
        .{ "{\"assets/a.glb\": {\"clips\": [\"Walk\"]}}", "\"assets/a.glb\" \"clips\"", "the clips by the name they get here: {\"Walk\": \"walk_forward\"}" },
        .{ "{\"assets/a.glb\": {\"clips\": {\"Walk\": \"\"}}}", "\"assets/a.glb\" \"Walk\"", "what the other model calls the clip" },
        .{ "{\"assets/a.glb\": {\"clips\": {\"\": \"walk\"}}}", "\"assets/a.glb\"", "a clip's name has 1 to 63 letters" },
        .{ "{\"assets/a.glb\": {\"bones\": {\"Spine\": 3}}}", "\"assets/a.glb\" \"Spine\"", "the bone of the other model it follows, or \"\" for none" },
        .{ "{\"assets/a.glb\": {\"turns\": {\"Spine\": [1, 2]}}}", "\"assets/a.glb\" \"Spine\"", "three numbers, degrees" },
        .{ "{\"assets/a.glb\": {\"stride\": 0}}", "\"assets/a.glb\" \"stride\"", "0.001 to 1000" },
        .{ "{\"assets/a.glb\": {\"stride\": \"big\"}}", "\"assets/a.glb\" \"stride\"", "a number over 0: how long its steps are beside the other's" },
        .{ "{\"assets/a.glb\": {\"feet\": 1}}", "\"assets/a.glb\" \"feet\"", "true or false" },
    }) |case| {
        errdefer std.debug.print("\n[{s}]\n", .{case[0]});
        var problem: clip_file.Problem = .{};
        try std.testing.expectError(error.Invalid, clip_file.parse(allocator, case[0], &problem));
        try expectEqualStrings(case[1], problem.where());
        try expectEqualStrings(case[2], problem.what);
    }
}

test "what a newer zigame writes beside what there is today leaves the clips borrowed as they are" {
    var problem: clip_file.Problem = .{};
    errdefer std.debug.print("\n{s}: {s}\n", .{ problem.where(), problem.what });
    var file = try clip_file.parse(allocator, "{\n\"assets/a.glb\": {\"clips\": {\"Go\": \"Walk\"},\n\"mood\": \"brave\", \"stride\": 0.5}}", &problem);
    defer file.deinit();
    const lender = file.find("assets/a.glb").?;
    try expectEqualStrings("Go", lender.clips.?[0].name);
    try expectEqual(@as(?f32, 0.5), lender.options.stride);
    try expectEqualStrings("\"assets/a.glb\" \"mood\"", file.unknown.?.where);
    try expectEqual(@as(?u32, 3), file.unknown.?.line);
}

test "a mistake has its line, and so has every model, clip and bone" {
    var problem: clip_file.Problem = .{};
    try std.testing.expectError(error.Invalid, clip_file.parse(allocator, "{\n  \"assets/a.glb\": {\n    \"feet\": true,\n    \"stride\": -1\n  }\n}", &problem));
    try expectEqual(@as(?u32, 4), problem.line);
    problem = .{};
    try std.testing.expectError(error.Invalid, clip_file.parse(allocator, "{\n\"assets/a.glb\": {},\n\"assets/a.glb\": {}}", &problem));
    try expectEqualStrings("a name is there twice", problem.what);
    try expectEqual(@as(?u32, 2), clip_file.lineOf(two, "assets/models/hero.glb", ""));
    try expectEqual(@as(?u32, 4), clip_file.lineOf(two, "assets/models/hero.glb", "Go"));
    try expectEqual(@as(?u32, 12), clip_file.lineOf(two, "assets/models/hero.glb", "upperarm_l"));
    try expectEqual(@as(?u32, 18), clip_file.lineOf(two, "assets/models/fox.glb", ""));
    try expectEqual(@as(?u32, null), clip_file.lineOf(two, "assets/models/fox.glb", "Go"));
}

fn modelOf(glb: []const u8) !gltf.Model {
    return gltf.parse(allocator, glb, null, null);
}

test "a borrowed clip is one more of the model's, by the name it gets here" {
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    var model = try modelOf(stocky);
    defer model.deinit();
    var other = try modelOf(hero);
    defer other.deinit();
    var told: std.ArrayList(clip_file.Lent) = .empty;
    defer told.deinit(allocator);
    // One it has, one it has not, and one whose name is taken.
    const lender = clip_file.Lender{ .file = "assets/hero.glb", .clips = &.{ .{ .name = "Go", .from = "Walk" }, .{ .name = "Fly", .from = "Fly" }, .{ .name = "Rest", .from = "Idle" } } };
    const own = model.animations.len;
    try clip_file.borrow(allocator, &model, &other, &lender, &told);
    try expectEqual(own + 1, model.animations.len);
    try expectEqual(@as(usize, 1), told.items.len);
    try expectEqualStrings("Walk", told.items[0].from);
    const go = model.findAnimation("Go").?;
    try expectEqual(gltf.ClipSource.borrowed, go.source);
    try expectEqual(gltf.ClipSource.model, model.findAnimation("Rest").?.source);
    try std.testing.expectApproxEqAbs(@as(f32, figures.walk_seconds), go.duration, 1e-5);
    // All of them, by their own names; the one that is there stays.
    try clip_file.borrow(allocator, &model, &other, &.{ .file = "assets/hero.glb" }, null);
    try expectEqual(own + 1 + other.animations.len, model.animations.len);
    try expect(model.findAnimation("Get up back") != null);
}

test "a file that asks for days of clips gets what there is room for" {
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    var model = try modelOf(stocky);
    defer model.deinit();
    var other = try modelOf(hero);
    defer other.deinit();
    const bones: f32 = @floatFromInt(model.nodes.len + other.nodes.len);
    const minutes = clip_file.Room.whole(&model, &other) / 60;
    try std.testing.expectApproxEqRel(@as(f32, clip_file.max_bone_poses) / bones / 30 / 60, minutes, 0.01);
    try expect(minutes > 60);

    // Every clip here is as long as one can be: 256 of them are 13 hours.
    const long = try other.arena.allocator().dupe(gltf.Animation, other.animations);
    for (long) |*clip| clip.duration = 180;
    other.animations = long;
    var room = clip_file.Room.of(&model);
    var fits: usize = 0;
    while (room.take(&model, &other, &long[0])) fits += 1;
    try expect(fits >= 20 and fits < 60);

    // A model that has them all borrows no more; one short of it, one more.
    const full = try model.arena.allocator().alloc(gltf.Animation, fits);
    for (full) |*clip| clip.* = .{ .name = "Long", .duration = 180, .source = .borrowed };
    model.animations = full;
    const lender = clip_file.Lender{ .file = "assets/hero.glb", .clips = &.{ .{ .name = "Go", .from = "Walk" }, .{ .name = "Again", .from = "Walk" } } };
    try clip_file.borrow(allocator, &model, &other, &lender, null);
    try expectEqual(fits, model.animations.len);
    model.animations = full[1..];
    try clip_file.borrow(allocator, &model, &other, &lender, null);
    try expectEqual(fits, model.animations.len);
    try expect(model.findAnimation("Go") != null and model.findAnimation("Again") == null);
}
