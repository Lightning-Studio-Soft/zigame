//! Tests for `rest_frame.zig`: a turn said about a model's own axes turns the
//! same way whatever axes its rig gives the bone.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const bones_fixture = @import("bones_fixture.zig");
const climb_fixture = @import("climb_fixture.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");
const rest_frame = @import("rest_frame.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Rigged = struct { name: []const u8, bytes: []const u8, scale: f32 = 1, z_up: bool = false };

test "every bone turns about the model's axes, and all that hangs from it goes round with it" {
    const climber = try climb_fixture.climberGlb(allocator);
    defer allocator.free(climber);
    const models = [_]Rigged{
        .{ .name = "climber", .bytes = climber },
        .{ .name = "fox", .bytes = @embedFile("../assets/fixtures/Fox.glb"), .scale = 0.01 },
        .{ .name = "fighter", .bytes = @embedFile("../templates/afterimage/assets/fighters/kai.glb"), .z_up = true },
    };
    for (models) |rigged| {
        var model = try gltf.parse(allocator, rigged.bytes, null, null);
        defer model.deinit();
        try model.applyImport(.{ .scale = rigged.scale, .z_up = rigged.z_up });
        const root = model.import_root;
        const rest = try limb_ik.restWorld(allocator, &model);
        defer allocator.free(rest);
        const turn: math.Quat = euler.quatFromDegrees(.{ 25, -40, 70 });
        for (model.skins[0].joints) |joint| {
            errdefer std.debug.print("\n[{s}: {s}]\n", .{ rigged.name, model.nodes[joint].name });
            var pose = try pose_mod.Pose.initRest(allocator, &model);
            defer pose.deinit(allocator);
            pose.rotations[joint] = math.qmul(pose.rotations[joint], rest_frame.turnIn(&model, joint, turn));
            const world = try limb_ik.worldOf(allocator, &model, &pose);
            defer allocator.free(world);
            const pivot = limb_ik.positionOf(math.mul(rest[joint], root));
            for (model.skins[0].joints) |other| {
                if (!under(&model, other, joint)) continue;
                const was = limb_ik.positionOf(math.mul(rest[other], root));
                const wanted = pivot + math.rotate(turn, was - pivot);
                const now = limb_ik.positionOf(math.mul(world[other], root));
                try expect(math.length3(now - wanted)[0] < 2e-3);
            }
            // And read back it is the turn that was said.
            const said = rest_frame.turnBetween(&model, joint, model.nodes[joint].rotation, pose.rotations[joint]);
            try expect(@abs(@reduce(.Add, said * turn)) > 0.99999);
            // A move is metres, however big the file's own unit is.
            const move = math.vec3(0.2, -0.1, 0.05);
            const inside = rest_frame.moveIn(&model, joint, move);
            try expect(math.length3(rest_frame.moveOut(&model, joint, inside) - move)[0] < 1e-4);
        }
    }
}

fn under(model: *const gltf.Model, node: u32, top: u32) bool {
    var at: ?u32 = node;
    while (at) |index| : (at = model.nodes[index].parent) if (index == top) return true;
    return false;
}

test "bones that hang from each other in a circle have an end to their way up" {
    // The hips hang from the last of two that hang from each other: outside the
    // file's scene, where the reader lets them be.
    var bones = bones_fixture.person ++ [_]bones_fixture.Bone{
        .{ .name = "Stray1", .on = 12, .at = .{ 0, 0, 0 } },
        .{ .name = "Stray2", .on = 11, .at = .{ 0, 0, 1 } },
    };
    bones[0].on = 12;
    var model = try bones_fixture.model(allocator, &bones, &.{});
    defer model.deinit();
    try std.testing.expectEqual(12, model.nodes[0].parent);
    try std.testing.expectEqual(11, model.nodes[12].parent);
    try std.testing.expectEqual(12, model.nodes[11].parent);
    const turn: math.Quat = euler.quatFromDegrees(.{ 25, -40, 70 });
    for ([_]u32{ 0, 2, 11 }) |bone| {
        const own = rest_frame.turnIn(&model, bone, turn);
        try expect(math.length3(own - turn)[0] < 1e-5);
    }
}
