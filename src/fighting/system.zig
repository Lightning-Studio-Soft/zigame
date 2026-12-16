//! **The fighting system** (docs/FIGHTING.md → "In a scene"): every
//! `FightStage` steps its two `Fighter`s as one integer `Match` each frame.
//!
//! All of a fight's state lives in the two components (and the stage's), so
//! a world snapshot — the editor's Play/Stop, the netcode's save/restore — is
//! the fight's too; the match is assembled from them, stepped and written
//! back, and the fighters' `Transform`s follow. Movesets are files, loaded
//! once per session by `Library` (a bad file warns once and the fight waits).
//!
//! Input goes through `InputSource`, so the host decides what a player is: the
//! Session reads each player's own slot, which is its keyboard's, its
//! controller's or a network peer's, and says whose keyboard a player with
//! none of its own borrows (`readInput`).
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.fighting);
const fighter_mod = @import("../components/fighter.zig");
const stage_mod = @import("../components/fight_stage.zig");
const Animator = @import("../components/animator.zig").Animator;
const MeshRenderer = @import("../components/mesh_renderer.zig").MeshRenderer;
const Sprite = @import("../components/sprite.zig").Sprite;
const SpriteAnimator = @import("../components/sprite_animator.zig").SpriteAnimator;
const HitFlash = @import("../components/hit_flash.zig").HitFlash;
const PostProcess = @import("../components/post_process.zig").PostProcess;
const FightCamera = @import("../components/fight_camera.zig").FightCamera;
const motion = @import("motion.zig");
const frame_data = @import("frame_data.zig");
const match_mod = @import("match.zig");
const camera = @import("camera.zig");
const training = @import("training.zig");
const animation = @import("animation.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const Fighter = fighter_mod.Fighter;
const FightStage = stage_mod.FightStage;
const Moveset = frame_data.Moveset;

/// Largest moveset file read.
pub const max_moveset_bytes: usize = 1 << 20;

/// One loaded moveset and the arena that holds it.
const Entry = struct {
    arena: std.heap.ArenaAllocator,
    moveset: Moveset,
};

/// **The session's movesets**, by project-relative path.
pub const Library = struct {
    allocator: Allocator,
    root: []const u8 = "",
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Paths that failed: warned about once, until the file changes.
    failed: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: Allocator) Library {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Library) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.failed.deinit(self.allocator);
        if (self.root.len != 0) self.allocator.free(self.root);
    }

    /// Point at a project (copies the path) and forget every moveset.
    pub fn setRoot(self: *Library, root: []const u8) void {
        self.clear();
        if (self.root.len != 0) self.allocator.free(self.root);
        self.root = self.allocator.dupe(u8, root) catch "";
    }

    pub fn clear(self: *Library) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.arena.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.entries.clearRetainingCapacity();
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| self.allocator.free(key.*);
        self.failed.clearRetainingCapacity();
    }

    /// A file changed on disk: read it afresh next time.
    pub fn invalidate(self: *Library, path: []const u8) void {
        if (self.entries.fetchRemove(path)) |removed| {
            self.allocator.free(removed.key);
            removed.value.arena.deinit();
            self.allocator.destroy(removed.value);
        }
        if (self.failed.fetchRemove(path)) |removed| self.allocator.free(removed.key);
    }

    /// Put an already-parsed moveset under `path` (tests, and a host that
    /// has the text in memory). Takes the text; parses it into its own arena.
    pub fn put(self: *Library, path: []const u8, text: []const u8, diagnostic: *frame_data.Diagnostic) frame_data.ParseError!void {
        self.invalidate(path);
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer entry.arena.deinit();
        const copy = try entry.arena.allocator().dupe(u8, text);
        entry.moveset = try frame_data.parse(entry.arena.allocator(), copy, diagnostic);
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.entries.put(self.allocator, key, entry);
    }

    /// The moveset at `path`, loaded the first time; null when it cannot be had.
    pub fn get(self: *Library, path: []const u8) ?*const Moveset {
        if (path.len == 0) return null;
        if (self.entries.get(path)) |entry| return &entry.moveset;
        if (self.failed.contains(path)) return null;
        self.load(path) catch |err| {
            if (err != error.NoProject) log.warn("{s}: moveset not loaded ({s})", .{ path, @errorName(err) });
            const key = self.allocator.dupe(u8, path) catch return null;
            self.failed.put(self.allocator, key, {}) catch self.allocator.free(key);
            return null;
        };
        return &self.entries.get(path).?.moveset;
    }

    fn load(self: *Library, path: []const u8) !void {
        if (self.root.len == 0) return error.NoProject;
        const absolute = (try asset_path.joinUnder(self.allocator, self.root, path)) orelse return error.OutsideProject;
        defer self.allocator.free(absolute);
        const text = try std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, self.allocator, .limited(max_moveset_bytes));
        defer self.allocator.free(text);
        var diagnostic: frame_data.Diagnostic = .{};
        self.put(path, text, &diagnostic) catch |err| {
            if (err == error.InvalidMoveset) log.warn("{s}: {s}: {s}", .{ path, diagnostic.pathText(), diagnostic.messageText() });
            return err;
        };
    }
};

