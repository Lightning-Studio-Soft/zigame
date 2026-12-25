//! A character whose file mirrors some of its bones falls, is pushed and gets
//! up as one that has the same bones unmirrored.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const mirrored = @import("../animation/mirrored_fixture.zig");
const ragdoll_control = @import("ragdoll_control.zig");
const Stage = @import("ragdoll_fixture.zig").Stage;
const Who = @import("ragdoll_fixture.zig").Who;

const expect = std.testing.expect;

/// Two stages of `who`: one as its file is, one with its bones mirrored from
/// `top` down, or from the root of its skeleton.
const Twins = struct {
    plain: *Stage,
    mirrored: *Stage,
    top: u32,
    way: [3]f32,

    fn init(who: Who, top: ?[]const u8, way: [3]f32) !Twins {
        const plain = try Stage.init(who);
        errdefer plain.deinit();
        const other = try Stage.init(who);
        errdefer other.deinit();
        const model: *gltf.Model = @constCast(&other.library.get(who.file()).?.model);
        const node = if (top) |name| limb_ik.nodeNamed(model, name).? else root: {
            var node = model.skins[0].joints[0];
            while (model.nodes[node].parent) |above| node = above;
            break :root node;
        };
        try mirrored.mirrorFrom(model, node, way);
        return .{ .plain = plain, .mirrored = other, .top = node, .way = way };
    }

    fn deinit(self: *Twins) void {
        self.plain.deinit();
        self.mirrored.deinit();
    }

    /// How far apart their joints are, metres.
    fn apart(self: *Twins) !f32 {
        var most: f32 = 0;
        for (try self.plain.drawn(), try self.mirrored.drawn()) |one, other| most = @max(most, math.length3(limb_ik.positionOf(one) - limb_ik.positionOf(other))[0]);
        return most;
    }
};

test "one with mirrored bones falls and gets up as one without" {
    const cases = [_]struct { Who, ?[]const u8 }{ .{ .climber, null }, .{ .climber, "LeftUpperArm" }, .{ .climber, "RightThigh" }, .{ .fox, null }, .{ .fox, "b_Tail01_012" }, .{ .fighter, null }, .{ .swarmling, null } };
    var worst: f32 = 0;
    for (cases, 0..) |case, number| {
        const way = mirrored.ways[number % mirrored.ways.len];
        var twins = try Twins.init(case[0], case[1], way);
        defer twins.deinit();
        const both = [2]*Stage{ twins.plain, twins.mirrored };
        for (both) |stage| {
            stage.run(10);
            const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
            try expect(ragdoll_control.fall(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0.4, 0.3, 1) * math.splat3(character.body.mass), .part = 1 }));
            _ = try stage.moved();
        }
        var fastest = [2]f32{ 0, 0 };
        var early: f32 = 0;
        for (0..200) |step| {
            for (both, &fastest) |stage, *most| {
                stage.tick();
                most.* = @max(most.*, (try stage.moved()).distance);
            }
            if (step < 30) early = @max(early, try twins.apart());
        }
        for (both) |stage| stage.ragdoll().rise();
        for (0..150) |_| for (both, &fastest) |stage, *most| {
            stage.tick();
            most.* = @max(most.*, (try stage.moved()).distance);
        };
        std.debug.print("[mirrored] {s} from {s}, {any}: {d:.4} m apart in the first half second, fastest joint {d:.3} and {d:.3} m a step\n", .{ @tagName(case[0]), case[1] orelse "its root", way, early, fastest[0], fastest[1] });
        for (both) |stage| try std.testing.expectEqual(components.RagdollState.animated, stage.ragdoll().state);
        worst = @max(worst, early, fastest[1] - fastest[0], try twins.apart());
    }
    try expect(worst < 1e-3);
}

test "a push rocks a mirrored arm as it rocks one that is not" {
    var worst: f32 = 0;
    for (mirrored.ways) |way| {
        var twins = try Twins.init(.climber, "LeftUpperArm", way);
        defer twins.deinit();
        const both = [2]*Stage{ twins.plain, twins.mirrored };
        for (both) |stage| stage.run(10);
        var most: f32 = 0;
        var swung: f32 = 0;
        const stood = try twins.plain.boneAt("LeftHand");
        for (0..40) |step| {
            for (both) |stage| {
                if (step == 2) {
                    const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
                    try expect(!ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0.3, 0.1, 0.8) * math.splat3(character.body.mass), .part = character.partNamed("LeftForearm").? }));
                }
                stage.tick();
            }
            most = @max(most, try twins.apart());
            swung = @max(swung, math.length3(try twins.plain.boneAt("LeftHand") - stood)[0]);
        }
        std.debug.print("[mirrored] a pushed arm, {any}: the hand swings {d:.3} m, {d:.4} m apart\n", .{ way, swung, most });
        try expect(swung > 0.03);
        worst = @max(worst, most);
    }
    try expect(worst < 1e-3);
}
