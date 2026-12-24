//! **The ground of a `Planet` or a `TerrainVolume`, solid** (docs/PROCGEN.md →
//! "Collision"): which of their chunks stand in the physics world, and when.
//!
//! **The finest there is, under whatever moves.** What carries a body never depends on a
//! camera. The picture gets coarser with the distance, by metres, and is only a picture:
//! before a step, the finest chunks that something moving may come to stand up, one
//! static body each, wherever it is and whatever is drawn there. What nothing came near
//! for a while, and nothing lies on, goes again; what something sleeps on goes when there is
//! no other room for what moves. All of it is one level, so there is no border in it for a
//! ball or a ray to slip through.
//!
//! **Never the camera, never the clock.** What stands follows from the steps alone, in the
//! order of what moves and then of the keys, on any number of threads the same: Jolt
//! settles a tie between two contacts by the numbers of their bodies, so two peers must
//! hold the same ones, whatever each of them looks at.
//!
//! - A question (`ask`: a ray, a cast, an overlap) is answered from the shapes alone. It
//!   makes those on its way that nothing needed before, and no body.
//! - **Held, never dropped**: what has no ground yet, because there is no memory for it or
//!   no room (`State.most_standing`), stays where it is until it has. Where there is not
//!   room for all, each gets all it needs or none (`allot`).
//! - Dug or filled ground is another from the next step on, and what sleeps there wakes.
//! - A Stop, a loaded save and a moved origin empty the physics world. The shapes are kept
//!   here, and stand again without being made again.
//! - While stopped nothing is simulated and every question is answered all the same. The
//!   chunk below the camera stands, for who counts them, and the first tick begins with a
//!   physics world that never saw it.
const std = @import("std");
const ops_mod = @import("ops.zig");
const planet = @import("../procgen/planet.zig");
const chunk_world = @import("../procgen/chunk_world.zig");
const chunk_join = @import("../procgen/chunk_join.zig");
const edits_mod = @import("../procgen/edits.zig");
const physics = @import("../physics/physics.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const ground_place = @import("ground_place.zig");
const ground_chunks = @import("ground_chunks.zig");
const procgen_ops = @import("procgen_ops.zig");
const log = @import("../util/log.zig").scoped(.procgen);

const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const ChunkKey = planet.ChunkKey;
const ChunkWorld = planet.ChunkWorld;
const Box = edits_mod.Box;
const Swath = ground_place.Swath;
const Lay = ground_chunks.Lay;
const Met = ground_chunks.Met;
const Error = error{OutOfMemory};

/// What is around a body that its own speed does not take it through, metres: at rest a
/// hand's breadth, for what leans on it or nudges it. A fast one bounces, and knocks away
/// what it runs into, up to twice as far as it goes itself.
const least_margin: f32 = 0.1;
const most_margin: f32 = 1;
/// What is driven no further than this in a step knocks nothing out of its own margin.
const slow_way: f32 = 0.05;
/// Chunks about one thing that moves. What is wider than that is held.
const most_about: u64 = 32 * 32 * 32;
/// Steps a chunk stands after nothing came near it, and between two looks for those.
const stands_for: u64 = 120;
const tidied_every: u64 = 32;
/// Chunks a question has made at once, and how many it looks at before it asks for them.
/// The nearest hit ends it, so what is further along is made in vain.
const made_at_once: usize = 8;
const looked_at_once: usize = 32;
/// Finest chunks that may hold ground a region is looked for in, nearest first.
const most_in_region: usize = 1024;

/// The Session's voxel ground.
pub const State = struct {
    grounds: std.AutoArrayHashMapUnmanaged(Entity, Ground) = .empty,
    /// Bodies stand from while the game was stopped.
    looked: bool = false,
    /// Steps since the physics world last held nothing.
    steps: u64 = 0,
    /// Steps and questions since the start: what tells the chunks nobody asks for.
    clock: u64 = 0,
    /// What that was when the last step began.
    stepped: u64 = 0,
    standing: usize = 0,
    /// The most chunks that stand at once, of the bodies a physics world has room for.
    most_standing: usize = 2048,
    /// Chunks of one ground that are kept once a step is over, standing or not.
    most_kept: usize = 6144,
    warned_2d: bool = false,
    warned_scale: bool = false,
    warned_full: bool = false,
    /// There was no memory for some of it, and the step at which that was last so.
    starved: bool = false,
    starved_at: u64 = 0,
    /// Shapes made since the start: what a test counts.
    shapes_made: u64 = 0,
    // What the last look was about, kept for its memory.
    movers: std.ArrayList(physics.Mover) = .empty,
    absent: std.ArrayList(u64) = .empty,
    rising: std.ArrayList(Rise) = .empty,
    met: std.ArrayList(Met) = .empty,

    /// Before the physics world goes: the shapes are its own.
    pub fn deinit(self: *State, allocator: Allocator) void {
        for (self.grounds.values()) |*ground| ground.deinit(allocator);
        self.grounds.deinit(allocator);
        self.movers.deinit(allocator);
        self.absent.deinit(allocator);
        self.rising.deinit(allocator);
        self.met.deinit(allocator);
        self.* = undefined;
    }

    /// How many of `entity`'s chunks stand as bodies.
    pub fn bodyCount(self: *const State, entity: Entity) u32 {
        const ground = self.grounds.getPtr(entity) orelse return 0;
        var count: u32 = 0;
        var blocks = ground.blocks.valueIterator();
        while (blocks.next()) |block| count += @intFromBool(block.stands);
        return count;
    }
};

/// A chunk of one of the `grounds` that has to stand for one of the `movers`.
const Rise = struct { ground: u32, mover: u32, key: u64 };

/// A finest chunk that something came near or asked for.
const Block = struct {
    /// Null where there is no surface.
    mesh: ?physics.GroundMesh = null,
    /// What its triangles take up, in the ground's own space.
    bounds: Box = .{ .min = @splat(0), .max = @splat(0) },
    /// Of those triangles, 0 when there are none; and of the ones its body has.
    digest: u64 = 0,
    stood: u64 = 0,
    /// What its body takes up.
    stood_in: Box = .{ .min = @splat(0), .max = @splat(0) },
    /// When something last asked for it (`State.clock`), and the step at which something
    /// last came near what is solid of it.
    used: u64 = 0,
    needed: u64 = 0,
    /// The step at which something was last found to lie on it (`liesOn`), 0 for never.
    lain: u64 = 0,
    /// The step at which something last got it where not all could have theirs (`allot`).
    given: u64 = 0,
    stands: bool = false,
    /// It was dug or filled since.
    stale: bool = false,
};

/// The ground of one entity.
const Ground = struct {
    entity: Entity,
    /// The instance it is the ground of, and whether that went on from another then.
    serial: u64,
    goes_on: bool,
    place: ground_place.Place,
    past: ground_chunks.Past,
    /// By packed key: every chunk that was asked for and may hold ground.
    blocks: std.AutoHashMapUnmanaged(u64, Block) = .empty,
    /// Everywhere it was ever dug or filled.
    changed: ?Box = null,
    /// How often that was when `blocks` were last told, and when what sleeps was.
    seen: u64,
    roused: u64,
    /// Something that stands is not what is there now.
    outdated: bool = false,
    /// Where it was dug or filled before what it went back to (`Marks`), and what sleeps
    /// there was not told yet.
    untold: std.ArrayList(Box) = .empty,

    /// The ground of `instance`, nothing of it made.
    fn of(session: *Session, instance: *planet.Instance) Ground {
        const world = solidWorld(instance);
        const lay: Lay = .of(world);
        const changes = world.changes.count;
        return .{
            .entity = instance.entity,
            .serial = instance.serial,
            .goes_on = instance.before != null,
            .place = placeOf(session, instance.entity),
            .past = lay.past,
            .changed = lay.changed,
            .seen = changes,
            .roused = changes,
        };
    }

    fn deinit(self: *Ground, allocator: Allocator) void {
        var blocks = self.blocks.valueIterator();
        while (blocks.next()) |block| if (block.mesh) |mesh| mesh.release();
        self.blocks.deinit(allocator);
        self.untold.deinit(allocator);
    }

    fn layIn(self: *const Ground, world: *const ChunkWorld) Lay {
        return .{ .world = world, .past = self.past, .changed = self.changed };
    }

    /// Take note of where it was dug or filled since the last look.
    fn follow(self: *Ground, world: *const ChunkWorld) void {
        const changes = &world.changes;
        if (self.seen == changes.count) return;
        var held: [chunk_world.Changes.kept]Box = undefined;
        // An edit reaches as far (`ChunkWorld.editsTouching`): what is noted is a cell
        // bigger than its shape, and a chunk reads a cell past its box.
        const reach = world.editReach(0);
        for (changes.since(self.seen, &held)) |place| {
            const span: ground_chunks.Span = .about(world, place.min, place.max, @splat(reach));
            var blocks = self.blocks.iterator();
            while (blocks.next()) |entry| {
                if (!span.has(ChunkKey.unpack(entry.key_ptr.*))) continue;
                entry.value_ptr.stale = true;
                if (entry.value_ptr.stands) self.outdated = true;
            }
        }
        self.changed = ground_chunks.changedOf(world);
        self.seen = changes.count;
    }

    /// Whether the chunk with that packed key is made, and as the ground is now.
    fn knows(self: *const Ground, key: u64) bool {
        const block = self.blocks.getPtr(key) orelse return false;
        return !block.stale;
    }

    fn piece(self: *const Ground, mesh: physics.GroundMesh) physics.Piece {
        return .{ .entity = self.entity, .mesh = mesh, .position = self.place.position, .rotation = self.place.rotation };
    }
};

fn stateOf(session: *Session) *State {
    return &session.procgen.ground;
}

/// The 3D simulation, or null with one warning for a 2D project.
fn simulationOf(session: *Session) ?*physics.PhysicsWorld {
    const simulation = session.physics orelse return null;
    if (simulation.engine() == .three_d) return simulation;
    const state = stateOf(session);
    if (!state.warned_2d) {
        var instances = session.procgen.registry.iterator();
        while (instances.next()) |entry| if (entry.*.collision) {
            state.warned_2d = true;
            log.warn("entity {d}: a Planet or TerrainVolume has no collision in a 2D project (Box2D has no mesh bodies)", .{entry.*.entity});
            break;
        };
    }
    return null;
}

/// What a ground is the ground of, while that is there.
fn instanceOf(session: *Session, ground: *const Ground) ?*planet.Instance {
    const instance = session.procgen.registry.get(ground.entity) orelse return null;
    return if (instance.serial == ground.serial and (instance.before != null) == ground.goes_on) instance else null;
}

/// The world whose chunks are solid: the instance's own. While it goes on from another
/// (`Instance.before`) that has its chunks in other places, it is that one's, all of it.
fn solidWorld(instance: *planet.Instance) *ChunkWorld {
    const before = instance.before orelse return &instance.world;
    return if (instance.world.sharesLattice(&before.world)) &instance.world else &before.world;
}

/// Said once, until a step has all it needs again.
fn outOfMemory(state: *State) void {
    if (!state.starved) log.warn("the ground's collision ran out of memory: what has none under it stays where it is", .{});
    state.starved = true;
    state.starved_at = state.steps;
}

fn full(state: *State, ground: *const Ground) void {
    if (!state.warned_full) log.warn("entity {d}: more of its ground is under what moves than can be solid at once ({d} chunks); what has none under it stays where it is", .{ ground.entity, state.most_standing });
    state.warned_full = true;
}

// ─── The doors ─────────────────────────────────────────────────────────────

/// From the tick, before anything else of it: a run begins with a physics world
/// that holds nothing from the look around before it.
pub fn beginTick(session: *Session) void {
    const state = stateOf(session);
    if (!state.looked) return;
    state.looked = false;
    const simulation = session.physics orelse return;
    simulation.reset();
    session.procgen.bodies_stale = true;
}

/// From the tick, and again after entities were moved in the middle of one: every world that
/// is solid has a ground, where the world is. Answers whether there is any: `beforeStep`
/// and `ask` are to be called then.
pub fn tick(session: *Session) bool {
    const state = stateOf(session);
    if (session.procgen.registry.count() == 0 and state.grounds.count() == 0) return false;
    const simulation = simulationOf(session) orelse return false;
    match(session, simulation) catch outOfMemory(state);
    return state.grounds.count() > 0;
}

/// While stopped, once a frame: the same, and the ground below the camera stands.
pub fn look(session: *Session) bool {
    if (!tick(session)) return false;
    const state = stateOf(session);
    const simulation = simulationOf(session) orelse return false;
    state.clock += 1;
    for (state.grounds.values()) |*ground| {
        const instance = instanceOf(session, ground) orelse continue;
        standBelow(session, simulation, instance, ground) catch outOfMemory(state);
        trim(session, ground);
    }
    if (state.standing > 0) state.looked = true;
    return true;
}

/// Every body went with the physics world they were in. The shapes stay.
pub fn fell(session: *Session) void {
    const state = stateOf(session);
    for (state.grounds.values()) |*ground| {
        var blocks = ground.blocks.valueIterator();
        while (blocks.next()) |block| {
            block.stands = false;
            block.needed = 0;
            block.lain = 0;
            block.given = 0;
        }
        ground.outdated = false;
    }
    state.standing = 0;
    state.steps = 0;
}

/// The physics world goes for good: the shapes with it.
pub fn forget(session: *Session) void {
    const state = stateOf(session);
    for (state.grounds.values()) |*ground| ground.deinit(session.allocator);
    state.grounds.clearRetainingCapacity();
    state.standing = 0;
    state.steps = 0;
}

/// From the step that is about to begin: the ground stands under whatever moves in the next
/// `dt` seconds. Answers what stays where it is because its ground does not.
pub fn beforeStep(session: *Session, dt: f32) physics.Held {
    const state = stateOf(session);
    if (state.grounds.count() == 0) return .{};
    const simulation = simulationOf(session) orelse return .{};
    state.steps += 1;
    state.clock += 1;
    state.stepped = state.clock;
    carryAll(session, simulation, dt) catch {
        outOfMemory(state);
        return .{ .everything = true };
    };
    if (state.starved_at != state.steps) state.starved = false;
    for (state.grounds.values()) |*ground| trim(session, ground);
    return .{ .movers = state.movers.items };
}

/// Show `question` the ground it may meet, the nearest first.
pub fn ask(session: *Session, question: *physics.Question) void {
    const state = stateOf(session);
    if (state.grounds.count() == 0) return;
    state.clock += 1;
    for (state.grounds.values()) |*ground| {
        if (!question.wants(ground.entity, false)) continue;
        const instance = instanceOf(session, ground) orelse continue;
        ground.follow(solidWorld(instance));
        search(session, instance, ground, question) catch outOfMemory(state);
        trim(session, ground);
    }
}

// ─── Grounds and entities ──────────────────────────────────────────────────

/// Every instance that collides has a ground, in the order of the entities, where its
/// entity is.
fn match(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    const registry = &session.procgen.registry;
    // What lost its instance, or got another, takes its bodies along.
    var index = state.grounds.count();
    while (index > 0) {
        index -= 1;
        const ground = &state.grounds.values()[index];
        if (instanceOf(session, ground)) |instance| if (instance.collision) continue;
        try clear(session, simulation, ground);
        ground.deinit(allocator);
        state.grounds.orderedRemoveAt(index);
    }
    var instances = registry.iterator();
    var added = false;
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (!instance.collision or state.grounds.contains(instance.entity)) continue;
        try state.grounds.put(allocator, instance.entity, .of(session, instance));
        added = true;
    }
    if (added) inEntityOrder(state);
    for (state.grounds.values()) |*ground| {
        const place = placeOf(session, ground.entity);
        if (std.meta.eql(place, ground.place)) continue;
        const keys = try standingOf(state, allocator, ground);
        ground.place = place;
        for (keys) |key| simulation.moveStaticMesh(bodyKey(ground.entity, key), place.position, place.rotation);
    }
}

