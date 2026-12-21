//! `LimbIk`'s own parts: the look list, the finger list, and the calls a
//! script makes on a limb.
const std = @import("std");
const math = @import("../math/vec.zig");
const limb_ik = @import("limb_ik.zig");

const testing = std.testing;

test "look bones read as names with limits; a bare name turns 45 degrees, a bad number too" {
    var names = limb_ik.LookBones.init(" Neck 30, Head 50.5 ,LeftEye, Jaw x, ,RightEye 400");
    const want = [_]struct { []const u8, f32 }{ .{ "Neck", 30 }, .{ "Head", 50.5 }, .{ "LeftEye", 45 }, .{ "Jaw x", 45 }, .{ "RightEye", 180 } };
    for (want) |expected| {
        const named = names.next().?;
        try testing.expectEqualStrings(expected[0], named.name);
        try testing.expectEqual(expected[1], named.degrees);
    }
    try testing.expectEqual(@as(?limb_ik.LookBones.Named, null), names.next());
}

test "fingers read as names separated by commas" {
    var names = limb_ik.FingerNames.init("Index1, Middle1,,Thumb1 ");
    try testing.expectEqualStrings("Index1", names.next().?);
    try testing.expectEqualStrings("Middle1", names.next().?);
    try testing.expectEqualStrings("Thumb1", names.next().?);
    try testing.expectEqual(@as(?[]const u8, null), names.next());
}

test "reach, find, plant and release set the limb's mode and state, and nothing else" {
    var ik = limb_ik.LimbIk{};
    const hand = ik.add("LeftHand", "hand_l").?;
    try testing.expectEqualStrings("hand_l", hand.getBone());
    try testing.expect(ik.find("LeftHand") == hand);
    try testing.expect(ik.find("RightHand") == null);
    hand.reachFor(math.vec3(1, 2, 3), math.vec3(0, 0, -1));
    try testing.expectEqual(limb_ik.LimbMode.reach, hand.mode);
    try testing.expect(!hand.planted);
    hand.plantAt(math.vec3(1, 2, 3), math.vec3(0, 0, -1));
    try testing.expect(hand.planted);
    // The same point again (a script says it every frame) keeps the plant.
    hand.reachFor(math.vec3(1, 2, 3.005), math.vec3(0, 0, -1));
    try testing.expect(hand.planted);
    // A new point lets go of the old one: the tick steps there.
    hand.findNear(math.vec3(0, 2, 1), math.vec3(0, -0.4, 0));
    try testing.expectEqual(limb_ik.LimbMode.find, hand.mode);
    try testing.expect(!hand.planted);
    hand.plantAt(math.vec3(0, 1.8, 1), math.vec3(0, 1, 0));
    hand.findNear(math.vec3(0, 2, 1), math.vec3(0, -0.4, 0));
    try testing.expect(hand.planted);
    hand.release();
    try testing.expectEqual(limb_ik.LimbMode.free, hand.mode);
    try testing.expect(!hand.planted);
    try testing.expect(!hand.stepping());
    // Eight limbs and no more.
    for (1..limb_ik.max_limbs) |_| _ = ik.add("Limb", "bone").?;
    try testing.expectEqual(@as(?*limb_ik.Limb, null), ik.add("Ninth", "bone"));
}
