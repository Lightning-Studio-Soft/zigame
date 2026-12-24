//! A skeleton understood (`rig.zig`): people, animals and things with neither
//! arms nor legs, with their bones' names and with none.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const rig_mod = @import("rig.zig");
const climb = @import("climb_fixture.zig");

const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;
const Rig = rig_mod.Rig;
const Role = rig_mod.Role;
const Side = rig_mod.Side;

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");
const kai_glb = @embedFile("../templates/afterimage/assets/fighters/kai.glb");
const swarmling_glb = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb");
const tube_gltf = @embedFile("../assets/fixtures/RiggedSimple.glb");

fn nodeOf(model: *const gltf.Model, name: []const u8) !u32 {
    for (model.nodes, 0..) |node, index| {
        if (std.mem.eql(u8, node.name, name)) return @intCast(index);
    }
    return error.NoSuchNode;
}

const Expected = struct { []const u8, Role, Side };

/// Every wrong bone at once, so one run shows them all.
fn expectRoles(rig: *const Rig, model: *const gltf.Model, expected: []const Expected) !void {
    var wrong: usize = 0;
    for (expected) |want| {
        const node = try nodeOf(model, want[0]);
        if (rig.roles[node] == want[1] and rig.sides[node] == want[2]) continue;
        std.debug.print("{s}: {t} {t}, expected {t} {t}\n", .{ want[0], rig.sides[node], rig.roles[node], want[2], want[1] });
        wrong += 1;
    }
    try expectEqual(0, wrong);
}

/// Forget every name, in the model's own arena. The names go in `kept`, to
/// put back for finding a bone.
fn forgetNames(model: *gltf.Model) ![]const []const u8 {
    const arena = model.arena.allocator();
    const kept = try arena.alloc([]const u8, model.nodes.len);
    for (model.nodes, kept, 0..) |*node, *name, index| {
        name.* = node.name;
        @constCast(node).name = try std.fmt.allocPrint(arena, "Bone.{d:0>3}", .{index});
    }
    return kept;
}

fn putNamesBack(model: *gltf.Model, kept: []const []const u8) void {
    for (model.nodes, kept) |*node, name| @constCast(node).name = name;
}

const person = [_]Expected{
    .{ "Hips", .pelvis, .middle },
    .{ "Spine", .spine, .middle },
    .{ "Chest", .chest, .middle },
    .{ "Neck", .neck, .middle },
    .{ "Head", .head, .middle },
    .{ "LeftUpperArm", .upper_arm, .left },
    .{ "LeftForearm", .forearm, .left },
    .{ "LeftHand", .hand, .left },
    .{ "RightHand", .hand, .right },
    .{ "RightThigh", .thigh, .right },
    .{ "RightShin", .shin, .right },
    .{ "RightFoot", .foot, .right },
    .{ "LeftFoot", .foot, .left },
};

test "a person: the trunk, two arms, two legs and a head" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    try expectRoles(&rig, &model, &person);
    try expectEqual(2, rig.count(.arm));
    try expectEqual(2, rig.count(.leg));
    try expectEqual(4, rig.limbs.len);
    try expectEqual(try nodeOf(&model, "Head"), rig.head().?);
    // Fingers and eyes ride, and say whose they are.
    try expectEqual(Role.rider, rig.roles[try nodeOf(&model, "LeftIndex2")]);
    try expectEqual(try nodeOf(&model, "LeftHand"), rig.owner(try nodeOf(&model, "LeftIndex2")).?);
    try expectEqual(try nodeOf(&model, "Head"), rig.owner(try nodeOf(&model, "RightEye")).?);
    var line: std.Io.Writer.Allocating = .init(allocator);
    defer line.deinit();
    try rig.write(&line.writer);
    try std.testing.expectEqualStrings("2 legs, 2 arms, a head", line.written());
}

test "the same person with no bone named, facing either way" {
    for ([_]f32{ 0, 180, 90 }) |turn| {
        var model = try climb.climberModel(allocator);
        defer model.deinit();
        const kept = try forgetNames(&model);
        const root = math.rotationY(math.toRadians(turn));
        var rig = try rig_mod.of(allocator, &model, root);
        defer rig.deinit();
        putNamesBack(&model, kept);
        try expectRoles(&rig, &model, &person);
        const front = math.mul(math.vec4(0, 0, 1, 0), root);
        try std.testing.expect(math.dot3(front, rig.front)[0] > 0.99);
    }
}

