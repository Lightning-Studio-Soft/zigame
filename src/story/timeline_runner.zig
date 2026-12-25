//! **What a time line does to the world, step by step** (docs/STORY.md →
//! "Playing one"). Twice in a step of the game:
//!
//!   - `advance`, before physics: the clock moves, what it goes over is told
//!     (events, sounds, who comes and goes), and every key, clip, effect and
//!     piece of music is put where the new time says;
//!   - `film`, after everything has moved: the camera takes its picture of where
//!     people are now, and what a key holds is put back where physics or a script
//!     moved it.
//!
//! All of it is worked out from the plan and the clock each time. What the last
//! step left is remembered in the `Timeline` itself, in the world, so a rollback
//! and a rewind bring it back too; this struct holds files and scratch only, and
//! nothing the game's state depends on.
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const particles = @import("../particles/particles.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const cache_mod = @import("timeline_cache.zig");
const cast_mod = @import("timeline_cast.zig");
const clip_track = @import("clip_track.zig");
const eval = @import("timeline_eval.zig");
const field_key = @import("field_key.zig");
const FieldDescriptor = @import("../ecs/component_meta.zig").FieldDescriptor;
const film_falls = @import("film_falls.zig");
const film_stage = @import("film_stage.zig");
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const talk_control = @import("talk_control.zig");
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Plan = plan_mod.Plan;
const Placed = plan_mod.Placed;
const Step = eval.Step;
const Timeline = components.Timeline;
const Belongs = cast_mod.Belongs;
const Lit = cast_mod.Lit;

/// The events a time line tells about itself: `zigame.on(name, …)`, a
/// reaction's `custom` event. `number` is 1 on an end that was skipped to.
pub const start_event = "timeline_start";
pub const end_event = "timeline_end";
pub const stop_event = "timeline_stop";

/// Something only the host of the world can do.
pub const Cue = union(enum) {
    sound: Sound,
    /// Whether a screen is up now. Asked every step it is on: what the player
    /// or a rollback did to it meanwhile is the host's to know.
    screen: struct { name: []const u8, shown: bool },
    /// The picture jumps: nothing drawn may be mixed across it.
    cut,
    /// The camera has the picture from now on, and where it was until then is
    /// nothing it comes from.
    comes_on,
    /// Every sound of this time line stops: it was skipped, stopped or moved.
    silence,
    /// The voice of a conversation's line stops: the line is over.
    line_over,
    /// Its screens come down: it is over.
    over,
    /// A keyed body rests: what it fell or was pushed with is not kept, and an
    /// agent does not go its own way.
    rest: Entity,
    /// Somebody of a conversation, who stands while it is on.
    speaks: Entity,

    pub const Sound = struct {
        file: []const u8,
        volume: f32,
        pitch: f32,
        bus: file_mod.Bus,
        /// Heard from where this is; from everywhere when null.
        from: ?Entity,
        /// A conversation's, not a time line's.
        talk: bool = false,
    };
};

/// What the runner asks of the host of the world.
pub const Hooks = struct {
    ctx: *anyopaque,
    cue: *const fn (ctx: *anyopaque, owner: Entity, cue: Cue) void,
    /// Put a prefab in the world and answer its root; null when it can't be.
    spawn: ?*const fn (ctx: *anyopaque, prefab: []const u8) ?Entity = null,
    /// The time lines that play as soon as a prefab is there, one after the other.
    plays: ?*const fn (ctx: *anyopaque, prefab: []const u8, index: usize) ?[]const u8 = null,
    /// Start a talk; false when it can't be.
    talk: ?*const fn (ctx: *anyopaque, owner: Entity, name: []const u8) bool = null,
    /// Metres from one place towards another to the wall between them.
    wall: ?*const fn (ctx: *anyopaque, from: [3]f32, to: [3]f32) ?f32 = null,
    /// How big a model is.
    models: ?model_bounds.Lookup = null,
    /// Where the face on one is.
    face: ?film_stage.FaceOf = null,
};

/// The world one step is about.
pub const Frame = struct {
    runner: *Runner,
    world: *World,
    registry: *const component_registry.ComponentRegistry,
    bus: *event_bus.Bus,
    hooks: Hooks,
    dt: f32,
    /// In a match a skip is a jump: nobody's machine may run ahead.
    match: bool = false,
    /// This machine is a guest in a match its host decides: a replicated time
    /// line goes by the host's clock, and what it tells the game the host tells.
    guest: bool = false,
    /// The time line's first step after a saved game was loaded.
    loaded: bool = false,

    fn cue(self: *const Frame, owner: Entity, what: Cue) void {
        self.hooks.cue(self.hooks.ctx, owner, what);
    }

    fn follows(self: *const Frame, entity: Entity) bool {
        return self.guest and self.world.hasComponent(entity, components.Replicated);
    }

    fn who(self: *const Frame, name: []const u8) ?Entity {
        const found = self.runner.cast.find(name) orelse return null;
        return if (self.world.isAlive(found)) found else null;
    }

    /// Whether the save that was loaded holds `actor` itself: they are where it says,
    /// not where a time line that was over by then had left them.
    fn isSaved(self: *const Frame, actor: Entity) bool {
        if (!self.loaded) return false;
        const mark = self.world.getComponent(actor, components.Persist) orelse return false;
        return mark.active;
    }

    fn whoHook(self: *const Frame) field_key.Who {
        return .{ .ctx = self, .find = struct {
            fn find(ctx: *const anyopaque, name: []const u8) ?Entity {
                const frame: *const Frame = @ptrCast(@alignCast(ctx));
                return frame.who(name);
            }
        }.find };
    }
};

pub const Runner = struct {
    allocator: Allocator,
    cache: cache_mod.Cache,
    cast: cast_mod.Cast = .{},
    /// Where each track's field is, a list for each plan.
    places: std.AutoHashMapUnmanaged(*const Plan, []const ?field_key.Place) = .empty,
    /// The cache's generation `places` was made from.
    places_generation: u32 = 0,
    order: std.ArrayList(Entity) = .empty,
    /// Scratch, a number for each name of a plan, and one for each screen.
    until: std.ArrayList(f64) = .empty,
    up: std.ArrayList(bool) = .empty,
    /// What was warned about, once.
    warned: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(allocator: Allocator, root: []const u8) Runner {
        return .{ .allocator = allocator, .cache = .init(allocator, root) };
    }

    pub fn deinit(self: *Runner) void {
        self.forgetPlaces();
        self.places.deinit(self.allocator);
        self.cast.deinit(self.allocator);
        self.order.deinit(self.allocator);
        self.until.deinit(self.allocator);
        self.up.deinit(self.allocator);
        self.warned.deinit(self.allocator);
        self.cache.deinit();
    }

    /// The time lines of `world`, lowest id first: the order they are played in.
    fn timelines(self: *Runner, world: *const World) []const Entity {
        self.order.clearRetainingCapacity();
        self.order.appendSlice(self.allocator, world.entitiesWith(Timeline)) catch return &.{};
        std.mem.sort(Entity, self.order.items, {}, std.sort.asc(Entity));
        return self.order.items;
    }

    fn placesOf(self: *Runner, frame: *const Frame, plan: *const Plan) []const ?field_key.Place {
        if (self.places_generation != self.cache.generation) {
            self.forgetPlaces();
            self.places_generation = self.cache.generation;
        }
        if (self.places.get(plan)) |known| return known;
        const list = self.allocator.alloc(?field_key.Place, plan.tracks.len) catch return &.{};
        for (plan.tracks, list) |track, *place| {
            var diag: file_mod.Diag = .{};
            place.* = field_key.find(frame.registry, track.component, track.field, &diag);
            if (place.* == null) log.warn("{s}: {s}", .{ plan.files[0], diag.message() });
        }
        self.places.put(self.allocator, plan, list) catch {
            self.allocator.free(list);
            return &.{};
        };
        return list;
    }

    fn forgetPlaces(self: *Runner) void {
        var lists = self.places.valueIterator();
        while (lists.next()) |list| self.allocator.free(list.*);
        self.places.clearRetainingCapacity();
    }

    /// Say something about a time line once.
    fn warnOnce(self: *Runner, plan: *const Plan, comptime format: []const u8, args: anytype) void {
        var buffer: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch format;
        self.warnFirst(plan, text, "{s}", .{text});
    }

    /// The same for `what` may be true of hundreds of its rows: it is said of the first.
    fn warnFirst(self: *Runner, plan: *const Plan, what: []const u8, comptime format: []const u8, args: anytype) void {
        const key = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, plan.files[0]), what);
        const slot = self.warned.getOrPut(self.allocator, key) catch return;
        if (!slot.found_existing) log.warn("{s}: " ++ format, .{plan.files[0]} ++ args);
    }
};

