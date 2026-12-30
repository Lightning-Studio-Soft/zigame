//! **Wading, in the Session's step** (docs/RENDERING.md → "Wading", docs/AUDIO.md →
//! "Wading"): the ripples on every water one sees into, and their sounds in the
//! mixer. For the eye and the ear only: nothing here is in the world.
const ops_mod = @import("ops.zig");
const water = @import("../water/water.zig");
const synth = @import("../sound_design/synth.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// Metres from which wading is not heard any more.
const reach: f32 = 35;

/// One step of `dt` seconds, everybody being where they are drawn.
pub fn tick(session: *Session, dt: f32) void {
    session.waters.tick(&session.world, &session.animation_library, session.sceneClock(), dt) catch |err| {
        log.warn("the water was not stirred ({s})", .{@errorName(err)});
        return;
    };
    for (session.waters.sounds()) |*one| play(session, one);
}

fn play(session: *Session, heard: *const water.system.Heard) void {
    const engine = session.audio orelse return;
    const clip = heard.kind.clip();
    const ears = engine.listener_position;
    var far: f32 = 0;
    for ([3]f32{ ears[0], ears[1], ears[2] }, heard.at) |ear, at| far += (ear - at) * (ear - at);
    if (!(far < reach * reach)) return;
    if (!engine.hasMade(clip)) {
        const samples = water.sound.render(session.allocator, heard.kind) catch return;
        defer session.allocator.free(samples);
        if (!engine.addMade(clip, samples, synth.sample_rate)) return;
    }
    // No tick's own: a step that runs again plays none (`tick_ops.zig`), and no
    // script is given its number.
    _ = engine.playOneShot(clip, .{
        .volume = heard.loud,
        .pitch = heard.pitch,
        .position = .{ heard.at[0], heard.at[1], heard.at[2], 0 },
        .min_distance = 1.5,
        .max_distance = reach,
        .attenuation = .linear,
        .by_itself = true,
    });
}

test {
    _ = @import("water_ops_tests.zig");
}
