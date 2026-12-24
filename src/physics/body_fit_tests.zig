//! A body fitted to a skeleton (`body_fit.zig`): a person, a fox, a fighter in
//! wide clothes and a creature with six legs, by what each part covers, which
//! way each joint folds and what it all weighs.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const pose_mod = @import("../animation/pose.zig");
const rig_mod = @import("../animation/rig.zig");
const body_fit = @import("body_fit.zig");
const body_plan = @import("body_plan.zig");
const skeleton_body = @import("skeleton_body.zig");
const BoundedAllocator = @import("../fuzz/bounded_allocator.zig").BoundedAllocator;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const Body = skeleton_body.Body;
const Part = skeleton_body.Part;

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");
const kai_glb = @embedFile("../templates/afterimage/assets/fighters/kai.glb");
const swarmling_glb = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb");

/// A model, its skeleton, the body fitted to it and that body on the model.
const Fitted = struct {
    model: gltf.Model,
    rig: rig_mod.Rig,
    body: Body,
    plan: body_plan.Plan,

    fn init(owned: gltf.Model) !Fitted {
        var model = owned;
        errdefer model.deinit();
        var rig = try rig_mod.of(allocator, &model, math.identity());
        errdefer rig.deinit();
        const body = (try body_fit.fitRig(allocator, &model, math.identity(), &rig, .{})).body;
        const plan = try body_plan.put(allocator, &model, rig.rest, &body, null);
        return .{ .model = model, .rig = rig, .body = body, .plan = plan };
    }

    fn deinit(self: *Fitted) void {
        self.plan.deinit(allocator);
        self.rig.deinit();
        self.model.deinit();
    }

    fn part(self: *const Fitted, bone: []const u8) !*const Part {
        return &self.body.parts[self.body.find(bone) orelse return error.NoSuchPart];
    }

    fn placed(self: *const Fitted, bone: []const u8) !*const body_plan.Placed {
        return &self.plan.parts[self.plan.partNamed(&self.model, bone) orelse return error.NoSuchPart];
    }

    /// Where the part's far end goes from its joint when the joint bends so
    /// many degrees more.
    fn folded(self: *const Fitted, bone: []const u8, degrees: f32) !math.Vec {
        const at = try self.placed(bone);
        return math.rotate(at.joint.turnOf(.{ .bend = math.toRadians(degrees) }), at.joint.along) - at.joint.along;
    }
};

fn person() !Fitted {
    return Fitted.init(try climb.climberModel(allocator));
}

fn loaded(bytes: []const u8) !Fitted {
    return Fitted.init(try gltf.parse(allocator, bytes, null, null));
}

test "a person gets a part for each stretch of the body, the hips first" {
    var fitted = try person();
    defer fitted.deinit();
    const bones = [_][]const u8{
        "Hips",         "Spine",       "Chest",    "Neck",          "LeftThigh",    "LeftShin",  "LeftFoot", "RightThigh", "RightShin", "RightFoot",
        "LeftUpperArm", "LeftForearm", "LeftHand", "RightUpperArm", "RightForearm", "RightHand",
    };
    try expectEqual(bones.len, fitted.body.list().len);
    for (bones, fitted.body.list()) |bone, part| try std.testing.expectEqualStrings(bone, part.getBone());
    // The thigh's flesh is a box 0.12 m wide from the hip to the knee.
    const thigh = try fitted.part("LeftThigh");
    try expectEqual(skeleton_body.Shape.capsule, thigh.shape);
    try expectApproxEqAbs(0.06, thigh.radius, 0.005);
    try expectApproxEqAbs(0.1, thigh.from[0], 0.005);
    try expect(thigh.from[1] > 0.9 and thigh.from[1] < 0.95 and thigh.to[1] > 0.5 and thigh.to[1] < 0.56);
    // The head and the short neck under it are one part, bent at the neck.
    const head = try fitted.part("Neck");
    try expect(head.to[1] > 1.6 and head.to[1] + head.radius > 1.74 and head.to[1] + head.radius < 1.78);
    // A foot lies flat, heel to toe.
    const foot = try fitted.part("LeftFoot");
    try expectEqual(skeleton_body.Shape.box, foot.shape);
    try expectApproxEqAbs(0.22, foot.to[2] - foot.from[2], 0.01);
}

