//! **What grows on a terrain, solid** (docs/PHYSICS.md → "What grows, solid"):
//! which places of a `TerrainScatter`'s solid rules stand in the physics world, and
//! when.
//!
//! **Near what moves, and nowhere else.** A landscape grows a hundred thousand
//! trees, and a few of them are ever touched. Before a step, the squares of the map
//! (`scatter.cell_size`) with something on them that a moving body may meet are
//! stood up, one static body each; before a ray, a cast or an overlap looks, the
//! squares on its way. What nothing came near for a while goes again.
//!
//! **Never the camera, never the clock.** What stands follows from the ticks alone
//! and is made in the order of the squares, on any number of threads the same: two
//! peers, one of them drawing and the other not, hold the same bodies with the same
//! numbers (`voxel_ground_ops.zig` says why the numbers matter).
//!
//! - What is solid is what the rule grows (`terrain/scatter.zig`), all of it: a rule
//!   is drawn thinner far from the eye, and stops a body there all the same.
//! - Ground dug from under a tree takes the tree along on that tick, and whatever
//!   slept against it wakes.
//! - While stopped nothing is simulated: a console's ray finds what grows, and the
//!   first tick begins with a physics world that never saw it.
const std = @import("std");
const zm = @import("zmath");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const scatter = @import("../terrain/scatter.zig");
const window_ground = @import("../procgen/window_ground.zig");
const planet = @import("../procgen/planet.zig");
const physics = @import("../physics/physics.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const log = @import("../util/log.zig").scoped(.physics);

const growth = physics.growth;
const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const Error = error{OutOfMemory};
const max_rules = components.terrain_scatter_mod.max_rules;

/// Squares that stand at once, of the bodies a physics world has room for.
pub const most_standing: usize = 1024;
/// Squares one question looks at: what is wider than that meets the ground anyway.
const most_asked: f32 = 4096;
/// Ticks a square stands after nothing came near it, and is kept after nothing
/// asked for it.
const stands_for: u64 = 120;
const kept_for: u64 = 600;
/// Ticks between two looks for those.
const tidied_every: u64 = 32;
/// What reaches further than a body's own box, as for voxel ground: a wheel on its
/// suspension, a character's step down.
const moving_margin: f32 = 3;

/// The Session's solid growth.
pub const State = struct {
    groves: std.AutoArrayHashMapUnmanaged(Entity, Grove) = .empty,
    /// What every one of them is made of, made with the first.
    forms: ?physics.GrowthForms = null,
    /// Ticks since the physics world last held nothing.
    ticks: u64 = 0,
    standing: usize = 0,
    /// Squares made since the start: what a test counts.
    made: u64 = 0,
    warned_full: bool = false,
    warned_wide: bool = false,
    warned_forms: bool = false,
    boxes: std.ArrayList(physics.Box) = .empty,
    swaths: std.ArrayList(Swath) = .empty,

    /// Before the physics world goes: the shapes are its own.
    pub fn deinit(self: *State, allocator: Allocator) void {
        self.release(allocator);
        self.groves.deinit(allocator);
        self.boxes.deinit(allocator);
        self.swaths.deinit(allocator);
        self.* = undefined;
    }

    fn release(self: *State, allocator: Allocator) void {
        for (self.groves.values()) |*grove| grove.deinit(allocator);
        self.groves.clearRetainingCapacity();
        if (self.forms) |*forms| forms.deinit();
        self.forms = null;
        self.standing = 0;
    }

    /// How many squares of `entity`'s stand.
    pub fn bodyCount(self: *const State, entity: Entity) u32 {
        const grove = self.groves.getPtr(entity) orelse return 0;
        var count: u32 = 0;
        var blocks = grove.blocks.valueIterator();
        while (blocks.next()) |block| count += @intFromBool(block.stands);
        return count;
    }
};

/// What grows on one terrain and stops a body.
const Grove = struct {
    entity: Entity,
    /// What its squares are made from (`Soil.signature`): another, and they are all
    /// made again.
    signature: u64 = 0,
    scale: height_map.Scale = .{ .size = 1, .height = 0 },
    /// The terrain's own scale, as its ground takes it.
    stretch: [3]f32 = .{ 1, 1, 1 },
    position: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    /// Metres past its square a thing may reach sideways.
    overhang: f32 = 0,
    /// Squares along each side of the map.
    across: u32 = 0,
    blocks: std.AutoHashMapUnmanaged(u32, Block) = .empty,
    /// The places of rules that grow so thinly that one may stand squares away from
    /// where `scatter` counts it, by the square it stands in.
    strays: ?[]Stray = null,
    /// Where its ground was changed.
    watch: window_ground.Watch = .{},

    fn deinit(self: *Grove, allocator: Allocator) void {
        self.empty(allocator);
        self.blocks.deinit(allocator);
        self.watch.deinit(allocator);
    }

    /// Let go of every square: none may stand any more.
    fn empty(self: *Grove, allocator: Allocator) void {
        var blocks = self.blocks.valueIterator();
        while (blocks.next()) |block| if (block.mesh) |mesh| mesh.release();
        self.blocks.clearRetainingCapacity();
        if (self.strays) |strays| allocator.free(strays);
        self.strays = null;
    }

    /// A point of its own space in the world.
    fn placeOf(self: *const Grove, point: [3]f32) [3]f32 {
        const turned = zm.rotate(self.rotation, zm.f32x4(point[0], point[1], point[2], 0));
        return .{ self.position[0] + turned[0], self.position[1] + turned[1], self.position[2] + turned[2] };
    }

    /// A question about the world in its own space.
    fn swathOf(self: *const Grove, query: physics.Sweep) Swath {
        const back = zm.conjugate(self.rotation);
        const from = zm.rotate(back, zm.f32x4(query.from[0] - self.position[0], query.from[1] - self.position[1], query.from[2] - self.position[2], 0));
        const along = zm.rotate(back, zm.f32x4(query.along[0], query.along[1], query.along[2], 0));
        return .{
            .line = .{ .from = .{ from[0], from[1], from[2] }, .along = .{ along[0], along[1], along[2] } },
            .half = @splat(query.grow),
        };
    }

    /// A box of the world, `margin` metres bigger every way, in its own space.
    fn swathAbout(self: *const Grove, box: physics.Box, margin: f32) Swath {
        var middle: [3]f32 = undefined;
        var half: [3]f32 = undefined;
        for (&middle, &half, box.min, box.max) |*at, *across, low, high| {
            at.* = low + (high - low) * 0.5;
            across.* = (high - low) * 0.5 + margin;
        }
        var swath = self.swathOf(.{ .from = middle });
        swath.half = self.halfOf(zm.conjugate(self.rotation), half);
        return swath;
    }

    /// Half of what a box takes up once it is turned.
    fn halfOf(_: *const Grove, turn: [4]f32, half: [3]f32) [3]f32 {
        const across = @abs(zm.rotate(turn, zm.f32x4(half[0], 0, 0, 0))) + @abs(zm.rotate(turn, zm.f32x4(0, half[1], 0, 0))) + @abs(zm.rotate(turn, zm.f32x4(0, 0, half[2], 0)));
        return .{ across[0], across[1], across[2] };
    }
};

/// What stands on one square of the map, in the grove's own space.
const Block = struct {
    /// Null where nothing solid grows.
    mesh: ?physics.GroundMesh = null,
    bounds: growth.Bounds = .{},
    /// Where its body stands.
    anchor: [3]f32 = .{ 0, 0, 0 },
    digest: u64 = 0,
    /// The ticks something last asked for the square, and last came near what
    /// stands on it.
    used: u64 = 0,
    needed: u64 = 0,
    stands: bool = false,
    /// Its ground is another since.
    stale: bool = false,
};

const Stray = struct {
    square: u32,
    rule: u32,
    placed: scatter.Placed,

    fn lessThan(_: void, one: Stray, other: Stray) bool {
        if (one.square != other.square) return one.square < other.square;
        return one.rule < other.rule;
    }

    fn compare(square: u32, stray: Stray) std.math.Order {
        return std.math.order(square, stray.square);
    }
};

/// Where something may be, in a grove's own space: a box about every point of a
/// line.
const Swath = struct {
    line: physics.Sweep,
    half: [3]f32,

    fn meets(self: Swath, bounds: growth.Bounds) bool {
        var grown = bounds;
        for (&grown.min, &grown.max, self.half) |*low, *high, aside| {
            low.* -= aside;
            high.* += aside;
        }
        return self.line.meets(grown.min, grown.max);
    }
};

/// The squares of a map something in a swath may stand in, a row at a time.
const Squares = struct {
    from: [2]f32 = undefined,
    along: [2]f32 = undefined,
    half: [2]f32 = undefined,
    across: u32,
    row: u32 = 0,
    rows: u32 = 0,
    column: u32 = 0,
    columns: u32 = 0,
    /// It is wider than one question looks at.
    wide: bool = false,

    fn of(grove: *const Grove, swath: Swath) Squares {
        var self: Squares = .{ .across = grove.across };
        for (0..2) |side| {
            const axis = side * 2;
            const size = scatter.cell_size * grove.stretch[axis];
            self.from[side] = swath.line.from[axis] / size + grove.scale.size * 0.5 / scatter.cell_size;
            self.along[side] = swath.line.along[axis] / size;
            self.half[side] = (swath.half[axis] + grove.overhang) / size;
            if (!std.math.isFinite(self.from[side]) or !std.math.isFinite(self.along[side]) or !std.math.isFinite(self.half[side])) return self;
        }
        if (4 * self.half[0] * self.half[1] > most_asked) {
            self.wide = true;
            return self;
        }
        const span = self.spanOf(@min(self.from[1], self.from[1] + self.along[1]) - self.half[1], @max(self.from[1], self.from[1] + self.along[1]) + self.half[1]);
        self.row = span.first;
        self.rows = span.end;
        return self;
    }

    fn next(self: *Squares) ?u32 {
        while (self.column >= self.columns) {
            if (self.row >= self.rows) return null;
            const row: f32 = @floatFromInt(self.row);
            self.row += 1;
            // What of the line comes near the row.
            var enter: f32 = 0;
            var leave: f32 = 1;
            if (self.along[1] != 0) {
                const one = (row - self.half[1] - self.from[1]) / self.along[1];
                const other = (row + 1 + self.half[1] - self.from[1]) / self.along[1];
                enter = @max(enter, @min(one, other));
                leave = @min(leave, @max(one, other));
                if (enter > leave) continue;
            }
            const one = self.from[0] + self.along[0] * enter;
            const other = self.from[0] + self.along[0] * leave;
            const span = self.spanOf(@min(one, other) - self.half[0], @max(one, other) + self.half[0]);
            self.column = span.first;
            self.columns = span.end;
        }
        defer self.column += 1;
        return (self.row - 1) * self.across + self.column;
    }

    fn spanOf(self: *const Squares, low: f32, high: f32) struct { first: u32, end: u32 } {
        const count: f32 = @floatFromInt(self.across);
        if (!(high >= 0) or !(low < count)) return .{ .first = 0, .end = 0 };
        return .{ .first = @intFromFloat(@max(@floor(low), 0)), .end = @intFromFloat(@min(@floor(high) + 1, count)) };
    }
};

/// What a grove is made from, read afresh from the world every time.
const Soil = struct {
    ground: scatter.Ground,
    rules: []const components.ScatterRule,
    kinds: [max_rules]?growth.Kind,
    masks: ?*const ground_rules.Masks,
    signature: u64,
    stretch: [3]f32,
    position: [3]f32,
    rotation: [4]f32,

    const no_masks: [ground_rules.max_materials]?*const ground_rules.Mask = @splat(null);

    /// Null where nothing that grows is solid.
    fn of(session: *Session, entity: Entity) ?Soil {
        const world = &session.world;
        const set = world.getComponent(entity, components.TerrainScatter) orelse return null;
        var kinds: [max_rules]?growth.Kind = @splat(null);
        var any = false;
        for (set.used(), kinds[0..set.used().len]) |*rule, *kind| {
            kind.* = growth.Kind.of(rule);
            any = any or kind.* != null;
        }
        if (!any) return null;
        const terrain = world.getComponent(entity, components.Terrain) orelse return null;
        const handle = world.getComponent(entity, height_map.Handle) orelse return null;
        const masks = world.getComponent(entity, ground_rules.Masks);
        const materials = world.getComponent(entity, components.TerrainMaterials);
        const transform = hierarchy.worldTransform(world, entity);
        const scaled: [4]f32 = transform.scale;
        var self = Soil{
            .ground = .{
                .map = handle.map,
                .scale = .of(terrain.size, terrain.height),
                .materials = if (materials) |rows| rows.rows() else &.{},
                .material_masks = if (masks) |held| &held.materials else &no_masks,
            },
            .rules = set.used(),
            .kinds = kinds,
            .masks = masks,
            .signature = 0,
            .stretch = height_map.stretchOf(.{ scaled[0], scaled[1], scaled[2] }),
            .position = .{ transform.position[0], transform.position[1], transform.position[2] },
            // As the body of the terrain's own ground is turned, whatever its length.
            .rotation = if (zm.length4(transform.rotation)[0] > 1e-6) zm.normalize4(transform.rotation) else .{ 0, 0, 0, 1 },
        };
        var hasher = std.hash.Wyhash.init(0x501D);
        hasher.update(std.mem.asBytes(&self.stretch));
        for (self.rules, 0..) |*rule, index| {
            if (kinds[index] == null) continue;
            const signature = scatter.signatureOf(self.ground, handle.id, if (masks) |held| held.id else 0, rule, @intCast(index));
            hasher.update(std.mem.asBytes(&signature));
        }
        self.signature = hasher.final() | 1;
        return self;
    }

    fn maskOf(self: *const Soil, rule: usize) ?*const ground_rules.Mask {
        return if (self.masks) |held| held.rules[rule] else null;
    }

    /// Whether a place of a rule may be squares away from the one it is counted in.
    fn strays(self: *const Soil, rule: usize) bool {
        return scatter.pitchOf(&self.rules[rule]).?.pitch > scatter.cell_size;
    }

    fn overhang(self: *const Soil) f32 {
        const larger = @max(self.stretch[0], self.stretch[2]);
        var most: f32 = 0;
        for (self.rules, self.kinds[0..self.rules.len], 0..) |*rule, given, index| {
            const kind = given orelse continue;
            // Up to half its spacing from the middle of its place on the grid.
            const aside = if (self.strays(index)) 0 else scatter.pitchOf(rule).?.pitch * 0.5;
            most = @max(most, kind.reachOf(rule) + aside);
        }
        return most * larger + 0.01;
    }
};

fn stateOf(session: *Session) *State {
    return &session.procgen.growth;
}

/// The 3D simulation. A 2D project has no height maps to grow anything on.
fn simulationOf(session: *Session) ?*physics.PhysicsWorld {
    const simulation = session.physics orelse return null;
    return if (simulation.engine() == .three_d) simulation else null;
}

fn outOfMemory() void {
    log.warn("what grows ran out of memory; some of it is not solid", .{});
}

// ─── The doors ─────────────────────────────────────────────────────────────

/// From the tick, once the maps and the volumes set into them are what they are on
/// it. Answers whether anything that grows is solid: `reach` and `beforeStep` are
/// to be called then.
pub fn tick(session: *Session) bool {
    const state = stateOf(session);
    const simulation = simulationOf(session) orelse return false;
    match(session, simulation) catch outOfMemory();
    if (state.groves.count() == 0) return false;
    state.ticks += 1;
    if (state.ticks % tidied_every == 0) tidy(session, simulation) catch outOfMemory();
    return true;
}

/// While stopped, once a frame: the same question, for a console's ray.
pub fn look(session: *Session) bool {
    const simulation = simulationOf(session) orelse return false;
    match(session, simulation) catch outOfMemory();
    return stateOf(session).groves.count() > 0;
}

/// Terrains were moved in the middle of a tick, and the physics world was made
/// again.
pub fn moved(session: *Session) void {
    const simulation = simulationOf(session) orelse return;
    match(session, simulation) catch outOfMemory();
}

/// What grows along `query`, before it looks there.
pub fn reach(session: *Session, query: physics.Sweep) void {
    const state = stateOf(session);
    if (state.groves.count() == 0) return;
    const simulation = simulationOf(session) orelse return;
    for (state.groves.values()) |*grove| {
        const swath = grove.swathOf(query);
        renew(session, simulation, grove) catch return outOfMemory();
        need(session, simulation, grove, &.{swath}) catch return outOfMemory();
    }
    // The first tick begins without them.
    if (session.play_state == .stopped and state.standing > 0) session.procgen.ground.looked = true;
}

/// What grows where something may move in the next `dt` seconds.
pub fn beforeStep(session: *Session, dt: f32) void {
    const state = stateOf(session);
    if (state.groves.count() == 0) return;
    const simulation = simulationOf(session) orelse return;
    const allocator = session.allocator;
    state.boxes.clearRetainingCapacity();
    simulation.movingBoxes(allocator, dt, &state.boxes) catch return outOfMemory();
    for (state.groves.values()) |*grove| {
        renew(session, simulation, grove) catch return outOfMemory();
        state.swaths.clearRetainingCapacity();
        state.swaths.ensureTotalCapacity(allocator, state.boxes.items.len) catch return outOfMemory();
        for (state.boxes.items) |box| state.swaths.appendAssumeCapacity(grove.swathAbout(box, moving_margin));
        need(session, simulation, grove, state.swaths.items) catch return outOfMemory();
    }
}

/// Every body went with the physics world they were in. The shapes stay.
pub fn fell(session: *Session) void {
    const state = stateOf(session);
    for (state.groves.values()) |*grove| {
        var blocks = grove.blocks.valueIterator();
        while (blocks.next()) |block| {
            block.stands = false;
            block.used = 0;
            block.needed = 0;
        }
    }
    state.standing = 0;
    state.ticks = 0;
}

/// The physics world goes for good: the shapes with it.
pub fn forget(session: *Session) void {
    stateOf(session).release(session.allocator);
}

// ─── Groves and terrains ───────────────────────────────────────────────────

/// A grove for every terrain that grows something solid, in the order of the
/// entities, where the terrain is and with the ground it has.
fn match(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    var index = state.groves.count();
    while (index > 0) {
        index -= 1;
        const grove = &state.groves.values()[index];
        if (Soil.of(session, grove.entity) != null) continue;
        try clear(session, simulation, grove);
        grove.deinit(allocator);
        state.groves.orderedRemoveAt(index);
    }
    var added = false;
    for (session.world.entitiesWith(components.TerrainScatter)) |entity| {
        if (state.groves.contains(entity) or Soil.of(session, entity) == null) continue;
        try state.groves.put(allocator, entity, .{ .entity = entity });
        added = true;
    }
    if (added) state.groves.sort(ByEntity{ .entities = state.groves.keys() });
    for (state.groves.values()) |*grove| {
        const soil = Soil.of(session, grove.entity) orelse continue;
        if (soil.signature != grove.signature) {
            try clear(session, simulation, grove);
            grove.empty(allocator);
            grove.signature = soil.signature;
            grove.scale = soil.ground.scale;
            grove.stretch = soil.stretch;
            grove.overhang = soil.overhang();
            grove.across = scatter.cellsAcross(soil.ground.scale);
        }
        if (!std.meta.eql(grove.position, soil.position) or !std.meta.eql(grove.rotation, soil.rotation)) {
            grove.position = soil.position;
            grove.rotation = soil.rotation;
            var blocks = grove.blocks.iterator();
            while (blocks.next()) |entry| {
                if (entry.value_ptr.stands) simulation.moveStaticMesh(bodyKey(grove.entity, entry.key_ptr.*), grove.placeOf(entry.value_ptr.anchor), grove.rotation);
            }
        }
        try renew(session, simulation, grove);
    }
}

const ByEntity = struct {
    entities: []const Entity,

    pub fn lessThan(self: ByEntity, a: usize, b: usize) bool {
        return self.entities[a] < self.entities[b];
    }
};

/// The squares whose ground was changed since the last look: what stands there is
/// what grows there now, and the rest is made again when something asks.
fn renew(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove) Error!void {
    const allocator = session.allocator;
    var changed: std.ArrayList(window_ground.Square) = .empty;
    defer changed.deinit(allocator);
    // What there was no memory to see to is looked at again when something asks.
    errdefer {
        var blocks = grove.blocks.valueIterator();
        while (blocks.next()) |block| block.stale = true;
    }
    try grove.watch.follow(allocator, &session.procgen.registry, grove.entity, grove.scale, &changed);
    if (changed.items.len == 0 or grove.blocks.count() == 0) return;
    var again: std.ArrayList(u32) = .empty;
    defer again.deinit(allocator);
    for (changed.items) |square| {
        var swath = Swath{ .line = .{ .from = .{ 0, 0, 0 } }, .half = .{ 0, 0, 0 } };
        for (0..2) |side| {
            const axis = side * 2;
            swath.line.from[axis] = (square[0][side] + square[1][side]) * 0.5 * grove.stretch[axis];
            swath.half[axis] = (square[1][side] - square[0][side]) * 0.5 * grove.stretch[axis];
        }
        var squares: Squares = .of(grove, swath);
        // More than it would look at: every one there is.
        if (squares.wide) {
            var blocks = grove.blocks.iterator();
            while (blocks.next()) |entry| try outdate(allocator, &again, entry.key_ptr.*, entry.value_ptr);
            break;
        }
        while (squares.next()) |number| if (grove.blocks.getPtr(number)) |block| try outdate(allocator, &again, number, block);
    }
    if (again.items.len == 0) return;
    std.mem.sort(u32, again.items, {}, std.sort.asc(u32));
    try make(session, simulation, grove, again.items);
    stand(session, simulation, grove, again.items);
}

/// Mark a square as made from other ground, and list it if it stands.
fn outdate(allocator: Allocator, again: *std.ArrayList(u32), number: u32, block: *Block) Error!void {
    if (block.stands and !block.stale) try again.append(allocator, number);
    block.stale = true;
}

/// Take down every square of a grove, lowest first: the physics world hands the
/// numbers of bodies that went out again, so the order they go in counts too.
fn clear(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove) Error!void {
    var numbers: std.ArrayList(u32) = .empty;
    defer numbers.deinit(session.allocator);
    var blocks = grove.blocks.iterator();
    while (blocks.next()) |entry| if (entry.value_ptr.stands) try numbers.append(session.allocator, entry.key_ptr.*);
    std.mem.sort(u32, numbers.items, {}, std.sort.asc(u32));
    for (numbers.items) |number| {
        const block = grove.blocks.getPtr(number).?;
        wake(simulation, grove, block);
        takeDown(session, simulation, grove, number, block);
    }
}

fn takeDown(session: *Session, simulation: *physics.PhysicsWorld, grove: *const Grove, number: u32, block: *Block) void {
    simulation.removeStaticMesh(bodyKey(grove.entity, number));
    block.stands = false;
    stateOf(session).standing -= 1;
}

/// Wake what may have leant on a square that went, or is about to be another.
fn wake(simulation: *physics.PhysicsWorld, grove: *const Grove, block: *const Block) void {
    var middle: [3]f32 = undefined;
    var half: [3]f32 = undefined;
    for (&middle, &half, block.bounds.min, block.bounds.max) |*at, *across, low, high| {
        at.* = low + (high - low) * 0.5;
        across.* = (high - low) * 0.5 + 0.1;
    }
    const at = grove.placeOf(middle);
    const turned = grove.halfOf(grove.rotation, half);
    simulation.wakeIn(.{ at[0] - turned[0], at[1] - turned[1], at[2] - turned[2] }, .{ at[0] + turned[0], at[1] + turned[1], at[2] + turned[2] });
}

/// Let go of what nothing asked for in a while.
fn tidy(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    var idle: std.ArrayList(u32) = .empty;
    defer idle.deinit(allocator);
    for (state.groves.values()) |*grove| {
        idle.clearRetainingCapacity();
        var blocks = grove.blocks.iterator();
        while (blocks.next()) |entry| {
            const block = entry.value_ptr;
            const left = if (block.stands) block.needed + stands_for else block.used + kept_for;
            if (left < state.ticks) try idle.append(allocator, entry.key_ptr.*);
        }
        std.mem.sort(u32, idle.items, {}, std.sort.asc(u32));
        for (idle.items) |number| {
            const block = grove.blocks.getPtr(number).?;
            if (block.stands) {
                takeDown(session, simulation, grove, number, block);
                continue;
            }
            if (block.mesh) |mesh| mesh.release();
            _ = grove.blocks.remove(number);
        }
    }
}

// ─── What stands ───────────────────────────────────────────────────────────

/// Have everything that grows in `swaths` stand.
fn need(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove, swaths: []const Swath) Error!void {
    const allocator = session.allocator;
    var absent: std.ArrayList(u32) = .empty;
    defer absent.deinit(allocator);
    var rising: std.ArrayList(u32) = .empty;
    defer rising.deinit(allocator);
    try find(session, grove, swaths, &absent, &rising);
    if (absent.items.len > 0) {
        try make(session, simulation, grove, inOrder(absent.items));
        absent.clearRetainingCapacity();
        rising.clearRetainingCapacity();
        try find(session, grove, swaths, &absent, &rising);
    }
    if (rising.items.len > 0) stand(session, simulation, grove, inOrder(rising.items));
}

/// `numbers`, lowest first and each once: several things may ask for one square.
fn inOrder(numbers: []u32) []const u32 {
    std.mem.sort(u32, numbers, {}, std.sort.asc(u32));
    var count: usize = 0;
    for (numbers) |number| {
        if (count > 0 and numbers[count - 1] == number) continue;
        numbers[count] = number;
        count += 1;
    }
    return numbers[0..count];
}

/// The squares `swaths` come near: those not made yet go to `absent`, and those with
/// something they may meet that does not stand to `rising`.
fn find(session: *Session, grove: *Grove, swaths: []const Swath, absent: *std.ArrayList(u32), rising: *std.ArrayList(u32)) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    for (swaths) |swath| {
        var squares: Squares = .of(grove, swath);
        if (squares.wide and !state.warned_wide) {
            state.warned_wide = true;
            log.warn("entity {d}: what is over {d} m wide passes through what grows and meets the ground alone", .{ grove.entity, @sqrt(most_asked) * scatter.cell_size });
        }
        while (squares.next()) |number| {
            const block = grove.blocks.getPtr(number) orelse {
                try absent.append(allocator, number);
                continue;
            };
            block.used = state.ticks;
            if (block.stale) {
                try absent.append(allocator, number);
                continue;
            }
            if (block.mesh == null or !swath.meets(block.bounds)) continue;
            block.needed = state.ticks;
            if (!block.stands) try rising.append(allocator, number);
        }
    }
}

