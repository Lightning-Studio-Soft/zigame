//! **A small stage to look at an effect on** (docs/EFFECTS.md -> "Looking at
//! one"): a floor, a wall some way behind, a post as high as a person, light of
//! day, dusk or night, and something that carries the effect — still, in a
//! swing as a blade is swung, or in flight. A world of its own with a system of
//! its own: the game that is open is never touched.
//!
//! No GPU here: whoever has a renderer draws `world` from its camera
//! (`ops/effect_file_ops.zig`, the effects' own render tests).
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const presets = @import("../environment/presets.zig");
const system_mod = @import("system.zig");
const definition_mod = @import("definition.zig");
const settings_mod = @import("settings.zig");
const library_mod = @import("library.zig");
const compile_mod = @import("compile.zig");
const played = @import("played.zig");
const params = @import("params.zig");
const sim = @import("sim.zig");
const Hit = sim.Hit;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const System = system_mod.System;
const Definition = definition_mod.Definition;

/// `bare` has no floor and no wall and a plain grey sky: only the effect
/// itself changes the picture.
pub const Light = enum { day, dusk, night, bare };

/// The light `definition` is best looked at in: dusk for what shines, day for
/// what is only lit.
pub fn lightFor(definition: *const Definition) Light {
    if (definition.lights.len > 0 or definition.beams.len > 0) return .dusk;
    for (definition.emitters) |*emitter| {
        if (emitter.blend == .additive or emitter.glow > 1.5 or emitter.heat != null) return .dusk;
    }
    for (definition.ribbons) |*ribbon| if (ribbon.blend == .additive or ribbon.glow > 1.5) return .dusk;
    for (definition.fluids) |*fluid| for (fluid.pours) |*pour| if (pour.fuel > 0) return .dusk;
    return .day;
}

/// The same for `entry`, which `depth` others led to, with what its particles
/// play: that may shine where the effect itself does not.
pub fn lightOf(library: *library_mod.Library, entry: *const library_mod.Entry, depth: u32) Light {
    const own = lightFor(entry.definition);
    if (own != .day or depth >= played.most_deep) return own;
    var names: played.Names = .of(entry.definition);
    while (names.next()) |name| {
        const other = library.getQuietly(name) orelse continue;
        if (lightOf(library, other, depth + 1) != .day) return .dusk;
    }
    return own;
}

/// How what carries the effect moves. `auto` swings an effect with ribbons,
/// throws one that leaves particles by the metre, and leaves the rest where
/// they are.
pub const Motion = enum { auto, still, swing, fly };

/// Metres a second of `fly`.
const flight_speed: f32 = 9;
/// Seconds before a swing begins, and how long it takes.
const swing_after: f32 = 0.08;
const swing_seconds: f32 = 0.28;

/// The camera's field of view, in degrees, top to bottom.
const fov: f32 = 40;

/// How `definition` is best carried.
pub fn motionFor(definition: *const Definition) Motion {
    if (definition.ribbons.len > 0) return .swing;
    for (definition.emitters) |*emitter| if (emitter.per_metre > 0) return .fly;
    return .still;
}

/// How high above the floor `definition` is best looked at: what lies on the
/// ground or stands there is put on it, the rest is held chest high.
pub fn heightFor(definition: *const Definition, motion: Motion) f32 {
    if (motion == .swing or motion == .fly) return 1.2;
    // A ray comes out of a hand or a barrel, for as long as it stands.
    for (definition.beams) |*beam| if (beam.toward == .target and definition.loop) return 1.1;
    if (definition.loop or definition.decals.len > 0) return 0;
    for (definition.fluids) |*fluid| if (fluid.floor) return 0;
    for (definition.emitters) |*emitter| {
        // What falls out of the sky to do something where it lands is aimed at
        // the ground.
        if (emitter.plays) |*plays| if (plays.on == .hit) return 0;
        if (emitter.facing == .up) return 0;
        const flat = emitter.shape.kind == .disc or emitter.shape.kind == .ring;
        if (flat and @abs(emitter.offset[1]) < 0.2) return 0;
    }
    return 1.1;
}

