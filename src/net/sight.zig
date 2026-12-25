//! **Line of sight, as the host asks it** (docs/NETWORKING.md → "Who is
//! told"): whether a client's player could see a thing, for what is told only
//! then (`Replicated.sight`, `net.sight`).
//!
//! From the player's eyes go rays to the thing's middle, its top and its two
//! sides, and to where it will be in a moment, until one is free. A message
//! takes a while, and what is round the corner must be there when they are: so
//! the same goes from where the player will be, the way they run, by the time
//! what is told now reaches their screen (`leadFor`, their own ping), and one
//! ray from a step to each side, for one who stands still and leans out. A ray
//! ends at a **wall**: a solid body that no force moves (static, or moved by
//! the game, so a shut door too) with something to see on it. Glass and a wall
//! only bodies feel hide nothing.
//!
//! A pair is asked again ten times a second, and a thing seen stays for
//! `linger` after it was seen last: with a post between the two it does not
//! come and go. The rays of a snapshot are for all the players, so a pair may
//! have to wait and take several turns (`sight_turns.zig`): it is hidden once
//! every way to look was tried and none was free, and until then nobody knows.
//! Only the host asks, and no answer reaches its world.
const std = @import("std");
const components = @import("../components/mod.zig");
const footprint = @import("../scene/footprint.zig");
const math = @import("../math/vec.zig");
const physics_mod = @import("../physics/physics.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const sync = @import("state_sync.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const World = @import("../ecs/world.zig").World;

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const PhysicsWorld = physics_mod.PhysicsWorld;
const Vec = math.Vec;

/// Ticks between two askings about one thing.
pub const ask_every: u64 = 6;
/// Ticks a thing stays after it was seen last.
pub const linger: u64 = 45;
/// Closer than this a player has a thing whatever stands between, metres.
pub const near: f32 = 3;
/// How far ahead the two are looked for at most, metres, and how far a step to
/// the side is in a second.
const max_lead: f32 = 5;
const side_speed: f32 = 4.5;
/// Panes of glass one ray goes through.
const max_panes: usize = 4;
/// Bodies of the two themselves that a ray passes.
const max_own: usize = 24;
/// Entities looked at for what a wall looks like, or for the bodies of a thing.
const max_tree: usize = 64;

/// The most rays one pair takes, with no glass in the way.
pub const max_rays: u32 = 2 * points_of_a_thing + 4;
const points_of_a_thing = 5;
/// The most rays of one turn: the way that was free the last time, the middle
/// of the thing from where the player stands, and some of the others.
pub const rays_a_turn: u32 = 5;

/// How long ahead what is told now is needed by a player whose messages take
/// `rtt_ms` there and back, seconds: they are ahead of the host by half of it,
/// the answer takes the other half, and it is asked and sent only so often.
pub fn leadFor(rtt_ms: f32) f32 {
    return std.math.clamp(rtt_ms / 1000 + 0.2, 0.3, 0.8);
}

/// What the rays go through: a world, and its bodies (none: nothing is hidden).
pub const Space = struct {
    world: *const World,
    physics: ?*PhysicsWorld,
};

/// Whom a ray comes from: one player, once a snapshot.
pub const Eyes = struct {
    /// Now and in a moment, then a step to each side of now.
    places: [6]Vec = undefined,
    count: usize = 0,
    /// Of those, how many look at all of a thing; the others at its middle.
    whole: usize = 0,
    lead: f32 = 0.3,
    /// Their own bodies.
    own: [max_own / 2]Entity = undefined,
    own_count: usize = 0,

    /// `lead`: how long ahead they are looked for (`leadFor`).
    pub fn of(space: Space, player: Entity, lead: f32) Eyes {
        const world = space.world;
        var self = Eyes{ .lead = lead };
        // Their own body, not what they carry about.
        const own: ?Size = if (solidOf(space, player)) |body| body.size() else Size.of(space, player);
        const size = own orelse Size.unknown(world, player);
        const here = size.middle + math.vec3(0, size.up * 0.8, 0);
        self.own_count = bodiesOf(world, player, &self.own);
        self.places[0] = here;
        self.count = 1;
        const ahead = leadOf(space, player, lead);
        if (math.length3(ahead)[0] >= 0.1) self.stepTo(space, here + ahead);
        self.whole = self.count;
        const step = side_speed * lead;
        const across = if (isFlat(space)) math.vec3(0, step, 0) else math.vec3(0, 0, step);
        const along = math.vec3(step, 0, 0);
        for ([_]Vec{ along, -along, across, -across }) |side| self.stepTo(space, here + side);
        return self;
    }

    /// Not through the wall they stand at.
    fn stepTo(self: *Eyes, space: Space, place: Vec) void {
        var rays: u32 = max_rays;
        if (!isClear(space, self.places[0], place, self.own[0..self.own_count], &rays)) return;
        self.places[self.count] = place;
        self.count += 1;
    }

    /// How many ways there are to look at a thing.
    fn ways(self: *const Eyes) u8 {
        return @intCast(self.whole * points_of_a_thing + self.count - self.whole);
    }

    /// The `index`th of them: from which place, at which point of it. The first
    /// is from where they stand at its middle.
    fn way(self: *const Eyes, index: u8) struct { Vec, u8 } {
        const all = self.whole * points_of_a_thing;
        if (index < all) return .{ self.places[index / points_of_a_thing], index % points_of_a_thing };
        return .{ self.places[self.whole + index - all], 0 };
    }

    /// Whether a thing is too near to be hidden from them.
    pub fn isNear(self: *const Eyes, size: *const Size) bool {
        return math.length3(size.middle - self.places[0])[0] <= near + @max(size.up, size.side);
    }
};

/// What is known of one player and one thing.
pub const Look = struct {
    /// The thing's birth: the next one on its id was never looked at.
    born: u64,
    /// The tick it was asked last.
    asked: i64,
    /// When it was seen last, and the way that was free then: the first one
    /// tried the next time.
    seen: ?u64 = null,
    free: u8 = 0,
    /// The way the others go on with, and how many of them were tried since one
    /// was free.
    next: u8 = 1,
    tried: u8 = 0,
    /// All of them were, and none was.
    hidden: bool = false,

    /// Seen now, whatever way.
    pub fn saw(self: *Look, tick: u64) void {
        self.seen = tick;
        self.tried = 0;
        self.hidden = false;
    }

    /// Whether it is time to ask again.
    pub fn isDue(self: *const Look, tick: u64) bool {
        return self.waited(tick) >= ask_every;
    }

    /// Ticks since it was asked.
    pub fn waited(self: *const Look, tick: u64) i64 {
        return @as(i64, @intCast(tick)) - self.asked;
    }
};

pub const Answer = enum {
    /// They see it, or did a moment ago.
    seen,
    /// No way to look at it is free.
    hidden,
    /// Not every way was tried yet.
    unasked,
};

/// What one client's player sees and saw.
pub const Sight = struct {
    looks: std.AutoHashMapUnmanaged(Entity, Look) = .empty,

    pub fn deinit(self: *Sight, allocator: Allocator) void {
        self.looks.deinit(allocator);
    }

    /// A thing that is gone.
    pub fn forget(self: *Sight, thing: Entity) void {
        _ = self.looks.remove(thing);
    }

    /// What is known of `thing`; `ahead`: how long a new one waited already.
    pub fn of(self: *Sight, allocator: Allocator, world: *const World, thing: Entity, tick: u64, ahead: i64) error{OutOfMemory}!*Look {
        const born = world.entity_table.birth(thing);
        const found = try self.looks.getOrPut(allocator, thing);
        if (!found.found_existing or found.value_ptr.born != born) found.value_ptr.* = .{ .born = born, .asked = @as(i64, @intCast(tick)) - ahead };
        return found.value_ptr;
    }

    /// Whether they see `thing`, as far as it was asked.
    pub fn answer(self: *const Sight, thing: Entity, tick: u64) Answer {
        const known = self.looks.getPtr(thing) orelse return .unasked;
        if (known.seen) |seen| {
            if (tick -| seen <= linger) return .seen;
        }
        return if (known.hidden) .hidden else .unasked;
    }

    /// The same, asked now with as many of `rays` as it takes.
    pub fn askNow(self: *Sight, allocator: Allocator, space: Space, eyes: *const Eyes, thing: Entity, tick: u64, rays: *u32) error{OutOfMemory}!Answer {
        const known = try self.of(allocator, space.world, thing, tick, ask_every);
        if (!known.isDue(tick)) return self.answer(thing, tick);
        known.asked = @intCast(tick);
        const size = Size.of(space, thing);
        if (if (size) |*told| eyes.isNear(told) else true) {
            known.saw(tick);
            return .seen;
        }
        var first = true;
        while (rays.* > 0) : (first = false) {
            if (turn(space, eyes, thing, &size.?, known, first, tick, rays)) break;
        }
        return self.answer(thing, tick);
    }
};

/// **One turn at one pair**: up to `rays_a_turn` rays, `first` of this
/// snapshot's. True when it is settled: one is free, or every way was tried.
pub fn turn(space: Space, eyes: *const Eyes, thing: Entity, size: *const Size, known: *Look, first: bool, tick: u64, rays: *u32) bool {
    var skip: [max_own]Entity = undefined;
    @memcpy(skip[0..eyes.own_count], eyes.own[0..eyes.own_count]);
    const skipped = eyes.own_count + bodiesOf(space.world, thing, skip[eyes.own_count..]);
    const looking = Looking{ .space = space, .eyes = eyes, .size = size, .ahead = leadOf(space, thing, eyes.lead), .skip = skip[0..skipped], .rays = rays };
    const count = eyes.ways();
    var cast: u32 = 0;
    if (first) {
        // Where it was seen last, and in plain view: those every time.
        const last = if (known.seen != null and known.free < count) known.free else 0;
        for ([_]u8{ last, 0 }, 0..) |way, index| {
            if (index == 1 and last == 0) break;
            cast += 1;
            if (!(looking.isFree(way) orelse false)) continue;
            known.free = way;
            known.saw(tick);
            return true;
        }
    }
    while (known.tried + 1 < count) {
        if (cast >= rays_a_turn) return false;
        const way = 1 + (known.next -| 1) % (count - 1);
        known.next = way + 1;
        known.tried += 1;
        const free = looking.isFree(way) orelse continue;
        cast += 1;
        if (!free) continue;
        known.free = way;
        known.saw(tick);
        return true;
    }
    known.tried = 0;
    known.hidden = true;
    return true;
}

const Looking = struct {
    space: Space,
    eyes: *const Eyes,
    size: *const Size,
    ahead: Vec,
    skip: []const Entity,
    rays: *u32,

    /// Whether the `index`th way is free; null when there is no such one now.
    fn isFree(self: *const Looking, index: u8) ?bool {
        const from, const at = self.eyes.way(index);
        const point = self.size.point(from, at, self.ahead, isFlat(self.space)) orelse return null;
        return isClear(self.space, from, point, self.skip, self.rays);
    }
};

fn isFlat(space: Space) bool {
    const simulation = space.physics orelse return false;
    return simulation.backend == .two_d;
}

/// How big a thing is.
pub const Size = struct {
    middle: Vec,
    /// From the middle to its top, and to its side.
    up: f32,
    side: f32,

    /// **What its bodies say**, all of its tree as physics has them; of one with
    /// none, what a primitive or a picture says. Null when nothing does: a model
    /// from a file, or ground, with no body. Nobody can say what hides that.
    pub fn of(space: Space, entity: Entity) ?Size {
        var buffer: [max_tree]Entity = undefined;
        const tree = treeOf(space.world, entity, &buffer);
        if (tree.len == buffer.len) return null;
        var solid: Bounds = .{};
        for (tree) |one| solid.add(solidOf(space, one) orelse continue);
        if (solid.size()) |size| return size;
        var drawn: Bounds = .{};
        for (tree) |one| {
            switch (drawnOf(space.world, one)) {
                .nothing => {},
                .unknown => return null,
                .box => |box| drawn.add(box),
            }
        }
        return drawn.size() orelse unknown(space.world, entity);
    }

    /// Half a metre round its place: what is not to be seen, and what somebody
    /// draws who has to draw something.
    pub fn unknown(world: *const World, entity: Entity) Size {
        return .{ .middle = world_matrices.positionOf(world, entity), .up = 0.5, .side = 0.5 };
    }

    /// The `index`th place a ray goes to: the middle, the top, the two sides as
    /// seen from `eye`, the middle in a moment (none for one that stands still).
    fn point(self: *const Size, eye: Vec, index: u8, ahead: Vec, flat: bool) ?Vec {
        switch (index) {
            0 => return self.middle,
            1 => return self.middle + math.vec3(0, self.up * 0.9, 0),
            2, 3 => {
                const way = self.middle - eye;
                const across = if (flat) math.vec3(-way[1], way[0], 0) else math.vec3(-way[2], 0, way[0]);
                const length = math.length3(across)[0];
                if (length < 1e-3) return null;
                const reach = self.side * 0.9 / length * @as(f32, if (index == 2) 1 else -1);
                return self.middle + across * math.splat3(reach);
            },
            else => return if (math.length3(ahead)[0] < 0.1) null else self.middle + ahead,
        }
    }
};

/// A box in the world that grows.
const Bounds = struct {
    low: Vec = math.splat3(std.math.inf(f32)),
    high: Vec = math.splat3(-std.math.inf(f32)),

    /// The box round one of half extents `half` that is turned.
    fn around(middle: Vec, rotation: Vec, half: Vec) Bounds {
        const reach = @abs(math.rotate(rotation, math.vec3(half[0], 0, 0))) +
            @abs(math.rotate(rotation, math.vec3(0, half[1], 0))) +
            @abs(math.rotate(rotation, math.vec3(0, 0, half[2])));
        return .{ .low = middle - reach, .high = middle + reach };
    }

    fn add(self: *Bounds, other: Bounds) void {
        self.low = @min(self.low, other.low);
        self.high = @max(self.high, other.high);
    }

    fn size(self: *const Bounds) ?Size {
        if (!(self.low[0] <= self.high[0])) return null;
        const half = (self.high - self.low) * math.splat3(0.5);
        return .{ .middle = self.low + half, .up = half[1], .side = @max(half[0], half[2]) };
    }
};

/// The solid part of one entity: its character, its body, or while it has none
/// what its collider says.
fn solidOf(space: Space, entity: Entity) ?Bounds {
    const world = space.world;
    if (world.getComponent(entity, components.CharacterBody)) |body| {
        // One that lies is as big as its body, which the model under it has.
        if (components.ragdoll_mod.lies(world, entity)) return null;
        return .around(world_matrices.positionOf(world, entity), math.qidentity, math.vec3(body.radius, body.height / 2, body.radius));
    }
    if (space.physics) |simulation| {
        if (simulation.bodyBox(entity)) |box| return .{ .low = math.vec3(box.min[0], box.min[1], box.min[2]), .high = math.vec3(box.max[0], box.max[1], box.max[2]) };
    }
    const collider = world.getComponent(entity, components.Collider) orelse return null;
    const radius = collider.radius;
    const half = switch (collider.shape) {
        .box => collider.size,
        .sphere => math.splat3(radius),
        .capsule => math.vec3(radius, collider.height / 2, radius),
        .plane, .mesh, .convex => return null,
    };
    const place = world_matrices.transformOf(world, entity);
    const scale = if (collider.scaled) @abs(place.scale) else math.splat3(1);
    return .around(place.position + math.rotate(place.rotation, collider.offset * scale), place.rotation, half * scale);
}

/// What is to be seen of one entity.
fn drawnOf(world: *const World, entity: Entity) union(enum) { nothing, unknown, box: Bounds } {
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        if (!renderer.visible or renderer.mesh_len == 0) return .nothing;
        const half = footprint.primitiveHalfExtent(renderer.getMesh()) orelse return .unknown;
        const place = world_matrices.transformOf(world, entity);
        return .{ .box = .around(place.position, place.rotation, half * @abs(place.scale)) };
    }
    if (world.getComponent(entity, components.Sprite)) |sprite| {
        const place = world_matrices.transformOf(world, entity);
        const off = (math.vec3(0.5, 0.5, 0) - math.vec3(sprite.pivot[0], sprite.pivot[1], 0)) * sprite.size * place.scale;
        const half = math.vec3(sprite.size[0] / 2, sprite.size[1] / 2, 0);
        return .{ .box = .around(place.position + math.rotate(place.rotation, off), place.rotation, @abs(half * place.scale)) };
    }
    inline for (.{ components.Cloth, components.Crowd } ++ grounds) |Drawn| {
        if (world.getComponent(entity, Drawn) != null) return .unknown;
    }
    return .nothing;
}

