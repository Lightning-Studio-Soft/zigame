//! **What one action did, and how to take it back** (docs/NETWORKING.md →
//! "Predicted actions"; `action_ops.zig` makes and uses them).
//!
//! While an action's handler runs, whatever it does passes one of six doors,
//! and each writes down what it needs to go back: the World
//! (`ecs/world_journal.zig`), how a body moves (`PhysicsWorld.watch`), its
//! script (`scripting/action_calls.zig`), the mixer (the handles it gave out),
//! the effects (their numbers) and the event bus (how long its queues were). A
//! force for the next step waits here until the handler has said yes, and what
//! a script turns that is no component (gravity, the time scale, the mixer's
//! levels) is read before and after (`Dials`).
//!
//! Two ways back. **At once** (`takeBackNow`), when the handler itself said no:
//! nothing else happened in between, so everything is exactly as it was.
//! **Later** (`takeBackLater`), when the host refused what this machine had
//! already shown: other things have happened since, so only what the action
//! did goes (`WorldJournal.takeBackLater`).
//!
//! What left the process cannot come back: a saved game, a message to another
//! player, a scene change. Nor does what no journal is kept of: a planet dug,
//! a crowd, a screen, a sound or an effect that was playing before. A handler
//! asks for those in the tick after (`action_confirmed`).
const std = @import("std");
const ops_mod = @import("ops.zig");
const core = @import("../core.zig");
const math = @import("../math/vec.zig");
const physics = @import("../physics/physics.zig");
const reactions = @import("../components/reactions.zig");
const action_calls = @import("../scripting/action_calls.zig");
const buses = @import("../audio/buses.zig");
const world_journal = @import("../ecs/world_journal.zig");

const Allocator = std.mem.Allocator;
const Entity = core.ecs.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const Session = ops_mod.Session;
const WorldJournal = world_journal.WorldJournal;

/// The most one-shots an action's take-back looks for: the mixer holds 64.
const max_sounds: u32 = 256;

