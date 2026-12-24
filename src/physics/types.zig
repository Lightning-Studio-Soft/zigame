//! The vocabulary both physics engines speak.
//!
//! `jolt_world.zig` and `box2d_world.zig` produce the same events and the same
//! ray hits, so a listener — the script bus, a test, the future inspector —
//! never learns which engine ran. Keeping the types here rather than in one of
//! the two worlds means neither has to import the other.
const std = @import("std");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Question = @import("ground_question.zig").Question;
const Transform = @import("../math/transform.zig").Transform;
const log = @import("../util/log.zig").scoped(.physics);

/// The farthest out a body is put, in metres on each axis. Jolt takes no box past 1e15 m
/// (`cLargeFloat`: an assert, gone from a release, where its sums overflow instead). Out there a
/// body meets nothing either way.
pub const farthest: f32 = 1.0e14;

/// `position`, no farther out than `farthest`.
pub fn withinReach(position: math.Vec) math.Vec {
    const edge: math.Vec = @splat(farthest);
    return @max(@min(position, edge), -edge);
}

/// Where an engine may put the body of an entity that stands at `transform`. Null while a lane of
/// its place or its rotation is no number (a NaN, an infinity), which both engines call a mistake.
/// Such a rotation shows in the scale: `hierarchy.decompose` turns it upright and leaves the scale none.
pub fn bodyPlace(transform: Transform) ?Transform {
    inline for (0..3) |axis| if (!std.math.isFinite(transform.position[axis])) return null;
    inline for (0..3) |axis| if (!std.math.isFinite(transform.scale[axis])) return null;
    inline for (0..4) |lane| if (!std.math.isFinite(transform.rotation[lane])) return null;
    var place = transform;
    place.position = withinReach(transform.position);
    return place;
}

/// What an engine says, once a play, of a `Transform` that is no place (`bodyPlace`).
pub fn warnNoPlace(entity: Entity) void {
    log.warn("entity {d}: its Transform holds a NaN or an infinity, which is no place: a body it has stays where it is, and a new one waits (docs/PHYSICS.md -> \"Hostile numbers\")", .{entity});
}

/// Which simulation a project runs (`"physics"` in `project.json`).
pub const Engine = enum {
    /// Jolt, three dimensions. The default.
    three_d,
    /// Box2D, the XY plane. Chosen with `"physics": "2d"`.
    two_d,

    /// Parse the manifest spelling; null when the string names neither engine.
    pub fn parse(text: []const u8) ?Engine {
        if (std.mem.eql(u8, text, "3d")) return .three_d;
        if (std.mem.eql(u8, text, "2d")) return .two_d;
        return null;
    }
};

/// One collision between two entities, drained by the caller each frame.
/// `began` is true for a new contact and false when one ends; an ended contact
/// carries no `point` or `normal` (the contact no longer exists), so both are
/// zero there.
pub const CollisionEvent = struct {
    a: Entity,
    b: Entity,
    began: bool,
    point: math.Vec = math.vec3_zero,
    normal: math.Vec = math.vec3_zero,
    /// **How hard they met**, newton-seconds: the normal impulse of the hit
    /// (docs/PHYSICS.md). In 2D it is Box2D's own accumulated
    /// normal impulse for the contact; in 3D, where the contact is reported
    /// before it is solved, it is the impulse that stops the approach — the
    /// closing speed along the normal times the pair's reduced mass. Zero for
    /// an ended contact, a sensor, or two bodies that cannot move.
    impulse: f32 = 0,
    /// True when either participant is a trigger (`RigidBody.is_trigger`).
    is_trigger: bool = false,
};

/// **One contact point from the last physics step**, for the debug draw
/// (docs/PHYSICS.md → "Seeing it: the debug draw"). World space. `normal` is
/// the direction `b` is pushed out of `a`; when one of the two is static it is
/// `a`, so a ball resting on a floor has a normal pointing up out of the floor.
/// Triggers and character probes make none: they touch, they do not push.
pub const ContactPoint = struct {
    point: [3]f32,
    normal: [3]f32,
    a: Entity,
    b: Entity,
};

/// Most contact points a world keeps from one step. A fixed buffer, so
/// recording them costs no allocation; a pile-up past it keeps the first ones.
pub const max_contact_points: usize = 512;

/// **What a character is standing on.** `entity` is `null_entity` when it is in
/// the air or on something with no entity behind it; `normal` is the surface it
/// is resting on, which is what a game uses to decide "is this a slope I slide
/// down". Both engines fill it the same way, with a short cast from the feet.
pub const GroundInfo = struct {
    grounded: bool,
    entity: Entity,
    normal: math.Vec,
    /// How fast the ground moves where the character stands, m/s — a lift's,
    /// a turntable's at that spot — which the engine already carries it at
    /// (docs/PHYSICS.md -> "Moving platforms"). Zero in the air and on
    /// anything that stands still.
    velocity: math.Vec = math.vec3_zero,
};

