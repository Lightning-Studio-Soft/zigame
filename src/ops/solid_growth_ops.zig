//! **What grows on a terrain, solid** (docs/PHYSICS.md → "What grows, solid"):
//! which places of a `TerrainScatter`'s solid rules, and which copies of a solid
//! `ModelScatter`, stand in the physics world, and when.
//!
//! **Near what moves, and nowhere else.** A landscape grows a hundred thousand
//! trees, and a few of them are ever touched. Before a step, the squares of the map
//! (`scatter.cell_size`) with something on them that a moving body may meet are
//! stood up, one static body each. What nothing came near for a while goes again. A ray,
//! a cast or an overlap is answered from the shapes alone (`ask`), and stands nothing up.
//!
//! **Never the camera, never the clock.** What stands follows from the steps alone
//! and is made in the order of the squares, on any number of threads the same: two
//! peers, one of them drawing and the other not, hold the same bodies with the same
//! numbers (`voxel_ground_ops.zig` says why the numbers matter).
//!
//! - What is solid is what the rule grows (`terrain/scatter.zig`), all of it: a rule
//!   is drawn thinner far from the eye, and stops a body there all the same.
//! - Ground dug from under a tree takes the tree along on that tick, and whatever
//!   slept against it wakes.
//! - While stopped nothing is simulated and nothing stands: a console's ray finds what
//!   grows all the same.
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
const ground_place = @import("ground_place.zig");
const solid_models = @import("solid_models.zig");
const places = @import("../assets/places.zig");
const log = @import("../util/log.zig").scoped(.physics);

const growth = physics.growth;
const Swath = ground_place.Swath;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const Error = error{OutOfMemory};
const max_rules = components.terrain_scatter_mod.max_rules;

/// Squares that stand at once, of the bodies a physics world has room for.
pub const most_standing: usize = 1024;
/// Squares one question looks at: what is wider than that meets the ground anyway.
const most_asked: f32 = 4096;
/// Squares a question has made at once: the nearest hit ends it.
const made_at_once: usize = 8;
/// Steps a square stands after nothing came near it, and is kept after nothing
/// asked for it.
const stands_for: u64 = 120;
const kept_for: u64 = 600;
/// Steps between two looks for those.
const tidied_every: u64 = 32;
/// What reaches further than a body's own box: a wheel on its suspension, a
/// character's step down.
const moving_margin: f32 = 3;

/// The Session's solid growth.
pub const State = struct {
    groves: std.AutoArrayHashMapUnmanaged(Key, Grove) = .empty,
    /// What every one of them is made of, made with the first.
    forms: ?physics.GrowthForms = null,
    /// Steps since the physics world last held nothing.
    steps: u64 = 0,
    standing: usize = 0,
    /// Squares of one grove that are kept once a question was answered, standing or not.
    most_kept: usize = 8192,
    /// Squares made since the start: what a test counts.
    made: u64 = 0,
    warned_full: bool = false,
    warned_wide: bool = false,
    warned_forms: bool = false,
    warned_square: bool = false,
    boxes: std.ArrayList(physics.Box) = .empty,
    swaths: std.ArrayList(Swath) = .empty,
    met: std.ArrayList(Met) = .empty,

    /// Before the physics world goes: the shapes are its own.
    pub fn deinit(self: *State, allocator: Allocator) void {
        self.release(allocator);
        self.groves.deinit(allocator);
        self.boxes.deinit(allocator);
        self.swaths.deinit(allocator);
        self.met.deinit(allocator);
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
        var count: u32 = 0;
        for ([_]bool{ false, true }) |are_copies| {
            const grove = self.groves.getPtr(.{ .entity = entity, .are_copies = are_copies }) orelse continue;
            var blocks = grove.blocks.valueIterator();
            while (blocks.next()) |block| count += @intFromBool(block.stands);
        }
        return count;
    }
};

/// Whose a grove is: an entity's `TerrainScatter`, or its `ModelScatter`.
const Key = struct {
    entity: Entity,
    are_copies: bool = false,

    fn lessThan(one: Key, other: Key) bool {
        if (one.entity != other.entity) return one.entity < other.entity;
        return !one.are_copies and other.are_copies;
    }
};

/// What grows on one terrain and stops a body, or the copies of one model.
const Grove = struct {
    entity: Entity,
    are_copies: bool = false,
    /// What its squares are made from (`Soil.signature`): another, and they are all
    /// made again.
    signature: u64 = 0,
    scale: height_map.Scale = .{ .size = 1, .height = 0 },
    /// The terrain's own scale, as its ground takes it.
    stretch: [3]f32 = .{ 1, 1, 1 },
    place: ground_place.Place = .{},
    /// Metres past its square a thing may reach sideways.
    overhang: f32 = 0,
    squares: Layout = .{},
    blocks: std.AutoHashMapUnmanaged(u32, Block) = .empty,
    /// The places of rules that grow so thinly that one may stand squares away from
    /// where `scatter` counts it, by the square it stands in.
    strays: ?[]Stray = null,
    /// Where its ground was changed.
    watch: window_ground.Watch = .{},
    /// Something that stands is not what grows there now.
    outdated: bool = false,

    fn key(self: *const Grove) Key {
        return .{ .entity = self.entity, .are_copies = self.are_copies };
    }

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
};