/// Stand up the squares `numbers`, lowest first.
fn stand(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove, numbers: []const u32) void {
    const state = stateOf(session);
    if (state.standing + numbers.len > most_standing) makeRoom(session, simulation, state.standing + numbers.len - most_standing);
    for (numbers) |number| {
        const block = grove.blocks.getPtr(number) orelse continue;
        const mesh = block.mesh orelse continue;
        if (block.stands) continue;
        const placed = if (state.standing < most_standing) simulation.setGroundMesh(bodyKey(grove.entity, number), grove.entity, mesh, grove.placeOf(block.anchor), grove.rotation) else error.TooManyBodies;
        placed catch |err| {
            if (!state.warned_full) log.warn("entity {d}: not all that grows near what moves is solid ({s})", .{ grove.entity, @errorName(err) });
            state.warned_full = true;
            continue;
        };
        block.stands = true;
        state.standing += 1;
    }
}

/// Take down `count` squares nothing needs on this tick, the longest unneeded first.
fn makeRoom(session: *Session, simulation: *physics.PhysicsWorld, count: usize) void {
    const state = stateOf(session);
    const Idle = struct {
        grove: usize,
        number: u32,
        needed: u64,

        fn lessThan(_: void, one: @This(), other: @This()) bool {
            if (one.needed != other.needed) return one.needed < other.needed;
            if (one.grove != other.grove) return one.grove < other.grove;
            return one.number < other.number;
        }
    };
    var idle: std.ArrayList(Idle) = .empty;
    defer idle.deinit(session.allocator);
    for (state.groves.values(), 0..) |*grove, index| {
        var blocks = grove.blocks.iterator();
        while (blocks.next()) |entry| {
            if (!entry.value_ptr.stands or entry.value_ptr.needed >= state.ticks) continue;
            idle.append(session.allocator, .{ .grove = index, .number = entry.key_ptr.*, .needed = entry.value_ptr.needed }) catch return outOfMemory();
        }
    }
    std.mem.sort(Idle, idle.items, {}, Idle.lessThan);
    for (idle.items[0..@min(count, idle.items.len)]) |item| {
        const grove = &state.groves.values()[item.grove];
        takeDown(session, simulation, grove, item.number, grove.blocks.getPtr(item.number).?);
    }
}