/// Whether the world has a time line, or somebody or something one left.
pub fn isUsed(world: *const World) bool {
    return world.entitiesWith(Timeline).len > 0 or world.entitiesWith(Belongs).len > 0 or world.entitiesWith(Lit).len > 0;
}

// ─── Before physics: the clock ───────────────────────────────────────────────

/// Move every clock on by a step and make the world what the new time says.
pub fn advance(frame: *const Frame) void {
    sendLeftBehind(frame);
    for (frame.runner.timelines(frame.world)) |entity| play(frame, entity);
}

fn play(frame: *const Frame, entity: Entity) void {
    const world = frame.world;
    const seen = world.getComponent(entity, Timeline) orelse return;
    const was_on = seen.seen_state == .playing or seen.seen_state == .paused;
    // Nobody is who they were for the time line before this one.
    frame.runner.cast.forget();
    if (seen.state == .stopped) {
        if (!was_on) return;
        const known = frame.runner.cache.get(seen.getFile());
        if (known) |plan| gather(frame, entity, plan);
        end(frame, entity, known, .stopped);
        if (!frame.follows(entity)) frame.bus.emitNamed(.custom, stop_event, entity, 0);
        return;
    }
    if (seen.state == .done and seen.seen_state == .done and seen.time == seen.seen_time) return;
    const plan = frame.runner.cache.get(seen.getFile()) orelse {
        // The file is gone or broken: nothing of it may stay behind.
        if (was_on) end(frame, entity, null, .stopped);
        return;
    };
    gather(frame, entity, plan);
    var line = world.getComponentMut(entity, Timeline) orelse return;

    const signature = std.hash.Wyhash.hash(frame.runner.cache.digestOf(line.getFile()), line.getFile());
    const guest = frame.follows(entity);
    var first = frame.*;
    first.loaded = line.loaded;
    line.loaded = false;
    if (!was_on) line.began = 0;
    // Set to play where it ends, by the scene or after it had come to its end: from
    // the start. One that waits there for somebody to finish speaking is a saved one.
    const at_end = line.time == if (line.speed < 0) 0 else plan.length;
    const is_ours = !guest and !line.waiting and (line.seen_time < 0 or line.time == line.seen_time);
    if (is_ours and line.state == .playing and line.seen_state != .playing and at_end) line.restart(plan.length);
    const goal = eval.snap(line.time, plan.length);
    const from = if (guest and was_on) line.seen_time else goal;
    // Moved by somebody else: a jump, a load, another file.
    const reread = was_on and line.seen_file != signature;
    const goes_on = was_on and !reread;
    const way: Way = if (guest) wayOf(line, if (goes_on) from else null, goal, plan.length) else if (goes_on and line.time == line.seen_time) .goes_on else .jumps;
    const moved = way == .jumps or way == .begins;
    // Another file, or the file changed: its rows are not who came by them,
    // and what it has on and up is something else.
    if (reread) {
        sendEverybody(frame, entity);
        putOut(world, entity);
        frame.cue(entity, .over);
        line = world.getComponentMut(entity, Timeline) orelse return;
    }

    if (line.state == .done) {
        // Its end came from the host, a save or the scene: what there was to
        // tell is told when it was on, and the world is what it left.
        if (!moved) tell(frame, entity, plan, .{ .from = from, .to = goal, .last = goal >= from });
        putRight(&first, entity, plan, goal, .ended);
        hold(&first, entity, plan, goal, 0, true, if (moved) null else from);
        end(&first, entity, plan, .done);
        line = world.getComponentMut(entity, Timeline) orelse return;
        line.time = goal;
        remember(line, signature);
        return;
    }

    if (moved) putRight(&first, entity, plan, if (way == .begins) startOf(line, plan.length) else goal, if (line.state == .playing) .playing else .standing);
    line = world.getComponentMut(entity, Timeline) orelse return;
    // What it waits for may be over, or gone.
    if (!guest and line.waiting) line.waiting = isSpoken(world, plan, goal);
    var clock: Clock = .{ .time = goal };
    if (guest) {
        clock.time = follow(frame, entity, plan, way, from, goal);
        line = world.getComponentMut(entity, Timeline) orelse return;
    } else if (line.state == .playing and !line.waiting) {
        clock = run(frame, entity, plan, goal, moved);
        line = world.getComponentMut(entity, Timeline) orelse return;
    }
    line.time = clock.time;
    remember(line, signature);
    const pace: f32 = if (line.state == .playing and !line.waiting) @abs(speedOf(line)) * frame.dt else 0;
    // Gone round to its start, all that is there is new.
    const last: ?f64 = if (moved) null else if (speedOf(line) < 0) std.math.inf(f64) else if (clock.time < from) null else from;
    hold(frame, entity, plan, clock.time, pace, moved, last);
    if (clock.ended) finish(frame, entity, plan);
}

/// How fast its clock goes. One that stands still can be skipped like any other:
/// its rest goes as it was made.
fn speedOf(line: *const Timeline) f32 {
    return if (line.skipping and line.speed == 0) 1 else line.speed;
}

