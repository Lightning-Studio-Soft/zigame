//! **What a query asks of ground** (docs/PHYSICS.md → "Streamed terrain chunks").
//!
//! A ray, a ball carried along one, a region asked for what is in it: each is put to
//! the bodies of the physics world, and then, as one `Question`, to whoever keeps
//! ground that stands only under what moves (`types.GroundHook`). That one shows it the
//! pieces on its way, the nearest first, and every piece answers as a body of it would
//! there. Nothing stands up for a question: whoever asks, a camera, a script or a
//! sound, leaves the simulation as it was.
const std = @import("std");
const math = @import("../math/vec.zig");
const types = @import("types.zig");
const world = @import("world.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

const GroundMesh = world.GroundMesh;
const RaycastHit = types.RaycastHit;

/// Ground of one entity, where a body of it would be.
pub const Piece = struct {
    entity: Entity,
    mesh: GroundMesh,
    position: [3]f32,
    rotation: [4]f32,
};

/// What a line met of one mesh.
pub const MeshHit = struct {
    /// How far along the line, as a share of it.
    share: f32,
    /// How near that is (`Question.left`): the share, but for a ball that is in the
    /// mesh from the start.
    left: f32,
    point: [3]f32,
    normal: [3]f32,
};

/// A box that is turned.
pub const TurnedBox = struct { half: [3]f32, turn: [4]f32 };

pub const Question = struct {
    kind: Kind,
    /// Its line, and how many metres round about it looks.
    sweep: types.Sweep,
    /// How long the line is, metres.
    length: f32 = 0,
    /// What it passes through.
    ignore: []const Entity = &.{},
    /// What grows on ground counts from this width on, metres; null: none of it does.
    growth: ?f32 = 0,
    /// As far along the line as it still looks, a share of it: up to the nearest hit
    /// there is. Less than nothing for a ball that is in something from the start, the
    /// deeper the less.
    left: f32 = whole_way,
    nearest: ?Nearest = null,

    /// A hit at the very end counts.
    pub const whole_way: f32 = 1 + std.math.floatEps(f32);

    pub const Kind = union(enum) {
        /// The first thing on the line.
        ray,
        /// Everything on it, as much as there is room for.
        rays: *Hits,
        /// The first thing a ball of `sweep.grow` metres meets, carried along the line.
        ball,
        /// Everything in that ball, or in the box.
        region: *Region,
    };

    pub const Nearest = struct { entity: Entity, hit: MeshHit };

    /// The nearest things on a line.
    pub const Hits = struct {
        /// Nearest first, the lower entity first of two as near.
        items: [most]RaycastHit = undefined,
        count: usize = 0,

        pub const most = 64;

        pub fn add(self: *Hits, hit: RaycastHit) void {
            var place = self.count;
            while (place > 0 and closer({}, hit, self.items[place - 1])) place -= 1;
            if (place == most) return;
            // Not in the type `@min` answers in, which ends at `most - 1`: one more wraps.
            const last: usize = @min(self.count, most - 1);
            std.mem.copyBackwards(RaycastHit, self.items[place + 1 .. last + 1], self.items[place..last]);
            self.items[place] = hit;
            self.count = last + 1;
        }

        /// The order an answer is in, and which hits it keeps when there are more.
        pub fn closer(_: void, one: RaycastHit, other: RaycastHit) bool {
            if (one.distance != other.distance) return one.distance < other.distance;
            return one.entity < other.entity;
        }
    };

    /// What is in a ball or a box.
    pub const Region = struct {
        /// Null for the ball.
        box: ?TurnedBox = null,
        /// The lowest entities found.
        found: []Entity,
        count: usize,
    };

    /// The question of a query that starts at `sweep`'s point and goes `length` metres.
    pub fn of(kind: Kind, sweep: types.Sweep, length: f32, filter: types.QueryFilter) Question {
        return .{ .kind = kind, .sweep = sweep, .length = length, .ignore = filter.ignore };
    }

    /// Whether it can be asked at all: like the engine, nothing meets a line or a ball
    /// that has no size.
    pub fn makesSense(self: *const Question) bool {
        for (self.sweep.from, self.sweep.along) |from, along| {
            if (!std.math.isFinite(from) or !std.math.isFinite(along)) return false;
        }
        if (!std.math.isFinite(self.sweep.grow)) return false;
        return switch (self.kind) {
            .ray, .rays => self.length > 0,
            .ball => self.length > 0 and self.sweep.grow > 0,
            .region => self.sweep.grow > 0,
        };
    }

    /// Whether the ground of `entity`, or what grows on it, is anything to it.
    pub fn wants(self: *const Question, entity: Entity, grown: bool) bool {
        if (grown and self.growth == null) return false;
        if (std.mem.indexOfScalar(Entity, self.ignore, entity) != null) return false;
        return switch (self.kind) {
            .ray, .rays, .ball => true,
            .region => |region| std.mem.indexOfScalar(Entity, region.found[0..region.count], entity) == null,
        };
    }

    /// The radius of the ball it looks in, null for anything else.
    pub fn ballRadius(self: *const Question) ?f32 {
        return switch (self.kind) {
            .region => |region| if (region.box == null) self.sweep.grow else null,
            else => null,
        };
    }

    /// The box it looks in, null for anything else.
    pub fn turnedBox(self: *const Question) ?TurnedBox {
        return switch (self.kind) {
            .region => |region| region.box,
            else => null,
        };
    }

    /// Whether what it comes to at `share` of its way, or later, is of no use to it.
    pub fn past(self: *const Question, share: f32) bool {
        return share > 0 and share >= self.left;
    }

    /// Put it to a piece of ground it `wants`.
    pub fn show(self: *Question, piece: Piece) void {
        const sweep = &self.sweep;
        switch (self.kind) {
            .ray => self.take(piece.entity, piece.mesh.castRay(piece.position, piece.rotation, sweep.from, sweep.along, self.growth orelse 0, self.left) orelse return),
            .ball => self.take(piece.entity, piece.mesh.castBall(piece.position, piece.rotation, sweep.from, sweep.grow, sweep.along, self.left) orelse return),
            .rays => |hits| {
                var found: [Hits.most]MeshHit = undefined;
                for (found[0..piece.mesh.castRayAll(piece.position, piece.rotation, sweep.from, sweep.along, &found)]) |hit| hits.add(self.hitOf(piece.entity, hit));
                if (hits.count == Hits.most) self.left = hits.items[Hits.most - 1].distance / self.length;
            },
            .region => |region| if (piece.mesh.touches(piece.position, piece.rotation, sweep.from, sweep.grow, region.box)) self.touch(piece.entity),
        }
    }

    fn take(self: *Question, entity: Entity, hit: MeshHit) void {
        self.nearest = .{ .entity = entity, .hit = hit };
        self.left = hit.left;
    }

    /// The nearest hit of what it was shown, if one is nearer than what `left` began
    /// with.
    pub fn answer(self: *const Question) ?RaycastHit {
        const nearest = self.nearest orelse return null;
        return self.hitOf(nearest.entity, nearest.hit);
    }

    fn hitOf(self: *const Question, entity: Entity, hit: MeshHit) RaycastHit {
        return .{
            .entity = entity,
            .point = math.vec3(hit.point[0], hit.point[1], hit.point[2]),
            .normal = math.vec3(hit.normal[0], hit.normal[1], hit.normal[2]),
            .distance = hit.share * self.length,
        };
    }

    /// The ground of `entity` is in the region.
    pub fn touch(self: *Question, entity: Entity) void {
        const region = switch (self.kind) {
            .region => |region| region,
            else => return,
        };
        region.count = types.keepLowest(region.found, region.count, entity);
    }
};

test {
    _ = @import("ground_question_tests.zig");
}