/// How a host answers "is this action down for this fighter".
pub const InputSource = struct {
    context: *anyopaque,
    heldFn: *const fn (context: *anyopaque, player: u8, name: []const u8) bool,
    /// **Whose keyboard a player borrows**: the slot a fighter on `player`
    /// also reads its PREFIXED names from — two people at one keyboard, the
    /// second on `p2_` keys in the keyboard's slot. 0 is none: the player
    /// holds a controller (or the keyboard) of its own, or is a network peer,
    /// and its own slot is all it reads. Null: slot 1 for every player, as a
    /// host that knows no controllers had it.
    borrowFn: ?*const fn (context: *anyopaque, player: u8) u8 = null,

    pub fn held(self: InputSource, player: u8, name: []const u8) bool {
        return self.heldFn(self.context, player, name);
    }

    /// The slot `player`'s prefixed names are borrowed from, or 0.
    pub fn borrow(self: InputSource, player: u8) u8 {
        const answer = if (self.borrowFn) |call| call(self.context, player) else 1;
        return if (answer == player) 0 else answer;
    }

    /// Nobody presses anything.
    pub const none: InputSource = .{ .context = undefined, .heldFn = struct {
        fn never(_: *anyopaque, _: u8, _: []const u8) bool {
            return false;
        }
    }.never };
};

/// Where a frame's fight events go (the event trace, sounds, a camera, Lua scripts).
pub const EventSink = struct {
    context: *anyopaque,
    recordFn: *const fn (context: *anyopaque, stage: Entity, attacker: Entity, defender: Entity, event: match_mod.Event, move_name: []const u8) void,
    /// Optional round/match lifecycle callback (`round_start`, `round_end`, `match_end`).
    phaseFn: ?*const fn (context: *anyopaque, stage: Entity, winner: Entity, loser: Entity, event: match_mod.Event) void = null,
};

/// **One frame of every fight in the world**, then every `FightCamera`.
pub fn tick(world: *World, library: *Library, input: InputSource, sink: ?EventSink, dt: f32) void {
    for (world.entitiesWith(FightStage)) |stage_entity| tickStage(world, library, input, sink, stage_entity);
    camera.tick(world, dt);
}

