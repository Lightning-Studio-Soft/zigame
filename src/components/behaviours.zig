//! **The behaviour phase** — the one call the host makes per frame for the
//! data-only behaviours, and the order inside it (docs/ARCHITECTURE.md → the
//! tick order).
//!
//! ```
//!   beforePhysics (the host runs it before the physics step):
//! bus.beginFrame()      what last frame's reactions and scripts emitted arrives
//! Mover (moving)        → arrived / loop        platforms move, then physics carries their riders
//!   tick (after physics):
//! CharacterBody         → landed / fell         physics already said so…
//! Ragdoll               → ragdoll_fell / ragdoll_settled / ragdoll_up
//! Joint                 → broke
//! PlayerController      → jumped / moved        …the person moves first…
//! Vehicle               (throttle, steering from the input map)
//! Mover (look_at)       → (turns to face)       …then everything else does…
//! SpriteAnimator        → clip_end
//! Timer                 → timer
//! Lifetime              → death
//! Spawner               → spawned               …then things are made…
//! Shooter               → fire
//! Projectile            → hit                   …then things are hurt…
//! Hitbox                → hit
//! Health                (invulnerability windows)
//! Trigger               → enter / stay / exit   …then volumes notice…
//! Checkpoint            → enter
//! Switch                → enter (works Doors)
//! Door                  → opened / closed
//! Collectible           → collect (+ variable)
//! SceneLoader           → scene_loading
//! Music                 (fades)
//! Respawn               → respawn
//! SaveTrigger           → saved / loaded        …the game is written down…
//! FollowCamera                                  …and the camera looks last.
//! reactions.run()       every row on the entity the event is about, in order
//! reap                  what died or was taken is removed, AFTER its rows ran
//! ```
//!
//! A host that never calls `beforePhysics` (a unit test's harness) gets the
//! whole table from `tick`, the movers in their old place after
//! `Vehicle`.
//!
//! The order is a contract, not an accident. Motion comes first so every volume
//! test that follows uses this frame's positions; damage comes before the
//! volumes so a `Switch` in `hit` mode can see the hit that just landed; the
//! camera comes last so it never trails a frame behind what it is watching.
//!
//! Emitting is separated from reaping on purpose: a `death` row that adds to a
//! variable, or a `collect` row that plays a sound, must still find the entity
//! it is about. Everything is deterministic — the components walk the world in
//! entity order and the bus keeps emission order — so two runs of the same game
//! agree on their state digest.
const std = @import("std");
const reactions = @import("reactions.zig");
const character_body_mod = @import("character_body.zig");
const ragdoll_mod = @import("ragdoll.zig");
const joint_mod = @import("joint.zig");
const breakable_mod = @import("breakable.zig");
const player_controller_mod = @import("player_controller.zig");
const vehicle_mod = @import("vehicle.zig");
const mover_mod = @import("mover.zig");
const sprite_animator_mod = @import("sprite_animator.zig");
const timer_mod = @import("timer.zig");
const lifetime_mod = @import("lifetime.zig");
const spawner_mod = @import("spawner.zig");
const shooter_mod = @import("shooter.zig");
const projectile_mod = @import("projectile.zig");
const hitbox_mod = @import("hitbox.zig");
const health_mod = @import("health.zig");
const trigger_mod = @import("trigger.zig");
const checkpoint_mod = @import("checkpoint.zig");
const switch_mod = @import("switch_component.zig");
const door_mod = @import("door.zig");
const collectible_mod = @import("collectible.zig");
const scene_loader_mod = @import("scene_loader.zig");
const music_mod = @import("music.zig");
const save_trigger_mod = @import("save_trigger.zig");
const respawn_mod = @import("respawn.zig");
const follow_camera_mod = @import("follow_camera.zig");
const label_mod = @import("label.zig");

pub const Context = reactions.Context;

/// **The part of the behaviour phase that goes BEFORE physics**: the bus opens
/// for the frame, and every `Mover` that moves something (waypoints,
/// oscillate, rotate) moves it — so the physics step that follows moves a
/// lift's body to where the lift is drawn this frame, and carries what stands
/// on it there. Run after it, a mover's Transform led its own body (and every
/// rider) by one step: a rider hung 3 cm above a lift going down at 2 m/s, or
/// sank as far into one going up (docs/PHYSICS.md -> "Moving platforms").
/// `tick` then skips both. A host that never calls this gets the whole phase
/// from `tick`, as before.
pub fn beforePhysics(ctx: *Context, dt: f32) void {
    ctx.bus.beginFrame();
    mover_mod.tickMotion(ctx, dt);
    ctx.moved_before_physics = true;
}

/// One frame of behaviours: emit, react, reap.
pub fn tick(ctx: *Context, dt: f32) void {
    if (!ctx.moved_before_physics) ctx.bus.beginFrame();
    // Physics has already said what every character is standing on; turning
    // that into `landed` / `fell` comes first, so a row that reacts to a
    // landing sees it in the frame it happened.
    character_body_mod.tick(ctx, dt);
    ragdoll_mod.tick(ctx, dt);
    // …and which joints snapped in the step just taken, and what shattered.
    joint_mod.tick(ctx, dt);
    breakable_mod.tick(ctx, dt);
    // The player moves before anything measures a volume: a `Trigger` must ask
    // who is inside AFTER the person's own input has been acted on.
    player_controller_mod.tick(ctx, dt);
    // A driver is a person too: the car's pedals come from the same input.
    vehicle_mod.tick(ctx, dt);
    if (ctx.moved_before_physics) mover_mod.tickFacing(ctx, dt) else mover_mod.tick(ctx, dt);
    sprite_animator_mod.tick(ctx, dt);
    timer_mod.tick(ctx, dt);
    lifetime_mod.tick(ctx, dt);
    spawner_mod.tick(ctx, dt);
    shooter_mod.tick(ctx, dt);
    projectile_mod.tick(ctx, dt);
    hitbox_mod.tick(ctx, dt);
    health_mod.tick(ctx, dt);
    trigger_mod.tick(ctx, dt);
    checkpoint_mod.tick(ctx, dt);
    switch_mod.tick(ctx, dt);
    door_mod.tick(ctx, dt);
    collectible_mod.tick(ctx, dt);
    scene_loader_mod.tick(ctx, dt);
    music_mod.tick(ctx, dt);
    respawn_mod.tick(ctx, dt);
    // Saving comes last of the volumes: what it writes down is the state the
    // player just left the frame in.
    save_trigger_mod.tick(ctx, dt);
    follow_camera_mod.tick(ctx, dt);
    reactions.run(ctx);
    lifetime_mod.reap(ctx.world);
    collectible_mod.reap(ctx.world);
    projectile_mod.reap(ctx.world);
    health_mod.reap(ctx.world, respawn_mod.Respawn);
}

/// Substitute `{name}` in every bound `Label`. The host runs this AFTER the
/// scripts, so a variable a script wrote this frame is on screen this frame.
pub fn resolveLabels(ctx: *Context) void {
    const table: ?label_mod.Strings = if (ctx.strings) |hook|
        .{ .ctx = hook.ctx, .call = hook.lookup }
    else
        null;
    label_mod.resolveWith(ctx.world, table, ctx.prompts);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("behaviours_tests.zig");
}
