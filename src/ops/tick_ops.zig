//! **The frame** (docs/ARCHITECTURE.md): `tick` and `advance`, the systems
//! in their order with each one's lap of the timings, the guards, the scene
//! a frame asks for, and what a window host draws between two fixed steps
//! (docs/RENDERING.md -> "Smooth motion"). `Session` keeps them as methods.
const std = @import("std");
const ops_mod = @import("ops.zig");
const solid_models = @import("solid_models.zig");
const time_controls = @import("time_controls.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const action_ops = @import("action_ops.zig");
const scene_ops = @import("scene_ops.zig");
const native_ops = @import("native_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const nav_ops = @import("nav_ops.zig");
const environment_atmosphere = @import("../environment/atmosphere.zig");
const environment_weather = @import("../environment/weather.zig");
const environment_daylight = @import("../environment/daylight.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const net_ops = @import("net_ops.zig");
const physics = @import("../physics/physics.zig");
const animation = @import("../animation/animation.zig");
const reactions_mod = @import("../components/reactions.zig");
const particles = @import("../particles/particles.zig");
const fighting = @import("../fighting/fighting.zig");
const crowd_ops = @import("crowd_ops.zig");
const cloth_ops = @import("cloth_ops.zig");
const water_ops = @import("water_ops.zig");
const effect_ops = @import("effect_ops.zig");
const cue_ops = @import("cue_ops.zig");
const harness = @import("../harness/harness.zig");
const events_mod = harness.events;
const bench_mod = harness.bench;
const guards_mod = harness.guards;
const perf_ops = @import("perf_ops.zig");
const frame_history_ops = @import("frame_history_ops.zig");
const net_live = @import("../net/live.zig");
const bench_ops = @import("bench_ops.zig");
const spawner_ops = @import("spawner_ops.zig");
const audio_ops = @import("audio_ops.zig");
const input_ops = @import("input_ops.zig");
const controller_ops = @import("controller_ops.zig");
const device_ops = @import("device_ops.zig");
const pad_ops = @import("pad_ops.zig");
const player_ops = @import("player_ops.zig");
const join_ops = @import("join_ops.zig");
const lost_pad_ops = @import("lost_pad_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const save_ops = @import("save_ops.zig");
const screen_ops = @import("screen_ops.zig");
const typing_ops = @import("typing_ops.zig");
const transform_ops = @import("transform_ops.zig");
const script_ops = @import("script_ops.zig");
const quest_ops = @import("quest_ops.zig");
const film_ops = @import("film_ops.zig");
const story_ops = @import("story_ops.zig");
const talk_ops = @import("talk_ops.zig");
const input_map = @import("../runtime/input_map.zig");
const ui = @import("../ui/mod.zig");
const log = @import("../util/log.zig").scoped(.ops);
const SceneLoaderFade = components.scene_loader_mod.Fade;

const replay_watch = @import("replay_watch.zig");

const Session = ops_mod.Session;

/// Advance the world by `dt` seconds if playing (the per-frame systems).
/// A stopped or paused session still syncs audio: a sound the inspector or
/// an MCP edit just added should be audible without pressing Play, and a
/// clip removed while paused should stop.
pub fn tick(self: *Session, dt: f32) void {
    if (self.watching != null) {
        // A scene load ends a play without Stop.
        if (self.play_state == .stopped) replay_watch.end(self);
        if (self.play_state == .playing and !replay_watch.feed(self)) return;
    }
    if (self.play_state != .playing) {
        if (self.audio) |sound| {
            sound.occluder = audio_ops.audioOccluder(self);
            sound.update(&self.world, dt);
        }
        self.resolveBindings();
        // The crowds follow the stopped scene too: their starting units
        // are in the preview before Play, and a drawer edit remakes them.
        crowd_ops.sync(self);
        cloth_ops.syncStopped(self);
        effect_ops.syncStopped(self, self.play_state == .stopped);
        return;
    }
    tickSystems(self, dt);
}

/// **A host's frame, in one call** (docs/TESTING.md -> "Determinism" and
/// "Time controls"): fold `real_seconds` of wall time into the steps owed
/// and run the whole `fixed_dt` steps that makes. While playing,
/// `time_scale` decides how many steps a real second holds — 0.25 runs a
/// quarter of them, 4 four times as many — and never how long one is, so
/// every speed reaches the same digest after the same frames. Stopped,
/// paused or behind a screen that pauses the world it ticks at real time
/// (`stepScale`: the audio preview, the bindings and a pause menu still
/// run). When play ends mid-frame — `pause_on_error` tripped, a quit, a
/// scene load — the steps still owed are dropped, so the game stops on
/// the frame that stopped it. Answers the steps it ran.
pub fn advance(self: *Session, real_seconds: f64) u32 {
    typing_ops.typeLater(self);
    // A networked game runs at the peers' pace, never this clock's alone.
    if (self.net_live) |live| {
        const ran = live.advance(self, real_seconds);
        // A leave the match's own tick asked for, now nothing of it is on
        // the stack (`net_ops.leave`).
        if (live.leave_requested) net_ops.leave(self);
        if (!net_ops.holdsWorld(self)) {
            self.steps_owed = 0;
            return ran;
        }
        // It does not run, so there is no peers' pace: the menus go on at
        // this clock's, and on this machine's keys once it is over.
        if (live.stopped) self.useLocalInput();
    }
    if (self.play_state == .playing and self.renderer != null) {
        // The picture goes on while what is solid is read, and the game begins with all of it.
        solid_models.prepare(self);
        if (solid_models.isComing(self)) return 0;
    }
    self.steps_owed += time_controls.stepsFor(real_seconds, stepScale(self));
    var steps: u32 = 0;
    while (self.steps_owed >= 1.0 - Session.step_epsilon) {
        self.steps_owed -= 1.0;
        steps += 1;
        const was_playing = self.play_state == .playing;
        tick(self, Session.fixed_dt);
        if (was_playing and self.play_state != .playing) {
            self.steps_owed = 0;
            break;
        }
    }
    if (self.steps_owed < 0) self.steps_owed = 0;
    // What is left of a skipped time line, as much as fits in this frame.
    return steps + story_ops.playSkipped(self, null);
}

/// The steps `advance` runs for `real_seconds`, when nothing ends play among them: a host asks
/// before it reads the input they share (`input_map.Look`).
pub fn stepsDue(self: *const Session, real_seconds: f64) u32 {
    const owed = self.steps_owed + time_controls.stepsFor(real_seconds, stepScale(self));
    return @intFromFloat(@max(0, @floor(owed + Session.step_epsilon)));
}

/// **How many steps a real second holds, over sixty**: `time_scale` while
/// the game plays, and 1 stopped, paused — or behind a screen that pauses
/// the world: nothing the scale slows is moving then, and the menu answers
/// at the person's speed (docs/TESTING.md -> "Time controls"). The scale
/// itself is kept, and is back the frame the screen goes. A player's own game
/// speed (docs/CONTROLS.md -> "The options") is a share of it. What `advance`
/// folds a host's frame by.
pub fn stepScale(self: *const Session) f32 {
    if (self.play_state != .playing or worldWaits(self)) return 1;
    return self.time_scale * self.players.speed;
}

/// `stepScale` in a game's own window (`zigame run`, a packaged game), and what
/// its pacing line expects. A game of 1.0.0 goes at one speed there whatever its
/// scripts ask for, as it did, until its maker turns `slow_motion_in_window` on
/// (docs/PROJECT_FORMAT.md -> "Behaviour").
pub fn windowScale(self: *const Session) f32 {
    if (self.window_has_scale) return stepScale(self);
    return if (self.play_state != .playing or worldWaits(self)) 1 else self.players.speed;
}

/// Whether the world of a game that plays stands still, and only its menus
/// go on: a screen pauses it, or the match it opened does not run.
pub fn worldWaits(self: *const Session) bool {
    return screen_ops.stopsWorld(self) or net_ops.holdsWorld(self);
}

/// **How a window host's frame draws the world** (docs/RENDERING.md ->
/// "Smooth motion"): between the last two fixed steps, `alpha` of the way
/// into the next one (the steps owed: `steps_owed`, or the host's own
/// accumulator over `fixed_dt`). Null — the world exactly as the last
/// step left it — unless the host turned `present_smoothly` on, the game
/// is playing (a paused game is drawn where it stopped) and no live
/// network match drives the ticks. A value for one render: the renderer
/// draws through it (`WorldRenderer.presentation`) and so does the
/// camera (`world_renderer.gameCameraAt`).
pub fn presentationAt(self: *const Session, alpha: f64) ?smooth_motion.Presentation {
    if (!self.present_smoothly or self.play_state != .playing or self.net_live != null) return null;
    return self.motion.presentation(@floatCast(alpha));
}

/// `presentationAt` the steps this session owes (`advance`'s own
/// accumulator): what the editor's preview draws.
pub fn presentation(self: *const Session) ?smooth_motion.Presentation {
    return presentationAt(self, self.steps_owed);
}

/// **The scene's clock**, which its waves and its tide, its clouds and what a shader
/// moves by itself are drawn, felt and heard by: `elapsed`, or on a client of a
/// state-sync match the host's (`net/scene_clock.zig`).
pub fn sceneClock(self: *const Session) f32 {
    return self.elapsed + self.clock_ahead;
}

/// **The scene clock a host's frame shows** — `render`'s `time`, which
/// shader animation and the occluder fade's easing read: `sceneClock`, or
/// the point between the last two steps `shown` draws, so water and a
/// material's own motion move as evenly as the bodies do.
pub fn shownElapsed(self: *const Session, shown: ?smooth_motion.Presentation) f32 {
    const view = shown orelse return sceneClock(self);
    return @max(sceneClock(self) - (1 - view.alpha) * Session.fixed_dt, 0);
}

/// **The simulated time a host's frame shows**, in nanoseconds since Play:
/// the end of the last step, or `presentation`'s point between the last
/// two. Null while nothing plays. What a window host notes for its pacing
/// line (`harness/pacing.zig`).
pub fn shownNanoseconds(self: *const Session, shown: ?smooth_motion.Presentation) ?u64 {
    if (self.play_state != .playing or self.frame == 0) return null;
    const steps: f64 = @floatFromInt(self.frame);
    const at = if (shown) |view| steps - 1 + view.alpha else steps;
    return @intFromFloat(@max(at, 0) * @as(f64, @floatFromInt(harness.pacing.step_ns)));
}

/// One frame of simulation, in the order docs/PHYSICS.md documents:
///
///   1. `physics.sync` — the ECS is the truth, so component edits from the
///      last frame (a script's, the inspector's, an MCP `set_component`)
///      reach the bodies before anything is solved.
///   2. `physics.step` — the solver runs.
///   3. `physics.writeBack` — simulated positions land on `Transform`.
///   4. collision events go onto the script bus, so a contact and the
///      reaction to it happen in the same frame.
///   5. scripts `on_update` — game logic reads Transforms that are already
///      current for this frame, and whatever it writes (a velocity, an
///      impulse) is picked up by step 1 of the next one.
///   6. `animation.tickWith`: first each `AnimationStates` machine's step
///      (which clip next), then every playing `Animator.time`,
///      its cross-fade, its `BlendTree`'s cycle and its `AnimationLayers`
///      (docs/RENDERING.md → "Animation") through the session's model library; it has to land
///      before the renderer reads the world this frame (the renderer runs
///      outside `tick` entirely, so "before" is automatic here).
///   7. `particles.tickWith`, the same shape as `animation.tick`
///      (docs/RENDERING.md → "Particles"): after scripts, so a
///      `zigame.particles.burst` call from this frame's `on_update` is
///      already reflected when the renderer reads the world — and after
///      physics, so `collision: physics` casts against this step's bodies.
///      Then the effects (docs/EFFECTS.md), whose particles nobody moves here.
///   8. `Spinner`, so a data-only animation always wins over physics for
///      the entity it is on.
///   9. audio last of all: every `Transform` this frame is final by then,
///      so a spatial sound is positioned where its entity actually ended
///      up, and a sound a script asked for in step 5 is in this frame's
///      mix rather than the next one's.
pub fn tickSystems(self: *Session, dt: f32) void {
    // The step's time is all of it: from here, where the motion record
    // copies the world, to after it copies it again (a window host's 100,000
    // sprites, twice a step, went untimed until 2026-12-08).
    var frame_clock = bench_mod.Stopwatch.startOn(self.perfClock());
    const waited_before = frame_history_ops.waited(self);
    // Where everything stands as the step begins, for a window host that
    // draws between steps (docs/RENDERING.md -> "Smooth motion"). Read
    // only: nothing in the step below sees it.
    if (self.present_smoothly) self.motion.beginStep(&self.world);
    self.cloths.again = self.resimulating;
    effect_ops.enter(self);
    // 0. Injected input first, so a press queued by `inject_input`, a test
    //    or a replay is down for the whole of the frame it was meant for
    //    (docs/TESTING.md: "input lands on the next stepped frame").
    //    A networked tick takes its frames instead (docs/NETWORKING.md).
    //    A map of many actions lends each snapshot rows first.
    input_ops.lendRows(self);
    if (self.input_source == .network) {
        input_ops.applyNetworkInputs(self);
    } else {
        // Every player slot takes the same steps on its own snapshot
        // (docs/NETWORKING.md -> "Players"); slot 1's is the scripts' own.
        var slot: u8 = 1;
        while (slot <= harness.input.max_players) : (slot += 1) input_ops.applyLocalInput(self, slot);
    }
    device_ops.tick(self);
    player_ops.showAs(self);
    pad_ops.tick(self);
    lost_pad_ops.tick(self);
    // A film takes the players' actions, and reads who holds its skip button.
    story_ops.takeInput(self, dt);
    controller_ops.tick(self);
    join_ops.tick(self);
    self.timings.beginFrame(self.frame, &frame_clock);
    self.parts.beginStep(self.perf.stepsOfFrame() != 0);
    const timing = perf_ops.partTiming(self);
    var clock = bench_mod.Stopwatch.startOn(self.perfClock());
    // The allocation window is the systems' window: what they did, and
    // nothing an op, the editor or the renderer did between two frames
    // (docs/TESTING.md → "What is counted").
    const allocations_before = self.counting.count;
    const script_blocks_before = if (self.scripts) |scripts| scripts.limiter.blocks else 0;

    // **The UI goes first.** A menu shown by the key pressed THIS frame
    // freezes the world in the same frame — otherwise the pause screen
    // comes up and the player still takes one more step behind it — and a
    // button pressed this frame is not also a jump (docs/UI.md). Lapped
    // from the ONE stopwatch like every system: timed on a clock of its
    // own, the UI's slice was counted a second time inside physics's lap.
    screen_ops.tickScreens(self);
    lapSystem(self, .ui, &clock);
    // …so whether the world is frozen is decided after it, not before.
    const world_frozen = worldWaits(self);
    // The movers that move things go before physics, so the step carries
    // what stands on a lift to where the lift is drawn this frame
    // (docs/PHYSICS.md -> "Moving platforms"); the rest of the behaviour
    // phase runs after physics, below. Timed in the physics lap, the next
    // one taken, and as a part of it for itself (`harness/parts.zig`).
    var behaviour_ctx = script_ops.behaviourContext(self);
    self.actions.context = &behaviour_ctx;
    defer self.actions.context = null;
    if (!world_frozen) {
        const began = timing.begin(self.world.entitiesWith(components.Mover).len != 0);
        components.behaviours.beforePhysics(&behaviour_ctx, dt);
        timing.end(.movers, "", began);
        // The time lines' clocks with them, and what they put where: a gate a key
        // opens carries who stands on it (docs/STORY.md -> "Playing one").
        story_ops.beforePhysics(self, dt);
    }
    // The procedural worlds' chunks right before the camera are built now,
    // and their ground is there for the step: under whatever moves, whoever
    // looks (docs/PROCGEN.md -> "Streaming", "Collision"). Behind a screen
    // that pauses the world too: a script that runs there may ask for the
    // ground. Counted in the physics lap.
    {
        const began = timing.begin(procgen_ops.hasGround(self));
        procgen_ops.tick(self);
        timing.end(.ground, "", began);
    }
    // The ground as it is now, and the step each agent takes on it, before
    // the bodies move (docs/NAVIGATION.md).
    if (!world_frozen) {
        const began = timing.begin(self.nav.isNeeded(&self.world));
        nav_ops.tick(self, &behaviour_ctx, dt);
        timing.end(.navigation, "", began);
    }
    if (self.physics) |simulation| {
        if (!world_frozen) {
            // The kit lays its entities out first (a rope's links), so
            // this frame's sync gives them bodies.
            if (self.kit) |*kit| kit.beforeStep(simulation, &self.world, dt);
            simulation.useModels(&self.animation_library);
            simulation.scene_time = sceneClock(self);
            simulation.sync(&self.world);
            // A spawner's new copies take the velocity their rows drew.
            spawner_ops.launchCopies(simulation, &self.world);
            simulation.step(dt);
            simulation.writeBack(&self.world);
            if (self.after_physics) |hook| hook.call(hook.ctx, self);
            for (simulation.events()) |event| {
                if (self.scripts) |scripts| scripts.queueCollision(event);
                recordCollision(self, event);
            }
            // …and reads the step's contacts: impact sounds, shattering.
            if (self.kit) |*kit| kit.tick(simulation, &self.world, dt) catch |err| {
                log.warn("physics kit: {s}", .{@errorName(err)});
            };
        }
    }
    lapSystem(self, .physics, &clock);
    // The data-only behaviours: emit, react, reap (components/behaviours.zig).
    // They run BEFORE the scripts so a script's `on_update` sees this
    // frame's variables, and a `zigame.on` listener gets the events at the
    // start of the next frame, exactly like `zigame.emit`'s own.
    // What a player does in them starts as an action in a state-sync match
    // (docs/NETWORKING.md → "Predicted actions").
    if (!world_frozen) {
        action_ops.beforeBehaviours(self);
        components.behaviours.tick(&behaviour_ctx, dt);
        action_ops.afterBehaviours(self);
    }
    // The presentation state the engine advances (docs/RENDERING.md →
    // "Presentation"): a hit flash fading, impact frames counting down.
    if (!world_frozen) components.presentation.tick(&self.world, dt);
    // The project's native systems: extensions of the engine, so
    // they run with the behaviours — after them, before the scripts — and
    // are timed in the same slice, each as a part of it.
    if (!world_frozen) native_ops.tick(self, dt);
    // The fights (docs/FIGHTING.md): after the behaviours, before the
    // scripts, so a script reads this frame's health and action.
    if (!world_frozen) {
        const began = timing.begin(self.world.entitiesWith(components.FightStage).len != 0);
        fighting.system.tick(&self.world, &self.fight_library, input_ops.fightInput(self), input_ops.fightEvents(self), dt);
        timing.end(.fights, "", began);
    }
    lapSystem(self, .behaviours, &clock);
    if (self.scripts) |scripts| {
        // Frozen, the scripts still LOAD: `on_start` runs behind a
        // pausing title, and only the scripts that `runs_while_paused` —
        // a pause menu's own — update (docs/UI.md, docs/SCRIPTING.md ->
        // "While the world is paused").
        if (world_frozen) scripts.updatePaused(dt) else scripts.update(dt);
        script_ops.collectScriptErrors(self);
    }
    if (!world_frozen) action_ops.afterScripts(self);
    if (self.pending_save_load_len > 0) {
        var slot_buf: [save_ops.max_slot_len + 1]u8 = undefined;
        const slot_len = self.pending_save_load_len;
        @memcpy(slot_buf[0..slot_len], self.pending_save_load[0..slot_len]);
        self.pending_save_load_len = 0;
        self.ops().loadGame(slot_buf[0..slot_len]) catch |err| {
            log.warn("deferred save load \"{s}\" failed: {s}", .{ slot_buf[0..slot_len], @errorName(err) });
        };
    }
    lapSystem(self, .scripts, &clock);
    // The crowds (docs/SCALE.md) step after the scripts, so a spawn or a
    // kill a script asked for this frame is in this frame's rows, and
    // after physics, so the walls they steer around are this step's.
    if (!world_frozen) crowd_ops.tick(self, dt);
    lapSystem(self, .crowd, &clock);
    // Labels resolve after the scripts, so a `{coins}` a script just wrote
    // is on screen in the same frame.
    const texts_began = timing.begin(self.world.entitiesWith(components.Label).len != 0 or self.screens.shown().len != 0);
    components.behaviours.resolveLabels(&behaviour_ctx);
    // The screens read the world as it now is, so a health bar is this
    // frame's health and not the last one's.
    // The tracker first: it gives way to a conversation.
    quest_ops.tendScreen(self, dt);
    talk_ops.tendScreen(self);
    screen_ops.resolveScreenBindings(self);
    timing.end(.texts, "", texts_began);
    for (behaviour_ctx.requestedScenes()) |*request| queueScene(self, request);
    for (behaviour_ctx.requestedLevels()) |request| gameflow_ops.queue(self, request);
    if (behaviour_ctx.requestedSave()) |request| {
        const began = timing.begin(true);
        save_ops.performRequestedSave(self, request);
        timing.end(.saving, "", began);
    }
    if (behaviour_ctx.requestedNet()) |request| net_ops.performNetRequest(self, request);
    // A `show_screen` row on a TRIGGER (rather than on a button) asks the
    // same way a button does, and is performed here, after the tick.
    for (behaviour_ctx.requestedScreens()) |request| screen_ops.performScreenRequest(self, request);
    if (behaviour_ctx.quit_requested) self.quit_requested = true;
    // The rock a hand or a foot looks for is meshed fine before it looks
    // (docs/PROCGEN.md -> "Streaming").
    if (!world_frozen) procgen_ops.beforeLimbs(self);
    if (!world_frozen) animation.tickWith(&self.world, script_ops.animationHooks(self), dt);
    lapSystem(self, .animation, &clock);
    // Cloth runs right after animation so skinned skeletons, BoneAttachments,
    // rigid bodies, and scripts are all at this frame's exact pose.
    if (!world_frozen and !self.resimulating) {
        const began = timing.begin(self.world.entitiesWith(components.Cloth).len != 0);
        cloth_ops.tick(self, dt);
        timing.end(.cloth, "", began);
    }
    // Who wades is where it is drawn now, legs and all. For the eye only: a step
    // that runs again has stirred the water already.
    if (!world_frozen and !self.resimulating) {
        const began = timing.begin(self.waters.instances.count() != 0);
        water_ops.tick(self, dt);
        timing.end(.ripples, "", began);
    }
    cue_ops.keepPlaces(self);
    if (!world_frozen) particles.tickWith(&self.world, script_ops.particleHooks(self), dt);
    // Effects after all that moves: one on a hand is where the hand is.
    if (!world_frozen) {
        const began = timing.begin(self.effects.instances.items.len != 0 or self.world.entitiesWith(components.Effect).len != 0);
        effect_ops.tick(self, dt);
        timing.end(.effects, "", began);
    }
    // A big world stays near zero for 32-bit floats: once everything
    // has moved, the floating origin re-centres on the focus (docs/
    // PROCGEN.md -> "The floating origin").
    if (!world_frozen) procgen_ops.recentreOrigin(self);
    // The atmosphere sky's day passes (docs/RENDERING.md -> "Atmosphere").
    if (!world_frozen) environment_atmosphere.advanceDay(&self.world, dt);
    if (!world_frozen) environment_daylight.tick(&self.world, &self.bus);
    // And its weather (docs/RENDERING.md -> "Weather").
    if (!world_frozen) environment_weather.tick(&self.world, dt);
    lapSystem(self, .particles, &clock);
    if (!world_frozen) {
        const began = timing.begin(self.world.entitiesWith(components.Spinner).len != 0);
        components.spinner_mod.tick(&self.world, dt);
        timing.end(.spinners, "", began);
    }
    // Everybody is where they are this step: a film's camera looks now.
    if (!world_frozen) story_ops.film(self, dt);
    // The mixer's side of it is next: what starts there has its words here.
    if (!world_frozen) subtitle_ops.tick(self);
    if (self.audio) |sound| {
        // Handed over every frame, so a mixer or a simulation replaced
        // mid-session (audio settings, the physics switch, the browser
        // host's retune) is never left asking the old one.
        sound.occluder = audio_ops.audioOccluder(self);
        sound.setWorldPaused(world_frozen);
        sound.scene_time = sceneClock(self);
        // The mixer plays in real time, and a tick that runs again takes none:
        // it hears the world as the last of them leaves it. So it is with the
        // steps a skipped film's rest is run in.
        if (!self.resimulating and !self.stories.hurrying) sound.update(&self.world, dt);
    }
    lapSystem(self, .audio, &clock);
    if (!world_frozen) self.elapsed += dt;
    self.scene_fade.step(dt);

    // **A press is new for exactly one frame, frozen world or not.** The
    // scripts roll the input's edges at the end of their update, and a
    // world a menu has frozen runs no scripts — so every frame the pause
    // screen was up, the Start or Esc that opened it was "pressed" again,
    // and the second frame of a person's tap closed it (`screen_shown` 241,
    // `screen_hidden` 242 in the live drive's trace, 2026-09-24).
    if (world_frozen) {
        if (self.scripts) |scripts| {
            scripts.input.endFrame();
            for (&scripts.player_input) |*snapshot| snapshot.endFrame();
        }
    }
    if (!self.resimulating) {
        self.injected.endFrame();
        for (&self.player_injected) |*injector| injector.endFrame();
        pad_ops.settle(self);
    }
    self.frame += 1;
    self.photos.limits.advance();
    self.event_log.nextFrame();
    self.timings.entities = @intCast(@min(self.world.entityCount(), std.math.maxInt(u32)));
    self.timings.addAllocations(self.counting.count - allocations_before);
    if (self.scripts) |scripts| self.timings.addScriptBlocks(scripts.limiter.blocks - script_blocks_before);
    // The step's own housekeeping is in its time: the NaN walk, and where
    // the motion record says the step ended. A scene load below resets the
    // record (`harness_ops.resetHarness`): the new world is drawn as it is.
    if (self.frame % Session.nan_scan_interval == 0) scanForNonFinite(self);
    if (self.present_smoothly) self.motion.endStep(&self.world);
    @import("photo_ops.zig").finishFrame(self);
    const tick_ns = frame_clock.lap();
    // Taken before `endFrame` folds the frame's slices away.
    var sample = perf_ops.sampleFrame(self, self.frame - 1, tick_ns);
    perf_ops.takeBilled(self, &sample);
    sample.picture_others_ns = frame_history_ops.takePicture(self);
    sample.others_ns = frame_history_ops.waited(self) -| waited_before + sample.picture_others_ns;
    // A script had its lines watched for somebody who asks why it is slow
    // (`ops/frame_report_ops.zig`): that is not what the game takes.
    const watched = self.scripts != null and self.scripts.?.was_watched;
    if (watched) {
        self.timings.leaveOut(tick_ns);
        self.perf.leaveOut();
    } else {
        self.timings.endFrame(tick_ns);
        self.parts.endStep();
        perf_ops.observe(self, sample);
    }
    pauseOnError(self);
    loadRequestedScene(self);
    // The level's clock, then the level changes the frame asked for.
    gameflow_ops.endFrame(self, dt, world_frozen);
    if (watched) {
        frame_history_ops.leftOut(self);
    } else if (self.frame_history != null) frame_history_ops.stepEnded(self, &sample, frame_clock.lap());
}

/// **Pause on error** (docs/TESTING.md -> "Time controls"): the frame that
/// just ended recorded a script failure or a non-finite value, and the
/// host asked to stop there. The game pauses on this frame, the entity is
/// selected — the editor mirrors the selection and its tree follows it —
/// and a `play_state` row says why. `step` watches `error_trips` and stops
/// too. With the switch off the frame's error is simply forgotten.
fn pauseOnError(self: *Session) void {
    const found = self.frame_error orelse return;
    self.frame_error = null;
    if (!self.pause_on_error) return;
    self.error_trips +%= 1;
    self.error_pause = found;
    if (self.play_state == .playing) self.play_state = .paused;
    const name = if (found.entity) |entity| self.world.getName(entity) orelse "" else "";
    self.event_log.recordFmt(.play_state, found.entity, name, "{{\"state\":\"paused\",\"reason\":\"{s}\",\"frame\":{d}}}", .{ @tagName(found.kind), found.frame });
    if (found.entity) |entity| {
        if (self.world.isAlive(entity)) transform_ops.opSelect(self, .{ .entities = &.{entity} }) catch {};
    }
    log.info("paused on frame {d}: {s}{s}{s}", .{ found.frame, @tagName(found.kind), if (name.len > 0) " on " else "", name });
}

/// Remember a scene change a row, a `SceneLoader` or a script asked for.
/// It is performed at the very end of the frame, never inside it.
pub fn queueScene(self: *Session, request: *const reactions_mod.SceneRequest) void {
    if (request.path_len == 0) return;
    if (self.pending_scene_count >= self.pending_scenes.len) {
        log.warn("more than {d} scene changes in one frame; \"{s}\" dropped", .{ self.pending_scenes.len, request.getPath() });
        return;
    }
    self.pending_scenes[self.pending_scene_count] = request.*;
    self.pending_scene_count += 1;
}

/// Ask to replace everything with `path` after the frame (a row on a
/// screen with no mode, a save picker).
fn requestScene(self: *Session, path: []const u8) void {
    const request = reactions_mod.SceneRequest.init(path, .replace) orelse return;
    queueScene(self, &request);
}

/// Perform the frame's scene changes, in order, once the frame is over. A
/// `replace` stops play and resets the harness like every load always has
/// (docs/PROJECT_FORMAT.md → "Hot reload"), so the next scene starts from
/// frame 0 with an empty world of its own; `additive`, `unload` and
/// `swap` change the world in place and play goes on. A change a
/// `SceneLoader` asked for starts the fade back in.
fn loadRequestedScene(self: *Session) void {
    if (self.pending_scene_count == 0) return;
    // Copied out: a replace resets the queue (`stopScripts`).
    var requests: [reactions_mod.max_scene_requests]reactions_mod.SceneRequest = undefined;
    const count = self.pending_scene_count;
    @memcpy(requests[0..count], self.pending_scenes[0..count]);
    self.pending_scene_count = 0;
    for (requests[0..count]) |*request| {
        if (!scene_ops.perform(self, request)) continue;
        if (request.fade_in > 0) self.scene_fade = ops_mod.SceneFade.start(request.fade_in, request.fade_color);
    }
}

/// **How dark the picture is right now, and in which colour**: the
/// furthest-along `SceneLoader` fading out, the session fading back
/// in or a time line's own fade, whichever is darkest. Zero while stopped — a
/// fade is the running game's, and an editor that opened a scene must see it.
pub fn sceneFade(self: *const Session) SceneLoaderFade {
    const most = curtain(self);
    if (self.play_state == .stopped) return most;
    const film = film_ops.colour(self);
    return if (film.alpha > most.alpha) film else most;
}

/// The part of `sceneFade` that is over the screens too: a scene transition, and
/// the unseen rest of a skipped time line. A time line's own fade is under them.
pub fn curtain(self: *const Session) SceneLoaderFade {
    if (self.play_state == .stopped) return .{};
    var most = components.scene_loader_mod.fadeOf(&self.world);
    for ([_]SceneLoaderFade{ self.scene_fade.current(), film_ops.curtain(self) }) |fade| {
        if (fade.alpha > most.alpha) most = fade;
    }
    return most;
}

/// One collision as two trace rows a reader can filter on: the pair, the
/// contact normal and both names, so "the enemy fell through the floor"
/// can be answered without a screenshot.
fn recordCollision(self: *Session, event: physics.CollisionEvent) void {
    const kind: events_mod.Kind = if (event.began) .collision_begin else .collision_end;
    self.event_log.recordFmt(
        kind,
        event.a,
        self.world.getName(event.a) orelse "",
        "{{\"other\":{d},\"other_name\":{f},\"normal\":[{d:.3},{d:.3},{d:.3}]}}",
        .{
            event.b,
            std.json.fmt(self.world.getName(event.b) orelse "", .{}),
            event.normal[0],
            event.normal[1],
            event.normal[2],
        },
    );
}

/// Name the first entity holding a NaN or an infinity. One bad divide makes
/// the renderer draw nothing and every later assertion fail for the wrong
/// reason, so this turns it into a trace row with the entity, component and
/// field in it (docs/TESTING.md -> "Guards"). Reported once per run of bad
/// values, not once per scan, or a broken script would flood the ring.
fn scanForNonFinite(self: *Session) void {
    const found = guards_mod.scanWorld(&self.world, &self.registry) orelse {
        self.nan_reported = false;
        return;
    };
    if (self.nan_reported) return;
    self.nan_reported = true;
    var detail: [96]u8 = undefined;
    const text = found.describe(&detail);
    self.event_log.recordFmt(.nan_guard, found.entity, found.entity_name, "{{\"problem\":{f}}}", .{std.json.fmt(text, .{})});
    if (self.frame_error == null) self.frame_error = .{ .kind = .nan_guard, .frame = self.frame, .entity = found.entity };
    log.err("{s}: {s} (the value is not finite; physics and rendering will misbehave from here)", .{ found.entity_name, text });
}

/// Close `system`'s slice of the tick — after the test slowdown, when one
/// is set for it, so the wait lands inside that system's own time.
fn lapSystem(self: *Session, system: bench_mod.System, clock: *bench_mod.Stopwatch) void {
    if (self.test_slowdown) |slowdown| {
        if (slowdown.system == system) bench_ops.spin(clock.clock, slowdown.ns);
    }
    self.timings.lap(system, clock);
}