const Clock = struct { time: f64, ended: bool = false };

/// Run the clock on from `start` by one step, telling what it goes over.
fn run(frame: *const Frame, entity: Entity, plan: *const Plan, start: f64, moved: bool) Clock {
    const line = frame.world.getComponent(entity, Timeline).?;
    const loop = line.loop;
    const skipping = line.skipping;
    const backwards = line.speed < 0;
    const stride: f64 = @as(f64, frame.dt) * speedOf(line);
    if (stride == 0) return .{ .time = start };
    // Jumped to its end, or to the next talk (a choice is not made for
    // anybody): in one step of the game, in many of the clock, so that what
    // the time line tells comes in the order it always does.
    const jumping = skipping and (line.skip == .jump or frame.match);
    const least = plan.length / most_leaps;
    var left: f64 = if (!jumping or @abs(stride) >= least) stride else if (backwards) -least else least;
    const leap = left;
    if (moved and start == if (backwards) plan.length else 0) frame.bus.emitNamed(.custom, start_event, entity, 0);

    var time = start;
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        const wanted = time + left;
        const there = if (backwards) wanted <= half_tick else wanted >= plan.length - half_tick;
        var part: Step = .{ .from = time, .to = eval.snap(wanted, plan.length), .last = there and !backwards, .first = backwards and time == plan.length };
        if (talkIn(plan, part)) |talk| {
            // The clock stops a tick after the talk began, so that it is not
            // started again when it runs on: every talk has a tick of its own.
            part.to = @min(talk.on + 1 / eval.ticks_per_second, plan.length);
            part.last = false;
            tell(frame, entity, plan, part);
            const spoken = if (frame.hooks.talk) |start_talk| start_talk(frame.hooks.ctx, entity, talk.row.talk) else false;
            const now = frame.world.getComponentMut(entity, Timeline) orelse return .{ .time = part.to };
            now.waiting = spoken and talk.row.wait;
            return .{ .time = part.to };
        }
        tell(frame, entity, plan, part);
        time = part.to;
        if (jumping and !there) {
            left = leap;
            continue;
        }
        if (!there) return .{ .time = time };
        // One of no length has nothing to go round.
        if (!loop or skipping or plan.length <= half_tick) return .{ .time = time, .ended = true };
        left = if (backwards) wanted else wanted - plan.length;
        time = if (backwards) plan.length else 0;
        if (rounds >= most_rounds) return .{ .time = time };
    }
}

const half_tick: f64 = 0.5 / eval.ticks_per_second;
/// Most times one step goes round a loop.
const most_rounds: usize = 8;
/// Most steps of the clock in a jump: 40 seconds are told as finely as played.
const most_leaps: f64 = 2400;

/// The first talk a step comes to. One at the very moment the step ends begins
/// with it and not with the next, or the picture of that moment would be seen
/// before it.
fn talkIn(plan: *const Plan, part: Step) ?*const Placed(file_mod.Talk) {
    // Backwards nobody says anything.
    if (part.backwards()) return null;
    const rows = eval.crossed(file_mod.Talk, plan.talks, .{ .from = part.from, .to = part.to, .last = true });
    return if (rows.len > 0) &rows[0] else null;
}

/// The conversation that began last by `time`, as the world has it now.
fn talkOf(world: *const World, plan: *const Plan, time: f64) ?Entity {
    const row = eval.passed(file_mod.Talk, plan.talks, time) orelse return null;
    return talk_control.find(world, row.row.talk);
}

fn isSpoken(world: *const World, plan: *const Plan, time: f64) bool {
    const talk = world.getComponent(talkOf(world, plan, time) orelse return false, components.Talk) orelse return false;
    return talk.state == .on;
}

/// Whether a time line that is being skipped waits for `talk` to be over.
pub fn isRushed(self: *Runner, world: *const World, talk: Entity) bool {
    for (world.entitiesWith(Timeline)) |entity| if (rushes(self, world, entity, talk)) return true;
    return false;
}

fn rushes(self: *Runner, world: *const World, entity: Entity, talk: Entity) bool {
    const line = world.getComponent(entity, Timeline) orelse return false;
    if (!line.skipping or !line.waiting or line.state != .playing) return false;
    const plan = self.cache.get(line.getFile()) orelse return false;
    return talkOf(world, plan, line.time) == talk;
}

/// The conversation has come to a question: whoever skipped is asked, and sees
/// what comes after.
pub fn endRush(self: *Runner, world: *World, talk: Entity) void {
    for (world.entitiesWith(Timeline)) |entity| {
        if (!rushes(self, world, entity, talk)) continue;
        const line = world.getComponentMut(entity, Timeline) orelse continue;
        line.skipping = false;
        line.forgetSkip();
    }
}

/// Tell what one stretch of the clock goes over.
fn tell(frame: *const Frame, entity: Entity, plan: *const Plan, part: Step) void {
    const guest = frame.follows(entity);
    const quiet = if (frame.world.getComponent(entity, Timeline)) |line| line.skipping else true;
    const backwards = part.backwards();
    // Whoever comes is there before anything is said about them.
    var changed = false;
    for (plan.actors, 0..) |*actor, row| {
        if (part.over(actor.on)) {
            if (backwards) dismiss(frame, entity, row, false) else _ = bring(frame, entity, plan, row);
            changed = true;
        }
        if (actor.until < plan.length and part.over(actor.until)) {
            if (backwards) _ = bring(frame, entity, plan, row) else dismiss(frame, entity, row, true);
            changed = true;
        }
    }
    if (changed) gather(frame, entity, plan);

    if (!guest) {
        const events = eval.crossed(file_mod.Event, plan.events, part);
        for (0..events.len) |index| {
            const event = &events[if (backwards) events.len - 1 - index else index];
            const about = if (event.row.entity.len > 0) frame.who(event.row.entity) orelse entity else entity;
            frame.bus.emitNamed(.custom, event.row.event, about, event.row.number);
        }
    }
    for (eval.crossed(file_mod.Effect, plan.effects, part)) |*effect| {
        if (effect.row.burst == 0) continue;
        const emitter = frame.who(effect.row.entity) orelse continue;
        if (playsOnce(frame, effect) and !frame.isSaved(emitter)) frame.world.getComponentMut(emitter, components.Effect).?.restart();
        burst(frame.world, emitter, effect.row.burst);
    }
    if (quiet) return;
    for (eval.crossed(file_mod.Sound, plan.sounds, part)) |*sound| {
        frame.cue(entity, .{ .sound = .{
            .file = sound.row.sound,
            .volume = sound.row.volume,
            .pitch = sound.row.pitch,
            .bus = sound.row.bus,
            .from = if (sound.row.entity.len > 0) frame.who(sound.row.entity) else null,
        } });
    }
    if (backwards) return;
    for (eval.crossed(file_mod.Line, plan.lines, part)) |*spoken| {
        if (spoken.row.voice.len == 0) continue;
        frame.cue(entity, .{ .sound = .{
            .file = spoken.row.voice,
            .volume = spoken.row.volume,
            .pitch = 1,
            .bus = .voice,
            .from = if (spoken.row.entity.len > 0) frame.who(spoken.row.entity) else null,
        } });
    }
}