pub const Undo = struct {
    journal: WorldJournal,
    /// Bodies whose motion it changed, as they moved before.
    bodies: std.ArrayList(Body) = .empty,
    /// Characters it pushed (`Ragdoll`), as they were before, and how many
    /// pushes waited for ones that weren't known yet.
    characters: std.ArrayList(physics.HeldCharacter) = .empty,
    early: u8 = 0,
    /// What it pushed for the next step (`grant`).
    pushes: std.ArrayList(physics.Push) = .empty,
    /// How it found the game's dials, and how it left them (`keep`).
    dials: Dials = .{},
    left: Dials = .{},
    /// What it did to its script, when that is kept.
    memory: ?action_calls.Memory = null,
    /// One-shot sounds it started: the handles from the first to before the
    /// past one.
    first_sound: u32 = 0,
    past_sound: u32 = 0,
    /// Effects a script of it started (`zigame.effects.play`): those after the
    /// first number, up to the last. And how many the frame had named before.
    first_effect: u64 = 0,
    last_effect: u64 = 0,
    effect_starts: u32 = 0,
    /// The words that came up with it (`runtime/subtitles.zig`): the runs after
    /// the first, up to the last.
    words_before: u32 = 0,
    words_after: u32 = 0,
    /// Events queued before it, and cues played.
    queued: usize = 0,
    queued_next: usize = 0,
    cues: u64 = 0,
    /// What its reaction rows may ask the host to do after the tick, before it.
    asked: ?Asked = null,
    /// While it is open.
    world: ?*const core.ecs.World = null,

    const Body = struct {
        who: EntityRef,
        before: physics.Motion,
        /// Set by `keep`.
        after: ?physics.Motion = null,
    };

    /// The counters behind `reactions.Context`'s requests.
    const Asked = struct {
        scenes: u8,
        screens: u8,
        levels: u8,
        save_len: u8,
        net: reactions.NetRequest,
        quit: bool,
    };

    pub fn init(allocator: Allocator) Undo {
        return .{ .journal = WorldJournal.init(allocator) };
    }

    /// Let go of everything written down (nothing is taken back).
    pub fn deinit(self: *Undo, session: *Session) void {
        self.journal.letGo(&session.world);
        if (self.memory) |*memory| {
            if (session.scripts) |scripts| action_calls.forget(scripts, memory);
        }
        self.freeBodies(self.journal.allocator);
        self.journal.deinit();
        self.* = undefined;
    }

    pub fn freeBodies(self: *Undo, allocator: Allocator) void {
        self.bodies.deinit(allocator);
        self.characters.deinit(allocator);
        self.pushes.deinit(allocator);
    }

    // ─── Writing down ───────────────────────────────────────────────────

    /// From here to `shut`, what happens in `session` is written down.
    pub fn open(self: *Undo, session: *Session) void {
        std.debug.assert(session.world.journal == null);
        session.world.journal = &self.journal;
        self.world = &session.world;
        if (session.physics) |simulation| {
            simulation.watch = .{ .ctx = self, .call = noteBody, .hold = holdPush };
            self.early = simulation.earlyPushes();
        }
        self.dials = .read(session);
        self.left = self.dials;
        if (session.audio) |sound| self.first_sound = sound.next_handle;
        self.first_effect = session.effects.last_serial;
        self.last_effect = self.first_effect;
        self.effect_starts = session.effects.starts;
        self.words_before = session.subtitles.now.runs;
        self.words_after = self.words_before;
        self.queued = session.bus.queue.items.len;
        self.queued_next = session.bus.next.items.len;
        session.bus.action_from = self.queued_next;
        self.cues = session.cues.played;
        if (session.actions.context) |ctx| {
            self.asked = .{
                .scenes = ctx.scene_request_count,
                .screens = ctx.screen_request_count,
                .levels = ctx.level_request_count,
                .save_len = ctx.save_slot_len,
                .net = ctx.net_request,
                .quit = ctx.quit_requested,
            };
        }
    }

    pub fn shut(self: *Undo, session: *Session) void {
        session.bus.action_from = 0;
        session.world.journal = null;
        self.world = null;
        if (session.physics) |simulation| simulation.watch = null;
        self.past_sound = if (session.audio) |sound| sound.next_handle else self.first_sound;
        self.last_effect = session.effects.last_serial;
        self.words_after = session.subtitles.now.runs;
    }

    fn noteBody(ctx: *anyopaque, simulation: *physics.PhysicsWorld, entity: Entity) void {
        const self: *Undo = @ptrCast(@alignCast(ctx));
        const world = self.world orelse return;
        self.noteCharacter(simulation, entity);
        const who = EntityRef.of(world, entity);
        for (self.bodies.items) |*body| {
            if (body.who.eql(who)) return;
        }
        const before = simulation.motionOf(entity) orelse return;
        self.bodies.append(self.journal.allocator, .{ .who = who, .before = before }) catch {};
    }

    /// The one that `entity` is or carries: a push rocks it, or moves its parts
    /// where it lies.
    fn noteCharacter(self: *Undo, simulation: *const physics.PhysicsWorld, entity: Entity) void {
        const held = simulation.heldOf(entity) orelse return;
        for (self.characters.items) |*character| {
            if (character.entity == held.entity) return;
        }
        self.characters.append(self.journal.allocator, held) catch {};
    }

    fn holdPush(ctx: *anyopaque, push: physics.Push) bool {
        const self: *Undo = @ptrCast(@alignCast(ctx));
        self.pushes.append(self.journal.allocator, push) catch return false;
        return true;
    }

    /// The handler said yes, so its pushes are for the step that comes: right
    /// after `shut`.
    pub fn grant(self: *const Undo, session: *Session) void {
        const simulation = session.physics orelse return;
        for (self.pushes.items) |push| _ = simulation.give(push);
    }

    // ─── Back at once ───────────────────────────────────────────────────

    /// **As if the handler never ran**: right after `shut`, before anything
    /// else happens. (Its script took itself back: `action_calls.run`.)
    pub fn takeBackNow(self: *Undo, session: *Session) void {
        _ = self.journal.takeBackNow(&session.world);
        if (session.physics) |simulation| {
            for (self.bodies.items) |*body| simulation.putMotion(body.who.entity, body.before);
            // The last one it woke sleeps first, as with their parts.
            var characters = std.mem.reverseIterator(self.characters.items);
            while (characters.nextPtr()) |held| simulation.putHeld(held);
            simulation.forgetAsked(self.early);
        }
        self.pushes.clearRetainingCapacity();
        self.dials.putBack(session, &.read(session));
        self.stopSounds(session);
        session.effects.forgetSince(self.first_effect, self.effect_starts);
        self.last_effect = self.first_effect;
        session.cues.takeBackTo(self.cues);
        session.bus.queue.items.len = @min(self.queued, session.bus.queue.items.len);
        session.bus.next.items.len = @min(self.queued_next, session.bus.next.items.len);
        self.dropRequests(session, true);
    }

    /// Forget what its reaction rows asked the host to do after the tick: a
    /// refused action asked nothing, and a prediction changes no scene, saves
    /// no game and closes no window (`screens` too when it was refused; a
    /// screen it shows is this machine's own).
    pub fn dropRequests(self: *const Undo, session: *Session, screens: bool) void {
        const ctx = session.actions.context orelse return;
        const asked = self.asked orelse return;
        ctx.scene_request_count = asked.scenes;
        ctx.level_request_count = asked.levels;
        ctx.save_slot_len = asked.save_len;
        ctx.net_request = asked.net;
        ctx.quit_requested = asked.quit;
        if (screens) ctx.screen_request_count = asked.screens;
    }

    // ─── Back later ─────────────────────────────────────────────────────

    /// The handler is over and may be refused later: write down how it left
    /// things. (What it pushed of a character stays: the host says how those
    /// lie that it sends.)
    pub fn keep(self: *Undo, session: *Session) void {
        self.characters.clearAndFree(self.journal.allocator);
        self.journal.close(&session.world);
        self.left = .read(session);
        const simulation = session.physics orelse return;
        for (self.bodies.items) |*body| {
            const entity = body.who.get(&session.world) orelse continue;
            body.after = simulation.motionOf(entity) orelse continue;
            // And what its pushes will have made of it after the step.
            const lightness = simulation.inverseMassOf(entity) orelse continue;
            for (self.pushes.items) |*push| {
                if (push.entity == entity) body.after.?.velocity += push.along() * math.splat3(lightness * Session.fixed_dt);
            }
        }
    }

    /// An action from before this one is about to be taken back: what this one
    /// goes back to is what was there before both.
    pub fn forgetEarlier(self: *Undo, session: *Session, earlier: *Undo) void {
        self.journal.forgetEarlier(&session.world, &earlier.journal, &session.registry);
        const scripts = session.scripts orelse return;
        const first = if (earlier.memory) |*memory| memory else return;
        if (self.memory) |*memory| action_calls.forgetEarlier(scripts, memory, first);
    }

    /// Whether nothing would come back.
    pub fn isEmpty(self: *const Undo) bool {
        return self.journal.isEmpty() and self.bodies.items.len == 0 and self.memory == null and self.first_sound == self.past_sound and
            self.first_effect == self.last_effect and self.words_before == self.words_after and std.meta.eql(self.dials, self.left);
    }

    /// **Only what the action did goes**, whatever has happened since: its
    /// changes to components, bodies, the dials and its script, the sounds
    /// and the effects still playing.
    /// `skip` names what somebody else puts right. The entities it made and
    /// destroyed are the caller's (`journal.spawned`, `journal.reviveRemoved`).
    pub fn takeBackLater(self: *Undo, session: *Session, skip: ?WorldJournal.Skip) void {
        self.journal.takeBackLater(&session.world, &session.registry, skip);
        self.takeBackMotion(session, skip);
        self.dials.putBack(session, &self.left);
        if (self.memory) |*memory| {
            if (session.scripts) |scripts| action_calls.takeBack(scripts, memory);
            self.memory = null;
        }
        self.stopSounds(session);
        session.effects.takeBack(self.first_effect, self.last_effect);
        self.last_effect = self.first_effect;
    }

    fn takeBackMotion(self: *Undo, session: *Session, skip: ?WorldJournal.Skip) void {
        const simulation = session.physics orelse return;
        const transform = session.registry.getMetaByName("Transform");
        for (self.bodies.items) |*body| {
            const after = body.after orelse continue;
            const entity = body.who.get(&session.world) orelse continue;
            if (skip) |ask| {
                if (transform) |meta| {
                    if (ask.call(ask.ctx, entity, meta)) continue;
                }
            }
            const moved = body.before.position - after.position;
            if (math.length3(moved)[0] > 0) _ = simulation.shiftBody(entity, moved);
            const now = simulation.getVelocity(entity) orelse continue;
            const gained = after.velocity - body.before.velocity;
            const push = math.length3(gained)[0];
            if (!(push > 0)) continue;
            // What is left of the push: the floor or a wall may have taken some
            // of it already, and a crate that came to rest does not slide back.
            const along = math.dot3(now, gained)[0] / push;
            const left = std.math.clamp(along, 0, push);
            if (left > 0) _ = simulation.setVelocity(entity, now - gained * math.splat(left / push));
        }
    }

    fn stopSounds(self: *Undo, session: *Session) void {
        session.subtitles.now.takeBack(self.words_before, self.words_after);
        self.words_before = self.words_after;
        const sound = session.audio orelse return;
        var handle = self.first_sound;
        var left = max_sounds;
        while (handle != self.past_sound and left > 0) : (left -= 1) {
            _ = sound.stopSound(handle);
            handle +%= 1;
        }
        self.first_sound = self.past_sound;
    }
};