/// How the squares of a grove lie in its own space, before that is stretched.
const Layout = struct {
    /// Along x and z, the low corner of the first one.
    corner: [2]f32 = .{ 0, 0 },
    /// How long a side is.
    side: f32 = scatter.cell_size,
    /// How many there are each way.
    across: u32 = 0,
};

/// What stands on one square of the map, in the grove's own space.
const Block = struct {
    /// Null where nothing solid grows.
    mesh: ?physics.GroundMesh = null,
    bounds: growth.Bounds = .{},
    /// Where its body stands.
    anchor: [3]f32 = .{ 0, 0, 0 },
    digest: u64 = 0,
    /// What its body is made of, and takes up.
    stood: u64 = 0,
    stood_in: growth.Bounds = .{},
    /// The steps at which something last asked for the square, and last came near what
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

/// A square on the way of a question, and how far along.
const Met = struct {
    number: u32,
    share: f32,

    fn lessThan(_: void, one: Met, other: Met) bool {
        if (one.share != other.share) return one.share < other.share;
        return one.number < other.number;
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
        const layout = &grove.squares;
        var self: Squares = .{ .across = layout.across };
        for (0..2) |side| {
            const axis = side * 2;
            const size = layout.side * grove.stretch[axis];
            self.from[side] = swath.line.from[axis] / size - layout.corner[side] / layout.side;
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

    /// The share of the line at which it comes to the square with that number, null when it
    /// passes beside it.
    fn enters(self: *const Squares, number: u32) ?f32 {
        const line = physics.Sweep{ .from = .{ self.from[0], self.from[1], 0 }, .along = .{ self.along[0], self.along[1], 0 } };
        const low = [2]f32{ @as(f32, @floatFromInt(number % self.across)) - self.half[0], @as(f32, @floatFromInt(number / self.across)) - self.half[1] };
        return line.enters(.{ low[0], low[1], 0 }, .{ low[0] + 1 + 2 * self.half[0], low[1] + 1 + 2 * self.half[1], 0 });
    }

    fn spanOf(self: *const Squares, low: f32, high: f32) struct { first: u32, end: u32 } {
        const count: f32 = @floatFromInt(self.across);
        if (!(high >= 0) or !(low < count)) return .{ .first = 0, .end = 0 };
        return .{ .first = @intFromFloat(@max(@floor(low), 0)), .end = @intFromFloat(@min(@floor(high) + 1, count)) };
    }
};

/// What a grove is made from, read afresh from the world every time.
pub const Soil = struct {
    ground: scatter.Ground,
    rules: []const components.ScatterRule,
    kinds: [max_rules]?growth.Kind,
    masks: ?*const ground_rules.Masks,
    signature: u64,
    stretch: [3]f32,
    place: ground_place.Place,

    const no_masks: [ground_rules.max_materials]?*const ground_rules.Mask = @splat(null);

    /// Null where nothing that grows is solid.
    pub fn of(session: *Session, entity: Entity) ?Soil {
        const world = &session.world;
        const set = world.getComponent(entity, components.TerrainScatter) orelse return null;
        var kinds: [max_rules]?growth.Kind = @splat(null);
        var any = false;
        for (set.used(), kinds[0..set.used().len]) |*rule, *kind| {
            if (!world.rules_grow_models and growth.isModel(rule.getMesh())) continue;
            kind.* = if (rule.solid == .whole and growth.isModel(rule.getMesh()))
                growth.Kind.ofRule(rule, if (solid_models.modelOf(session, rule.getMesh())) |model| &model.shape else null)
            else
                growth.Kind.of(rule);
            any = any or kind.* != null;
        }
        if (!any) return null;
        const terrain = world.getComponent(entity, components.Terrain) orelse return null;
        const handle = world.getComponent(entity, height_map.Handle) orelse return null;
        const masks = world.getComponent(entity, ground_rules.Masks);
        const materials = world.getComponent(entity, components.TerrainMaterials);
        const stands: Stands = .of(world, entity);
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
            .stretch = stands.stretch,
            .place = stands.place,
        };
        var hasher = std.hash.Wyhash.init(0x501D);
        hasher.update(std.mem.asBytes(&self.stretch));
        for (self.rules, 0..) |*rule, index| {
            if (kinds[index] == null) continue;
            const signature = scatter.signatureOf(self.ground, handle.id, if (masks) |held| held.id else 0, rule, @intCast(index));
            hasher.update(std.mem.asBytes(&signature));
            if (kinds[index].?.model) |model| hasher.update(std.mem.asBytes(&model.form));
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

/// Where a grove stands, and how it is stretched.
const Stands = struct {
    stretch: [3]f32,
    place: ground_place.Place,

    fn of(world: *const World, entity: Entity) Stands {
        const transform = hierarchy.worldTransform(world, entity);
        const scaled: [4]f32 = transform.scale;
        return .{
            .stretch = height_map.stretchOf(.{ scaled[0], scaled[1], scaled[2] }),
            .place = .{
                .position = .{ transform.position[0], transform.position[1], transform.position[2] },
                // As the body of a terrain's own ground is turned, whatever its length.
                .rotation = if (zm.length4(transform.rotation)[0] > 1e-6) zm.normalize4(transform.rotation) else .{ 0, 0, 0, 1 },
            },
        };
    }
};

/// What a grove of copies is made from.
pub const Copies = struct {
    file: *const solid_models.Copies,
    model: *const solid_models.Model,
    signature: u64,
    stretch: [3]f32,
    place: ground_place.Place,

    /// Null where no copy is solid, and while the files are read.
    pub fn of(session: *Session, entity: Entity) ?Copies {
        const world = &session.world;
        const set = world.getComponent(entity, components.ModelScatter) orelse return null;
        if (!set.solid) return null;
        const file = solid_models.copiesIn(session, set.getPlaces()) orelse return null;
        const model = solid_models.modelOf(session, set.getMesh()) orelse return null;
        if (file.across == 0) return null;
        const stands: Stands = .of(world, entity);
        var hasher = std.hash.Wyhash.init(0xC0B1);
        hasher.update(std.mem.asBytes(&stands.stretch));
        hasher.update(std.mem.asBytes(&file.number));
        hasher.update(std.mem.asBytes(&model.shape.form));
        return .{ .file = file, .model = model, .signature = hasher.final() | 1, .stretch = stands.stretch, .place = stands.place };
    }

    /// How far one may reach from where it was put, in the grove's own space once stretched.
    pub fn overhang(self: *const Copies) f32 {
        return self.model.shape.radius * self.file.grid.max_scale * @max(self.stretch[0], self.stretch[1], self.stretch[2]) + 0.01;
    }

    fn layout(self: *const Copies) Layout {
        const low = self.file.low;
        return .{ .corner = .{ @as(f32, @floatFromInt(low[0])) * places.side, @as(f32, @floatFromInt(low[1])) * places.side }, .side = places.side, .across = self.file.across };
    }

    fn inSquare(self: *const Copies, number: u32) ?places.Cell {
        const low = self.file.low;
        return self.file.grid.at(low[0] + @as(i32, @intCast(number % self.file.across)), low[1] + @as(i32, @intCast(number / self.file.across)));
    }
};

/// What a grove is made from, read afresh from the world every time.
const Source = union(enum) {
    land: Soil,
    copies: Copies,

    fn of(session: *Session, key: Key) ?Source {
        if (key.are_copies) return .{ .copies = Copies.of(session, key.entity) orelse return null };
        return .{ .land = Soil.of(session, key.entity) orelse return null };
    }

    fn signature(self: *const Source) u64 {
        return switch (self.*) {
            inline else => |*one| one.signature,
        };
    }

    fn stretch(self: *const Source) [3]f32 {
        return switch (self.*) {
            inline else => |*one| one.stretch,
        };
    }

    fn place(self: *const Source) ground_place.Place {
        return switch (self.*) {
            inline else => |*one| one.place,
        };
    }

    fn overhang(self: *const Source) f32 {
        return switch (self.*) {
            inline else => |*one| one.overhang(),
        };
    }

    fn layout(self: *const Source) Layout {
        return switch (self.*) {
            .land => |*soil| .{ .corner = @splat(-soil.ground.scale.size * 0.5), .across = scatter.cellsAcross(soil.ground.scale) },
            .copies => |*copies| copies.layout(),
        };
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

/// From the tick, once the maps and the volumes set into them are what they are on it, and
/// while stopped once a frame: a grove for every terrain that grows something solid, where
/// the terrain is. Answers whether there is any: `beforeStep` and `ask` are to be called
/// then.
pub fn tick(session: *Session) bool {
    const simulation = simulationOf(session) orelse return false;
    solid_models.prepare(session);
    match(session, simulation) catch outOfMemory();
    // Whoever asks while a file is read waits for it.
    return stateOf(session).groves.count() > 0 or solid_models.isComing(session);
}

/// Show `question` what grows on its way, the nearest first.
pub fn ask(session: *Session, question: *physics.Question) void {
    if (solid_models.settle(session)) if (simulationOf(session)) |simulation| match(session, simulation) catch outOfMemory();
    for (stateOf(session).groves.values()) |*grove| {
        if (!question.wants(grove.entity, true)) continue;
        show(session, grove, question) catch outOfMemory();
        trim(session, grove);
    }
}

/// What grows where something may move in the next `dt` seconds stands.
pub fn beforeStep(session: *Session, dt: f32) void {
    const state = stateOf(session);
    if (state.groves.count() == 0) return;
    const simulation = simulationOf(session) orelse return;
    state.steps += 1;
    standAll(session, simulation, dt) catch outOfMemory();
}

fn standAll(session: *Session, simulation: *physics.PhysicsWorld, dt: f32) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    state.boxes.clearRetainingCapacity();
    try simulation.movingBoxes(allocator, dt, &state.boxes);
    for (state.groves.values()) |*grove| {
        try follow(session, grove);
        if (grove.outdated) try restand(session, simulation, grove);
        state.swaths.clearRetainingCapacity();
        try state.swaths.ensureTotalCapacity(allocator, state.boxes.items.len);
        for (state.boxes.items) |box| state.swaths.appendAssumeCapacity(grove.place.swathAbout(box, moving_margin));
        try need(session, simulation, grove, state.swaths.items);
    }
    if (state.steps % tidied_every == 0) try tidy(session, simulation);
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
        grove.outdated = false;
    }
    state.standing = 0;
    state.steps = 0;
}

/// The physics world goes for good: the shapes with it.
pub fn forget(session: *Session) void {
    stateOf(session).release(session.allocator);
}

// ─── Groves and terrains ───────────────────────────────────────────────────

/// A grove for every terrain that grows something solid and for every solid
/// `ModelScatter`, in the order of the entities, where that is and with what it has.
fn match(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    var index = state.groves.count();
    while (index > 0) {
        index -= 1;
        const grove = &state.groves.values()[index];
        if (Source.of(session, grove.key()) != null) continue;
        try clear(session, simulation, grove);
        grove.deinit(allocator);
        state.groves.orderedRemoveAt(index);
    }
    var added = false;
    for ([_][]const Entity{ session.world.entitiesWith(components.TerrainScatter), session.world.entitiesWith(components.ModelScatter) }, [_]bool{ false, true }) |entities, are_copies| {
        for (entities) |entity| {
            const key = Key{ .entity = entity, .are_copies = are_copies };
            if (state.groves.contains(key) or Source.of(session, key) == null) continue;
            try state.groves.put(allocator, key, .{ .entity = entity, .are_copies = are_copies });
            added = true;
        }
    }
    if (added) inEntityOrder(state);
    for (state.groves.values()) |*grove| {
        const source = Source.of(session, grove.key()) orelse continue;
        if (source.signature() != grove.signature) {
            try clear(session, simulation, grove);
            grove.empty(allocator);
            grove.signature = source.signature();
            if (source == .land) grove.scale = source.land.ground.scale;
            grove.stretch = source.stretch();
            grove.overhang = source.overhang();
            grove.squares = source.layout();
        }
        if (!std.meta.eql(grove.place, source.place())) {
            const numbers = try standingOf(allocator, grove);
            defer allocator.free(numbers);
            grove.place = source.place();
            for (numbers) |number| {
                const at = grove.place.toWorld(grove.blocks.getPtr(number).?.anchor);
                simulation.moveStaticMesh(bodyKey(grove.key(), number), at, grove.place.rotation);
            }
        }
    }
}

fn inEntityOrder(state: *State) void {
    state.groves.sort(InOrder{ .keys = state.groves.keys() });
}

/// The squares of a grove that stand, lowest first; the caller's.
fn standingOf(allocator: Allocator, grove: *const Grove) Error![]u32 {
    var numbers: std.ArrayList(u32) = .empty;
    errdefer numbers.deinit(allocator);
    var blocks = grove.blocks.iterator();
    while (blocks.next()) |entry| if (entry.value_ptr.stands) try numbers.append(allocator, entry.key_ptr.*);
    std.mem.sort(u32, numbers.items, {}, std.sort.asc(u32));
    return numbers.toOwnedSlice(allocator);
}

const InOrder = struct {
    keys: []const Key,

    pub fn lessThan(self: InOrder, a: usize, b: usize) bool {
        return self.keys[a].lessThan(self.keys[b]);
    }
};

/// Take note of the squares whose ground was changed since the last look: they are made
/// again when something asks for them, or before the next step when they stand.
fn follow(session: *Session, grove: *Grove) Error!void {
    // Nobody digs the ground from under a copy: it stands where the file says.
    if (grove.are_copies) return;
    const allocator = session.allocator;
    var changed: std.ArrayList(window_ground.Square) = .empty;
    defer changed.deinit(allocator);
    // What there was no memory to see to is looked at again when something asks.
    errdefer {
        var blocks = grove.blocks.valueIterator();
        while (blocks.next()) |block| block.stale = true;
        grove.outdated = true;
    }
    try grove.watch.follow(allocator, &session.procgen.registry, grove.entity, grove.scale, &changed);
    if (changed.items.len == 0 or grove.blocks.count() == 0) return;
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
            var blocks = grove.blocks.valueIterator();
            while (blocks.next()) |block| block.stale = true;
            grove.outdated = true;
            break;
        }
        while (squares.next()) |number| if (grove.blocks.getPtr(number)) |block| {
            block.stale = true;
            if (block.stands) grove.outdated = true;
        };
    }
}

/// What stands is what grows there now, in the order of the squares.
fn restand(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove) Error!void {
    const allocator = session.allocator;
    var again: std.ArrayList(u32) = .empty;
    defer again.deinit(allocator);
    var stale: std.ArrayList(u32) = .empty;
    defer stale.deinit(allocator);
    var blocks = grove.blocks.iterator();
    while (blocks.next()) |entry| {
        const block = entry.value_ptr;
        if (!block.stands or (!block.stale and block.stood == block.digest)) continue;
        try again.append(allocator, entry.key_ptr.*);
        if (block.stale) try stale.append(allocator, entry.key_ptr.*);
    }
    if (stale.items.len > 0) try make(session, grove, inOrder(stale.items));
    grove.outdated = false;
    for (inOrder(again.items)) |number| {
        const block = grove.blocks.getPtr(number).?;
        if (block.stale) grove.outdated = true;
        if (block.stale or block.stood == block.digest) continue;
        wake(simulation, grove, block);
        takeDown(session, simulation, grove, number, block);
        stand(session, simulation, grove, &.{number});
    }
}

/// Take down every square of a grove, lowest first: the physics world hands the
/// numbers of bodies that went out again, so the order they go in counts too.
fn clear(session: *Session, simulation: *physics.PhysicsWorld, grove: *Grove) Error!void {
    const numbers = try standingOf(session.allocator, grove);
    defer session.allocator.free(numbers);
    for (numbers) |number| {
        const block = grove.blocks.getPtr(number).?;
        wake(simulation, grove, block);
        takeDown(session, simulation, grove, number, block);
    }
}

fn takeDown(session: *Session, simulation: *physics.PhysicsWorld, grove: *const Grove, number: u32, block: *Block) void {
    simulation.removeStaticMesh(bodyKey(grove.key(), number));
    block.stands = false;
    stateOf(session).standing -= 1;
}

/// Wake what may have leant on the body of a square that is about to go.
fn wake(simulation: *physics.PhysicsWorld, grove: *const Grove, block: *const Block) void {
    const at = grove.place.boxToWorld(block.stood_in.min, block.stood_in.max, 0.1);
    simulation.wakeIn(at.min, at.max);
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
            if (left < state.steps) try idle.append(allocator, entry.key_ptr.*);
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

/// Let go of squares that do not stand once there are too many, what was asked for the
/// longest ago first. `tidy` does so by the steps, and a menu, a console or a long loop asks
/// without any.
fn trim(session: *Session, grove: *Grove) void {
    const state = stateOf(session);
    if (grove.blocks.count() <= state.most_kept) return;
    const Old = struct {
        number: u32,
        used: u64,

        fn lessThan(_: void, one: @This(), other: @This()) bool {
            if (one.used != other.used) return one.used < other.used;
            return one.number < other.number;
        }
    };
    var old: std.ArrayList(Old) = .empty;
    defer old.deinit(session.allocator);
    var blocks = grove.blocks.iterator();
    while (blocks.next()) |entry| {
        if (entry.value_ptr.stands) continue;
        old.append(session.allocator, .{ .number = entry.key_ptr.*, .used = entry.value_ptr.used }) catch return;
    }
    std.mem.sortUnstable(Old, old.items, {}, Old.lessThan);
    const gone = @min(old.items.len, grove.blocks.count() - state.most_kept * 3 / 4);
    for (old.items[0..gone]) |one| {
        const removed = grove.blocks.fetchRemove(one.number) orelse continue;
        if (removed.value.mesh) |mesh| mesh.release();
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
        try make(session, grove, inOrder(absent.items));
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
        if (squares.wide) warnWide(state, grove);
        while (squares.next()) |number| {
            const block = grove.blocks.getPtr(number) orelse {
                try absent.append(allocator, number);
                continue;
            };
            block.used = state.steps;
            if (block.stale) {
                try absent.append(allocator, number);
                continue;
            }
            if (block.mesh == null or !swath.meets(block.bounds.min, block.bounds.max)) continue;
            block.needed = state.steps;
            if (!block.stands) try rising.append(allocator, number);
        }
    }
}

fn warnWide(state: *State, grove: *const Grove) void {
    if (!state.warned_wide) log.warn("entity {d}: what is over {d} m wide passes through what grows and meets the ground alone", .{ grove.entity, @sqrt(most_asked) * scatter.cell_size });
    state.warned_wide = true;
}

/// Put `question` to what grows on its way: the squares it comes to first are made first,
/// and none past what it finds.
fn show(session: *Session, grove: *Grove, question: *physics.Question) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    const swath = if (question.turnedBox() != null) grove.place.swathIn(question) else grove.place.swathOf(question.sweep);
    var squares: Squares = .of(grove, swath);
    if (squares.wide) return warnWide(state, grove);
    try follow(session, grove);
    state.met.clearRetainingCapacity();
    while (squares.next()) |number| {
        const share = squares.enters(number) orelse continue;
        try state.met.append(allocator, .{ .number = number, .share = share });
    }
    std.mem.sort(Met, state.met.items, {}, Met.lessThan);
    var absent: std.ArrayList(u32) = .empty;
    defer absent.deinit(allocator);
    var first: usize = 0;
    while (first < state.met.items.len and !question.past(state.met.items[first].share)) {
        absent.clearRetainingCapacity();
        var end = first;
        while (end < state.met.items.len and absent.items.len < made_at_once) : (end += 1) {
            const block = grove.blocks.getPtr(state.met.items[end].number);
            if (block == null or block.?.stale) try absent.append(allocator, state.met.items[end].number);
        }
        if (absent.items.len > 0) try make(session, grove, inOrder(absent.items));
        for (state.met.items[first..end]) |met| {
            if (question.past(met.share)) return;
            const block = grove.blocks.getPtr(met.number) orelse continue;
            block.used = state.steps;
            const mesh = block.mesh orelse continue;
            if (!swath.meets(block.bounds.min, block.bounds.max)) continue;
            question.show(.{ .entity = grove.entity, .mesh = mesh, .position = grove.place.toWorld(block.anchor), .rotation = grove.place.rotation });
            if (!question.wants(grove.entity, true)) return;
        }
        first = end;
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
        const placed = if (state.standing < most_standing) simulation.setGroundMesh(bodyKey(grove.key(), number), grove.entity, mesh, grove.place.toWorld(block.anchor), grove.place.rotation) else error.TooManyBodies;
        placed catch |err| {
            if (!state.warned_full) log.warn("entity {d}: not all that grows near what moves is solid ({s})", .{ grove.entity, @errorName(err) });
            state.warned_full = true;
            continue;
        };
        block.stands = true;
        block.stood = block.digest;
        block.stood_in = block.bounds;
        state.standing += 1;
    }
}

/// Take down `count` squares nothing needs in this step, the longest unneeded first.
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
            if (!entry.value_ptr.stands or entry.value_ptr.needed >= state.steps) continue;
            idle.append(session.allocator, .{ .grove = index, .number = entry.key_ptr.*, .needed = entry.value_ptr.needed }) catch return outOfMemory();
        }
    }
    std.mem.sort(Idle, idle.items, {}, Idle.lessThan);
    for (idle.items[0..@min(count, idle.items.len)]) |item| {
        const grove = &state.groves.values()[item.grove];
        takeDown(session, simulation, grove, item.number, grove.blocks.getPtr(item.number).?);
    }
}

