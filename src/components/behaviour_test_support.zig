//! The fixture the behaviour-component tests share: a world, a registry, an
//! event bus and the `reactions.Context` over them, plus the two things every
//! one of these tests wants — "run N frames of the behaviour phase" and "did
//! this event happen".
//!
//! One file so a new behaviour's test is the behaviour and nothing else.
const std = @import("std");
const behaviours = @import("behaviours.zig");
const event_bus = @import("event_bus.zig");
const reactions = @import("reactions.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

pub const Entity = @import("../ecs/sparse_set.zig").Entity;
pub const Event = event_bus.Event;
pub const Kind = event_bus.Kind;

const allocator = std.testing.allocator;

/// The fixed step the engine runs at, so a test's numbers are the game's.
pub const dt: f32 = 1.0 / 60.0;

/// Every event the drain saw, so a test can ask "did this happen" after the
/// fact instead of poking at the bus mid-tick.
pub const Recorder = struct {
    seen: std.ArrayList(Event) = .empty,

    pub fn deinit(self: *Recorder) void {
        self.seen.deinit(allocator);
    }

    fn note(ctx: *anyopaque, event: *const Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.seen.append(allocator, event.*) catch {};
    }

    /// How many events of this kind were drained.
    pub fn count(self: *const Recorder, kind: Kind) usize {
        var total: usize = 0;
        for (self.seen.items) |event| {
            if (event.kind == kind) total += 1;
        }
        return total;
    }

    /// How many of them were about `entity`.
    pub fn countAbout(self: *const Recorder, kind: Kind, entity: Entity) usize {
        var total: usize = 0;
        for (self.seen.items) |event| {
            if (event.kind == kind and event.source == entity) total += 1;
        }
        return total;
    }

    /// Whether an event with this topic (`custom` name or kind name) happened.
    pub fn sawTopic(self: *const Recorder, topic: []const u8) bool {
        for (self.seen.items) |event| {
            if (std.mem.eql(u8, event.topic(), topic)) return true;
        }
        return false;
    }

    pub fn clear(self: *Recorder) void {
        self.seen.clearRetainingCapacity();
    }
};

/// The actions a test says are held down, and how far. A digital press is a
/// value of 1, which is exactly what the input map writes into the snapshot
/// for a key, so a test and the real thing agree.
pub const Actions = struct {
    held: [6][]const u8 = @splat(""),
    values: [6]f32 = @splat(0),
    count: usize = 0,
    /// The one action this fixture's project does not declare.
    unbound: []const u8 = "",

    pub fn press(self: *Actions, name: []const u8) void {
        self.hold(name, 1);
    }

    /// Hold `name` at `amount` — a stick half over, a trigger, an axis action.
    pub fn hold(self: *Actions, name: []const u8, amount: f32) void {
        for (self.held[0..self.count], self.values[0..self.count]) |existing, *slot| {
            if (!std.mem.eql(u8, existing, name)) continue;
            slot.* = amount;
            return;
        }
        if (self.count == self.held.len) return;
        self.held[self.count] = name;
        self.values[self.count] = amount;
        self.count += 1;
    }

    pub fn release(self: *Actions) void {
        self.count = 0;
    }

    fn down(ctx: *anyopaque, action: []const u8) bool {
        return @abs(value(ctx, action)) > 0;
    }

    /// The fixture's project declares every action but the ones a test says
    /// it does not (`unbound`).
    fn bound(ctx: *anyopaque, action: []const u8) bool {
        const self: *Actions = @ptrCast(@alignCast(ctx));
        return !std.mem.eql(u8, action, self.unbound);
    }

    fn value(ctx: *anyopaque, action: []const u8) f32 {
        const self: *Actions = @ptrCast(@alignCast(ctx));
        for (self.held[0..self.count], self.values[0..self.count]) |name, held| {
            if (std.mem.eql(u8, name, action)) return held;
        }
        return 0;
    }
};

/// **A stand-in for the simulation**, so the behaviour phase can be tested
/// without starting Jolt: it remembers the velocity a `PlayerController` asked
/// for, integrates it into the entity's `Transform`, and applies a very simple
/// gravity against a floor at `floor_y`. The real thing is tested against real
/// physics in `src/ops/gate10_tests.zig`; this is here so the CONTRACT — what
/// the controller asks for, in what order — has a test of its own.
pub const Character = struct {
    /// The height a capsule centre rests at when it is on the floor.
    floor_y: f32 = 0.5,
    /// The last horizontal velocity asked for, per entity (one is enough).
    velocity: math.Vec = math.vec3_zero,
    /// The vertical speed the last `jump` set.
    vertical: f32 = 0,
    /// How many times `jump` was called (the cut counts as one).
    jumps: u32 = 0,
    gravity: f32 = 9.81,
    /// A stand-in wall for `cast_static`: every line meets it this many
    /// metres from where it starts. Null (the default) is a world with no
    /// walls.
    wall_at: ?f32 = null,
    /// The entities the last `cast_static` was told to pass through.
    ignored: [16]Entity = undefined,
    ignored_len: usize = 0,
    /// How many lines `cast_static` was asked about.
    casts: u32 = 0,

    fn move(ctx: *anyopaque, entity: Entity, velocity: [4]f32) bool {
        const self: *Character = @ptrCast(@alignCast(ctx));
        _ = entity;
        self.velocity = velocity;
        return true;
    }

    fn jump(ctx: *anyopaque, entity: Entity, speed: f32) bool {
        const self: *Character = @ptrCast(@alignCast(ctx));
        _ = entity;
        self.vertical = speed;
        self.jumps += 1;
        return true;
    }

    fn castStatic(ctx: *anyopaque, from: [4]f32, to: [4]f32, ignore: []const Entity, min_width: f32) ?f32 {
        const self: *Character = @ptrCast(@alignCast(ctx));
        _ = min_width;
        self.casts += 1;
        self.ignored_len = @min(ignore.len, self.ignored.len);
        @memcpy(self.ignored[0..self.ignored_len], ignore[0..self.ignored_len]);
        const wall = self.wall_at orelse return null;
        const length = math.length3(@as(math.Vec, to) - @as(math.Vec, from))[0];
        return if (length > wall) wall / length else null;
    }

    /// Advance every `CharacterBody` by one frame of this toy simulation, the
    /// way `physics.step` + `writeBack` would.
    pub fn step(self: *Character, world: *World, dt_seconds: f32) void {
        for (world.entitiesWith(components.CharacterBody)) |entity| {
            const transform = world.getComponentMut(entity, Transform) orelse continue;
            self.vertical -= self.gravity * dt_seconds;
            var position = transform.position;
            position[0] += self.velocity[0] * dt_seconds;
            position[2] += self.velocity[2] * dt_seconds;
            position[1] += self.vertical * dt_seconds;
            var grounded = false;
            if (position[1] <= self.floor_y) {
                position[1] = self.floor_y;
                if (self.vertical < 0) self.vertical = 0;
                grounded = true;
            }
            transform.position = position;
            const body = world.getComponentMut(entity, components.CharacterBody) orelse continue;
            body.grounded = grounded;
            body.crouch_drop = body.height - body.askedHeight();
        }
    }
};

pub const Fixture = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,
    recorder: Recorder = .{},
    actions: Actions = .{},
    /// The toy simulation a `PlayerController` drives. `run` steps it after
    /// each behaviour tick, in the same order the session does.
    character: Character = .{},
    /// Whether `run` steps the toy simulation at all. Off (the default) keeps
    /// every existing behaviour test exactly as it was.
    simulate: bool = false,
    /// The slot a `save_game` / `load_game` row or a `SaveTrigger` asked for.
    save_slot: [reactions.max_slot_len + 1]u8 = @splat(0),
    save_slot_len: u8 = 0,
    save_is_load: bool = false,
    /// Where a `SceneLoader` or a `load_scene` row left its request.
    scene: [reactions.max_scene_path + 1]u8 = @splat(0),
    scene_len: u8 = 0,
    /// The last whole request (mode, fade), for the D19 tests.
    scene_request: reactions.SceneRequest = .{},
    /// How many sounds the rows asked for.
    sounds: usize = 0,

    pub fn init() !Fixture {
        var self = Fixture{
            .world = World.init(allocator),
            .registry = ComponentRegistry.init(allocator),
            .bus = event_bus.Bus.init(allocator),
        };
        try components.registerBuiltins(&self.registry);
        return self;
    }

    pub fn deinit(self: *Fixture) void {
        self.recorder.deinit();
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    pub fn context(self: *Fixture) reactions.Context {
        return .{
            .world = &self.world,
            .registry = &self.registry,
            .bus = &self.bus,
            .input = .{ .ctx = &self.actions, .down = Actions.down, .value = Actions.value, .bound = Actions.bound },
            .physics = .{ .ctx = &self.character, .move = Character.move, .jump = Character.jump, .cast_static = Character.castStatic },
            .watch = .{ .ctx = &self.recorder, .call = Recorder.note },
            .sound = .{ .ctx = &self.sounds, .call = hear },
        };
    }

    fn hear(ctx: *anyopaque, _: []const u8, _: f32) void {
        const sounds: *usize = @ptrCast(@alignCast(ctx));
        sounds.* += 1;
    }

    /// Run `frames` frames of the whole behaviour phase.
    pub fn run(self: *Fixture, frames: usize) void {
        var left = frames;
        while (left > 0) : (left -= 1) {
            var ctx = self.context();
            behaviours.tick(&ctx, dt);
            if (ctx.requestedScene()) |path| {
                @memcpy(self.scene[0..path.len], path);
                self.scene_len = @intCast(path.len);
                const all = ctx.requestedScenes();
                self.scene_request = all[all.len - 1];
            }
            if (ctx.requestedSave()) |request| {
                @memcpy(self.save_slot[0..request.slot.len], request.slot);
                self.save_slot_len = @intCast(request.slot.len);
                self.save_is_load = request.load;
            }
            if (self.simulate) self.character.step(&self.world, dt);
        }
    }

    /// The save slot a row asked for ("" when none did).
    pub fn requestedSave(self: *const Fixture) []const u8 {
        return self.save_slot[0..self.save_slot_len];
    }

    /// Run `seconds` worth of frames, rounded to the nearest frame.
    pub fn runSeconds(self: *Fixture, seconds: f32) void {
        const frames: usize = @intFromFloat(@round(seconds / dt));
        self.run(@max(frames, 1));
    }

    /// The scene a loader asked for ("" when none did).
    pub fn requestedScene(self: *const Fixture) []const u8 {
        return self.scene[0..self.scene_len];
    }

    /// An entity at `position` with a `Transform`, named for readability.
    pub fn spawnAt(self: *Fixture, name: []const u8, position: math.Vec) !Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = position });
        return entity;
    }

    /// ...and with a `Tag`, which is what most filters match on.
    pub fn spawnTagged(self: *Fixture, name: []const u8, tag: []const u8, position: math.Vec) !Entity {
        const entity = try self.spawnAt(name, position);
        try self.world.setComponent(entity, components.Tag, components.Tag.init(tag));
        return entity;
    }

    /// Where an entity is now.
    pub fn positionOf(self: *const Fixture, entity: Entity) math.Vec {
        return (self.world.getComponent(entity, Transform) orelse return math.vec3_zero).position;
    }
};
