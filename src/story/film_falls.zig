//! **A film and somebody who falls** (docs/STORY.md → "Somebody who falls"). Whom a
//! time line moves, or gives a clip of their own, is on their feet while it does:
//! whoever lay is up, and no push fells them. Where the file says itself that they
//! fall, with a key of `Ragdoll.state`, they fall from the place it has them at, and
//! from then on their body goes its own way until the file says `animated` again.
//!
//! What a character is held to is asked again in every step and written on their
//! `Ragdoll`, as a layer of `AnimationStates` is: when nobody asks any more they are the
//! game's.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const field_key = @import("field_key.zig");
const plan_mod = @import("timeline_plan.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Ragdoll = components.Ragdoll;
const ragdoll_mod = components.ragdoll_mod;

/// Whether anybody in `world` can fall at all.
pub fn isUsed(world: *const World) bool {
    return world.entitiesWith(Ragdoll).len > 0;
}

/// Whether a track's field is the one that says who falls.
pub fn isWord(place: field_key.Place) bool {
    return place.table == null and place.meta.type_id == components.ragdoll_meta.type_id and std.mem.eql(u8, place.name, "state");
}

/// Since when a track of `Ragdoll.state` has its character fall, lie or get up, or null
/// while it says that they stand, or nothing.
pub fn since(track: *const plan_mod.Track, time: f64) ?f64 {
    var began: ?f64 = null;
    for (track.segments) |*segment| {
        if (segment.on > time) break;
        for (segment.keys, 0..) |*key, index| {
            // The first one holds before its own moment too.
            if (index > 0 and key.at > @min(time, segment.until)) break;
            if (key.value != .text) continue;
            const said = std.meta.stringToEnum(ragdoll_mod.State, key.value.text) orelse continue;
            if (said == .animated) began = null else if (began == null) began = if (index == 0) segment.on else key.at;
        }
    }
    return began;
}

/// `actor` stands for this step, unless the film has said something else of them in it.
pub fn keepUp(world: *World, actor: Entity) void {
    const owner = ragdoll_mod.movedWith(world, actor) orelse return;
    if (world.getComponent(owner, Ragdoll).?.isAsked()) return;
    ragdoll_mod.hold(world, owner, .up);
}

/// Whether the body of `actor`, and not a key of their place, says where they are.
pub fn isOut(world: *const World, actor: Entity) bool {
    if (!isUsed(world)) return false;
    const owner = ragdoll_mod.movedWith(world, actor) orelse return false;
    const ragdoll = world.getComponent(owner, Ragdoll).?;
    return ragdoll.state != .animated or ragdoll.heldAs() == .out;
}

test {
    _ = @import("film_falls_tests.zig");
}