/// How far a body gets in `seconds`.
fn leadOf(space: Space, entity: Entity, seconds: f32) Vec {
    const simulation = space.physics orelse return math.vec3_zero;
    const velocity = sync.wireVelocity(simulation, entity) orelse return math.vec3_zero;
    const ahead = math.vec3(velocity[0], velocity[1], velocity[2]) * math.vec3(seconds, seconds, seconds);
    const length = math.length3(ahead)[0];
    if (!(length > 0)) return math.vec3_zero;
    const kept = @min(length, max_lead) / length;
    return ahead * math.vec3(kept, kept, kept);
}

/// The bodies of a thing, itself first: how many, into `out`.
fn bodiesOf(world: *const World, thing: Entity, out: []Entity) usize {
    var tree: [max_tree]Entity = undefined;
    var kept: usize = 0;
    for (treeOf(world, thing, &tree)) |entity| {
        if (kept == out.len) break;
        if (world.getComponent(entity, components.Collider) == null) continue;
        out[kept] = entity;
        kept += 1;
    }
    return kept;
}

fn treeOf(world: *const World, root: Entity, buffer: *[max_tree]Entity) []const Entity {
    buffer[0] = root;
    var count: usize = 1;
    var index: usize = 0;
    while (index < count) : (index += 1) {
        for (world.getChildren(buffer[index]) orelse continue) |child| {
            if (count == buffer.len) return buffer;
            buffer[count] = child;
            count += 1;
        }
    }
    return buffer[0..count];
}