/// Whether `effect` is a burst alone of an `Effect` (docs/EFFECTS.md). That
/// plays from its start and ends by itself: no time line holds it.
fn playsOnce(frame: *const Frame, effect: anytype) bool {
    if (effect.row.burst == 0 or (effect.row.@"for" orelse 1) > 0) return false;
    return frame.world.hasComponent(frame.who(effect.row.entity) orelse return false, components.Effect);
}

/// An emitter lets go of `count` particles at once. **The one place an effect
/// starts with a burst; `holdEffects` is the one that turns it on and off.**
fn burst(world: *World, emitter: Entity, count: u32) void {
    particles.burstAt(world, emitter, world_matrices.positionOf(world, emitter), count);
}

// ─── A guest's clock ─────────────────────────────────────────────────────────

/// Longest stretch, in seconds, a guest's clock is followed through: more is a jump.
const longest_follow: f64 = 0.5;

/// How the clock came from where the last step left it to where it is now.
const Way = enum {
    /// It has only begun, as far as this machine knows: from its start.
    begins,
    /// On, through all that lies between.
    goes_on,
    /// Past the end of a loop, and in at its start.
    goes_round,
    /// A little back from where a guest had let it run to: it waits there.
    waits,
    /// The same, and it stands: the guest stands where the host does.
    steps_back,
    /// Somewhere else.
    jumps,
};

/// `last`: where the last step left it, null when it was not on.
fn wayOf(line: *const Timeline, last: ?f64, goal: f64, length: f64) Way {
    if (last) |from| {
        const ahead = if (line.speed < 0) from - goal else goal - from;
        if (ahead >= 0 and ahead <= longest_follow) return .goes_on;
        if (ahead < 0 and line.loop and ahead + length <= longest_follow) return .goes_round;
        if (ahead < 0 and ahead >= -longest_follow) return if (line.state == .playing and !line.waiting) .waits else .steps_back;
    }
    // The first a guest hears of a film is a moment after it began.
    return if (line.state == .playing and @abs(goal - startOf(line, length)) <= longest_follow) .begins else .jumps;
}

/// Where it begins: at the end when it runs back.
fn startOf(line: *const Timeline, length: f64) f64 {
    return if (line.speed < 0) length else 0;
}

/// A guest's clock goes where the host's is, telling what lies on the way: the
/// time it has then.
fn follow(frame: *const Frame, entity: Entity, plan: *const Plan, way: Way, from: f64, goal: f64) f64 {
    switch (way) {
        .begins => {
            const line = frame.world.getComponent(entity, Timeline) orelse return goal;
            tellStretch(frame, entity, plan, startOf(line, plan.length), goal);
        },
        .goes_on => tellStretch(frame, entity, plan, from, goal),
        .goes_round => {
            const turn = if (goal < from) plan.length else 0;
            tellStretch(frame, entity, plan, from, turn);
            tellStretch(frame, entity, plan, plan.length - turn, goal);
        },
        .waits => return from,
        .steps_back, .jumps => {},
    }
    return goal;
}

/// A stretch as the host's own steps tell it: the very end counts for one that
/// arrives there, and for one that runs back from it.
fn tellStretch(frame: *const Frame, entity: Entity, plan: *const Plan, from: f64, to: f64) void {
    if (to == from) return;
    tell(frame, entity, plan, .{ .from = from, .to = to, .last = to > from and to == plan.length, .first = to < from and from == plan.length });
}

// ─── Put right ───────────────────────────────────────────────────────────────

const Standing = enum {
    /// It plays on from here: this very moment is told by the step to come.
    playing,
    /// It stands here.
    standing,
    /// It is over: only who stays is there.
    ended,
};

/// After a jump, a load or a late join: who is there is what it is at `time`.
/// Nothing is told, and nothing sounds again.
fn putRight(frame: *const Frame, entity: Entity, plan: *const Plan, time: f64, standing: Standing) void {
    frame.cue(entity, .silence);
    var buffer: [max_brought]Entity = undefined;
    for (broughtBy(frame.world, entity, &buffer)) |actor| {
        const mark = frame.world.getComponent(actor, Belongs) orelse continue;
        if (mark.row >= plan.actors.len or !isThere(&plan.actors[mark.row], plan, time, standing)) removeTree(frame.world, actor);
    }
    for (plan.actors, 0..) |*actor, row| {
        if (isThere(actor, plan, time, standing)) _ = bring(frame, entity, plan, row);
    }
    gather(frame, entity, plan);
}

fn isThere(actor: *const Placed(file_mod.Actor), plan: *const Plan, time: f64, standing: Standing) bool {
    if (actor.on > time or (standing == .playing and actor.on == time)) return false;
    if (standing == .ended) return actor.row.keep and actor.until >= plan.length;
    return time < actor.until or actor.until >= plan.length;
}

/// It has played to its end.
fn finish(frame: *const Frame, entity: Entity, plan: *const Plan) void {
    const line = frame.world.getComponentMut(entity, Timeline) orelse return;
    const skipped = line.skipping;
    line.skipping = false;
    line.waiting = false;
    line.forgetSkip();
    if (skipped) frame.cue(entity, .silence);
    if (line.hold) {
        line.state = .paused;
        line.seen_state = .paused;
    } else end(frame, entity, plan, .done);
    frame.bus.emitNamed(.custom, end_event, entity, if (skipped) 1 else 0);
}

/// Take away what is there for the time line alone. Its keys' last values stay.
fn end(frame: *const Frame, entity: Entity, plan: ?*const Plan, state: components.timeline_mod.State) void {
    var buffer: [max_brought]Entity = undefined;
    for (broughtBy(frame.world, entity, &buffer)) |actor| {
        const mark = frame.world.getComponent(actor, Belongs) orelse continue;
        // Who stays is the scene's own from here on.
        if (mark.keep) frame.world.removeComponent(actor, Belongs) else removeTree(frame.world, actor);
    }
    if (plan) |known| {
        for (known.effects) |*effect| {
            const emitter = frame.who(effect.row.entity) orelse continue;
            if (!frame.isSaved(emitter) and !playsOnce(frame, effect)) setEmitting(frame.world, entity, emitter, false);
        }
    }
    putOut(frame.world, entity);
    if (state == .done) if (plan) |known| restCamera(frame, entity, known);
    if (state == .stopped) frame.cue(entity, .silence);
    frame.cue(entity, .over);
    const line = frame.world.getComponentMut(entity, Timeline) orelse return;
    line.state = state;
    line.seen_state = state;
    line.seen_time = line.time;
    line.waiting = false;
    line.skipping = false;
    line.forgetSkip();
}