fn tickStage(world: *World, library: *Library, input: InputSource, sink: ?EventSink, stage_entity: Entity) void {
    const stage = world.getComponentMut(stage_entity, FightStage) orelse return;
    const entities = [2]Entity{ stage.fighter_a, stage.fighter_b };
    if (entities[0] == entities[1]) return;
    var fighters: [2]*Fighter = undefined;
    var sets: [2]*const Moveset = undefined;
    for (entities, 0..) |entity, index| {
        if (entity == sparse_set.null_entity or !world.isAlive(entity)) return;
        const fighter = world.getComponentMut(entity, Fighter) orelse return;
        fighters[index] = fighter;
        sets[index] = library.get(fighter.movesetPath()) orelse return;
    }
    // The stage pointer may move when fighters are fetched: fetch it again.
    const live_stage = world.getComponentMut(stage_entity, FightStage) orelse return;
    const config = stageConfig(live_stage.*);

    if (!live_stage.ready or !fighters[0].ready or !fighters[1].ready) startRound(live_stage, fighters, sets, config);

    var fight = assemble(live_stage.*, fighters, config);
    var inputs: [2]match_mod.Input = .{ .{}, .{} };
    if (live_stage.phase == .fight) {
        // Read before the loop below clears it: training's dummy must not
        // replace what `zigame.fight.set_input` gave fighter B this frame.
        const scripted_b = fighters[1].override_active;
        for (fighters, sets, 0..) |fighter, set, index| {
            if (fighter.override_active) {
                inputs[index] = fighter.override_input;
                fighter.override_active = false;
            } else {
                inputs[index] = readInput(input, fighter, set, fighters[0].player == fighters[1].player);
            }
        }
        if (live_stage.training and !scripted_b) inputs[1] = dummyInput(live_stage, &fight, sets, inputs[1]);
    } else {
        for (fighters) |fighter| fighter.override_active = false;
    }
    fight.step(sets, inputs);
    if (live_stage.training and live_stage.phase == .fight) trainingAfterStep(live_stage, &fight, sets);
    live_stage.phase_frames +|= 1;
    if (live_stage.shake > 0) live_stage.shake -= 1;
    if (live_stage.cinematic_frames > 0) live_stage.cinematic_frames -= 1;
    if (live_stage.cinematic_frames == 0) live_stage.cinematic_side = 0;
    // A super's first frame: the camera's close shot, for the move's startup
    // and a little after.
    for (0..2) |index| {
        const state = fight.fighters[index].state;
        if (state.action != .attack or state.move == match_mod.no_move or state.frame != 1) continue;
        const move = sets[index].moves[state.move];
        if (move.level != .super) continue;
        live_stage.cinematic_side = @intCast(index + 1);
        live_stage.cinematic_frames = @min(move.total, move.startup() + 24);
    }
    for (fight.frameEvents()) |event| {
        if (event.hitstop > live_stage.shake) live_stage.shake = event.hitstop;
    }

    var phase_event: ?match_mod.Event = null;
    switch (live_stage.phase) {
        .intro => if (live_stage.phase_frames >= live_stage.intro_frames) {
            setPhase(live_stage, .fight);
            phase_event = .{ .kind = .round_start, .attacker = 0, .move = match_mod.no_move, .damage = live_stage.round };
        },
        .fight => {
            if (fight.hitstop == 0 and !live_stage.training) live_stage.round_frames +|= 1;
            const limit = @as(u32, live_stage.round_seconds) * 60;
            if (live_stage.round_seconds > 0) {
                const left = if (live_stage.round_frames >= limit) 0 else (limit - live_stage.round_frames + 59) / 60;
                live_stage.time_left = @intCast(left);
            }
            const ko_a = fight.fighters[0].state.action == .ko;
            const ko_b = fight.fighters[1].state.action == .ko;
            const timed_out = live_stage.round_seconds > 0 and live_stage.round_frames >= limit;
            if (!live_stage.training and (ko_a or ko_b or timed_out)) {
                const health_a = fight.fighters[0].state.health;
                const health_b = fight.fighters[1].state.health;
                // A KO wins; a double KO or a draw on time gives both the round.
                const a_wins = (ko_b and !ko_a) or (!ko_a and !ko_b and health_a > health_b) or (ko_a == ko_b and health_a == health_b);
                const b_wins = (ko_a and !ko_b) or (!ko_a and !ko_b and health_b > health_a) or (ko_a == ko_b and health_a == health_b);
                if (a_wins) live_stage.wins_a +|= 1;
                if (b_wins) live_stage.wins_b +|= 1;
                setPhase(live_stage, .round_over);
                phase_event = .{ .kind = .round_end, .attacker = if (b_wins and !a_wins) 1 else 0, .move = match_mod.no_move, .damage = live_stage.round };
            }
        },
        .round_over => if (live_stage.phase_frames >= live_stage.outro_frames) {
            if (live_stage.wins_a >= live_stage.rounds_to_win or live_stage.wins_b >= live_stage.rounds_to_win) {
                setPhase(live_stage, .match_over);
                phase_event = .{ .kind = .match_end, .attacker = if (live_stage.wins_b > live_stage.wins_a) 1 else 0, .move = match_mod.no_move, .damage = live_stage.round };
            } else {
                live_stage.round +|= 1;
                live_stage.ready = false;
            }
        },
        .match_over => {},
    }

    writeBack(live_stage, fighters, &fight);
    placeFighters(world, stage_entity, entities, &fight);
    showBoxes(world, stage_entity, fighters, sets, &fight);
    for (entities, sets, 0..) |entity, set, index| pose(world, entity, fight.fighters[index].state, set);
    present(world, stage_entity, entities, sets, &fight);
    if (sink) |events| {
        for (fight.frameEvents()) |event| {
            const attacker = entities[event.attacker];
            const defender = entities[1 - @as(usize, event.attacker)];
            const set = sets[event.attacker];
            const name = if (event.move != match_mod.no_move and event.move < set.moves.len) set.moves[event.move].name else "";
            events.recordFn(events.context, stage_entity, attacker, defender, event, name);
        }
        if (phase_event) |event| {
            if (events.phaseFn) |notify| {
                const winner = entities[event.attacker];
                const loser = entities[1 - @as(usize, event.attacker)];
                notify(events.context, stage_entity, winner, loser, event);
            }
        }
    }
}