/// **How a body or a character moves at one moment**, as its engine keeps it
/// (`PhysicsWorld.motionOf`, `putMotion`): only good for the same one, right
/// after.
pub const Motion = struct {
    position: math.Vec,
    rotation: math.Quat,
    velocity: math.Vec,
    spin: math.Vec,
    /// A character's: what the game asked of its next step.
    desired: math.Vec = math.vec3_zero,
    pending_vertical: ?f32 = null,
    /// A character's: the motion of what it stands on.
    frame: math.Vec = math.vec3_zero,
};

/// **A push for the next step**: what `applyForce`, `applyForceAtPoint` and
/// `applyTorque` give a body, in newtons and newton-metres.
pub const Push = struct {
    entity: Entity,
    how: union(enum) {
        force: math.Vec,
        /// It takes hold at a point of the world, so it turns the body too.
        force_at: struct { force: math.Vec, point: math.Vec },
        torque: math.Vec,
    },

    /// What of it moves the body along.
    pub fn along(self: *const Push) math.Vec {
        return switch (self.how) {
            .force => |force| force,
            .force_at => |at| at.force,
            .torque => math.vec3_zero,
        };
    }
};

/// **What wall a character is pressing against** (for wall-slides, wall-jumps
/// and climbing). `entity` is `null_entity` when not touching a steep wall;
/// `normal` points out of the wall toward the character.
pub const WallInfo = struct {
    touching: bool = false,
    entity: Entity = @import("../ecs/sparse_set.zig").null_entity,
    normal: math.Vec = math.vec3_zero,
};

/// **What a spatial query may hit** (`raycastFiltered`, `raycastAll`,
/// `sphereCast`, `overlapSphere`, `overlapBox`). By default a query sees
/// every collision layer, skips trigger volumes (invisible sensor zones),
/// and includes characters so hitscan rays and AoE blasts still find players.
pub const QueryFilter = struct {
    /// Bitmask of project collision layers (`1 << layer_index`). All-ones hits
    /// every layer.
    layer_mask: u32 = ~@as(u32, 0),
    /// Entities the query passes through (for example the shooter itself).
    ignore: []const Entity = &.{},
    /// Whether `RigidBody.is_trigger` volumes may be hit. False by default.
    include_triggers: bool = false,
    /// Whether `CharacterBody` capsules may be hit. True by default.
    include_characters: bool = true,
    /// Only what no force moves: static bodies and the ones the game moves
    /// itself (a wall, a shut door), never a dynamic body or a character.
    walls_only: bool = false,
    /// Whether an overlap in 3D looks at every body in the place, or at the first
    /// 256 by their numbers, as a game of 1.0 has it (`project/behaviour.zig`).
    finds_all: bool = true,
};

/// **What `PhysicsWorld.castStatic` may stop at** (docs/PHYSICS.md →
/// "Queries"): static, solid bodies only — never a trigger, a character's
/// probe or anything that moves — minus these.
pub const StaticCast = struct {
    /// Entities the line passes through: the target a camera watches and
    /// what it carries, the camera itself.
    ignore: []const Entity = &.{},
    /// A body whose world box is narrower than this many metres on both x
    /// and z — a post, a tree trunk — is passed through. 0 stops at anything.
    min_width: f32 = 0,
};

/// `RaycastHit.part` of anything that is not a character's body.
pub const no_part: u8 = std.math.maxInt(u8);

/// How fast every part of one fallen character goes (`PhysicsWorld.keepFallen`).
pub const FallenSpeeds = struct {
    entity: Entity,
    count: u8,
    linear: [32][3]f32 = @splat(@splat(0)),
    angular: [32][3]f32 = @splat(@splat(0)),
};

/// **What a call may change of a character before the next step**
/// (`PhysicsWorld.heldOf`): the pushes that wait for it and, of one that lies
/// (`count` is 0 for any other), all the engine has of its parts and which of
/// them are awake.
pub const HeldCharacter = struct {
    entity: Entity,
    shove: math.Vec,
    push_count: u8,
    count: u8,
    awake: [32]bool = @splat(false),
    parts: [32]PartState = undefined,

    /// A body's own state, the engine's bytes.
    pub const PartState = struct { bytes: [160]u8, len: u8 };
};

/// From its low corner to its high one, in the world.
pub const Box = extern struct {
    min: [3]f32,
    max: [3]f32,
};