/// Metres across from which an effect is weather: something to stand in.
pub const wide: f32 = 9;

/// Whether `definition` goes on all round whoever looks at it, as rain does:
/// it is looked at from within. Where only what its particles play is seen,
/// that is a thing to look at from outside.
pub fn surrounds(definition: *const Definition) bool {
    if (!definition.loop) return false;
    for (definition.emitters) |*emitter| {
        if (emitter.parent != null or emitter.size.high == 0) continue;
        const shape = &emitter.shape;
        const across = switch (shape.kind) {
            .box => @min(shape.size[0], shape.size[2]),
            .disc, .ring, .sphere, .shell => 2 * shape.radius,
            else => 0,
        };
        if (across >= wide) return true;
    }
    return false;
}

pub const Stage = struct {
    allocator: Allocator,
    world: World,
    system: System,
    carrier: Entity,
    camera: Entity,
    lit: Light,
    motion: Motion = .still,
    height: f32 = 0,
    /// Seconds since the effect began.
    time: f32 = 0,
    ticks: u32 = 0,
    /// What the camera looks at and from how far; it goes along with what
    /// flies.
    middle: [3]f32 = .{ 0, 1, 0 },
    away: f32 = 7,
    /// Metres from the effect to the wall behind it, and whether the posts it
    /// flies by stand there.
    behind: f32 = 0,
    row: bool = false,
    /// The camera stands in the effect, as high as a person's eyes.
    within: bool = false,

    /// A stage lit as `lit`, for effects of the project at `root` (none: ""),
    /// whose furthest particles get `reach` metres away. `destroy` it.
    pub fn create(allocator: Allocator, root: []const u8, lit: Light, reach: f32) !*Stage {
        const self = try allocator.create(Stage);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .world = World.init(allocator),
            .system = System.init(allocator, root),
            .carrier = undefined,
            .camera = undefined,
            .lit = lit,
        };
        errdefer {
            self.system.deinit();
            self.world.deinit();
        }
        const world = &self.world;
        self.carrier = try world.createNamedEntity("Carrier");
        try world.setComponent(self.carrier, Transform, Transform.ident);
        self.camera = try world.createNamedEntity("Camera");
        try world.setComponent(self.camera, Transform, Transform.ident);
        try world.setComponent(self.camera, components.CameraComponent, .{ .fov = fov });
        try world.setComponent(self.camera, components.PostProcess, if (lit == .bare) .{ .enabled = false } else .{ .bloom = 0.35, .bloom_threshold = 1.2 });
        try self.light();
        if (lit != .bare) {
            const behind = -@min(3 + 0.6 * reach, 14);
            self.behind = behind;
            try self.block("Floor", .{ 0, -0.25, 0 }, .{ 160, 0.5, 160 }, "#3d3a36");
            try self.block("Wall", .{ 0, 2.5, behind }, .{ 140, 5, 0.4 }, "#312e2b");
            try self.block("Post", .{ -1.7 - 0.25 * @min(reach, 8), 0.9, @max(behind * 0.4, -3) }, .{ 0.35, 1.8, 0.35 }, "#a39a8c");
        }
        self.world.effects = &self.system;
        self.aim(.{ 0, 1, 0 }, 7);
        return self;
    }

    pub fn destroy(self: *Stage) void {
        self.system.deinit();
        self.world.deinit();
        self.allocator.destroy(self);
    }

    fn light(self: *Stage) !void {
        const world = &self.world;
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.vec3(-0.55, -0.7, -0.6)) });
        const strength: f32, const color: [4]f32 = switch (self.lit) {
            .day => .{ 2.4, .{ 1, 0.95, 0.86, 1 } },
            .dusk => .{ 0.8, .{ 1, 0.74, 0.54, 1 } },
            .night => .{ 0.12, .{ 0.55, 0.7, 1, 1 } },
            .bare => .{ 2, .{ 1, 1, 1, 1 } },
        };
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = strength, .color = color, .cast_shadows = self.lit != .bare });
        try world.setComponent(sun, components.Environment, switch (self.lit) {
            // Little of the blue sky on the floor and the wall: they are there
            // to be darker than smoke and rain.
            .day => .{ .ambient_intensity = 0.55, .reflection_intensity = 0.25 },
            .dusk => .{ .zenith_color = .{ 0.035, 0.05, 0.10, 1 }, .horizon_color = .{ 0.13, 0.10, 0.105, 1 }, .ground_color = .{ 0.03, 0.028, 0.026, 1 } },
            .night => .{ .zenith_color = .{ 0.006, 0.010, 0.025, 1 }, .horizon_color = .{ 0.020, 0.026, 0.045, 1 }, .ground_color = .{ 0.006, 0.006, 0.008, 1 } },
            .bare => .{ .sky = .color, .sky_color = .{ 0.12, 0.12, 0.12, 1 } },
        });
    }

    fn block(self: *Stage, name: []const u8, place: [3]f32, size: [3]f32, color: []const u8) !void {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1], place[2]), .rotation = Transform.ident.rotation, .scale = math.vec3(size[0], size[1], size[2]) });
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("cube");
        mesh.setMaterial(color);
        try self.world.setComponent(entity, components.MeshRenderer, mesh);
        // Dull, or every light leaves a streak of itself on the floor.
        try self.world.setComponent(entity, components.MaterialComponent, .{ .roughness = 1 });
    }

    /// Stand the camera `away` metres from `middle`, a little to the right of
    /// it and above.
    pub fn aim(self: *Stage, middle: [3]f32, away: f32) void {
        self.middle = middle;
        self.away = away;
        self.look();
    }

    fn look(self: *Stage) void {
        const side = 0.32;
        const up: f32 = if (self.within) -0.04 else 0.16;
        const level = @cos(up);
        const middle = math.vec3(self.middle[0] + if (self.motion == .fly) flight_speed * self.time else 0, self.middle[1], self.middle[2]);
        const place = math.vec3(middle[0] + self.away * @sin(side) * level, @max(middle[1] + self.away * @sin(up), 0.15), middle[2] + self.away * @cos(side) * level);
        const transform = self.world.getComponentMut(self.camera, Transform) orelse return;
        transform.* = .{ .position = place, .rotation = facing(middle - place) };
    }

    /// Metres a picture `away` metres off shows from top to bottom.
    pub fn seen(away: f32) f32 {
        return 2 * away * @tan(0.5 * math.toRadians(fov));
    }

    /// Metres from which a picture holds all that is within `reach` metres.
    pub fn holding(reach: f32) f32 {
        return reach / @sin(0.5 * math.toRadians(fov));
    }

    /// Begin `name` from its start, whatever played before gone. False when
    /// there is no such effect.
    pub fn begin(self: *Stage, name: []const u8, set: []const settings_mod.Named, seed: u32, motion: Motion, height: ?f32) bool {
        self.system.clear();
        self.time = 0;
        self.ticks = 0;
        const entry = self.system.library.get(name) orelse return false;
        self.motion = if (motion == .auto) motionFor(entry.definition) else motion;
        self.height = height orelse heightFor(entry.definition, self.motion);
        if (self.motion == .fly and self.lit != .bare and !self.row) {
            self.row = true;
            for (1..8) |number| self.block("Post", .{ 5 * @as(f32, @floatFromInt(number)) - 1.7, 0.9, @max(self.behind * 0.4, -3) }, .{ 0.35, 1.8, 0.35 }, "#a39a8c") catch {};
        }
        self.carry();
        var named: [definition_mod.max_settings + 4]settings_mod.Named = undefined;
        const count = @min(set.len, named.len);
        @memcpy(named[0..count], set[0..count]);
        var start: system_mod.Start = .{ .name = name, .entity = self.carrier, .seed = if (seed == 0) 1 else seed, .quiet = true };
        start.set = start.take(named[0..count]);
        if (compile_mod.aimsAt(entry.definition)) start.target = .{ .place = .{ 2.6, self.height + 0.4, 0.6 } };
        return self.system.play(&start) != null;
    }

    /// How large what was begun plays, as a share of its own size.
    pub fn playedSize(self: *const Stage) f32 {
        const instances = self.system.instances.items;
        return if (instances.len > 0) instances[0].size else 1;
    }

    /// Whether anything of it is left to see, what its particles play counted
    /// in.
    pub fn goes(self: *const Stage) bool {
        for (self.system.instances.items) |instance| if (!instance.over) return true;
        return false;
    }

    /// Let the time go by to `until`, in seconds since the start.
    pub fn run(self: *Stage, until: f32) void {
        const target: u32 = @intFromFloat(@round(@max(until, 0) * params.steps_per_second));
        self.system.sim_hooks = .{ .raycast = .{ .ctx = self, .call = castRay } };
        while (self.ticks < target) {
            self.ticks += 1;
            self.time = @as(f32, @floatFromInt(self.ticks)) / params.steps_per_second;
            self.carry();
            self.system.enter(self.ticks, false);
            self.system.tick(&.{ .ctx = self, .place = placeOf }, params.step_seconds);
        }
    }

    /// Put what carries the effect where it is now.
    fn carry(self: *Stage) void {
        const transform = self.world.getComponentMut(self.carrier, Transform) orelse return;
        transform.* = Transform.ident;
        switch (self.motion) {
            .still, .auto => transform.position = math.vec3(0, self.height, 0),
            .fly => {
                transform.position = math.vec3(flight_speed * self.time, self.height, 0);
                transform.rotation = presets.rotationToward(math.vec3(1, 0, 0));
                self.look();
            },
            .swing => {
                const share = std.math.clamp((self.time - swing_after) / swing_seconds, 0, 1);
                const eased = share * share * (3 - 2 * share);
                // From over the shoulder down to the other side, the plane of
                // it leaning.
                const angle = std.math.lerp(@as(f32, 2.3), @as(f32, -0.75), eased);
                const arm: f32 = 0.55;
                const turn = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), angle - 0.5 * std.math.pi);
                const lean = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.35);
                transform.rotation = math.qmul(turn, lean);
                transform.position = math.vec3(0, self.height, 0) + math.rotate(transform.rotation, math.vec3(0, arm, 0));
            },
        }
    }

    fn placeOf(ctx: *anyopaque, entity: Entity, bone: []const u8, since: u64) ?system_mod.Place {
        _ = bone;
        const self: *Stage = @ptrCast(@alignCast(ctx));
        if (!self.world.isAlive(entity) or self.world.bornAfter(entity, since)) return null;
        const transform = self.world.getComponent(entity, Transform) orelse return null;
        return .{ .position = .{ transform.position[0], transform.position[1], transform.position[2] }, .turned = transform.rotation };
    }

    /// What bounces here: the floor.
    fn castRay(ctx: *anyopaque, start: [3]f32, end: [3]f32) ?Hit {
        const self: *Stage = @ptrCast(@alignCast(ctx));
        if (self.lit == .bare or start[1] < 0 or end[1] >= 0) return null;
        return .{ .share = start[1] / @max(start[1] - end[1], 1e-6), .normal = .{ 0, 1, 0 } };
    }
};

/// A rotation that looks along `way`, upright.
fn facing(way: math.Vec) math.Quat {
    const flat = std.math.hypot(way[0], way[2]);
    const yaw = std.math.atan2(-way[0], -way[2]);
    const pitch = std.math.atan2(way[1], flat);
    return math.qmul(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), pitch), math.quatFromNormAxisAngle(math.vec3(0, 1, 0), yaw));
}

test {
    _ = @import("stage_tests.zig");
}
