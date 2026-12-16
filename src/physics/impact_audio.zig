//! **Impact audio** (docs/PHYSICS.md → "Impact audio"): a contact whose
//! impulse reaches an `ImpactSound`'s threshold becomes one request to play a
//! clip at the contact point — the clip picked from the pair table of either
//! body (this material meeting that one), else the body's own; the volume
//! rising and the pitch falling with the impulse toward `max_impulse`; and a
//! cooldown per body so a bounce is not two hits.
//!
//! Pure: `decide` reads components and an event and answers a request or
//! nothing; the kit hands the request to whoever has a mixer (the Session's
//! `play_sound` path, a test's recorder).
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const types = @import("types.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const ImpactSound = components.ImpactSound;

/// One sound to play, as the kit hands it on.
pub const Request = struct {
    clip: []const u8,
    volume: f32,
    pitch: f32,
    bus: []const u8,
    /// World space: the contact point.
    position: math.Vec,
    /// The body whose sound it is.
    entity: Entity,
};

/// The quietest a hit that plays at all is, as a share of `volume`.
pub const floor_share: f32 = 0.15;

/// What `event` sounds like, if anything: the request, with the chosen
/// component's `last_played` set to `clock`.
pub fn decide(world: *World, event: types.CollisionEvent, clock: f32) ?Request {
    if (!event.began or event.impulse <= 0) return null;
    const pairs = [2][2]Entity{ .{ event.a, event.b }, .{ event.b, event.a } };
    for (pairs) |pair| {
        if (decideFor(world, pair[0], pair[1], event, clock)) |request| return request;
    }
    return null;
}

fn decideFor(world: *World, listener: Entity, other: Entity, event: types.CollisionEvent, clock: f32) ?Request {
    const sound = world.getComponentMut(listener, ImpactSound) orelse return null;
    if (event.impulse < sound.threshold) return null;
    if (sound.last_played >= 0 and clock - sound.last_played < sound.cooldown) return null;
    const other_material = if (world.getComponent(other, ImpactSound)) |theirs| theirs.getMaterial() else "default";
    var clip = sound.getClip();
    var volume_scale: f32 = 1;
    var pitch_scale: f32 = 1;
    if (sound.pairFor(other_material)) |row| {
        if (row.getClip().len > 0) clip = row.getClip();
        volume_scale = row.volume;
        pitch_scale = row.pitch;
    } else if (world.getComponent(other, ImpactSound)) |theirs| {
        // The other body's table may hold the row for this meeting.
        if (theirs.pairFor(sound.getMaterial())) |row| {
            if (row.getClip().len > 0) clip = row.getClip();
            volume_scale = row.volume;
            pitch_scale = row.pitch;
        }
    }
    if (clip.len == 0) return null;
    const span = @max(sound.max_impulse - sound.threshold, 0.001);
    const ratio = @min(@max((event.impulse - sound.threshold) / span, 0), 1);
    const volume = @min(@max((floor_share + (1 - floor_share) * ratio) * sound.volume * volume_scale, 0), 1);
    const pitch = @max((sound.pitch_high + (sound.pitch_low - sound.pitch_high) * ratio) * pitch_scale, 0.05);
    sound.last_played = clock;
    return .{
        .clip = clip,
        .volume = volume,
        .pitch = pitch,
        .bus = sound.getBus(),
        .position = event.point,
        .entity = listener,
    };
}
