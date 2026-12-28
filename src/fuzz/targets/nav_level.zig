//! Fuzz target: **the level navigation is handed** (`nav/system.zig`). A
//! scene file's numbers reach it as they stand, so what is fuzzed is not a
//! file format but the components a stranger's scene can hold: boxes, balls,
//! capsules and triangles of any size anywhere (NaN and infinity among them),
//! doors, things on the move, areas, links, sizes of agents, prices and
//! patrols. The agents walk for half a second, and somebody asks about the
//! ground.
//!
//! What must hold: every agent that began somewhere is still somewhere, and
//! the level goes the same way on one thread and on several.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const components = @import("../../components/mod.zig");
const event_bus = @import("../../components/event_bus.zig");
const reactions = @import("../../components/reactions.zig");
const registry_mod = @import("../../ecs/component_registry.zig");
const world_mod = @import("../../ecs/world.zig");
const math = @import("../../math/vec.zig");
const system = @import("../../nav/system.zig");
const sources = @import("../../nav/sources.zig");
const questions = @import("../../nav/questions.zig");
const Transform = @import("../../math/transform.zig").Transform;
const jobs = @import("../../util/jobs.zig");
const blocking_io = @import("../../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const World = world_mod.World;
const Entity = world_mod.Entity;

const dt: f32 = 1.0 / 60.0;
const ticks = 30;
/// Ticks in which ground is built, a tile in each: most of the work is there.
const building = 3;
/// As many records of a level as are read.
const most_things = 48;

/// How a level is played: on how much ground, and on how many threads.
pub const Size = struct {
    /// The most pieces a tile is made of.
    pieces: u32,
    /// Tiles built in the first tick.
    at_first: usize,
    /// Whether every fourth level is played again on three threads.
    on_threads: bool,
};

/// More tiles at first than there is memory for side by side.
pub const ordinary: Size = .{ .pieces = 150_000, .at_first = 4, .on_threads = true };

/// For the coverage-guided run, in whose instrumented binary a dense level took
/// longer than an input may. All threads count in the same counters there and
/// hold each other up, so three take longer than one alone: what threads do is
/// for corpus mode to try.
pub const guided: Size = .{ .pieces = 40_000, .at_first = 2, .on_threads = false };

/// The records `Reading` reads: a kind (`Thing`), then its numbers.
pub const target = Target{
    .name = "nav_level",
    .format = .binary,
    .run = run,
    .run_guided = runGuided,
    // The tiles in work at one time are made of as many pieces as two may have
    // (`Grounds.shareOf`), and that is what holds their memory down, not the
    // numbers of the level. Two of `ordinary.pieces` take 134 MiB, and what the
    // threads keep for the next ones and the level about 12. Three do not fit.
    .budget = .{ .base = 160 << 20, .per_input_byte = 4096 },
    .share = 8,
    .max_input_bytes = 2048,
    .dictionary = &.{
        "\x00\xf0", "\x01\xf0", "\x02\xf0", "\x03\xf0", "\x04\xf0", "\x05\xf0", "\x06\xf0", "\x07\xf0",
        "\x08\xf0", "\x09\xf0", "\x0a\xf0", "\x0b\xf0", "\x00\x01", "\x00\xff", "mud=5",    "mud=0,water=nan",
    },
};

/// What a record is about: the byte before it, over the number of kinds.
const Thing = enum(u8) { box, turned_box, ball, capsule, triangles, agent, follower, area, link, door, mover, rules };

/// Numbers a scene file can hold and nobody means.
const odd = [_]f32{
    std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), std.math.floatMax(f32), -std.math.floatMax(f32), std.math.floatTrueMin(f32),
    1e-7,              1e7,               -1e7,               16_777_216,             1e20,                    -0.0,
};

