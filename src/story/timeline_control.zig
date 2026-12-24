//! **Playing, stopping and skipping a time line from the game** (docs/STORY.md →
//! "Playing one"): what a reaction row, a script, a conversation and the
//! engine's own doors all call, so they mean the same. Each only writes the
//! `Timeline`; the runner does the rest in the next step.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const file_mod = @import("timeline_file.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Timeline = components.Timeline;

const by_name = @import("by_name.zig").ByName(Timeline, file_mod);
pub const Error = @import("by_name.zig").Error;
pub const pathOf = by_name.pathOf;
pub const find = by_name.find;
pub const findOrMake = by_name.findOrMake;
pub const stemOf = by_name.stemOf;

/// What a caller may set when it starts one; what is left out stays as it is.
pub const Play = struct {
    /// Seconds into it to start from.
    from: ?f64 = null,
    speed: ?f32 = null,
    loop: ?bool = null,
    hold: ?bool = null,
};

/// Play it: from the start, or on from where it was paused. One that plays
/// already plays on, unless `from` says where.
pub fn play(world: *World, entity: Entity, options: Play) void {
    const line = world.getComponentMut(entity, Timeline) orelse return;
    if (options.speed) |speed| line.speed = speed;
    if (options.loop) |loop| line.loop = loop;
    if (options.hold) |hold| line.hold = hold;
    // Backwards it starts at its end: the runner cuts the longest there is to it.
    if (!line.isOn()) line.restart(file_mod.max_length);
    if (options.from) |seconds| line.seek(seconds);
    line.state = .playing;
}

pub fn pause(world: *World, entity: Entity) void {
    const line = world.getComponentMut(entity, Timeline) orelse return;
    if (line.state == .playing) line.state = .paused;
}

/// On again after `pause`; one that is not paused stays as it is.
pub fn goOn(world: *World, entity: Entity) void {
    const line = world.getComponentMut(entity, Timeline) orelse return;
    if (line.state == .paused) line.state = .playing;
}

/// Take it off: its camera, screens, sounds and actors go, and the rest stays
/// where it is.
pub fn stop(world: *World, entity: Entity) void {
    const line = world.getComponentMut(entity, Timeline) orelse return;
    line.state = .stopped;
}

/// Play the rest unseen, or jump to the end, as `Timeline.skip` says. The game
/// may skip one its players can't.
pub fn skip(world: *World, entity: Entity) void {
    const line = world.getComponentMut(entity, Timeline) orelse return;
    if (!line.isOn()) return;
    line.state = .playing;
    line.skipping = true;
}

/// Put its clock at `seconds`.
pub fn seek(world: *World, entity: Entity, seconds: f64) void {
    const line = world.getComponentMut(entity, Timeline) orelse return;
    line.seek(seconds);
}

/// The file of time line number `index` among those that play of their own accord: the
/// ones a scene, or a prefab, has on from the start.
pub fn playing(world: *const World, index: usize) ?[]const u8 {
    var left = index;
    for (world.entitiesWith(Timeline)) |entity| {
        const line = world.getComponent(entity, Timeline) orelse continue;
        if (line.state != .playing or line.getFile().len == 0) continue;
        if (left == 0) return line.getFile();
        left -= 1;
    }
    return null;
}

test {
    _ = @import("timeline_control_tests.zig");
}