/// Its camera is off, and rests where the last picture of the file is taken
/// from: the same place whether all of the film was seen, a part or none.
fn restCamera(frame: *const Frame, entity: Entity, plan: *const Plan) void {
    if (plan.shots.len == 0) return;
    const world = frame.world;
    var set = stageOf(frame, plan);
    // Where an actor's head is depends on a cross-fade that a jump leaves out.
    set.face = null;
    const view = eval.pictureAt(plan, plan.length, set.stage()) orelse
        film_stage.viewOf(world, film_stage.playersCamera(world) orelse return) orelse return;
    film_stage.take(world, entity, view, world.getComponent(entity, Timeline).?.priority, .goes_on) catch return;
    restPicture(world, entity, false);
}

/// The picture is another camera's again.
fn restPicture(world: *World, entity: Entity, cut: bool) void {
    film_stage.rest(world, entity, cut);
    var lit: Lit = .of(world, entity);
    lit.films = false;
    lit.put(world, entity);
}

/// What the time line on `owner` has on goes off: the emitters it lit, whatever its
/// file calls them now, and its music. The picture goes back after everything has
/// moved (`film`).
fn putOut(world: *World, owner: Entity) void {
    for (0..world.entitiesWith(Lit).len) |_| setEmitting(world, owner, litBy(world, owner) orelse break, false);
    var lit: Lit = .of(world, owner);
    if (!lit.plays) return;
    if (world.getComponentMut(owner, components.Music)) |music| music.playing = false;
    lit.plays = false;
    lit.put(world, owner);
}

fn litBy(world: *const World, owner: Entity) ?Entity {
    for (world.entitiesWith(Lit)) |entity| {
        if (world.getComponent(entity, Lit).?.emits_for == owner) return entity;
    }
    return null;
}

fn stageOf(frame: *const Frame, plan: *const Plan) film_stage.Set {
    return .{
        .world = frame.world,
        .cast = &frame.runner.cast,
        .models = frame.hooks.models,
        .ctx = frame.hooks.ctx,
        .wall = frame.hooks.wall,
        .face = frame.hooks.face,
        .bars = plan.bars,
    };
}

fn remember(line: *Timeline, signature: u64) void {
    line.seen_time = line.time;
    line.seen_state = line.state;
    line.seen_file = signature;
}

/// Furthest, in seconds, a guest's clock runs on past the last it heard of the
/// host's (`net/story_share.zig`), and a little.
const longest_ahead: f64 = 1.25;

/// **A guest's film is where the host's is**, which goes by the host's copy of the
/// file. Where this machine's own is shorter, it stands at its end, and the log
/// says so once.
pub fn holdToFile(runner: *Runner, world: *World, entity: Entity) void {
    const seen = world.getComponent(entity, Timeline) orelse return;
    const plan = runner.cache.get(seen.getFile()) orelse return;
    if (!(seen.time > plan.length)) return;
    if (seen.time > plan.length + longest_ahead) runner.warnOnce(plan, "the host of the match is further than this copy of it goes: it stands at its end here", .{});
    (world.getComponentMut(entity, Timeline) orelse return).time = plan.length;
}

fn gather(frame: *const Frame, entity: Entity, plan: *const Plan) void {
    frame.runner.cast.gather(frame.runner.allocator, frame.world, entity, &plan.names) catch {};
}

// ─── Who comes and goes ──────────────────────────────────────────────────────

/// Most actors of one time line there at once.
const max_brought: usize = 256;
/// And of all time lines together: one that brings somebody who starts another, and so
/// on, fills no world.
pub const max_brought_by_all: usize = 1024;