/// Restart a fight stage for a clean rematch (resets rounds, wins, meter, projectiles).
pub fn rematch(world: *World, stage_entity: Entity) bool {
    const stage = world.getComponentMut(stage_entity, FightStage) orelse return false;
    stage.wins_a = 0;
    stage.wins_b = 0;
    stage.round = 1;
    stage.ready = false;
    stage.phase = .intro;
    stage.phase_frames = 0;
    stage.round_frames = 0;
    stage.hitstop = 0;
    stage.thawed = 0;
    stage.shake = 0;
    stage.cinematic_side = 0;
    stage.cinematic_frames = 0;
    stage.projectiles = @splat(.{});
    const fighter_a = stage.fighter_a;
    const fighter_b = stage.fighter_b;
    if (fighter_a != sparse_set.null_entity) {
        if (world.getComponentMut(fighter_a, Fighter)) |fighter| {
            fighter.ready = false;
            fighter.override_active = false;
        }
    }
    if (fighter_b != sparse_set.null_entity) {
        if (world.getComponentMut(fighter_b, Fighter)) |fighter| {
            fighter.ready = false;
            fighter.override_active = false;
        }
    }
    return true;
}

fn setPhase(stage: *FightStage, phase: stage_mod.Phase) void {
    stage.phase = phase;
    stage.phase_frames = 0;
}

fn stageConfig(stage: FightStage) match_mod.Stage {
    // A negative width made `std.math.clamp(x, -wall, wall)` assert on the
    // first frame (a scene file is a stranger's): never below zero.
    return .{
        .half_width = metres(stage.half_width),
        .max_distance = metres(stage.max_distance),
        .start_distance = metres(stage.start_distance),
    };
}

fn metres(value: f32) frame_data.Unit {
    return @max(frame_data.unitsFromMetres(value) catch 0, 0);
}

/// A round's start: both at their marks with full health, the timer full.
fn startRound(stage: *FightStage, fighters: [2]*Fighter, sets: [2]*const Moveset, config: match_mod.Stage) void {
    const fresh = match_mod.Match.start(sets, config);
    for (fighters, 0..) |fighter, index| {
        const kept_meter = if (fighter.ready) fighter.state.meter else 0;
        fighter.state = fresh.fighters[index].state;
        fighter.state.meter = kept_meter;
        fighter.input = .{};
        fighter.ready = true;
    }
    if (!stage.ready and stage.round <= 1) {
        stage.wins_a = 0;
        stage.wins_b = 0;
        stage.round = 1;
    }
    stage.hitstop = 0;
    stage.thawed = 0;
    stage.round_frames = 0;
    stage.time_left = stage.round_seconds;
    stage.projectiles = @splat(.{});
    stage.ready = true;
    setPhase(stage, .intro);
}

