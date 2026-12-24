//! A body file put on its model (`body_plan.zig`): parts found and ordered,
//! joints bent and measured, gaps, and what is wrong with a file.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const climb = @import("../animation/climb_fixture.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("body_plan.zig");
const skeleton_body = @import("skeleton_body.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const Body = skeleton_body.Body;

fn bodyOf(text: []const u8) !Body {
    var body: Body = .{};
    var diag: skeleton_body.Diag = .{};
    skeleton_body.parse(allocator, text, &body, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message()});
        return err;
    };
    return body;
}

/// The climber with a body on it, and what was said about the file.
const Put = struct {
    model: gltf.Model,
    rest: []math.Mat,
    plan: body_plan.Plan,
    problems: std.ArrayList(body_plan.Problem) = .empty,

    fn init(text: []const u8) !Put {
        const body = try bodyOf(text);
        var model = try climb.climberModel(allocator);
        errdefer model.deinit();
        const rest = try limb_ik.restWorld(allocator, &model);
        errdefer allocator.free(rest);
        var problems: std.ArrayList(body_plan.Problem) = .empty;
        const plan = try body_plan.put(allocator, &model, rest, &body, &problems);
        return .{ .model = model, .rest = rest, .plan = plan, .problems = problems };
    }

    fn deinit(self: *Put) void {
        self.problems.deinit(allocator);
        self.plan.deinit(allocator);
        allocator.free(self.rest);
        self.model.deinit();
    }

    fn partOf(self: *const Put, comptime bone: []const u8) u8 {
        return self.plan.part_of[climb.node(bone)];
    }
};

const three =
    \\{"parts": [
    \\  {"bone": "LeftShin", "from": [0.1, 0.45, 0], "to": [0.1, 0.12, 0], "radius": 0.05, "mass": 3, "bend": [0, 140]},
    \\  {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9},
    \\  {"bone": "LeftThigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 7, "axis": [-1, 0, 0], "bend": [-20, 90], "side": [-30, 30]}
    \\]}
;

test "each part comes after the one above it, and takes the bones no other part has" {
    var put = try Put.init(three);
    defer put.deinit();
    try expectEqual(0, put.problems.items.len);
    try expectEqual(3, put.plan.count);
    try expectEqual(body_plan.no_part, put.plan.parts[0].above);
    try expectEqual(climb.node("Hips"), put.plan.parts[0].bone);
    for (put.plan.list(), 0..) |part, index| try expect(index == 0 or part.above < index);
    const shin = &put.plan.parts[put.partOf("LeftShin")];
    try expectEqual(put.partOf("LeftThigh"), shin.above);
    try expectEqual(0, shin.row);
    // The foot goes with the shin; the whole rest of the body with the hips.
    try expectEqual(put.partOf("LeftShin"), put.partOf("LeftFoot"));
    try expectEqual(put.partOf("Hips"), put.partOf("Head"));
    try expectEqual(put.partOf("Hips"), put.partOf("RightFoot"));
}

test "a joint's turn and how far it is bent are the same thing both ways" {
    var put = try Put.init(three);
    defer put.deinit();
    const joint = &put.plan.parts[put.partOf("LeftThigh")].joint;
    for ([_]body_plan.Bent{
        .{ .bend = 0.4, .side = -0.3, .twist = 0.9 },
        .{ .bend = -1.2, .side = 0.8, .twist = -2.4 },
        .{ .bend = 2.6, .side = 0, .twist = 0 },
        .{ .twist = 3 },
        .{},
    }) |bent| {
        const back = joint.bentBy(joint.turnOf(bent));
        try expectApproxEqAbs(bent.bend, back.bend, 1e-4);
        try expectApproxEqAbs(bent.side, back.side, 1e-4);
        try expectApproxEqAbs(bent.twist, back.twist, 1e-4);
    }
    // Lifting the thigh takes it forward; sideways takes it toward its axis.
    try expect(math.rotate(joint.turnOf(.{ .bend = 1 }), math.vec3(0, -1, 0))[2] > 0.8);
    try expect(math.rotate(joint.turnOf(.{ .side = 1 }), math.vec3(0, -1, 0))[0] < -0.8);
}

test "a pose is measured from the rest pose, whatever turns the whole body" {
    var put = try Put.init(three);
    defer put.deinit();
    const world = try allocator.dupe(math.Mat, put.rest);
    defer allocator.free(world);
    const still = put.plan.inPose(put.rest, world);
    for (put.plan.list(), 0..) |part, index| {
        try expectApproxEqAbs(0, math.length3(still[index].at - part.origin)[0], 1e-5);
        try expectApproxEqAbs(1, @abs(still[index].turn[3]), 1e-5);
    }
    // The body turned round, its shin folded by half a radian on top.
    const turned = math.mul(math.rotationY(1), math.translation(3, 0, 0));
    for (world) |*matrix| matrix.* = math.mul(matrix.*, turned);
    const shin = climb.node("LeftShin");
    const fold = math.mul(math.quatToMat(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), 0.5)), put.rest[shin]);
    world[shin] = math.mul(fold, turned);
    const places = put.plan.inPose(put.rest, world);
    try expectApproxEqAbs(0.5, put.plan.bentIn(&places, put.partOf("LeftShin")).bend, 1e-4);
    try expectApproxEqAbs(0, put.plan.bentIn(&places, put.partOf("LeftThigh")).bend, 1e-4);
}