test "a body doesn't depend on what its bones are called" {
    var named = try person();
    defer named.deinit();
    var model = try climb.climberModel(allocator);
    for (model.nodes, 0..) |*node, index| @constCast(node).name = try std.fmt.allocPrint(model.arena.allocator(), "Bone.{d:0>3}", .{index});
    var nameless = try Fitted.init(model);
    defer nameless.deinit();
    try expectEqual(named.body.list().len, nameless.body.list().len);
    for (named.plan.list()) |*part| {
        const other = nameless.plan.part_of[part.bone];
        const twin = &nameless.plan.parts[other];
        try expectEqual(part.bone, twin.bone);
        try expectEqual(part.shape, twin.shape);
        try expectApproxEqAbs(part.mass, twin.mass, 1e-4);
        try expectApproxEqAbs(part.radius, twin.radius, 1e-4);
        for (0..2) |end| {
            try expectApproxEqAbs(part.joint.bend[end], twin.joint.bend[end], 1e-4);
            try expectApproxEqAbs(part.joint.side[end], twin.joint.side[end], 1e-4);
        }
    }
}

test "a knee folds back, a hip lifts the leg forward, a shoulder brings the arm forward" {
    var fitted = try person();
    defer fitted.deinit();
    for ([_][]const u8{ "Left", "Right" }) |side| {
        var name: [32]u8 = undefined;
        try expect((try fitted.folded(try std.fmt.bufPrint(&name, "{s}Shin", .{side}), 60))[2] < -0.5);
        try expect((try fitted.folded(try std.fmt.bufPrint(&name, "{s}Thigh", .{side}), 60))[2] > 0.5);
        try expect((try fitted.folded(try std.fmt.bufPrint(&name, "{s}UpperArm", .{side}), 60))[2] > 0.5);
        const shin = try fitted.part(try std.fmt.bufPrint(&name, "{s}Shin", .{side}));
        // It goes back and not forward, and not sideways at all.
        try expectEqual(0, shin.bend[0]);
        try expectEqual(140, shin.bend[1]);
        try expectEqual(0, shin.side[1]);
        // The fixture's `Hang` clip bends the elbows up, so up is their way.
        try expect((try fitted.folded(try std.fmt.bufPrint(&name, "{s}Forearm", .{side}), 60))[1] > 0.5);
    }
    // Arms hang down past straight and lift over the head, on either side.
    const left = try fitted.placed("LeftUpperArm");
    const down = math.rotate(left.joint.turnOf(.{ .side = left.joint.side[1] }), left.joint.along);
    const right = try fitted.placed("RightUpperArm");
    const other = math.rotate(right.joint.turnOf(.{ .side = right.joint.side[0] }), right.joint.along);
    try expect(down[1] < -0.95 and other[1] < -0.95);
}

test "a fox: four legs of three parts, a tail of three, each as thick as it looks" {
    var fitted = try loaded(fox_glb);
    defer fitted.deinit();
    try expectEqual(20, fitted.body.list().len);
    // Few vertices follow the haunch's bone most, and those lie on one side of
    // it: it is as thick as the ring it shares with the hips and the shin.
    try expect((try fitted.part("b_LeftLeg01_015")).radius > 5);
    try expect((try fitted.part("b_RightLeg01_019")).radius > 5);
    // The trunk has no hole in it, however few vertices are the belly's own.
    const spine = try fitted.part("b_Spine01_02");
    try expect(spine.to[2] - spine.from[2] > 20);
    // The rump's bone leans by twenty degrees and the rump doesn't.
    const hips = try fitted.part("b_Hip_01");
    errdefer std.debug.print("hips {any} to {any}\n", .{ hips.from, hips.to });
    try expect(@abs(hips.to[2] - hips.from[2]) < 0.05 * @abs(hips.to[1] - hips.from[1]));
    // The hock is bent at rest: it straightens and folds the way it is bent.
    const hock = try fitted.placed("b_LeftFoot01_017");
    try expect(hock.joint.bend[0] < -0.8 and hock.joint.bend[1] > 1);
    // A body thirty units long is drawn in centimetres.
    try expect(fitted.body.mass() > 20 and fitted.body.mass() < 120);
}

