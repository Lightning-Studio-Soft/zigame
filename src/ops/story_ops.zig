//! **Time lines in a running game** (docs/STORY.md → "Playing one"): the
//! session's end of `story/timeline_runner.zig`. The runner says what a time
//! line does; here is what only the session can do for it: the players' input
//! while it films and the button that skips it, its sounds and screens, the
//! ears that go with its camera, the bars and the colour over the picture, and
//! the rest of a skipped one, played at once. The step of the conversations
//! starts here too; what the players press for them, and their screen, is
//! `talk_ops.zig`.
//!
//! Nothing in `Stories` is part of the game's state: it holds files, handles
//! and what is on this machine's screen. A step reads the world alone.
const std = @import("std");
const math = @import("../math/vec.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const serialization = @import("../scene/serialization.zig");
const gltf = @import("../assets/gltf.zig");
const bench_mod = @import("../harness/bench.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const story = @import("../story/story.zig");
const animation = @import("../animation/animation.zig");
const face_mod = animation.face;
const watcher_mod = @import("../project/watcher.zig");
const ui = @import("../ui/mod.zig");
const audio_ops = @import("audio_ops.zig");
const controller_ops = @import("controller_ops.zig");
const film_ops = @import("film_ops.zig");
const input_ops = @import("input_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const quest_ops = @import("quest_ops.zig");
const screen_ops = @import("screen_ops.zig");
const script_ops = @import("script_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const scripting = @import("../scripting/scripting.zig");
const state_sync = @import("../net/state_sync.zig");
const story_share = @import("../net/story_share.zig");
const talk_ops = @import("talk_ops.zig");
const tick_ops = @import("tick_ops.zig");
const log = @import("../util/log.zig").scoped(.story);

const Allocator = std.mem.Allocator;
const Entity = world_mod.Entity;
const Session = ops_mod.Session;
const Talk = components.Talk;
const Timeline = components.Timeline;
const runner_mod = story.timeline_runner;
const talk_runner = story.talk_runner;

/// What the session keeps for its time lines and conversations, beside the
/// world.
pub const Stories = struct {
    allocator: Allocator,
    runner: runner_mod.Runner,
    talking: talk_ops.Talking,
    /// The quests' files, and what is on their tracker.
    quests: story.quest_control.Cache,
    tracking: quest_ops.Tracking = .{},
    /// Those a match's host has told the others of.
    marks: story_share.Marks = .{},
    /// The screens time lines have up, and whose they are.
    screens: std.ArrayList(Shown) = .empty,
    /// The sounds they started that may still be heard.
    sounds: std.ArrayList(Sounding) = .empty,
    /// How big each model is, measured once.
    bounds: std.StringHashMapUnmanaged(?gltf.Bounds) = .empty,
    /// A film, or a conversation, has the players' own actions this step.
    takes_input: bool = false,
    /// The film or conversation somebody at this machine holds the button for
    /// that skips it.
    skip_held: ?Entity = null,
    /// That button is the pause key too, and went down as both, for this one: it
    /// pauses when it is let go before it has skipped anything.
    pause_waits: ?Entity = null,
    /// This step is one of many run at once to play the rest of a skipped time
    /// line: nothing of it is heard.
    hurrying: bool = false,
    /// A film has the picture: the game's own screens and labels are not drawn.
    hud_hidden: bool = false,
    /// The agents a film puts where they are in this step, and those who speak:
    /// they do not go their own way meanwhile (`nav_ops.tick`).
    moved: std.ArrayList(Entity) = .empty,
    speaking: std.ArrayList(Entity) = .empty,

    pub const Shown = struct {
        owner: Entity,
        name: [ui.stack.max_name_len]u8 = @splat(0),
        len: u8 = 0,
        /// The game had it up already: it is the game's to take down.
        lent: bool = false,

        pub fn slice(self: *const Shown) []const u8 {
            return self.name[0..self.len];
        }
    };

    pub const Sounding = struct {
        owner: Entity,
        handle: u32,
        /// Who it is heard from, wherever they go.
        from: ?Entity,
        /// A line of a conversation, not a time line's sound.
        talk: bool = false,
        paused: bool = false,
    };

    /// A rollback: the screens films had up then, and the sounds they had
    /// (`net/state_snapshot.zig`). Without it a film thinks that a screen is up which
    /// the rollback took down, and no longer knows a sound that is back.
    pub fn goBack(self: *Stories, screens: []const Shown, sounds: []const Sounding) Allocator.Error!void {
        self.screens.clearRetainingCapacity();
        try self.screens.appendSlice(self.allocator, screens);
        self.sounds.clearRetainingCapacity();
        try self.sounds.appendSlice(self.allocator, sounds);
    }

    pub fn init(allocator: Allocator, root: []const u8) Stories {
        return .{ .allocator = allocator, .runner = .init(allocator, root), .talking = .init(allocator, root), .quests = .init(allocator, root) };
    }

    pub fn deinit(self: *Stories) void {
        self.forgetBounds();
        self.bounds.deinit(self.allocator);
        self.screens.deinit(self.allocator);
        self.sounds.deinit(self.allocator);
        self.moved.deinit(self.allocator);
        self.speaking.deinit(self.allocator);
        self.runner.deinit();
        self.talking.deinit();
        self.quests.deinit();
        self.marks.deinit(self.allocator);
    }

    fn forgetBounds(self: *Stories) void {
        var names = self.bounds.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.bounds.clearRetainingCapacity();
    }
};

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Play, Stop or another scene: what the last run left on this machine goes.
/// The files stay read; one that is broken now is not there for the next run.
pub fn reset(self: *Session) void {
    const stories = &self.stories;
    stories.runner.cache.forgetOld();
    stories.talking.runner.cache.forgetOld();
    stories.quests.forgetOld();
    if (self.audio) |sound| {
        for (stories.sounds.items) |*playing| _ = sound.stopSound(playing.handle);
        sound.ears = null;
    }
    stories.sounds.clearRetainingCapacity();
    // What they put up belongs to the run that is over.
    for (stories.screens.items) |*shown| {
        if (!shown.lent) _ = self.screens.remove(shown.slice());
    }
    stories.screens.clearRetainingCapacity();
    // The one the engine put up; a game's own of that name is its own.
    if (stories.talking.shown == .engine) _ = self.screens.remove(talk_ops.screen_name);
    stories.takes_input = false;
    stories.skip_held = null;
    stories.pause_waits = null;
    film_ops.reset(self);
    stories.runner.warned.clearRetainingCapacity();
    stories.talking.reset();
    quest_ops.reset(self);
}

/// **A saved game is back in the world at once**: the film and the conversation
/// that are on belong to the game that was left, and an opening film was seen
/// before the save. One the save itself holds (`Persist`) goes on from there, and
/// so does a time line without a picture, a mill that turns. One that was over
/// leaves whoever the save holds where the save has them.
pub fn wasLoaded(self: *Session) void {
    const world = &self.world;
    for (world.entitiesWith(Timeline)) |entity| {
        const line = world.getComponentMut(entity, Timeline) orelse continue;
        if (isSaved(world, entity)) line.loaded = true else if (films(self, line)) story.timeline_control.stop(world, entity);
    }
    for (world.entitiesWith(Talk)) |entity| {
        const talk = world.getComponent(entity, Talk) orelse continue;
        if (talk.state == .on and !isSaved(world, entity)) story.talk_control.stop(world, entity);
    }
    quest_ops.wasLoaded(self);
}

fn isSaved(world: *const world_mod.World, entity: Entity) bool {
    const mark = world.getComponent(entity, components.Persist) orelse return false;
    return mark.active;
}

/// Whether `path` (from the project's folder, or a package's) is a file of this
/// engine's stories.
pub fn isStoryFile(path: []const u8) bool {
    return isFileOf(story.timeline_file, path) or isFileOf(story.talk_file, path) or isFileOf(story.quest_file, path);
}

fn isFileOf(comptime format: type, path: []const u8) bool {
    return std.mem.startsWith(u8, path, format.folder ++ "/") and std.mem.endsWith(u8, path, format.extension);
}

/// One of them changed on disk, the project's own or a package's: what plays it
/// goes on with the new one, from the moment it is at.
pub fn onFileChanged(self: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    log.info("{s}: {s}", .{ path, @tagName(kind) });
    // Each of them takes only the files with its own extension.
    self.stories.runner.cache.invalidate(path);
    self.stories.talking.runner.cache.invalidate(path);
    self.stories.quests.invalidate(path);
}

/// What the scripts read beside the world (`scripting.ScriptRuntime.StoryHook`).
pub fn scriptHook(self: *Session) scripting.ScriptRuntime.StoryHook {
    return .{ .ctx = self, .plan = planOf, .script = scriptOf, .quests = &self.stories.quests };
}

fn planOf(ctx: *anyopaque, file: []const u8) ?*const story.timeline_plan.Plan {
    return from(ctx).stories.runner.cache.get(file);
}

fn scriptOf(ctx: *anyopaque, file: []const u8) ?*const story.talk_file.Script {
    return from(ctx).stories.talking.runner.cache.get(file);
}

/// A model may have changed size.
pub fn modelsChanged(self: *Session) void {
    self.stories.forgetBounds();
}

fn frameOf(self: *Session, dt: f32) runner_mod.Frame {
    return .{
        .runner = &self.stories.runner,
        .world = &self.world,
        .registry = &self.registry,
        .bus = &self.bus,
        .hooks = .{
            .ctx = self,
            .cue = cue,
            .spawn = spawn,
            .plays = playedBy,
            .talk = startTalk,
            .wall = if (self.physics != null) wall else null,
            .models = boundsLookup(self),
            .face = faceOf,
        },
        .dt = dt,
        .match = controller_ops.matchPlayer(self) != null,
        .guest = self.net_guest,
    };
}

fn talkFrameOf(self: *Session, dt: f32) talk_runner.Frame {
    return .{
        .runner = &self.stories.talking.runner,
        .films = &self.stories.runner,
        .quests = &self.stories.quests,
        .world = &self.world,
        .bus = &self.bus,
        .hooks = frameOf(self, dt).hooks,
        .dt = dt,
        .guest = self.net_guest,
        .here = playersHere(self),
        .presses = self.stories.talking.presses,
    };
}

// ─── The step ────────────────────────────────────────────────────────────────

/// **At the start of a step**, once the slots' input is in: a film and a
/// conversation take the players' own actions away, as a menu does, and whoever
/// holds the skip button long enough skips it.
pub fn takeInput(self: *Session, dt: f32) void {
    const stories = &self.stories;
    stories.takes_input = false;
    stories.skip_held = null;
    const world = &self.world;
    if (!runner_mod.isUsed(world) and !talk_runner.isUsed(world)) return;
    if (self.net_guest) holdToFiles(self);
    if (tick_ops.worldWaits(self)) return;
    talk_ops.noteStir(self, dt);
    for (world.entitiesWith(Timeline)) |entity| {
        const line = world.getComponent(entity, Timeline) orelse continue;
        if (!films(self, line)) continue;
        if (line.takes_input) stories.takes_input = true;
        readSkip(self, entity, dt);
    }
    talk_ops.takeInput(self, dt);
    if (!stories.takes_input) return;
    var slot: u8 = 1;
    while (self.playerInput(slot)) |snapshot| : (slot += 1) input_ops.latchGameActions(self, snapshot);
}

/// **What a guest has from the host is of the host's files.** Held against the
/// ones on this machine before anything of the step reads it: friends who play
/// from their own copies of a project may have another one, and a peer may say
/// anything at all.
fn holdToFiles(self: *Session) void {
    const world = &self.world;
    for (world.entitiesWith(components.Replicated)) |entity| {
        if (world.hasComponent(entity, Timeline)) runner_mod.holdToFile(&self.stories.runner, world, entity);
        if (world.hasComponent(entity, Talk)) talk_runner.holdToFile(&self.stories.talking.runner, world, entity);
    }
}

/// Whether the pause key counts as pressed this step. The key that skips a film
/// may be the same one (Esc is): held, it skips; tapped, it pauses, when it is
/// let go. Still held when the film is over by itself, it was for the film.
pub fn pausePressed(self: *Session, pressed: bool) bool {
    const stories = &self.stories;
    if (pressed and stories.skip_held != null) stories.pause_waits = stories.skip_held;
    const what = stories.pause_waits orelse return pressed;
    if (stories.skip_held != null) return false;
    stories.pause_waits = null;
    if (self.world.getComponent(what, Talk)) |talk| if (talk.state == .on) return true;
    const line = self.world.getComponent(what, Timeline) orelse return false;
    return films(self, line);
}

/// Whether the time line has the picture now, or is about to: its shots are
/// not over and the player's camera is not back. One that holds its last picture
/// has it until it is stopped.
pub fn films(self: *Session, line: *const Timeline) bool {
    if (!line.isOn()) return false;
    const plan = self.stories.runner.cache.get(line.getFile()) orelse return false;
    if (plan.shots.len == 0) return false;
    return line.time < plan.handBack() or (line.pictured >= 0 and !plan.handsBack());
}

/// Whether a time line is a film the players of this machine may skip now: one of
/// them, all, or the host's own player alone. The game itself may skip any.
pub fn maySkip(self: *Session, line: *const Timeline) bool {
    if (line.skip == .no or line.state != .playing or line.skipping or !films(self, line)) return false;
    return line.skip_by != .host or hasHostsWord(self);
}

/// Whether what is pressed at this machine counts where only the host's word does
/// (`waits_for`, `skip_by`: `host`): the one whose word it is plays here.
pub fn hasHostsWord(self: *Session) bool {
    const mine = screen_ops.MenuInput.of(self);
    const slot = @as(u8, @ctz(components.timeline_mod.hostOf(playersHere(self)))) + 1;
    return slot >= mine.first and slot <= mine.last;
}

/// The action that skips the film that is on, for a control that is there only
/// while one is (the touch controls' button, `web/game_host.zig`); null while none
/// can be skipped.
pub fn skipAction(self: *Session) ?[]const u8 {
    if (self.play_state != .playing or tick_ops.worldWaits(self)) return null;
    for (self.world.entitiesWith(Timeline)) |entity| {
        const line = self.world.getComponent(entity, Timeline) orelse continue;
        if (maySkip(self, line)) return line.getSkipAction();
    }
    return null;
}

fn readSkip(self: *Session, entity: Entity, dt: f32) void {
    const seen = self.world.getComponent(entity, Timeline).?;
    const idle = std.mem.allEqual(f32, &seen.held, 0) and seen.asked == 0;
    if (seen.skip == .no or seen.skipping or seen.state != .playing) {
        if (!idle) self.world.getComponentMut(entity, Timeline).?.forgetSkip();
        return;
    }
    const action = seen.getSkipAction();
    const here = playersHere(self);
    var pressed: u32 = 0;
    for (0..components.timeline_mod.max_players) |index| {
        const snapshot = self.playerInput(@intCast(index + 1)) orelse break;
        const bit = @as(u32, 1) << @intCast(index);
        if (here & bit != 0 and snapshot.actionHeld(action)) pressed |= bit;
    }
    const mine = screen_ops.MenuInput.of(self);
    if (pressed & (firstBits(mine.last) & ~firstBits(mine.first - 1)) != 0) self.stories.skip_held = entity;
    if (idle and pressed == 0) return;
    const line = self.world.getComponentMut(entity, Timeline).?;
    for (&line.held, 0..) |*held, index| {
        const bit = @as(u32, 1) << @intCast(index);
        if (pressed & bit == 0) {
            held.* = 0;
            continue;
        }
        held.* += dt;
        // Within half a step: 0.6 s is 36 of them, however they add up.
        if (held.* + dt / 2 >= line.skip_seconds) line.asked |= bit;
    }
    // A guest sees how far its own hold is; the host decides.
    if (self.net_guest) return;
    const wanted = switch (line.skip_by) {
        .any => line.asked != 0,
        .all => line.asked & here == here,
        .host => line.asked & components.timeline_mod.hostOf(here) != 0,
    };
    if (!wanted) return;
    line.skipping = true;
    // The press was for this.
    self.stories.pause_waits = null;
}

/// Whether this machine is a guest in a match its host decides, in a step or
/// between two.
pub fn isGuest(self: *const Session) bool {
    if (self.net_guest) return true;
    const live = self.net_live orelse return false;
    return live.running and live.net.role != .host and live.syncModel() == .state_sync;
}

/// The players there are, a bit each.
pub fn playersHere(self: *const Session) u32 {
    if (controller_ops.matchPlayer(self) == null) return firstBits(controller_ops.localPlayers(self));
    return if (self.net_present != 0) self.net_present else firstBits(self.net_frame_count);
}

fn firstBits(count: u8) u32 {
    return if (count >= 32) std.math.maxInt(u32) else (@as(u32, 1) << @intCast(count)) - 1;
}

/// **Before physics**, the bus open: the quests' steps, then what is said goes
/// on, the clocks run, and the world is what they say (`quest_runner.advance`,
/// `talk_runner.advance`, `timeline_runner.advance`), the first words of a
/// conversation a clock came to included (`talk_runner.begin`).
pub fn beforePhysics(self: *Session, dt: f32) void {
    self.stories.moved.clearRetainingCapacity();
    self.stories.speaking.clearRetainingCapacity();
    takeDownLeft(self);
    quest_ops.advance(self);
    if (talk_runner.isUsed(&self.world)) {
        const frame = talkFrameOf(self, dt);
        talk_runner.advance(&frame);
    }
    if (!runner_mod.isUsed(&self.world)) return;
    const frame = frameOf(self, dt);
    runner_mod.advance(&frame);
    if (!talk_runner.isUsed(&self.world)) return;
    const talking = talkFrameOf(self, dt);
    talk_runner.begin(&talking);
}

/// **After everything moved**: the camera takes its picture, and the ears and
/// the sounds go where it and their people are.
pub fn film(self: *Session, dt: f32) void {
    if (runner_mod.isUsed(&self.world)) {
        const frame = frameOf(self, dt);
        runner_mod.film(&frame);
    }
    if (talk_runner.isUsed(&self.world)) {
        const frame = talkFrameOf(self, dt);
        talk_runner.film(&frame);
    }
    film_ops.settle(self);
    tendSounds(self);
}

/// How long one frame of the host may take over the rest of a skipped time
/// line, and most steps in it.
const hurry_ns: u64 = 10 * std.time.ns_per_ms;
const hurry_steps: u32 = 1200;

/// A step of a host that does more than `Session.tick`: a recording that is
/// watched is handed its rows first. False when it has no step left to run.
pub const Stepper = struct {
    ctx: *anyopaque,
    step: *const fn (ctx: *anyopaque, session: *Session) bool,
};

/// **The rest of a skipped time line, played at once**: as many steps as fit in
/// this frame of the host, the picture covered and nothing heard. Every one is
/// the step it would have been, so the world is the one it would have been.
/// Every host calls it once a frame, after the steps the frame owed: without it
/// the picture is black for as long as the film would have lasted. Answers how
/// many it ran.
pub fn playSkipped(self: *Session, by: ?Stepper) u32 {
    return if (by != null or self.play_state == .playing) hurryFor(self, hurry_ns, hurry_steps, by) else 0;
}

/// The same for whoever plays a game step by step and looks at it (a play test,
/// `play_look`), who counts no machine's milliseconds: all there is, up to ten
/// minutes of it, whether the game plays or is held between two steps.
pub fn hurryToEnd(self: *Session) void {
    _ = hurryFor(self, std.math.maxInt(u64), 60 * 60 * 10, null);
}

fn hurryFor(self: *Session, most_ns: u64, most_steps: u32, by: ?Stepper) u32 {
    if (!isHurried(self)) return 0;
    self.stories.hurrying = true;
    if (self.audio) |sound| sound.hushed = true;
    defer {
        self.stories.hurrying = false;
        if (self.audio) |sound| sound.hushed = false;
    }
    var clock = bench_mod.Stopwatch.startOn(self.perfClock());
    var spent: u64 = 0;
    var steps: u32 = 0;
    // A script's error that pauses the game, a quit or a Stop ends it.
    const state = self.play_state;
    const trips = self.error_trips;
    while (steps < most_steps and spent < most_ns and self.play_state == state and self.error_trips == trips and isHurried(self)) : (steps += 1) {
        if (by) |host| {
            if (!host.step(host.ctx, self)) break;
        } else if (state == .playing) {
            tick_ops.tick(self, Session.fixed_dt);
        } else {
            // `tick` moves nothing in a game that is held.
            tick_ops.tickSystems(self, Session.fixed_dt);
        }
        spent += clock.lap();
    }
    return steps;
}

/// Whether a skipped time line has a rest that is played that way now, unseen:
/// not behind a screen that pauses the world, which is there to be seen. In a
/// match nobody runs ahead: there a skip is a jump.
pub fn isHurried(self: *const Session) bool {
    if (self.play_state == .stopped or controller_ops.matchPlayer(self) != null or tick_ops.worldWaits(self)) return false;
    // A recording that is watched stands still after its last frame.
    if (self.watching) |*watch| if (watch.over) return false;
    for (self.world.entitiesWith(Timeline)) |entity| {
        const line = self.world.getComponent(entity, Timeline) orelse continue;
        if (line.skipping and line.skip == .run and line.state == .playing) return true;
    }
    return false;
}

// ─── What the runner asks for ────────────────────────────────────────────────

fn cue(ctx: *anyopaque, owner: Entity, what: runner_mod.Cue) void {
    const self = from(ctx);
    switch (what) {
        .sound => |*sound| startSound(self, owner, sound),
        .screen => |screen| putScreen(self, owner, screen.name, screen.shown),
        .cut => {
            // Nothing drawn between two steps slides from the old picture.
            self.motion.reset();
            if (self.audio) |sound| sound.forgetMotion();
        },
        .comes_on => self.motion.forget(owner),
        .silence => silence(self, owner, false),
        .line_over => silence(self, owner, true),
        .over => takeDown(self, owner),
        .rest => |body| {
            engage(self, &self.stories.moved, body);
            rest(self, body);
        },
        .speaks => |who| engage(self, &self.stories.speaking, who),
    }
}

/// An agent has something else to do in this step than to go its own way.
fn engage(self: *Session, list: *std.ArrayList(Entity), entity: Entity) void {
    if (!self.world.hasComponent(entity, components.NavAgent)) return;
    list.append(self.stories.allocator, entity) catch {};
}

fn spawn(ctx: *anyopaque, prefab: []const u8) ?Entity {
    const self = from(ctx);
    const root = prefab_ops.opInstantiate(self, .{ .path = prefab, .checkpoint = false }) catch return null;
    // On a guest nobody but its own player does anything of their own accord.
    if (self.net_guest and !self.world.hasComponent(root, components.Replicated)) calm(self, root);
    return root;
}

/// The time line number `index` of those a prefab plays as soon as it is there.
fn playedBy(ctx: *anyopaque, prefab: []const u8, index: usize) ?[]const u8 {
    const self = from(ctx);
    var diag: serialization.Diag = .{};
    const base = self.prefabs.base(prefab, &diag) catch return null;
    return story.timeline_control.playing(&base.world, index);
}

fn calm(self: *Session, entity: Entity) void {
    state_sync.stripForClient(&self.world, &self.registry, entity, false, null);
    for (self.world.getChildren(entity) orelse &.{}) |child| calm(self, child);
}

/// The conversation a time line comes to: the one the scene has, or a new one
/// beside the time line itself.
fn startTalk(ctx: *anyopaque, owner: Entity, name: []const u8) bool {
    const self = from(ctx);
    const entity = story.talk_control.findOrGive(&self.world, owner, name) catch return false;
    const talk = self.world.getComponent(entity, Talk) orelse return false;
    if (self.stories.talking.runner.cache.get(talk.getFile()) == null) return false;
    story.talk_control.start(&self.world, entity, null);
    return true;
}

/// Metres to the wall between two places, or null.
fn wall(ctx: *anyopaque, start: [3]f32, finish: [3]f32) ?f32 {
    const self = from(ctx);
    const simulation = self.physics orelse return null;
    const here = math.vec3(start[0], start[1], start[2]);
    const there = math.vec3(finish[0], finish[1], finish[2]);
    const share = simulation.castStatic(here, there, .{ .ignore = &.{}, .min_width = 0 }) orelse return null;
    return share * math.length3(there - here)[0];
}

/// How big a model is, for whoever measures somebody of this session's world.
pub fn boundsLookup(self: *Session) model_bounds.Lookup {
    return .{ .ctx = self, .boundsFn = boundsOf };
}

fn boundsOf(ctx: *anyopaque, reference: []const u8) ?gltf.Bounds {
    const self = from(ctx);
    const stories = &self.stories;
    if (stories.bounds.get(reference)) |known| return known;
    const measured = prefab_ops.modelMeasure(self).bounds(reference);
    const name = stories.allocator.dupe(u8, reference) catch return measured;
    stories.bounds.put(stories.allocator, name, measured) catch stories.allocator.free(name);
    return measured;
}

/// Where the face of the character whose model is on `entity` is, in what it plays.
fn faceOf(ctx: *anyopaque, world: *const world_mod.World, entity: Entity) ?story.camera_rig.Face {
    const self = from(ctx);
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    const entry = self.animation_library.get(renderer.getMesh()) orelse return null;
    const bounds = boundsOf(ctx, renderer.getMesh()) orelse return null;
    const span: [2]f32 = .{ bounds.min[1], bounds.max[1] };
    const turned = animation.bone_turns.of(self.animation_library.frameAllocator(), world, entity, &entry.model, 0);
    var found = face_mod.of(&entry.model, entry.import_root, span, world.getComponent(entity, components.Animator), turned) orelse return null;
    if (lyingFace(self, world, entity, entry, span)) |lying| found.eyes = math.lerp(found.eyes, lying.eyes, lying.share);
    const to_world = world_matrices.worldOf(world, entity);
    const eyes = math.mul(math.vec4(found.eyes[0], found.eyes[1], found.eyes[2], 1), to_world);
    return .{ .eyes = .{ eyes[0], eyes[1], eyes[2] }, .crown = found.crown * math.length3(to_world[1])[0] };
}

/// Where the face of one who fell is, and how much of that counts: all of it while they
/// lie, less and less of it as they are back in their clips. Null for who stands.
fn lyingFace(self: *Session, world: *const world_mod.World, entity: Entity, entry: *const animation.library.Entry, span: [2]f32) ?struct { eyes: math.Vec, share: f32 } {
    const body = animation.body_pose.of(world, entity) orelse return null;
    if (body.hold == .none) return null;
    const scratch = self.animation_library.frameAllocator();
    const plan = animation.layers.planOf(scratch, world, entity, &entry.model) orelse return null;
    const pose = animation.layers.evaluate(scratch, &entry.model, &plan) catch return null;
    const face = face_mod.inPose(&entry.model, entry.import_root, span, &pose) orelse return null;
    return .{ .eyes = face.eyes, .share = if (body.hold == .limp) 1 else @max(body.placed, body.clip_share) };
}

/// A body a key holds in place has no speed of its own: what it fell or was
/// pushed with since is not kept.
fn rest(self: *Session, body: Entity) void {
    const simulation = self.physics orelse return;
    if (!self.world.hasComponent(body, components.RigidBody) and !self.world.hasComponent(body, components.CharacterBody)) return;
    const speed = simulation.getVelocity(body) orelse return;
    if (math.length3(speed)[0] > 0) _ = simulation.setVelocity(body, math.vec3_zero);
    _ = simulation.setAngularVelocity(body, math.vec3_zero);
}

// ─── Sounds ──────────────────────────────────────────────────────────────────

fn startSound(self: *Session, owner: Entity, wanted: *const runner_mod.Cue.Sound) void {
    // Nothing of a skipped rest is heard. A step that a rollback runs again asks
    // again, as a script does: the mixer stops what nobody asks for.
    if (self.stories.hurrying) return;
    const bus = @tagName(wanted.bus);
    audio_ops.scriptSound(self, wanted.from orelse owner, wanted.file, bus);
    // A voice in a conversation says what is read already.
    if (!wanted.talk) subtitle_ops.heard(self, wanted.file, if (wanted.from) |entity| .{ .entity = entity } else .nowhere, owner);
    const sound = self.audio orelse return;
    const handle = sound.playOneShot(wanted.file, .{
        .volume = wanted.volume,
        .pitch = wanted.pitch,
        .bus = bus,
        .position = if (wanted.from) |entity| world_matrices.positionOf(&self.world, entity) else null,
    });
    if (handle == 0) return;
    self.stories.sounds.append(self.stories.allocator, .{ .owner = owner, .handle = handle, .from = wanted.from, .talk = wanted.talk }) catch {};
}

/// What a time line, or a conversation, of `owner` started stops.
fn silence(self: *Session, owner: Entity, talk: bool) void {
    if (!talk) self.subtitles.now.silence(owner);
    const sound = self.audio orelse return;
    const sounds = &self.stories.sounds;
    var index: usize = 0;
    while (index < sounds.items.len) {
        if (sounds.items[index].owner != owner or sounds.items[index].talk != talk) {
            index += 1;
            continue;
        }
        _ = sound.stopSound(sounds.items[index].handle);
        _ = sounds.orderedRemove(index);
    }
}

/// Each sound goes with the one it is heard from and stands still with its
/// time line; the ears are where the picture is taken.
fn tendSounds(self: *Session) void {
    const sound = self.audio orelse return;
    const active = components.camera_mod.activeEntity(&self.world);
    const filming = if (active) |camera| self.world.hasComponent(camera, Timeline) or self.world.hasComponent(camera, story.film_stage.TalkCamera) else false;
    sound.ears = if (filming) active else null;
    const sounds = &self.stories.sounds;
    var index: usize = 0;
    while (index < sounds.items.len) {
        const playing = &sounds.items[index];
        if (playing.talk and !isSpeaking(self, playing.owner)) {
            _ = sound.stopSound(playing.handle);
            _ = sounds.orderedRemove(index);
            continue;
        }
        const line = self.world.getComponent(playing.owner, Timeline);
        const paused = if (line) |clock| clock.state == .paused and !clock.hold else false;
        if (!playing.paused and !sound.isSoundPlaying(playing.handle)) {
            _ = sounds.orderedRemove(index);
            continue;
        }
        // The time line itself was taken away, or its level was.
        if (!playing.talk and line == null) {
            _ = sound.stopSound(playing.handle);
            _ = sounds.orderedRemove(index);
            continue;
        }
        if (paused != playing.paused) {
            _ = sound.setSoundPaused(playing.handle, paused);
            playing.paused = paused;
        }
        if (playing.from) |entity| {
            if (self.world.isAlive(entity)) _ = sound.setSoundPosition(playing.handle, world_matrices.positionOf(&self.world, entity));
        }
        index += 1;
    }
}

/// Whoever was taken away in the middle of a line has nothing more to say.
fn isSpeaking(self: *const Session, owner: Entity) bool {
    const talk = self.world.getComponent(owner, Talk) orelse return false;
    return talk.state == .on;
}

// ─── Screens ─────────────────────────────────────────────────────────────────

/// Bring a time line's screen up, or take it down. Asked every step; what is up
/// already, or was put up by the game, is left alone, and so is one the player
/// closed meanwhile.
fn putScreen(self: *Session, owner: Entity, name: []const u8, shown: bool) void {
    const screens = &self.stories.screens;
    const known: ?usize = for (screens.items, 0..) |*screen, index| {
        if (screen.owner == owner and std.mem.eql(u8, screen.slice(), name)) break index;
    } else null;
    if (shown == (known != null)) return;
    if (known) |index| {
        const gone = screens.orderedRemove(index);
        if (!gone.lent) _ = screen_ops.hideScreenNamed(self, name);
        return;
    }
    if (name.len > ui.stack.max_name_len) return;
    var row: Stories.Shown = .{ .owner = owner, .len = @intCast(name.len), .lent = self.screens.isShown(name) };
    @memcpy(row.name[0..name.len], name);
    // Noted whether it comes up or not: one that can't is not tried every step.
    screens.append(self.stories.allocator, row) catch return;
    screen_ops.showScreenNamed(self, name, false) catch |err| {
        log.warn("{s}: the screen \"{s}\" does not come up ({s})", .{ fileOf(self, owner), name, @errorName(err) });
    };
}

/// The screens of a time line that is gone itself: its entity was destroyed, or its
/// level swapped for the next one.
fn takeDownLeft(self: *Session) void {
    var index: usize = 0;
    while (index < self.stories.screens.items.len) {
        const owner = self.stories.screens.items[index].owner;
        if (self.world.hasComponent(owner, Timeline)) {
            index += 1;
            continue;
        }
        takeDown(self, owner);
        index = 0;
    }
}

fn takeDown(self: *Session, owner: Entity) void {
    const screens = &self.stories.screens;
    var index: usize = 0;
    while (index < screens.items.len) {
        if (screens.items[index].owner != owner) {
            index += 1;
            continue;
        }
        const gone = screens.orderedRemove(index);
        if (!gone.lent) _ = screen_ops.hideScreenNamed(self, gone.slice());
    }
}

fn fileOf(self: *const Session, owner: Entity) []const u8 {
    const line = self.world.getComponent(owner, Timeline) orelse return "a time line";
    return line.getFile();
}

test {
    _ = @import("story_ops_tests.zig");
    _ = @import("story_ops_skip_tests.zig");
    _ = @import("story_ops_left_tests.zig");
    _ = @import("story_agents_tests.zig");
    _ = @import("film_fall_tests.zig");
}