/// **What a script turns that is no component**: `zigame.physics.set_gravity`,
/// `zigame.time.set_scale`, `zigame.audio.set_bus_volume` and `set_bus_paused`.
const Dials = struct {
    gravity: [4]f32 = @splat(0),
    time_scale: f32 = 1,
    master: f32 = 1,
    volumes: [buses.max_buses]f32 = @splat(1),
    paused: [buses.max_buses]bool = @splat(false),

    fn read(session: *Session) Dials {
        var self = Dials{ .time_scale = session.time_scale };
        if (session.physics) |simulation| self.gravity = simulation.getGravity();
        const sound = session.audio orelse return self;
        self.master = sound.buses.master;
        self.paused = sound.bus_paused;
        for (sound.busList(), self.volumes[0..sound.busList().len]) |*bus, *volume| volume.* = bus.volume;
        return self;
    }

    /// Turn back each one that still stands as the action `left` it.
    fn putBack(self: *const Dials, session: *Session, left: *const Dials) void {
        if (std.meta.eql(self.*, left.*)) return;
        const now = Dials.read(session);
        if (!same(self.gravity, left.gravity) and same(now.gravity, left.gravity)) {
            if (session.physics) |simulation| simulation.setGravity(self.gravity);
        }
        if (self.time_scale != left.time_scale and now.time_scale == left.time_scale) session.time_scale = self.time_scale;
        const sound = session.audio orelse return;
        if (self.master != left.master and now.master == left.master) _ = sound.setBusVolume(buses.master_name, self.master);
        for (sound.busList(), 0..) |*bus, index| {
            if (self.volumes[index] != left.volumes[index] and now.volumes[index] == left.volumes[index]) _ = sound.setBusVolume(bus.getName(), self.volumes[index]);
            if (self.paused[index] != left.paused[index] and now.paused[index] == left.paused[index]) _ = sound.setBusPaused(bus.getName(), self.paused[index]);
        }
    }

    fn same(one: [4]f32, other: [4]f32) bool {
        return std.meta.eql(one, other);
    }
};

test {
    _ = @import("action_undo_tests.zig");
}