fn inEntityOrder(state: *State) void {
    state.grounds.sort(ByEntity{ .entities = state.grounds.keys() });
}

/// The chunks of a ground that stand, lowest first.
fn standingOf(state: *State, allocator: Allocator, ground: *const Ground) Error![]const u64 {
    state.absent.clearRetainingCapacity();
    var blocks = ground.blocks.iterator();
    while (blocks.next()) |entry| if (entry.value_ptr.stands) try state.absent.append(allocator, entry.key_ptr.*);
    return inOrder(state.absent.items);
}

const ByEntity = struct {
    entities: []const Entity,

    pub fn lessThan(self: ByEntity, a: usize, b: usize) bool {
        return self.entities[a] < self.entities[b];
    }
};

fn placeOf(session: *Session, entity: Entity) ground_place.Place {
    const state = stateOf(session);
    const transform = hierarchy.worldTransform(&session.world, entity);
    if (!state.warned_scale and (@abs(transform.scale[0] - 1) > 1e-4 or @abs(transform.scale[1] - 1) > 1e-4 or @abs(transform.scale[2] - 1) > 1e-4)) {
        state.warned_scale = true;
        log.warn("entity {d}: a scaled Planet or TerrainVolume collides at scale 1; use radius or size instead", .{entity});
    }
    return .{
        .position = .{ transform.position[0], transform.position[1], transform.position[2] },
        .rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] },
    };
}

