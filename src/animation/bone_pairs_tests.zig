//! The same bone on two characters (`bone_pairs.zig`): by names that share no
//! word, with no names, with more bones in one's back than in the other's, and
//! what a file says over all of it.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const bone_pairs = @import("bone_pairs.zig");
const climb = @import("climb_fixture.zig");
const figures = @import("figure_fixture.zig");
const limb_ik = @import("limb_ik.zig");
const rig_mod = @import("rig.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const kai_glb = @embedFile("../templates/afterimage/assets/fighters/kai.glb");
const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

const Two = struct {
    arena: std.heap.ArenaAllocator,
    mine: gltf.Model,
    theirs: gltf.Model,
    my_rig: rig_mod.Rig,
    their_rig: rig_mod.Rig,

    fn init(mine: []const u8, theirs: []const u8) !Two {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var one = try gltf.parse(allocator, mine, null, null);
        errdefer one.deinit();
        var other = try gltf.parse(allocator, theirs, null, null);
        errdefer other.deinit();
        const my_rig = try rig_mod.of(arena.allocator(), &one, math.identity());
        const their_rig = try rig_mod.of(arena.allocator(), &other, math.identity());
        return .{ .arena = arena, .mine = one, .theirs = other, .my_rig = my_rig, .their_rig = their_rig };
    }

    fn deinit(self: *Two) void {
        self.mine.deinit();
        self.theirs.deinit();
        self.arena.deinit();
    }

    fn pairs(self: *Two, corrections: []const bone_pairs.Named) !bone_pairs.Pairs {
        return bone_pairs.of(self.arena.allocator(), &self.mine, &self.my_rig, &self.theirs, &self.their_rig, corrections);
    }

    fn expectPair(self: *Two, found: *const bone_pairs.Pairs, bone: []const u8, from: []const u8) !void {
        const node = limb_ik.nodeNamed(&self.mine, bone) orelse return error.NoSuchBone;
        const pair = found.of(node) orelse {
            std.debug.print("\n{s} has none, not {s}\n", .{ bone, from });
            return error.TestUnexpectedResult;
        };
        try expectEqualStrings(from, self.theirs.nodes[pair.to].name);
    }
};

test "bone pairs: a person's bones on another whose names share no word" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    var two = try Two.init(stocky, hero);
    defer two.deinit();
    const found = try two.pairs(&.{});
    for ([_][2][]const u8{
        .{ "pelvis", "Hips" },
        .{ "spine_03", "Chest" },
        .{ "neck_01", "Neck" },
        .{ "head", "Head" },
        .{ "clavicle_l", "LeftShoulder" },
        .{ "upperarm_l", "LeftArm" },
        .{ "lowerarm_r", "RightForeArm" },
        .{ "hand_r", "RightHand" },
        .{ "thigh_r", "RightUpLeg" },
        .{ "calf_l", "LeftLeg" },
        .{ "foot_l", "LeftFoot" },
        .{ "ball_l", "LeftToeBase" },
    }) |case| try two.expectPair(&found, case[0], case[1]);
    try expectEqual(@as(usize, 4), found.limbs.len);
    // Three bones in the back where the other has two: each takes its share.
    const low = found.of(limb_ik.nodeNamed(&two.mine, "spine_01").?).?;
    try expectEqualStrings("Hips", two.theirs.nodes[low.from].name);
    try expectEqualStrings("Spine", two.theirs.nodes[low.to].name);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), low.share, 0.02);
    for (found.list) |*pair| try expect(pair.why == .place);
}

test "bone pairs: a fighter from Blender on the climber, and a tail of twelve on a tail of three" {
    const climber = try climb.climberGlb(allocator);
    defer allocator.free(climber);
    {
        var two = try Two.init(climber, kai_glb);
        defer two.deinit();
        const found = try two.pairs(&.{});
        for ([_][]const u8{ "Hips", "Spine", "Chest", "Neck", "Head", "LeftUpperArm", "LeftForearm", "LeftHand", "RightHand", "LeftThigh", "RightShin", "RightFoot" }) |bone| {
            const pair = found.of(limb_ik.nodeNamed(&two.mine, bone).?) orelse return error.TestUnexpectedResult;
            const role = two.my_rig.roles[pair.bone];
            try expectEqual(role, two.their_rig.roles[pair.to]);
            try expectEqual(two.my_rig.sides[pair.bone], two.their_rig.sides[pair.to]);
        }
    }
    const strider = try figures.striderGlb(allocator);
    defer allocator.free(strider);
    var two = try Two.init(strider, fox_glb);
    defer two.deinit();
    const found = try two.pairs(&.{});
    try two.expectPair(&found, "Tail1", "b_Tail01_012");
    try two.expectPair(&found, "Tail12", "b_Tail03_014");
    var before: f32 = -1;
    for (1..figures.tail_bones + 1) |number| {
        var name: [8]u8 = undefined;
        const pair = found.of(limb_ik.nodeNamed(&two.mine, try std.fmt.bufPrint(&name, "Tail{d}", .{number})).?).?;
        const place = @as(f32, @floatFromInt(pair.to)) + (if (pair.from == pair.to) 1 else pair.share);
        try expect(place > before);
        before = place;
    }
}

test "bone pairs: the same skeleton goes by name, and a file is right whatever else says" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    var two = try Two.init(hero, hero);
    defer two.deinit();
    const same = try two.pairs(&.{});
    for (same.list) |*pair| {
        try expectEqual(pair.bone, pair.from);
        try expect(pair.why == .name);
    }
    try expectEqual(two.mine.nodes.len - 1, same.list.len);
    const told = try two.pairs(&.{ .{ .bone = "LeftArm", .from = "RightArm" }, .{ .bone = "Head", .from = "" }, .{ .bone = "Nobody", .from = "Head" } });
    try two.expectPair(&told, "LeftArm", "RightArm");
    try expect(told.of(limb_ik.nodeNamed(&two.mine, "LeftArm").?).?.why == .file);
    try expect(told.of(limb_ik.nodeNamed(&two.mine, "Head").?) == null);
    try two.expectPair(&told, "LeftForeArm", "LeftForeArm");
}

test "bone pairs: names are the same word whatever a tool does to them" {
    for ([_][2][]const u8{ .{ "mixamorig:LeftArm", "LeftArm" }, .{ "left_arm", "LeftArm" }, .{ "Left Arm", "left.arm" } }) |case| try expect(bone_pairs.sameWord(case[0], case[1]));
    for ([_][2][]const u8{ .{ "LeftArm", "LeftArm1" }, .{ "", "" }, .{ "LeftArm", "RightArm" }, .{ "_", "." } }) |case| try expect(!bone_pairs.sameWord(case[0], case[1]));
}
