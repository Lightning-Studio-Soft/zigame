//! Tests for `SpriteAnimator`: clips advance, loop, end and restart on a state
//! change.
const std = @import("std");
const sprite_animator_mod = @import("sprite_animator.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");

const SpriteAnimator = sprite_animator_mod.SpriteAnimator;
const Clip = sprite_animator_mod.Clip;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn clip(name: []const u8, first: u16, count: u16, fps: f32, loops: bool) Clip {
    var value = Clip{ .first = first, .count = count, .fps = fps, .loop = loops };
    @memcpy(value.name[0..name.len], name);
    value.name_len = @intCast(name.len);
    return value;
}

fn animated(fixture: *support.Fixture, state: []const u8, clips: []const Clip) !support.Entity {
    const entity = try fixture.spawnAt("Hero", math.vec3(0, 0, 0));
    try fixture.world.setComponent(entity, components.Sprite, .{ .frames = math.vec2(4, 2) });
    var animator = SpriteAnimator{};
    @memcpy(animator.state[0..state.len], state);
    animator.state_len = @intCast(state.len);
    for (clips, 0..) |value, index| animator.clips[index] = value;
    animator.clip_count = @intCast(clips.len);
    try fixture.world.setComponent(entity, SpriteAnimator, animator);
    return entity;
}

fn frameOf(fixture: *support.Fixture, entity: support.Entity) u32 {
    return fixture.world.getComponent(entity, components.Sprite).?.frame;
}

test "a looping clip walks its frames and starts again" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const hero = try animated(&fixture, "walk", &.{clip("walk", 0, 4, 10, true)});

    // The first frame settles on the clip's first cell.
    fixture.run(1);
    try expectEqual(@as(u32, 0), frameOf(&fixture, hero));
    fixture.runSeconds(0.25);
    try expectEqual(@as(u32, 2), frameOf(&fixture, hero));
    // Round the loop and back into the clip: 0.5 s at 10 fps is five cells over
    // four, so it has wrapped and is on the second one again.
    fixture.runSeconds(0.25);
    try expectEqual(@as(u32, 1), frameOf(&fixture, hero));
    try expectEqual(@as(usize, 1), fixture.recorder.count(.clip_end));
}

test "a clip that does not loop stops on its last frame and ends once" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const hero = try animated(&fixture, "die", &.{clip("die", 4, 4, 8, false)});

    fixture.runSeconds(1.0);
    try expectEqual(@as(u32, 7), frameOf(&fixture, hero));
    try expectEqual(@as(usize, 1), fixture.recorder.count(.clip_end));
    fixture.runSeconds(1.0);
    try expectEqual(@as(u32, 7), frameOf(&fixture, hero));
    try expectEqual(@as(usize, 1), fixture.recorder.count(.clip_end));
}

test "writing state restarts at the new clip's first frame" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const hero = try animated(&fixture, "walk", &.{
        clip("walk", 0, 4, 10, true),
        clip("die", 4, 4, 8, false),
    });
    fixture.runSeconds(0.25);
    try expectEqual(@as(u32, 2), frameOf(&fixture, hero));

    const animator = fixture.world.getComponentMut(hero, SpriteAnimator).?;
    @memcpy(animator.state[0..3], "die");
    animator.state_len = 3;
    fixture.run(1);
    try expectEqual(@as(u32, 4), frameOf(&fixture, hero));
}

test "speed scales every clip, and playing off freezes the cell" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const hero = try animated(&fixture, "walk", &.{clip("walk", 0, 8, 10, true)});
    fixture.world.getComponentMut(hero, SpriteAnimator).?.speed = 0.5;
    fixture.runSeconds(0.45);
    try expectEqual(@as(u32, 2), frameOf(&fixture, hero));

    fixture.world.getComponentMut(hero, SpriteAnimator).?.playing = false;
    fixture.runSeconds(1.0);
    try expectEqual(@as(u32, 2), frameOf(&fixture, hero));
}

test "no clips, or a state that names none, changes nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const empty = try animated(&fixture, "walk", &.{});
    const missing = try animated(&fixture, "fly", &.{clip("walk", 3, 4, 10, true)});
    fixture.world.getComponentMut(missing, components.Sprite).?.frame = 1;

    fixture.runSeconds(1.0);
    try expectEqual(@as(u32, 0), frameOf(&fixture, empty));
    try expectEqual(@as(u32, 1), frameOf(&fixture, missing));
    try expectEqual(@as(usize, 0), fixture.recorder.count(.clip_end));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 3), sprite_animator_mod.fields.len);
    try expectEqual(@as(usize, 2), sprite_animator_mod.rows.len);
    for (sprite_animator_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(sprite_animator_mod.meta.field("cursor") == null);
    try expect(sprite_animator_mod.meta.rowTable("clips") != null);
}