// ─── Going back ────────────────────────────────────────────────────────────

/// **Which squares stand, for whoever may go back to it** (`voxel_ground_ops.Marks`).
pub const Marks = struct {
    steps: u64 = 0,
    groves: std.ArrayList(Marked) = .empty,
    standing: std.ArrayList(Standing) = .empty,

    const Marked = struct {
        key: Key,
        signature: u64,
        scale: height_map.Scale,
        stretch: [3]f32,
        place: ground_place.Place,
        overhang: f32,
        layout: Layout,
        /// How many of `standing` are its own.
        squares: usize,
    };
    const Standing = struct { number: u32, anchor: [3]f32, stood: u64, stood_in: growth.Bounds, needed: u64 };

    /// What stands, between two steps.
    pub fn of(session: *Session) Error!Marks {
        const state = stateOf(session);
        const allocator = session.allocator;
        var self = Marks{ .steps = state.steps };
        errdefer self.deinit(allocator);
        for (state.groves.values()) |*grove| {
            const numbers = try standingOf(allocator, grove);
            defer allocator.free(numbers);
            try self.standing.ensureUnusedCapacity(allocator, numbers.len);
            for (numbers) |number| {
                const block = grove.blocks.getPtr(number).?;
                self.standing.appendAssumeCapacity(.{ .number = number, .anchor = block.anchor, .stood = block.stood, .stood_in = block.stood_in, .needed = block.needed });
            }
            try self.groves.append(allocator, .{
                .key = grove.key(),
                .signature = grove.signature,
                .scale = grove.scale,
                .stretch = grove.stretch,
                .place = grove.place,
                .overhang = grove.overhang,
                .layout = grove.squares,
                .squares = numbers.len,
            });
        }
        return self;
    }

    pub fn deinit(self: *Marks, allocator: Allocator) void {
        self.groves.deinit(allocator);
        self.standing.deinit(allocator);
    }

    /// What stood. The bodies are back in the physics world already.
    pub fn putBack(self: *const Marks, session: *Session) Error!void {
        const state = stateOf(session);
        const allocator = session.allocator;
        fell(session);
        state.steps = self.steps;
        var index = state.groves.count();
        while (index > 0) {
            index -= 1;
            const grove = &state.groves.values()[index];
            if (self.has(grove.key())) continue;
            grove.deinit(allocator);
            state.groves.orderedRemoveAt(index);
        }
        var standing = self.standing.items;
        for (self.groves.items) |marked| {
            defer standing = standing[marked.squares..];
            try putOneBack(session, &marked, standing[0..marked.squares]);
        }
        inEntityOrder(state);
    }

    fn has(self: *const Marks, key: Key) bool {
        for (self.groves.items) |marked| if (std.meta.eql(marked.key, key)) return true;
        return false;
    }

    fn putOneBack(session: *Session, marked: *const Marked, standing: []const Standing) Error!void {
        const state = stateOf(session);
        const allocator = session.allocator;
        const slot = try state.groves.getOrPut(allocator, marked.key);
        const grove = slot.value_ptr;
        if (!slot.found_existing) grove.* = .{ .entity = marked.key.entity, .are_copies = marked.key.are_copies };
        // Its squares are of other rules, or of another map.
        if (grove.signature != marked.signature) grove.empty(allocator);
        grove.signature = marked.signature;
        grove.scale = marked.scale;
        grove.stretch = marked.stretch;
        grove.place = marked.place;
        grove.overhang = marked.overhang;
        grove.squares = marked.layout;
        // Some may have been made anew since.
        grove.outdated = true;
        try grove.blocks.ensureUnusedCapacity(allocator, @intCast(standing.len));
        for (standing) |square| {
            const block = grove.blocks.getOrPutAssumeCapacity(square.number);
            if (!block.found_existing) block.value_ptr.* = .{ .anchor = square.anchor, .used = state.steps, .stale = true };
            block.value_ptr.stands = true;
            block.value_ptr.stood = square.stood;
            block.value_ptr.stood_in = square.stood_in;
            block.value_ptr.needed = square.needed;
        }
        state.standing += standing.len;
    }
};