/// Take down all of a ground, lowest first, and wake what lay on it.
fn clear(session: *Session, simulation: *physics.PhysicsWorld, ground: *Ground) Error!void {
    for (try standingOf(stateOf(session), session.allocator, ground)) |key| {
        const block = ground.blocks.getPtr(key).?;
        const at = ground.place.boxToWorld(block.stood_in.min, block.stood_in.max, 0.1);
        simulation.wakeIn(at.min, at.max);
        takeDown(session, simulation, ground, key, block);
    }
}

fn takeDown(session: *Session, simulation: *physics.PhysicsWorld, ground: *const Ground, key: u64, block: *Block) void {
    simulation.removeStaticMesh(bodyKey(ground.entity, key));
    block.stands = false;
    // Another machine may have let go of all of it since (`trim`): whatever counts later is
    // of what stands.
    block.lain = 0;
    stateOf(session).standing -= 1;
}

/// `keys`, lowest first and each once.
fn inOrder(keys: []u64) []const u64 {
    std.mem.sort(u64, keys, {}, std.sort.asc(u64));
    var count: usize = 0;
    for (keys) |key| {
        if (count > 0 and keys[count - 1] == key) continue;
        keys[count] = key;
        count += 1;
    }
    return keys[0..count];
}

// ─── Under what moves ──────────────────────────────────────────────────────