/// The harness counts what one thread takes at a time: here several do.
const Locked = struct {
    parent: Allocator,
    mutex: std.Io.Mutex = .init,

    fn allocator(self: *Locked) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn enter(context: *anyopaque) *Locked {
        const self: *Locked = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(blocking_io.io());
        return self;
    }

    fn leave(self: *Locked) void {
        self.mutex.unlock(blocking_io.io());
    }

    fn alloc(context: *anyopaque, length: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self = enter(context);
        defer self.leave();
        return self.parent.rawAlloc(length, alignment, address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, address: usize) bool {
        const self = enter(context);
        defer self.leave();
        return self.parent.rawResize(memory, alignment, length, address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, address: usize) ?[*]u8 {
        const self = enter(context);
        defer self.leave();
        return self.parent.rawRemap(memory, alignment, length, address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self = enter(context);
        defer self.leave();
        self.parent.rawFree(memory, alignment, address);
    }
};

/// The input, read from the front. Past its end every number is 0.
const Reading = struct {
    bytes: []const u8,
    at: usize = 0,

    fn byte(self: *Reading) u8 {
        if (self.at >= self.bytes.len) return 0;
        defer self.at += 1;
        return self.bytes[self.at];
    }

    /// Metres from -120 to 120 in steps of 1/256, or one of `odd`.
    fn number(self: *Reading) f32 {
        const low = self.byte();
        const high = self.byte();
        if (high & 0xf0 == 0xf0 and high & 0x0f == 0) return odd[low % odd.len];
        const whole: i16 = @bitCast(@as(u16, high) << 8 | low);
        return @as(f32, @floatFromInt(whole)) / 256;
    }

    fn vector(self: *Reading) math.Vec {
        return .{ self.number(), self.number(), self.number(), 0 };
    }

    fn turn(self: *Reading) math.Vec {
        return .{ self.number(), self.number(), self.number(), self.number() };
    }

    fn text(self: *Reading) []const u8 {
        const length = @min(self.byte(), self.bytes.len - self.at);
        defer self.at += length;
        return self.bytes[self.at..][0..length];
    }
};

/// The triangles every `mesh` collider of the level has.
const Soup = struct {
    positions: [24][3]f32 = @splat(.{ 0, 0, 0 }),
    indices: [48]u32 = @splat(0),
    points: usize = 0,
    corners: usize = 0,

    fn geometry(context: *anyopaque, spec: []const u8) ?sources.Geometry {
        _ = spec;
        const self: *const Soup = @ptrCast(@alignCast(context));
        if (self.corners == 0) return null;
        return .{ .positions = self.positions[0..self.points], .indices = self.indices[0..self.corners] };
    }

    fn read(self: *Soup, reading: *Reading) void {
        self.points = 3 + reading.byte() % 22;
        for (self.positions[0..self.points]) |*point| point.* = .{ reading.number(), reading.number(), reading.number() };
        self.corners = 3 * (1 + @as(usize, reading.byte() % 16));
        for (self.indices[0..self.corners]) |*index| index.* = @intCast(reading.byte() % self.points);
    }
};

/// One level with its navigation and nothing else of the engine.
const Level = struct {
    world: World,
    bus: event_bus.Bus,
    navigation: system.Navigation,
    soup: Soup = .{},
    movers: [most_things]Entity = undefined,
    speeds: [most_things]math.Vec = undefined,
    mover_count: usize = 0,
    agents: [most_things]Entity = undefined,
    agent_count: usize = 0,
    first: Entity = world_mod.null_entity,

    fn init(allocator: Allocator, size: *const Size) Level {
        var navigation: system.Navigation = .init(allocator, allocator);
        navigation.pace = .{ .at_first = size.at_first, .a_tick = 1, .asked = 1 };
        navigation.grounds.most_pieces = size.pieces;
        return .{ .world = .init(allocator), .bus = .init(allocator), .navigation = navigation };
    }

    fn deinit(self: *Level) void {
        self.navigation.deinit();
        self.bus.deinit();
        self.world.deinit();
    }

    fn solid(self: *Level, place: Transform, collider: components.Collider, motion: components.RigidBody) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, place);
        try self.world.setComponent(entity, components.Collider, collider);
        try self.world.setComponent(entity, components.RigidBody, motion);
        if (self.first == world_mod.null_entity) self.first = entity;
        return entity;
    }

    fn fill(self: *Level, input: []const u8) !void {
        var reading: Reading = .{ .bytes = input };
        for (0..most_things) |_| {
            if (reading.at >= input.len) return;
            const kinds = @typeInfo(Thing).@"enum".field_names.len;
            try self.add(@fromBackingInt(@intCast(reading.byte() % kinds)), &reading);
        }
    }

    fn add(self: *Level, thing: Thing, reading: *Reading) !void {
        switch (thing) {
            .box => _ = try self.solid(.{ .position = reading.vector() }, .{ .size = reading.vector() }, .{ .motion = .static }),
            .turned_box => _ = try self.solid(
                .{ .position = reading.vector(), .rotation = reading.turn(), .scale = reading.vector() },
                .{ .size = reading.vector(), .offset = reading.vector(), .scaled = true },
                .{ .motion = if (reading.byte() & 1 == 0) .static else .dynamic, .is_trigger = reading.byte() == 7 },
            ),
            .ball => _ = try self.solid(.{ .position = reading.vector() }, .{ .shape = .sphere, .radius = reading.number() }, .{ .motion = .static }),
            .capsule => _ = try self.solid(
                .{ .position = reading.vector(), .rotation = reading.turn() },
                .{ .shape = .capsule, .radius = reading.number(), .height = reading.number() },
                .{ .motion = .static },
            ),
            .triangles => {
                self.soup.read(reading);
                var collider: components.Collider = .{ .shape = if (reading.byte() & 1 == 0) .mesh else .convex, .size = reading.vector() };
                const file = "a.glb";
                @memcpy(collider.mesh[0..file.len], file);
                collider.mesh_len = file.len;
                _ = try self.solid(.{ .position = reading.vector() }, collider, .{ .motion = .static });
            },
            .agent => {
                const entity = try self.agent(reading);
                const told = self.world.getComponentMut(entity, components.NavAgent).?;
                told.point_count = 1 + reading.byte() % 4;
                for (told.points[0..told.point_count]) |*point| point.position = reading.vector();
                told.next_point = reading.byte();
                told.loop = @fromBackingInt(@intCast(reading.byte() % 3));
                told.wait = reading.number();
                told.setCosts(reading.text());
                told.over_ground = reading.number();
            },
            .follower => {
                const entity = try self.agent(reading);
                self.world.getComponentMut(entity, components.NavAgent).?.target = self.first;
            },
            .area => {
                const entity = try self.world.createEntity();
                try self.world.setComponent(entity, Transform, .{ .position = reading.vector(), .rotation = reading.turn() });
                var area: components.NavArea = .{ .size = reading.vector(), .cost = reading.number(), .blocked = reading.byte() & 7 == 1 };
                area.setName(if (reading.byte() & 1 == 0) "mud" else reading.text());
                try self.world.setComponent(entity, components.NavArea, area);
            },
            .link => {
                const entity = try self.world.createEntity();
                try self.world.setComponent(entity, Transform, .{ .position = reading.vector() });
                try self.world.setComponent(entity, components.NavLink, .{
                    .kind = @fromBackingInt(@intCast(reading.byte() % @typeInfo(@FieldType(components.NavLink, "kind")).@"enum".field_names.len)),
                    .start = reading.vector(),
                    .end = reading.vector(),
                    .both_ways = reading.byte() & 1 == 0,
                    .cost = reading.number(),
                });
            },
            .door => {
                const entity = try self.solid(.{ .position = reading.vector() }, .{ .size = reading.vector() }, .{ .motion = .kinematic });
                try self.world.setComponent(entity, components.Door, .{ .move = reading.vector(), .speed = reading.number(), .open = reading.byte() & 1 == 1 });
            },
            .mover => {
                self.movers[self.mover_count] = try self.solid(.{ .position = reading.vector() }, .{ .size = reading.vector() }, .{ .motion = .kinematic });
                self.speeds[self.mover_count] = reading.vector();
                self.mover_count += 1;
            },
            .rules => {
                const entity = try self.world.createEntity();
                try self.world.setComponent(entity, Transform, .{ .position = reading.vector() });
                try self.world.setComponent(entity, components.NavMesh, .{
                    .radius = reading.number(),
                    .height = reading.number(),
                    .step_height = reading.number(),
                    .max_slope_deg = reading.number(),
                    .cell = reading.number(),
                    .ahead = reading.number(),
                    .links = reading.byte() & 1 == 0,
                });
            },
        }
    }

    fn agent(self: *Level, reading: *Reading) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, .{ .position = reading.vector() });
        var told: components.NavAgent = .{ .speed = reading.number(), .acceleration = reading.number(), .turn_speed = reading.number(), .stop_distance = reading.number() };
        const extras = reading.byte();
        if (extras & 1 != 0) told.radius = reading.number();
        if (extras & 2 != 0) told.height = reading.number();
        if (extras & 4 != 0) told.jump_far = reading.number();
        if (extras & 8 != 0) told.jump_up = reading.number();
        if (extras & 16 != 0) told.drop = reading.number();
        if (extras & 32 != 0) told.avoid = false;
        if (extras & 64 != 0) told.priority = reading.byte();
        if (extras & 128 != 0) try self.world.setComponent(entity, components.CharacterBody, .{
            .radius = reading.number(),
            .height = reading.number(),
            .step_height = reading.number(),
            .max_slope_deg = reading.number(),
        });
        try self.world.setComponent(entity, components.NavAgent, told);
        self.agents[self.agent_count] = entity;
        self.agent_count += 1;
        return entity;
    }

    fn positionOf(self: *const Level, entity: Entity) math.Vec {
        return self.world.getComponent(entity, Transform).?.position;
    }

    /// Every agent walks for half a second, and somebody asks about the ground.
    /// Answers the navigation's digest.
    fn play(self: *Level, registry: *const registry_mod.ComponentRegistry, pool: *jobs.Pool) !u64 {
        var began: [most_things]bool = undefined;
        for (self.agents[0..self.agent_count], began[0..self.agent_count]) |entity, *somewhere| somewhere.* = isFinite(self.positionOf(entity));
        const reader: sources.Reader = .{ .context = &self.soup, .geometry = Soup.geometry };
        for (0..ticks) |tick| {
            var ctx = reactions.Context{ .world = &self.world, .registry = registry, .bus = &self.bus };
            self.bus.beginFrame();
            for (self.movers[0..self.mover_count], self.speeds[0..self.mover_count]) |entity, speed| {
                const place = self.world.getComponentMut(entity, Transform).?;
                place.position += speed * @as(math.Vec, @splat(dt));
            }
            @import("../../components/door.zig").tick(&ctx, dt);
            if (tick == building) self.navigation.pace.a_tick = 0;
            try self.navigation.tick(&ctx, &reader, pool, dt);
            reactions.run(&ctx);
            if (tick == ticks / 2) try self.ask(&reader, pool);
        }
        for (self.agents[0..self.agent_count], began[0..self.agent_count]) |entity, somewhere| {
            if (somewhere and !isFinite(self.positionOf(entity))) return common.oracle("nav_level: an agent walked off to nowhere", "", "");
        }
        return self.navigation.digest() orelse 0;
    }

    /// Each question once, from the first agent or from the middle of the level.
    fn ask(self: *Level, reader: *const sources.Reader, pool: *jobs.Pool) !void {
        const who: questions.Who = .{ .entity = if (self.agent_count > 0) self.agents[0] else null };
        const here: questions.Place = if (who.entity) |entity| .{ .entity = entity } else .{ .point = .{ 0, 0, 0 } };
        const last: math.Vec = if (self.agent_count > 1) self.positionOf(self.agents[self.agent_count - 1]) else .{ 4, 0, 4, 0 };
        const there: questions.Place = .{ .point = .{ last[0], last[1], last[2] } };
        var asking: questions.Questions = try .ofGame(&self.navigation, &self.world, reader, pool);
        const near = try asking.nearest(&who, there, 4);
        if (near) |place| if (!isFinite(.{ place[0], place[1], place[2], 0 })) return common.oracle("nav_level: the nearest place to stand is nowhere", "", "");
        var turns: [64]questions.Turn = undefined;
        const way = try asking.route(&who, here, there, 2, &turns);
        if (!(way.metres >= 0) or std.math.isInf(way.metres)) return common.oracle("nav_level: a way has no length", "", "");
        _ = try asking.random(&who, here, 6, .{ 0.2, 0.5, 0.9 });
        _ = try asking.bestSpot(&who, here, &.{ .hidden_from = &.{there}, .range = .{ 1, 12 } }, .{ .context = self, .clear = Level.clear });
    }

    /// Whether one point is seen from another: as good as any answer, and the
    /// same every time.
    fn clear(context: *anyopaque, from: [3]f32, to: [3]f32, ignore: []const Entity) bool {
        _ = context;
        _ = ignore;
        return @abs(from[0] - to[0]) < 3;
    }
};