// ─── Making a square ───────────────────────────────────────────────────────

/// Make the squares `numbers`, each once and lowest first, as they are now: on the
/// pool, a partition a square. What stands is that from the next step on (`restand`).
fn make(session: *Session, grove: *Grove, numbers: []const u32) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    const source = Source.of(session, grove.key()) orelse return;
    if (source.signature() != grove.signature) return;
    if (state.forms == null) state.forms = physics.GrowthForms.init(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (!state.warned_forms) log.warn("what grows is not solid: its shapes were not made ({s})", .{@errorName(err)});
            state.warned_forms = true;
            return;
        },
    };
    // What Jolt refuses is not solid; everything else on the square is.
    switch (source) {
        .land => |*soil| for (soil.rules, soil.kinds[0..soil.rules.len]) |*rule, given| {
            const model = (given orelse continue).model orelse continue;
            if (try state.forms.?.hold(model)) tellRefused(rule.getMesh());
        },
        .copies => |*copies| if (try state.forms.?.hold(&copies.model.shape)) {
            tellRefused(if (session.world.getComponent(grove.entity, components.ModelScatter)) |set| set.getMesh() else "");
        },
    }
    if (source == .land and grove.strays == null) grove.strays = try gather(session, grove, &source.land);
    try grove.blocks.ensureUnusedCapacity(allocator, @intCast(numbers.len));
    const made = try allocator.alloc(Made, numbers.len);
    defer allocator.free(made);
    var work = Work{
        // The workers' own memory: the Session's is not for threads.
        .allocator = session.host_allocator,
        .registry = &session.procgen.registry,
        .forms = &state.forms.?,
        .source = &source,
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
        if (result.refused and !state.warned_square) {
            log.warn("some of what grows is not solid: physics takes no shape of all that stands on one square", .{});
            state.warned_square = true;
        }
        const slot = grove.blocks.getOrPutAssumeCapacity(number);
        const block = slot.value_ptr;
        if (!slot.found_existing) block.* = .{ .used = state.steps };
        block.stale = false;
        if (result.kept) continue;
        if (block.stands) grove.outdated = true;
        if (block.mesh) |mesh| mesh.release();
        block.mesh = result.mesh;
        block.bounds = result.bounds;
        block.anchor = result.anchor;
        block.digest = result.digest;
        state.made += 1;
    }
}