fn carryAll(session: *Session, simulation: *physics.PhysicsWorld, dt: f32) Error!void {
    const state = stateOf(session);
    for (state.grounds.values()) |*ground| {
        const instance = instanceOf(session, ground) orelse continue;
        ground.follow(solidWorld(instance));
        rouse(simulation, solidWorld(instance), ground);
        if (ground.outdated) try restand(session, simulation, instance, ground);
    }
    try simulation.movers(session.allocator, dt, &state.movers);
    state.rising.clearRetainingCapacity();
    for (state.grounds.values(), 0..) |*ground, index| {
        const instance = instanceOf(session, ground) orelse continue;
        try findAll(session, instance, ground, @intCast(index));
    }
    try carry(session, simulation);
    if (state.steps % tidied_every == 0) try tidy(session, simulation);
}

/// Wake what sleeps where the ground was dug or filled since the last step: nothing else
/// tells a body at rest that what it lies on is gone.
fn rouse(simulation: *physics.PhysicsWorld, world: *const ChunkWorld, ground: *Ground) void {
    const changes = &world.changes;
    for (ground.untold.items) |changed| wakeWhere(simulation, ground, changed);
    ground.untold.clearRetainingCapacity();
    if (ground.roused == changes.count) return;
    var held: [chunk_world.Changes.kept]Box = undefined;
    for (changes.since(ground.roused, &held)) |changed| wakeWhere(simulation, ground, changed);
    ground.roused = changes.count;
}

fn wakeWhere(simulation: *physics.PhysicsWorld, ground: *const Ground, changed: Box) void {
    var box = changed;
    for (&box.min, &box.max) |*low, *high| {
        // It may be everywhere, which has no middle.
        low.* = @max(low.*, -1e9);
        high.* = @min(high.*, 1e9);
    }
    const at = ground.place.boxToWorld(box.min, box.max, 0.1);
    simulation.wakeIn(at.min, at.max);
}

/// What stands is what is there now, in the order of the keys. One there is no memory for
/// stands as it did, and what is near it is held (`find`).
fn restand(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground) Error!void {
    const allocator = session.allocator;
    var keys: std.ArrayList(u64) = .empty;
    defer keys.deinit(allocator);
    var stale: std.ArrayList(u64) = .empty;
    defer stale.deinit(allocator);
    var blocks = ground.blocks.iterator();
    while (blocks.next()) |entry| {
        const block = entry.value_ptr;
        if (!block.stands or (!block.stale and block.stood == block.digest)) continue;
        try keys.append(allocator, entry.key_ptr.*);
        if (block.stale) try stale.append(allocator, entry.key_ptr.*);
    }
    try make(session, instance, ground, inOrder(stale.items));
    ground.outdated = false;
    for (inOrder(keys.items)) |key| {
        const block = ground.blocks.getPtr(key).?;
        if (block.stale) ground.outdated = true;
        if (block.stale or block.stood == block.digest) continue;
        takeDown(session, simulation, ground, key, block);
        // The place of the body that went is free.
        _ = raise(session, simulation, ground, key, block);
    }
}

/// Have what `rising` lacks stand, in its order. A mover that does not get all it needs is held.
fn carry(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    const rising = state.rising.items;
    if (rising.len == 0) return;
    if (state.standing + rising.len > state.most_standing) try allot(session, simulation);
    for (rising) |rise| {
        const mover = &state.movers.items[rise.mover];
        if (mover.held) continue;
        const ground = &state.grounds.values()[rise.ground];
        const block = ground.blocks.getPtr(rise.key) orelse continue;
        if (!raise(session, simulation, ground, rise.key, block)) mover.held = true;
    }
}

