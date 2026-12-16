const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const fighter_mod = @import("../components/fighter.zig");
const stage_mod = @import("../components/fight_stage.zig");
const camera_mod = @import("../components/fight_camera.zig");
const camera = @import("camera.zig");

const World = world_mod.World;

/// A stage, two fighters at `a` and `b` (x, metres) and a camera on the stage.
const Shot = struct {
    world: World,
    stage: world_mod.Entity,
    fighters: [2]world_mod.Entity,
    camera: world_mod.Entity,

    fn init(a: f32, b: f32) !Shot {
        var world = World.init(std.testing.allocator);
        errdefer world.deinit();
        var fighters: [2]world_mod.Entity = undefined;
        for (&fighters, [2]f32{ a, b }, 0..) |*entity, x, index| {
            entity.* = try world.createEntity();
            try world.setComponent(entity.*, Transform, .{ .position = .{ x, 0.5, -2, 0 } });
            var fighter: fighter_mod.Fighter = .{};
            fighter.state.facing = if (index == 0) .right else .left;
            try world.setComponent(entity.*, fighter_mod.Fighter, fighter);
        }
        const stage = try world.createEntity();
        try world.setComponent(stage, Transform, .{ .position = .{ 0, 0.5, -2, 0 } });
        try world.setComponent(stage, stage_mod.FightStage, .{ .fighter_a = fighters[0], .fighter_b = fighters[1] });
        const viewer = try world.createEntity();
        try world.setComponent(viewer, Transform, .{});
        try world.setComponent(viewer, camera_mod.FightCamera, .{ .stage = stage, .follow = 6 });
        return .{ .world = world, .stage = stage, .fighters = fighters, .camera = viewer };
    }

    fn deinit(self: *Shot) void {
        self.world.deinit();
    }

    fn tick(self: *Shot) void {
        camera.tick(&self.world, 1.0 / 60.0);
    }

    fn eye(self: *Shot) Transform {
        return self.world.getComponent(self.camera, Transform).?.*;
    }

    fn stageMut(self: *Shot) *stage_mod.FightStage {
        return self.world.getComponentMut(self.stage, stage_mod.FightStage).?;
    }
};

fn forwardOf(rotation: math.Quat) math.Vec {
    return math.rotate(rotation, math.Vec{ 0, 0, -1, 0 });
}

test "the look rotation turns the camera's forward onto the direction, keeping up up" {
    const directions = [_]math.Vec{ .{ 0, 0, -1, 0 }, .{ 0, -0.3, -3.2, 0 }, .{ 1, 0, 0, 0 }, .{ -2, 1, 0.5, 0 }, .{ 0.2, 0.1, 4, 0 } };
    for (directions) |direction| {
        const rotation = camera.lookRotation(direction);
        const forward = forwardOf(rotation);
        const unit = math.normalize3(direction);
        inline for (0..3) |axis| try std.testing.expectApproxEqAbs(unit[axis], forward[axis], 1e-5);
        // The camera's right stays level: no roll.
        const right = math.rotate(rotation, math.Vec{ 1, 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f32, 0), right[1], 1e-5);
    }
}

test "the camera frames the midpoint from in front of the plane and looks at the fighters" {
    var shot = try Shot.init(-0.6, 0.6);
    defer shot.deinit();
    shot.tick();
    const eye = shot.eye();
    try std.testing.expectApproxEqAbs(@as(f32, 0), eye.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 + 1.3), eye.position[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2 + 3.2), eye.position[2], 1e-5);
    const forward = forwardOf(eye.rotation);
    try std.testing.expect(forward[2] < -0.9);
    try std.testing.expect(forward[1] < 0);
}

test "it pulls back as the fighters separate, up to its farthest" {
    var near = try Shot.init(-0.6, 0.6);
    defer near.deinit();
    near.tick();
    var far = try Shot.init(-2.5, 2.5);
    defer far.deinit();
    far.tick();
    try std.testing.expect(far.eye().position[2] > near.eye().position[2]);
    var very = try Shot.init(-20, 20);
    defer very.deinit();
    very.tick();
    try std.testing.expectApproxEqAbs(@as(f32, -2 + 6.5), very.eye().position[2], 1e-5);
}

test "after the first frame it follows smoothly, not in one jump" {
    var shot = try Shot.init(-0.6, 0.6);
    defer shot.deinit();
    shot.tick();
    for (shot.fighters) |entity| shot.world.getComponentMut(entity, Transform).?.position[0] += 2;
    shot.tick();
    const x = shot.eye().position[0];
    try std.testing.expect(x > 0 and x < 2);
    for (0..120) |_| shot.tick();
    try std.testing.expectApproxEqAbs(@as(f32, 2), shot.eye().position[0], 1e-3);
}

test "a hit's hit-stop shakes it, and the shake dies away with it" {
    var shot = try Shot.init(-0.6, 0.6);
    defer shot.deinit();
    shot.tick();
    const still = shot.eye().position;
    shot.stageMut().shake = 12;
    shot.tick();
    const shaken = shot.eye().position;
    try std.testing.expect(@abs(shaken[0] - still[0]) > 0.001 or @abs(shaken[1] - still[1]) > 0.001);
    shot.stageMut().shake = 0;
    shot.tick();
    try std.testing.expectApproxEqAbs(still[0], shot.eye().position[0], 1e-5);
    try std.testing.expectApproxEqAbs(still[1], shot.eye().position[1], 1e-5);
}

test "a super cuts to a close shot of its fighter, and cuts back when it is over" {
    var shot = try Shot.init(-0.6, 0.6);
    defer shot.deinit();
    shot.tick();
    const wide = shot.eye().position;
    shot.stageMut().cinematic_side = 2;
    shot.stageMut().cinematic_frames = 20;
    shot.tick();
    const close = shot.eye().position;
    // Fighter B stands at 0.6 facing left: the shot is 1.1 m in front of it (x 0.6 - 1.1).
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), close[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 + 1.3), close[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2 + 1.6), close[2], 1e-5);
    shot.stageMut().cinematic_side = 0;
    shot.stageMut().cinematic_frames = 0;
    shot.tick();
    inline for (0..3) |axis| try std.testing.expectApproxEqAbs(wide[axis], shot.eye().position[axis], 1e-5);
    // Switched off, a super does not move it.
    shot.world.getComponentMut(shot.camera, camera_mod.FightCamera).?.cinematic = false;
    shot.stageMut().cinematic_side = 1;
    shot.stageMut().cinematic_frames = 20;
    shot.tick();
    inline for (0..3) |axis| try std.testing.expectApproxEqAbs(wide[axis], shot.eye().position[axis], 1e-5);
}
