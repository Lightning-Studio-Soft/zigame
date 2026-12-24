//! Tests for `pose_file.zig`: poses kept beside a model, read, written, and
//! played as clips.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const climb_fixture = @import("climb_fixture.zig");
const limb_ik = @import("limb_ik.zig");
const pose_file = @import("pose_file.zig");
const pose_mod = @import("pose.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const two =
    \\{
    \\  "poses": {
    \\    "Aim": {
    \\      "LeftUpperArm": [0, 0, 90],
    \\      "Head": [0, 12.5, 0]
    \\    },
    \\    "Sit": {
    \\      "Hips": { "turn": [-8, 0, 0], "move": [0, -0.42, 0] },
    \\      "LeftThigh": [-85, 0, 0]
    \\    }
    \\  }
    \\}
    \\
;

test "what is read is written back letter for letter" {
    var problem: pose_file.Problem = .{};
    var file = try pose_file.parse(allocator, two, &problem);
    defer file.deinit();
    try expectEqual(@as(usize, 2), file.poses.len);
    const sit = file.find("Sit").?;
    try expectEqualStrings("Hips", sit.bones[0].name);
    try expectEqual([3]f32{ 0, -0.42, 0 }, sit.bones[0].move.?);
    try expectEqual([3]f32{ -85, 0, 0 }, sit.bones[1].turn.?);
    const text = try pose_file.encode(allocator, file.poses);
    defer allocator.free(text);
    try expectEqualStrings(two, text);
    const none = try pose_file.encode(allocator, &.{});
    defer allocator.free(none);
    var empty = try pose_file.parse(allocator, none, &problem);
    defer empty.deinit();
    try expectEqual(@as(usize, 0), empty.poses.len);
}

test "what is wrong is said, with where it is" {
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "{", "", "not JSON" },
        .{ "[]", "", "a file of poses is an object: {\"poses\": {\"Name\": {\"Bone\": [x, y, z]}}}" },
        .{ "{\"poses\": []}", "poses", "the poses by name: {\"Aim\": {\"Head\": [0, 20, 0]}}" },
        .{ "{\"poses\": {\"Aim\": 3}}", "poses.Aim", "the bones of a pose by name: {\"Head\": [0, 20, 0]}" },
        .{ "{\"poses\": {\"Aim\": {\"Head\": [1, 2]}}}", "poses.Aim.Head", "a turn is three numbers, degrees" },
        .{ "{\"poses\": {\"Aim\": {\"Head\": {\"move\": [1, 1e30, 3]}}}}", "poses.Aim.Head", "\"move\" is three numbers, metres" },
        .{ "{\"poses\": {\"Aim\": {\"Head\": true}}}", "poses.Aim.Head", "a bone is [x, y, z] degrees, or {\"turn\": [x, y, z], \"move\": [x, y, z]}" },
        .{ "{\"poses\": {\"\": {}}}", "poses.", "a pose's name has 1 to 63 letters" },
    }) |case| {
        errdefer std.debug.print("\n[{s}]\n", .{case[0]});
        var problem: pose_file.Problem = .{};
        try std.testing.expectError(error.Invalid, pose_file.parse(allocator, case[0], &problem));
        try expectEqualStrings(case[1], problem.where());
        try expectEqualStrings(case[2], problem.what);
    }
}

test "what a newer zigame writes beside what there is today leaves the poses as they are" {
    for ([_]struct { []const u8, []const u8, ?u32 }{
        .{ "{\"mood\": 3, \"poses\": {\"Aim\": {\"Head\": [0, 20, 0]}}}", "mood", null },
        .{ "{\"poses\": {\n\"Aim\": {\n\"Head\": {\"turn\": [0, 20, 0], \"lean\": {\"by\": 2}}}}}", "poses.Aim.Head.lean", 3 },
    }) |one| {
        const text, const where, const line = one;
        var problem: pose_file.Problem = .{};
        errdefer std.debug.print("\n{s}: {s}\n", .{ problem.where(), problem.what });
        var file = try pose_file.parse(allocator, text, &problem);
        defer file.deinit();
        try expectEqual([3]f32{ 0, 20, 0 }, file.find("Aim").?.bones[0].turn.?);
        try expectEqualStrings(where, file.unknown.?.where);
        try expectEqual(line, file.unknown.?.line);
    }
}