test "a creature with six legs: each a thigh and a shin, folded where it is folded" {
    var fitted = try loaded(swarmling_glb);
    defer fitted.deinit();
    try expectEqual(15, fitted.body.list().len);
    for ([_][]const u8{ "shin1.L", "shin2.L", "shin3.L", "shin1.R", "shin2.R", "shin3.R" }) |bone| {
        const shin = try fitted.placed(bone);
        try expect(math.toDegrees(shin.joint.bend[0]) < -100);
        // Straightening it brings the shin in line with the thigh.
        const straight = math.rotate(shin.joint.turnOf(.{ .bend = shin.joint.bend[0] }), shin.joint.along);
        const thigh = fitted.plan.parts[shin.above];
        try expect(math.dot3(straight, limb_ik.normalized(shin.origin - thigh.origin))[0] > 0.9);
    }
}

test "no clip of a model bends a joint past its limits" {
    var models = [_]Fitted{ try person(), try loaded(fox_glb), try loaded(kai_glb), try loaded(swarmling_glb) };
    defer for (&models) |*fitted| fitted.deinit();
    const slack = math.toRadians(1.0);
    for (&models) |*fitted| {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for (fitted.model.animations) |*clip| {
            for (0..24) |frame| {
                var pose = try pose_mod.Pose.initRest(arena, &fitted.model);
                pose.sample(clip, clip.duration * @as(f32, @floatFromInt(frame)) / 23);
                const world = try limb_ik.worldOf(arena, &fitted.model, &pose);
                const places = fitted.plan.inPose(fitted.rig.rest, world);
                for (fitted.plan.list(), 0..) |*part, index| {
                    if (part.above == body_plan.no_part) continue;
                    const bent = fitted.plan.bentIn(&places, index);
                    // Past these a clip has turned the bone right round.
                    const capped = @abs(bent.side) > math.toRadians(99.0) or @abs(bent.twist) > math.toRadians(99.0);
                    if (capped) continue;
                    const inside = bent.bend > part.joint.bend[0] - slack and bent.bend < part.joint.bend[1] + slack and
                        bent.side > part.joint.side[0] - slack and bent.side < part.joint.side[1] + slack and
                        bent.twist > part.joint.twist[0] - slack and bent.twist < part.joint.twist[1] + slack;
                    if (inside) continue;
                    std.debug.print("{s} at frame {d}: {s} bent {d:.1} side {d:.1} twist {d:.1}, limits {any} {any} {any}\n", .{
                        clip.name,                         frame,                             fitted.model.nodes[part.bone].name,
                        math.toDegrees(bent.bend),         math.toDegrees(bent.side),         math.toDegrees(bent.twist),
                        fitted.body.list()[part.row].bend, fitted.body.list()[part.row].side, fitted.body.list()[part.row].twist,
                    });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "a body weighs what its size says, or what was asked for" {
    var fitted = try person();
    defer fitted.deinit();
    const height = fitted.rig.height();
    try expect(fitted.body.mass() > 9.5 * height * height * height and fitted.body.mass() < 90);
    const asked = try body_fit.fit(allocator, &fitted.model, math.identity(), .{ .mass = 80 });
    try expectApproxEqAbs(80, asked.mass(), 0.5);

    // Wide sleeves and a robe don't weigh what flesh that wide would.
    var robed = try loaded(kai_glb);
    defer robed.deinit();
    try expect(robed.body.mass() < 130);

    for ([_]*const Fitted{ &fitted, &robed }) |one| {
        for (one.plan.list()) |*part| {
            if (part.above == body_plan.no_part) continue;
            try expect(part.mass * 16 > one.plan.parts[part.above].mass);
        }
    }
}

test "only neighbours pass through each other in a person at rest" {
    var fitted = try person();
    defer fitted.deinit();
    for (fitted.plan.list(), 0..) |*part, index| {
        var neighbours: usize = 1;
        for (fitted.plan.list(), 0..) |*other, other_index| {
            neighbours += @intFromBool(part.above == other_index or other.above == index);
        }
        try expectEqual(neighbours, fitted.plan.through[index].count());
    }
}

test "a model with no skeleton has no body" {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    for (model.primitives) |*primitive| primitive.skin = null;
    try std.testing.expectError(error.NoSkeleton, body_fit.fit(allocator, &model, math.identity(), .{}));
}

// ─── More limbs than a body has parts ───────────────────────────────────────

/// `fit` of a model of `bones` with sixty-four megabytes at most: one that has
/// no end runs out of them.
fn bodyOf(bones: []const bones_fixture.Bone) !body_fit.Fitted {
    var model = try bones_fixture.model(allocator, bones, &.{});
    defer model.deinit();
    var bounded = BoundedAllocator.init(allocator, 64 << 20);
    const memory = bounded.allocator();
    var rig = try rig_mod.of(memory, &model, math.identity());
    defer rig.deinit();
    return body_fit.fitRig(memory, &model, math.identity(), &rig, .{});
}

const Bones = std.ArrayList(bones_fixture.Bone);

test "of more spikes than a body has parts the longest have one, and the person keeps every one of its own" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try bodyOf(&bones_fixture.person);
    try expectEqual(bones_fixture.person.len, plain.body.list().len);
    try expectEqual(0, plain.stiff);
    const made = try bodyOf(try bones_fixture.spiked(arena, 30, 1.5, 0.93));
    try expectEqual(skeleton_body.max_parts, made.body.list().len);
    try expectEqual(9, made.stiff);
    for (plain.body.list()) |*part| try expect(made.body.find(part.getBone()) != null);
    for (0..30) |index| {
        var buffer: [32]u8 = undefined;
        const has_part = made.body.find(try std.fmt.bufPrint(&buffer, "Spike{d}", .{index})) != null;
        try expectEqual(index >= 9, has_part);
    }
}

test "of any number of spikes as long as each other none has a part, and the person falls as without them" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 40, 300, 5000 }) |count| {
        errdefer std.debug.print("\n[{d} spikes]\n", .{count});
        const made = try bodyOf(try bones_fixture.spiked(arena, count, 0.3, 1));
        try expectEqual(bones_fixture.person.len, made.body.list().len);
        try expectEqual(count, made.stiff);
        for (bones_fixture.person) |bone| try expect(made.body.find(bone.name) != null);
    }
}

test "half a skirt is no part of a body: its strands have one each, or none has, and what else hangs has its own" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 6, 40 }) |strands| {
        errdefer std.debug.print("\n[{d} strands]\n", .{strands});
        var bones: Bones = .empty;
        try bones.appendSlice(arena, &bones_fixture.person);
        for (0..strands) |strand| {
            const angle = std.math.tau * (@as(f32, @floatFromInt(strand)) + 0.5) / @as(f32, @floatFromInt(strands));
            // Longer behind than in front.
            const drop = 0.15 - 0.03 * @sin(angle);
            for (0..3) |row| {
                const wide = 0.16 + 0.06 * @as(f32, @floatFromInt(row));
                try bones.append(arena, .{
                    // A name that says nothing to who can't read it.
                    .name = try std.fmt.allocPrint(arena, "スカート_{d}_{d}", .{ row, strand }),
                    .on = if (row == 0) 0 else bones.items.len - 1,
                    .at = .{ @cos(angle) * wide, 0.95 - drop * @as(f32, @floatFromInt(row)), @sin(angle) * wide },
                });
            }
        }
        // Two plaits, shorter than any strand.
        for ([_][]const u8{ "おさげ_0", "おさげ_1" }, [_]f32{ 0.12, -0.12 }) |name, side| {
            try bones.append(arena, .{ .name = name, .on = 2, .at = .{ side, 1.55, -0.08 }, .to = .{ 1.5 * side, 1.35, -0.1 } });
        }
        const made = try bodyOf(bones.items);
        for (bones_fixture.person) |bone| try expect(made.body.find(bone.name) != null);
        var with: usize = 0;
        for (0..strands) |strand| {
            var buffer: [32]u8 = undefined;
            with += @intFromBool(made.body.find(try std.fmt.bufPrint(&buffer, "スカート_0_{d}", .{strand})) != null);
        }
        try expectEqual(@as(usize, if (strands == 6) 6 else 0), with);
        try expect(made.body.find("おさげ_0") != null and made.body.find("おさげ_1") != null);
        try expectEqual(strands - with, made.stiff);
    }
}

