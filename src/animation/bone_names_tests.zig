//! A bone's name read (`bone_names.zig`): the namings the common tools write.
const std = @import("std");
const bone_names = @import("bone_names.zig");

const Kind = bone_names.Kind;
const Side = bone_names.Side;

const Case = struct { []const u8, Kind, Side };

fn expectAll(cases: []const Case) !void {
    var wrong: usize = 0;
    for (cases) |case| {
        const name = bone_names.read(case[0]);
        if (name.kind == case[1] and name.side == case[2]) continue;
        std.debug.print("{s}: read as {t} {t}, expected {t} {t}\n", .{ case[0], name.side, name.kind, case[2], case[1] });
        wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "the same left leg in the namings of eight tools" {
    try expectAll(&.{
        .{ "mixamorig:LeftUpLeg", .thigh, .left },
        .{ "mixamorig:LeftLeg", .leg, .left },
        .{ "mixamorig:LeftFoot", .foot, .left },
        .{ "mixamorig:LeftToeBase", .toe, .left },
        .{ "mixamorig:LeftToe_End", .tip, .left },
        .{ "thigh_l", .thigh, .left },
        .{ "thigh_twist_01_l", .twist, .left },
        .{ "calf_l", .shin, .left },
        .{ "ball_l", .toe, .left },
        .{ "Bip01 L Thigh", .thigh, .left },
        .{ "Bip01 L Calf", .shin, .left },
        .{ "Bip01 L Toe0Nub", .tip, .left },
        .{ "DEF-thigh.L.001", .thigh, .left },
        .{ "DEF-shin.L", .shin, .left },
        .{ "J_Bip_L_UpperLeg", .thigh, .left },
        .{ "J_Bip_L_LowerLeg", .shin, .left },
        .{ "lThighBend", .thigh, .left },
        .{ "lShin", .shin, .left },
        .{ "LeftHip", .thigh, .left },
        .{ "Left knee", .shin, .left },
        .{ "Left ankle", .foot, .left },
        .{ "leg_upper_l", .thigh, .left },
        .{ "CC_Base_L_Thigh", .thigh, .left },
    });
}

test "arms, hands and their fingers" {
    try expectAll(&.{
        .{ "mixamorig:RightShoulder", .shoulder, .right },
        .{ "mixamorig:RightArm", .arm, .right },
        .{ "mixamorig:RightForeArm", .forearm, .right },
        .{ "mixamorig:RightHand", .hand, .right },
        .{ "mixamorig:RightHandThumb1", .thumb, .right },
        .{ "mixamorig:RightHandIndex1", .index, .right },
        .{ "mixamorig:RightHandMiddle3", .middle, .right },
        .{ "mixamorig:RightHandRing2", .ring, .right },
        .{ "mixamorig:RightHandPinky4", .pinky, .right },
        .{ "clavicle_r", .collar, .right },
        .{ "upperarm_r", .upper_arm, .right },
        .{ "lowerarm_r", .forearm, .right },
        .{ "index_metacarpal_r", .finger, .right },
        .{ "Bip01 R Finger01", .finger, .right },
        .{ "RUpperArm", .upper_arm, .right },
        .{ "rForearmTwist", .twist, .right },
        .{ "rightarm", .arm, .right },
        .{ "Right elbow", .forearm, .right },
        .{ "Right wrist", .hand, .right },
        .{ "Little.R", .pinky, .right },
    });
}

test "the trunk, a fox's bones and what rides on another bone" {
    try expectAll(&.{
        .{ "Hips", .pelvis, .middle },
        .{ "b_Hip_01", .pelvis, .middle },
        .{ "Bip01 Pelvis", .pelvis, .middle },
        .{ "spine_middle", .spine, .middle },
        .{ "UpperChest", .chest, .middle },
        .{ "neck_01", .neck, .middle },
        .{ "Head", .head, .middle },
        .{ "HeadTop_End", .tip, .middle },
        .{ "LeftEye", .face, .left },
        .{ "Jaw", .face, .middle },
        .{ "forehead.R", .face, .right },
        .{ "b_LeftForeArm_010", .forearm, .left },
        .{ "b_Tail02_013", .tail, .middle },
        .{ "ponytail_03", .loose, .middle },
        .{ "wing.R.002", .wing, .right },
        .{ "IK_foot_L", .helper, .left },
        .{ "Root", .root, .middle },
        .{ "Armature", .root, .middle },
        .{ "pelvis.L", .loose, .left },
        .{ "Bone.014", .unknown, .middle },
        .{ "", .unknown, .middle },
    });
    try std.testing.expectEqual(2, bone_names.read("spine_02").number);
    try std.testing.expectEqual(15, bone_names.read("b_LeftLeg01_015").number);
}

test "a name of any bytes and any length is read" {
    var long: [600]u8 = undefined;
    for (&long, 0..) |*byte, index| byte.* = @intCast(index * 7 % 256);
    _ = bone_names.read(&long);
    @memset(&long, 'A');
    try std.testing.expectEqual(Kind.unknown, bone_names.read(&long).kind);
    @memset(&long, '9');
    _ = bone_names.read(&long);
}