// ─── Making a square ───────────────────────────────────────────────────────

/// Make the squares `numbers`, each once and lowest first, as they are now: on the
/// pool, a partition a square. One that comes out as it was keeps its body.
fn make(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove, numbers: []const u32) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    const soil = Soil.of(session, grove.entity) orelse return;
    if (soil.signature != grove.signature) return;
    if (state.forms == null) state.forms = physics.GrowthForms.init(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (!state.warned_forms) log.warn("what grows is not solid: its shapes were not made ({s})", .{@errorName(err)});
            state.warned_forms = true;
            return;
        },
    };
    if (grove.strays == null) grove.strays = try gather(session, grove, &soil);
    try grove.blocks.ensureUnusedCapacity(allocator, @intCast(numbers.len));
    const made = try allocator.alloc(Made, numbers.len);
    defer allocator.free(made);
    var work = Work{
        // The workers' own memory: the Session's is not for threads.
        .allocator = session.host_allocator,
        .registry = &session.procgen.registry,
        .forms = &state.forms.?,
        .soil = &soil,
        .grove = grove,
        .numbers = numbers,
        .made = made,
    };
    if (session.procgen.poolOf(session)) |pool| {
        pool.run(numbers.len, @intCast(numbers.len), &work, Work.partition);
    } else work.partition(0, 0, numbers.len);
    for (numbers, made) |number, result| {
        if (result.failed) {
            outOfMemory();
            continue;
        }
        const slot = grove.blocks.getOrPutAssumeCapacity(number);
        const block = slot.value_ptr;
        if (!slot.found_existing) block.* = .{ .used = state.ticks };
        block.stale = false;
        if (result.kept) continue;
        if (block.stands) {
            wake(simulation, grove, block);
            takeDown(session, simulation, grove, number, block);
        }
        if (block.mesh) |mesh| mesh.release();
        block.mesh = result.mesh;
        block.bounds = result.bounds;
        block.anchor = result.anchor;
        block.digest = result.digest;
        state.made += 1;
    }
}

