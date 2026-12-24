//! **Relevance** (interest management, docs/NETWORKING.md → "Who is told"):
//! which replicated entities a state-sync client has at all — not only how
//! soon it hears of them, which the priority accumulator decides.
//!
//! Four things can keep one from a client (`Kept`): it is **for others**
//! (`Replicated.audience`: a team, a party, its owner), it is **too far** from
//! the client's player (`Replicated.relevance`, or the project's own distance),
//! it is in a **room** that player does not see (`Room`, `rooms.zig`), or
//! **something solid hides it** (`Replicated.sight`, `sight.zig`). None of the
//! last three keeps back what is `Replicated.always` or stands nowhere: the
//! score, the round timer, what the whole match must know.
//!
//! A tree decides as one: the topmost `Replicated` ancestor's place, distance
//! and sight count for every replicated entity under it, so a player's parts
//! leave and come back together; the audience is each thing's own on top of
//! that, so a player's purse can be theirs alone. Nothing goes by a thing that
//! is there for its **parts** (`Audience.parts`: a ragdoll's root, which stays
//! where it began): each of them is judged by itself, and it is told to whoever
//! is told of one; when it is `always` as well, it is told to everyone, and its
//! parts are judged by themselves still (a film, `story_share.zig`). A client's
//! own things are always told to it, and one with no player yet has all that is
//! not for others.
//!
//! An entity leaves a client's relevance only past `leave_factor` × its
//! radius, so one standing at the edge does not leave and come back every
//! snapshot. What leaves goes on that client, and what comes back is told of
//! anew (`state_sync_host.zig` → `updateRelevance`, `roster.zig`).
//!
//! Decisions over the world, no I/O: the host asks them once a snapshot, after
//! it looked around (`sight_turns.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const physics_mod = @import("../physics/physics.zig");
const player_slot = @import("../components/player_slot.zig");
const team = @import("../components/team.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const rooms_mod = @import("rooms.zig");
const sight_mod = @import("sight.zig");
const sync = @import("state_sync.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const Rooms = rooms_mod.Rooms;
const PhysicsWorld = physics_mod.PhysicsWorld;

/// A relevant entity stays until it is this many times its radius away.
pub const leave_factor: f32 = 1.2;
/// Parents walked at most (a cycle in a stranger's scene ends here).
const max_depth: usize = 64;

/// The entity whose radius and position decide for `entity`: its topmost
/// `Replicated` ancestor that is not there for its parts, itself when it has
/// none.
pub fn rootOf(world: *const World, entity: Entity) Entity {
    var root = entity;
    var current = world.getParent(entity);
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) break;
        if (world.getComponent(at, components.Replicated)) |replicated| {
            if (replicated.audience != .parts) root = at;
        }
        current = world.getParent(at);
    }
    return root;
}

/// Whether `entity` is told of for its parts (`Audience.parts`), and its own
/// place says nothing.
pub fn isForParts(world: *const World, entity: Entity) bool {
    const replicated = world.getComponent(entity, components.Replicated) orelse return false;
    return replicated.audience == .parts;
}

/// Whether what is told of its parts says who is told of `entity` too: not of
/// what everybody has anyway.
fn goesByParts(world: *const World, entity: Entity) bool {
    const replicated = world.getComponent(entity, components.Replicated) orelse return false;
    return replicated.audience == .parts and !replicated.always;
}

/// **The told things under an entity**, of each branch the first: what is under
/// one of them goes with it.
pub const Parts = struct {
    world: *const World,
    /// The children still to come, of each level down to where it is.
    levels: [max_depth][]const Entity = undefined,
    depth: usize = 0,

    pub fn under(world: *const World, above: Entity) Parts {
        var self = Parts{ .world = world };
        self.enter(above);
        return self;
    }

    fn enter(self: *Parts, above: Entity) void {
        if (self.depth == max_depth) return;
        self.levels[self.depth] = self.world.getChildren(above) orelse return;
        self.depth += 1;
    }

    pub fn next(self: *Parts) ?Entity {
        while (self.depth > 0) {
            const level = &self.levels[self.depth - 1];
            if (level.len == 0) {
                self.depth -= 1;
                continue;
            }
            const child = level.*[0];
            level.* = level.*[1..];
            if (self.world.getComponent(child, components.Replicated) != null and !isForParts(self.world, child)) return child;
            self.enter(child);
        }
        return null;
    }
};

