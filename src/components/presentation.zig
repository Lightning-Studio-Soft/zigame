//! The presentation tick (docs/RENDERING.md → "Presentation"): the two pieces
//! of stylized state the engine ADVANCES each frame — a `HitFlash` fading and
//! a `PostProcess`'s impact frames counting down. Everything else in the look
//! is authored data the renderer reads as it is.
//!
//! Runs in `Session.tickSystems` with the behaviours, before the scripts, so a
//! flash a script sets this frame shows this frame and is a little dimmer
//! next frame. Pure, core tier, no allocation.
const components = @import("mod.zig");
const World = @import("../ecs/world.zig").World;

/// One frame of the presentation state: every `HitFlash` decays by `dt`, every
/// `PostProcess` with impact frames left loses one.
pub fn tick(world: *World, dt: f32) void {
    for (world.entitiesWith(components.HitFlash)) |entity| {
        const flash = world.getComponentMut(entity, components.HitFlash) orelse continue;
        flash.tick(dt);
    }
    for (world.entitiesWith(components.PostProcess)) |entity| {
        // Read first: a `getComponentMut` bumps the world's write revision,
        // and a scene with no impact running should cost the renderer no
        // matrix recompute (docs/RENDERING.md → "Hierarchy").
        const post = world.getComponent(entity, components.PostProcess) orelse continue;
        if (post.impact_frames <= 0) continue;
        const mutable = world.getComponentMut(entity, components.PostProcess) orelse continue;
        mutable.impact_frames -= 1;
    }
    for (world.entitiesWith(components.CameraComponent)) |entity| {
        const cam = world.getComponent(entity, components.CameraComponent) orelse continue;
        if (!(cam.shake_duration > 0)) continue;
        const mutable = world.getComponentMut(entity, components.CameraComponent) orelse continue;
        mutable.tickShake(dt);
    }
}

test {
    _ = @import("presentation_tests.zig");
}