/// There may not be room for all: one after the other gets all it needs, and whoever can't
/// have that gets nothing and is held. So whoever has its ground goes on, comes to rest and
/// leaves it to the next. Would each keep the part it has, all would wait for each other.
/// The `movers` are in order: the characters come first.
fn allot(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    var needs: std.ArrayList(*Block) = .empty;
    defer needs.deinit(session.allocator);
    var given: usize = 0;
    var lacking: usize = 0;
    // What rests and only stays awake for its neighbours lies as well without: were it served
    // first, it would keep its ground from the one beside it, and that would keep it awake.
    for ([_]bool{ false, true }) |rests| for (state.movers.items) |*mover| {
        if (mover.held or mover.rests != rests) continue;
        needs.clearRetainingCapacity();
        for (state.grounds.values()) |*ground| {
            const instance = instanceOf(session, ground) orelse continue;
            const about = aboutOf(ground, ground.layIn(solidWorld(instance)), mover) orelse continue;
            var span = about.span;
            while (span.next()) |key| {
                const block = ground.blocks.getPtr(key.pack()) orelse continue;
                if (block.given != state.steps and about.meets(block)) try needs.append(session.allocator, block);
            }
            if (given + needs.items.len <= state.most_standing) continue;
            mover.held = true;
            full(state, ground);
            break;
        }
        if (mover.held) continue;
        given += needs.items.len;
        for (needs.items) |block| {
            block.given = state.steps;
            lacking += @intFromBool(!block.stands);
        }
    };
    const wanted = state.standing + lacking;
    if (wanted > state.most_standing) try makeRoom(session, simulation, wanted - state.most_standing);
}

/// The chunks of the ground that has the place `index` which one of the `movers` needs and
/// which don't stand, to `rising`. The shapes it lacks are made first, all of them at once.
fn findAll(session: *Session, instance: *planet.Instance, ground: *Ground, index: u32) Error!void {
    const state = stateOf(session);
    const lay = ground.layIn(solidWorld(instance));
    const begun = state.rising.items.len;
    state.absent.clearRetainingCapacity();
    for (0..state.movers.items.len) |mover| try find(session, lay, ground, index, @intCast(mover), false);
    if (state.absent.items.len == 0) return;
    try make(session, instance, ground, inOrder(state.absent.items));
    state.rising.shrinkRetainingCapacity(begun);
    for (0..state.movers.items.len) |mover| try find(session, lay, ground, index, @intCast(mover), true);
}

/// The finest chunks about where a mover may come to in the step.
const About = struct {
    swath: Swath,
    span: ground_chunks.Span,

    /// Whether it may meet what is solid of a chunk that is made.
    fn meets(self: *const About, block: *const Block) bool {
        return block.mesh != null and self.swath.meets(block.bounds.min, block.bounds.max);
    }
};

/// Null for a mover that needs none, and for a driven one that is too wide to have any.
fn aboutOf(ground: *const Ground, lay: Lay, mover: *const physics.Mover) ?About {
    const swath = ground.place.swathAbout(mover.box, marginOf(mover) orelse return null);
    const span = lay.about(lowOf(swath), highOf(swath));
    if (mover.driven and span.count() > most_about) return null;
    return .{ .swath = swath, .span = span };
}

/// How far around the box of a mover its ground has to stand; null when it needs none.
fn marginOf(mover: *const physics.Mover) ?f32 {
    if (mover.character) return 0;
    // Nothing carries it: the ground is for what it knocks away.
    if (mover.driven and mover.way <= slow_way) return null;
    return @min(most_margin, least_margin + 2 * mover.way);
}

/// The chunks that one of the `movers` may come to: those that are not known go to
/// `absent`, and those with ground it may meet that does not stand to `rising`. Once they
/// are `made`, it is held where one is still not known.
fn find(session: *Session, lay: Lay, ground: *Ground, place: u32, index: u32, made: bool) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    const mover = &state.movers.items[index];
    if (mover.held) return;
    const about = aboutOf(ground, lay, mover) orelse return;
    var span = about.span;
    if (span.count() > most_about) {
        mover.held = true;
        return full(state, ground);
    }
    while (span.next()) |key| {
        const number = key.pack();
        const known = ground.blocks.getPtr(number);
        if (known == null or known.?.stale) {
            if (known == null) {
                const box = lay.boxOf(key);
                if (!about.swath.meets(box.min, box.max) or !lay.mayHold(key)) continue;
            }
            if (made) {
                mover.held = true;
                return;
            }
            try state.absent.append(allocator, number);
            continue;
        }
        const block = known.?;
        block.used = state.clock;
        if (!about.meets(block)) continue;
        block.needed = state.steps;
        if (!block.stands) try state.rising.append(allocator, .{ .ground = place, .mover = index, .key = number });
    }
}

fn lowOf(swath: Swath) [3]f32 {
    var out = swath.line.from;
    for (&out, swath.half) |*at, half| at.* -= half;
    return out;
}

fn highOf(swath: Swath) [3]f32 {
    var out = swath.line.from;
    for (&out, swath.half) |*at, half| at.* += half;
    return out;
}

/// Have a chunk stand. Answers whether what it is stands now.
fn raise(session: *Session, simulation: *physics.PhysicsWorld, ground: *Ground, key: u64, block: *Block) bool {
    const state = stateOf(session);
    if (block.stands) return true;
    const mesh = block.mesh orelse return true;
    if (state.standing >= state.most_standing) {
        full(state, ground);
        return false;
    }
    simulation.setGroundMesh(bodyKey(ground.entity, key), ground.entity, mesh, ground.place.position, ground.place.rotation) catch |err| {
        if (err == error.OutOfMemory) outOfMemory(state) else full(state, ground);
        return false;
    };
    block.stands = true;
    block.stood = block.digest;
    block.stood_in = block.bounds;
    state.standing += 1;
    return true;
}

/// Whether something that could move is on a chunk or beside it, asleep or not.
fn liesOn(simulation: *physics.PhysicsWorld, ground: *const Ground, block: *const Block) bool {
    const at = ground.place.boxToWorld(block.bounds.min, block.bounds.max, 0);
    return simulation.movingNear(at.min, at.max, 0, least_margin);
}