/// The `Replicated` thing `entity` is under, the nearest one: a client is told
/// of that first.
pub fn holderOf(world: *const World, entity: Entity) ?Entity {
    var current = world.getParent(entity);
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) return null;
        if (world.getComponent(at, components.Replicated) != null) return at;
        current = world.getParent(at);
    }
    return null;
}

/// How many parents `entity` has (spawns go parents first, leaves deepest
/// first).
pub fn depthOf(world: *const World, entity: Entity) u32 {
    var depth: u32 = 0;
    var current = world.getParent(entity);
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) break;
        current = world.getParent(at);
    }
    return depth;
}

/// The radius that decides for `root`, its own or else `everywhere_else`, the
/// project's (0: none); null when no distance keeps it back.
pub fn radiusOf(world: *const World, root: Entity, everywhere_else: f32) ?f32 {
    const replicated = world.getComponent(root, components.Replicated) orelse return null;
    if (replicated.always or world.getComponent(root, components.Transform) == null) return null;
    const radius = if (replicated.relevance > 0) replicated.relevance else everywhere_else;
    return if (radius > 0) radius else null;
}

/// The mass-weighted centre of some things.
const Centre = struct {
    sum: [3]f32 = .{ 0, 0, 0 },
    weight: f32 = 0,

    fn add(self: *Centre, world: *const World, entity: Entity) void {
        const mass: f32 = if (world.getComponent(entity, components.RigidBody)) |body| @max(body.mass, 0.001) else 1;
        const position: [4]f32 = world_matrices.positionOf(world, entity);
        for (&self.sum, position[0..3]) |*lane, value| lane.* += value * mass;
        self.weight += mass;
    }

    fn place(self: *const Centre) ?[3]f32 {
        if (!(self.weight > 0)) return null;
        return .{ self.sum[0] / self.weight, self.sum[1] / self.weight, self.sum[2] / self.weight };
    }
};

/// Where the client playing `slot` is: the mass-weighted centre of the
/// replicated entities in its slot, or null when it has none.
pub fn anchorOf(world: *const World, slot: u8) ?[3]f32 {
    if (slot == 0) return null;
    var centre = Centre{};
    for (world.entitiesWith(components.Replicated)) |entity| {
        if (sync.ownerSlot(world, entity) != slot or isForParts(world, entity)) continue;
        centre.add(world, entity);
    }
    return centre.place();
}

/// Where the client playing `slot` looks from: its player, wherever else a
/// thing of its own stands.
pub fn placeOf(world: *const World, player: ?Entity, slot: u8) ?[3]f32 {
    const entity = player orelse return anchorOf(world, slot);
    if (world.getComponent(entity, components.Transform) == null) return anchorOf(world, slot);
    return whereIs(world, entity);
}

/// **Where a thing or a player is**: where it stands, and of one that only holds
/// its parts together, a ragdoll's root, the centre of those. That is one told
/// of for its parts, or, when nobody is told of it, one with no body that has
/// told things under it.
pub fn whereIs(world: *const World, entity: Entity) [3]f32 {
    if (isForParts(world, entity) or isBare(world, entity)) {
        var centre = Centre{};
        var parts = Parts.under(world, entity);
        while (parts.next()) |part| centre.add(world, part);
        if (centre.place()) |place| return place;
    }
    const position: [4]f32 = world_matrices.positionOf(world, entity);
    return position[0..3].*;
}

fn isBare(world: *const World, entity: Entity) bool {
    inline for (.{ components.Replicated, components.RigidBody, components.CharacterBody }) |Component| {
        if (world.getComponent(entity, Component) != null) return false;
    }
    return true;
}

/// The distance from `anchor` to `root`, metres; to the nearest of its parts
/// when it is told of for those.
pub fn distanceTo(world: *const World, root: Entity, anchor: [3]f32) f32 {
    if (!isForParts(world, root)) return wayTo(world, root, anchor);
    var nearest: ?f32 = null;
    var parts = Parts.under(world, root);
    while (parts.next()) |part| {
        const way = wayTo(world, part, anchor);
        nearest = @min(nearest orelse way, way);
    }
    return nearest orelse wayTo(world, root, anchor);
}

fn wayTo(world: *const World, entity: Entity, anchor: [3]f32) f32 {
    const position: [4]f32 = world_matrices.positionOf(world, entity);
    var squared: f32 = 0;
    for (anchor, position[0..3]) |value, here| {
        const delta = here - value;
        squared += delta * delta;
    }
    return @sqrt(squared);
}