fn assemble(stage: FightStage, fighters: [2]*Fighter, config: match_mod.Stage) match_mod.Match {
    var fight: match_mod.Match = .{
        .stage = config,
        .projectiles = stage.projectiles,
        .hitstop = stage.hitstop,
        .thawed = stage.thawed,
        .frame = stage.frame,
    };
    for (fighters, 0..) |fighter, index| fight.fighters[index] = .{ .state = fighter.state, .input = fighter.input };
    return fight;
}

fn writeBack(stage: *FightStage, fighters: [2]*Fighter, fight: *const match_mod.Match) void {
    stage.hitstop = fight.hitstop;
    stage.thawed = fight.thawed;
    stage.frame = fight.frame;
    stage.projectiles = fight.projectiles;
    for (fighters, 0..) |fighter, index| {
        const state = fight.fighters[index].state;
        fighter.state = state;
        fighter.input = fight.fighters[index].input;
        fighter.health = state.health;
        fighter.meter = state.meter;
        fighter.combo = state.combo;
        fighter.action = state.action;
    }
}

/// yaw +90° and −90° about Y: a model facing +Z turned to face ±X. Written
/// as constants so every machine writes the same bits.
const face_right: math.Quat = .{ 0, 0.70710677, 0, 0.70710677 };
const face_left: math.Quat = .{ 0, -0.70710677, 0, 0.70710677 };

fn placeFighters(world: *World, stage_entity: Entity, entities: [2]Entity, fight: *const match_mod.Match) void {
    const origin: math.Vec = if (world.getComponent(stage_entity, Transform)) |transform| transform.position else math.vec3_zero;
    const units: f32 = @floatFromInt(frame_data.units_per_metre);
    for (entities, 0..) |entity, index| {
        const state = fight.fighters[index].state;
        const turn = if (world.getComponent(entity, Fighter)) |fighter| fighter.turn_model else false;
        const transform = world.getComponentMut(entity, Transform) orelse continue;
        transform.position = .{
            origin[0] + @as(f32, @floatFromInt(state.x)) / units,
            origin[1] + @as(f32, @floatFromInt(state.y)) / units,
            origin[2],
            0,
        };
        const has_sprite_only = world.getComponent(entity, Sprite) != null and world.getComponent(entity, MeshRenderer) == null;
        if (turn and !has_sprite_only) transform.rotation = if (state.facing == .right) face_right else face_left;
        flipSprites(world, entity, state.facing == .left);
    }
}

fn flipSprites(world: *World, entity: Entity, flip_left: bool) void {
    if (world.getComponentMut(entity, Sprite)) |sprite| sprite.flip_x = flip_left;
    const children = world.getChildren(entity) orelse return;
    for (children) |child| {
        if (world.getComponentMut(child, Sprite)) |sprite| sprite.flip_x = flip_left;
    }
}

/// **Pose the fighter's model or sprite** (docs/FIGHTING.md → "Animation"): every
/// `Animator` or `SpriteAnimator` on the fighter's entity and on its children plays
/// the clip its state names at the state's frame (`fighting/animation.zig`). The fight
/// owns the clip, the time and the loop, and stops the animator's own clock
/// (`playing` off): nothing but the fight moves the pose, so hit-stop freezes
/// it and a rollback, which restores the fight, re-poses it.
fn pose(world: *World, entity: Entity, state: match_mod.State, set: *const Moveset) void {
    const shown = animation.poseFor(state, set);
    setPose(world, entity, shown);
    const children = world.getChildren(entity) orelse return;
    for (children) |child| setPose(world, child, shown);
}

