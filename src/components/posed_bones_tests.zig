//! Tests for `posed_bones.zig`: bones turned by hand, and the way there.
const std = @import("std");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const posed_bones = @import("posed_bones.zig");

const PosedBones = posed_bones.PosedBones;
const Bone = posed_bones.Bone;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const dt: f32 = 1.0 / 60.0;

/// How many degrees apart two turns are.
fn apart(first: math.Quat, second: math.Quat) f32 {
    const along = @min(@abs(@reduce(.Add, first * second)), 1);
    return std.math.radiansToDegrees(2 * std.math.acos(along));
}

test "what is written is what shows, with no tick of the engine" {
    var posed: PosedBones = .{};
    try posed.set("Head", .{ .turn = .{ 0, 40, 0 } }, 0);
    const row = posed.find("Head").?;
    try expect(apart(row.turnNow(), euler.quatFromDegrees(.{ 0, 40, 0 })) < 0.05);
    try expectEqual(@as(f32, 1), row.weightNow());
    try expect(!posed.changes());
    // Typed into the inspector or a scene file: the numbers alone do it.
    posed.bones[0].turn = .{ 10, 0, 0, 0 };
    try expect(apart(posed.bones[0].turnNow(), euler.quatFromDegrees(.{ 10, 0, 0 })) < 0.05);
}

test "a turn that takes its time goes from where the bone is, slows down as it arrives, and stands still there" {
    var posed: PosedBones = .{};
    try posed.set("Head", .{ .turn = .{ 0, 40, 0 } }, 0);
    try posed.set("Head", .{ .turn = .{ 0, -20, 0 }, .move = .{ 0, 0.1, 0 } }, 0.5);
    try expectEqual(@as(u8, 1), posed.bone_count);
    var last = posed.bones[0].turnNow();
    try expect(apart(last, euler.quatFromDegrees(.{ 0, 40, 0 })) < 0.05);
    try expectApproxEqAbs(@as(f32, 0), posed.bones[0].moveNow()[1], 1e-6);
    var before: f32 = std.math.inf(f32);
    for (0..30) |_| {
        posed.advance(dt);
        const now = posed.bones[0].turnNow();
        const step = apart(now, last);
        try expect(step <= before + 0.05);
        try expect(step < 5);
        before = step;
        last = now;
    }
    try expect(!posed.changes());
    try expect(apart(last, euler.quatFromDegrees(.{ 0, -20, 0 })) < 0.05);
    try expectApproxEqAbs(@as(f32, 0.1), posed.bones[0].moveNow()[1], 1e-6);
}

test "said again every frame it changes nothing, said differently on the way it turns off from there" {
    var posed: PosedBones = .{};
    for (0..60) |step| {
        try posed.set("Head", .{ .turn = .{ 0, 40, 0 } }, 0.5);
        if (step == 0) try expectApproxEqAbs(@as(f32, 0), posed.bones[0].weightNow(), 1e-6);
        posed.advance(dt);
    }
    try expectEqual(@as(f32, 1), posed.bones[0].weightNow());
    try posed.set("Head", .{ .turn = .{ 0, -40, 0 } }, 0.5);
    for (0..6) |_| posed.advance(dt);
    const on_the_way = posed.bones[0].turnNow();
    try posed.set("Head", .{ .turn = .{ 30, 0, 0 } }, 0.5);
    try expect(apart(posed.bones[0].turnNow(), on_the_way) < 0.05);
}

test "a bone let go fades and its row is gone; let go at once, at once" {
    var posed: PosedBones = .{};
    try posed.set("Head", .{ .turn = .{ 0, 40, 0 } }, 0);
    try posed.set("Spine", .{ .turn = .{ 5, 0, 0 } }, 0);
    try expect(posed.release("Head", 0.2));
    try expect(!posed.release("Head", 0.2));
    try expect(posed.find("Head") == null);
    try expectEqual(@as(f32, 1), posed.bones[0].weightNow());
    for (0..6) |_| posed.advance(dt);
    try expect(posed.bones[0].weightNow() < 0.5 and posed.bones[0].weightNow() > 0);
    for (0..8) |_| posed.advance(dt);
    try expectEqual(@as(u8, 1), posed.bone_count);
    try std.testing.expectEqualStrings("Spine", posed.bones[0].getBone());
    posed.releaseAll(0);
    try expectEqual(@as(u8, 0), posed.bone_count);
    try expect(std.meta.eql(posed, PosedBones{}));
}

test "from over the clip to added to it, one fades out as the other fades in" {
    var posed: PosedBones = .{};
    try posed.set("Head", .{ .turn = .{ 0, 40, 0 } }, 0);
    try posed.set("Head", .{ .mode = .add, .turn = .{ 0, 10, 0 } }, 0.2);
    try expectEqual(@as(u8, 2), posed.bone_count);
    try expectEqual(@as(f32, 1), posed.bones[0].weightNow());
    try expectEqual(@as(f32, 0), posed.bones[1].weightNow());
    try expectEqual(posed_bones.BoneMode.add, posed.find("Head").?.mode);
    for (0..13) |_| posed.advance(dt);
    try expectEqual(@as(u8, 1), posed.bone_count);
    try expectEqual(@as(f32, 1), posed.bones[0].weightNow());
}

test "one bone too many is refused and says so" {
    var posed: PosedBones = .{};
    var buffer: [8]u8 = undefined;
    for (0..posed_bones.max_bones) |index| {
        try posed.set(try std.fmt.bufPrint(&buffer, "b{d}", .{index}), .{ .turn = .{ 1, 0, 0 } }, 0);
    }
    try std.testing.expectError(error.TooManyBones, posed.set("more", .{}, 0));
    // One it has is still turned.
    try posed.set("b3", .{ .turn = .{ 2, 0, 0 } }, 0);
    try expectEqual(@as(f32, 2), posed.find("b3").?.turn[0]);
}

test "a bone whose name a row has no room for is refused, not turned under another" {
    var posed: PosedBones = .{};
    const long: [64]u8 = @splat('b');
    try std.testing.expectError(error.NameTooLong, posed.set(&long, .{ .turn = .{ 1, 0, 0 } }, 0));
    try expectEqual(@as(usize, 0), posed.list().len);
    // The longest there is room for has one row, however often it is said.
    for (0..3) |times| try posed.set(long[0..63], .{ .turn = .{ @floatFromInt(times), 0, 0 } }, 0);
    try expectEqual(@as(usize, 1), posed.list().len);
    try expectEqual(@as(f32, 2), posed.find(long[0..63]).?.turn[0]);
}

test "numbers no one should write do no harm" {
    var row: Bone = .{ .turn = @splat(0), .left = 0.1, .ease = 0, .off_turn = @splat(0), .off_weight = 9 };
    try expect(apart(row.turnNow(), math.qidentity) < 0.01);
    row.ease = 0.1;
    try expect(apart(row.turnNow(), math.qidentity) < 0.01);
    try expectEqual(@as(f32, 1), row.weightNow());
    row.weight = std.math.nan(f32);
    row.left = std.math.nan(f32);
    try expect(!(row.weightNow() < 0) and !(row.weightNow() > 1));
}