/// What a square comes to.
const Made = struct {
    mesh: ?physics.GroundMesh = null,
    bounds: growth.Bounds = .{},
    anchor: [3]f32 = .{ 0, 0, 0 },
    digest: u64 = 0,
    /// It is as it was.
    kept: bool = false,
    failed: bool = false,
};

const Work = struct {
    allocator: Allocator,
    registry: *const planet.Registry,
    forms: *const physics.GrowthForms,
    soil: *const Soil,
    grove: *const Grove,
    numbers: []const u32,
    made: []Made,

    fn partition(self: *Work, _: u32, start: usize, end: usize) void {
        for (self.numbers[start..end], self.made[start..end]) |number, *out| out.* = self.squareAt(number) catch .{ .failed = true };
    }

    fn squareAt(self: *const Work, number: u32) Error!Made {
        const soil = self.soil;
        const column = number % self.grove.across;
        const row = number / self.grove.across;
        // Its body stands on the ground in the middle of it: the numbers of what
        // is on it stay small.
        const half = soil.ground.scale.size * 0.5;
        const x = (@as(f32, @floatFromInt(column)) + 0.5) * scatter.cell_size - half;
        const z = (@as(f32, @floatFromInt(row)) + 0.5) * scatter.cell_size - half;
        const anchor = [3]f32{ x * soil.stretch[0], (soil.ground.map.heightAt(soil.ground.scale, x, z) orelse 0) * soil.stretch[1], z * soil.stretch[2] };

        var things: std.ArrayList(growth.Thing) = .empty;
        defer things.deinit(self.allocator);
        var placed: std.ArrayList(scatter.Placed) = .empty;
        defer placed.deinit(self.allocator);
        var bounds: growth.Bounds = .{};
        for (soil.rules, 0..) |*rule, index| {
            const kind = soil.kinds[index] orelse continue;
            placed.clearRetainingCapacity();
            if (soil.strays(index)) {
                const range = std.sort.equalRange(Stray, self.grove.strays.?, number, Stray.compare);
                for (self.grove.strays.?[range[0]..range[1]]) |stray| if (stray.rule == index) try placed.append(self.allocator, stray.placed);
            } else try scatter.place(self.allocator, soil.ground, rule, soil.maskOf(index), @intCast(index), column, row, &placed);
            try window_ground.keepRooted(self.allocator, self.registry, self.grove.entity, soil.ground.scale, &placed);
            try things.ensureUnusedCapacity(self.allocator, placed.items.len);
            for (placed.items) |*place| if (kind.thingAt(place, soil.stretch, anchor, &bounds)) |thing| things.appendAssumeCapacity(thing);
        }
        var out = Made{ .anchor = anchor };
        if (things.items.len > 0) {
            out.digest = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(things.items)) | 1;
            for (&out.bounds.min, &out.bounds.max, bounds.min, bounds.max, anchor) |*low, *high, from, to, at| {
                low.* = from + at;
                high.* = to + at;
            }
        }
        if (self.grove.blocks.getPtr(number)) |before| if (before.digest == out.digest) {
            out.kept = true;
            return out;
        };
        if (things.items.len > 0) out.mesh = self.forms.build(things.items) catch return .{ .failed = true };
        return out;
    }
};