test "names that say left on the other side turn the front round" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    for (model.nodes) |*node| {
        const name = node.name;
        const swapped: []const u8 = if (std.mem.startsWith(u8, name, "Left"))
            try std.fmt.allocPrint(model.arena.allocator(), "Right{s}", .{name[4..]})
        else if (std.mem.startsWith(u8, name, "Right"))
            try std.fmt.allocPrint(model.arena.allocator(), "Left{s}", .{name[5..]})
        else
            name;
        @constCast(node).name = swapped;
    }
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    try std.testing.expect(rig.front[2] < -0.99);
    try std.testing.expect(rig.left[0] < -0.99);
}

const fox = [_]Expected{
    .{ "b_Root_00", .none, .middle },
    .{ "b_Hip_01", .pelvis, .middle },
    .{ "b_Spine01_02", .spine, .middle },
    .{ "b_Spine02_03", .chest, .middle },
    .{ "b_Neck_04", .neck, .middle },
    .{ "b_Head_05", .head, .middle },
    .{ "b_LeftUpperArm_09", .thigh, .left },
    .{ "b_LeftForeArm_010", .shin, .left },
    .{ "b_LeftHand_011", .foot, .left },
    .{ "b_RightLeg01_019", .thigh, .right },
    .{ "b_RightLeg02_020", .shin, .right },
    .{ "b_RightFoot01_021", .foot, .right },
    .{ "b_Tail01_012", .tail, .middle },
    .{ "b_Tail03_014", .tail, .middle },
};

test "a fox: its arms are legs, because they stand on the ground" {
    var model = try gltf.parse(allocator, fox_glb, null, null);
    defer model.deinit();
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    try expectRoles(&rig, &model, &fox);
    try expectEqual(4, rig.count(.leg));
    try expectEqual(1, rig.count(.tail));
    try expectEqual(0, rig.count(.arm));
}

test "a fox with no bone named" {
    var model = try gltf.parse(allocator, fox_glb, null, null);
    defer model.deinit();
    const kept = try forgetNames(&model);
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    putNamesBack(&model, kept);
    try expectRoles(&rig, &model, &fox);
}

test "a fighter whose bones are named the way Blender names them" {
    var model = try gltf.parse(allocator, kai_glb, null, null);
    defer model.deinit();
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    try expectRoles(&rig, &model, &.{
        .{ "hips", .pelvis, .middle },
        .{ "spine", .spine, .middle },
        .{ "chest", .chest, .middle },
        .{ "head", .head, .middle },
        .{ "upper_arm.L", .upper_arm, .left },
        .{ "hand.R", .hand, .right },
        .{ "shin.R", .shin, .right },
        .{ "foot.L", .foot, .left },
    });
}

test "a six-legged creature" {
    var model = try gltf.parse(allocator, swarmling_glb, null, null);
    defer model.deinit();
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    try expectEqual(6, rig.count(.leg));
    try expectRoles(&rig, &model, &.{
        .{ "body", .pelvis, .middle },
        .{ "head", .head, .middle },
        .{ "abdomen", .tail, .middle },
        .{ "thigh2.L", .thigh, .left },
        .{ "shin2.L", .shin, .left },
        // Its foot bones have no vertex of their own.
        .{ "foot3.R", .rider, .right },
    });
}

test "two bones in a row are one chain, and a model with no skin has no skeleton" {
    var tube = try gltf.parse(allocator, tube_gltf, null, null);
    defer tube.deinit();
    var rig = try rig_mod.of(allocator, &tube, math.identity());
    defer rig.deinit();
    try expectEqual(0, rig.limbs.len);
    try expectEqual(2, rig.trunk.len + rig.neck.len);

    var still = try climb.climberModel(allocator);
    defer still.deinit();
    for (still.primitives) |*primitive| primitive.skin = null;
    try std.testing.expectError(error.NoSkeleton, rig_mod.of(allocator, &still, math.identity()));
}