test "a mistake has its line, and so has every pose and bone" {
    var problem: pose_file.Problem = .{};
    try std.testing.expectError(error.Invalid, pose_file.parse(allocator, "{\n  \"poses\": {\n    \"Aim\": [\n", &problem));
    try expectEqual(@as(?u32, 4), problem.line);
    problem = .{};
    try std.testing.expectError(error.Invalid, pose_file.parse(allocator, "{\"poses\": {\n\"Aim\": {},\n\"Aim\": {}}}", &problem));
    try expectEqualStrings("a name is there twice", problem.what);
    try expectEqual(@as(?u32, 3), problem.line);
    problem = .{};
    try std.testing.expectError(error.Invalid, pose_file.parse(allocator, "{\"poses\": {\n\"Aim\": {\n\"Head\": 3}}}", &problem));
    try expectEqual(@as(?u32, 3), problem.line);
    try expectEqual(@as(?u32, 3), pose_file.lineOf(two, "Aim", ""));
    try expectEqual(@as(?u32, 5), pose_file.lineOf(two, "Aim", "Head"));
    try expectEqual(@as(?u32, 8), pose_file.lineOf(two, "Sit", "Hips"));
    try expectEqual(@as(?u32, null), pose_file.lineOf(two, "Sit", "Head"));
    try expectEqual(@as(?u32, null), pose_file.lineOf(two, "Hips", ""));
}

test "of two bones of one name a kept pose has the one the name means, and is read again" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const bytes = try std.mem.replaceOwned(u8, memory, try climb_fixture.climberGlb(memory), "\"RightUpperArm\"", "\"LeftUpperArm\" ");
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    var pose = try pose_mod.Pose.initRest(memory, &model);
    var turned: usize = 0;
    for (model.nodes, 0..) |*node, index| {
        const named = std.mem.eql(u8, node.name, "LeftUpperArm");
        if (!named and !std.mem.eql(u8, node.name, "Head")) continue;
        turned += 1;
        pose.rotations[index] = math.qmul(node.rotation, math.quatFromNormAxisAngle(math.vec3(0, 0, 1), 0.2 * @as(f32, @floatFromInt(turned))));
    }
    try expectEqual(@as(usize, 3), turned);

    const kept = [_]pose_file.Pose{.{ .name = "Both", .bones = try pose_file.bonesOf(memory, &model, &pose) }};
    var problem: pose_file.Problem = .{};
    var file = pose_file.parse(allocator, try pose_file.encode(memory, &kept), &problem) catch |err| {
        std.debug.print("\n{s}: {s}\n", .{ problem.where(), problem.what });
        return err;
    };
    defer file.deinit();
    try expectEqual(@as(usize, 2), file.poses[0].bones.len);
    try pose_file.addTo(&model, &file);
    var played = try pose_mod.Pose.initRest(memory, &model);
    played.sample(model.findAnimation("Both").?, 0);
    const arm = limb_ik.nodeNamed(&model, "LeftUpperArm").?;
    for (@as([4]f32, pose.rotations[arm]), @as([4]f32, played.rotations[arm])) |mine, theirs| try std.testing.expectApproxEqAbs(mine, theirs, 1e-3);
}

test "a pose is one more clip of the model, which turns what it lists and nothing else" {
    const bytes = try climb_fixture.climberGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    const own = model.animations.len;
    var problem: pose_file.Problem = .{};
    var file = try pose_file.parse(allocator, two, &problem);
    defer file.deinit();
    try model.applyImport(.{ .scale = 2 });
    try pose_file.addTo(&model, &file);
    try expectEqual(own + 2, model.animations.len);

    var pose = try pose_mod.Pose.initRest(allocator, &model);
    defer pose.deinit(allocator);
    const rest = try limb_ik.restWorld(allocator, &model);
    defer allocator.free(rest);
    const hips = limb_ik.nodeNamed(&model, "Hips").?;
    const thigh = limb_ik.nodeNamed(&model, "LeftThigh").?;
    const shin = limb_ik.nodeNamed(&model, "LeftShin").?;
    const arm = limb_ik.nodeNamed(&model, "LeftUpperArm").?;
    for ([_]f32{ 0, 0.4, 1 }) |time| {
        pose.reset(&model);
        pose.sample(model.findAnimation("Sit").?, time);
        const world = try limb_ik.worldOf(allocator, &model, &pose);
        defer allocator.free(world);
        // Drawn twice as big, 42 cm down is 21 of the file's.
        const sinks = limb_ik.positionOf(world[hips]) - limb_ik.positionOf(rest[hips]);
        try expect(math.length3(sinks - math.vec3(0, -0.21, 0))[0] < 1e-4);
        // The thigh points forward and a little up, and the arm hangs on.
        const lies = limb_ik.normalized(limb_ik.positionOf(world[shin]) - limb_ik.positionOf(world[thigh]));
        try expect(lies[2] > 0.95);
        try expectEqual(pose.rotations[arm], model.nodes[arm].rotation);
    }
}