test "the gap between two parts, and who passes through whom" {
    var put = try Put.init(
        \\{"parts": [
        \\  {"bone": "Hips", "shape": "box", "from": [0, 0.9, 0], "to": [0, 1.1, 0], "width": 0.2, "depth": 0.2, "mass": 9},
        \\  {"bone": "LeftThigh", "from": [0.3, 0.9, 0], "to": [0.3, 0.5, 0], "radius": 0.05, "mass": 7},
        \\  {"bone": "RightThigh", "from": [-0.1, 0.9, 0], "to": [-0.1, 0.5, 0], "radius": 0.05, "mass": 7},
        \\  {"bone": "LeftShin", "shape": "sphere", "from": [0.25, 0.4, 0], "radius": 0.1, "mass": 2},
        \\  {"bone": "RightShin", "shape": "sphere", "from": [0.1, 0.4, 0], "radius": 0.1, "mass": 2}
        \\],
        \\ "ignore": [{"part": "LeftThigh", "other": "RightThigh"}]}
    );
    defer put.deinit();
    const parts = put.plan.list();
    const rest = put.plan.atRest();
    const left = put.partOf("LeftThigh");
    const right = put.partOf("RightThigh");
    try expectApproxEqAbs(0.3, body_plan.gapBetween(&parts[left], rest[left], &parts[right], rest[right]), 1e-4);
    try expectApproxEqAbs(0.15, body_plan.gapBetween(&parts[left], rest[left], &parts[0], rest[0]), 1e-4);
    const left_shin = put.partOf("LeftShin");
    const right_shin = put.partOf("RightShin");
    try expectApproxEqAbs(-0.05, body_plan.gapBetween(&parts[left_shin], rest[left_shin], &parts[right_shin], rest[right_shin]), 1e-4);
    // Neighbours, two that overlap at rest, and two the file names.
    try expect(put.plan.through[left].isSet(0));
    try expect(put.plan.through[left_shin].isSet(right_shin));
    try expect(put.plan.through[left].isSet(right) and put.plan.through[right].isSet(left));
    try expect(!put.plan.through[left].isSet(right_shin));
}

test "a file that fits badly says so row by row, and still makes one body" {
    var put = try Put.init(
        \\{"parts": [
        \\  {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9},
        \\  {"bone": "LeftTigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 7},
        \\  {"bone": "RightThigh", "from": [-0.1, 0.9, 0], "to": [-0.1, 0.55, 0], "radius": 0.06, "mass": 0.2, "bend": [40, -10]},
        \\  {"bone": "RightThigh", "from": [-0.1, 0.9, 0], "to": [-0.1, 0.55, 0], "radius": 0.06, "mass": 7},
        \\  {"bone": "RightShin", "from": [-0.1, 0.4, 0], "to": [-0.1, 0.1, 0], "mass": 3},
        \\  {"bone": "Body", "from": [0, 0.1, 0], "to": [0, 0.3, 0], "radius": 0.1, "mass": 5},
        \\  {"bone": "LeftShin", "from": [10, 45, 0], "to": [10, 12, 0], "radius": 5, "mass": 3}
        \\]}
    );
    defer put.deinit();
    const Kind = body_plan.Problem.Kind;
    const expected = [_]struct { u8, Kind }{
        .{ 1, .no_bone }, .{ 3, .twice }, .{ 4, .no_size }, .{ 5, .apart }, .{ 2, .backwards }, .{ 2, .weight }, .{ 6, .far },
    };
    for (expected) |want| {
        const found = for (put.problems.items) |problem| {
            if (problem.row == want[0] and problem.kind == want[1]) break true;
        } else false;
        if (!found) {
            std.debug.print("row {d}: nothing said of {t}\n", .{ want[0], want[1] });
            return error.TestUnexpectedResult;
        }
    }
    try expectEqual(expected.len, put.problems.items.len);
    // Four rows are usable, all under the first.
    try expectEqual(4, put.plan.count);
    for (put.plan.list()[1..]) |part| try expect(part.above != body_plan.no_part);
    // Angles the wrong way round are read the right way.
    const thigh = put.plan.parts[put.partOf("RightThigh")];
    try expect(thigh.joint.bend[0] < thigh.joint.bend[1]);
}