/// Everybody `owner` brought, lowest id first.
fn broughtBy(world: *const World, owner: Entity, buffer: *[max_brought]Entity) []const Entity {
    var count: usize = 0;
    for (world.entitiesWith(Belongs)) |entity| {
        const mark = world.getComponent(entity, Belongs) orelse continue;
        if (mark.owner != owner or count == buffer.len) continue;
        buffer[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, buffer[0..count], {}, std.sort.asc(Entity));
    return buffer[0..count];
}

/// Put an actor where its row says, unless it is there already.
fn bring(frame: *const Frame, owner: Entity, plan: *const Plan, row: usize) ?Entity {
    const world = frame.world;
    var buffer: [max_brought]Entity = undefined;
    const there = broughtBy(world, owner, &buffer);
    for (there) |actor| {
        if (world.getComponent(actor, Belongs).?.row == row) return actor;
    }
    const placed = &plan.actors[row];
    const wanted = &placed.row;
    if (savedActor(frame, wanted.name)) |actor| {
        world.setComponent(actor, Belongs, .{ .owner = owner, .row = @intCast(row), .keep = wanted.keep }) catch {};
        return actor;
    }
    var where_buffer: [512]u8 = undefined;
    const where = rowOf(&where_buffer, plan, placed);
    if (there.len == buffer.len) {
        frame.runner.warnFirst(plan, "too many of its own", "{s}: more than {d} actors at once; {s} does not come", .{ where, max_brought, wanted.name });
        return null;
    }
    if (world.entitiesWith(Belongs).len >= max_brought_by_all) {
        frame.runner.warnFirst(plan, "too many of all", "{s}: the time lines have {d} actors here at once; {s} does not come", .{ where, max_brought_by_all, wanted.name });
        return null;
    }
    if (frame.hooks.plays) |plays| {
        var index: usize = 0;
        while (plays(frame.hooks.ctx, wanted.prefab, index)) |theirs| : (index += 1) {
            if (!isPlayedAbove(frame, owner, theirs)) continue;
            frame.runner.warnOnce(plan, "{s}: {s} does not come: {s} plays {s} itself, which would bring it again and again", .{ where, wanted.name, wanted.prefab, theirs });
            return null;
        }
    }
    const spawn = frame.hooks.spawn orelse return null;
    const actor = spawn(frame.hooks.ctx, wanted.prefab) orelse {
        frame.runner.warnOnce(plan, "{s}: {s} can't come: {s} is not a prefab", .{ where, wanted.name, wanted.prefab });
        return null;
    };
    // A guest gets this one from the host, and a loaded game from the save: one that is
    // not in it was gone by then.
    if (frame.isSaved(actor) or (frame.follows(owner) and world.hasComponent(actor, components.Replicated))) {
        removeTree(world, actor);
        return null;
    }
    world.setName(actor, wanted.name) catch {};
    var transform: Transform = if (world.getComponent(actor, Transform)) |own| own.* else .{};
    const place = floating_origin.driftOf(world).now(wanted.position);
    transform.position = math.vec3(place[0], place[1], place[2]);
    transform.rotation = @import("../math/euler.zig").quatFromDegrees(wanted.rotation);
    world.setComponent(actor, Transform, transform) catch {};
    world.setComponent(actor, Belongs, .{ .owner = owner, .row = @intCast(row), .keep = wanted.keep }) catch {
        removeTree(world, actor);
        return null;
    };
    return actor;
}

/// The actor called `name` the save that was loaded has put back.
fn savedActor(frame: *const Frame, name: []const u8) ?Entity {
    const world = frame.world;
    var found: ?Entity = null;
    if (!frame.loaded) return null;
    for (world.entitiesWith(components.Persist)) |entity| {
        if (!frame.isSaved(entity) or world.hasComponent(entity, Belongs)) continue;
        if (!std.mem.eql(u8, world.getName(entity) orelse continue, name)) continue;
        found = if (found) |other| @min(other, entity) else entity;
    }
    return found;
}

/// Where an actor is written: in which file too, when that is not the one that plays.
fn rowOf(buffer: *[512]u8, plan: *const Plan, placed: *const Placed(file_mod.Actor)) []const u8 {
    const row = if (placed.file == 0)
        std.fmt.bufPrint(buffer, "actors[{d}]", .{placed.index})
    else
        std.fmt.bufPrint(buffer, "{s}: actors[{d}]", .{ plan.files[placed.file], placed.index });
    return row catch "actors";
}

/// Whether the time line at `path` is what `owner` plays, or what brought whoever plays
/// that, and so on up.
fn isPlayedAbove(frame: *const Frame, owner: Entity, path: []const u8) bool {
    const world = frame.world;
    var player = owner;
    // An actor is younger than who brought it, so this ends; the count is for a world
    // somebody edited.
    for (0..max_brought_by_all) |_| {
        const line = world.getComponent(player, Timeline) orelse return false;
        if (std.mem.eql(u8, line.getFile(), path)) return true;
        if (frame.runner.cache.get(line.getFile())) |plan| {
            for (plan.files) |file| if (std.mem.eql(u8, file, path)) return true;
        }
        var body = player;
        const mark = while (true) {
            if (world.getComponent(body, Belongs)) |mark| break mark;
            body = world.getParent(body) orelse return false;
        };
        player = mark.owner;
    }
    return true;
}

/// An actor goes. `keeps` leaves one that stays when its time is over.
fn dismiss(frame: *const Frame, owner: Entity, row: usize, keeps: bool) void {
    var buffer: [max_brought]Entity = undefined;
    for (broughtBy(frame.world, owner, &buffer)) |actor| {
        const mark = frame.world.getComponent(actor, Belongs) orelse continue;
        if (mark.row != row) continue;
        if (keeps and mark.keep) frame.world.removeComponent(actor, Belongs) else removeTree(frame.world, actor);
    }
}

fn sendEverybody(frame: *const Frame, owner: Entity) void {
    var buffer: [max_brought]Entity = undefined;
    for (broughtBy(frame.world, owner, &buffer)) |actor| removeTree(frame.world, actor);
}

/// Whoever a time line brought goes when the time line itself is gone, and what it had
/// on goes off.
fn sendLeftBehind(frame: *const Frame) void {
    const world = frame.world;
    for (0..world.entitiesWith(Lit).len) |_| {
        const entity = leftOn(world) orelse break;
        const lit: Lit = .of(world, entity);
        if (lit.emits_for != world_mod.null_entity and !world.hasComponent(lit.emits_for, Timeline)) putOut(world, lit.emits_for);
        if (world.hasComponent(entity, Timeline)) continue;
        putOut(world, entity);
        if (!lit.films) continue;
        restPicture(world, entity, true);
        frame.cue(entity, .cut);
    }
    if (world.entitiesWith(Belongs).len == 0) return;
    var buffer: [max_brought]Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Belongs)) |entity| {
        const mark = world.getComponent(entity, Belongs) orelse continue;
        if (world.isAlive(mark.owner) and world.hasComponent(mark.owner, Timeline)) continue;
        if (count == buffer.len) break;
        buffer[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, buffer[0..count], {}, std.sort.asc(Entity));
    for (buffer[0..count]) |entity| removeTree(world, entity);
}

/// Something that is on for a time line that is gone.
fn leftOn(world: *const World) ?Entity {
    for (world.entitiesWith(Lit)) |entity| {
        const lit = world.getComponent(entity, Lit).?;
        if (lit.emits_for != world_mod.null_entity and !world.hasComponent(lit.emits_for, Timeline)) return entity;
        if ((lit.films or lit.plays) and !world.hasComponent(entity, Timeline)) return entity;
    }
    return null;
}

/// An entity goes with everything under it.
fn removeTree(world: *World, root: Entity) void {
    while (world.getChildren(root)) |children| {
        if (children.len == 0) break;
        removeTree(world, children[children.len - 1]);
    }
    world.destroyEntity(root);
}

// ─── What holds while it is on ───────────────────────────────────────────────

/// Make every key, clip, effect and piece of music what it is at `time`.
/// `pace` is how far the clock went in this step, and `last` where it was before that:
/// null when everything there is at `time` is new.
fn hold(frame: *const Frame, entity: Entity, plan: *const Plan, time: f64, pace: f32, moved: bool, last: ?f64) void {
    holdFallen(frame, plan, time, last);
    holdKeys(frame, plan, time, .all);
    for (plan.clips, plan.clip_links) |*clip, link| {
        if (clip.on > time) break;
        if (link.next <= time) continue;
        const actor = frame.who(clip.row.entity) orelse continue;
        if (frame.isSaved(actor)) continue;
        const before = if (link.before) |index| &plan.clips[index].row else null;
        clip_track.show(frame.world, actor, &clip.row, before, .{ .time = time, .pace = pace, .dt = frame.dt, .moved = moved });
    }
    holdEffects(frame, entity, plan, time);
    holdMusic(frame, entity, plan, time);
    holdScreens(frame, entity, plan, time);
}

const Which = enum {
    all,
    /// Only what physics and scripts may have moved since.
    places,
};

/// A field, for whoever asks what it can be.
const Taker = struct {
    field: *const FieldDescriptor,
    names: ?field_key.Who,

    fn takes(self: Taker, value: file_mod.KeyValue) bool {
        return field_key.isTaken(self.field, value, self.names);
    }
};

/// Who of the film's people can fall (`film_falls.zig`), before its keys: whom it moves
/// or gives a clip of their own stands, and whom it lets fall does so from the place it
/// has them at in that moment, however far the clock went over it.
fn holdFallen(frame: *const Frame, plan: *const Plan, time: f64, last: ?f64) void {
    const world = frame.world;
    if (!film_falls.isUsed(world)) return;
    const places = frame.runner.placesOf(frame, plan);
    if (places.len != plan.tracks.len) return;
    for (plan.tracks, places) |*track, found| {
        if (!film_falls.isWord(found orelse continue)) continue;
        if (eval.valueAt(track, time, false) == null) continue;
        const actor = frame.who(track.entity) orelse continue;
        if (frame.isSaved(actor)) continue;
        const since = film_falls.since(track, time);
        if (since) |began| if (last == null or began > last.?) putAtMark(frame, plan, places, actor, began);
        components.ragdoll_mod.hold(world, actor, if (since == null) .up else .out);
    }
    for (plan.tracks, places) |*track, found| {
        if (!isPlace(found orelse continue) or eval.valueAt(track, time, false) == null) continue;
        const actor = frame.who(track.entity) orelse continue;
        if (!frame.isSaved(actor)) film_falls.keepUp(world, actor);
    }
    for (plan.clips, plan.clip_links) |*clip, link| {
        if (clip.on > time) break;
        if (link.next <= time or clip.row.layer.len > 0) continue;
        const actor = frame.who(clip.row.entity) orelse continue;
        if (!frame.isSaved(actor)) film_falls.keepUp(world, actor);
    }
}

