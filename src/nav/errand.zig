//! What an agent was told to do, read from its components: follow somebody, go
//! to a place, walk a patrol (docs/NAVIGATION.md → "Agents").
const std = @import("std");
const components = @import("../components/mod.zig");
const mover_mod = @import("../components/mover.zig");
const world_mod = @import("../ecs/world.zig");
const questions = @import("questions.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Place = questions.Place;

/// The metres a second somebody told this speed walks at. Under a centimetre
/// it stands where it is.
pub fn paceOf(speed: f32) f32 {
    return if (speed >= 0.01) @min(speed, 200) else 0;
}

pub const Errand = struct {
    /// Somebody it follows, before any point.
    follows: ?Entity = null,
    points: []const mover_mod.Point = &.{},
    loop: mover_mod.Loop = .loop,
    /// Seconds it stands at each point.
    wait: f32 = 0,
    /// The pace of the `Mover` whose points it walks.
    speed: ?f32 = null,

    pub fn of(world: *const World, entity: Entity, agent: *const components.NavAgent) Errand {
        const own: Errand = .{ .points = agent.path(), .loop = agent.loop, .wait = agent.wait };
        if (agent.target != world_mod.null_entity and world.isAlive(agent.target)) {
            var errand = own;
            errand.follows = agent.target;
            return errand;
        }
        if (own.points.len > 0) return own;
        const mover = world.getComponent(entity, components.Mover) orelse return own;
        if (!mover.enabled or mover.mode != .waypoints) return own;
        return .{ .points = mover.path(), .loop = mover.loop, .wait = mover.wait, .speed = paceOf(mover.speed) };
    }

    /// One way it has to walk.
    pub const Leg = struct {
        from: Place,
        to: Place,
        /// Which of its points that is, from 0.
        number: u32 = 0,
    };

    /// Two ways for each point, there and back, and the one to the first.
    pub const max_legs = components.nav_agent_mod.max_points * 2 + 1;

    /// Every way it has to walk, from where it stands and through its points,
    /// beginning with the point `next`.
    pub fn legs(self: *const Errand, entity: Entity, next: u32, out: *[max_legs]Leg) []Leg {
        if (self.follows) |target| {
            out[0] = .{ .from = .{ .entity = entity }, .to = .{ .entity = target } };
            return out[0..1];
        }
        const points = self.points[0..@min(self.points.len, components.nav_agent_mod.max_points)];
        if (points.len == 0) return out[0..0];
        const last: u32 = @intCast(points.len - 1);
        const first = if (next <= last) next else 0;
        var number = first;
        out[0] = .{ .from = .{ .entity = entity }, .to = placeOf(points, number), .number = number };
        var count: usize = 1;
        // On to the last one, and what comes after that.
        while (number < last) : (number += 1) count = add(points, out, count, number, number + 1);
        switch (self.loop) {
            .once => {},
            .loop => if (last > 0) {
                count = add(points, out, count, last, 0);
                number = 0;
                while (number < first) : (number += 1) count = add(points, out, count, number, number + 1);
            },
            .ping_pong => {
                while (number > 0) : (number -= 1) count = add(points, out, count, number, number - 1);
                while (number < first) : (number += 1) count = add(points, out, count, number, number + 1);
            },
        }
        return out[0..count];
    }

    fn add(points: []const mover_mod.Point, out: *[max_legs]Leg, count: usize, from: u32, to: u32) usize {
        out[count] = .{ .from = placeOf(points, from), .to = placeOf(points, to), .number = to };
        return count + 1;
    }

    fn placeOf(points: []const mover_mod.Point, number: u32) Place {
        const place = points[number].position;
        return .{ .point = .{ place[0], place[1], place[2] } };
    }
};

const testing = std.testing;

/// The points its ways lead to, in order.
fn expectWalks(wanted: []const u32, loop: mover_mod.Loop, count: usize, next: u32) !void {
    const points: [8]mover_mod.Point = @splat(.{});
    const errand: Errand = .{ .points = points[0..count], .loop = loop };
    var buffer: [Errand.max_legs]Errand.Leg = undefined;
    var numbers: [Errand.max_legs]u32 = undefined;
    const legs = errand.legs(7, next, &buffer);
    for (legs, numbers[0..legs.len]) |leg, *number| number.* = leg.number;
    try testing.expectEqualSlices(u32, wanted, numbers[0..legs.len]);
}

test "navmesh errand: a patrol walks every way there is between its points, each once" {
    try expectWalks(&.{}, .loop, 0, 0);
    try expectWalks(&.{0}, .loop, 1, 0);
    try expectWalks(&.{ 0, 1, 2 }, .once, 3, 0);
    try expectWalks(&.{ 1, 2 }, .once, 3, 1);
    try expectWalks(&.{ 0, 1, 2, 0 }, .loop, 3, 0);
    try expectWalks(&.{ 2, 0, 1, 2 }, .loop, 3, 2);
    try expectWalks(&.{ 0, 1, 2, 1, 0 }, .ping_pong, 3, 0);
    try expectWalks(&.{ 1, 2, 1, 0, 1 }, .ping_pong, 3, 1);
    // Points that are not there any more, and as many as there can be.
    try expectWalks(&.{ 0, 1, 0 }, .loop, 2, 6);
    try expectWalks(&.{ 7, 6, 5, 4, 3, 2, 1, 0, 1, 2, 3, 4, 5, 6, 7 }, .ping_pong, 8, 7);
}