/// Where a query looks: a point or a line `along` from `from`, `grow` metres
/// round about.
pub const Sweep = struct {
    from: [3]f32,
    along: [3]f32 = .{ 0, 0, 0 },
    grow: f32 = 0,

    /// `max_distance` metres from `origin` along `direction`, whatever its length.
    pub fn ray(origin: math.Vec, direction: math.Vec, max_distance: f32, grow: f32) Sweep {
        const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
        const scale = if (length > 1e-6) max_distance / length else 0;
        return .{
            .from = .{ origin[0], origin[1], origin[2] },
            .along = .{ direction[0] * scale, direction[1] * scale, direction[2] * scale },
            .grow = grow,
        };
    }

    /// Everything within `radius` of `center`.
    pub fn around(center: math.Vec, radius: f32) Sweep {
        return .{ .from = .{ center[0], center[1], center[2] }, .grow = radius };
    }

    /// Whether it meets the box from `min` to `max`. A question that is not
    /// finite meets nothing, as in the engines.
    pub fn meets(self: Sweep, min: [3]f32, max: [3]f32) bool {
        return self.enters(min, max) != null;
    }

    /// The share of its way at which it comes to the box from `min` to `max`, 0 when it
    /// starts there; null when it never does.
    pub fn enters(self: Sweep, min: [3]f32, max: [3]f32) ?f32 {
        if (!std.math.isFinite(self.grow)) return null;
        var enter: f32 = 0;
        var leave: f32 = 1;
        for (0..3) |axis| {
            const low = min[axis] - self.grow;
            const high = max[axis] + self.grow;
            const from = self.from[axis];
            const along = self.along[axis];
            if (!std.math.isFinite(from) or !std.math.isFinite(along)) return null;
            if (along == 0) {
                if (from < low or from > high) return null;
                continue;
            }
            const first = (low - from) / along;
            const second = (high - from) / along;
            enter = @max(enter, @min(first, second));
            leave = @min(leave, @max(first, second));
            if (enter > leave) return null;
        }
        return enter;
    }
};

/// **Ground that stands only under what moves** (docs/PHYSICS.md → "Streamed terrain
/// chunks"): its owner has it stand there before a step, and shows a query the ground
/// on its way whether it stands or not.
pub const GroundHook = struct {
    ctx: *anyopaque,
    /// Show `question` what it may meet, the nearest first. The world stays as it is:
    /// a question may come from inside a step.
    ask: *const fn (ctx: *anyopaque, question: *Question) void,
    /// Have the ground stand under whatever moves in the next `dt` seconds.
    beforeStep: *const fn (ctx: *anyopaque, dt: f32) Held,
};

/// One thing that is awake and moves, before a step.
pub const Mover = extern struct {
    /// Where it is until the step is over, at the speed it has. A character's is all it may
    /// touch; a body may be pushed out of its own.
    box: Box,
    /// The number of its body, or the entity of a character.
    who: u32,
    character: bool = false,
    /// There is no ground for it yet: it stays as it is through the step.
    held: bool = false,
    /// It goes where it is told to, through any ground, and pushes what it meets. Nothing
    /// holds it.
    driven: bool = false,
    /// A body that would sleep if what it touches let it.
    rests: bool = false,
    /// How far a body goes in the step, or what it is tied to if that goes further, metres.
    /// A character's box has its own in it.
    way: f32 = 0,
    /// Where the middle of a body is before the step, or that of the ball a character stands on.
    middle: [3]f32 = @splat(0),
    /// What a body is like before the step, for one that has to be so again after it: its
    /// place, how it is turned, its speed and its spin.
    kept: [13]f32 = @splat(0),
};

/// What a step leaves as it is, for want of the ground under it.
pub const Held = struct {
    /// Nothing moves at all: there was no memory to say what may.
    everything: bool = false,
    /// All that moves, with what is `held` of it marked. What is not does not go through the
    /// ground (`JoltWorld.keepOut`). The hook's until the next step.
    movers: []Mover = &.{},
};

/// What a ray hit: the entity, the world-space point, the surface normal and how
/// far along the ray it was.
pub const RaycastHit = struct {
    entity: Entity,
    point: math.Vec,
    normal: math.Vec,
    distance: f32,
    /// The part of a `Ragdoll`'s body it met (docs/PHYSICS.md → "A character
    /// that falls"), and the entity that has it; `entity` is what carries it.
    part: u8 = no_part,
    owner: Entity = @import("../ecs/sparse_set.zig").null_entity,
};

/// The box around a body as it is now, in the world.
pub const BodyBox = struct { min: [3]f32, max: [3]f32 };