fn setPose(world: *World, entity: Entity, shown: animation.Pose) void {
    if (world.getComponentMut(entity, Animator)) |animator| {
        animator.setClip(shown.clip);
        animator.time = shown.seconds();
        animator.loop = shown.loop;
        animator.playing = false;
    }
    if (world.getComponentMut(entity, SpriteAnimator)) |sprite_anim| {
        const len = @min(shown.clip.len, sprite_anim.state.len - 1);
        @memcpy(sprite_anim.state[0..len], shown.clip[0..len]);
        sprite_anim.state[len] = 0;
        sprite_anim.state_len = @intCast(len);
        sprite_anim.playing = false;
        if (sprite_anim.current()) |clip| {
            const count: u32 = @max(clip.count, 1);
            const cell_offset: u32 = if (shown.loop)
                @as(u32, shown.frame) % count
            else
                @min(@as(u32, shown.frame), count - 1);
            if (world.getComponentMut(entity, Sprite)) |sprite| {
                sprite.frame = @as(u32, clip.first) + cell_offset;
            }
        }
    }
}

/// **The fight's presentation**, from this frame's events: a hit sets the
/// `HitFlash` of the one it hit (its entity's and its children's) to full,
/// and a hit whose move has `impact_frames` starts the impact look on the
/// `PostProcess` of every `FightCamera` framing this stage. Both are
/// components, so a rollback restores them with the fight.
fn present(world: *World, stage_entity: Entity, entities: [2]Entity, sets: [2]*const Moveset, fight: *const match_mod.Match) void {
    for (fight.frameEvents()) |event| {
        if (event.kind != .hit) continue;
        flash(world, entities[1 - @as(usize, event.attacker)]);
        const set = sets[event.attacker];
        if (event.move == match_mod.no_move or event.move >= set.moves.len) continue;
        const frames = set.moves[event.move].hit.impact_frames;
        if (frames > 0) impact(world, stage_entity, frames);
    }
}

fn flash(world: *World, entity: Entity) void {
    flashOne(world, entity);
    const children = world.getChildren(entity) orelse return;
    for (children) |child| flashOne(world, child);
}

fn flashOne(world: *World, entity: Entity) void {
    if (world.getComponent(entity, HitFlash) == null) return;
    const hit_flash = world.getComponentMut(entity, HitFlash) orelse return;
    hit_flash.strength = 1;
}

fn impact(world: *World, stage_entity: Entity, frames: u8) void {
    for (world.entitiesWith(FightCamera)) |entity| {
        const framing = world.getComponent(entity, FightCamera) orelse continue;
        if (framing.stage != stage_entity) continue;
        if (world.getComponent(entity, PostProcess) == null) continue;
        const post = world.getComponentMut(entity, PostProcess) orelse continue;
        post.impact_frames = @max(post.impact_frames, @as(i32, frames));
    }
}

/// Write each fighter's boxes this frame, in world metres, for the overlay.
fn showBoxes(world: *World, stage_entity: Entity, fighters: [2]*Fighter, sets: [2]*const Moveset, fight: *const match_mod.Match) void {
    const origin: math.Vec = if (world.getComponent(stage_entity, Transform)) |transform| transform.position else math.vec3_zero;
    for (fighters, sets, 0..) |fighter, set, index| {
        const state = fight.fighters[index].state;
        fighter.shown_count = 0;
        fighter.plane_z = origin[2];
        var hurt_buffer: [8]frame_data.Box = undefined;
        for (match_mod.hurtBoxes(state, set, &hurt_buffer)) |hurt| addShown(fighter, .hurt, match_mod.worldBox(state, hurt), origin);
        addShown(fighter, .push, match_mod.worldBox(state, match_mod.pushBox(state, set)), origin);
        var attack_buffer: [8]frame_data.TimedBox = undefined;
        for (match_mod.attackBoxes(state, set, &attack_buffer)) |timed| addShown(fighter, timed.kind, match_mod.worldBox(state, timed.box), origin);
        for (fight.projectiles) |proj| {
            if (proj.active and proj.owner == index) addShown(fighter, .hit, match_mod.projectileBox(proj), origin);
        }
    }
}