/// Everything that moves the character `fallen` is as its keys have it at `time`.
fn putAtMark(frame: *const Frame, plan: *const Plan, places: []const ?field_key.Place, fallen: Entity, time: f64) void {
    if (components.ragdoll_mod.isLed(frame.world, fallen)) return;
    for (plan.tracks, places) |*track, found| {
        const place = found orelse continue;
        if (!isPlace(place)) continue;
        const actor = frame.who(track.entity) orelse continue;
        if (components.ragdoll_mod.movedWith(frame.world, actor) == fallen) holdKey(frame, plan, track, place, actor, time);
    }
}

fn isPlace(place: field_key.Place) bool {
    return place.meta.type_id == components.transform_meta.type_id;
}

fn holdKeys(frame: *const Frame, plan: *const Plan, time: f64, which: Which) void {
    const places = frame.runner.placesOf(frame, plan);
    if (places.len != plan.tracks.len) return;
    for (plan.tracks, places) |*track, found| {
        const place = found orelse continue;
        if (which == .places and !isPlace(place)) continue;
        const actor = frame.who(track.entity) orelse {
            frame.runner.warnOnce(plan, "nobody is called \"{s}\"", .{track.entity});
            continue;
        };
        if (frame.isSaved(actor)) continue;
        // Their body has them, or it is the host's word whether they fall.
        if (isPlace(place) and film_falls.isOut(frame.world, actor)) continue;
        if (film_falls.isWord(place) and components.ragdoll_mod.isLed(frame.world, actor)) continue;
        holdKey(frame, plan, track, place, actor, time);
    }
}

/// `actor`'s field is what `track` says at `time`.
fn holdKey(frame: *const Frame, plan: *const Plan, track: *const plan_mod.Track, place: field_key.Place, actor: Entity, time: f64) void {
    const names = frame.whoHook();
    var value = eval.valueAt(track, time, place.isRotation()) orelse return;
    const bytes = frame.world.getComponentByMeta(actor, place.meta) orelse {
        // A guest leaves to the host what only the host runs.
        if (!frame.guest) frame.runner.warnOnce(plan, "{s} has no {s}", .{ track.entity, track.component });
        return;
    };
    const slot = field_key.slotOf(frame.registry, place, bytes) orelse {
        frame.runner.warnOnce(plan, "{s} has no {s}.{s}", .{ track.entity, track.component, track.field });
        return;
    };
    if (isPlace(place)) frame.cue(actor, .{ .rest = actor });
    const taker: Taker = .{ .field = slot.field, .names = names };
    if (!taker.takes(value)) {
        // Left as it is, it would be one thing for whoever watched and another
        // after a skip.
        frame.runner.warnOnce(plan, "{s}: a key of {s}.{s} is nothing it can be (`zigame check` says which): the one before it stays", .{ track.entity, track.component, track.field });
        value = eval.lastFitting(track, time, place.isRotation(), taker, Taker.takes) orelse return;
    }
    // The place of whoever hangs on nobody is in the numbers of the scene's file.
    if (isPlace(place) and value == .lanes and std.mem.eql(u8, place.name, "position") and frame.world.getParent(actor) == null) {
        value.lanes.values[0..3].* = floating_origin.driftOf(frame.world).now(value.lanes.values[0..3].*);
    }
    if (!field_key.differs(slot, value, names)) return;
    // The same bytes, opened for writing.
    const offset = @intFromPtr(slot.ptr) - @intFromPtr(bytes);
    const open = frame.world.getComponentByMetaMut(actor, place.meta) orelse return;
    field_key.write(open + offset, slot.field, value, names);
}

/// An emitter is on while one of its rows is.
fn holdEffects(frame: *const Frame, entity: Entity, plan: *const Plan, time: f64) void {
    if (plan.effects.len == 0) return;
    const runner = frame.runner;
    runner.until.clearRetainingCapacity();
    runner.until.appendNTimes(runner.allocator, std.math.nan(f64), plan.names.count()) catch return;
    for (plan.effects) |*effect| {
        const index = plan.names.indexOf(effect.row.entity) orelse continue;
        const until = &runner.until.items[index];
        if (std.math.isNan(until.*)) until.* = -std.math.inf(f64);
        // A burst alone is not a while.
        const lasts = if (effect.row.@"for") |seconds| seconds > 0 else true;
        if (effect.on <= time and lasts) until.* = @max(until.*, effect.until);
    }
    for (plan.effects) |*effect| if (effect.on <= time and playsOnce(frame, effect)) {
        runner.until.items[plan.names.indexOf(effect.row.entity) orelse continue] = std.math.nan(f64);
    };
    for (runner.until.items, plan.names.list.keys()) |until, name| {
        if (std.math.isNan(until)) continue;
        const emitter = frame.who(name) orelse continue;
        if (frame.isSaved(emitter)) continue;
        const begins = time < until and Lit.of(frame.world, emitter).emits_for != entity;
        setEmitting(frame.world, entity, emitter, time < until);
        // Who jumps into a film, or loads it, finds an explosion half over.
        const since = if (begins) sinceOn(plan, name, time) else continue;
        if (since > just_on) if (frame.world.getComponentMut(emitter, components.Effect)) |effect| {
            effect.age = since;
        };
    }
}

/// Seconds a row of `effects` that begins has been on at the most when no moment
/// of it was missed.
const just_on: f32 = 0.05;

/// How long the row that has `name` on at `time` has been on.
fn sinceOn(plan: *const Plan, name: []const u8, time: f64) f32 {
    var on: f64 = -std.math.inf(f64);
    for (plan.effects) |*effect| {
        if (effect.on <= time and time < effect.until and std.mem.eql(u8, effect.row.entity, name)) on = @max(on, effect.on);
    }
    return @floatCast(@max(time - on, 0));
}