/// A body of `segments` in a row, each with a leg of two bones on either side,
/// all alike. Its names say nothing.
fn centipede(arena: std.mem.Allocator, segments: usize) ![]const bones_fixture.Bone {
    var bones: Bones = .empty;
    const step = 1 / @as(f32, @floatFromInt(segments));
    for (0..segments) |index| {
        const z = @as(f32, @floatFromInt(index)) * step;
        const body = bones.items.len;
        try bones.append(arena, .{ .name = try std.fmt.allocPrint(arena, "Bone.{d:0>3}", .{body}), .on = if (index > 0) body - 5 else null, .at = .{ 0, 0.1, z }, .to = .{ 0, 0.1, z + 0.8 * step } });
        for ([_]f32{ 1, -1 }) |side| {
            const upper = bones.items.len;
            try bones.append(arena, .{ .name = try std.fmt.allocPrint(arena, "Bone.{d:0>3}", .{upper}), .on = body, .at = .{ side * 0.04, 0.1, z }, .to = .{ side * 0.08, 0.12, z }, .thick = 0.01 });
            try bones.append(arena, .{ .name = try std.fmt.allocPrint(arena, "Bone.{d:0>3}", .{upper + 1}), .on = upper, .at = .{ side * 0.1, 0.13, z }, .to = .{ side * 0.16, 0.01, z }, .thick = 0.01 });
        }
    }
    return bones.items;
}

