//! **A clip row, put on a character** (docs/STORY.md → "Clips"): its
//! `Animator`, one of its `AnimationLayers`, or the `SpriteAnimator` of a 2D
//! one, set to where the clip is at a moment of the time line.
//!
//! The clip's clock is worked out, not run: the row says when it began and how
//! fast it goes. It is set one step back, and the animation tick of this same
//! step (docs/ARCHITECTURE.md → "The tick order") brings it to the moment, so
//! everything that tick does besides (feet on the ground, bones that carry
//! things, the end of a clip told once) works as it does in the game, and the
//! character plays on from there when the time line is over.
//!
//! The row before fades out the same way. The first row of a character fades
//! from whatever the game had it doing, which a jump into that short fade can't
//! know: it shows the clip alone.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const file_mod = @import("timeline_file.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Clip = file_mod.Clip;

/// The moment a clip is shown at.
pub const Moment = struct {
    /// The time line's clock.
    time: f64,
    /// How far it went in this step, and how long the step is.
    pace: f32,
    dt: f32,
    /// It did not get here by playing.
    moved: bool = false,
};

/// Show `row` on `actor`; `before` is the row this one fades from, when the
/// time line has one.
pub fn show(world: *World, actor: Entity, row: *const Clip, before: ?*const Clip, moment: Moment) void {
    keepMachineOff(world, actor, row.layer);
    if (row.layer.len > 0) {
        const stack = world.getComponentMut(actor, components.AnimationLayers) orelse return;
        const layer = stack.find(row.layer) orelse return;
        return onLayer(layer, row, before, moment);
    }
    if (world.getComponentMut(actor, components.Animator)) |animator| return onAnimator(animator, row, before, moment);
    // A character whose model is a child of what moves it.
    for (world.getChildren(actor) orelse &.{}) |child| {
        if (world.getComponentMut(child, components.Animator)) |animator| {
            keepMachineOff(world, child, row.layer);
            return onAnimator(animator, row, before, moment);
        }
    }
}

/// Seconds since the row began.
fn sinceOf(row: *const Clip, moment: Moment) f64 {
    return moment.time - row.at;
}

/// Where in the clip a row is, `since` seconds after it began.
fn clockOf(row: *const Clip, since: f64) f32 {
    return @floatCast(row.from + since * row.speed);
}

/// Whether this is the first step that shows the row: the one before stopped
/// short of it. A step that landed on the row has shown it already.
fn isNew(row: *const Clip, moment: Moment) bool {
    return !moment.moved and sinceOf(row, moment) < moment.pace - half_tick;
}

/// Half of the clock's own grain: nearer than this is the same time.
const half_tick: f64 = 0.5 / @import("timeline_eval.zig").ticks_per_second;

fn onAnimator(animator: *components.Animator, row: *const Clip, before: ?*const Clip, moment: Moment) void {
    const since = sinceOf(row, moment);
    const new = isNew(row, moment);
    if (since >= row.fade or (before == null and moment.moved)) {
        animator.from_clip_len = 0;
    } else if (before) |old| {
        animator.from_clip_len = store(&animator.from_clip, old.clip);
        animator.from_time = clockOf(old, moment.time - old.at) - old.speed * moment.dt;
        animator.from_loop = old.loop;
        animator.from_speed = old.speed;
    } else if (new) {
        // Out of what the game had it doing.
        animator.from_clip = animator.clip;
        animator.from_clip_len = animator.clip_len;
        animator.from_time = animator.time;
        animator.from_loop = animator.loop;
        animator.from_speed = animator.speed;
    }
    if (new) animator.finished = false;
    animator.setClip(row.clip);
    animator.speed = row.speed;
    animator.loop = row.loop;
    animator.playing = true;
    animator.time = clockOf(row, since) - row.speed * moment.dt;
    // For as long as the row says; the character's own `fade` stays its own.
    animator.fade_over = 0;
    if (animator.from_clip_len > 0) {
        animator.fade_over = @floatCast(row.fade);
        animator.fade_elapsed = @floatCast(since - moment.dt);
    }
    // It has been seen: no fade of the animator's own begins.
    animator.seen_clip = animator.clip;
    animator.seen_clip_len = animator.clip_len;
}