/// Let go of what nothing came near for a while. Under what sleeps it stays while there is
/// room (`makeRoom`): something may hit that, and it moves within the same step.
fn tidy(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    var keys: std.ArrayList(u64) = .empty;
    defer keys.deinit(session.allocator);
    for (state.grounds.values()) |*ground| {
        keys.clearRetainingCapacity();
        var blocks = ground.blocks.iterator();
        while (blocks.next()) |entry| {
            const block = entry.value_ptr;
            if (block.stands and @max(block.needed, block.lain) + stands_for < state.steps) try keys.append(session.allocator, entry.key_ptr.*);
        }
        for (inOrder(keys.items)) |key| {
            const block = ground.blocks.getPtr(key).?;
            if (liesOn(simulation, ground, block)) block.lain = state.steps else takeDown(session, simulation, ground, key, block);
        }
    }
}

/// Take down `count` chunks that nothing was given (`allot`), the longest unneeded first: those
/// nothing lies on, and where that is not enough, what is under something that sleeps. That
/// lies as it lay without it. Once awake it asks for its ground like all that moves, and in
/// the step that wakes it `JoltWorld.keepOut` has it stay above.
fn makeRoom(session: *Session, simulation: *physics.PhysicsWorld, count: usize) Error!void {
    const state = stateOf(session);
    const Idle = struct {
        ground: usize,
        key: u64,
        needed: u64,

        fn lessThan(_: void, one: @This(), other: @This()) bool {
            if (one.needed != other.needed) return one.needed < other.needed;
            if (one.ground != other.ground) return one.ground < other.ground;
            return one.key < other.key;
        }
    };
    var idle: std.ArrayList(Idle) = .empty;
    defer idle.deinit(session.allocator);
    for (state.grounds.values(), 0..) |*ground, index| {
        var blocks = ground.blocks.iterator();
        while (blocks.next()) |entry| {
            if (!entry.value_ptr.stands or entry.value_ptr.given == state.steps) continue;
            try idle.append(session.allocator, .{ .ground = index, .key = entry.key_ptr.*, .needed = entry.value_ptr.needed });
        }
    }
    std.mem.sort(Idle, idle.items, {}, Idle.lessThan);
    var left = count;
    for ([_]bool{ false, true }) |under_sleepers| for (idle.items) |item| {
        if (left == 0) return;
        const ground = &state.grounds.values()[item.ground];
        const block = ground.blocks.getPtr(item.key).?;
        if (!block.stands) continue;
        if (!under_sleepers) {
            // Whoever walks on needs some in every few steps: what was found under a sleeper
            // lately is not asked about in each of them.
            if (block.lain > 0 and block.lain + stands_for >= state.steps) continue;
            if (liesOn(simulation, ground, block)) {
                block.lain = state.steps;
                continue;
            }
        }
        takeDown(session, simulation, ground, item.key, block);
        left -= 1;
    };
}

// ─── On the way of a question ──────────────────────────────────────────────

/// Put `question` to the ground on its way, or in its region until some is found, the
/// nearest first.
fn search(session: *Session, instance: *planet.Instance, ground: *Ground, question: *physics.Question) Error!void {
    const state = stateOf(session);
    const lay = ground.layIn(solidWorld(instance));
    const region = question.kind == .region;
    var near: ground_chunks.Near = if (region) .around(&lay, ground.place.swathIn(question), question.ballRadius()) else .along(&lay, ground.place.swathOf(question.sweep));
    var changes: std.ArrayList(edits_mod.Edit) = .empty;
    defer changes.deinit(session.allocator);
    var looked: usize = 0;
    while (!region or looked < most_in_region) {
        state.met.clearRetainingCapacity();
        var absent: usize = 0;
        while (state.met.items.len < looked_at_once and absent < made_at_once) {
            const met = near.next(question) orelse break;
            absent += @intFromBool(!ground.knows(met.key));
            try state.met.append(session.allocator, met);
        }
        if (state.met.items.len == 0) return;
        looked += state.met.items.len;
        try show(session, instance, ground, question, near.swath);
        if (!question.wants(ground.entity, false)) return;
        // The nearest are not in it: what follows may be the air of a hall, or that between two
        // digs, and more of it than there is time for.
        if (region and near.changes == null) {
            try lay.changesIn(session.allocator, near.swath, &changes);
            near.changes = changes.items;
        }
    }
}

/// Put `question` to the chunks `met`, in their order: those that are not known are made
/// first.
fn show(session: *Session, instance: *planet.Instance, ground: *Ground, question: *physics.Question, swath: Swath) Error!void {
    const state = stateOf(session);
    state.absent.clearRetainingCapacity();
    for (state.met.items) |met| if (!ground.knows(met.key)) try state.absent.append(session.allocator, met.key);
    if (state.absent.items.len > 0) try make(session, instance, ground, inOrder(state.absent.items));
    for (state.met.items) |met| {
        if (question.past(met.share)) continue;
        const block = ground.blocks.getPtr(met.key) orelse continue;
        block.used = state.clock;
        const mesh = block.mesh orelse continue;
        if (swath.meets(block.bounds.min, block.bounds.max)) question.show(ground.piece(mesh));
        if (!question.wants(ground.entity, false)) return;
    }
}

// ─── Making them ───────────────────────────────────────────────────────────