/// What keeps a thing from a client.
pub const Kept = enum {
    /// It is for others: a team, a party, its owner.
    audience,
    /// It is too far from the client's player.
    distance,
    /// It is in a room that player does not see.
    room,
    /// Something solid stands between the two.
    sight,
    /// Nobody looked yet whether something does.
    unasked,

    /// In words, for `who_is_told`.
    pub fn words(self: Kept) []const u8 {
        return switch (self) {
            .audience => "for others",
            .distance => "too far away",
            .room => "in a room they do not see",
            .sight => "hidden behind something solid",
            .unasked => "nobody looked",
        };
    }
};

/// What one snapshot's decisions share.
pub const Scene = struct {
    allocator: std.mem.Allocator,
    world: *const World,
    /// For what may stand between two; null: nothing does.
    physics: ?*PhysicsWorld = null,
    rooms: *const Rooms = &.{},
    /// The project's own distance and sight (`project.json` → `net`).
    radius: f32 = 0,
    sight: bool = false,
    tick: u64 = 0,

    pub fn space(self: *const Scene) sight_mod.Space {
        return .{ .world = self.world, .physics = self.physics };
    }
};

/// One client, as the host decides what it is told: looked at once a snapshot
/// (`look`), and what it saw kept for the next.
pub const Viewer = struct {
    slot: u8,
    /// Its player, and where that is: what it sees and hears goes by that.
    player: ?Entity = null,
    place: ?[3]f32 = null,
    /// The middle of all that is its own (`anchorOf`): a `relevance` goes by
    /// that.
    anchor: ?[3]f32 = null,
    /// The rooms it stands in or beside, and those seen from there.
    standing: rooms_mod.Set = .empty,
    seen: rooms_mod.Set = .empty,
    /// How long ahead what is told now is needed, seconds (`sight.leadFor`).
    lead: f32 = sight_mod.leadFor(0),
    /// Looked for when something asks what they see.
    eyes: ?sight_mod.Eyes = null,
    sight: sight_mod.Sight = .{},

    pub fn deinit(self: *Viewer, allocator: std.mem.Allocator) void {
        self.sight.deinit(allocator);
    }

    pub fn look(self: *Viewer, scene: *const Scene) void {
        self.player = player_slot.playerOf(scene.world, self.slot);
        self.anchor = anchorOf(scene.world, self.slot);
        self.place = placeOf(scene.world, self.player, self.slot);
        self.eyes = null;
        const at = self.place orelse return;
        const view = scene.rooms.from(math.vec3(at[0], at[1], at[2]), &self.standing);
        self.standing = view.standing;
        self.seen = view.seen;
    }

    /// Where their rays come from.
    pub fn eyesIn(self: *Viewer, scene: *const Scene, player: Entity) *const sight_mod.Eyes {
        if (self.eyes == null) self.eyes = .of(scene.space(), player, self.lead);
        return &self.eyes.?;
    }
};

/// What decides about a thing and a client.
pub const Question = union(enum) {
    told,
    kept: Kept,
    /// Whether the player `by` sees `thing`, the topmost of its tree.
    sees: struct { by: Entity, thing: Entity },
};

/// **What keeps `entity` from the client `viewer`**, or what is left to ask.
/// `was_in`: it has its tree now, and leaves it a little later than it would
/// come to it. Of one told of for its parts: what says most of any of them.
pub fn question(scene: *const Scene, viewer: *const Viewer, entity: Entity, was_in: bool) Question {
    if (!goesByParts(scene.world, entity)) return questionOf(scene, viewer, entity, was_in);
    var found: ?Question = null;
    var parts = Parts.under(scene.world, entity);
    while (parts.next()) |part| {
        const asked = questionOf(scene, viewer, part, was_in);
        if (asked == .told) return .told;
        if (found == null or asked == .sees) found = asked;
    }
    return found orelse questionOf(scene, viewer, entity, was_in);
}

