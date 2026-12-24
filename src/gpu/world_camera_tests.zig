//! **A camera as the picture is taken through it**: what the person who looks has asked of
//! its shake, and for a film (docs/STORY.md → "The
//! picture"): how much of a shot a window of any shape shows, whose look the
//! picture has and what is sharp in it. No GPU: these are functions of a `World`.
const std = @import("std");
const world_camera = @import("world_camera.zig");
const fight_camera = @import("../fighting/camera.zig");
const camera_rig = @import("../story/camera_rig.zig");
const film_lens = @import("../story/film_lens.zig");
const film_stage = @import("../story/film_stage.zig");
const sway = @import("../story/sway.zig");
const euler = @import("../math/euler.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const Settings = @import("../project/rendering_settings.zig").Settings;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Lens = film_lens.Lens;
const PostProcess = components.PostProcess;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

/// The player's camera, and over it the one a time line films with.
const Set = struct {
    world: World,
    player: Entity,
    film: Entity,

    fn init(lens: Lens) !Set {
        var world = World.init(allocator);
        errdefer world.deinit();
        const player = try world.createNamedEntity("Player Camera");
        try world.setComponent(player, components.Transform, .{});
        try world.setComponent(player, components.CameraComponent, .{ .active = true, .fov = 60 });
        const film = try world.createNamedEntity("Film");
        try world.setComponent(film, components.Transform, .{});
        try world.setComponent(film, components.Timeline, .{});
        try world.setComponent(film, components.CameraComponent, .{ .active = true, .priority = 100, .fov = 40 });
        try world.setComponent(film, Lens, lens);
        return .{ .world = world, .player = player, .film = film };
    }

    fn deinit(self: *Set) void {
        self.world.deinit();
    }

    /// Half the width and half the height of what the active camera sees, for
    /// every metre of depth (and all of it, for a flat one).
    fn seen(self: *const Set, aspect: f32) [2]f32 {
        const camera = world_camera.gameCameraAt(&self.world, null);
        const projection = camera.projectionMatrix(aspect);
        return .{ 1 / projection[0][0], 1 / projection[1][1] };
    }
};

test "all of a shot's width is in a window taller than it was made for; a wider one, and the player's own camera, are as ever" {
    var set = try Set.init(.{ .film = 1, .before = 40 });
    defer set.deinit();
    const half: f32 = @tan(math.toRadians(20.0));
    for ([_]f32{ 21.0 / 9.0, 16.0 / 9.0, 4.0 / 3.0 }) |aspect| {
        try expectApprox(half * aspect, set.seen(aspect)[0], 1e-5);
        try expectApprox(half, set.seen(aspect)[1], 1e-5);
    }
    for ([_]f32{ 1, 9.0 / 16.0, 0.3 }) |aspect| {
        try expectApprox(half * 4.0 / 3.0, set.seen(aspect)[0], 1e-5);
        try expectApprox(half * 4.0 / 3.0 / aspect, set.seen(aspect)[1], 1e-4);
    }
    // With bars the picture between them is seen whole, whatever is around it.
    set.world.getComponentMut(set.film, Lens).?.shape = 2.39;
    try expectApprox(half * 2.39, set.seen(16.0 / 9.0)[0], 1e-5);

    // A flat one the same way.
    const camera = set.world.getComponentMut(set.film, components.CameraComponent).?;
    camera.mode = .orthographic;
    camera.ortho_size = 5;
    set.world.getComponentMut(set.film, Lens).?.shape = film_lens.least_shape;
    try expectApprox(@as(f32, 5 * 16.0 / 9.0), set.seen(16.0 / 9.0)[0], 1e-4);
    try expectApprox(@as(f32, 5 * 4.0 / 3.0), set.seen(9.0 / 16.0)[0], 1e-4);

    // The player's camera shows less beside, as it always did, to the bit.
    camera.active = false;
    for ([_]f32{ 16.0 / 9.0, 9.0 / 16.0 }) |aspect| {
        const own = world_camera.gameCameraAt(&set.world, null);
        const plain = math.perspectiveFovRh(math.toRadians(60.0), aspect, own.near, own.far);
        try expectEqual(plain, own.projectionMatrix(aspect));
    }
}

test "on the way from the player's camera to a shot, a tall window's picture grows evenly" {
    var set = try Set.init(.{ .film = 0, .before = 40 });
    defer set.deinit();
    var last = set.seen(9.0 / 16.0)[1];
    try expectApprox(@as(f32, @tan(math.toRadians(20.0))), last, 1e-5);
    for (1..11) |tenth| {
        set.world.getComponentMut(set.film, Lens).?.film = @as(f32, @floatFromInt(tenth)) / 10;
        const now = set.seen(9.0 / 16.0)[1];
        try expectApprox(@as(f32, @tan(math.toRadians(20.0))) * (4.0 / 3.0 / (9.0 / 16.0) - 1) / 10, now - last, 1e-4);
        last = now;
    }
}

test "a film's zoom is drawn between two steps, as its travel is" {
    var set = try Set.init(.{ .film = 1, .before = 50 });
    defer set.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    motion.beginStep(&set.world);
    motion.endStep(&set.world);
    const drawn = world_camera.gameCameraAt(&set.world, motion.presentation(0.25).?);
    try expectApprox(math.toRadians(47.5), drawn.fov_y, 1e-5);
    try expectApprox(math.toRadians(40.0), world_camera.gameCameraAt(&set.world, null).fov_y, 1e-6);
}

test "a film has the look of the game it is in, or of the camera it is seen through, or its own" {
    var set = try Set.init(.{ .film = 1 });
    defer set.deinit();
    const world = &set.world;
    const settings: Settings = .{ .post_process = .{ .exposure = 5 } };
    try expectEqual(@as(f32, 5), world_camera.activePostParamsWithSettings(world, 0, settings).?.exposure);

    var look: PostProcess = .{ .exposure = 2 };
    look.setLut("assets/dusk.png");
    try world.setComponent(set.player, PostProcess, look);
    try expectEqual(@as(f32, 2), world_camera.activePostParamsWithSettings(world, 0, settings).?.exposure);
    try std.testing.expectEqualStrings("assets/dusk.png", world_camera.activeLutPath(world));

    // A shot through a camera of the scene, with a look of its own or without.
    const tower = try world.createNamedEntity("Tower View");
    try world.setComponent(tower, components.CameraComponent, .{ .active = false });
    world.getComponentMut(set.film, Lens).?.look = tower;
    try expectEqual(@as(f32, 2), world_camera.activePostParamsWithSettings(world, 0, settings).?.exposure);
    try world.setComponent(tower, PostProcess, .{ .exposure = 3 });
    try expectEqual(@as(f32, 3), world_camera.activePostParamsWithSettings(world, 0, settings).?.exposure);
    try std.testing.expectEqualStrings("", world_camera.activeLutPath(world));

    try world.setComponent(set.film, PostProcess, .{ .exposure = 4 });
    try expectEqual(@as(f32, 4), world_camera.activePostParamsWithSettings(world, 0, settings).?.exposure);

    // One of the game's own cameras has its own look and no other's.
    world.getComponentMut(set.film, components.CameraComponent).?.active = false;
    world.getComponentMut(tower, components.CameraComponent).?.* = .{ .active = true, .priority = 1 };
    world.removeComponent(tower, PostProcess);
    try expectEqual(@as(f32, 5), world_camera.activePostParamsWithSettings(world, 0, settings).?.exposure);
}

test "a shot's focus blurs what is nearer and further, over whatever look the game has; without one, nothing else changes" {
    var set = try Set.init(.{ .film = 1 });
    defer set.deinit();
    const world = &set.world;
    try expect(world_camera.activePostParamsWithSettings(world, 0, .{}) == null);
    const lens = world.getComponentMut(set.film, Lens).?;
    lens.focus = 4;
    lens.blur = 0.6;
    const bare = world_camera.activePostParamsWithSettings(world, 0, .{}).?;
    try expectEqual(@as(f32, 0.6), bare.depth_of_field);
    try expectEqual(@as(f32, 4), bare.focus_distance);
    try expectApprox(@as(f32, 1.2), bare.focus_range, 1e-6);
    // But for the focus it is the picture without a post pass, which the forward
    // pass maps by the same curve.
    var plain = bare;
    plain.depth_of_field = 0;
    plain.focus_distance = (@as(@TypeOf(bare), .{})).focus_distance;
    plain.focus_range = (@as(@TypeOf(bare), .{})).focus_range;
    try std.testing.expectEqualDeep(@as(@TypeOf(bare), .{}), plain);

    try world.setComponent(set.player, PostProcess, .{ .exposure = 2, .depth_of_field = 1, .focus_distance = 50 });
    const over = world_camera.activePostParamsWithSettings(world, 0, .{}).?;
    try expectEqual(@as(f32, 2), over.exposure);
    try expectEqual(@as(f32, 0.6), over.depth_of_field);
    try expectEqual(@as(f32, 4), over.focus_distance);
    // A shot without a focus of its own leaves the game's.
    world.getComponentMut(set.film, Lens).?.blur = 0;
    try expectEqual(@as(f32, 50), world_camera.activePostParamsWithSettings(world, 0, .{}).?.focus_distance);
    // A number that is none does not reach the shader.
    world.getComponentMut(set.film, Lens).?.* = .{ .film = 1, .blur = 1, .focus = std.math.nan(f32) };
    try expect(std.math.isFinite(world_camera.activePostParamsWithSettings(world, 0, .{}).?.focus_distance));
}

test "a camera shakes the picture as much as the person who looks wants" {
    var world = World.init(allocator);
    defer world.deinit();
    const camera = try world.createEntity();
    try world.setComponent(camera, Transform, .{ .position = .{ 1, 2, 3, 1 } });
    var shaking: components.CameraComponent = .{};
    shaking.triggerShake(0.4, 1);
    shaking.tickShake(0.05);
    try world.setComponent(camera, components.CameraComponent, shaking);
    const offset = shaking.shakeOffset();
    try expect(@abs(offset[0]) > 0.05);

    const whole = world_camera.gameCamera(&world);
    try expectEqual(@as(f32, 1 + offset[0]), whole.pos[0]);
    world.viewer.shake = 0.5;
    const half = world_camera.gameCamera(&world);
    try expectApprox(1 + offset[0] / 2, half.pos[0], 1e-6);
    try expectApprox(2 + offset[1] / 2, half.pos[1], 1e-6);
    world.viewer.shake = 0;
    const still = world_camera.gameCamera(&world);
    try expectEqual(@as(f32, 1), still.pos[0]);
    try expectEqual(@as(f32, 2), still.pos[1]);
    // The game's own camera is as it was.
    try expectEqual(@as(f32, 0.4), world.getComponent(camera, components.CameraComponent).?.shake_intensity);
}

test "a film shakes the picture as much as the person who looks wants, in the frames between two steps too" {
    try expectCalm(.{
        .{ .shift = .{ 0.06, -0.04, 0.02 }, .turn = .{ 2, -1, 1 } },
        .{ .shift = .{ -0.05, 0.06, 0 }, .turn = .{ -1.5, 2, -2 } },
    });
    // So hard a blow that the camera is drawn where the step left it, not on the way there.
    try expectCalm(.{
        .{ .shift = .{ 0.3, -0.2, 0.1 }, .turn = .{ 2, -1, 1 } },
        .{ .shift = .{ -0.25, 0.3, 0 }, .turn = .{ -1.5, 2, -2 } },
    });
}

/// One step of a film from the first of `sways` to the second: who wants no shake sees a
/// camera that stands still.
fn expectCalm(sways: [2]sway.Sway) !void {
    var set = try Set.init(.{});
    defer set.deinit();
    const world = &set.world;
    const still: camera_rig.View = .{ .position = .{ 3, 1.7, 5 }, .rotation = euler.quatFromDegrees(.{ -10, 25, 0 }) };
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    try film_stage.take(world, set.film, camera_rig.swayed(still, sways[0]), 100, .cuts);
    motion.beginStep(world);
    try film_stage.take(world, set.film, camera_rig.swayed(still, sways[1]), 100, .goes_on);
    motion.endStep(world);

    const calm = world_camera.EntityCamera.fromTransform(.{
        .position = .{ still.position[0], still.position[1], still.position[2], 1 },
        .rotation = still.rotation,
    }, .{});
    const whole = world_camera.gameCamera(world);
    try expect(@abs(whole.pos[0] - calm.pos[0]) > 0.04);
    world.viewer.shake = 0;
    for ([_]?smooth_motion.Presentation{ null, motion.presentation(0.25), motion.presentation(0.75) }) |between| {
        const seen = world_camera.gameCameraAt(world, between);
        inline for (0..3) |axis| {
            try expectApprox(calm.pos[axis], seen.pos[axis], 1e-4);
            try expectApprox(calm.forward[axis], seen.forward[axis], 1e-3);
        }
    }
    world.viewer.shake = 0.5;
    const half = world_camera.gameCamera(world);
    try expectApprox((whole.pos[0] + calm.pos[0]) / 2, half.pos[0], 1e-5);
    // The game's own camera is as it was: that is what a replay compares.
    try expectEqual(whole.pos[0], world.getComponent(set.film, Transform).?.position[0]);
}

test "a hit in a fight shakes the picture as much as the person who looks wants" {
    var world = World.init(allocator);
    defer world.deinit();
    var fighters: [2]Entity = undefined;
    for (&fighters, [2]f32{ -0.6, 0.6 }) |*entity, across| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Transform, .{ .position = .{ across, 0, 0, 1 } });
        try world.setComponent(entity.*, components.Fighter, .{});
    }
    const stage = try world.createEntity();
    try world.setComponent(stage, Transform, .{});
    try world.setComponent(stage, components.FightStage, .{ .fighter_a = fighters[0], .fighter_b = fighters[1] });
    const camera = try world.createEntity();
    try world.setComponent(camera, Transform, .{});
    try world.setComponent(camera, components.CameraComponent, .{});
    try world.setComponent(camera, components.FightCamera, .{ .stage = stage, .shake = 0.02 });
    fight_camera.tick(&world, 1.0 / 60.0);
    const before = world_camera.gameCamera(&world);
    // The hit: twelve frames of hit-stop.
    world.getComponentMut(stage, components.FightStage).?.shake = 12;
    fight_camera.tick(&world, 1.0 / 60.0);
    const hit = world.getComponent(camera, Transform).?.*;
    const whole = world_camera.gameCamera(&world);
    try expectEqual(hit.position[0], whole.pos[0]);
    try expect(@abs(whole.pos[0] - before.pos[0]) > 0.1);

    world.viewer.shake = 0;
    const still = world_camera.gameCamera(&world);
    inline for (0..3) |axis| {
        try expectApprox(before.pos[axis], still.pos[axis], 1e-6);
        try expectApprox(before.forward[axis], still.forward[axis], 1e-6);
    }
    world.viewer.shake = 0.25;
    const quarter = world_camera.gameCamera(&world);
    try expectApprox(before.pos[0] + (whole.pos[0] - before.pos[0]) / 4, quarter.pos[0], 1e-5);
    // What the replay and the other machine have is the shaken one.
    try expectEqual(hit.position[0], world.getComponent(camera, Transform).?.position[0]);
}