/// Make the chunks with the packed `keys`, each once and lowest first, as they are now: on
/// the pool, a partition a chunk. One there is no memory for stays as it was.
fn make(session: *Session, instance: *planet.Instance, ground: *Ground, keys: []const u64) Error!void {
    if (keys.len == 0) return;
    const state = stateOf(session);
    const allocator = session.allocator;
    try ground.blocks.ensureUnusedCapacity(allocator, @intCast(keys.len));
    const made = try allocator.alloc(Made, keys.len);
    defer allocator.free(made);
    var work = Work{ .instance = instance, .blocks = &ground.blocks, .keys = keys, .made = made };
    if (session.procgen.poolOf(session)) |pool| {
        pool.run(keys.len, @intCast(keys.len), &work, Work.partition);
    } else work.partition(0, 0, keys.len);
    for (keys, made) |key, result| {
        if (result.failed) {
            outOfMemory(state);
            continue;
        }
        const slot = ground.blocks.getOrPutAssumeCapacity(key);
        const block = slot.value_ptr;
        if (!slot.found_existing) block.* = .{};
        block.used = state.clock;
        block.stale = false;
        if (result.kept) continue;
        if (block.mesh) |mesh| mesh.release();
        block.mesh = result.mesh;
        block.bounds = result.bounds;
        block.digest = result.digest;
        state.shapes_made += @intFromBool(result.mesh != null);
        // A question may come before the step that has it stand.
        if (block.stands) ground.outdated = true;
    }
}

/// What a chunk comes to.
const Made = struct {
    mesh: ?physics.GroundMesh = null,
    bounds: Box = .{ .min = @splat(0), .max = @splat(0) },
    digest: u64 = 0,
    /// Its triangles are those there already.
    kept: bool = false,
    failed: bool = false,
};

const Work = struct {
    instance: *planet.Instance,
    blocks: *const std.AutoHashMapUnmanaged(u64, Block),
    keys: []const u64,
    made: []Made,

    fn partition(self: *Work, _: u32, start: usize, end: usize) void {
        for (self.keys[start..end], self.made[start..end]) |key, *out| out.* = self.chunkAt(key) catch .{ .failed = true };
    }

    fn chunkAt(self: *const Work, key: u64) Error!Made {
        const before: ?*const Block = self.blocks.getPtr(key);
        const ground = self.instance.groundAt(.unpack(key));
        const world = if (ground == self.instance) solidWorld(self.instance) else &ground.world;
        var mesh = try chunk_join.solidOf(world, .unpack(key)) orelse return .{ .kept = before != null and before.?.digest == 0 };
        defer mesh.deinit();
        var out = Made{ .digest = mesh.digest() | 1 };
        if (before) |block| if (block.digest == out.digest) return .{ .kept = true };
        // They are one surface, and one for what rolls over it.
        const Vertex = @TypeOf(mesh.vertices[0]);
        const marks = try physics.ground_border.marksOf(Vertex, mesh.allocator, mesh.vertices, mesh.solid());
        defer mesh.allocator.free(marks);
        out.mesh = physics.GroundMesh.build(Vertex, mesh.vertices, mesh.solid(), marks) catch |err| switch (err) {
            // One with no triangle left once its slivers go is no ground.
            error.EmptyMesh, error.GroundMeshFailed => return out,
        };
        out.bounds = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
        for (mesh.solid()) |index| {
            const vertex = &mesh.vertices[index];
            for (&out.bounds.min, &out.bounds.max, [3]f32{ vertex.px, vertex.py, vertex.pz }) |*low, *high, at| {
                low.* = @min(low.*, at);
                high.* = @max(high.*, at);
            }
        }
        return out;
    }
};

/// Let go of what nothing asked for the longest once there are too many, whether steps are
/// taken or not: a menu, a console or a long loop asks without any. A shape is nothing the
/// simulation can tell: one that is needed again is made again.
fn trim(session: *Session, ground: *Ground) void {
    const state = stateOf(session);
    if (ground.blocks.count() <= state.most_kept) return;
    const Old = struct {
        key: u64,
        used: u64,

        fn lessThan(_: void, one: @This(), other: @This()) bool {
            return one.used < other.used;
        }
    };
    var old: std.ArrayList(Old) = .empty;
    defer old.deinit(session.allocator);
    var blocks = ground.blocks.iterator();
    while (blocks.next()) |entry| {
        // What the last step needed, the next one does.
        if (entry.value_ptr.stands or entry.value_ptr.used == state.stepped) continue;
        old.append(session.allocator, .{ .key = entry.key_ptr.*, .used = entry.value_ptr.used }) catch return;
    }
    std.mem.sortUnstable(Old, old.items, {}, Old.lessThan);
    const gone = @min(old.items.len, ground.blocks.count() - state.most_kept * 3 / 4);
    for (old.items[0..gone]) |one| {
        const removed = ground.blocks.fetchRemove(one.key) orelse continue;
        if (removed.value.mesh) |mesh| mesh.release();
    }
}

// ─── Going back ────────────────────────────────────────────────────────────

