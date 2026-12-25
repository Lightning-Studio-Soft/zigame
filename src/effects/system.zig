//! **What plays** (docs/EFFECTS.md -> "How it runs"): every effect a session
//! has going, from its start to the last thing gone.
//!
//! An `Instance` is a file with its settings in it, a place, a seed and a
//! clock. The clock runs in steps of a sixtieth of a second of the effect's
//! own time, and for the last steps the instance keeps a record of where it
//! was and how many particles each emitter had made (`Track`, `serials`).
//! That record is all a picture needs: who draws brings its particles up to
//! `steps` from it, whether it drew the frame before, comes a minute late or
//! belongs to another window. A program without a picture never moves one
//! particle, but for those that play other effects (`played.zig`).
//!
//! **Presentation, but told the same story everywhere.** Nothing here is
//! world state and nothing is hashed or sent. What a script can ask (`playing`,
//! `count`, the handle `play` gives) follows from the starts and stops alone,
//! never from a particle, a camera or a budget, so a lockstep game may branch
//! on it. So may one that rolls back: what plays is put back with the world
//! (`rewind.zig`), and a frame that runs again (`enter` with `again`) starts,
//! stops and is told what it was the first time. Nobody sees or hears such a
//! frame: the next new one shows what is different now (`show`).
const std = @import("std");
const builtin = @import("builtin");
const curve_mod = @import("curve.zig");
const definition_mod = @import("definition.zig");
const settings_mod = @import("settings.zig");
const compile_mod = @import("compile.zig");
const library_mod = @import("library.zig");
const params = @import("params.zig");
const random = @import("random.zig");
const sim = @import("sim.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const instance_mod = @import("instance.zig");
const played = @import("played.zig");
const rewind = @import("rewind.zig");
const budget_mod = @import("budget.zig");
const Told = @import("told.zig").Told;
const Pool = @import("pool.zig").Pool;
const log = @import("../util/log.zig").scoped(.effects);

const Allocator = std.mem.Allocator;
const Definition = definition_mod.Definition;
const Particle = params.Particle;
const Variant = library_mod.Variant;
const Values = settings_mod.Values;

pub const Handle = instance_mod.Handle;
pub const Place = instance_mod.Place;
pub const Target = instance_mod.Target;
pub const Track = instance_mod.Track;
pub const Instance = instance_mod.Instance;
const distance = instance_mod.distance;
const unitTurn = instance_mod.unitTurn;
const finite = instance_mod.finite;

/// The most effects that may play at once, whatever a project sets.
pub const max_instances = 1024;
/// The most that do when it sets nothing.
pub const usual_limit = 256;
/// Steps an instance remembers at most: a renderer that comes later than
/// this misses what started before.
const most_kept = 1024;
/// Ticks an instance stays in the list after its end, for a script that jumps
/// back in it and a rollback that takes the end back.
pub const linger_ticks = 32;
/// The most steps one tick makes: an effect asked to run faster than this
/// falls behind instead of holding up the frame.
const most_steps_a_tick = 64;
/// A sound this many seconds late is not worth hearing.
pub const late_sound_seconds: f32 = 0.2;
/// How often a sound that goes on and is not heard asks again, in steps.
const ask_again_steps = 30;
/// In place of a sound's name: there is none to be had, do not ask again.
const no_sound = std.math.maxInt(u32);
/// The same: it was on and was ended, and if the effect goes on after all (a
/// rollback took its stop back) it is on again at once.
pub const ended_sound = no_sound - 1;

/// Handles of what no script started (a component, a tool): their own range,
/// so they never shift a script's.
const unscripted: Handle = 1 << 61;
/// Starts one frame can name.
const starts_a_frame = 4096;

/// A setting by its name.
pub const Named = settings_mod.Named;

/// How an effect starts.
pub const Start = struct {
    name: []const u8,
    /// Where: in the world, or on `entity` in its own directions.
    place: Place = .{},
    /// What it moves with, until it is over. An entity that goes leaves it
    /// where it was, to finish.
    entity: ?u32 = null,
    /// The bone of `entity` it moves with; empty is the entity itself.
    bone: []const u8 = "",
    /// The world's revision now: an entity born after it is not this one, nor
    /// the one it points at.
    since: u64 = std.math.maxInt(u64),
    target: Target = .none,
    size: f32 = 1,
    speed: f32 = 1,
    /// Its dice; 0 rolls them from its name and its start.
    seed: u32 = 0,
    /// The file's settings, by name; one it does not have is told in the log.
    set: []const Named = &.{},
    /// Seconds into it where it begins, on top of the file's `warm`.
    from: f32 = 0,
    /// No sounds: a preview, a picture.
    quiet: bool = false,
    /// How much of the wind of the scene's weather it is in: 0 is indoors.
    weather_wind: f32 = 1,

    /// Take what every effect has (`size`, `speed`, ...) out of `named`;
    /// what is left, at its front, are the file's own settings.
    pub fn take(self: *Start, named: []Named) []Named {
        var left: usize = 0;
        for (named) |one| {
            const own = std.meta.stringToEnum(enum { size, speed, seed, weather_wind }, one.name);
            if (own != null and one.value == .number) {
                switch (own.?) {
                    .weather_wind => self.weather_wind = one.value.number,
                    .size => self.size = one.value.number,
                    .speed => self.speed = one.value.number,
                    .seed => self.seed = seedFrom(one.value.number),
                }
                continue;
            }
            named[left] = one;
            left += 1;
        }
        return named[0..left];
    }

    /// Dice from a number somebody wrote; 0 for one that is none.
    pub fn seedFrom(number: f64) u32 {
        return @intFromFloat(std.math.clamp(if (std.math.isFinite(number)) @floor(number) else 0, 0, 4_294_967_040));
    }
};

/// A sound an effect asks for.
pub const SoundCall = struct {
    clip: []const u8,
    volume: f32,
    pitch: f32,
    bus: []const u8,
    position: [3]f32,
    reach: f32,
    loop: bool,
};

/// What the system asks of the game it plays in. Each is optional: a test, a
/// preview and a server leave out what they do not have.
pub const Hooks = struct {
    ctx: *anyopaque = undefined,
    /// Where `entity` (or its bone, when `bone` is not empty) is now; null
    /// when it is gone, or when its id was handed out again after `since`.
    place: ?*const fn (ctx: *anyopaque, entity: u32, bone: []const u8, since: u64) ?Place = null,
    /// Start a sound and name it: 0 when there is no such sound, null when
    /// nobody would hear it now.
    sound: ?*const fn (ctx: *anyopaque, call: *const SoundCall) ?u32 = null,
    /// Move a sound started before, heard `reach` metres off. False when it
    /// is on no longer.
    sound_at: ?*const fn (ctx: *anyopaque, sound: u32, position: [3]f32, reach: f32) bool = null,
    sound_stop: ?*const fn (ctx: *anyopaque, sound: u32) void = null,
    /// The weather's wind at `place`, in metres a second.
    wind: ?*const fn (ctx: *anyopaque, place: [3]f32) [3]f32 = null,
    /// An effect begins to play: for the event trace.
    started: ?*const fn (ctx: *anyopaque, instance: *const Instance) void = null,
};

/// What the particles the processor runs ask of the game.
pub const SimHooks = struct {
    raycast: ?sim.Raycast = null,
    ctx: *anyopaque = undefined,
    /// Places along the bones of `entity` whose name holds `filter`, in the
    /// world; how many were written.
    bones: ?*const fn (ctx: *anyopaque, entity: u32, filter: []const u8, out: []params.SurfacePoint) usize = null,
    /// The surface emitter `index` starts from: whoever draws has the models.
    surface: ?*const fn (ctx: *anyopaque, instance: *const Instance, index: usize) Surface = null,
    surface_ctx: *anyopaque = undefined,
};

/// Places all over the model a `shape: mesh` names.
pub const Surface = union(enum) {
    /// It is still being read: nothing starts before it is there.
    pending,
    points: struct {
        list: []const params.SurfacePoint,
        /// Where `list` begins among all the places whoever answers keeps.
        first: u32 = 0,
        /// How much larger the model stands there than the effect plays.
        scale: [3]f32 = .{ 1, 1, 1 },
    },
};

var next_system: std.atomic.Value(u32) = .init(1);

pub const System = struct {
    allocator: Allocator,
    library: library_mod.Library,
    pool: Pool,
    /// What a renderer that draws for several sessions tells them apart by.
    id: u32,
    /// The most that play at once.
    limit: u32 = usual_limit,
    /// In the order they started.
    instances: std.ArrayList(*Instance) = .empty,
    /// What began after the frame a rollback went back to. It never was, but
    /// it has been seen: until a new frame knows what goes on from it
    /// (`rewind.agree`).
    aside: std.ArrayList(*Instance) = .empty,
    spare: std.ArrayList(*Instance) = .empty,
    /// What happened to particles that play an effect then, until it is
    /// started.
    happened: std.ArrayList(played.Happened) = .empty,
    /// The frame being run, and how many starts it has named.
    frame: u64 = 0,
    starts: u32 = 0,
    unscripted_starts: u64 = 0,
    /// The last number an instance was given (`Instance.serial`).
    last_serial: u64 = 0,
    /// The frames being run have run before.
    again: bool = false,
    /// Metres the floating origin has moved everything, in all.
    origin: [3]f64 = @splat(0),
    /// The level stands still: it is being built (`placed.sync`).
    still: bool = false,
    /// What this world can play has been read, for whoever draws to get ready
    /// for it: as `still` was then. Null in a world nobody looked through yet.
    looked_ahead: ?bool = null,
    /// What `catchUp` asks of the game, for whoever draws.
    sim_hooks: SimHooks = .{},
    /// Of the library, when the instances last followed it.
    revision: u32 = 0,
    /// Starts turned away because too much played.
    refused: u32 = 0,
    /// The mistakes the log has been told, until a file changes or another
    /// world comes.
    told: Told = .{},
    /// Whether an animation's event plays the effect it is called after: not
    /// in a game from before there were any (`project/behaviour.zig`).
    events_play: bool = true,
    /// Milliseconds of the graphics card's time all of them may take in one
    /// picture; 0 is no limit. Only what is drawn follows it (`budget.zig`).
    budget_ms: f32 = 0,
    /// What they took in the last picture, for whoever shows it.
    costs: budget_mod.Costs = .{},
    /// How much of what an effect asks for its shakes and its flashes do, 0
    /// (none) to 1: the player's choice, for whoever cannot bear them. Only
    /// the picture follows them, and a stop of the game does not undo them.
    shake: f32 = 1,
    flash: f32 = 1,
    /// Drawn the simple way, for a small graphics card (docs/EFFECTS.md -> "In
    /// a browser"). Null is what suits the machine: the simple way in a
    /// browser, everything elsewhere. The player's choice, as the two above.
    simple: ?bool = null,

    pub fn init(allocator: Allocator, root: []const u8) System {
        return .{
            .allocator = allocator,
            .library = .init(allocator, root),
            .pool = .init(allocator),
            .id = next_system.fetchAdd(1, .monotonic),
        };
    }

    pub fn deinit(self: *System) void {
        self.clear();
        for (self.spare.items) |instance| self.allocator.destroy(instance);
        self.spare.deinit(self.allocator);
        self.happened.deinit(self.allocator);
        self.aside.deinit(self.allocator);
        self.instances.deinit(self.allocator);
        self.pool.deinit();
        self.library.deinit();
    }

    /// Whether they are drawn the simple way here.
    pub fn isSimple(self: *const System) bool {
        return self.simple orelse builtin.cpu.arch.isWasm();
    }

    /// Everything ends at once: another world is coming. Sounds it left on
    /// are the audio's to end, which hears of the new world itself.
    pub fn clear(self: *System) void {
        for (self.instances.items) |instance| self.free(instance);
        for (self.aside.items) |instance| self.free(instance);
        self.instances.clearRetainingCapacity();
        self.aside.clearRetainingCapacity();
        self.happened.clearRetainingCapacity();
        self.pool.trim();
        self.lookAgain();
        self.frame = 0;
        self.starts = 0;
        self.again = false;
        self.told = .{};
    }

    /// What a level may play is looked for afresh in the next tick: it is
    /// another level, or a file of it that may name an effect is another.
    pub fn lookAgain(self: *System) void {
        self.looked_ahead = null;
        self.library.forgetLooked();
    }

    // ─── The frames ──────────────────────────────────────────────────────────

    /// `frame` is what runs now; `again` when it has run before and a rollback
    /// takes it anew, with what plays put back to where it began
    /// (`rewind.restore`). Called before anything a frame plays, stops or
    /// ticks.
    pub fn enter(self: *System, frame: u64, again: bool) void {
        self.again = again;
        if (frame == self.frame) return;
        self.frame = frame;
        self.starts = 0;
    }

    // ─── Starting ────────────────────────────────────────────────────────────

    /// Start an effect, named by the frame and how many it started before.
    /// Null when there is no such effect (`library.whyNot`) or no room.
    pub fn play(self: *System, start: *const Start) ?Handle {
        if (self.starts >= starts_a_frame - 1) return null;
        self.starts += 1;
        const handle: Handle = ((self.frame + 1) * starts_a_frame + self.starts) % unscripted;
        _ = self.begin(handle, null, start) orelse return null;
        return handle;
    }

    /// Start one no script asked for: a component's (`owner`), a tool's.
    pub fn playFor(self: *System, owner: ?u32, start: *const Start) ?*Instance {
        const instance = self.begin(self.unasked(), owner, start) orelse return null;
        instance.owner = owner;
        return instance;
    }

    /// Start one that a particle plays, whatever else plays (`played.zig`).
    pub fn makeUnasked(self: *System, entry: *library_mod.Entry, start: *const Start) error{OutOfMemory}!*Instance {
        return self.make(self.unasked(), entry, start);
    }

    fn unasked(self: *System) Handle {
        self.unscripted_starts += 1;
        return unscripted + self.unscripted_starts;
    }

    fn begin(self: *System, handle: Handle, owner: ?u32, start: *const Start) ?*Instance {
        const entry = self.library.get(start.name) orelse return null;
        if (!self.makeRoom(rankOf(entry.definition, owner != null), owner != null)) {
            self.refused +|= 1;
            return null;
        }
        return self.make(handle, entry, start) catch {
            log.warn("effect {s}: out of memory", .{start.name});
            return null;
        };
    }

    fn make(self: *System, handle: Handle, entry: *library_mod.Entry, start: *const Start) error{OutOfMemory}!*Instance {
        var values: Values = .{};
        for (start.set) |named| {
            settings_mod.set(&values, entry.definition, named.name, named.value) catch |err| self.tellSetting(entry.name, named.name, err);
        }
        try self.instances.ensureUnusedCapacity(self.allocator, 1);
        try self.keepSpare(1);
        const from = if (std.math.isFinite(start.from)) std.math.clamp(start.from, 0, 3600) else 0;
        const on: Place = .{ .position = if (finite(start.place.position)) start.place.position else .{ 0, 0, 0 }, .turned = unitTurn(start.place.turned) };
        const instance = try self.build(entry, &values, &.{
            .handle = handle,
            .variant = undefined,
            .seed = if (start.seed != 0) start.seed else seedOf(start.name, handle),
            .size = keptSize(start.size),
            .speed = keptSpeed(start.speed),
            .weather_wind = keptShare(start.weather_wind),
            .quiet = start.quiet,
            .entity = start.entity,
            .bone = definition_mod.Path.of(start.bone) orelse .{},
            .on = on,
            .place = on,
            .target = start.target,
            .aimed = start.since,
            .born = start.since,
            .begins = compile_mod.stepsOf(from + entry.definition.warm),
            .frame = self.frame,
        });
        self.instances.appendAssumeCapacity(instance);
        return instance;
    }

    /// Room in `spare` for every instance there is, and `more` of them: giving
    /// one back never fails.
    pub fn keepSpare(self: *System, more: usize) error{OutOfMemory}!void {
        try self.spare.ensureTotalCapacity(self.allocator, self.instances.items.len + self.aside.items.len + self.spare.items.len + more);
    }

    /// `as` made into an instance of `entry` with memory of its own, in no
    /// list yet. (`keepSpare` first.)
    pub fn build(self: *System, entry: *library_mod.Entry, values: *const Values, as: *const Instance) error{OutOfMemory}!*Instance {
        const variant = try self.library.hold(entry, values);
        errdefer self.library.release(variant);
        const instance = self.spare.pop() orelse try self.allocator.create(Instance);
        errdefer self.spare.appendAssumeCapacity(instance);
        instance.* = as.*;
        instance.variant = variant;
        instance.track = &.{};
        instance.winds = &.{};
        instance.serials = &.{};
        for (&instance.emitters, &as.emitters) |*state, *own| state.* = .{ .birth = own.birth };
        if (instance.serial == 0) {
            self.last_serial += 1;
            instance.serial = self.last_serial;
        }
        instance.seen_as = instance.serial;
        errdefer self.giveBack(instance);
        try self.widen(instance, variant);
        sow(instance);
        _ = try self.fitPlaces(instance);
        return instance;
    }

    /// The dice of an effect that was given none.
    fn seedOf(name: []const u8, handle: Handle) u32 {
        const seed = random.hash(@truncate(std.hash.Fnv1a_64.hash(name) +% handle *% 0x9E3779B97F4A7C15 >> 13));
        return @max(seed, 1);
    }

    pub fn keptSize(size: f32) f32 {
        return if (std.math.isFinite(size)) std.math.clamp(size, 0.001, 1000) else 1;
    }

    pub fn keptSpeed(speed: f32) f32 {
        return if (std.math.isFinite(speed)) std.math.clamp(speed, 0, 32) else 1;
    }

    pub fn keptShare(share: f32) f32 {
        return if (std.math.isFinite(share)) std.math.clamp(share, 0, 1) else 1;
    }

    /// A setting the file has not is given with every hit, and told once.
    fn tellSetting(self: *System, effect: []const u8, setting: []const u8, err: settings_mod.SetError) void {
        if (!self.told.first(&.{ "setting", effect, setting, @errorName(err) })) return;
        switch (err) {
            error.NoSuchSetting => log.warn("effect {s} has no setting called {s}", .{ effect, setting }),
            error.WrongKind => log.warn("effect {s}: {s} is the other kind of setting (a number or a colour)", .{ effect, setting }),
        }
    }

    /// Room for one more: over the limit, the least important goes, the oldest
    /// of those first, and one that will end by itself before one a level
    /// placed. `placed`: it is one a level placed, which takes the room of
    /// none like it (they would take turns for ever). False when all that
    /// plays matters more.
    fn makeRoom(self: *System, own_rank: u32, placed: bool) bool {
        var kept: u32 = 0;
        for (self.instances.items) |instance| kept += @intFromBool(instance.cause == null);
        if (self.count() < @min(self.limit, max_instances) and kept < 2 * max_instances) return true;
        var least: ?*Instance = null;
        var least_rank: u32 = 0;
        for (self.instances.items) |instance| {
            // What particles play takes nobody's room, and makes none.
            if (instance.over or instance.cause != null) continue;
            const rank = rankOf(instance.definition(), instance.owner != null);
            if (least != null and rank >= least_rank) continue;
            least = instance;
            least_rank = rank;
        }
        const victim = least orelse return false;
        if (if (placed) least_rank >= own_rank else least_rank > own_rank) return false;
        self.stopInstance(victim, .now);
        return true;
    }

    fn rankOf(definition: *const Definition, placed: bool) u32 {
        const importance: u32 = @backingInt(definition.importance);
        return importance * 2 + @intFromBool(placed or definition.loop);
    }

    /// Make the record of `instance` long and wide enough for one that plays
    /// `variant`. What it held is lost where it was not.
    fn widen(self: *System, instance: *Instance, variant: *const Variant) error{OutOfMemory}!void {
        const recall = played.recallOf(self, variant);
        const emitters = variant.compiled.emitters.len;
        const kept = std.math.ceilPowerOfTwoAssert(usize, std.math.clamp(@as(usize, recall) + 2, 16, most_kept));
        if (instance.track.len < kept or instance.serials.len < instance.track.len * emitters) {
            const track = try self.pool.take(Track, kept);
            errdefer self.pool.give(Track, track);
            const serials = try self.pool.take(u32, kept * emitters);
            self.pool.give(Track, instance.track);
            self.pool.give(u32, instance.serials);
            instance.track = track;
            instance.serials = serials;
        }
        if (!variant.compiled.still_in_wind and instance.winds.len != instance.track.len) {
            const winds = try self.pool.take([4]f32, instance.track.len);
            @memset(winds, @splat(0));
            self.pool.give([4]f32, instance.winds);
            instance.winds = winds;
        }
        instance.recall = recall;
    }

    /// Give every emitter its own dice, from those of `instance`.
    fn sow(instance: *Instance) void {
        for (&instance.emitters, 0..) |*state, index| state.seed = random.hash(instance.seed +% @as(u32, @intCast(index)) *% 0x9E3779B9);
    }

    /// Places for every emitter, as many as its file asks for or as it had.
    /// True when anything moved. Where there is no memory for those of an
    /// emitter it keeps the ones it has.
    pub fn fitPlaces(self: *System, instance: *Instance) error{OutOfMemory}!bool {
        const compiled = instance.variant.compiled;
        var moved = false;
        for (compiled.order) |index| {
            const emitter = &compiled.emitters[index];
            const state = &instance.emitters[index];
            const most: u32 = if (emitter.on_processor) definition_mod.max_cpu_particles else definition_mod.max_gpu_particles;
            var places = state.places;
            if (emitter.parent) |above| {
                const as_filed = instance.emitters[above].places == compiled.emitters[above].places;
                places = if (as_filed) emitter.places else @min(instance.emitters[above].places *| emitter.params.parent[2], most);
            } else if (emitter.places > places) {
                // Half as much again on top of what it had, so a setting that
                // creeps up does not lay it out anew every frame.
                places = @min(if (places == 0) emitter.places else emitter.places +| emitter.places / 2, most);
            }
            const held: usize = if (emitter.on_processor) places else 0;
            const trail: usize = if (emitter.trail_every > 0) places * params.trail_samples else 0;
            if (places == state.places and state.particles.len == held and state.trail.len == trail) continue;
            const particles = if (state.particles.len == held) state.particles else try self.pool.take(Particle, held);
            errdefer if (state.particles.len != held) self.pool.give(Particle, particles);
            const places_on_it = if (state.trail.len == trail) state.trail else try self.pool.take([3]f32, trail);
            if (state.particles.len != held) {
                self.pool.give(Particle, state.particles);
                @memset(particles, .{});
                state.particles = particles;
            }
            if (state.trail.len != trail) {
                self.pool.give([3]f32, state.trail);
                state.trail = places_on_it;
                // What it holds is another's: it is written again from the record.
                state.trail_every = 0;
            }
            state.places = places;
            moved = true;
        }
        for (instance.emitters[compiled.emitters.len..]) |*state| self.giveBackState(state);
        return moved;
    }

    fn giveBackState(self: *System, state: *instance_mod.EmitterState) void {
        self.pool.give(Particle, state.particles);
        self.pool.give([3]f32, state.trail);
        state.* = .{};
    }

    fn giveBack(self: *System, instance: *Instance) void {
        for (&instance.emitters) |*state| self.giveBackState(state);
        self.pool.give(Track, instance.track);
        self.pool.give([4]f32, instance.winds);
        self.pool.give(u32, instance.serials);
        instance.track = &.{};
        instance.winds = &.{};
        instance.serials = &.{};
    }

    pub fn free(self: *System, instance: *Instance) void {
        self.giveBack(instance);
        self.library.release(instance.variant);
        self.spare.appendAssumeCapacity(instance);
    }

    // ─── Changing what plays ─────────────────────────────────────────────────

    /// The instance `handle` names, over or not; null once it is forgotten.
    pub fn find(self: *const System, handle: Handle) ?*Instance {
        if (handle == 0) return null;
        // The newest are asked for most.
        var index = self.instances.items.len;
        while (index > 0) {
            index -= 1;
            if (self.instances.items[index].handle == handle) return self.instances.items[index];
        }
        return null;
    }

    /// The instance that is seen as `name` (`Instance.seen_as`).
    pub fn findSeen(self: *const System, name: u64) ?*Instance {
        for (self.instances.items) |instance| if (instance.seen_as == name) return instance;
        return null;
    }

    /// The instance the `Effect` component of `entity` started and has not
    /// stopped.
    pub fn findOwned(self: *const System, entity: u32) ?*Instance {
        for (self.instances.items) |instance| {
            if (instance.owner == entity and !instance.over and instance.stopped == null) return instance;
        }
        return null;
    }

    /// Whether `handle` still plays: started, not told to stop, not at its end.
    pub fn playing(self: *const System, handle: Handle) bool {
        const instance = self.find(handle) orelse return false;
        return !instance.over and instance.stopped == null;
    }

    /// How many play, those that are fading out among them; not what the
    /// particles of one play.
    pub fn count(self: *const System) u32 {
        var total: u32 = 0;
        for (self.instances.items) |instance| total += @intFromBool(!instance.over and instance.cause == null);
        return total;
    }

    pub const Stop = enum {
        /// Nothing new starts, and what lives finishes.
        let_go,
        /// Gone in the next picture.
        now,
    };

    /// Tell `handle` to stop. False when it does not play.
    pub fn stop(self: *System, handle: Handle, how: Stop) bool {
        const instance = self.find(handle) orelse return false;
        if (instance.over) return false;
        self.stopInstance(instance, how);
        return true;
    }

    pub fn stopInstance(self: *System, instance: *Instance, how: Stop) void {
        if (instance.stopped == null) instance.stopped = instance.steps;
        if (how == .now) {
            instance.cut = true;
            instance.over = true;
            played.cut(self, instance);
        }
    }

    /// What an action started that was refused: of those numbered from
    /// `after` on, up to `until`, nothing is left in the next picture.
    pub fn takeBack(self: *System, after: u64, until: u64) void {
        for (self.instances.items) |instance| {
            if (instance.serial > after and instance.serial <= until and !instance.over) self.stopInstance(instance, .now);
        }
    }

    /// As if none had been started since the one numbered `after`, when the
    /// frame had named `starts` of them: right then, before any tick has seen
    /// one.
    pub fn forgetSince(self: *System, after: u64, starts: u32) void {
        while (self.instances.getLastOrNull()) |newest| {
            if (newest.serial <= after) break;
            _ = self.instances.pop();
            self.free(newest);
        }
        self.starts = starts;
    }

    pub const ChangeError = settings_mod.SetError || error{ NotPlaying, OutOfMemory };

    /// Change a setting of what plays: the file's own by name, or `size`,
    /// `speed` and `seed`.
    pub fn set(self: *System, handle: Handle, name: []const u8, value: settings_mod.Value) ChangeError!void {
        const instance = self.find(handle) orelse return error.NotPlaying;
        if (instance.over) return error.NotPlaying;
        return self.setIn(instance, name, value);
    }

    pub fn setIn(self: *System, instance: *Instance, name: []const u8, value: settings_mod.Value) ChangeError!void {
        const own = std.meta.stringToEnum(enum { size, speed, seed, weather_wind }, name);
        if (own) |which| {
            const number = if (value == .number) value.number else return error.WrongKind;
            switch (which) {
                .size => instance.size = keptSize(number),
                .speed => instance.speed = keptSpeed(number),
                .weather_wind => instance.weather_wind = keptShare(number),
                .seed => {
                    instance.seed = @max(Start.seedFrom(number), 1);
                    sow(instance);
                    self.restart(instance, instance.steps);
                },
            }
            return;
        }
        var values = instance.variant.values;
        try settings_mod.set(&values, instance.definition(), name, value);
        try self.give(instance, &values);
    }

    /// Give `instance` other values of its settings; what is alive goes on.
    pub fn give(self: *System, instance: *Instance, values: *const Values) error{OutOfMemory}!void {
        if (values.eql(&instance.variant.values)) return;
        const variant = try self.library.hold(instance.variant.entry, values);
        self.library.release(instance.variant);
        instance.variant = variant;
        // (Some of its emitters may have moved when there is no memory for
        // the next one.)
        errdefer startAfresh(instance);
        if (try self.fitPlaces(instance)) startAfresh(instance);
    }

    /// What has been simulated of `instance` lies elsewhere now, or is of
    /// another time: whoever draws it makes it from the record.
    pub fn startAfresh(instance: *Instance) void {
        instance.layout +%= 1;
        instance.simulated = 0;
    }

    /// Put `handle` somewhere else: in the world, or elsewhere on what it
    /// moves with. It slides there within the next tick, or jumps when that is
    /// too far for one.
    pub fn move(self: *System, handle: Handle, place: Place) bool {
        const instance = self.find(handle) orelse return false;
        if (instance.over) return false;
        if (finite(place.position)) instance.on.position = place.position;
        instance.on.turned = unitTurn(place.turned);
        return true;
    }

    /// Point `handle` at `target`. `since` is the world's revision now: an
    /// entity born after it is not the one that is meant.
    pub fn aimAt(self: *System, handle: Handle, target: Target, since: u64) bool {
        const instance = self.find(handle) orelse return false;
        if (instance.over) return false;
        instance.target = target;
        instance.aimed = since;
        return true;
    }

    /// Jump to `seconds` of its own time, forwards or back: the picture it has
    /// there when it stood still where it is now. A looping one keeps its
    /// place in the loop. One that ended a moment ago plays again; one that
    /// was told to be gone at once does not.
    pub fn seek(self: *System, handle: Handle, seconds: f32) bool {
        const instance = self.find(handle) orelse return false;
        if (instance.cut) return false;
        self.seekIn(instance, seconds);
        return true;
    }

    pub fn seekIn(self: *System, instance: *Instance, seconds: f32) void {
        const wanted = if (std.math.isFinite(seconds)) std.math.clamp(seconds, 0, 3600) else 0;
        self.restart(instance, compile_mod.stepsOf(wanted));
    }

    fn restart(self: *System, instance: *Instance, steps: u32) void {
        for (&instance.emitters) |*state| state.birth = .{};
        instance.jumps += 1;
        instance.told_from = 0;
        instance.marks = @splat(.{});
        instance.marked = 0;
        instance.steps = 0;
        instance.begins = 0;
        instance.owed = 0;
        instance.over = false;
        instance.lingered = 0;
        if (instance.stopped) |at| instance.stopped = @min(at, steps);
        self.skipTo(instance, steps);
        if (!self.again) self.showJump(instance);
    }

    /// What is seen and heard of `instance` jumps to where it is in its own
    /// time, or back from a jump that a rollback took back.
    fn showJump(self: *System, instance: *Instance) void {
        instance.heard = if (instance.jumps > instance.jumps_shown) instance.silent else instance.steps;
        instance.jumps_shown = instance.jumps;
        played.forget(self, instance);
        // One that was over has given its places back.
        _ = self.fitPlaces(instance) catch false;
        for (&instance.emitters) |*state| @memset(state.particles, .{});
        startAfresh(instance);
    }

    /// The floating origin moved: everything is `by` further.
    pub fn shiftOrigin(self: *System, by: [3]f32) void {
        for (&self.origin, by) |*lane, step| lane.* += step;
        for (self.happened.items) |*one| shift(&one.place.position, by);
        for (self.instances.items) |instance| shiftOne(instance, by);
        for (self.aside.items) |instance| shiftOne(instance, by);
    }

    fn shiftOne(instance: *Instance, by: [3]f32) void {
        if (instance.entity == null) shift(&instance.on.position, by);
        shift(&instance.place.position, by);
        shift(&instance.began, by);
        shift(&instance.aim, by);
        if (instance.target == .place) shift(&instance.target.place, by);
        for (instance.track) |*kept| {
            shift(kept.place[0..3], by);
            shift(kept.target[0..3], by);
            kept.target[3] += by[1];
        }
        for (&instance.marks) |*left| shift(&left.place.position, by);
        for (instance.variant.compiled.emitters, instance.emitters[0..instance.variant.compiled.emitters.len]) |*emitter, *state| {
            if (emitter.params.places[3] & params.flag_effect_space != 0) continue;
            for (state.particles) |*particle| shift(&particle.position, by);
            for (state.trail) |*place| shift(place, by);
        }
        // What a renderer holds is where it was: it starts from the record.
        instance.layout +%= 1;
    }

    fn shift(place: *[3]f32, by: [3]f32) void {
        for (place, by) |*lane, step| lane.* += step;
    }

    /// Files changed: what plays them takes the new one up at the moment it
    /// is at. A file that no longer reads leaves what plays alone.
    pub fn followFiles(self: *System) void {
        if (self.revision == self.library.revision) return;
        self.revision = self.library.revision;
        self.told = .{};
        for (self.instances.items) |instance| {
            if (instance.over or !instance.variant.entry.stale) continue;
            const entry = self.library.get(instance.variant.name()) orelse continue;
            self.takeUp(instance, entry) catch log.warn("effect {s}: out of memory for its new look", .{entry.name});
        }
    }

    fn takeUp(self: *System, instance: *Instance, entry: *library_mod.Entry) error{OutOfMemory}!void {
        var values: Values = .{};
        const old = instance.variant;
        for (old.values.list, 0..) |value, index| {
            const held = value orelse continue;
            // The new file may have dropped the setting.
            settings_mod.set(&values, entry.definition, old.definition.settings[index].name.slice(), held) catch {};
        }
        const variant = try self.library.hold(entry, &values);
        {
            errdefer self.library.release(variant);
            // Until there is a record that has room for it, it keeps the old.
            try self.widen(instance, variant);
        }
        instance.variant = variant;
        self.library.release(old);
        sow(instance);
        // Places of the one and emitters of the other: that cannot be shown.
        errdefer self.stopInstance(instance, .now);
        _ = try self.fitPlaces(instance);
        self.restart(instance, instance.steps);
    }

    // ─── The clock ───────────────────────────────────────────────────────────

    /// One tick of the game, `seconds` long: everything follows what it is on
    /// and makes the steps it owes.
    pub fn tick(self: *System, hooks: *const Hooks, seconds: f32) void {
        if (!self.again) self.followFiles();
        for (self.instances.items) |instance| if (instance.cause == null) self.live(instance, hooks, seconds);
        if (!self.again) {
            rewind.agree(self, hooks);
            // What a particle plays joins at the end, and has its turn as well.
            var index: usize = 0;
            while (index < self.instances.items.len) : (index += 1) {
                const instance = self.instances.items[index];
                // (Nobody can ask about those: they skip what runs again.)
                if (instance.cause != null) self.live(instance, hooks, seconds);
                self.show(instance, hooks);
            }
        }
        self.sweep(hooks);
    }

    /// Everything where it is now, no time passing: a game that stands still,
    /// a level that is being built.
    pub fn settle(self: *System, hooks: *const Hooks) void {
        self.again = false;
        self.followFiles();
        rewind.agree(self, hooks);
        var index: usize = 0;
        while (index < self.instances.items.len) : (index += 1) {
            const instance = self.instances.items[index];
            if (instance.over) {
                instance.lingered += 1;
                self.rest(instance);
                continue;
            }
            const before = instance.place;
            self.look(instance, hooks);
            // Moved by hand, it is seen as if it had always stood there.
            if (instance.steps > 0 and !std.meta.eql(before, instance.place)) self.restart(instance, instance.steps);
            instance.jumped = false;
            instance.unseen = false;
            instance.heard = instance.steps;
            played.follow(self, instance, true);
        }
        self.sweep(hooks);
    }

    /// One tick of `instance`: where it is now, and the steps it owes.
    fn live(self: *System, instance: *Instance, hooks: *const Hooks, seconds: f32) void {
        if (instance.over) {
            instance.lingered += 1;
            return;
        }
        self.look(instance, hooks);
        self.advance(instance, seconds);
    }

    /// What is new of `instance` for whoever watches: its start in the event
    /// trace, the sounds of the steps it has made since they last looked, and
    /// what its particles play. The game never hears of any of it.
    fn show(self: *System, instance: *Instance, hooks: *const Hooks) void {
        // One that began and ended in frames that ran again had a bang all the
        // same; one that was called off before anybody saw it had none.
        const seen = instance.over and instance.lingered > 0 and !instance.unseen and instance.heard >= instance.steps;
        if (!seen and !instance.cut) {
            if (instance.unseen and instance.cause == null) if (hooks.started) |tell| tell(hooks.ctx, instance);
            if (instance.jumps != instance.jumps_shown) self.showJump(instance);
            makeSounds(instance, hooks);
            played.follow(self, instance, false);
        }
        instance.unseen = false;
        if (instance.stopped != null) hush(instance, hooks);
        if (instance.over and instance.lingered > 0) self.rest(instance);
    }

    /// What is over waits a while, for whoever may bring it back: its record
    /// alone, from which its particles can be made again.
    fn rest(self: *System, instance: *Instance) void {
        for (&instance.emitters) |*state| {
            self.pool.give(Particle, state.particles);
            self.pool.give([3]f32, state.trail);
            state.particles = &.{};
            state.trail = &.{};
        }
        instance.simulated = 0;
    }

    /// Forget what has been over for a while.
    fn sweep(self: *System, hooks: *const Hooks) void {
        var kept: usize = 0;
        for (self.instances.items) |instance| {
            if (instance.over) hush(instance, hooks);
            if (instance.over and instance.lingered >= linger_ticks) {
                self.free(instance);
                continue;
            }
            self.instances.items[kept] = instance;
            kept += 1;
        }
        self.instances.shrinkRetainingCapacity(kept);
    }

    /// Where what it follows is now.
    pub fn look(self: *System, instance: *Instance, hooks: *const Hooks) void {
        var place = instance.on;
        if (instance.entity) |entity| if (hooks.place) |ask| {
            if (ask(hooks.ctx, entity, instance.bone.slice(), instance.born)) |under| {
                place = under.of(instance.on);
            } else {
                // It is gone: what it left finishes where it was.
                instance.entity = null;
                instance.on = instance.place;
                place = instance.place;
                self.stopInstance(instance, .let_go);
            }
        };
        if (!finite(place.position)) place = instance.place;
        const moved = distance(place.position, instance.place.position);
        // The first look finds it; how fast that place moves is known from the
        // second on.
        if (instance.looked and smooth_motion.isTeleport(moved, instance.moved)) instance.jumped = true;
        instance.moved = if (instance.looked) moved else std.math.inf(f32);
        if (!instance.looked) instance.began = place.position;
        instance.looked = true;
        instance.place = .{ .position = place.position, .turned = unitTurn(place.turned) };
        instance.aim = self.aimOf(instance, hooks);
        instance.wind = windOf(instance, hooks);
        if (instance.begins > 0) {
            const begins = instance.begins;
            instance.begins = 0;
            self.skipTo(instance, begins);
        }
    }

    fn windOf(instance: *const Instance, hooks: *const Hooks) [3]f32 {
        if (instance.variant.compiled.still_in_wind or !(instance.weather_wind > 0)) return .{ 0, 0, 0 };
        var wind = (hooks.wind orelse return .{ 0, 0, 0 })(hooks.ctx, instance.place.position);
        if (!finite(wind)) return .{ 0, 0, 0 };
        for (&wind) |*lane| lane.* *= instance.weather_wind;
        return wind;
    }

    fn aimOf(self: *System, instance: *const Instance, hooks: *const Hooks) [3]f32 {
        _ = self;
        switch (instance.target) {
            .none => {},
            .place => |place| if (finite(place)) return place,
            .entity => |entity| if (hooks.place) |ask| if (ask(hooks.ctx, entity, "", instance.aimed)) |under| return under.position,
        }
        if (instance.target == .entity and instance.steps > 0) return instance.aim;
        const own = instance.definition().target;
        const scale = instance.scale();
        return instance.place.of(.{ .position = .{ own[0] * scale, own[1] * scale, own[2] * scale } }).position;
    }

    /// Make the steps `seconds` of the game are.
    fn advance(self: *System, instance: *Instance, seconds: f32) void {
        const passed = seconds * instance.rate() * params.steps_per_second;
        instance.owed += if (std.math.isFinite(passed)) @max(passed, 0) else 0;
        // A sixtieth in an f32 is a hair short of one step.
        const whole = @floor(instance.owed + 0.001);
        const due: u32 = @intFromFloat(std.math.clamp(whole, 0, 100_000));
        instance.owed = @max(instance.owed - whole, 0);
        // What is too much for one tick is skipped, not lived through.
        const skipped = due -| most_steps_a_tick;
        if (skipped > 0) self.skipTo(instance, instance.steps +| skipped);
        const steps = due - skipped;
        const last: Place = if (instance.steps == 0) instance.place else .{
            .position = instance.trackAt(instance.steps - 1).place[0..3].*,
            .turned = instance.trackAt(instance.steps - 1).turned,
        };
        const from = if (instance.jumped) instance.place else last;
        for (0..steps) |nth| {
            const share = @as(f32, @floatFromInt(nth + 1)) / @as(f32, @floatFromInt(steps));
            const place: Place = .{
                .position = instance_mod.mix(from.position, instance.place.position, share),
                .turned = instance_mod.turnBetween(from.turned, instance.place.turned, share),
            };
            self.record(instance, place, instance.jumped and nth == 0);
            if (instance.over) break;
        }
        if (steps > 0) instance.jumped = false;
    }

    /// Write down one step at `place` and count what is born in it.
    pub fn record(self: *System, instance: *Instance, place: Place, jumped: bool) void {
        const step = instance.steps;
        const mask = instance.track.len - 1;
        const first = step == 0;
        const goes_on = if (instance.stopped) |at| step < at else true;
        const before: [3]f32 = if (jumped or first) place.position else instance.track[(step - 1) & mask].place[0..3].*;
        const moved = distance(place.position, before);
        var velocity: [3]f32 = undefined;
        for (&velocity, place.position, before) |*lane, now, then| lane.* = (now - then) * params.steps_per_second;
        const wind = instance.windOn();
        instance.track[step & mask] = .{
            .place = .{ place.position[0], place.position[1], place.position[2], instance.scale() },
            .turned = place.turned,
            .velocity = .{ velocity[0], velocity[1], velocity[2], @floatFromInt(@intFromBool(jumped)) },
            .target = .{ instance.aim[0], instance.aim[1], instance.aim[2], place.position[1] },
        };
        if (instance.winds.len > 0) instance.winds[step & (instance.winds.len - 1)] = .{ wind[0], wind[1], wind[2], 0 };
        const compiled = instance.variant.compiled;
        for (compiled.emitters, 0..) |*emitter, index| {
            const state = &instance.emitters[index];
            const made = if (emitter.parent != null or !goes_on) 0 else emitter.birth.take(&state.birth, step, state.seed, moved / instance.scale());
            state.birth.serial +%= made;
            instance.serials[index * instance.track.len + (step & mask)] = state.birth.serial;
        }
        if (goes_on) leaveMarks(instance, step, place);
        instance.steps = step +| 1;
        // What a particle plays goes once through, also when it would go on.
        if (instance.cause != null and instance.definition().loop and instance.steps >= compiled.length) self.stopInstance(instance, .let_go);
        if (instance.steps >= endOf(instance)) instance.over = true;
    }

    /// The marks whose moment `step` is stay where the effect is now.
    fn leaveMarks(instance: *Instance, step: u32, place: Place) void {
        const definition = instance.definition();
        const within = if (definition.loop) step % instance.variant.compiled.length else step;
        for (definition.decals, 0..) |*part, index| {
            if (compile_mod.stepsOf(part.at) != within) continue;
            instance.marks[instance.marked % instance_mod.most_marks] = .{ .step = step +| 1, .part = @intCast(index), .place = instance.placeOf(part.where, place, instance.aim), .size = instance.scale() };
            instance.marked +%= 1;
        }
    }

    /// The step an instance is over at.
    fn endOf(instance: *const Instance) u32 {
        const compiled = instance.variant.compiled;
        const own_end = compiled.duration(instance.definition().loop);
        const at = instance.stopped orelse return own_end;
        const fading = compile_mod.stepsOf(instance_mod.fade_seconds) + 1;
        return @min(own_end, at +| @max(compiled.hold, fading));
    }

    /// Up to `steps` without living through it: standing still where it is, no
    /// sounds. What is born is counted all the same.
    fn skipTo(self: *System, instance: *Instance, steps: u32) void {
        while (instance.steps < steps and !instance.over) self.record(instance, instance.place, false);
        instance.silent = instance.steps;
    }

    /// Start the sounds of the steps `instance` has made since the last time,
    /// but for those whose moment is long past, and move what goes on.
    fn makeSounds(instance: *Instance, hooks: *const Hooks) void {
        const sounds = instance.definition().sounds;
        const first = @max(instance.heard, instance.silent);
        instance.heard = @max(instance.heard, instance.steps);
        if (instance.quiet or sounds.len == 0) return;
        const end = @min(instance.steps, instance.stopped orelse instance.steps);
        const since_end = @as(f32, @floatFromInt(instance.lingered)) * params.step_seconds;
        // Half a step: a sixtieth in an f32 is a hair off.
        const most_late = late_sound_seconds + 0.5 * params.step_seconds;
        if (hooks.sound) |start| for (first..@max(first, end)) |number| {
            const step: u32 = @intCast(number);
            const late = @as(f32, @floatFromInt(instance.steps - 1 - step)) * params.step_seconds / @max(instance.rate(), 1e-3) + since_end;
            if (late <= most_late) startSounds(instance, hooks.ctx, start, step);
        };
        if (hooks.sound_at) |move_sound| for (sounds, instance.sounds[0..sounds.len]) |*part, *id| {
            if (!isSound(id.*)) continue;
            if (!move_sound(hooks.ctx, id.*, instance.place.position, part.reach)) id.* = 0;
        };
    }

    /// Start the sounds whose moment `step` is.
    fn startSounds(instance: *Instance, ctx: *anyopaque, start: *const fn (ctx: *anyopaque, call: *const SoundCall) ?u32, step: u32) void {
        const within = if (instance.definition().loop) step % instance.variant.compiled.length else step;
        for (instance.definition().sounds, 0..) |*part, index| {
            if (part.clip.len == 0) continue;
            const at = compile_mod.stepsOf(part.at);
            if (part.loop) {
                // One that goes on is started once, and asks again while
                // nobody is near enough to hear it.
                if (step < at) continue;
                const at_once = instance.sounds[index] == ended_sound;
                if (at_once) instance.sounds[index] = 0;
                if (instance.sounds[index] != 0 or (!at_once and (step - at) % ask_again_steps != 0)) continue;
            } else if (within != at) continue;
            const which: u32 = @intCast(index);
            const id = start(ctx, &.{
                .clip = part.clip.slice(),
                .volume = part.volume.at(random.number(instance.seed, step, 48 + 2 * which)),
                .pitch = part.pitch.at(random.number(instance.seed, step, 49 + 2 * which)),
                .bus = part.bus.slice(),
                .position = instance.place.position,
                .reach = part.reach,
                .loop = part.loop,
            }) orelse continue;
            if (part.loop) instance.sounds[index] = if (id == 0) no_sound else id;
        }
    }

    /// End the sounds that would go on for ever.
    pub fn hush(instance: *Instance, hooks: *const Hooks) void {
        const end = hooks.sound_stop orelse return;
        for (&instance.sounds) |*id| {
            if (!isSound(id.*)) continue;
            end(hooks.ctx, id.*);
            id.* = ended_sound;
        }
    }

    /// Whether `id` names a sound that is on.
    fn isSound(id: u32) bool {
        return id != 0 and id != no_sound and id != ended_sound;
    }

    // ─── The processor's particles ───────────────────────────────────────────

    /// The most places on bones a step reads.
    const max_points = 512;

    /// Bring the particles the processor runs up to `steps`: from where they
    /// are, or from as far back as anything alive now can have started. What
    /// happens to those that play an effect then is written down once.
    pub fn catchUp(self: *System, instance: *Instance, hooks: *const SimHooks) void {
        const compiled = instance.variant.compiled;
        var any = false;
        var afresh = false;
        for (compiled.emitters, instance.emitters[0..compiled.emitters.len]) |*emitter, *state| {
            any = any or emitter.on_processor;
            // There was no memory for them: it plays without.
            if (emitter.on_processor and state.particles.len != state.places) return;
            // Its trails were written at other steps than they are read at.
            afresh = afresh or state.trail_every != emitter.trail_every;
        }
        if (!any or instance.steps == 0 or instance.simulated == instance.steps and !afresh) return;
        // They are ahead of it: a rollback has it begin a little later.
        afresh = afresh or instance.simulated > instance.steps;
        var surfaces: [definition_mod.max_parts]Surface = undefined;
        for (compiled.emitters, instance.definition().emitters, surfaces[0..compiled.emitters.len], 0..) |*emitter, *from, *slot, index| {
            slot.* = .{ .points = .{ .list = &.{} } };
            if (!emitter.on_processor or from.shape.kind != .mesh) continue;
            const ask = hooks.surface orelse continue;
            slot.* = ask(hooks.surface_ctx, instance, index);
            if (slot.* == .pending) return;
        }
        const oldest = @max(instance.oldestStep(), instance.steps -| if (instance.told == 0) instance.recall else compiled.hold);
        var step = instance.simulated;
        if (afresh or step < oldest) {
            for (&instance.emitters) |*state| @memset(state.particles, .{});
            for (compiled.emitters, instance.emitters[0..compiled.emitters.len]) |*emitter, *state| state.trail_every = emitter.trail_every;
            step = oldest;
        }
        var points: [max_points]params.SurfacePoint = undefined;
        var noted: [played.most_a_step]sim.Event = undefined;
        while (step < instance.steps) : (step += 1) {
            for (compiled.order) |index| {
                const emitter = &compiled.emitters[index];
                if (!emitter.on_processor) continue;
                const state = &instance.emitters[index];
                var own = instance.emitterOf(index);
                const now = instance.stepOf(index, step);
                const from = &instance.definition().emitters[index];
                const starts: []const params.SurfacePoint = switch (from.shape.kind) {
                    .skeleton => points[0..if (now.birth[1] > 0) bonesOf(instance, from, &now, hooks, &points) else 0],
                    .mesh => surfaces[index].points.list,
                    else => &.{},
                };
                if (from.shape.kind == .mesh) for (own.extent[0..3], surfaces[index].points.scale) |*lane, scale| {
                    lane.* *= scale;
                };
                var events: sim.Events = .{ .on = if (from.plays) |*plays| plays.on else .hit, .list = &noted };
                sim.run(&.{
                    .emitter = &own,
                    .table = &emitter.table,
                    .step = &now,
                    .parent = if (emitter.parent) |above| instance.emitters[above].particles else &.{},
                    .points = starts,
                    .raycast = hooks.raycast,
                    .events = if (from.plays != null and step >= instance.told) &events else null,
                }, state.particles);
                if (events.count > 0) played.note(self, instance, index, step, &now, noted[0..events.count]);
                if (emitter.trail_every > 0 and step % emitter.trail_every == 0) noteTrails(state, step / emitter.trail_every);
            }
        }
        instance.simulated = instance.steps;
        instance.told = @max(instance.told, instance.steps);
    }

    /// Write down where every particle of `state` is, as place `number` of its
    /// trail.
    fn noteTrails(state: *instance_mod.EmitterState, number: u32) void {
        const column = number % params.trail_samples;
        for (state.particles, 0..) |*particle, place| {
            if (particle.isAlive()) state.trail[place * params.trail_samples + column] = particle.position;
        }
    }

    /// Where the bones are, in the effect's own directions and size.
    fn bonesOf(instance: *const Instance, from: *const definition_mod.Emitter, step: *const params.Step, hooks: *const SimHooks, points: []params.SurfacePoint) usize {
        const ask = hooks.bones orelse return 0;
        const entity = instance.entity orelse return 0;
        const found = @min(ask(hooks.ctx, entity, from.shape.bones.slice(), points), points.len);
        const shrink: @Vector(4, f32) = @splat(1 / step.place[3]);
        for (points[0..found]) |*point| {
            const away: @Vector(4, f32) = .{ point.position[0] - step.place[0], point.position[1] - step.place[1], point.position[2] - step.place[2], 0 };
            const inside = sim.unrotate(step.turned, away) * shrink;
            point.position = .{ inside[0], inside[1], inside[2] };
        }
        return found;
    }
};

test {
    _ = @import("system_tests.zig");
}