/// Whether no wall stands between the two places.
pub fn isClear(space: Space, from: Vec, to: Vec, skip: []const Entity, rays: *u32) bool {
    const simulation = space.physics orelse return true;
    const way = to - from;
    const length = math.length3(way)[0];
    if (!(length > 0.05)) return true;
    var ignored: [max_own + max_panes]Entity = undefined;
    const own = @min(skip.len, max_own);
    @memcpy(ignored[0..own], skip[0..own]);
    for (own..own + max_panes) |count| {
        rays.* -|= 1;
        const hit = simulation.raycastFiltered(from, way, length, .{ .ignore = ignored[0..count], .walls_only = true }) orelse return true;
        if (hides(space.world, hit.entity)) return false;
        ignored[count] = hit.entity;
    }
    return true;
}

/// Whether a wall is one to the eye: there is something to see of it, on it or
/// on what is under or above it, that cannot be looked through.
pub fn hides(world: *const World, wall: Entity) bool {
    if (looksOf(world, wall)) |solid| return solid;
    var tree: [max_tree]Entity = undefined;
    for (treeOf(world, wall, &tree)[1..]) |entity| {
        if (looksOf(world, entity) orelse false) return true;
    }
    var above = world.getParent(wall);
    for (0..4) |_| {
        const entity = above orelse return false;
        if (looksOf(world, entity)) |solid| return solid;
        above = world.getParent(entity);
    }
    return false;
}

/// What a whole level can be made of.
const grounds = .{ components.Tilemap, components.Terrain, components.TerrainVolume, components.Planet };

/// Null for one with no look of its own.
fn looksOf(world: *const World, entity: Entity) ?bool {
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        if (!renderer.visible) return false;
        const material = world.getComponent(entity, components.MaterialComponent) orelse return true;
        return !material.isTranslucent();
    }
    inline for (.{components.Sprite} ++ grounds) |Drawn| {
        if (world.getComponent(entity, Drawn) != null) return true;
    }
    return null;
}

test {
    _ = @import("sight_tests.zig");
}