fn isFinite(position: math.Vec) bool {
    return std.math.isFinite(position[0]) and std.math.isFinite(position[1]) and std.math.isFinite(position[2]);
}

/// What playing a level came to.
pub const Played = struct {
    digest: u64,
    /// Tiles of ground that were built.
    tiles: u64,
    /// Polygons its agents looked at for their ways.
    visits: u64,
};

fn playOn(allocator: Allocator, registry: *const registry_mod.ComponentRegistry, input: []const u8, size: *const Size, threads: u32) !Played {
    var pool = try jobs.Pool.init(allocator, blocking_io.io(), threads);
    defer pool.deinit();
    var level: Level = .init(allocator, size);
    defer level.deinit();
    try level.fill(input);
    const digest = try level.play(registry, &pool);
    return .{ .digest = digest, .tiles = level.navigation.grounds.built, .visits = level.navigation.agents.visits };
}

fn run(parent: Allocator, input: []const u8) anyerror!void {
    _ = try playAt(&ordinary, parent, input);
}

fn runGuided(parent: Allocator, input: []const u8) anyerror!void {
    _ = try playAt(&guided, parent, input);
}

/// The level `input` describes, on one thread and then, if `size` says so, on
/// three.
pub fn playAt(size: *const Size, parent: Allocator, input: []const u8) anyerror!Played {
    var locked: Locked = .{ .parent = parent };
    const allocator = locked.allocator();
    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    const alone = try playOn(allocator, &registry, input, size, 1);
    if (!size.on_threads or input.len % 4 != 0) return alone;
    const together = try playOn(allocator, &registry, input, size, 3);
    if (alone.digest != together.digest) return common.oracle("nav_level: three threads went another way than one", std.mem.asBytes(&alone.digest), std.mem.asBytes(&together.digest));
    return .{ .digest = alone.digest, .tiles = alone.tiles + together.tiles, .visits = alone.visits + together.visits };
}