fn questionOf(scene: *const Scene, viewer: *const Viewer, entity: Entity, was_in: bool) Question {
    const world = scene.world;
    if (viewer.slot != 0 and sync.ownerSlot(world, entity) == viewer.slot) return .told;
    if (!isMeantFor(world, viewer.player, entity)) return .{ .kept = .audience };
    const root = rootOf(world, entity);
    const replicated = world.getComponent(root, components.Replicated) orelse return .told;
    // Of its parts none is left: who had it keeps it.
    if (replicated.audience == .parts) return if (was_in or replicated.always) .told else .{ .kept = .audience };
    if (replicated.always or world.getComponent(root, components.Transform) == null) return .told;
    const at = viewer.anchor orelse return .told;
    if (radiusOf(world, root, scene.radius)) |radius| {
        const limit = if (was_in) radius * leave_factor else radius;
        if (!(distanceTo(world, root, at) <= limit)) return .{ .kept = .distance };
    }
    if (!scene.rooms.tells(&viewer.seen, world_matrices.positionOf(world, root), was_in)) return .{ .kept = .room };
    if (!replicated.sight and !scene.sight) return .told;
    const player = viewer.player orelse return .told;
    // What rides on one's own is before one's eyes, and a team mate is where
    // one's own side knows them to be.
    if (viewer.slot != 0 and sync.ownerSlot(world, root) == viewer.slot) return .told;
    if (team.sameTeam(world, player, root)) return .told;
    return .{ .sees = .{ .by = player, .thing = root } };
}

/// The answer to it, or null: the client is told of `entity`. Of what a player
/// sees it says what the host's rays found up to now (`sight_turns.zig`).
pub fn decide(scene: *const Scene, viewer: *const Viewer, entity: Entity, was_in: bool) ?Kept {
    if (!goesByParts(scene.world, entity)) return decideOf(scene, viewer, entity, was_in);
    var found: ?Kept = null;
    var parts = Parts.under(scene.world, entity);
    while (parts.next()) |part| {
        const kept = decideOf(scene, viewer, part, was_in) orelse return null;
        if (found == null or kept == .unasked) found = kept;
    }
    return found orelse decideOf(scene, viewer, entity, was_in);
}

fn decideOf(scene: *const Scene, viewer: *const Viewer, entity: Entity, was_in: bool) ?Kept {
    return switch (questionOf(scene, viewer, entity, was_in)) {
        .told => null,
        .kept => |kept| kept,
        .sees => |asked| if (scene.physics == null) null else keptBy(viewer.sight.answer(asked.thing, scene.tick)),
    };
}

/// The same for who cannot wait for a turn: it looks now, as far as `rays` go.
pub fn decideNow(scene: *const Scene, viewer: *Viewer, entity: Entity, was_in: bool, rays: *u32) error{OutOfMemory}!?Kept {
    if (!goesByParts(scene.world, entity)) return decideNowOf(scene, viewer, entity, was_in, rays);
    var found: ?Kept = null;
    var parts = Parts.under(scene.world, entity);
    while (parts.next()) |part| {
        const kept = try decideNowOf(scene, viewer, part, was_in, rays) orelse return null;
        if (found == null or kept == .unasked) found = kept;
    }
    return found orelse try decideNowOf(scene, viewer, entity, was_in, rays);
}

fn decideNowOf(scene: *const Scene, viewer: *Viewer, entity: Entity, was_in: bool, rays: *u32) error{OutOfMemory}!?Kept {
    return switch (questionOf(scene, viewer, entity, was_in)) {
        .told => null,
        .kept => |kept| kept,
        .sees => |asked| if (scene.physics == null) null else keptBy(try viewer.sight.askNow(scene.allocator, scene.space(), viewer.eyesIn(scene, asked.by), asked.thing, scene.tick, rays)),
    };
}

fn keptBy(answer: sight_mod.Answer) ?Kept {
    return switch (answer) {
        .seen => null,
        .hidden => .sight,
        .unasked => .unasked,
    };
}

/// Whether a thing is for the one whose player is `player` (not their own: that
/// always is), as it and everything it is under say.
pub fn isMeantFor(world: *const World, player: ?Entity, entity: Entity) bool {
    var current: ?Entity = entity;
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) return true;
        if (world.getComponent(at, components.Replicated)) |replicated| {
            const meant = switch (replicated.audience) {
                .everyone => true,
                .team => if (player) |mine| team.sameTeam(world, mine, at) else false,
                .party => if (player) |mine| team.sameParty(world, mine, at) else false,
                .owner => false,
                // Each of them says for itself.
                .parts => true,
            };
            if (!meant) return false;
        }
        current = world.getParent(at);
    }
    return true;
}

test {
    _ = @import("parts_tests.zig");
    _ = @import("relevance_tests.zig");
    _ = @import("share_tests.zig");
    _ = @import("who_is_told_tests.zig");
}