fn setEmitting(world: *World, owner: Entity, emitter: Entity, on: bool) void {
    var lit: Lit = .of(world, emitter);
    // An `Effect` that is over has turned itself off, and isn't begun anew.
    const has_begun = lit.emits_for == owner;
    if (world.getComponent(emitter, components.ParticleEmitter)) |now| if (now.playing != on) {
        world.getComponentMut(emitter, components.ParticleEmitter).?.playing = on;
        if (on) lit.emits_for = owner;
    };
    if (world.getComponent(emitter, components.Effect)) |now| if (on and !has_begun) {
        world.getComponentMut(emitter, components.Effect).?.restart();
        lit.emits_for = owner;
    } else if (!on and now.playing) {
        world.getComponentMut(emitter, components.Effect).?.playing = false;
    };
    if (!on) lit.emits_for = world_mod.null_entity;
    lit.put(world, emitter);
}

/// The time line's own music plays through a `Music` on its entity; the game's
/// goes quiet under it, and comes back. All of its settings are asked of the
/// rows, before the first and after the last one too: a jump leaves what every
/// step of the way does.
fn holdMusic(frame: *const Frame, entity: Entity, plan: *const Plan, time: f64) void {
    const rows = plan.music;
    if (rows.len == 0) return;
    const world = frame.world;
    if (world.getComponent(entity, components.Music) == null) world.setComponent(entity, components.Music, .{ .playing = false }) catch return;
    const music = world.getComponentMut(entity, components.Music) orelse return;
    const index = eval.lastOn(file_mod.Music, rows, time) orelse 0;
    const row = &rows[index];
    const on = row.on <= time and time < row.until;
    music.fade_in = @floatCast(row.row.fade);
    music.fade_out = music.fade_in;
    music.playing = on and row.row.music.len > 0;
    // A row that names nothing stops the one before it, which dies away as loud as it was.
    var heard = index;
    while (heard > 0 and rows[heard].row.music.len == 0) heard -= 1;
    music.volume = rows[heard].row.volume;
    music.setTrack(rows[heard].row.music);
    var lit: Lit = .of(world, entity);
    lit.plays = music.playing;
    lit.put(world, entity);
    if (!on) return;
    for (world.entitiesWith(components.Music)) |other| {
        if (world.hasComponent(other, Timeline)) continue;
        if (world.getComponentMut(other, components.Music)) |game| game.quiet_steps = 2;
    }
}

/// A screen is up while one of its rows is on.
fn holdScreens(frame: *const Frame, entity: Entity, plan: *const Plan, time: f64) void {
    const names = plan.screen_names.keys();
    if (names.len == 0) return;
    const up = &frame.runner.up;
    up.clearRetainingCapacity();
    up.appendNTimes(frame.runner.allocator, false, names.len) catch return;
    for (plan.screens) |*screen| {
        if (screen.on > time) break;
        if (time < screen.until or screen.until >= plan.length) up.items[plan.screen_names.getIndex(screen.row.screen).?] = true;
    }
    for (names, up.items) |name, shown| frame.cue(entity, .{ .screen = .{ .name = name, .shown = shown } });
}

// ─── After everything moved: the picture ─────────────────────────────────────

/// Take every filming time line's picture, and put back what is held.
pub fn film(frame: *const Frame) void {
    for (frame.runner.timelines(frame.world)) |entity| {
        const line = frame.world.getComponent(entity, Timeline) orelse continue;
        const on = line.seen_state == .playing or line.seen_state == .paused;
        const plan = if (on) frame.runner.cache.get(line.getFile()) else null;
        if (plan == null) {
            if (line.pictured >= 0) giveBack(frame, entity, true);
            continue;
        }
        gather(frame, entity, plan.?);
        holdKeys(frame, plan.?, line.seen_time, .places);
        holdSprites(frame, plan.?, line.seen_time);
        if (plan.?.shots.len > 0) picture(frame, entity, plan.?, line.seen_time) else if (line.pictured >= 0) giveBack(frame, entity, true);
    }
    settlePicture(frame);
}

/// **Whose picture it is** among time lines of one priority: the one's that began last.
/// The others go on under it, and have the picture back when it is over.
fn settlePicture(frame: *const Frame) void {
    const world = frame.world;
    const lines = frame.runner.timelines(world);
    var last: u32 = 0;
    for (lines) |entity| if (world.getComponent(entity, Timeline)) |line| {
        last = @max(last, line.began);
    };
    // Those that began together, or came with a save or a match that was on: the one
    // that is further on before the other, and the lowest id last.
    while (true) {
        var next: ?Entity = null;
        var time: f64 = 0;
        for (lines) |entity| {
            const line = world.getComponent(entity, Timeline) orelse continue;
            if (!line.isOn() or line.began != 0 or (next != null and line.seen_time < time)) continue;
            next = entity;
            time = line.seen_time;
        }
        last += 1;
        world.getComponentMut(next orelse break, Timeline).?.began = last;
    }
    for (lines) |entity| {
        const line = world.getComponent(entity, Timeline) orelse continue;
        if (line.pictured < 0) continue;
        for (lines) |other| {
            const over = world.getComponent(other, Timeline) orelse continue;
            if (over.pictured < 0 or over.priority != line.priority or over.began <= line.began) continue;
            if (world.getComponentMut(entity, components.CameraComponent)) |camera| camera.active = false;
            break;
        }
    }
}

/// The clips of 2D characters, whose animator has already ticked.
fn holdSprites(frame: *const Frame, plan: *const Plan, time: f64) void {
    for (plan.clips, plan.clip_links) |*clip, link| {
        if (clip.on > time) break;
        if (link.next <= time) continue;
        const actor = frame.who(clip.row.entity) orelse continue;
        if (frame.world.hasComponent(actor, components.SpriteAnimator)) clip_track.showSprite(frame.world, actor, &clip.row, time);
    }
}

fn picture(frame: *const Frame, entity: Entity, plan: *const Plan, time: f64) void {
    const world = frame.world;
    const set = stageOf(frame, plan);
    const before = world.getComponent(entity, Timeline).?.pictured;
    const last: ?f64 = if (before < 0) null else before;
    const cut = eval.cutsBetween(plan, last, time) or (last != null and @abs(time - last.?) > longest_glide);
    const view = eval.pictureAt(plan, time, set.stage()) orelse {
        if (before >= 0) giveBack(frame, entity, cut);
        return;
    };
    const line = world.getComponentMut(entity, Timeline).?;
    line.pictured = time;
    const priority = line.priority;
    if (cut) frame.cue(entity, .cut) else if (before < 0) frame.cue(entity, .comes_on);
    film_stage.take(world, entity, view, priority, if (cut) .cuts else if (before < 0) .comes_on else .goes_on) catch {};
    var lit: Lit = .of(world, entity);
    lit.films = true;
    lit.put(world, entity);
}

/// A step longer than this, in seconds of the time line, is not a move of the
/// camera but another picture.
const longest_glide: f64 = 0.5;

/// The picture is the player's own again.
fn giveBack(frame: *const Frame, entity: Entity, cut: bool) void {
    restPicture(frame.world, entity, cut);
    if (frame.world.getComponentMut(entity, Timeline)) |line| line.pictured = -1;
    if (cut) frame.cue(entity, .cut);
}

test {
    _ = @import("timeline_runner_tests.zig");
}
