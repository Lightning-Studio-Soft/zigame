//! Tests for clip rows on characters (`clip_track.zig`).
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const clip_track = @import("clip_track.zig");
const file_mod = @import("timeline_file.zig");
const World = @import("../ecs/world.zig").World;

const dt: f32 = 1.0 / 60.0;

test "a clip is one step behind its moment, so the tick that follows brings it there" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const guard = try world.createEntity();
    try world.setComponent(guard, components.Animator, .{});
    world.getComponentMut(guard, components.Animator).?.setClip("Idle");
    world.getComponentMut(guard, components.Animator).?.time = 4;
    const wave: file_mod.Clip = .{ .at = 2, .entity = "Guard", .clip = "Wave", .fade = 0.5, .speed = 2, .from = 1 };

    // The step that comes to it: out of what the game had it doing.
    clip_track.show(&world, guard, &wave, null, .{ .time = 2, .pace = dt, .dt = dt });
    const animator = world.getComponentMut(guard, components.Animator).?;
    try testing.expectEqualStrings("Wave", animator.getClip());
    try testing.expectEqualStrings("Idle", animator.getFromClip());
    try testing.expectEqual(@as(f32, 4), animator.from_time);
    try testing.expectApproxEqAbs(@as(f32, 1 - 2 * dt), animator.time, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -dt), animator.fade_elapsed, 1e-5);
    // It takes what the row says; the character's own setting is its own.
    try testing.expectEqual(@as(f32, 0.5), animator.fadeSeconds());
    try testing.expectEqual(@as(f32, 0), animator.fade);

    // The step after goes on fading out of that, not out of itself: also when
    // the one before landed on the row.
    clip_track.show(&world, guard, &wave, null, .{ .time = 2 + 1.0 / 60.0, .pace = dt, .dt = dt });
    try testing.expectEqualStrings("Idle", world.getComponent(guard, components.Animator).?.getFromClip());

    // Half a second later the fade is over.
    clip_track.show(&world, guard, &wave, null, .{ .time = 2.5, .pace = dt, .dt = dt });
    try testing.expectEqual(@as(u8, 0), animator.from_clip_len);
    try testing.expectEqual(@as(f32, 0), animator.fadeSeconds());
    try testing.expectApproxEqAbs(@as(f32, 2 - 2 * dt), animator.time, 1e-5);

    // A jump into the fade can't know what the game had it doing.
    world.getComponentMut(guard, components.Animator).?.* = .{};
    clip_track.show(&world, guard, &wave, null, .{ .time = 2.25, .pace = 0, .dt = dt, .moved = true });
    try testing.expectEqual(@as(u8, 0), world.getComponent(guard, components.Animator).?.from_clip_len);
}

test "the row before fades out the same, played or jumped to" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const guard = try world.createEntity();
    var stack: components.AnimationLayers = .{};
    stack.layer_count = 1;
    stack.layers[0].name_len = 4;
    @memcpy(stack.layers[0].name[0..4], "arms");
    try world.setComponent(guard, components.Animator, .{});
    try world.setComponent(guard, components.AnimationLayers, stack);
    const old: file_mod.Clip = .{ .at = 1, .entity = "Guard", .layer = "arms", .clip = "Point", .loop = true };
    const new: file_mod.Clip = .{ .at = 3, .entity = "Guard", .layer = "arms", .clip = "Wave", .fade = 0.4 };
    var results: [2]components.AnimationLayer = undefined;
    for (&results, [_]bool{ false, true }) |*result, moved| {
        clip_track.show(&world, guard, &new, &old, .{ .time = 3.1, .pace = dt, .dt = dt, .moved = moved });
        result.* = world.getComponent(guard, components.AnimationLayers).?.layers[0];
    }
    try testing.expectEqualDeep(results[0], results[1]);
    try testing.expectEqualStrings("Point", results[0].from_clip[0..results[0].from_clip_len]);
    try testing.expectApproxEqAbs(@as(f32, 2.1 - dt), results[0].from_time, 1e-5);
    // A quarter of the way, in the layer's own measure, once the tick has run.
    try testing.expectEqual((components.AnimationLayer{}).fade, results[0].fade);
    try testing.expectApproxEqAbs(0.75 * results[0].fade + dt, results[0].fade_left, 1e-5);
    // The Animator is not the layer's business.
    try testing.expectEqual(@as(u8, 0), world.getComponent(guard, components.Animator).?.clip_len);
}

test "a 2D character shows the cell its clip is on, and goes on from there" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const hero = try world.createEntity();
    var sprites: components.SpriteAnimator = .{};
    sprites.clip_count = 2;
    for ([_][]const u8{ "idle", "run" }, 0..) |name, index| {
        @memcpy(sprites.clips[index].name[0..name.len], name);
        sprites.clips[index].name_len = @intCast(name.len);
    }
    sprites.clips[1].first = 8;
    sprites.clips[1].count = 4;
    sprites.clips[1].fps = 10;
    sprites.clips[1].loop = true;
    try world.setComponent(hero, components.SpriteAnimator, sprites);
    try world.setComponent(hero, components.Sprite, .{});
    const run: file_mod.Clip = .{ .at = 1, .entity = "Hero", .clip = "run" };
    clip_track.showSprite(&world, hero, &run, 1.65);
    try testing.expectEqual(@as(u32, 10), world.getComponent(hero, components.Sprite).?.frame);
    try testing.expectApproxEqAbs(@as(f32, 0.05), world.getComponent(hero, components.SpriteAnimator).?.elapsed, 1e-5);
}