/// **Which ground stands, for whoever may go back to it**: the save of a rollback
/// (`net/state_snapshot.zig`) and what is remembered before a chunk of the agent's Lua
/// (`lua_take_back.zig`). The physics world has its own bodies back by itself. This says which
/// they are, for how long nothing needed them, and what the next step had still to tell.
pub const Marks = struct {
    steps: u64 = 0,
    grounds: std.ArrayList(Marked) = .empty,
    standing: std.ArrayList(Standing) = .empty,
    untold: std.ArrayList(Box) = .empty,

    const Marked = struct {
        entity: Entity,
        serial: u64,
        goes_on: bool,
        place: ground_place.Place,
        /// How many of `standing` and of `untold` are its own.
        chunks: usize,
        places: usize,
    };
    const Standing = struct { key: u64, stood: u64, stood_in: Box, needed: u64, lain: u64 };

    /// The ground as it stands, between two steps.
    pub fn of(session: *Session) Error!Marks {
        const state = stateOf(session);
        const allocator = session.allocator;
        var self = Marks{ .steps = state.steps };
        errdefer self.deinit(allocator);
        for (state.grounds.values()) |*ground| {
            const chunks = self.standing.items.len;
            for (try standingOf(state, allocator, ground)) |key| {
                const block = ground.blocks.getPtr(key).?;
                try self.standing.append(allocator, .{ .key = key, .stood = block.stood, .stood_in = block.stood_in, .needed = block.needed, .lain = block.lain });
            }
            const places = self.untold.items.len;
            var held: [chunk_world.Changes.kept]Box = undefined;
            try self.untold.appendSlice(allocator, ground.untold.items);
            if (instanceOf(session, ground)) |instance| try self.untold.appendSlice(allocator, solidWorld(instance).changes.since(ground.roused, &held));
            try self.grounds.append(allocator, .{
                .entity = ground.entity,
                .serial = ground.serial,
                .goes_on = ground.goes_on,
                .place = ground.place,
                .chunks = self.standing.items.len - chunks,
                .places = self.untold.items.len - places,
            });
        }
        return self;
    }

    pub fn deinit(self: *Marks, allocator: Allocator) void {
        self.grounds.deinit(allocator);
        self.standing.deinit(allocator);
        self.untold.deinit(allocator);
    }

    /// The ground as it stood. The bodies are back in the physics world already, and the worlds
    /// have the edits they had. What is known of the ground's shape stays known: what an edit
    /// that is gone changed is stale, like after any other. A world whose digs the host of a
    /// match orders has kept them, and what sleeps there is still to be told of them.
    pub fn putBack(self: *const Marks, session: *Session) Error!void {
        const state = stateOf(session);
        const allocator = session.allocator;
        fell(session);
        state.steps = self.steps;
        // One that came since comes again, if it does, as new as it was.
        var index = state.grounds.count();
        while (index > 0) {
            index -= 1;
            const ground = &state.grounds.values()[index];
            if (self.has(ground)) continue;
            ground.deinit(allocator);
            state.grounds.orderedRemoveAt(index);
        }
        var standing = self.standing.items;
        var untold = self.untold.items;
        for (self.grounds.items) |marked| {
            defer standing = standing[marked.chunks..];
            defer untold = untold[marked.places..];
            try putOneBack(session, &marked, standing[0..marked.chunks], if (procgen_ops.isShared(session, marked.entity)) null else untold[0..marked.places]);
        }
        inEntityOrder(state);
    }

    fn has(self: *const Marks, ground: *const Ground) bool {
        for (self.grounds.items) |marked| if (marked.entity == ground.entity) return marked.serial == ground.serial and marked.goes_on == ground.goes_on;
        return false;
    }

    fn putOneBack(session: *Session, marked: *const Marked, standing: []const Standing, untold: ?[]const Box) Error!void {
        const state = stateOf(session);
        const allocator = session.allocator;
        const slot = try state.grounds.getOrPut(allocator, marked.entity);
        const ground = slot.value_ptr;
        // Without the world it is the ground of, the next tick takes it down (`match`).
        if (!slot.found_existing) ground.* = .{ .entity = marked.entity, .serial = marked.serial, .goes_on = marked.goes_on, .place = marked.place, .past = .{ .inside = 0, .face = @splat(0) }, .seen = 0, .roused = 0 };
        const instance = instanceOf(session, ground);
        if (!slot.found_existing) if (instance) |one| {
            ground.* = .of(session, one);
        };
        ground.place = marked.place;
        if (untold) |places| {
            if (instance) |one| ground.roused = solidWorld(one).changes.count;
            ground.untold.clearRetainingCapacity();
            try ground.untold.appendSlice(allocator, places);
        }
        // Its chunks may have been made anew since.
        ground.outdated = true;
        try ground.blocks.ensureUnusedCapacity(allocator, @intCast(standing.len));
        for (standing) |chunk| {
            const block = ground.blocks.getOrPutAssumeCapacity(chunk.key);
            if (!block.found_existing) block.value_ptr.* = .{ .used = state.clock, .stale = true };
            block.value_ptr.stands = true;
            block.value_ptr.stood = chunk.stood;
            block.value_ptr.stood_in = chunk.stood_in;
            block.value_ptr.needed = chunk.needed;
            block.value_ptr.lain = chunk.lain;
        }
        state.standing += standing.len;
    }
};

// ─── While stopped ─────────────────────────────────────────────────────────

/// Have the finest chunk with the ground below the camera stand, and no other.
fn standBelow(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground) Error!void {
    const state = stateOf(session);
    const world = solidWorld(instance);
    ground.follow(world);
    ground.roused = ground.seen;
    ground.untold.clearRetainingCapacity();
    const below = world.surfacePoint(world.camera);
    var span: ground_chunks.Span = .about(world, below, below, @splat(0));
    const wanted = if (span.next()) |key| key.pack() else null;
    state.absent.clearRetainingCapacity();
    var blocks = ground.blocks.iterator();
    while (blocks.next()) |entry| if (entry.value_ptr.stands and entry.key_ptr.* != wanted) try state.absent.append(session.allocator, entry.key_ptr.*);
    for (inOrder(state.absent.items)) |key| takeDown(session, simulation, ground, key, ground.blocks.getPtr(key).?);
    const key = wanted orelse return;
    if (!ground.knows(key)) try make(session, instance, ground, &.{key});
    if (ground.outdated) try restand(session, simulation, instance, ground);
    if (ground.blocks.getPtr(key)) |block| {
        block.used = state.clock;
        _ = raise(session, simulation, ground, key, block);
    }
}

/// What the physics world knows a chunk's body by.
fn bodyKey(entity: Entity, packed_chunk: u64) u64 {
    var hasher: std.hash.Wyhash = .init(0xB0D1_0000_0000_0027);
    hasher.update(std.mem.asBytes(&entity));
    hasher.update(std.mem.asBytes(&packed_chunk));
    return hasher.final();
}

test {
    _ = @import("ground_hosts_tests.zig");
    _ = @import("ground_underfoot_tests.zig");
    _ = @import("voxel_ground_ops_tests.zig");
}