fn onLayer(layer: *components.AnimationLayer, row: *const Clip, before: ?*const Clip, moment: Moment) void {
    const since = sinceOf(row, moment);
    const new = isNew(row, moment);
    if (since >= row.fade or (before == null and moment.moved)) {
        layer.from_clip = @splat(0);
        layer.from_clip_len = 0;
        layer.from_time = 0;
        layer.from_speed = 1;
        layer.from_loop = true;
        layer.fade_left = 0;
    } else {
        if (before) |old| {
            layer.from_clip = @splat(0);
            layer.from_clip_len = store(&layer.from_clip, old.clip);
            layer.from_time = clockOf(old, moment.time - old.at) - old.speed * moment.dt;
            layer.from_loop = old.loop;
            layer.from_speed = old.speed;
        } else if (new) {
            layer.from_clip = layer.clip;
            layer.from_clip_len = layer.clip_len;
            layer.from_time = layer.time;
            layer.from_loop = layer.loop;
            layer.from_speed = layer.speed;
        }
        // As far along as the row says, in the layer's own measure: its `fade`
        // stays what it is. One that is told never to fade (0) cuts.
        const left: f32 = @floatCast((row.fade - since) / row.fade);
        layer.fade_left = left * layer.fade + moment.dt;
    }
    if (new) layer.finished = false;
    layer.clip = @splat(0);
    layer.clip_len = store(&layer.clip, row.clip);
    layer.speed = row.speed;
    layer.loop = row.loop;
    layer.playing = true;
    layer.started = true;
    layer.time = clockOf(row, since) - row.speed * moment.dt;
    layer.seen_clip = layer.clip;
    layer.seen_clip_len = layer.clip_len;
}

/// Seconds a character takes from one clip to the next in a conversation, when
/// its `Animator` has no `fade` of its own.
const talk_fade: f32 = 0.25;

/// Have `actor` play `clip` from here on, as the game would: what a conversation
/// asks of whoever speaks. Asked every step; one that is on already plays on.
pub fn act(world: *World, actor: Entity, clip: []const u8, loop: bool) void {
    if (world.getComponentMut(actor, components.SpriteAnimator)) |sprite| {
        if (std.mem.eql(u8, sprite.getState(), clip) or clip.len > components.sprite_animator_mod.max_name_len) return;
        sprite.state = @splat(0);
        @memcpy(sprite.state[0..clip.len], clip);
        sprite.state_len = @intCast(clip.len);
        sprite.playing = true;
        return;
    }
    const holder = animatedBy(world, actor) orelse return;
    keepMachineOff(world, holder, "");
    const now = world.getComponent(holder, components.Animator).?;
    if (std.mem.eql(u8, now.getClip(), clip) and now.loop == loop and now.playing) return;
    const animator = world.getComponentMut(holder, components.Animator).?;
    animator.fade_over = if (animator.fade > 0) 0 else talk_fade;
    animator.setClip(clip);
    animator.loop = loop;
    animator.playing = true;
    animator.finished = false;
    animator.time = 0;
}

/// Whether `actor` has played `clip` to its end.
pub fn hasEnded(world: *const World, actor: Entity, clip: []const u8) bool {
    if (world.getComponent(actor, components.SpriteAnimator)) |sprite| return std.mem.eql(u8, sprite.getState(), clip) and sprite.finished;
    const animator = world.getComponent(animatedBy(world, actor) orelse return true, components.Animator).?;
    return std.mem.eql(u8, animator.getClip(), clip) and animator.finished;
}

/// The character itself, or its model when that is a child of what moves it.
pub fn animatedBy(world: *const World, actor: Entity) ?Entity {
    if (world.hasComponent(actor, components.Animator)) return actor;
    for (world.getChildren(actor) orelse &.{}) |child| {
        if (world.hasComponent(child, components.Animator)) return child;
    }
    return null;
}

/// The character's state machine leaves this layer alone for this step
/// (`animation/states.zig`); it takes it up again by itself when nobody asks.
fn keepMachineOff(world: *World, actor: Entity, layer: []const u8) void {
    const states = world.getComponentMut(actor, components.AnimationStates) orelse return;
    const row = states.findLayer(layer) orelse return;
    row.held_steps = 2;
}

/// A 2D character's clip, shown after its own animator has ticked.
pub fn showSprite(world: *World, actor: Entity, row: *const Clip, time: f64) void {
    components.sprite_animator_mod.showAt(world, actor, row.clip, @max(row.from + (time - row.at) * row.speed, 0));
}

fn store(buffer: *[64]u8, text: []const u8) u8 {
    const length = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..length], text[0..length]);
    buffer[length] = 0;
    return @intCast(length);
}

test {
    _ = @import("clip_track_tests.zig");
}