test "a centipede bends along its back, and has as many of its pairs of legs as there is room for" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 4, 10, 15, 16, 60 }) |pairs| {
        errdefer std.debug.print("\n[{d} pairs of legs]\n", .{pairs});
        const made = try bodyOf(try centipede(arena, pairs));
        var back: usize = 0;
        var legs = [2]usize{ 0, 0 };
        for (made.body.list()) |*part| {
            const number = try std.fmt.parseInt(usize, part.getBone()[5..], 10);
            switch (number % 5) {
                0 => back += 1,
                1 => legs[0] += 1,
                3 => legs[1] += 1,
                // The outer half of a leg, on its own only where there is room.
                else => try expect(pairs == 4),
            }
        }
        try expect(back >= 3);
        try expectEqual(legs[0], legs[1]);
        if (pairs <= 10) try expectEqual(pairs, legs[0]) else try expect(legs[0] >= 12);
        try expectEqual(2 * (pairs - legs[0]), made.stiff);
    }
}

test "two bones of one name: the body names it once, for the bone the name means" {
    var bones = bones_fixture.person;
    bones[5].name = "LeftUpperArm";
    const made = try bodyOf(&bones);
    var named: usize = 0;
    for (made.body.list()) |*part| named += @intFromBool(std.mem.eql(u8, part.getBone(), "LeftUpperArm"));
    try expectEqual(1, named);
    // The other arm hangs on from its forearm, and the first is where it was.
    try expect(made.body.parts[made.body.find("LeftUpperArm").?].from[0] > 0.1);
    try expect(made.body.find("RightForearm") != null);
}

test "flesh as flat as a plate at the end of a limb is a part like another" {
    var bones = bones_fixture.person;
    // A disc across the end of the arm, and nothing on from it.
    bones[4] = .{ .name = "LeftForearm", .on = 3, .at = .{ 0.45, 1.4, 0 }, .to = .{ 0.45, 1.4, 0.3 }, .thick = 0.0005 };
    const made = try bodyOf(&bones);
    try expectEqual(bones.len, made.body.list().len);
}

test "a skeleton no world has room for has no body, and one far from the middle has the one it has there" {
    for ([_]f32{ 1e12, 1e20, 3e38 }) |far| {
        errdefer std.debug.print("\n[{e:.0} m away]\n", .{far});
        // Flesh there, and a bone there with its flesh here.
        var bones = bones_fixture.person;
        bones[8].to = .{ 0.1, -far, 0 };
        try std.testing.expectError(error.NoSkeleton, bodyOf(&bones));
        bones = bones_fixture.person;
        bones[0].at[1] = -far;
        bones[0].to = .{ 0, 1, 0 };
        try std.testing.expectError(error.NoSkeleton, bodyOf(&bones));
    }
    const plain = try bodyOf(&bones_fixture.person);
    var bones = bones_fixture.person;
    for (&bones) |*bone| {
        bone.at[0] += 1000;
        if (bone.to) |*to| to[0] += 1000;
    }
    const moved = try bodyOf(&bones);
    try expectEqual(plain.body.list().len, moved.body.list().len);
}