/// **Keep the lowest entities** (docs/PHYSICS.md → "Queries"): add `entity`
/// to the `count` already kept in `out` unless it is there; once `out` is full
/// it takes the place of the highest one kept when it is lower. A full answer
/// is then the lowest entities that overlap, whatever order the engine found
/// them in. `out` is not empty.
pub fn keepLowest(out: []Entity, count: usize, entity: Entity) usize {
    var highest: usize = 0;
    for (out[0..count], 0..) |kept, index| {
        if (kept == entity) return count;
        if (kept > out[highest]) highest = index;
    }
    if (count < out.len) {
        out[count] = entity;
        return count + 1;
    }
    if (entity < out[highest]) out[highest] = entity;
    return count;
}

/// Closest first, the lower entity first at the same distance: the order a
/// `raycastAll` answer is in, and which hits it keeps when there are more.
pub fn closerHit(_: void, lhs: RaycastHit, rhs: RaycastHit) bool {
    if (lhs.distance != rhs.distance) return lhs.distance < rhs.distance;
    return lhs.entity < rhs.entity;
}

/// The set of entity pairs currently touching, so `overlaps(a, b)` is a lookup
/// rather than a shape query. Both engines fill it from their own begin/end
/// contact events; the key is order-independent, so `overlaps(a, b)` and
/// `overlaps(b, a)` are the same question.
pub const OverlapSet = struct {
    pairs: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn deinit(self: *OverlapSet, allocator: std.mem.Allocator) void {
        self.pairs.deinit(allocator);
    }

    pub fn clear(self: *OverlapSet) void {
        self.pairs.clearRetainingCapacity();
    }

    /// Order-independent key for the pair.
    pub fn key(first: Entity, second: Entity) u64 {
        const low: u64 = @min(first, second);
        const high: u64 = @max(first, second);
        return (high << 32) | low;
    }

    /// The two of a pair, the lower first.
    pub fn both(pair: u64) [2]Entity {
        return .{ @truncate(pair), @truncate(pair >> 32) };
    }

    /// Whether `entity` is one of a pair.
    pub fn names(pair: u64, entity: Entity) bool {
        const first, const second = both(pair);
        return first == entity or second == entity;
    }

    /// Record a contact that just started. A pile-up that cannot allocate is
    /// dropped rather than fatal: `overlaps` then answers false, which is the
    /// same answer a missed event would give.
    pub fn add(self: *OverlapSet, allocator: std.mem.Allocator, first: Entity, second: Entity) void {
        self.pairs.put(allocator, key(first, second), {}) catch {};
    }

    /// Forget a contact that just ended.
    pub fn remove(self: *OverlapSet, first: Entity, second: Entity) void {
        _ = self.pairs.remove(key(first, second));
    }

    /// Drop every pair naming `entity` — its body is going away, and Jolt does
    /// not always deliver a contact-removed callback for a destroyed body.
    pub fn removeEntity(self: *OverlapSet, allocator: std.mem.Allocator, entity: Entity) void {
        var doomed: std.ArrayList(u64) = .empty;
        defer doomed.deinit(allocator);
        var keys = self.pairs.keyIterator();
        while (keys.next()) |pair| {
            if (names(pair.*, entity)) doomed.append(allocator, pair.*) catch continue;
        }
        for (doomed.items) |pair| _ = self.pairs.remove(pair);
    }

    /// True while the two entities are touching, in either order.
    pub fn contains(self: *const OverlapSet, first: Entity, second: Entity) bool {
        return self.pairs.contains(key(first, second));
    }
};

test "an overlap pair is the same question in either order" {
    var set: OverlapSet = .{};
    defer set.deinit(std.testing.allocator);
    set.add(std.testing.allocator, 7, 3);
    try std.testing.expect(set.contains(3, 7));
    try std.testing.expect(set.contains(7, 3));
    try std.testing.expect(!set.contains(7, 4));
    set.remove(7, 3);
    try std.testing.expect(!set.contains(3, 7));
}

test "removeEntity forgets every pair the entity was in" {
    var set: OverlapSet = .{};
    defer set.deinit(std.testing.allocator);
    set.add(std.testing.allocator, 1, 2);
    set.add(std.testing.allocator, 2, 3);
    set.add(std.testing.allocator, 4, 5);
    set.removeEntity(std.testing.allocator, 2);
    try std.testing.expect(!set.contains(1, 2));
    try std.testing.expect(!set.contains(2, 3));
    try std.testing.expect(set.contains(4, 5));
}

test "the engine name comes from the manifest spelling" {
    try std.testing.expectEqual(Engine.three_d, Engine.parse("3d").?);
    try std.testing.expectEqual(Engine.two_d, Engine.parse("2d").?);
    try std.testing.expect(Engine.parse("physx") == null);
}