/// Every place of the rules that grow thinly, by the square it stands in.
fn gather(session: *Session, grove: *const Grove, soil: *const Soil) Error![]Stray {
    const allocator = session.allocator;
    var any = false;
    for (soil.kinds[0..soil.rules.len], 0..) |kind, index| any = any or (kind != null and soil.strays(index));
    if (!any) return try allocator.alloc(Stray, 0);
    const rows = try allocator.alloc(Row, grove.across);
    defer allocator.free(rows);
    @memset(rows, .{});
    var work = Rows{ .allocator = session.host_allocator, .soil = soil, .across = grove.across, .rows = rows };
    defer for (rows) |*row| row.found.deinit(work.allocator);
    if (session.procgen.poolOf(session)) |pool| {
        pool.run(rows.len, @intCast(rows.len), &work, Rows.partition);
    } else work.partition(0, 0, rows.len);
    var count: usize = 0;
    for (rows) |row| {
        if (row.failed) return error.OutOfMemory;
        count += row.found.items.len;
    }
    const all = try allocator.alloc(Stray, count);
    count = 0;
    for (rows) |row| {
        @memcpy(all[count..][0..row.found.items.len], row.found.items);
        count += row.found.items.len;
    }
    std.mem.sort(Stray, all, {}, Stray.lessThan);
    return all;
}

