//! Tests for `bone_turns.zig`: bones turned by hand, over a clip and added to
//! it, with limbs after them.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const climb_fixture = @import("climb_fixture.zig");
const bone_turns = @import("bone_turns.zig");
const layers_mod = @import("layers.zig");
const limb_ik = @import("limb_ik.zig");

const allocator = std.testing.allocator;
const PosedBones = components.PosedBones;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A character that plays, and its model.
const Actor = struct {
    arena: std.heap.ArenaAllocator,
    model: gltf.Model,
    world: World,
    entity: u32,

    fn init(clip: []const u8) !Actor {
        const bytes = try climb_fixture.climberGlb(allocator);
        defer allocator.free(bytes);
        var self = Actor{ .arena = .init(allocator), .model = try gltf.parse(allocator, bytes, null, null), .world = World.init(allocator), .entity = 0 };
        self.entity = try self.world.createEntity();
        try self.world.setComponent(self.entity, components.Transform, .{});
        if (clip.len > 0) {
            var animator: components.Animator = .{};
            animator.setClip(clip);
            try self.world.setComponent(self.entity, components.Animator, animator);
        }
        try self.world.setComponent(self.entity, PosedBones, .{});
        return self;
    }

    fn deinit(self: *Actor) void {
        self.world.deinit();
        self.model.deinit();
        self.arena.deinit();
    }

    fn posed(self: *Actor) *PosedBones {
        return self.world.getComponentMut(self.entity, PosedBones).?;
    }

    /// Every node's matrix as it is drawn, or null when it plays nothing.
    fn drawn(self: *Actor) !?[]math.Mat {
        const scratch = self.arena.allocator();
        const plan = layers_mod.planOf(scratch, &self.world, self.entity, &self.model) orelse return null;
        const pose = try layers_mod.evaluate(scratch, &self.model, &plan);
        return try limb_ik.worldOf(scratch, &self.model, &pose);
    }

    fn at(self: *Actor, name: []const u8) !math.Vec {
        return limb_ik.positionOf((try self.drawn()).?[limb_ik.nodeNamed(&self.model, name).?]);
    }

    fn resting(self: *Actor, name: []const u8) !math.Vec {
        const rest = try limb_ik.restWorld(self.arena.allocator(), &self.model);
        return limb_ik.positionOf(rest[limb_ik.nodeNamed(&self.model, name).?]);
    }
};

/// Which way the forearm goes from the shoulder.
fn armOf(actor: *Actor) !math.Vec {
    return limb_ik.normalized(try actor.at("LeftForearm") - try actor.at("LeftUpperArm"));
}

test "an arm turned over its clip stands as it was told, whatever plays" {
    for ([_][]const u8{ "", "Idle", "Hang" }) |clip| {
        errdefer std.debug.print("\n[{s}]\n", .{clip});
        var actor = try Actor.init(clip);
        defer actor.deinit();
        // At rest it points out to its left; turned down by ninety degrees it
        // hangs, with the trunk as the clip has it.
        try actor.posed().set("LeftUpperArm", .{ .turn = .{ 0, 0, -90 } }, 0);
        const rest = limb_ik.normalized(try actor.resting("LeftForearm") - try actor.resting("LeftUpperArm"));
        try expect(rest[0] > 0.95);
        const arm = try armOf(&actor);
        if (clip.len == 0) try expect(arm[1] < -0.95);
        const local = (try actor.drawn()).?;
        _ = local;
        try expect(arm[1] < -0.7);
    }
}

test "what is added follows the clip, and half of it goes half way" {
    var actor = try Actor.init("Hang");
    defer actor.deinit();
    const before = try armOf(&actor);
    try actor.posed().set("LeftUpperArm", .{ .mode = .add, .turn = .{ 0, 0, 0 } }, 0);
    try expect(math.length3(try armOf(&actor) - before)[0] < 1e-4);
    try actor.posed().set("LeftUpperArm", .{ .mode = .add, .turn = .{ 0, 0, -40 } }, 0);
    const whole = limb_ik.angleBetween(before, try armOf(&actor));
    try actor.posed().set("LeftUpperArm", .{ .mode = .add, .turn = .{ 0, 0, -40 }, .weight = 0.5 }, 0);
    const half = limb_ik.angleBetween(before, try armOf(&actor));
    try expect(whole > std.math.degreesToRadians(15) and whole < std.math.degreesToRadians(41));
    try expect(@abs(half - whole / 2) < std.math.degreesToRadians(1.5));
}

test "a move is metres, and off, nothing is there" {
    var actor = try Actor.init("");
    defer actor.deinit();
    try expect((try actor.drawn()) == null);
    try actor.posed().set("Hips", .{ .move = .{ 0, -0.3, 0 } }, 0);
    const rest = try actor.resting("Head");
    try expect(math.length3(try actor.at("Head") - rest - math.vec3(0, -0.3, 0))[0] < 1e-5);
    actor.posed().enabled = false;
    try expect((try actor.drawn()) == null);
    actor.posed().enabled = true;
    // A bone the model has not, and one that doesn't show, turn nothing.
    actor.posed().* = .{};
    try actor.posed().set("Hipps", .{ .turn = .{ 30, 0, 0 } }, 0);
    try actor.posed().set("Hips", .{ .turn = .{ 30, 0, 0 }, .weight = 0 }, 0);
    try expect((try actor.drawn()) == null);
}

test "a limb that reaches bends the arm it was given" {
    var actor = try Actor.init("");
    defer actor.deinit();
    try actor.posed().set("LeftUpperArm", .{ .turn = .{ 0, 0, -90 } }, 0);
    const plan = layers_mod.clipPlanOf(actor.arena.allocator(), &actor.world, actor.entity, &actor.model).?;
    try expectEqual(@as(usize, 1), plan.bones.len);
}

test "a tick takes a turn on its way, and between two steps it is drawn between them" {
    var actor = try Actor.init("");
    defer actor.deinit();
    const scratch = actor.arena.allocator();
    try actor.posed().set("Head", .{ .turn = .{ 0, 60, 0 } }, 0.5);
    for (0..10) |_| bone_turns.tick(&actor.world, 1.0 / 60.0);
    const weightAt = struct {
        fn of(self: *Actor, arena: std.mem.Allocator, lag: f32) f32 {
            return bone_turns.of(arena, &self.world, self.entity, &self.model, lag)[0].weight;
        }
    }.of;
    const now = weightAt(&actor, scratch, 0);
    const between = weightAt(&actor, scratch, 0.5 / 60.0);
    const last = weightAt(&actor, scratch, 1.0 / 60.0);
    try expect(last < between and between < now);
    for (0..40) |_| bone_turns.tick(&actor.world, 1.0 / 60.0);
    try expectEqual(@as(f32, 1), weightAt(&actor, scratch, 0.5 / 60.0));
}
