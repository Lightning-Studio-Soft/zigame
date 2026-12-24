//! How a body that lies gets up (`getting_up.zig`), without a simulation: the
//! side it lies on, the clip that asks for, where the character stands so that
//! the clip starts on the body, and the way up without one.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const rig_mod = @import("../animation/rig.zig");
const body_cache = @import("body_cache.zig");
const body_fit = @import("body_fit.zig");
const body_plan = @import("body_plan.zig");
const getting_up = @import("getting_up.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const Place = body_plan.Place;
const Side = getting_up.Side;
const Vec = math.Vec;
const max_parts = body_plan.max_parts;
const quarter = std.math.pi / 2.0;

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

const Body = struct {
    model: gltf.Model,
    entry: body_cache.Entry,

    fn init(owned: gltf.Model) !Body {
        var model = owned;
        errdefer model.deinit();
        var rig = try rig_mod.of(allocator, &model, math.identity());
        defer rig.deinit();
        const file = (try body_fit.fitRig(allocator, &model, math.identity(), &rig, .{})).body;
        return .{ .model = model, .entry = (try body_cache.entryOf(allocator, &model, math.identity(), &rig, &file, true)).? };
    }

    fn deinit(self: *Body) void {
        self.entry.deinit(allocator);
        self.model.deinit();
    }

    /// The body at rest, turned by `turn` about its pelvis and put there.
    fn turned(self: *const Body, turn: math.Quat, pelvis: Vec) [max_parts]Place {
        const first = self.entry.plan.parts[0].origin;
        var places = self.entry.plan.atRest();
        for (places[0..self.entry.plan.count]) |*place| {
            place.* = .{ .at = pelvis + math.rotate(turn, place.at - first), .turn = turn };
        }
        return places;
    }
};

fn about(axis: Vec, angle: f32) math.Quat {
    return math.quatFromNormAxisAngle(axis, angle);
}

const across = math.vec3(1, 0, 0);
const up = math.vec3(0, 1, 0);
const ahead = math.vec3(0, 0, 1);

test "the side a person and an animal lie on" {
    var person = try Body.init(try climb.climberModel(allocator));
    defer person.deinit();
    // It faces +Z: turned back about X its face is up.
    try expectEqual(Side.back, getting_up.sideOf(&person.entry, about(across, -quarter)));
    try expectEqual(Side.front, getting_up.sideOf(&person.entry, about(across, quarter)));
    // Its left is +X: rolled about Z until that is down.
    try expectEqual(Side.left, getting_up.sideOf(&person.entry, about(ahead, -quarter)));
    try expectEqual(Side.right, getting_up.sideOf(&person.entry, about(ahead, quarter)));

    var fox = try Body.init(try gltf.parse(allocator, fox_glb, null, null));
    defer fox.deinit();
    // An animal that stands has its belly down.
    try expectEqual(Side.front, getting_up.sideOf(&fox.entry, math.qidentity));
    const along = fox.entry.front;
    try expectEqual(Side.back, getting_up.sideOf(&fox.entry, about(along, std.math.pi)));
    const left_down = math.rotate(about(along, quarter), fox.entry.left)[1] < 0;
    try expectEqual(if (left_down) Side.left else Side.right, getting_up.sideOf(&fox.entry, about(along, quarter)));
}

test "the clip of the side it lies on, else the nearer of back and front" {
    var person = try Body.init(try climb.climberModel(allocator));
    defer person.deinit();
    const entry = &person.entry;
    var ragdoll = components.Ragdoll{};
    const on_back = about(across, -quarter);
    try expectEqual(@as(?u32, null), getting_up.clipFor(&ragdoll, &person.model, entry, .back, on_back));
    ragdoll.setClip(.back, "Idle");
    ragdoll.setClip(.front, "Hang");
    try expectEqual(@as(?u32, 0), getting_up.clipFor(&ragdoll, &person.model, entry, .back, on_back));
    try expectEqual(@as(?u32, 1), getting_up.clipFor(&ragdoll, &person.model, entry, .front, about(across, quarter)));
    // On its left with its face a little up, then a little down.
    const face_up = math.qmul(about(ahead, -quarter), about(ahead, 0));
    _ = face_up;
    const up_a_little = math.qmul(math.qmul(about(up, 0.3), about(ahead, -quarter)), math.qidentity);
    const belly = math.rotate(up_a_little, entry.belly)[1];
    const wanted: u32 = if (belly >= 0) 0 else 1;
    try expectEqual(@as(?u32, wanted), getting_up.clipFor(&ragdoll, &person.model, entry, .left, up_a_little));
    // A clip of its own for that side is the one.
    ragdoll.setClip(.left, "Hang");
    try expectEqual(@as(?u32, 1), getting_up.clipFor(&ragdoll, &person.model, entry, .left, up_a_little));
    // One the model doesn't have is none.
    ragdoll.setClip(.back, "GetUp");
    try expectEqual(@as(?u32, null), getting_up.clipFor(&ragdoll, &person.model, entry, .back, on_back));
}

test "the character stands where the clip's first pose lies over the body, head on head" {
    var person = try Body.init(try climb.climberModel(allocator));
    defer person.deinit();
    const entry = &person.entry;
    // The clip begins on its back, its head to -Z, its pelvis off the origin.
    const begins = person.turned(about(across, -quarter), math.vec3(0.1, 0.1, 0.4));
    // The body lies on its back somewhere else with its head to +X.
    const lies = person.turned(math.qmul(about(across, -quarter), about(up, -quarter)), math.vec3(5, 0.12, -3));
    for ([_]f32{ 0, 1.2, -2.5 }) |yaw| {
        const stood = body_plan.Frame{ .at = math.vec3(9, 3, 9), .turn = about(up, yaw), .scale = 1 };
        const stand = getting_up.overClip(entry, &lies, &begins, stood);
        // Put the clip's pose where the character will stand: every part of it
        // is on the body's.
        const frame = body_plan.Frame{ .at = math.vec3(stand.at[0], 0, stand.at[2]), .turn = math.qmul(stood.turn, getting_up.yawTurn(stand.yaw)) };
        for (0..entry.plan.count) |index| {
            const there = frame.place(begins[index]);
            try expectApproxEqAbs(lies[index].at[0], there.at[0], 2e-3);
            try expectApproxEqAbs(lies[index].at[2], there.at[2], 2e-3);
        }
    }
}

test "without a clip it faces where its front points once it is up" {
    var person = try Body.init(try climb.climberModel(allocator));
    defer person.deinit();
    const entry = &person.entry;
    const standing = entry.plan.atRest();
    // On its back with its head to -Z, its feet are to +Z: sitting up, it
    // faces +Z. On its belly with its head to -Z it pushes up facing -Z.
    const cases = [_]struct { turn: math.Quat, faces: Vec }{
        .{ .turn = about(across, -quarter), .faces = math.vec3(0, 0, 1) },
        .{ .turn = math.qmul(about(up, std.math.pi), about(across, -quarter)), .faces = math.vec3(0, 0, -1) },
    };
    for (cases) |case| {
        const lies = person.turned(case.turn, math.vec3(2, 0.1, 1));
        const stood = body_plan.Frame{ .turn = about(up, 0.8) };
        const stand = getting_up.upFrom(entry, &lies, &standing, stood);
        const faces = math.rotate(math.qmul(stood.turn, getting_up.yawTurn(stand.yaw)), entry.front);
        try expect(math.dot3(faces, case.faces)[0] > 0.999);
        // Its pelvis over where the body's is.
        const first = entry.plan.parts[0].origin;
        const pelvis = stand.at + math.rotate(math.qmul(stood.turn, getting_up.yawTurn(stand.yaw)), first);
        try expectApproxEqAbs(@as(f32, 2), pelvis[0], 1e-3);
        try expectApproxEqAbs(@as(f32, 1), pelvis[2], 1e-3);
    }
}

test "the way up starts in the body's pose, ends standing, folds the legs and never leaves the ground" {
    var person = try Body.init(try climb.climberModel(allocator));
    defer person.deinit();
    var fox = try Body.init(try gltf.parse(allocator, fox_glb, null, null));
    defer fox.deinit();
    for ([_]*Body{ &person, &fox }) |body| {
        const entry = &body.entry;
        const count = entry.plan.count;
        const size = entry.height;
        const side = about(entry.front, quarter);
        var lies = body.turned(side, math.vec3(0.3, size, 0.2));
        const down = getting_up.lowest(entry, lies[0..count], 1);
        for (lies[0..count]) |*place| place.at[1] -= down;
        const stands = entry.plan.atRest();
        const start = getting_up.between(entry, lies[0..count], stands[0..count], math.qidentity, 1, 0);
        const end = getting_up.between(entry, lies[0..count], stands[0..count], math.qidentity, 1, 1);
        const ground = getting_up.lowest(entry, stands[0..count], 1);
        var before = start;
        var folded: f32 = 0;
        for (0..count) |index| {
            try expect(math.length3(start[index].at - lies[index].at)[0] < 2e-3 * size);
            try expect(math.length3(end[index].at - stands[index].at)[0] < 2e-3 * size);
        }
        const steps = 90;
        for (1..steps + 1) |step| {
            const share = @as(f32, @floatFromInt(step)) / steps;
            const now = getting_up.between(entry, lies[0..count], stands[0..count], math.qidentity, 1, share);
            try expectApproxEqAbs(@as(f32, 0), getting_up.lowest(entry, now[0..count], 1) - ground, 0.03 * size);
            var most: f32 = 0;
            for (0..count) |index| {
                most = @max(most, math.length3(now[index].at - before[index].at)[0]);
                const bent = entry.plan.bentIn(now[0..count], index);
                if (entry.regions[index] == .left_leg) folded = @max(folded, @abs(bent.bend));
            }
            // No joint goes more than a sixteenth of the leg in a step.
            try expect(most < size / 12.0);
            before = now;
        }
        try expect(folded > 0.6);
    }
}