fn addShown(fighter: *Fighter, kind: frame_data.BoxKind, placed: match_mod.WorldBox, origin: math.Vec) void {
    if (fighter.shown_count == fighter_mod.max_shown) return;
    const per_metre: f32 = @floatFromInt(frame_data.units_per_metre);
    fighter.shown[fighter.shown_count] = .{
        .kind = kind,
        .min = .{ origin[0] + @as(f32, @floatFromInt(placed.left)) / per_metre, origin[1] + @as(f32, @floatFromInt(placed.bottom)) / per_metre },
        .max = .{ origin[0] + @as(f32, @floatFromInt(placed.right)) / per_metre, origin[1] + @as(f32, @floatFromInt(placed.top)) / per_metre },
    };
    fighter.shown_count += 1;
}

/// Training: fighter B's input from the dummy — a stance, blocking, player
/// two's own input while recording, or the recording played back.
fn dummyInput(stage: *FightStage, fight: *const match_mod.Match, sets: [2]*const Moveset, live: match_mod.Input) match_mod.Input {
    if (stage.dummy != stage.dummy_last) {
        switch (stage.dummy) {
            .record => stage.recorder.startRecording(),
            .playback => stage.recorder.startPlayback(),
            else => {},
        }
        stage.dummy_last = stage.dummy;
    }
    stage.recorder.mode = switch (stage.dummy) {
        .player => return live,
        .stand => .stand,
        .crouch => .crouch,
        .jump => .jump,
        .block_all => .block_all,
        .record => .record,
        .playback => .playback,
    };
    return stage.recorder.input(fight, sets, 1, live);
}

/// Training, after the frame: the advantage readout, recovery from lethal combos,
/// and health back to full once a fighter can act again (the combo is over).
fn trainingAfterStep(stage: *FightStage, fight: *match_mod.Match, sets: [2]*const Moveset) void {
    stage.readout.observe(fight);
    if (stage.readout.last) |measured| stage.advantage = measured;
    for (&fight.fighters, sets) |*fighter, set| {
        const state = &fighter.state;
        if (state.action == .ko) {
            state.health = set.health;
            state.action = .knockdown;
            state.stun = @min(set.knockdown_frames, 20);
            state.frame = 0;
            state.move = match_mod.no_move;
        } else if (state.actionable() and state.health < set.health) {
            state.health = set.health;
        }
    }
}

/// A fighter's controls this frame: the four directions and the moveset's
/// buttons, each an input-map action — read from the fighter's own player
/// slot (its own pad, or a remote peer) by its plain name and, when it has a
/// prefix, by its prefixed one; and by the prefixed name from the slot of the
/// keyboard it borrows when nobody holds a controller for its player (two
/// people at one keyboard, `InputSource.borrow`). Two fighters given one
/// player (`shared`) are told apart by their prefixes: a prefixed one's plain
/// names are the other's, and it reads only its own.
fn readInput(input: InputSource, fighter: *const Fighter, set: *const Moveset, shared: bool) match_mod.Input {
    const prefix = fighter.inputPrefix();
    const Reader = struct {
        source: InputSource,
        player: u8,
        prefix: []const u8,
        plain: bool,
        borrowed: u8,
        buffer: [64]u8 = undefined,

        fn down(self: *@This(), name: []const u8) bool {
            if (self.plain and self.source.held(self.player, name)) return true;
            if (self.prefix.len == 0) return false;
            const full = std.fmt.bufPrint(&self.buffer, "{s}{s}", .{ self.prefix, name }) catch return false;
            if (self.source.held(self.player, full)) return true;
            return self.borrowed != 0 and self.source.held(self.borrowed, full);
        }
    };
    var reader: Reader = .{
        .source = input,
        .player = fighter.player,
        .prefix = prefix,
        .plain = !shared or prefix.len == 0,
        .borrowed = if (prefix.len == 0) 0 else input.borrow(fighter.player),
    };
    var result: match_mod.Input = .{ .stick = .{
        .left = reader.down("left"),
        .right = reader.down("right"),
        .up = reader.down("up"),
        .down = reader.down("down"),
    } };
    var scratch: [1]u8 = undefined;
    for (0..set.buttons.len) |index| {
        if (reader.down(set.actionFor(index, &scratch))) {
            result.buttons |= @as(motion.Buttons, 1) << @intCast(index);
        }
    }
    return result;
}

test {
    _ = @import("system_tests.zig");
}