fn tellRefused(mesh: []const u8) void {
    log.warn("{s}: no copy of it is solid: physics takes no shape of it", .{mesh});
}

/// What a square comes to.
const Made = struct {
    mesh: ?physics.GroundMesh = null,
    bounds: growth.Bounds = .{},
    anchor: [3]f32 = .{ 0, 0, 0 },
    digest: u64 = 0,
    /// It is as it was.
    kept: bool = false,
    /// Jolt takes no shape of it, now or in the next step.
    refused: bool = false,
    /// Memory ran out, so it is tried again.
    failed: bool = false,
};

const Work = struct {
    allocator: Allocator,
    registry: *const planet.Registry,
    forms: *const physics.GrowthForms,
    source: *const Source,
    grove: *const Grove,
    numbers: []const u32,
    made: []Made,

    fn partition(self: *Work, _: u32, start: usize, end: usize) void {
        for (self.numbers[start..end], self.made[start..end]) |number, *out| out.* = self.squareAt(number) catch .{ .failed = true };
    }

    fn squareAt(self: *const Work, number: u32) Error!Made {
        var things: std.ArrayList(growth.Thing) = .empty;
        defer things.deinit(self.allocator);
        var bounds: growth.Bounds = .{};
        const anchor = switch (self.source.*) {
            .land => |*soil| try self.grownOn(soil, number, &things, &bounds),
            .copies => |*copies| try self.copiesOn(copies, number, &things, &bounds),
        };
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
        if (things.items.len > 0) out.mesh = self.forms.build(things.items) catch {
            out.refused = true;
            out.bounds = .{};
            return out;
        };
        return out;
    }

    /// What of a file stands on a square. Its body is in the middle of it, half the way up.
    fn copiesOn(self: *const Work, copies: *const Copies, number: u32, things: *std.ArrayList(growth.Thing), bounds: *growth.Bounds) Error![3]f32 {
        const layout = &self.grove.squares;
        if (!self.forms.has(&copies.model.shape)) return .{ 0, 0, 0 };
        const cell = copies.inSquare(number) orelse return .{ 0, 0, 0 };
        const low, const high = copies.file.grid.heightsOf(cell) orelse return .{ 0, 0, 0 };
        const middle = [3]f32{
            layout.corner[0] + (@as(f32, @floatFromInt(number % layout.across)) + 0.5) * layout.side,
            (low + high) * 0.5,
            layout.corner[1] + (@as(f32, @floatFromInt(number / layout.across)) + 0.5) * layout.side,
        };
        const anchor = [3]f32{ middle[0] * copies.stretch[0], middle[1] * copies.stretch[1], middle[2] * copies.stretch[2] };
        const kind: growth.Kind = .ofCopies(&copies.model.shape);
        const all = copies.file.grid.inCell(cell);
        try things.ensureUnusedCapacity(self.allocator, all.len);
        for (all) |*place| {
            if (places.isFar(place.position)) continue;
            if (kind.thingAt(place, copies.stretch, anchor, bounds)) |thing| things.appendAssumeCapacity(thing);
        }
        return anchor;
    }

    /// What the rules grow on a square: where its body stands.
    fn grownOn(self: *const Work, soil: *const Soil, number: u32, things: *std.ArrayList(growth.Thing), bounds: *growth.Bounds) Error![3]f32 {
        const column = number % self.grove.squares.across;
        const row = number / self.grove.squares.across;
        // Its body stands on the ground in the middle of it: the numbers of what
        // is on it stay small.
        const half = soil.ground.scale.size * 0.5;
        const x = (@as(f32, @floatFromInt(column)) + 0.5) * scatter.cell_size - half;
        const z = (@as(f32, @floatFromInt(row)) + 0.5) * scatter.cell_size - half;
        const anchor = [3]f32{ x * soil.stretch[0], (soil.ground.map.heightAt(soil.ground.scale, x, z) orelse 0) * soil.stretch[1], z * soil.stretch[2] };

        var placed: std.ArrayList(scatter.Placed) = .empty;
        defer placed.deinit(self.allocator);
        for (soil.rules, 0..) |*rule, index| {
            const kind = soil.kinds[index] orelse continue;
            if (kind.model) |model| if (!self.forms.has(model)) continue;
            placed.clearRetainingCapacity();
            if (soil.strays(index)) {
                const range = std.sort.equalRange(Stray, self.grove.strays.?, number, Stray.compare);
                for (self.grove.strays.?[range[0]..range[1]]) |stray| if (stray.rule == index) try placed.append(self.allocator, stray.placed);
            } else try scatter.place(self.allocator, soil.ground, rule, soil.maskOf(index), @intCast(index), column, row, &placed);
            try window_ground.keepRooted(self.allocator, self.registry, self.grove.entity, soil.ground.scale, &placed);
            try things.ensureUnusedCapacity(self.allocator, placed.items.len);
            for (placed.items) |*place| if (kind.thingAt(place, soil.stretch, anchor, bounds)) |thing| things.appendAssumeCapacity(thing);
        }
        return anchor;
    }
};

/// Every place of the rules that grow thinly, by the square it stands in.
fn gather(session: *Session, grove: *const Grove, soil: *const Soil) Error![]Stray {
    const allocator = session.allocator;
    var any = false;
    for (soil.kinds[0..soil.rules.len], 0..) |kind, index| any = any or (kind != null and soil.strays(index));
    if (!any) return try allocator.alloc(Stray, 0);
    const rows = try allocator.alloc(Row, grove.squares.across);
    defer allocator.free(rows);
    @memset(rows, .{});
    var work = Rows{ .allocator = session.host_allocator, .soil = soil, .across = grove.squares.across, .rows = rows };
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
fn bodyKey(key: Key, number: u32) u64 {
    var hasher: std.hash.Wyhash = .init(if (key.are_copies) 0x6209_0000_0000_0006 else 0x6209_0000_0000_0005);
    hasher.update(std.mem.asBytes(&key.entity));
    hasher.update(std.mem.asBytes(&number));
    return hasher.final();
}

test {
    _ = @import("solid_growth_ops_tests.zig");
}
