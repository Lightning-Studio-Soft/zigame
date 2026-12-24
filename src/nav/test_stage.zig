//! A level of boxes with agents on it, for the navigation tests: no physics
//! engine, and the systems an agent meets (movers, doors, reactions).
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const jobs = @import("../util/jobs.zig");
const components = @import("../components/mod.zig");
const support = @import("../components/behaviour_test_support.zig");
const Transform = @import("../math/transform.zig").Transform;
const system = @import("system.zig");
const search = @import("search.zig");
const sources = @import("sources.zig");
const walker_mod = @import("walker.zig");

pub const Entity = support.Entity;
const NavAgent = components.NavAgent;
pub const dt = support.dt;

pub const Stage = struct {
    fixture: support.Fixture,
    pool: jobs.Pool,
    navigation: system.Navigation,
    reader: sources.Reader = .{},

    pub fn init(threads: u32) !Stage {
        return .{
            .fixture = try .init(),
            .pool = try .init(testing.allocator, testing.io, threads),
            .navigation = .init(testing.allocator, testing.allocator),
        };
    }

    pub fn deinit(self: *Stage) void {
        self.navigation.deinit();
        self.pool.deinit();
        self.fixture.deinit();
    }

    /// A box from corner to corner.
    pub fn box(self: *Stage, low: [3]f32, high: [3]f32) !Entity {
        const world = &self.fixture.world;
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{ .position = math.vec3((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2) });
        try world.setComponent(entity, components.Collider, .{ .size = math.vec3((high[0] - low[0]) / 2, (high[1] - low[1]) / 2, (high[2] - low[2]) / 2) });
        try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
        return entity;
    }

    /// Ground at another price: its middle, and half of its size.
    pub fn patch(self: *Stage, middle: [2]f32, half: [2]f32, cost: f32) !void {
        const world = &self.fixture.world;
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{ .position = math.vec3(middle[0], 0, middle[1]) });
        try world.setComponent(entity, components.NavArea, .{ .size = math.vec3(half[0], 1, half[1]), .cost = cost });
    }

    pub fn agent(self: *Stage, place: [3]f32, told: NavAgent) !Entity {
        const world = &self.fixture.world;
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1], place[2]) });
        try world.setComponent(entity, NavAgent, told);
        return entity;
    }

    pub fn tick(self: *Stage) !void {
        var ctx = self.fixture.context();
        ctx.physics = null;
        self.fixture.bus.beginFrame();
        @import("../components/door.zig").tick(&ctx, dt);
        @import("../components/mover.zig").tickMotion(&ctx, dt);
        try self.navigation.tick(&ctx, &self.reader, &self.pool, dt);
        @import("../components/reactions.zig").run(&ctx);
    }

    pub fn run(self: *Stage, seconds: f32) !void {
        const ticks: usize = @intFromFloat(@round(seconds / dt));
        for (0..ticks) |_| try self.tick();
    }

    pub fn at(self: *const Stage, entity: Entity) [3]f32 {
        const position = self.fixture.positionOf(entity);
        return .{ position[0], position[1], position[2] };
    }

    pub fn walker(self: *const Stage, entity: Entity) *walker_mod.Walker {
        return self.navigation.agents.walkerOf(entity).?;
    }

    /// How many of them said that they arrived, once or more often.
    pub fn arrivals(self: *const Stage, people: []const Entity) usize {
        var number: usize = 0;
        for (people) |person| number += @intFromBool(self.fixture.recorder.countAbout(.arrived, person) > 0);
        return number;
    }

    /// Whether this one said that it is stuck.
    pub fn saidStuck(self: *const Stage, entity: Entity) bool {
        for (self.fixture.recorder.seen.items) |*event| {
            if (event.source == entity and std.mem.eql(u8, event.topic(), components.nav_agent_mod.stuck_event)) return true;
        }
        return false;
    }
};

/// An agent's orders to go to one place.
pub fn sentTo(place: [3]f32) NavAgent {
    var told: NavAgent = .{};
    told.goTo(place);
    return told;
}

/// Two rooms with one doorway between them, `door` metres wide.
pub fn twoRooms(stage: *Stage, door: f32) !void {
    _ = try stage.box(.{ -14, -1, -8 }, .{ 14, 0, 8 });
    _ = try stage.box(.{ -0.15, 0, -8 }, .{ 0.15, 3, -door / 2 });
    _ = try stage.box(.{ -0.15, 0, door / 2 }, .{ 0.15, 3, 8 });
}

/// Numbers of a crowd on its way.
pub const Crowd = struct {
    stage: *Stage,
    people: []const Entity,
    /// The deepest two bodies were in each other, in metres.
    overlap: f32 = 0,
    ticks: u32 = 0,

    pub fn step(self: *Crowd) !void {
        try self.stage.tick();
        self.ticks += 1;
        for (self.people, 0..) |one, index| {
            const place = self.stage.at(one);
            const radius = self.stage.walker(one).radius;
            for (self.people[index + 1 ..]) |other| {
                const apart = search.flatDistance(place, self.stage.at(other));
                self.overlap = @max(self.overlap, radius + self.stage.walker(other).radius - apart);
            }
        }
    }

    /// Run until all of them said that they arrived.
    pub fn arrive(self: *Crowd, seconds: f32) !void {
        const most: u32 = @intFromFloat(seconds / dt);
        while (self.stage.arrivals(self.people) < self.people.len) {
            if (self.ticks > most) {
                for (self.people) |person| {
                    const own = self.stage.walker(person);
                    const place = self.stage.at(person);
                    if (own.state != .arrived) std.debug.print("{d} is {t} ({t}) at {d:.2} {d:.2}, wants {d:.2} {d:.2}, slow {d}, {d:.1} m left, turnstile {t}, behind {d}\n", .{ person, own.state, own.holdup, place[0], place[2], own.aim[0], own.aim[1], own.slow, own.left, own.turnstile.state, own.behind });
                }
                return error.NeverArrived;
            }
            try self.step();
        }
    }

    /// Run until all of them stand where they arrived, at one time.
    pub fn settle(self: *Crowd, seconds: f32) !void {
        const most: u32 = @intFromFloat(seconds / dt);
        while (self.ticks < most) {
            try self.step();
            for (self.people) |person| {
                if (self.stage.walker(person).state != .arrived) break;
            } else return;
        }
        return error.NeverSettled;
    }
};