const Row = struct { found: std.ArrayList(Stray) = .empty, failed: bool = false };

const Rows = struct {
    allocator: Allocator,
    soil: *const Soil,
    across: u32,
    rows: []Row,

    fn partition(self: *Rows, _: u32, start: usize, end: usize) void {
        for (self.rows[start..end], start..) |*row, number| self.fill(row, @intCast(number)) catch {
            row.failed = true;
        };
    }

    fn fill(self: *const Rows, out: *Row, row: u32) Error!void {
        const soil = self.soil;
        var placed: std.ArrayList(scatter.Placed) = .empty;
        defer placed.deinit(self.allocator);
        const half = soil.ground.scale.size * 0.5;
        const last: f32 = @floatFromInt(self.across - 1);
        for (soil.rules, 0..) |*rule, index| {
            if (soil.kinds[index] == null or !soil.strays(index)) continue;
            for (0..self.across) |column| {
                placed.clearRetainingCapacity();
                try scatter.place(self.allocator, soil.ground, rule, soil.maskOf(index), @intCast(index), @intCast(column), row, &placed);
                for (placed.items) |place| {
                    const x: u32 = @intFromFloat(std.math.clamp(@floor((place.position[0] + half) / scatter.cell_size), 0, last));
                    const z: u32 = @intFromFloat(std.math.clamp(@floor((place.position[2] + half) / scatter.cell_size), 0, last));
                    try out.found.append(self.allocator, .{ .square = z * self.across + x, .rule = @intCast(index), .placed = place });
                }
            }
        }
    }
};

/// What the physics world knows a square's body by.
fn bodyKey(entity: Entity, number: u32) u64 {
    var hasher: std.hash.Wyhash = .init(0x6209_0000_0000_0005);
    hasher.update(std.mem.asBytes(&entity));
    hasher.update(std.mem.asBytes(&number));
    return hasher.final();
}

test {
    _ = @import("solid_growth_ops_tests.zig");
}
