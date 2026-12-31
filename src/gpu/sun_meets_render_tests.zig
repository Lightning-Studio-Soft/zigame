//! **A shadow meets what throws it** (`shaders/sun_meets.wgsl`, `lamp_shadow_bias`,
//! docs/RENDERING.md → "The sun meets what throws the shadow"), drawn: a closed
//! room is dark behind thin walls, no surface is striped by its own shadow, and a
//! shadow begins at the foot of what throws it, the sun's and a lamp's. Each is asked of 1.0's bias too
//! (`World.shadows_meet_casters` off), which has to fail it: so the test sees what
//! it is for.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const shadow_system = @import("shadow_system.zig");
const png = @import("../image/png.zig");
const height_map = @import("../terrain/height_map.zig");
const crowd = @import("../crowd/crowd.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const EntityCamera = world_renderer.EntityCamera;
const Quality = @FieldType(components.Environment, "shadow_quality");

/// A sun: how high it stands and where it comes from, in degrees, and how its shadows are drawn.
pub const Sun = struct {
    height: f32,
    way: f32 = 30,
    maps: u32 = 1,
    softness: f32 = 0,
    quality: Quality = .high,
    /// So many metres from the camera its shadows end. Fewer make each of the map's texels finer.
    far: f32 = 40,
    /// How much of each map's range fades into the next.
    blend: f32 = 0.1,

    /// The sun under which 1.0 drew the edge of a shadow as wide as this one's is: half as wide (`SunSettings.penumbraPerMetre`).
    fn before(self: Sun) Sun {
        var out = self;
        out.softness = std.math.radiansToDegrees(2 * std.math.atan(@tan(std.math.degreesToRadians(self.softness) / 2) / 2));
        return out;
    }

    /// One of `count` hard suns that stand evenly all over this one's disc: the mean of their pictures is what a sun so wide truly shows.
    fn piece(self: Sun, count: usize, number: usize) Sun {
        const from: f32 = @floatFromInt(number);
        const out = self.softness / 2 * @sqrt((from + 0.5) / @as(f32, @floatFromInt(count)));
        var small = self;
        small.softness = 0;
        small.height += out * @sin(from * 2.39996);
        small.way += out * @cos(from * 2.39996) / @cos(std.math.degreesToRadians(self.height));
        return small;
    }
};

/// A lamp `away` metres outside the wall at -X, that shines down into the room.
pub const Lamp = struct {
    kind: @FieldType(components.LightComponent, "kind"),
    away: f32,
};

pub const Stage = struct {
    device: *headless.HeadlessDevice,
    world: World,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    sun: Entity,
    sky: Entity,
    view: EntityCamera,
    bounced: components.environment_mod.BouncedLight = .off,
    contact_shadows: f32 = 0,

    /// Nothing but the sun gives any light.
    pub fn create(view: EntityCamera, wide: u32, high: u32) !*Stage {
        const device = try headless.sharedDevice();
        const stage = try allocator.create(Stage);
        errdefer allocator.destroy(stage);
        stage.* = .{
            .device = device,
            .world = World.init(allocator),
            .renderer = .init(allocator, device.device, device.queue),
            .target = try .create(device.device, wide, high),
            .sun = undefined,
            .sky = undefined,
            .view = view,
        };
        stage.sun = try stage.world.createNamedEntity("Sun");
        stage.sky = try stage.world.createNamedEntity("Sky");
        return stage;
    }

    pub fn destroy(self: *Stage) void {
        self.renderer.deinit();
        self.target.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    pub fn put(self: *Stage, mesh: []const u8, place: Transform) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, place);
        var drawn = components.MeshRenderer{};
        drawn.setMesh(mesh);
        try self.world.setComponent(entity, components.MeshRenderer, drawn);
        try self.world.setComponent(entity, components.MaterialComponent, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
        return entity;
    }

    pub fn box(self: *Stage, at: [3]f32, size: [3]f32) !Entity {
        return self.put("cube", .{ .position = math.vec3(at[0], at[1], at[2]), .scale = math.vec3(size[0], size[1], size[2]) });
    }

    /// The picture under `sun`, whose shadows meet what throws them or are 1.0's; null: it throws none.
    pub fn draw(self: *Stage, sun: Sun, meets: ?bool) ![]u8 {
        try self.shine(sun, meets);
        try self.frame();
        return self.shown();
    }

    /// Sets the scene for it.
    pub fn shine(self: *Stage, sun: Sun, meets: ?bool) !void {
        self.world.shadows_meet_casters = meets orelse true;
        const down = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -std.math.degreesToRadians(sun.height));
        const round = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.degreesToRadians(sun.way));
        try self.world.setComponent(self.sun, Transform, .{ .position = math.vec3(0, 20, 0), .rotation = math.qmul(down, round) });
        try self.world.setComponent(self.sun, components.LightComponent, .{
            .kind = .directional,
            .intensity = 3.2,
            .cast_shadows = meets != null,
            .shadow_cascades = sun.maps,
            .shadow_softness = sun.softness,
            .shadow_distance = sun.far,
            .cascade_blend = sun.blend,
        });
        try self.darken(sun.quality);
    }

    /// The same under a lamp.
    pub fn light(self: *Stage, lamp: Lamp, meets: ?bool) ![]u8 {
        self.world.shadows_meet_casters = meets orelse true;
        // 35 degrees down, and as far along +X as it takes to look at the middle of the room's wall.
        const down = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -std.math.degreesToRadians(35));
        const round = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.degreesToRadians(-90));
        try self.world.setComponent(self.sun, Transform, .{ .position = math.vec3(-2 - 0.819 * lamp.away, 1.2 + 0.574 * lamp.away, 0.3), .rotation = math.qmul(down, round) });
        try self.world.setComponent(self.sun, components.LightComponent, .{
            .kind = lamp.kind,
            .intensity = 8 * lamp.away * lamp.away,
            .range = 3 * lamp.away,
            .inner_cone = 30,
            .outer_cone = 45,
            .cast_shadows = meets != null,
        });
        return self.picture(.high);
    }

    fn picture(self: *Stage, quality: Quality) ![]u8 {
        try self.darken(quality);
        try self.frame();
        return self.shown();
    }

    fn darken(self: *Stage, quality: Quality) !void {
        const black = math.vec4(0, 0, 0, 1);
        try self.world.setComponent(self.sky, components.Environment, .{ .zenith_color = black, .horizon_color = black, .ground_color = black, .shadow_quality = quality, .bounced_light = self.bounced, .contact_shadows = self.contact_shadows });
    }

    pub fn frame(self: *Stage) !void {
        try self.renderer.renderWithSettings(&self.world, self.view.camera(), &self.target, 0, .{});
    }

    /// What the last frame shows.
    pub fn shown(self: *Stage) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }
};

/// How bright the brightest pixel is, and all of them together.
pub const Light = struct {
    most: u8 = 0,
    sum: u64 = 0,

    pub fn of(picture: []const u8) Light {
        var light = Light{};
        for (0..picture.len / 4) |at| light.see(picture[at * 4 + 1]);
        return light;
    }

    /// What two pictures of one size differ by.
    pub fn between(one: []const u8, other: []const u8) Light {
        var light = Light{};
        for (0..one.len / 4) |at| light.see(@max(one[at * 4 + 1], other[at * 4 + 1]) - @min(one[at * 4 + 1], other[at * 4 + 1]));
        return light;
    }

    fn add(self: *Light, other: Light) void {
        self.most = @max(self.most, other.most);
        self.sum += other.sum;
    }

    fn see(self: *Light, level: u8) void {
        self.most = @max(self.most, level);
        self.sum += level;
    }
};

/// With how many maps a sun so wide meets what throws its shadow at `high`.
fn enough(softness: f32) u32 {
    return if (softness > 1.4) 3 else 1;
}

/// Four walls and a roof `thick` metres thick round 4 m by 3, 2.4 m high. The ground is somebody else's.
fn room(stage: *Stage, thick: f32) !void {
    const deep = 3 + 2 * thick;
    _ = try stage.box(.{ 0, 2.4 + thick / 2, 0 }, .{ 4 + 2 * thick, thick, deep });
    for ([_]f32{ -1, 1 }) |sign| {
        _ = try stage.box(.{ sign * (2 + thick / 2), 1.2, 0 }, .{ thick, 2.4, deep });
        _ = try stage.box(.{ 0, 1.2, sign * (1.5 + thick / 2) }, .{ 4, 2.4, thick });
    }
}

test "the sun does not shine into a closed room" {
    // How thick a wall makes a dark room at each quality, with one map over 40 m or three. Behind a thinner one some light is left
    // where two walls meet: `leaves` is how much of 1.0's.
    // At 5 cm and `high` those are the price of a fence whose second row lies in an even light (`SUN_MEETS_THIN`), and never more than this.
    const Wall = struct { quality: Quality, maps: u32, thick: f32, leaves: f32 = 0 };
    for ([_]Wall{
        .{ .quality = .high, .maps = 1, .thick = 0.1 },
        .{ .quality = .high, .maps = 1, .thick = 0.05, .leaves = 0.001 },
        .{ .quality = .high, .maps = 3, .thick = 0.05 },
        .{ .quality = .medium, .maps = 1, .thick = 0.3 },
        .{ .quality = .medium, .maps = 1, .thick = 0.1, .leaves = 0.01 },
        .{ .quality = .medium, .maps = 3, .thick = 0.1 },
        .{ .quality = .low, .maps = 1, .thick = 0.3 },
        .{ .quality = .low, .maps = 1, .thick = 0.1, .leaves = 0.1 },
        .{ .quality = .low, .maps = 3, .thick = 0.1 },
    }) |wall| {
        const stage = try Stage.create(.lookingAt(math.vec3(1.7, 2.2, 1.3), math.vec3(-1.2, 0.5, -1.0)), 160, 90);
        defer stage.destroy();
        _ = try stage.box(.{ 0, -wall.thick / 2, 0 }, .{ 4 + 2 * wall.thick, wall.thick, 3 + 2 * wall.thick });
        try room(stage, wall.thick);
        // With a box and a shelf in it.
        _ = try stage.box(.{ -1.2, 0.3, -0.9 }, .{ 0.5, 0.6, 0.5 });
        _ = try stage.box(.{ 0.4, 1.2, -1.4 }, .{ 1.2, 0.03, 0.2 });
        var before = Light{};
        var after = Light{};
        for ([_][2]f32{ .{ 5, 80 }, .{ 10, 125 }, .{ 20, 260 }, .{ 35, 215 }, .{ 70, 305 } }) |sun| for ([_]f32{ 0, 0.5, 1.4 }) |softness| {
            const under = Sun{ .height = sun[0], .way = sun[1], .maps = wall.maps, .softness = softness, .quality = wall.quality };
            // From a step aside first, so that the map is one that is kept and goes round.
            const there = stage.view.pos;
            stage.view.pos += math.vec3(1.5, 0.4, 0);
            allocator.free(try stage.draw(under, true));
            stage.view.pos = there;
            const dark = try stage.draw(under, true);
            defer allocator.free(dark);
            const leaks = Light.of(dark);
            errdefer std.debug.print("{s}, {d} maps, a wall of {d} m, the sun {d} degrees high and {d} wide: {d} levels of light, {d} at most\n", .{ @tagName(wall.quality), wall.maps, wall.thick, sun[0], softness, leaks.sum, leaks.most });
            if (wall.leaves == 0) try expect(leaks.sum <= 40);
            after.add(leaks);
            const old = try stage.draw(under, false);
            defer allocator.free(old);
            before.add(.of(old));
        };
        errdefer std.debug.print("{s}, {d} maps, a wall of {d} m: {d} levels of light, and {d} with 1.0's bias\n", .{ @tagName(wall.quality), wall.maps, wall.thick, after.sum, before.sum });
        try expect(before.sum > 1000);
        try expect(@as(f32, @floatFromInt(after.sum)) <= wall.leaves * @as(f32, @floatFromInt(before.sum)) + 160);
    }
}

/// What can stripe itself: a floor, a slope, round things, one of them under a lit decal, and ground whose normals are its own.
const Alone = enum { floor, slope, ball, can, marked, hill };

fn alone(stage: *Stage, what: Alone) !void {
    switch (what) {
        .floor => _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 }),
        .slope => _ = try stage.put("cube", .{ .rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), 0.35), .scale = math.vec3(3, 0.05, 3) }),
        .ball => _ = try stage.put("sphere", .{ .scale = math.vec3(2, 2, 2) }),
        .marked => {
            // All of the ball is seen through the decal, which reads its faces back from the picture.
            _ = try stage.put("sphere", .{ .scale = math.vec3(2, 2, 2) });
            const mark = try stage.world.createEntity();
            try stage.world.setComponent(mark, Transform, .ident);
            try stage.world.setComponent(mark, components.Decal, .{ .size = math.vec3(3, 3, 3), .lit = true, .normal_fade = 0 });
            try stage.world.setComponent(mark, components.MaterialComponent, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
        },
        .can => _ = try stage.put("cylinder", .{ .scale = math.vec3(1.4, 2, 1.4) }),
        .hill => {
            const land = try stage.world.createEntity();
            try stage.world.setComponent(land, Transform, .{ .position = math.vec3(0, -1, 0) });
            try stage.world.setComponent(land, components.Terrain, .{ .size = 60, .resolution = 64, .height = 2, .frequency = 0.06, .octaves = 4, .seed = 3 });
        },
    }
}

test "no surface is striped by its own shadow" {
    // Under 1.0's bias a soft sun does stripe a floor: the test sees such a thing.
    var before = Light{};
    for (std.enums.values(Alone)) |what| for ([_]bool{ false, true }) |toon| {
        // A decal has no toon look.
        if (toon and what == .marked) continue;
        const stage = try Stage.create(.lookingAt(math.vec3(0.4, 1.9, 3.6), math.vec3(0, 0.1, 0)), 160, 90);
        defer stage.destroy();
        try alone(stage, what);
        if (toon) for ([_][]const Entity{ stage.world.entitiesWith(components.MeshRenderer), stage.world.entitiesWith(components.Terrain) }) |things| for (things) |thing| {
            try stage.world.setComponent(thing, components.MaterialComponent, .{ .model = .toon, .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
        };
        for ([_]Sun{
            // A soft shadow's reads have to follow a floor that goes a long way down in the map from one texel to the next.
            .{ .height = 1, .way = 35, .maps = 3, .softness = 1.2 },
            .{ .height = 2, .way = 35, .maps = 3, .softness = 1.2 },
            .{ .height = 3, .way = 35, .maps = 3, .softness = 1.2 },
            .{ .height = 10, .way = 80 },
            .{ .height = 20, .way = 100, .quality = .low },
            .{ .height = 50, .way = 260, .softness = 1.2, .quality = .medium },
            .{ .height = 70, .way = 305, .maps = 3 },
            .{ .height = 88, .way = 350, .softness = 1.2, .quality = .low },
        }) |sun| {
            // A low sun does throw a hill's own shadow on it.
            if (what == .hill and sun.height < 50) continue;
            const bare = try stage.draw(sun, null);
            defer allocator.free(bare);
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            const apart = Light.between(bare, picture);
            errdefer std.debug.print("{s}, toon {}, under {any}: {d} levels apart, {d} at most\n", .{ @tagName(what), toon, sun, apart.sum, apart.most });
            // Something is lit there, and shadows change nothing of it.
            try expect(Light.of(bare).most > 5);
            // A toon surface's filter is wider, and its rim may take one level of 255 from a floor.
            const small = apart.sum <= 40 or (toon and apart.most <= 1);
            if (small and (what != .floor or toon)) continue;
            const old = try stage.draw(sun, false);
            defer allocator.free(old);
            const olds = Light.between(bare, old);
            // Where a toon surface's light ends its wide filter reaches round the edge a little, less than 1.0's did.
            try expect(small or (toon and apart.sum <= olds.sum and apart.most <= olds.most));
            if (what == .floor and !toon) before.add(olds);
        }
    };
    try expect(before.sum > 1000);
}

test "a shadow begins at the foot of what throws it" {
    // Straight down on a post 6 cm thick and a metre high, by its foot: 1.2 m of floor across the picture.
    const across = 240;
    const metres = 1.2;
    var view = EntityCamera.lookingAt(math.vec3(0.5, 8, 0), math.vec3(0.5, 0, 0));
    view.up = math.vec3(0, 0, -1);
    view.mode = .orthographic;
    view.ortho_size = metres / 2.0;
    const stage = try Stage.create(view, across, across);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    _ = try stage.box(.{ 0, 0.5, 0 }, .{ 0.06, 1, 0.06 });
    for ([_]Quality{ .low, .medium, .high }) |quality| for ([_]f32{ 0, 1.2 }) |softness| {
        var gaps: [2]f32 = undefined;
        for (&gaps, [_]bool{ false, true }) |*gap, meets| {
            // From -X, so the shadow lies along the middle row to the right of the post.
            const picture = try stage.draw(.{ .height = 35, .way = -90, .softness = softness, .quality = quality }, meets);
            defer allocator.free(picture);
            const pixel = metres / @as(f32, across);
            const foot: usize = @intFromFloat((0.03 - (0.5 - metres / 2.0)) / pixel + 1);
            const lit = picture[(20 * across + across - 20) * 4 + 1];
            try expect(lit > 40);
            var at = foot;
            while (at < across and picture[(across / 2 * across + at) * 4 + 1] > lit / 2) at += 1;
            gap.* = @as(f32, @floatFromInt(at - foot)) * pixel;
        }
        errdefer std.debug.print("{s}, {d} wide: the shadow begins {d:.3} m from the foot, and {d:.3} m with 1.0's bias\n", .{ @tagName(quality), softness, gaps[1], gaps[0] });
        try expect(gaps[1] < 0.011);
        // One map over 40 m: 1.0's began up to 27 cm away.
        try expect(gaps[0] > 0.015);
    };
}

test "a board close over the ground throws its shadow under a high sun" {
    // Its top is 4.3 cm over the ground. Two texels are 4.8 cm here, as with an ordinary camera and one map over 40 m; where the light
    // falls so steeply 1.0's bias is 2.5 cm, and more than that would lose the shadow. What is right a map says that ends 6 m away.
    const stage = try Stage.create(.lookingAt(math.vec3(0.1, 0.5, -0.9), math.vec3(0, 0, -0.5)), 240, 160);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(24);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    _ = try stage.box(.{ 0, 0.04, 0 }, .{ 1, 0.006, 1 });
    for ([_]f32{ 0, 1.2 }) |softness| {
        const none = try stage.draw(.{ .height = 80, .way = 20 }, null);
        defer allocator.free(none);
        var dark = [2]u64{ 0, 0 };
        for (&dark, [_]f32{ 6, 80 }) |*sum, far| {
            const picture = try stage.draw(.{ .height = 80, .way = 20, .softness = softness, .far = far }, true);
            defer allocator.free(picture);
            sum.* = Light.between(none, picture).sum;
        }
        errdefer std.debug.print("{d} wide: the shadow takes {d} levels and should take {d}\n", .{ softness, dark[1], dark[0] });
        try expect(dark[0] > 100_000);
        try expect(dark[1] * 2 >= dark[0]);
    }
}

test "the foot of a wall in the light stays lit, under the sun and under a lamp" {
    // A map's texels at a wall's foot are the ground's before it, which is nearer to a low sun: dark teeth along the edge.
    for ([_]f32{ 0.3, 0.9 }) |turned| {
        const stage = try Stage.create(.lookingAt(math.vec3(-2.6, 1.1, 0.9), math.vec3(0, 0.25, 0)), 320, 180);
        defer stage.destroy();
        // The ground gives no light back, so what differs is the wall's.
        const ground = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
        stage.world.getComponentMut(ground, components.MaterialComponent).?.* = .{ .base_color = .{ 0, 0, 0, 1 }, .metallic = 1, .roughness = 1 };
        _ = try stage.put("cube", .{ .position = math.vec3(0.4, 0.5, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), turned), .scale = math.vec3(1, 1, 1) });
        // How much of that is left, all pixels together: next to nothing under a high sun, a thin line under a low one.
        const Foot = struct { height: f32, high: u64, medium: u64 };
        for ([_]Foot{
            .{ .height = 12, .high = 1000, .medium = 2800 },
            .{ .height = 25, .high = 600, .medium = 1500 },
            .{ .height = 50, .high = 40, .medium = 250 },
        }) |foot| for ([_]Quality{ .high, .medium }) |quality| {
            const sun = Sun{ .height = foot.height, .way = -90, .quality = quality };
            const bare = try stage.draw(sun, null);
            defer allocator.free(bare);
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            const apart = Light.between(bare, picture);
            errdefer std.debug.print("turned {d}, {any}: {d} levels darker, {d} at most\n", .{ turned, sun, apart.sum, apart.most });
            try expect(Light.of(bare).most > 60);
            try expect(apart.sum <= if (quality == .high) foot.high else foot.medium);
        };
        // With three maps next to nothing under any sun, but for single texels of the coarsest.
        for ([_]f32{ 12, 25 }) |height| for (std.enums.values(Quality)) |quality| {
            const sun = Sun{ .height = height, .way = -90, .maps = 3, .quality = quality };
            const bare = try stage.draw(sun, null);
            defer allocator.free(bare);
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            const apart = Light.between(bare, picture);
            errdefer std.debug.print("turned {d}, {any}: {d} levels darker, {d} at most\n", .{ turned, sun, apart.sum, apart.most });
            try expect(apart.sum <= if (height < 20) @as(u64, 300) else 20);
        };
        for ([_]f32{ 3, 6, 12 }) |away| {
            const lamp = Lamp{ .kind = .point, .away = away };
            const bare = try stage.light(lamp, null);
            defer allocator.free(bare);
            const picture = try stage.light(lamp, true);
            defer allocator.free(picture);
            const apart = Light.between(bare, picture);
            errdefer std.debug.print("turned {d}, {any}: {d} levels darker, {d} at most\n", .{ turned, lamp, apart.sum, apart.most });
            try expect(Light.of(bare).most > 60);
            try expect(apart.sum <= 150);
        }
    }
}

test "a hundred kilometres from the middle of the world nothing is speckled by its own shadow" {
    // A place there is rounded to 8 mm, which is more than a bias that is only for what lies aslant.
    const far = 100_000;
    const stage = try Stage.create(.lookingAt(math.vec3(far + 0.4, 1.9, far + 3.6), math.vec3(far, 0.1, far)), 160, 90);
    defer stage.destroy();
    _ = try stage.put("sphere", .{ .position = math.vec3(far, 0, far), .scale = math.vec3(2, 2, 2) });
    for ([_]f32{ 0, 1.2 }) |softness| for ([_][2]f32{ .{ 15, 40 }, .{ 40, 40 } }) |place| {
        const sun = Sun{ .height = place[0], .way = place[1], .maps = 3, .softness = softness };
        const bare = try stage.draw(sun, null);
        defer allocator.free(bare);
        const picture = try stage.draw(sun, true);
        defer allocator.free(picture);
        const apart = Light.between(bare, picture);
        errdefer std.debug.print("{any}: {d} levels apart, {d} at most\n", .{ sun, apart.sum, apart.most });
        try expect(Light.of(bare).most > 100);
        // A renderer that rounds more, as a software one does, loses single pixels that 1.0 lost too, and many more.
        const old = try stage.draw(sun, false);
        defer allocator.free(old);
        try expect(apart.sum <= @max(60, Light.between(bare, old).sum / 4));
    };
}

test "a thin thing throws its shadow under a wide sun as well, all along it" {
    // Straight down on a stick over the floor. A soft shadow looks for what is before it with a few reads far apart, and where they
    // step over the stick its shadow is missing, or as dark as a hard one: a row of dots.
    const across = 160;
    // `.least`: how light it stays, for something so thin hides only a part of a wide sun.
    const Case = struct { thick: f32, high: f32, softness: f32, least: u32 = 0 };
    for ([_]Case{
        .{ .thick = 0.03, .high = 0.4, .softness = 1.2 },
        .{ .thick = 0.015, .high = 1.5, .softness = 1.2, .least = 130 },
        .{ .thick = 0.015, .high = 0.4, .softness = 0.5 },
        .{ .thick = 0.015, .high = 0.4, .softness = 3 },
        .{ .thick = 0.015, .high = 0.4, .softness = 6, .least = 140 },
        .{ .thick = 0.015, .high = 0.15, .softness = 10 },
    }) |case| {
        var view = EntityCamera.lookingAt(math.vec3(0, 8, 0), math.vec3(0, 0, 0));
        view.up = math.vec3(0, 0, -1);
        view.mode = .orthographic;
        view.ortho_size = 0.6;
        const stage = try Stage.create(view, across, across);
        defer stage.destroy();
        _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
        _ = try stage.box(.{ -case.high, case.high, 0 }, .{ case.thick, case.thick, 6 });
        // Its shadow lies along the middle of the picture.
        const picture = try stage.draw(.{ .height = 45, .way = -90, .maps = enough(case.softness), .softness = case.softness }, true);
        defer allocator.free(picture);
        // How far a pixel strays from the mean of those in line with it.
        var strays: u32 = 0;
        var darkest: u32 = 255;
        for (across / 2 - 32..across / 2 + 32) |column| {
            var sum: u32 = 0;
            for (0..across) |row| sum += picture[(row * across + column) * 4 + 1];
            const mean = sum / across;
            darkest = @min(darkest, mean);
            for (0..across) |row| strays = @max(strays, @abs(@as(i32, picture[(row * across + column) * 4 + 1]) - @as(i32, @intCast(mean))));
        }
        const lit = picture[(across / 2 * across + across - 20) * 4 + 1];
        errdefer std.debug.print("{any}: a pixel strays by {d}, the shadow is {d} dark, the floor {d}\n", .{ case, strays, darkest, lit });
        try expect(lit > 100 and darkest < lit);
        if (case.softness < 2) try expect(darkest < @as(u32, lit) * 9 / 10);
        try expect(darkest >= case.least and strays <= 50);
    }
}

test "a board close over the ground throws its shadow in the second of three maps as well" {
    // 41 m away, where a texel is 2 to 3 cm wide, and so near to it only because the camera sees 1.5 m there. How sure a map is of the
    // ground under the board that map has to say: the first, which ends before it, holds nothing there and would call it lit.
    const stage = try Stage.create(.lookingAt(math.vec3(-10.8, 7, 40.8), math.vec3(0, 0.45, 0)), 240, 160);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(2);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    _ = try stage.box(.{ 0, 0.06, 0 }, .{ 1, 0.02, 1 });
    for ([_][2]f32{ .{ 28, 0 }, .{ 45, 0 }, .{ 45, 0.5 }, .{ 45, 1 } }) |light| {
        const sun = Sun{ .height = light[0], .way = 35, .softness = light[1], .maps = 3, .far = 200 };
        const right = try stage.draw(.{ .height = sun.height, .way = sun.way, .softness = sun.softness, .maps = 4, .far = 44.4 }, true);
        defer allocator.free(right);
        // How much lighter than that 1.0's way and this one are.
        var bright = [2]u64{ 0, 0 };
        for (&bright, [_]bool{ false, true }) |*sum, meets| {
            const picture = try stage.draw(sun, meets);
            defer allocator.free(picture);
            for (0..right.len / 4) |pixel| sum.* += picture[pixel * 4 + 1] -| right[pixel * 4 + 1];
        }
        errdefer std.debug.print("the sun {d} degrees high and {d} wide: {d} levels too bright, and {d} in 1.0's way\n", .{ sun.height, sun.softness, bright[1], bright[0] });
        try expect(bright[0] > 50_000);
        try expect(bright[1] < 20_000);
    }
}

test "a pipe on a wall has no row of dots beside it" {
    // Its shadow begins under it, and beside it the wall lies in the light. With one map over 40 m a texel is 2.4 cm wide, the pipe 6 cm
    // and 3 cm off the wall: from texel to texel its own shadow reached out from behind it as a dot, all along it.
    const across = 640;
    const stage = try Stage.create(.lookingAt(math.vec3(0.25, 1.3, 1.2), math.vec3(0.15, 1.1, 0)), across, 360);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(50);
    _ = try stage.box(.{ 0, 1.5, -0.1 }, .{ 5, 3, 0.2 });
    _ = try stage.put("cylinder", .{
        .position = math.vec3(0, 0.75, 0.06),
        .rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), std.math.degreesToRadians(3)),
        .scale = math.vec3(0.06, 1.4, 0.06),
    });
    for ([_]f32{ 0, 0.5, 1.4 }) |softness| for ([_][2]f32{ .{ 20, 68 }, .{ 20, 75 }, .{ 35, 75 }, .{ 50, 68 } }) |light| {
        const picture = try stage.draw(.{ .height = light[0], .way = light[1], .softness = softness }, true);
        defer allocator.free(picture);
        // A shadow along the pipe is as dark three pixels further up and down, a dot is not.
        var dots: u32 = 0;
        for (3 * across..picture.len / 4 - 3 * across) |at| {
            dots += @intFromBool(@min(picture[(at - 3 * across) * 4 + 1], picture[(at + 3 * across) * 4 + 1]) > picture[at * 4 + 1] +| 8);
        }
        errdefer std.debug.print("the sun {d} degrees high, {d} round and {d} wide: {d} pixels lie in a dot\n", .{ light[0], light[1], softness, dots });
        try expect(Light.of(picture).sum > 1_000_000);
        try expect(dots == 0);
    };
}

/// How many pixels stand out from the nine round them by more than `levels`: grain, for an edge has neighbours of its own kind.
fn lonely(picture: []const u8, across: usize, levels: u8) u32 {
    var count: u32 = 0;
    for (1..picture.len / 4 / across - 1) |row| for (1..across - 1) |column| {
        const at = row * across + column;
        var round: [9]u8 = undefined;
        for (&round, 0..) |*level, step| level.* = picture[((row + step / 3 - 1) * across + column + step % 3 - 1) * 4 + 1];
        std.mem.sortUnstable(u8, &round, {}, std.sort.asc(u8));
        count += @intFromBool(@max(picture[at * 4 + 1], round[4]) - @min(picture[at * 4 + 1], round[4]) > levels);
    };
    return count;
}

/// A wall seen from the front, with pipes and signs 3 to 25 cm before it and a board over them.
fn pipes(across: u32, high: u32) !*Stage {
    const stage = try Stage.create(.lookingAt(math.vec3(0, 1.6, 3.4), math.vec3(0, 1.25, 0)), across, high);
    stage.view.fov_y = std.math.degreesToRadians(50);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    _ = try stage.box(.{ 0, 1.5, -0.1 }, .{ 5, 3, 0.2 });
    _ = try stage.box(.{ 0, 2.75, 0.2 }, .{ 5, 0.06, 0.4 });
    for ([_]f32{ 0.03, 0.06, 0.1, 0.16, 0.25 }, 0..) |off, index| {
        const at = -1.7 + 0.55 * @as(f32, @floatFromInt(index));
        _ = try stage.put("cylinder", .{ .position = math.vec3(at, 0.75, off + 0.03), .scale = math.vec3(0.06, 1.4, 0.06) });
        _ = try stage.box(.{ at, 1.9, off + 0.01 }, .{ 0.4, 0.5, 0.02 });
    }
    return stage;
}

test "with one map pipes and signs on a wall throw no grain under a sun as wide as the real one, nor a little wider" {
    // A wide filter's reads find the next pipe there, and beside each it was all grain from about two degrees on.
    const across = 1280;
    const stage = try pipes(across, 720);
    defer stage.destroy();
    for ([_][2]f32{ .{ 20, 68 }, .{ 35, -70 } }) |light| for ([_]f32{ 0.5, 1.4 }) |softness| {
        var grains: [2]u32 = undefined;
        for (&grains, [_]bool{ false, true }) |*grain, meets| {
            const picture = try stage.draw(.{ .height = light[0], .way = light[1], .softness = softness }, meets);
            defer allocator.free(picture);
            grain.* = lonely(picture, across, 6);
        }
        errdefer std.debug.print("the sun {d} degrees high, {d} round and {d} wide: {d} lonely pixels, {d} in 1.0's way\n", .{ light[0], light[1], softness, grains[1], grains[0] });
        // Measured: 35 to 66 hundredths of it.
        try expect(grains[0] > 500 and grains[1] * 4 <= grains[0] * 3);
    };
}

/// A wall seen from the front, a pipe 5 cm before it and a roof far off whose shadow begins below: the sun comes along the wall.
const Pipe = struct {
    stage: *Stage,

    const across = 640;
    /// Left of the pipe, where its own shadow falls: so many columns, and rows that end above the roof's shadow and below its edge.
    const columns = 66;
    const above = 110;
    const below = 215;

    fn create() !Pipe {
        const stage = try Stage.create(.lookingAt(math.vec3(2.2, 1.7, 2.0), math.vec3(2.2, 1.6, -0.1)), across, 360);
        errdefer stage.destroy();
        stage.view.fov_y = std.math.degreesToRadians(60);
        _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
        _ = try stage.box(.{ 2.6, 2, -0.1 }, .{ 8, 4, 0.2 });
        _ = try stage.box(.{ 0.6, 2, 0.08 }, .{ 0.05, 4, 0.05 });
        _ = try stage.box(.{ 12.2, 5, 1.9 }, .{ 6, 0.2, 6 });
        return .{ .stage = stage };
    }

    /// The green of that part of the picture, from row `first` to `last`.
    fn part(self: Pipe, sun: Sun, meets: bool, first: usize, last: usize) ![]u8 {
        const picture = try self.stage.draw(sun, meets);
        defer allocator.free(picture);
        const out = try allocator.alloc(u8, columns * (last - first));
        for (out, 0..) |*level, at| level.* = picture[((first + at / columns) * across + at % columns) * 4 + 1];
        return out;
    }

    /// How many pixels stand out from both beside them by more than `levels`.
    fn dots(seen: []const u8, levels: u8) u32 {
        var count: u32 = 0;
        for (1..seen.len - 1) |at| {
            const column = at % columns;
            if (column == 0 or column == columns - 1) continue;
            const low = @min(seen[at - 1], seen[at + 1]);
            const high = @max(seen[at - 1], seen[at + 1]);
            count += @intFromBool(seen[at] > high +| levels or seen[at] +| levels < low);
        }
        return count;
    }
};

test "a pipe on a wall has no grain beside it however wide the sun is that shines along the wall" {
    // Its shadow falls far to the side there, and the search's reads that met the pipe itself made the wall between the two dark,
    // pixel by pixel. A roof far off is what throws the wide edge.
    const pipe: Pipe = try .create();
    defer pipe.stage.destroy();
    var most: u32 = 0;
    for ([_]Quality{ .medium, .high }) |quality| for ([_]u32{ 1, 3 }) |maps| {
        var sun = Sun{ .height = 20, .way = 75, .maps = maps, .quality = quality, .far = if (maps == 3) 80 else 40 };
        // The steps of a coarse map's narrow shadows stand out as well, under a sun without a size too.
        const steps = try pipe.part(sun, true, 0, Pipe.above);
        defer allocator.free(steps);
        for ([_]f32{ 0.25, 0.5, 0.7, 1, 1.4, 2, 3 }) |softness| {
            sun.softness = softness;
            const seen = try pipe.part(sun, true, 0, Pipe.above);
            defer allocator.free(seen);
            const grain = Pipe.dots(seen, 8) -| Pipe.dots(steps, 8);
            errdefer std.debug.print("{any}: {d} dots\n", .{ sun, grain });
            most = @max(most, grain);
            try expect(grain <= 5);
        }
    };
    std.debug.print("beside a pipe the sun shines past: {d} dots at most\n", .{most});
}

/// The light that a level of a picture stands for, 1 at the brightest.
fn lightOf(level: u8) f32 {
    return std.math.pow(f32, @as(f32, @floatFromInt(level)) / 255, 2.2);
}

test "the wide edge of a soft sun's shadow has no more grain than all four pixels' rays leave together" {
    // Straight down on the edge of a board 6 m over the floor, wide in the picture: every pixel of a column ought to be as light as the others.
    const across = 160;
    var view = EntityCamera.lookingAt(math.vec3(0, 12, 0), math.vec3(0, 0, 0));
    view.up = math.vec3(0, 0, -1);
    view.mode = .orthographic;
    view.ortho_size = 0.4;
    for ([_]Quality{ .high, .medium }) |quality| for ([_]f32{ 1, 3 }) |softness| {
        const stage = try Stage.create(view, across, across);
        defer stage.destroy();
        _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
        _ = try stage.box(.{ -6 - 10, 6, 0 }, .{ 20, 0.2, 40 });
        const picture = try stage.draw(.{ .height = 45, .way = -90, .maps = 3, .quality = quality, .softness = softness }, true);
        defer allocator.free(picture);
        var squares: f64 = 0;
        var pixels: f64 = 0;
        for (0..across) |column| {
            var sum: f64 = 0;
            for (0..across) |row| sum += lightOf(picture[(row * across + column) * 4 + 1]);
            const mean = sum / across;
            for (0..across) |row| squares += std.math.pow(f64, lightOf(picture[(row * across + column) * 4 + 1]) - mean, 2);
            pixels += across;
        }
        const grain = @sqrt(squares / pixels) * 255;
        std.debug.print("{t}, {d} degrees: a grain of {d:.2} levels\n", .{ quality, softness, grain });
        // 2.6 and 4.3 at most; at 1 degree it is 5.3 where each pixel knows of its own rays alone.
        try expect(grain < @as(f64, if (softness > 1) 5.5 else 4));
    };
}

test "light that comes past a narrow beam reaches the ground before a low board, wherever the texels of the map fall" {
    // The shade of a beam 8 m up ends where the shade of a board close over the ground begins. Between them lies a strip of light about as wide as a
    // texel: one drawing of the map has it and the next one doesn't, and the ground there must not go dark with it.
    const across = 128;
    var view = EntityCamera.lookingAt(math.vec3(-4, 2.4, 0), math.vec3(0, 0, 0));
    view.mode = .orthographic;
    view.ortho_size = 0.25;
    const stage = try Stage.create(view, across, across);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    _ = try stage.box(.{ 2.8, 0.3, 0 }, .{ 6, 0.02, 40 });
    const beam = try stage.box(.{ -8, 8, 0 }, .{ 0.08, 0.08, 40 });
    const sun = Sun{ .height = 45, .way = -90, .maps = 3, .softness = 1, .far = 60 };
    const suns = 32;
    var least: f32 = 1;
    var most: f32 = -1;
    for (0..12) |number| {
        const aside = -0.04 + 0.005 * @as(f32, @floatFromInt(number));
        stage.world.getComponentMut(beam, Transform).?.position = math.vec3(-8 + aside, 8, 0);
        // The ground from 12 to 3 cm before the shade of the board.
        const Strip = struct {
            fn of(picture: []const u8) f32 {
                var sum: f32 = 0;
                for (56..68) |row| for (0..across) |column| {
                    sum += lightOf(picture[(row * across + column) * 4 + 1]) / (12 * across);
                };
                return sum;
            }
        };
        var truth: f32 = 0;
        for (0..suns) |piece| {
            const picture = try stage.draw(sun.piece(suns, piece), true);
            defer allocator.free(picture);
            truth += Strip.of(picture) / suns;
        }
        const picture = try stage.draw(sun, true);
        defer allocator.free(picture);
        const apart = Strip.of(picture) - truth;
        std.debug.print("a beam {d:.3} m aside: light {d:.3}, truly {d:.3}\n", .{ aside, Strip.of(picture), truth });
        least = @min(least, apart);
        most = @max(most, apart);
    }
    errdefer std.debug.print("from {d:.3} too dark to {d:.3} too light\n", .{ -least, most });
    // A pixel that called itself dark because its own quarter of the rays had met nothing open made it 0.10 too dark.
    try expect(least > -0.085 and most < 0.085);
}

test "what is small keeps its own shadow in the wide shade of what is far above it, and throws none beside that" {
    // 1.0 has one width for all that shades a point, so under a beam the shadows of posts are gone. And a point that the beam hides from the
    // map asks beside it: straight out from under the beam that met the post next to the point, and drew it a shadow it doesn't throw.
    const side = 400;
    // Where on the ground the shades of the beams cross, 8 m below them, under a sun 45 degrees high from +Z.
    const middle: f32 = -8;
    const stage = try Stage.create(.lookingAt(math.vec3(0, 7, middle + 0.01), math.vec3(0, 0, middle)), side, side);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(45);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    _ = try stage.box(.{ 0, 8, 0 }, .{ 40, 0.3, 0.3 });
    _ = try stage.box(.{ 0, 8, 0 }, .{ 0.3, 0.3, 40 });
    _ = try stage.put("sphere", .{ .position = math.vec3(-1.4, 0.25, middle + 0.75), .scale = math.vec3(0.5, 0.5, 0.5) });
    for ([_]math.Vec{ math.vec3(0.9, 0.4, middle + 0.1), math.vec3(-0.35, 0.4, middle + 0.9), math.vec3(0.4, 0.4, middle - 0.6) }) |post| _ = try stage.box(.{ post[0], post[1], post[2] }, .{ 0.1, 0.8, 0.1 });
    _ = try stage.box(.{ 1.5, 0.1, middle }, .{ 0.06, 0.06, 2.6 });
    _ = try stage.box(.{ -0.9, 0.3, middle - 1.2 }, .{ 0.7, 0.04, 0.5 });
    const suns = 32;
    var worse: u32 = 0;
    for ([_]f32{ 0, 25 }) |way| for ([_]f32{ 1, 3 }) |softness| {
        const sun = Sun{ .height = 45, .way = way, .maps = 3, .softness = softness, .far = 60 };
        // In light, and not in the picture's levels, or the mean of a lit and a dark one is too dark.
        var sum: [side * side]f32 = @splat(0);
        for (0..suns) |number| {
            const picture = try stage.draw(sun.piece(suns, number), true);
            defer allocator.free(picture);
            for (&sum, 0..) |*all, at| all.* += lightOf(picture[at * 4 + 1]) / suns;
        }
        for ([_]Quality{ .medium, .high }) |quality| {
            var off: [2]u32 = @splat(0);
            for (&off, [_]bool{ false, true }) |*count, meets| {
                var one = if (meets) sun else sun.before();
                one.quality = quality;
                const picture = try stage.draw(one, meets);
                defer allocator.free(picture);
                for (sum, 0..) |all, at| count.* += @intFromBool(@abs(all - lightOf(picture[at * 4 + 1])) > 0.25);
            }
            std.debug.print("small things under two beams, {s}, sun {d} degrees wide from {d}: {d} pixels far off, {d} in 1.0's way\n", .{ @tagName(quality), softness, way, off[1], off[0] });
            worse += @intFromBool(off[1] * 2 >= off[0]);
        }
    };
    try std.testing.expectEqual(0, worse);
}

test "what stands close keeps its whole shadow where bars high above throw theirs over it" {
    // Under a bar the map tells of the bar alone. A point that took the light beyond the wall's foot for its own drew a light wedge into
    // the wall's shadow and a light line along its foot, and most of the ball's was gone.
    const side = 400;
    const stage = try Stage.create(.lookingAt(math.vec3(0.3, 4, 0.01), math.vec3(0.3, 0, 0)), side, side);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(45);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    _ = try stage.box(.{ 1.1, 0.4, 0 }, .{ 0.1, 0.8, 2.2 });
    _ = try stage.put("sphere", .{ .position = math.vec3(0.5, 0.3, 0.7), .scale = math.vec3(0.35, 0.35, 0.35) });
    try barsAbove(stage);
    const suns = 32;
    var most: u32 = 0;
    for ([_]f32{ 22, 22.6, 23.2, 23.8 }) |way| {
        const sun = Sun{ .height = 42, .way = way, .maps = 3, .softness = 1, .far = 60 };
        var sum: [side * side]f32 = @splat(0);
        for (0..suns) |number| {
            const picture = try stage.draw(sun.piece(suns, number), true);
            defer allocator.free(picture);
            for (&sum, 0..) |*all, at| all.* += lightOf(picture[at * 4 + 1]) / suns;
        }
        for ([_]Quality{ .medium, .high }) |quality| {
            var one = sun;
            one.quality = quality;
            const picture = try stage.draw(one, true);
            defer allocator.free(picture);
            const torn = try largestTorn(&sum, picture, side);
            std.debug.print("near shadows under bars, {s}, sun from {d}: {d} pixels of light in the largest patch\n", .{ @tagName(quality), way, torn });
            most = @max(most, torn);
        }
    }
    try expect(most <= 60);
}

/// Bars crosswise 10 m up, whose shades cross at the middle of the ground under a sun 42 degrees high from 22 degrees.
fn barsAbove(stage: *Stage) !void {
    for (0..7) |bar| {
        const aside = 0.8 * (@as(f32, @floatFromInt(bar)) - 3);
        _ = try stage.box(.{ 4.3 + aside, 10, 10.2 }, .{ 0.12, 0.12, 7 });
        _ = try stage.box(.{ 4.3, 10, 10.2 + aside }, .{ 7, 0.12, 0.12 });
    }
}

test "the ground under bars high above has no dark cracks under a wide sun" {
    // Where a point in the map lies under a bar and the next one doesn't, the two looked in different places for what stands close, and a dark
    // line ran over ground on which such a sun leaves only soft shades.
    const side = 400;
    const stage = try Stage.create(.lookingAt(math.vec3(0.3, 4, 0.01), math.vec3(0.3, 0, 0)), side, side);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(45);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    try barsAbove(stage);
    var most: u32 = 0;
    for ([_]f32{ 2, 3 }) |wide| for ([_]Quality{ .medium, .high }) |quality| {
        const picture = try stage.draw(.{ .height = 42, .way = 22, .maps = 3, .softness = wide, .far = 60, .quality = quality }, true);
        defer allocator.free(picture);
        const cracks = cracksOf(side, picture);
        std.debug.print("cracks under bars, {s}, a sun {d} degrees wide: {d} squares\n", .{ @tagName(quality), wide, cracks });
        most = @max(most, cracks);
    };
    try expect(most <= 5);
}

/// How many squares of 4 by 12 pixels in `picture` are part of a dark line that runs up and down in it: darker than those 8 pixels off on either
/// side by more than 6 percent of the full light, with another such one above or below. Grain leaves single ones.
fn cracksOf(comptime side: usize, picture: []const u8) u32 {
    const across = side / 4;
    const down = side / 12;
    var light: [across * down]f32 = @splat(0);
    for (0..down * 12) |y| for (0..across * 4) |x| {
        light[y / 12 * across + x / 4] += lightOf(picture[(y * side + x) * 4 + 1]) / (4 * 12);
    };
    const full = std.mem.max(f32, &light);
    var dark: [across * down]bool = @splat(false);
    for (0..down) |y| for (2..across - 2) |x| {
        const at = y * across + x;
        dark[at] = @min(light[at - 2], light[at + 2]) - light[at] > 0.06 * full;
    };
    var count: u32 = 0;
    for (1..down - 1) |y| for (2..across - 2) |x| {
        const at = y * across + x;
        if (dark[at] and (std.mem.findScalar(bool, dark[at - across - 1 ..][0..3], true) != null or std.mem.findScalar(bool, dark[at + across - 1 ..][0..3], true) != null)) count += 1;
    };
    return count;
}

/// The most pixels in one patch that are lit in `picture` and lie in the middle of what is dark in `truth`, both `side` pixels wide.
fn largestTorn(truth: []const f32, picture: []const u8, side: usize) !u32 {
    var full: f32 = 0;
    for (truth) |light| full = @max(full, light);
    const torn = try allocator.alloc(bool, truth.len);
    defer allocator.free(torn);
    @memset(torn, false);
    for (3..side - 3) |y| for (3..side - 3) |x| {
        var dark = true;
        for (y - 3..y + 4) |row| for (truth[row * side + x - 3 ..][0..7]) |light| {
            dark = dark and light < 0.02 * full;
        };
        torn[y * side + x] = dark and lightOf(picture[(y * side + x) * 4 + 1]) > 0.06 * full;
    };
    var most: u32 = 0;
    var open: std.ArrayList(usize) = .empty;
    defer open.deinit(allocator);
    for (0..torn.len) |first| {
        if (!torn[first]) continue;
        torn[first] = false;
        try open.append(allocator, first);
        var count: u32 = 0;
        while (open.pop()) |at| {
            count += 1;
            for ([_]usize{ at - 1, at + 1, at - side, at + side }) |next| if (torn[next]) {
                torn[next] = false;
                try open.append(allocator, next);
            };
        }
        most = @max(most, count);
    }
    return most;
}

/// By how many levels one of these rows is lighter, all in all, than the lighter one of the two beside it.
fn lineOfLight(picture: []const u8, across: usize, rows: [2]usize) f32 {
    var most: f32 = 0;
    for (rows[0]..rows[1]) |y| {
        var three: [3]f32 = @splat(0);
        for (&three, y - 1..) |*all, row| {
            for (0..across) |x| all.* += @floatFromInt(picture[(row * across + x) * 4 + 1]);
        }
        most = @max(most, (three[1] - @max(three[0], three[2])) / @as(f32, @floatFromInt(across)));
    }
    return most;
}

test "no line of light runs through a soft sun's wide edges where two of its maps meet, nor where the last one ends" {
    // The four pixels of a quad put together what they found. Across a split they ask different maps, and past the last one none.
    const across = 240;
    const high = 160;
    const middle = high / 2;
    const stage = try Stage.create(.lookingAt(math.vec3(0, 1, 0), math.vec3(-1, 0, -1)), across, high);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    // Bars ten metres up over all the ground that is seen: every split lies in their wide edges, and no edge along the picture's rows.
    for (0..100) |bar| {
        const along: f32 = 0.8 * @as(f32, @floatFromInt(bar));
        _ = try stage.box(.{ -5, 10, 20 - along }, .{ 80, 0.12, 0.12 });
        _ = try stage.box(.{ -45 + along, 10, -20 }, .{ 0.12, 0.12, 80 });
    }
    const fov: f32 = std.math.degreesToRadians(20.0);
    var most: f32 = 0;
    for ([_]u32{ 1, 2, 3, 4 }) |maps| for ([_]f32{ 0, 0.1 }) |blend| for ([_]Quality{ .medium, .high }) |quality| {
        const sun = Sun{ .height = 42, .way = 22, .maps = maps, .softness = 1, .quality = quality, .far = 30, .blend = blend };
        for (shadow_system.cascadeSplits(stage.view.near, sun.far, maps)[0..maps]) |end| {
            // Each split in turn lies one row below the middle of the picture, which is between the two rows of a quad.
            const up = end * @sin(0.3);
            const down = 0.3 + fov / high;
            stage.view = .lookingAt(math.vec3(0, up, 0), math.vec3(-0.5 * @cos(down), up - @sin(down), -0.866 * @cos(down)));
            stage.view.fov_y = fov;
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            const line = lineOfLight(picture, across, .{ middle - 4, middle + 4 });
            const beside = @max(lineOfLight(picture, across, .{ middle - 24, middle - 4 }), lineOfLight(picture, across, .{ middle + 4, middle + 24 }));
            if (line > beside + 2) std.debug.print("a line of light {d:.1} levels bright, {d:.1} beside it, {d:.2} m away: {any}\n", .{ line, beside, end, sun });
            most = @max(most, line - beside);
        }
    };
    std.debug.print("the brightest line where two of a sun's maps meet: {d:.1} levels more than beside it\n", .{most});
    try expect(most <= 5);
}

test "nothing as high as a person has black marks on its top in the wide shade of a grid" {
    // The search for what stands close took the side of the thing itself, seen below its rim, for a wall before the point.
    const side = 400;
    const stage = try Stage.create(.lookingAt(math.vec3(0, 3.8, 0.01), math.vec3(0, 1.8, 0)), side, side);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    const person = try stage.box(.{ 0, 0.9, 0 }, .{ 0.5, 1.8, 0.4 });
    // Bars 12 cm thick and 80 cm apart, ten metres up.
    for (0..7) |bar| {
        const along: f32 = 0.8 * @as(f32, @floatFromInt(bar));
        _ = try stage.box(.{ 3.2 + along, 10, 9.2 }, .{ 0.12, 0.12, 7 });
        _ = try stage.box(.{ 5.6, 10, 6.8 + along }, .{ 7, 0.12, 0.12 });
    }
    const suns = 32;
    var most: u32 = 0;
    for ([_]f32{ 0, 0.5, 0.75 }) |aside| {
        try stage.world.setComponent(person, Transform, .{ .position = math.vec3(aside, 0.9, 0), .scale = math.vec3(0.5, 1.8, 0.4) });
        stage.view = .lookingAt(math.vec3(aside, 3.8, 0.01), math.vec3(aside, 1.8, 0));
        stage.view.fov_y = std.math.degreesToRadians(45);
        const sun = Sun{ .height = 42, .way = 22, .maps = 3, .softness = 2, .far = 80 };
        var truth: [side * side]f32 = @splat(0);
        for (0..suns) |number| {
            const picture = try stage.draw(sun.piece(suns, number), true);
            defer allocator.free(picture);
            for (&truth, 0..) |*all, at| all.* += lightOf(picture[at * 4 + 1]) / suns;
        }
        const full = std.mem.max(f32, &truth);
        for ([_]Quality{ .medium, .high }) |quality| {
            var one = sun;
            one.quality = quality;
            const picture = try stage.draw(one, true);
            defer allocator.free(picture);
            // The top is 120 pixels wide and 96 high in the middle of the picture.
            var marks: u32 = 0;
            for (side / 2 - 46..side / 2 + 46) |y| for (side / 2 - 58..side / 2 + 58) |x| {
                const at = y * side + x;
                if (truth[at] > 0.1 * full and lightOf(picture[at * 4 + 1]) < 0.02 * full) marks += 1;
            };
            std.debug.print("black marks on a person's top, {s}, {d} m aside: {d} of {d} pixels\n", .{ @tagName(quality), aside, marks, 92 * 116 });
            most = @max(most, marks);
        }
    }
    try expect(most <= 20);
}

test "the shadow of a pipe goes on where the wide edge of a roof's lies over it, without dots or a frayed edge" {
    // Behind the roof the map doesn't tell of the pipe. What does is the place where the way out from behind it ends.
    const pipe: Pipe = try .create();
    defer pipe.stage.destroy();
    var most: usize = 0;
    for ([_]f32{ 1, 2, 3 }) |softness| {
        for ([_]Quality{ .medium, .high }) |quality| for ([_]u32{ 1, 3 }) |maps| {
            const sun = Sun{ .height = 20, .way = 75, .maps = maps, .softness = softness, .quality = quality, .far = if (maps == 3) 80 else 40 };
            const seen = try pipe.part(sun, true, Pipe.above, Pipe.below);
            defer allocator.free(seen);
            const dots = Pipe.dots(seen, 40);
            errdefer std.debug.print("{any}: {d} dots\n", .{ sun, dots });
            most = @max(most, dots);
            try expect(dots <= 15);
        };
        // The true picture is the mean of many small suns all over the wide one. Only the finest maps show the pipe's shadow whole.
        const suns = 32;
        const sun = Sun{ .height = 20, .way = 75, .maps = 3, .softness = softness, .far = 80 };
        var sum: [Pipe.columns * (Pipe.below - Pipe.above)]u32 = @splat(0);
        for (0..suns) |number| {
            const seen = try pipe.part(sun.piece(suns, number), true, Pipe.above, Pipe.below);
            defer allocator.free(seen);
            for (&sum, seen) |*all, level| all.* += level;
        }
        var off: [2]u32 = @splat(0);
        for (&off, [_]bool{ false, true }) |*count, meets| {
            const seen = try pipe.part(if (meets) sun else sun.before(), meets, Pipe.above, Pipe.below);
            defer allocator.free(seen);
            for (sum, seen) |all, level| count.* += @intFromBool(@abs(@as(i32, @intCast(all / suns)) - level) > 48);
        }
        std.debug.print("where a pipe's shadow runs into a wide edge, sun {d} degrees wide: {d} pixels far off, {d} in 1.0's way\n", .{ softness, off[1], off[0] });
        try expect(off[1] * 2 < off[0]);
    }
    std.debug.print("where a pipe's shadow runs into a wide edge: {d} dots at most\n", .{most});
}

test "a closed room built onto a tower stays dark under a soft sun" {
    // The map holds the tower before one end of the room and the room's own roof before the other. Where a read that meets the roof counted
    // as open sky the sun shone in, and a steep one past both: at a point behind the tower's edge the map doesn't tell of the roof.
    const stage = try Stage.create(.lookingAt(math.vec3(0, 1.2, 0), math.vec3(-1.5, 1.9, 0.4)), 240, 180);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    try room(stage, 0.1);
    _ = try stage.box(.{ 4.1, 6, 0 }, .{ 4, 12, 3.2 });
    _ = try stage.box(.{ 0.6, 2.9, -0.7 }, .{ 0.6, 0.8, 0.6 });
    _ = try stage.box(.{ 0.2, 5.5, -1.2 }, .{ 5, 0.1, 0.2 });
    const widths = [_]f32{ 1, 1.4, 3 };
    var most: [widths.len]u64 = @splat(0);
    for ([_][2]math.Vec{ .{ math.vec3(0, 1.2, 0), math.vec3(-1.5, 1.9, 0.4) }, .{ math.vec3(-1.6, 1.2, 0), math.vec3(2, 1.7, 0) } }) |look| {
        stage.view = .lookingAt(look[0], look[1]);
        stage.view.fov_y = std.math.degreesToRadians(90);
        for ([_]Quality{ .medium, .high }) |quality| for ([_][2]f32{ .{ 40, 75 }, .{ 70, 110 }, .{ 70, 70 }, .{ 75, 100 }, .{ 60, 120 } }) |light| for (widths, &most) |softness, *lightest| {
            const picture = try stage.draw(.{ .height = light[0], .way = light[1], .maps = 3, .softness = softness, .quality = quality }, true);
            defer allocator.free(picture);
            lightest.* = @max(lightest.*, Light.of(picture).sum);
        };
    }
    std.debug.print("a closed room onto a tower, suns 1, 1.4 and 3 degrees wide: {any} levels of light at most\n", .{most});
    // In all its pixels together. Where the sun looks along the joint of two walls a wide one leaves a line of some.
    for (most, [_]u64{ 200, 500, 2500 }) |lightest, limit| try expect(lightest <= limit);
}

test "a post in a wall's wide shade draws no line on the ground before its foot" {
    // From the ground before the post the map shows the wall, and above that the post. It doesn't go on down to that ground: it ends at its foot.
    const wide = 320;
    const high = 240;
    // The wall's shade ends just behind the posts, so their feet are hidden and their heads are not. Once without them and once with them;
    // they are at the picture's upper end, and only the ground before them counts.
    var stages: [2]*Stage = undefined;
    for (&stages, 0..) |*stage, posts| {
        stage.* = try .create(.lookingAt(math.vec3(0, 3, 0.51), math.vec3(0, 0, 0.5)), wide, high);
        errdefer stage.*.destroy();
        stage.*.view.fov_y = std.math.degreesToRadians(30);
        _ = try stage.*.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
        _ = try stage.*.box(.{ 5, 2, 6 }, .{ 10, 4, 0.2 });
        for ([_]f32{ 0.04, 0.14 }) |across| if (posts > 0) {
            _ = try stage.*.box(.{ across, 0.4, -0.1 }, .{ 0.06, 0.8, 0.06 });
        };
    }
    defer for (stages) |stage| stage.destroy();
    var most: u32 = 0;
    for ([_]Quality{ .medium, .high }) |quality| for ([_]f32{ 1, 2, 3 }) |softness| for ([_]u32{ 1, 3 }) |maps| {
        const sun = Sun{ .height = 33, .way = 0, .maps = maps, .softness = softness, .quality = quality, .far = if (maps == 3) 60 else 30 };
        const bare = try stages[0].draw(sun, true);
        defer allocator.free(bare);
        const picture = try stages[1].draw(sun, true);
        defer allocator.free(picture);
        var line: u32 = 0;
        for (wide * high / 5..wide * high) |at| line += @intFromBool(lightOf(picture[at * 4 + 1]) < lightOf(bare[at * 4 + 1]) - 0.05);
        std.debug.print("a post in a wall's shade, sun {d} degrees wide, {s}, {d} maps: {d} pixels darker than without it\n", .{ softness, @tagName(quality), maps, line });
        most = @max(most, line);
    };
    try expect(most <= 50);
}

test "a closed room under a roof on posts stays dark under a soft sun" {
    // A post hides the joint of two walls from the map. Up and down it the way never ends, and across it ends at the wall outside.
    const stage = try Stage.create(.lookingAt(math.vec3(1.7, 2.2, 1.3), math.vec3(-0.9, 0.6, -1.4)), 240, 135);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(85);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    try room(stage, 0.1);
    _ = try stage.box(.{ 0, 5.8, 0 }, .{ 9, 0.2, 9 });
    for ([_]f32{ -4.2, 4.2 }) |x| for ([_]f32{ -4.2, 4.2 }) |z| {
        _ = try stage.box(.{ x, 2.85, z }, .{ 0.2, 5.7, 0.2 });
    };
    const widths = [_]f32{ 1, 1.4, 3 };
    var most: [widths.len]u64 = @splat(0);
    for ([_][2]math.Vec{ .{ math.vec3(1.7, 2.2, 1.3), math.vec3(-0.9, 0.6, -1.2) }, .{ math.vec3(-1.7, 2.2, -1.3), math.vec3(0.9, 0.6, 1.2) } }) |look| {
        stage.view = .lookingAt(look[0], look[1]);
        stage.view.fov_y = std.math.degreesToRadians(85);
        for ([_]Quality{ .medium, .high }) |quality| for (0..8) |number| for (widths, &most) |softness, *lightest| {
            const picture = try stage.draw(.{ .height = 15, .way = 40 + 3 * @as(f32, @floatFromInt(number)), .maps = 3, .softness = softness, .quality = quality }, true);
            defer allocator.free(picture);
            lightest.* = @max(lightest.*, Light.of(picture).sum);
        };
    }
    std.debug.print("a closed room under a roof on posts, suns 1, 1.4 and 3 degrees wide: {any} levels of light at most\n", .{most});
    for (most, [_]u64{ 200, 500, 2500 }) |lightest, limit| try expect(lightest <= limit);
}

test "in coarse maps a sun wider than 3 degrees throws the shadow that one half as wide threw in 1.0, and at `low` one wider than 1.4" {
    const stage = try pipes(320, 180);
    defer stage.destroy();
    for (std.enums.values(Quality)) |quality| for ([_]f32{ 0, 1.4, 1.41, 3, 3.01, 4 }) |softness| for ([_]u32{ 1, 2, 3 }) |maps| {
        const sun = Sun{ .height = 20, .way = 68, .maps = maps, .softness = softness, .quality = quality };
        const before = try stage.draw(sun.before(), false);
        defer allocator.free(before);
        const now = try stage.draw(sun, true);
        defer allocator.free(now);
        const apart = Light.between(before, now);
        errdefer std.debug.print("{any}: {d} levels apart, {d} at most\n", .{ sun, apart.sum, apart.most });
        const meets = softness < @as(f32, if (quality == .low) 1.405 else 3.005) or (quality == .high and maps == 3);
        if (meets) try expect(apart.sum > 5_000) else try reference_picture.expectExact(stage.device.repeats, before, now);
        // Its blocks are of the kind it asks.
        if (softness > 0) try expect(stage.renderer.pipeline.sun_blocks.bounds == meets);
    };
}

test "a running game that changes its shadows' quality has the other way's picture at once, and nothing of the one before" {
    const running = try pipes(320, 180);
    defer running.destroy();
    var last: ?[]u8 = null;
    defer if (last) |picture| allocator.free(picture);
    // A wide sun meets what throws its shadow at `high` alone, and one that grows narrow does at `medium` as well.
    for ([_]Quality{ .high, .medium, .high, .low, .medium, .medium }, [_]f32{ 4, 4, 4, 4, 4, 1.4 }) |quality, softness| {
        const sun = Sun{ .height = 20, .way = 68, .maps = 3, .softness = softness, .quality = quality };
        const picture = try running.draw(sun, true);
        if (last) |before| {
            defer allocator.free(before);
            last = picture;
            try expect(Light.between(before, picture).sum > 5_000);
        } else last = picture;
        const other = try pipes(320, 180);
        defer other.destroy();
        const right = try other.draw(sun, true);
        defer allocator.free(right);
        errdefer std.debug.print("{any}\n", .{sun});
        try reference_picture.expectExact(running.device.repeats, right, picture);
    }
}

test "thin things close together shade each other no more than they do, or than 1.0 had it" {
    // A slat's shadow passes half a centimetre behind the next one, and with one map over 40 m an ordinary camera has texels 2.4 cm wide:
    // it lay on that one as a row of dots. This camera sees a third as much, so its shadows go on for 80 m. What is right a map says
    // that ends 6 m from it, with texels of 2 mm. Of bars 5 cm apart in two rows the map has no texel on some of those behind; from the
    // left their faces are seen, which lie in the light, and from the right their sides, which lie in the shadow of those before.
    const Shape = enum { slats, treads, bars };
    // `within`: such a part of all light may be missing beyond what 1.0 misses.
    for ([_]struct { shape: Shape, apart: f32, from: f32 = -0.9, within: u64 = 200 }{
        .{ .shape = .slats, .apart = 0.05 },
        .{ .shape = .slats, .apart = 0.07 },
        .{ .shape = .slats, .apart = 0.1 },
        .{ .shape = .treads, .apart = 0.1 },
        .{ .shape = .treads, .apart = 0.18 },
        .{ .shape = .treads, .apart = 0.26 },
        .{ .shape = .bars, .apart = 0.05 },
        .{ .shape = .bars, .apart = 0.05, .from = 0.9 },
        .{ .shape = .bars, .apart = 0.08 },
        // The rim of a shadow that 1.0 hadn't drawn: with it the whole is nearer to what is right.
        .{ .shape = .bars, .apart = 0.08, .from = 0.9, .within = 150 },
        .{ .shape = .bars, .apart = 0.1 },
        .{ .shape = .bars, .apart = 0.12 },
    }) |case| {
        const apart = case.apart;
        const stage = try Stage.create(.lookingAt(math.vec3(case.from, 1.0, 3.4), math.vec3(0, 0.45, 0)), 240, 160);
        defer stage.destroy();
        stage.view.fov_y = std.math.degreesToRadians(24);
        var at: f32 = 0;
        while (at < 1) : (at += apart) switch (case.shape) {
            .slats => _ = try stage.put("cube", .{
                .position = math.vec3(0, at, 0),
                .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), std.math.degreesToRadians(25)),
                .scale = math.vec3(1, 0.02, 0.05),
            }),
            .treads => _ = try stage.box(.{ 0, at, 0.4 - at * 1.33 }, .{ 1, 0.04, 0.28 }),
            .bars => for ([_]f32{ 0, apart }) |behind| {
                _ = try stage.box(.{ at - 0.5, 0.5, -behind }, .{ 0.02, 1, 0.02 });
            },
        };
        for ([_][2]f32{ .{ 28, 0 }, .{ 45, 0 }, .{ 28, 0.5 }, .{ 28, 1 } }) |light| {
            const sun = Sun{ .height = light[0], .way = 35, .softness = light[1], .far = 80 };
            const right = try stage.draw(.{ .height = sun.height, .way = sun.way, .softness = sun.softness, .far = 6 }, true);
            defer allocator.free(right);
            const before = try stage.draw(sun, false);
            defer allocator.free(before);
            const now = try stage.draw(sun, true);
            defer allocator.free(now);
            // How much each is darker than it should be, and how much lighter.
            var dark = [2]u64{ 0, 0 };
            var bright = [2]u64{ 0, 0 };
            for ([_][]const u8{ before, now }, 0..) |picture, which| for (0..right.len / 4) |pixel| {
                dark[which] += right[pixel * 4 + 1] -| picture[pixel * 4 + 1];
                bright[which] += picture[pixel * 4 + 1] -| right[pixel * 4 + 1];
            };
            const all = Light.of(right).sum;
            errdefer std.debug.print("{t} {d} m apart from {d}, the sun {d} degrees high and {d} wide: 1.0's way and this one are {any} levels too dark and {any} too bright, of {d}\n", .{ case.shape, apart, case.from, sun.height, sun.softness, dark, bright, all });
            try expect(all > 500_000);
            try expect(dark[1] <= dark[0] + all / case.within);
            if (case.within < 200) try expect(dark[1] + bright[1] < dark[0] + bright[0]);
            try expect(bright[1] <= bright[0] + all / 1000);
        }
    }
}

test "a blind lies in the same light when the kept map has gone round" {
    const stage = try Stage.create(.lookingAt(math.vec3(-0.9, 1.0, 3.4), math.vec3(0, 0.45, 0)), 240, 160);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(24);
    for (0..15) |number| _ = try stage.put("cube", .{
        .position = math.vec3(0, @as(f32, @floatFromInt(number)) * 0.07, 0),
        .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), std.math.degreesToRadians(25)),
        .scale = math.vec3(1, 0.02, 0.05),
    });
    const sun = Sun{ .height = 28, .way = 35 };
    const high = std.math.degreesToRadians(sun.height);
    const way = std.math.degreesToRadians(sun.way);
    const still = try stage.draw(sun, true);
    defer allocator.free(still);
    const here = stage.view.pos;
    // The camera comes back from 6 m aside, along the map's own axes: along the light the map would start anew.
    const right = math.vec3(@cos(way), 0, -@sin(way));
    const up = math.vec3(-@sin(high) * @sin(way), @cos(high), -@sin(high) * @cos(way));
    for ([_]math.Vec{ right, -right, up, -up }) |step| {
        stage.renderer.shadow_maps.forget();
        stage.view.pos = here + step * @as(math.Vec, @splat(6));
        allocator.free(try stage.draw(sun, true));
        stage.view.pos = here;
        const now = try stage.draw(sun, true);
        defer allocator.free(now);
        const window = stage.renderer.shadow_maps.windows[0];
        try expect(window.x0 != 0 or window.y0 != 0);
        var off: u64 = 0;
        for (still, now) |one, other| off += @max(one, other) - @min(one, other);
        errdefer std.debug.print("a map that begins at {d}, {d}: {d} levels from the one that begins at 0, 0\n", .{ window.x0, window.y0, off });
        try expect(off < 5000);
    }
}

/// What the sun shades, each drawn by a shader or a stage of its own.
pub const Kind = enum { plain, toon, layered, deep, worn, painted, custom, landscape, body, crowd, cards };

/// Puts one of them into a stage, as its ground or on it.
pub const Kinds = struct {
    files: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    /// Flat ground, its top 10 m up.
    map: height_map.HeightMap,
    crowds: crowd.Crowds,

    pub fn init(self: *Kinds) !void {
        const samples = try allocator.alloc(u16, 33 * 33);
        @memset(samples, 32768);
        self.* = .{ .files = std.testing.tmpDir(.{}), .map = try .init(allocator, 33, samples), .crowds = .init(allocator, std.testing.io) };
        errdefer self.deinit();
        const files = self.files.dir;
        try files.createDirPath(std.testing.io, "assets");
        try files.writeFile(std.testing.io, .{ .sub_path = "assets/lit.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color * direct_light(in), in.alpha); }\n" });
        const body = try toon_fixtures.humanoidGlb(allocator);
        defer allocator.free(body);
        try files.writeFile(std.testing.io, .{ .sub_path = "assets/body.glb", .data = body });
        // Hollows two texels wide, two apart.
        var texels: [16 * 16 * 4]u8 = undefined;
        for (0..16 * 16) |index| texels[index * 4 ..][0..4].* = if (index % 4 < 2) @splat(255) else .{ 0, 0, 0, 255 };
        const heights = try png.encodeRgba(allocator, 16, 16, &texels);
        defer allocator.free(heights);
        try files.writeFile(std.testing.io, .{ .sub_path = "assets/heights.png", .data = heights });
        self.root = self.root_buffer[0..try files.realPath(std.testing.io, &self.root_buffer)];
    }

    pub fn deinit(self: *Kinds) void {
        self.crowds.deinit();
        self.map.deinit();
        self.files.cleanup();
    }

    /// The stage before it is gone by then: its crowd is.
    pub fn put(self: *Kinds, stage: *Stage, kind: Kind) !void {
        self.crowds.deinit();
        self.crowds = .init(allocator, std.testing.io);
        stage.renderer.setAssetRoot(self.root);
        switch (kind) {
            .landscape => {
                const land = try stage.world.createEntity();
                try stage.world.setComponent(land, Transform, .{ .position = math.vec3(0, -10, 0) });
                var terrain = components.Terrain{ .size = 256, .height = 20 };
                terrain.setHeightmap("flat.r16");
                terrain.setMaterial("#b0b0b0");
                try stage.world.setComponent(land, components.Terrain, terrain);
                try stage.world.setComponent(land, height_map.Handle, .{ .map = &self.map, .id = 1 });
                var rows = components.TerrainMaterials{};
                var ground = components.GroundMaterial{};
                ground.setMaterial("#b0b0b0");
                _ = rows.add(ground);
                try stage.world.setComponent(land, components.TerrainMaterials, rows);
            },
            else => {
                const floor = try stage.box(.{ 0, -0.5, 0 }, .{ 12, 1, 12 });
                const look = stage.world.getComponentMut(floor, components.MaterialComponent).?;
                switch (kind) {
                    .toon => look.model = .toon,
                    .layered => look.clearcoat = 0.2,
                    .custom => look.setShader("assets/lit.wgsl"),
                    .deep => {
                        // Light enters it beside the pixel, by less than a wall is thick.
                        look.depth = 0.005;
                        look.mapping = .world;
                        look.setHeightTexture("assets/heights.png");
                    },
                    .worn => try stage.world.setComponent(floor, components.SurfaceWear, .{ .dirt = 0.3 }),
                    .painted => {
                        // Over the joints of floor and walls too, where a pixel's neighbour may be of the other one.
                        const mark = try stage.world.createEntity();
                        try stage.world.setComponent(mark, Transform, .ident);
                        try stage.world.setComponent(mark, components.Decal, .{ .size = math.vec3(12, 1, 12), .lit = true });
                        try stage.world.setComponent(mark, components.MaterialComponent, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
                    },
                    .body => {
                        const person = try stage.world.createEntity();
                        var mesh = components.MeshRenderer{};
                        mesh.setMesh("assets/body.glb");
                        try stage.world.setComponent(person, Transform, .ident);
                        try stage.world.setComponent(person, components.MeshRenderer, mesh);
                        var animator = components.Animator{ .playing = false, .time = 0.5 };
                        animator.setClip("Wave");
                        try stage.world.setComponent(person, components.Animator, animator);
                    },
                    .crowd, .cards => {
                        const swarm = try stage.world.createEntity();
                        try stage.world.setComponent(swarm, Transform, .ident);
                        try stage.world.setComponent(swarm, components.Crowd, .{ .capacity = 32, .spawn_at_start = 32, .spawn_radius = 1.2, .region_size = 16, .radius = 0.1, .unit_height = 0.8, .impostor_distance = if (kind == .cards) 0.5 else 0 });
                        try self.crowds.sync(&stage.world);
                    },
                    else => {},
                }
            },
        }
    }
};

test "everything the sun shades agrees where its shadow is" {
    var kinds: Kinds = undefined;
    try kinds.init();
    defer kinds.deinit();
    var before = Light{};
    var all_right = true;
    for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |inside| {
        const stage = try Stage.create(.lookingAt(math.vec3(1.7, 2.2, 1.3), math.vec3(-0.8, 0, -0.6)), 160, 90);
        defer stage.destroy();
        try kinds.put(stage, kind);
        if (inside) try room(stage, 0.05);
        // These throw shadows of their own.
        if (!inside and (kind == .body or kind == .crowd or kind == .cards or kind == .deep)) continue;
        // A toon surface has a tone of its own that no sun gives: what it is under one from below.
        const night = try stage.draw(.{ .height = -60 }, true);
        defer allocator.free(night);
        if (kind != .toon) @memset(night, 0);
        for ([_]Sun{ .{ .height = 10, .way = 125, .maps = 3, .softness = 1.2 }, .{ .height = 35, .way = 215, .maps = 3 } }) |sun| {
            const bare = try stage.draw(sun, null);
            defer allocator.free(bare);
            try expect(Light.between(night, bare).most > 40);
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            const wrong = Light.between(if (inside) night else bare, picture);
            if (wrong.sum > 60) {
                all_right = false;
                std.debug.print("{s} {s} under {any}: {d} levels wrong, {d} at most\n", .{ @tagName(kind), if (inside) "in a closed room" else "alone", sun, wrong.sum, wrong.most });
            }
            if (!inside) continue;
            const old = try stage.draw(sun, false);
            defer allocator.free(old);
            before.add(.between(night, old));
        }
    };
    try expect(all_right);
    // And under 1.0's bias the same rooms are not dark.
    try expect(before.sum > 1000);
}

test "a game's own shader is told how lit a place is that it does not draw" {
    // Panes whose shader shows how lit the floor under them is, half a metre and ten metres down, as the floor itself is seen.
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    const shows = " return vec4<f32>(vec3<f32>(0.1 + 0.8 * lit), 1.0); }\n";
    const below = "fn surface(in: Surface) -> vec4<f32> { let place = vec3<f32>(in.world_position.x, 0.0, in.world_position.z); ";
    const up = "vec3<f32>(0.0, 1.0, 0.0)";
    const Shader = struct { name: []const u8, text: []const u8 };
    try files.dir.createDirPath(std.testing.io, "assets");
    for ([_]Shader{
        .{ .name = "own.wgsl", .text = "fn surface(in: Surface) -> vec4<f32> { let lit = light_shadow(lights[0], 0u, in.world_position, in.normal, true);" ++ shows },
        // After another place its own is as before. Times 0 a compiler would strike the other out.
        .{ .name = "both.wgsl", .text = "fn surface(in: Surface) -> vec4<f32> { let other = light_shadow(lights[0], 0u, in.world_position + vec3<f32>(0.3, 0.7, 0.2), vec3<f32>(1.0, 0.0, 0.0), true); let lit = light_shadow(lights[0], 0u, in.world_position, in.normal, true) + min(other, 0.0);" ++ shows },
        .{ .name = "below.wgsl", .text = below ++ "let lit = light_shadow(lights[0], 0u, place, " ++ up ++ ", true);" ++ shows },
        .{ .name = "nowhere.wgsl", .text = below ++ "let lit = light_shadow(lights[0], 0u, place, vec3<f32>(0.0), true);" ++ shows },
    }) |shader| {
        const path = try std.fmt.allocPrint(allocator, "assets/{s}", .{shader.name});
        defer allocator.free(path);
        try files.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = shader.text });
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try files.dir.realPath(std.testing.io, &buffer)];

    const side = 160;
    for ([_]Sun{ .{ .height = 35, .way = -90 }, .{ .height = 35, .way = -90, .maps = 3, .quality = .low }, .{ .height = 20, .way = -90, .maps = 3, .softness = 1.2 } }) |sun| {
        var view = EntityCamera.lookingAt(math.vec3(0, 16, 0), math.vec3(0, 0, 0));
        view.up = math.vec3(0, 0, -1);
        view.mode = .orthographic;
        view.ortho_size = 1;
        const stage = try Stage.create(view, side, side);
        defer stage.destroy();
        stage.renderer.setAssetRoot(root);
        const floor = try stage.box(.{ 0, -0.5, 0 }, .{ 12, 1, 12 });
        // Outside the picture, and its shadow reaches into it.
        const tall = 1.6 * @tan(std.math.degreesToRadians(sun.height));
        _ = try stage.box(.{ -1.5, tall / 2, 0 }, .{ 0.2, tall, 8 });
        // Direct3D 12 has a hard edge in those that ask for another place (`ForwardPipeline.keepsHardSun`).
        var seen = sun;
        if (stage.renderer.pipeline.sparing) seen.softness = 0;
        for ([_]bool{ true, false }) |meets| {
            stage.world.getComponentMut(floor, components.MaterialComponent).?.setShader("own.wgsl");
            const own = try stage.draw(seen, meets);
            defer allocator.free(own);
            stage.world.getComponentMut(floor, components.MaterialComponent).?.setShader("both.wgsl");
            const both = try stage.draw(sun, meets);
            defer allocator.free(both);
            var apart: u32 = 0;
            var last: usize = 0;
            for (0..side * side) |at| if (own[at * 4 + 1] != both[at * 4 + 1]) {
                apart += 1;
                last = at;
            };
            if (apart > 0) std.debug.print("{any}, meets {}: {d} pixels apart, {d} levels at most, the last in column {d} of row {d}\n", .{ sun, meets, apart, Light.between(own, both).most, last % side, last / side });
            // One ray of a soft sun that just passes an edge may fall to its other side, as the shader around it is compiled another way.
            const rays = sun.softness > 0 and apart * 1000 < side * side and Light.between(own, both).most <= 16;
            try expect(apart == 0 or rays);
            for ([_]f32{ 0.5, 10 }) |high| {
                // Aslant: its own face is not the floor's.
                const pane = try stage.put("cube", .{ .position = math.vec3(0, high, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), 0.35), .scale = math.vec3(2.6, 0.01, 2.6) });
                defer stage.world.destroyEntity(pane);
                stage.world.getComponentMut(pane, components.MeshRenderer).?.cast_shadows = false;
                stage.world.getComponentMut(pane, components.MaterialComponent).?.setShader("below.wgsl");
                const through = try stage.draw(sun, meets);
                defer allocator.free(through);
                // Away from the shadow's edge, which is as soft as the map's filter there.
                var wrong = Light{};
                var lit: u32 = 0;
                var dark: u32 = 0;
                for (12..side - 12) |row| for (12..side - 12) |column| {
                    const at = (row * side + column) * 4 + 1;
                    const ends = [_]u8{ own[at], own[at - 40], own[at + 40] };
                    if (std.mem.max(u8, &ends) - std.mem.min(u8, &ends) > 1) continue;
                    if (own[at] > 128) lit += 1 else dark += 1;
                    wrong.see(@max(own[at], through[at]) - @min(own[at], through[at]));
                };
                errdefer std.debug.print("{any}, meets {}, {d} m down: {any} wrong over {d} lit pixels and {d} dark ones\n", .{ sun, meets, high, wrong, lit, dark });
                try expect(lit > 2000 and dark > 2000);
                try expect(wrong.most <= 1);
                // Without a normal the bias is 1.0's.
                stage.world.getComponentMut(pane, components.MaterialComponent).?.setShader("nowhere.wgsl");
                const nowhere = try stage.draw(sun, meets);
                defer allocator.free(nowhere);
                const as_ever = try stage.draw(if (meets) sun.before() else sun, false);
                defer allocator.free(as_ever);
                try expect(Light.between(nowhere, as_ever).most == 0);
            }
        }
    }
}

test "a game's shader that asks the sun several times, for its own place and for others, is told right each time" {
    // Red is what the sun does at the pixel's own place, green a hand's breadth under the floor, where it is dark, and blue as far above.
    // Windows' software driver had all of a floor black, lit or in shade here, and said nothing of it.
    const start = "fn surface(in: Surface) -> vec4<f32> { var bed = in; bed.world_position.y -= 0.1; ";
    const asks = "light_shadow(lights[0], 0u, ";
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(std.testing.io, "assets");
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/three.wgsl", .data = start ++ "let up = vec3<f32>(0.0, 0.1, 0.0); return vec4<f32>(vec3<f32>(0.1) + 0.6 * vec3<f32>(" ++
        asks ++ "in.world_position, in.normal, true), " ++ asks ++ "bed.world_position, in.normal, true), " ++ asks ++ "in.world_position + up, in.normal, true)), 1.0); }\n" });
    // Three times for its own, as a surface that faces up, down and up: the light of a soft sun comes to a point from either side.
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/thrice.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(vec3<f32>(0.1) + 0.6 * vec3<f32>(" ++
        asks ++ "in.world_position, in.normal, true), " ++ asks ++ "in.world_position, -in.normal, true), " ++ asks ++ "in.world_position, vec3<f32>(0.0, 1.0, 0.0), true)), 1.0); }\n" });
    // And as water has it: the light on its surface and on its bed.
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/water.wgsl", .data = start ++ "return vec4<f32>(0.5 * (direct_light(in) + direct_light(bed)), 1.0); }\n" });
    // Twice for its own, once lit by the engine. That compiler has it right until light bounces: then the floor had no sun.
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/sides.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { if (in.world_position.x > 0.0) { return vec4<f32>(direct_light(in), 1.0); } return vec4<f32>(0.5 * pbr_lighting(in), 1.0); } // not for a browser: it reads textures after a branch\n" });
    // And twice, with the film that rain leaves as a third: that floor was black.
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/looks.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { var t = in; t.base_color *= 0.5; return vec4<f32>(0.5 * (pbr_lighting(in) + pbr_lighting(t)), 1.0); }\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try files.dir.realPath(std.testing.io, &buffer)];

    const hard = Sun{ .height = 35, .way = 215, .maps = 3 };
    var soft = hard;
    soft.softness = 3;
    // The mean of each colour in the picture, which every card draws alike: 80 where all of the floor is dark, 177 where all is lit.
    // On Direct3D 12 these shaders keep a hard edge under a soft sun, but on a graphics card those that ask twice, a `Weather`'s film of water counted (`soft_on_a_card`).
    const Means = [3]u64;
    const Look = struct { shader: []const u8, soft: Means, hard: Means, bounced: @FieldType(Stage, "bounced") = .off, wet: bool = false, soft_on_a_card: bool = false };
    for ([_]Look{
        .{ .shader = "assets/three.wgsl", .soft = .{ 150, 80, 148 }, .hard = .{ 142, 80, 142 } },
        .{ .shader = "assets/thrice.wgsl", .soft = .{ 150, 150, 150 }, .hard = .{ 142, 80, 142 } },
        .{ .shader = "assets/water.wgsl", .soft = .{ 140, 140, 140 }, .hard = .{ 119, 119, 119 } },
        .{ .shader = "assets/sides.wgsl", .soft = .{ 123, 123, 123 }, .hard = .{ 107, 107, 107 }, .bounced = .low, .soft_on_a_card = true },
        .{ .shader = "assets/looks.wgsl", .soft = .{ 91, 91, 91 }, .hard = .{ 83, 83, 83 }, .wet = true },
    }) |look| for ([_]bool{ false, true }) |slowly| {
        const stage = try Stage.create(.lookingAt(math.vec3(1.7, 2.2, 1.3), math.vec3(-0.8, 0, -0.6)), 160, 90);
        defer stage.destroy();
        // Such a card has nothing else to show.
        if (!slowly and stage.renderer.pipeline.sparing) continue;
        stage.renderer.pipeline.sparing = slowly;
        stage.renderer.setAssetRoot(root);
        stage.bounced = look.bounced;
        if (look.wet) try stage.world.setComponent(stage.sky, components.Weather, .{ .begun = true, .wetness = 1 });
        const floor = try stage.box(.{ 0, -0.5, 0 }, .{ 12, 1, 12 });
        stage.world.getComponentMut(floor, components.MaterialComponent).?.setShader(look.shader);
        _ = try stage.box(.{ -0.9, 0.7, -0.5 }, .{ 0.7, 0.04, 0.9 });
        for (0..8) |index| _ = try stage.box(.{ @as(f32, @floatFromInt(index)) * 1.1 - 4.4, 2.6, 0 }, .{ 0.4, 0.1, 14 });
        const stays_hard = slowly and (stage.renderer.pipeline.misreads_rays or !look.soft_on_a_card);
        for ([_]Sun{ soft, hard }, [_]Means{ if (stays_hard) look.hard else look.soft, look.hard }) |sun, means| {
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            var sums: Means = @splat(0);
            for (0..picture.len / 4) |at| for (&sums, picture[at * 4 ..][0..3]) |*sum, level| {
                sum.* += level;
            };
            errdefer std.debug.print("{s}, slowly {}, a sun {d} degrees wide: {any} of the light, and {any} it should be\n", .{ look.shader, slowly, sun.softness, sums, means });
            for (sums, means) |sum, mean| try expect(@max(sum / 14400, mean) - @min(sum / 14400, mean) <= 3);
        }
    };
}

test "a lamp does not shine through a wall, and stripes nothing it shines on" {
    // How thick a wall is that its map can tell so far away: a point lamp's texel is 1.2 cm wide at 3 m and 4.7 at 12.
    const Wall = struct { lamp: Lamp, thick: f32 };
    for ([_]Wall{
        .{ .lamp = .{ .kind = .point, .away = 3 }, .thick = 0.05 },
        .{ .lamp = .{ .kind = .point, .away = 6 }, .thick = 0.1 },
        .{ .lamp = .{ .kind = .point, .away = 12 }, .thick = 0.2 },
        .{ .lamp = .{ .kind = .spot, .away = 3 }, .thick = 0.05 },
        .{ .lamp = .{ .kind = .spot, .away = 12 }, .thick = 0.1 },
    }) |wall| {
        errdefer std.debug.print("{any}\n", .{wall});
        const closed = try Stage.create(.lookingAt(math.vec3(1.7, 2.2, 1.3), math.vec3(-1.2, 0.5, -1.0)), 160, 90);
        defer closed.destroy();
        _ = try closed.box(.{ 0, -wall.thick / 2, 0 }, .{ 4 + 2 * wall.thick, wall.thick, 3 + 2 * wall.thick });
        try room(closed, wall.thick);
        const dark = try closed.light(wall.lamp, true);
        defer allocator.free(dark);
        try expect(Light.of(dark).sum <= 40);
        // 1.0's margin was a step of the map's own depth: 18 cm at 3 m, 2.9 m at 12. A spot's was in metres.
        const old = try closed.light(wall.lamp, false);
        defer allocator.free(old);
        if (wall.lamp.kind == .point) try expect(Light.of(old).sum > 10_000);
        // Nor beside a sun too wide for its map, whose own shadow stays 1.0's. This one is too faint to see.
        const sun = try closed.world.createNamedEntity("Faint sun");
        try closed.world.setComponent(sun, Transform, .{ .position = math.vec3(0, 20, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1) });
        try closed.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 1e-9, .cast_shadows = true, .shadow_softness = 4 });
        const beside = try closed.light(wall.lamp, true);
        defer allocator.free(beside);
        try expect(Light.of(beside).sum <= 40);

        for ([_]Alone{ .floor, .slope, .ball, .can }) |what| {
            errdefer std.debug.print("{s}\n", .{@tagName(what)});
            const stage = try Stage.create(.lookingAt(math.vec3(0.4, 1.9, 3.6), math.vec3(0, 0.1, 0)), 160, 90);
            defer stage.destroy();
            try alone(stage, what);
            const bare = try stage.light(wall.lamp, null);
            defer allocator.free(bare);
            const picture = try stage.light(wall.lamp, true);
            defer allocator.free(picture);
            try expect(Light.of(bare).most > 100);
            // The rounding of an edge: 2 of 255 at the most.
            try expect(Light.between(bare, picture).sum <= 60);
        }
    }
}

test "a shadow's edge runs on over a surface that turns, and does not step from face to face" {
    // Short waves, whose faces are hollows and humps in turn, drawn as a toon: a hard edge shows each step.
    const across = 480;
    const Case = struct { quality: Quality, sun: f32, high: f32, box: f32 };
    for ([_]Case{ .{ .quality = .low, .sun = 40, .high = 0.15, .box = 0.3 }, .{ .quality = .high, .sun = 25, .high = 0.08, .box = 0.1 } }) |case| {
        var view = EntityCamera.lookingAt(math.vec3(0, 8, 0), math.vec3(0, 0, 0));
        view.up = math.vec3(0, 0, -1);
        view.mode = .orthographic;
        view.ortho_size = 1.2;
        const stage = try Stage.create(view, across, across);
        defer stage.destroy();
        const land = try stage.world.createEntity();
        try stage.world.setComponent(land, Transform, .{ .position = math.vec3(0, -0.2, 0) });
        try stage.world.setComponent(land, components.Terrain, .{ .size = 6, .resolution = 48, .height = case.high, .frequency = 2, .octaves = 1, .seed = 3 });
        try stage.world.setComponent(land, components.MaterialComponent, .{ .model = .toon, .toon_bands = 1, .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
        _ = try stage.box(.{ 0, case.box, 0 }, .{ 0.8, 0.05, 6 });
        const picture = try stage.draw(.{ .height = case.sun, .way = -90, .quality = case.quality }, true);
        defer allocator.free(picture);
        // Where the shadow ends in each row, between two pixels.
        var ends: [across]f32 = undefined;
        for (&ends, 0..) |*end, row| {
            var at: usize = across - 2;
            while (at > 0 and picture[(row * across + at) * 4 + 1] >= 60) at -= 1;
            const dark: f32 = @floatFromInt(picture[(row * across + at) * 4 + 1]);
            const lit: f32 = @floatFromInt(picture[(row * across + at + 1) * 4 + 1]);
            end.* = @as(f32, @floatFromInt(at)) + (60 - dark) / @max(lit - dark, 1);
            // The premise: it ends inside the picture, past the box.
            try expect(at > across / 2 + 80 and at < across - 10);
        }
        // How sharply the edge bends from one row to the next.
        var most: f32 = 0;
        for (ends[0 .. across - 2], ends[1 .. across - 1], ends[2..]) |one, two, three| most = @max(most, @abs(one - 2 * two + three));
        errdefer std.debug.print("{s}: the edge steps by {d:.2} pixels\n", .{ @tagName(case.quality), most });
        try expect(most < 1);
    }
}

/// Nothing but black, and no gloss: what throws a shadow and is not to be seen.
fn blacken(stage: *Stage, entity: Entity) void {
    stage.world.getComponentMut(entity, components.MaterialComponent).?.* = .{ .base_color = .{ 0, 0, 0, 1 }, .metallic = 1, .roughness = 1 };
}

/// A board of 4 m, `away` metres from the middle of the world towards `sun`.
fn boardBefore(stage: *Stage, sun: Sun, away: f32) !Entity {
    const down = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -std.math.degreesToRadians(sun.height));
    const round = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.degreesToRadians(sun.way));
    const high = std.math.degreesToRadians(sun.height);
    const way = std.math.degreesToRadians(sun.way);
    const board = try stage.put("cube", .{
        .position = math.vec3(@cos(high) * @sin(way) * away, @sin(high) * away, @cos(high) * @cos(way) * away),
        .rotation = math.qmul(down, round),
        .scale = math.vec3(4, 4, 0.02),
    });
    blacken(stage, board);
    return board;
}

test "where the light ends on a round thing no line of light runs through the shadow it lies in" {
    // A toon surface is still a little light past the light's end. A rule that lost there what is closer than 35 cm lit just that strip.
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(std.testing.io, "assets");
    const body = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(body);
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/body.glb", .data = body });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try files.dir.realPath(std.testing.io, &root);
    const What = enum { hat, ball, figure };
    for (std.enums.values(What)) |what| for ([_]bool{ true, false }) |toon| for ([_]u8{ 1, 3 }) |maps| {
        const sun = Sun{ .height = if (what == .hat) 55 else 20, .way = if (what == .figure) 165 else -70, .maps = maps };
        var pictures: [2][]u8 = undefined;
        var drawn: usize = 0;
        defer for (pictures[0..drawn]) |picture| allocator.free(picture);
        // In the shadow of what stands close by, and of that and a board 3 m away: as dark.
        for ([_]bool{ false, true }) |far| {
            const middle: f32 = if (what == .figure) 1 else 0;
            const stage = try Stage.create(.lookingAt(math.vec3(0.35, middle - 0.05, if (what == .figure) 2.4 else 0.75), math.vec3(0, middle, 0)), 160, 160);
            defer stage.destroy();
            if (what != .figure) stage.view.fov_y = std.math.degreesToRadians(30);
            stage.renderer.setAssetRoot(root[0..root_len]);
            const thing = switch (what) {
                .hat, .ball => try stage.put("sphere", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(0.2, 0.26, 0.22) }),
                .figure => try stage.put("assets/body.glb", .ident),
            };
            if (toon) stage.world.getComponentMut(thing, components.MaterialComponent).?.model = .toon;
            if (what == .hat) blacken(stage, try stage.put("cylinder", .{ .position = math.vec3(0, 0.2, 0), .scale = math.vec3(1.2, 0.01, 1.2) }));
            if (what == .ball) _ = try boardBefore(stage, sun, 0.25);
            if (what == .figure) {
                const board = try boardBefore(stage, sun, 0.5);
                stage.world.getComponentMut(board, Transform).?.position[1] += 1;
            }
            if (far) _ = try boardBefore(stage, sun, 3);
            pictures[drawn] = try stage.draw(sun, true);
            drawn += 1;
        }
        const apart = Light.between(pictures[1], pictures[0]);
        errdefer std.debug.print("{s}, toon {}, {d} maps: {d} levels of light, {d} at most\n", .{ @tagName(what), toon, maps, apart.sum, apart.most });
        try expect(apart.most <= 2 and apart.sum <= 40);
        // The premise: a toon surface in shadow is not black.
        if (toon) try expect(Light.of(pictures[0]).most > 40);
    };
}

test "with three maps a nose throws its whole shadow over the cheek" {
    // It stands 2 cm out of the face: less than the bias a coarse map needs where the light grazes.
    for ([_]bool{ true, false }) |toon| {
        const stage = try Stage.create(.lookingAt(math.vec3(0, 0, 0.88), math.vec3(0, 0, 0)), 160, 160);
        defer stage.destroy();
        stage.view.fov_y = std.math.degreesToRadians(20);
        for ([_]Transform{
            .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(0.2, 0.26, 0.22) },
            .{ .position = math.vec3(0, -0.01, 0.11), .scale = math.vec3(0.03, 0.05, 0.04) },
        }) |place| {
            const thing = try stage.put("sphere", place);
            if (toon) stage.world.getComponentMut(thing, components.MaterialComponent).?.model = .toon;
        }
        const sun = Sun{ .height = 20, .way = -60, .maps = 3 };
        const bare = try stage.draw(sun, null);
        defer allocator.free(bare);
        const picture = try stage.draw(sun, true);
        defer allocator.free(picture);
        // All of the strip from the nose to where the light ends is 35,000 levels and more, half of it 20,000 at the most.
        const taken = Light.between(bare, picture);
        errdefer std.debug.print("toon {}: {d} levels of light taken, {d} at most\n", .{ toon, taken.sum, taken.most });
        try expect(taken.sum >= 27_000);
    }
}

test "a round toon thing of large flat faces fades into its shadow, and does not break off from face to face" {
    const stage = try Stage.create(.lookingAt(math.vec3(0, 0, 6.4), math.vec3(0, 0, 0)), 160, 160);
    defer stage.destroy();
    const ball = try stage.put("sphere", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(4, 4, 4) });
    stage.world.getComponentMut(ball, components.MaterialComponent).?.model = .toon;
    const sun = Sun{ .height = 20, .way = -70, .maps = 3 };
    const bare = try stage.draw(sun, null);
    defer allocator.free(bare);
    const old = try stage.draw(sun, false);
    defer allocator.free(old);
    const picture = try stage.draw(sun, true);
    defer allocator.free(picture);
    const before = Light.between(bare, old);
    const apart = Light.between(bare, picture);
    errdefer std.debug.print("{d} levels apart, {d} at most; 1.0's way {d}\n", .{ apart.sum, apart.most, before.sum });
    try expect(before.sum > 2_000);
    try expect(apart.sum <= before.sum / 2);
}

test "a leaf with the sun behind it lies in the shadow of what stands before it, and not in its own" {
    for ([_]u8{ 1, 3 }) |maps| for ([_]f32{ 10, 50 }) |height| {
        const stage = try Stage.create(.lookingAt(math.vec3(0, 0, 1.2), math.vec3(0, 0, 0)), 160, 160);
        defer stage.destroy();
        const leaf = try stage.box(.{ 0, 0, 0 }, .{ 0.8, 0.8, 0.002 });
        stage.world.getComponentMut(leaf, components.MaterialComponent).?.diffuse_transmission = 0.8;
        const sun = Sun{ .height = height, .way = 180, .maps = maps };
        const bare = try stage.draw(sun, null);
        defer allocator.free(bare);
        const single = try stage.draw(sun, true);
        defer allocator.free(single);
        const own = Light.between(bare, single);
        // A stick 6 cm wide, 12 cm before it.
        blacken(stage, try stage.box(.{ 0, 0.12 * @tan(std.math.degreesToRadians(height)), -0.12 }, .{ 2, 0.06, 0.02 }));
        const picture = try stage.draw(sun, true);
        defer allocator.free(picture);
        const thrown = Light.between(single, picture);
        const all = Light.of(bare);
        errdefer std.debug.print("{d} maps, the sun {d} high: {d} of {d} levels in its own shadow, {d} in the stick's\n", .{ maps, height, own.sum, all.sum, thrown.sum });
        try expect(all.most > 40);
        try expect(own.most <= 1);
        try expect(thrown.sum > all.sum / 25 and thrown.most > all.most / 2);
    };
}

test "a face with a map of its own shadow takes none from what stands close before it" {
    // Its map says where it shades itself: a lock of hair before it, in the sun's map as well, would draw a second shadow over that.
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(std.testing.io, "assets");
    const body = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(body);
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/body.glb", .data = body });
    const shades = try toon_fixtures.faceShadowPng(allocator, 64);
    defer allocator.free(shades);
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shades.png", .data = shades });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try files.dir.realPath(std.testing.io, &root);
    for ([_]u8{ 1, 3 }) |maps| {
        const sun = Sun{ .height = 20, .way = 60, .maps = maps };
        var apart: [2]Light = undefined;
        for ([_]bool{ true, false }, &apart) |mapped, *one| {
            const stage = try Stage.create(.lookingAt(math.vec3(0, 1.76, 1), math.vec3(0, 1.76, 0)), 160, 160);
            defer stage.destroy();
            stage.renderer.setAssetRoot(root[0..root_len]);
            const head = try stage.put("assets/body.glb#" ++ toon_fixtures.head_node, .ident);
            stage.world.getComponentMut(head, components.MaterialComponent).?.model = .toon;
            if (mapped) {
                var face = components.FaceShading{};
                face.setTexture("assets/shades.png");
                try stage.world.setComponent(head, components.FaceShading, face);
            }
            blacken(stage, try stage.box(.{ 0.02, 1.78, 0.22 }, .{ 0.03, 0.3, 0.03 }));
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            const old = try stage.draw(sun, false);
            defer allocator.free(old);
            one.* = .between(picture, old);
        }
        errdefer std.debug.print("{d} maps: {any} from 1.0's with its map, {any} without\n", .{ maps, apart[0], apart[1] });
        try expect(apart[0].most == 0);
        // The premise: what stands there does throw its shadow on another face.
        try expect(apart[1].sum > 2000);
    }
}

test "a shadow's edge is as wide as 1.0 drew it on a toon surface, and at `low`" {
    // A toon surface sharpens the filtered shadow itself: the steeper edge a plain one gets would come on top. `low` makes one comparison.
    // An edge of a soft sun that is as narrow is a plain tent's in every quality and on every surface.
    const across = 160;
    const Case = struct { toon: bool, quality: Quality, softness: f32 = 0 };
    for ([_]Case{
        .{ .toon = true, .quality = .high },
        .{ .toon = true, .quality = .medium },
        .{ .toon = false, .quality = .low },
        .{ .toon = true, .quality = .high, .softness = 0.2 },
        .{ .toon = false, .quality = .low, .softness = 0.2 },
    }) |case| {
        var view = EntityCamera.lookingAt(math.vec3(0, 8, 0), math.vec3(0, 0, 0));
        view.up = math.vec3(0, 0, -1);
        view.mode = .orthographic;
        view.ortho_size = 0.4;
        const stage = try Stage.create(view, across, across);
        defer stage.destroy();
        const floor = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
        if (case.toon) {
            const material = stage.world.getComponentMut(floor, components.MaterialComponent).?;
            material.model = .toon;
            material.toon_softness = @splat(0.25);
        }
        // The edge of its shadow lies along the middle of the picture.
        _ = try stage.box(.{ -1.5, 1, 0 }, .{ 1, 0.02, 6 });
        var wide: [2]u32 = undefined;
        for ([_]bool{ true, false }, &wide) |meets, *pixels| {
            const picture = try stage.draw(.{ .height = 45, .way = -90, .quality = case.quality, .softness = case.softness }, meets);
            defer allocator.free(picture);
            const most = Light.of(picture).most;
            var least: u8 = 255;
            for (0..across * across) |at| least = @min(least, picture[at * 4 + 1]);
            const tenth = (most - least) / 10;
            try expect(tenth > 5);
            pixels.* = 0;
            for (0..across * across) |at| pixels.* += @intFromBool(picture[at * 4 + 1] > least + tenth and picture[at * 4 + 1] < most - tenth);
        }
        errdefer std.debug.print("{any}: {d} pixels of edge, {d} in 1.0\n", .{ case, wide[0], wide[1] });
        try expect(wide[1] > across * 2);
        const part: u32 = if (case.softness > 0) 5 else 10;
        try expect(@max(wide[0], wide[1]) - @min(wide[0], wide[1]) < wide[1] / part);
    }
}

test "a lit decal over the edges of a thing lies in the shadow that thing lies in" {
    // It reads its face back from the picture's depth. Beside an edge the pixel nearer in depth can be the other face's, and a shadow
    // asked for beside the wrong face is another one.
    const Case = struct { mesh: []const u8, height: f32, way: f32 };
    for ([_]Case{ .{ .mesh = "cylinder", .height = 50, .way = 130 }, .{ .mesh = "cone", .height = 30, .way = 80 } }) |case| for ([_]u32{ 1, 3 }) |maps| {
        const stage = try Stage.create(.lookingAt(math.vec3(0.4, 1.2, 3.6), math.vec3(0, 0, 0)), 320, 320);
        defer stage.destroy();
        stage.view.fov_y = std.math.degreesToRadians(35);
        _ = try stage.put(case.mesh, .{ .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), 0.3), .scale = math.vec3(1.6, 1.6, 1.6) });
        const sun = Sun{ .height = case.height, .way = case.way, .maps = maps };
        // A board that hides its lower half from the sun.
        const board = try boardBefore(stage, sun, 5);
        stage.world.getComponentMut(board, Transform).?.position[1] -= 2.2;
        const bare = try stage.draw(sun, true);
        defer allocator.free(bare);
        const mark = try stage.world.createEntity();
        try stage.world.setComponent(mark, Transform, .ident);
        try stage.world.setComponent(mark, components.Decal, .{ .size = math.vec3(2, 2, 2), .lit = true, .normal_fade = 0 });
        try stage.world.setComponent(mark, components.MaterialComponent, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
        const picture = try stage.draw(sun, true);
        defer allocator.free(picture);
        const apart = Light.between(bare, picture);
        errdefer std.debug.print("{s}, {d} maps: {d} levels from the bare one, {d} at most\n", .{ case.mesh, maps, apart.sum, apart.most });
        try expect(Light.of(bare).most > 60);
        try expect(apart.most <= 12);
    };
}

test "a lit decal over the joints of a closed room lets no light in, up to the picture's last pixel" {
    // At the picture's border it has only one pixel on that side to read its face from.
    for ([_][2]u32{ .{ 320, 180 }, .{ 640, 360 } }) |size| {
        const stage = try Stage.create(EntityCamera.fallback(), size[0], size[1]);
        defer stage.destroy();
        _ = try stage.box(.{ 0, -0.05, 0 }, .{ 4.2, 0.1, 3.2 });
        try room(stage, 0.1);
        const mark = try stage.world.createEntity();
        try stage.world.setComponent(mark, Transform, .{ .position = math.vec3(0, 1.2, 0) });
        try stage.world.setComponent(mark, components.Decal, .{ .size = math.vec3(4.4, 2.8, 3.4), .lit = true, .normal_fade = 0 });
        try stage.world.setComponent(mark, components.MaterialComponent, .{ .base_color = .{ 0.75, 0.5, 0.35, 1 }, .roughness = 0.8 });
        // A slow walk, so that the joints cross the border's pixels here and there.
        for (0..12) |step| {
            const along = @as(f32, @floatFromInt(step)) * 0.01;
            stage.view = .lookingAt(math.vec3(1.7 - along, 1.9, 1.35 - 0.6 * along), math.vec3(-0.5 - along, 0.6, -0.9 - 0.6 * along));
            stage.view.fov_y = std.math.degreesToRadians(75);
            const sun = Sun{ .height = 20, .way = 215 };
            const picture = try stage.draw(sun, true);
            defer allocator.free(picture);
            errdefer std.debug.print("{any}, step {d}: {d} levels of light, {d} at most\n", .{ size, step, Light.of(picture).sum, Light.of(picture).most });
            try expect(Light.of(picture).most <= 2);
            if (step > 0) continue;
            // 1.0's bias lets it in.
            const old = try stage.draw(sun, false);
            defer allocator.free(old);
            try expect(Light.of(old).most > 60);
        }
    }
}

test "gridshadow keeps the shadow of a wall and a ball under high bars" {
    // The bar overhead hides the local caster in the sun's map. Part of
    // the disc clears it, but none of those rays can miss the local caster.
    var view = EntityCamera.lookingAt(math.vec3(20.6, 3.2, -1.6), math.vec3(20, 0, -6.2));
    view.fov_y = std.math.degreesToRadians(@as(f32, 34));
    view.near = 0.05;
    view.far = 300;
    const stage = try Stage.create(view, 640, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    _ = try stage.box(.{ 21.7, 0.4, -6.3 }, .{ 0.1, 0.8, 2.2 });
    _ = try stage.put("sphere", .{ .position = math.vec3(21.1, 0.3, -5.6), .scale = math.vec3(0.35, 0.35, 0.35) });
    for ([_]f32{ 10, 7 }) |height| {
        const shift = 10 - height;
        for (0..7) |index| {
            const step = 0.8 * @as(f32, @floatFromInt(index));
            _ = try stage.box(.{ 24.6 + step - 0.448 * shift, height, 4 - 1.016 * shift }, .{ 0.12, 0.12, 7 });
            _ = try stage.box(.{ 27 - 0.448 * shift, height, 1.6 + step - 1.016 * shift }, .{ 7, 0.12, 0.12 });
        }
        const picture = try stage.draw(.{ .height = 42, .way = 23.78, .maps = 3, .far = 80, .softness = 1 }, true);
        defer allocator.free(picture);
        // Two small patches of floor well inside the geometric umbra.
        var lit: [2]u32 = @splat(0);
        for ([_][4]usize{ .{ 409, 204, 416, 212 }, .{ 455, 108, 462, 118 } }, &lit) |bounds, *count| {
            for (bounds[1]..bounds[3]) |row| for (bounds[0]..bounds[2]) |column| {
                count.* += @intFromBool(picture[(row * 640 + column) * 4 + 1] > 16);
            };
        }
        errdefer std.debug.print("bars down to {d} m, lit pixels at ball and wall {any}\n", .{ height, lit });
        try expect(lit[0] <= 2);
        try expect(lit[1] <= 2);
        if (height == 10) {
            // Looking down from above the grid used to put it back between
            // the map and the ball. Track a patch of the same floor.
            stage.view = .lookingAt(math.vec3(20.6, 12, -1.6), math.vec3(21.1, 0, -5.95));
            defer stage.view = view;
            stage.view.fov_y = std.math.degreesToRadians(@as(f32, 10));
            stage.view.near = view.near;
            stage.view.far = view.far;
            const above = try stage.draw(.{ .height = 42, .way = 23.78, .maps = 3, .far = 80, .softness = 1 }, true);
            defer allocator.free(above);
            var bright: u32 = 0;
            for (192..204) |row| for (286..296) |column| {
                bright += @intFromBool(above[(row * 640 + column) * 4 + 1] > 16);
            };
            errdefer std.debug.print("from above the grid, {d} bright pixels in the ball shadow\n", .{bright});
            try expect(bright <= 2);
        }
    }
}

test "gridshadow a grid over a roof cannot draw bright lines in the roof's shadow" {
    // Part of the disc clears the grid at ten metres. The roof at eight
    // metres covers that whole part too, but a low map clips away both.
    var view = EntityCamera.lookingAt(math.vec3(27.6, 3.2, -1.6), math.vec3(27, 0, -6.2));
    view.fov_y = std.math.degreesToRadians(@as(f32, 34));
    view.near = 0.05;
    view.far = 300;
    const stage = try Stage.create(view, 640, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    _ = try stage.box(.{ 30.5, 8, 16 }, .{ 6.6, 0.2, 28 });
    for (0..7) |index| {
        const step = 0.8 * @as(f32, @floatFromInt(index));
        _ = try stage.box(.{ 24.6 + step, 10, 4 }, .{ 0.12, 0.12, 7 });
        _ = try stage.box(.{ 27, 10, 1.6 + step }, .{ 7, 0.12, 0.12 });
    }
    const picture = try stage.draw(.{ .height = 42, .way = 22, .softness = 0.5, .quality = .medium }, true);
    defer allocator.free(picture);
    var lit: usize = 0;
    for (205..340) |row| for (20..190) |column| {
        lit += @intFromBool(picture[(row * 640 + column) * 4 + 1] > 16);
    };
    errdefer std.debug.print("{d} lit pixels in the shadow of a roof under a grid\n", .{lit});
    try expect(lit == 0);
}

test "gridshadow a pair of thin posts cannot darken the gap between their shadows under a beam" {
    var view = EntityCamera.lookingAt(math.vec3(20.6, 3.2, -1.6), math.vec3(20, 0, -6.2));
    view.fov_y = std.math.degreesToRadians(@as(f32, 34));
    view.near = 0.05;
    view.far = 300;
    const stage = try Stage.create(view, 1280, 720);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    _ = try stage.box(.{ 27, 10, 5.6 }, .{ 7, 0.12, 0.12 });
    const sun = Sun{ .height = 42, .way = 22, .maps = 3, .far = 80, .softness = 1 };
    const before = try stage.draw(sun, true);
    defer allocator.free(before);
    for ([_]f32{ 19.7, 19.8 }) |x| _ = try stage.box(.{ x, 0.25, -4.65 }, .{ 0.02, 0.5, 0.02 });
    const after = try stage.draw(sun, true);
    defer allocator.free(after);

    // At the posts' centre plane the central rays from these patches
    // cross at x = 19.669 to 19.682, or 19.772 to 19.782. Even the
    // rim of the sun misses both posts. Only the beam casts shade here.
    var open: u32 = 0;
    var lit: u32 = 0;
    for ([_][2]usize{ .{ 492, 556 }, .{ 494, 562 }, .{ 519, 562 } }) |at| {
        for (at[1]..at[1] + 3) |row| for (at[0]..at[0] + 3) |column| {
            const green = (row * 1280 + column) * 4 + 1;
            open += before[green];
            lit += after[green];
        };
    }
    errdefer std.debug.print("the beam alone leaves {d} levels of light, the posts leave {d}\n", .{ open, lit });
    try expect(open > 27 * 40);
    try expect(lit * 3 >= open * 2);
}

test "gridshadow the ground past the nearby map has no lines of what stands at other heights" {
    // Four heights share the page. Where one of them ends the next one begins, and in that lie the bars themselves.
    const across = 640;
    var view = EntityCamera.lookingAt(math.vec3(0, 1.7, 2), math.vec3(0, 0.4, -8));
    view.fov_y = std.math.degreesToRadians(55);
    const stage = try Stage.create(view, across, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    for (0..24) |bar| {
        const aside = 0.8 * (@as(f32, @floatFromInt(bar)) - 11.5);
        _ = try stage.box(.{ 4.3 + aside, 10, 2.3 }, .{ 0.12, 0.12, 19 });
        _ = try stage.box(.{ 4.3, 10, 2.3 + aside }, .{ 19, 0.12, 0.12 });
    }
    const picture = try stage.draw(.{ .height = 42, .way = 22, .maps = 3, .far = 80, .softness = 1 }, true);
    defer allocator.free(picture);
    // From so high up no bar hides the whole sun: nothing here is black, but for the grain where two shades cross.
    var longest: u32 = 0;
    for (165..360) |row| {
        var run: u32 = 0;
        for (0..across) |column| {
            run = if (picture[(row * across + column) * 4 + 1] < 24) run + 1 else 0;
            longest = @max(longest, run);
        }
    }
    std.debug.print("the longest black line on the ground under bars: {d} pixels\n", .{longest});
    try expect(longest <= 50);
}

test "gridshadow round things under high bars are not striped by the nearby map" {
    const across = 640;
    var view = EntityCamera.lookingAt(math.vec3(0, 1.3, 1.9), math.vec3(0, 0.35, 0));
    view.fov_y = std.math.degreesToRadians(50);
    const stage = try Stage.create(view, across, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    for (0..14) |bar| {
        const aside = 0.5 * (@as(f32, @floatFromInt(bar)) - 6.5);
        _ = try stage.box(.{ 4.3 + aside, 10, 10.3 }, .{ 0.12, 0.12, 7 });
        _ = try stage.box(.{ 4.3, 10, 10.3 + aside }, .{ 7, 0.12, 0.12 });
    }
    _ = try stage.put("sphere", .{ .position = math.vec3(0, 0.45, -0.1), .scale = math.vec3(0.8, 0.8, 0.8) });
    const lying = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), 1.1);
    _ = try stage.put("cylinder", .{ .position = math.vec3(0.8, 0.4, 0), .rotation = lying, .scale = math.vec3(0.4, 0.8, 0.4) });
    const picture = try stage.draw(.{ .height = 42, .way = 22, .maps = 3, .far = 60, .softness = 1 }, true);
    defer allocator.free(picture);
    // Stripes lie across the picture: a pixel stands out from both above and below it, and so do those two. Grain leaves single ones.
    const Stripes = struct {
        fn standsOut(seen: []const u8, at: usize) bool {
            const here: i32 = seen[at * 4 + 1];
            const above = here - seen[(at - across) * 4 + 1];
            const below = here - seen[(at + across) * 4 + 1];
            return (above > 12 and below > 12) or (above < -12 and below < -12);
        }
    };
    var stripes: u32 = 0;
    for (110..200) |row| for (330..560) |column| {
        const at = row * across + column;
        stripes += @intFromBool(Stripes.standsOut(picture, at - across) and Stripes.standsOut(picture, at) and Stripes.standsOut(picture, at + across));
    };
    std.debug.print("stripes on round things under bars: {d} pixels\n", .{stripes});
    try expect(stripes <= 350);
}

test "gridshadow late in the day a board keeps its shadow in the wide shade of a bar far away" {
    // The lower the sun, the less the page counts. It has to count at all for what it covers in part.
    const across = 640;
    var view = EntityCamera.lookingAt(math.vec3(-2.5, 1.7, 2.5), math.vec3(0.4, 0.1, -1.5));
    view.fov_y = std.math.degreesToRadians(50);
    const stage = try Stage.create(view, across, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    _ = try stage.box(.{ -0.9, 0.3, -1 }, .{ 0.7, 0.04, 0.5 });
    _ = try stage.box(.{ 0, 5.2, 35.6 }, .{ 40, 0.6, 0.3 });
    const picture = try stage.draw(.{ .height = 8, .maps = 3, .far = 120, .softness = 1, .way = 0 }, true);
    defer allocator.free(picture);
    var light: [2]f32 = @splat(0);
    for (&light, [_]usize{ 176, 225 }) |*sum, first| {
        for (170..175) |row| for (first..first + 25) |column| {
            sum.* += lightOf(picture[(row * across + column) * 4 + 1]) / (5 * 25);
        };
    }
    std.debug.print("late in the day: light {d:.4} in the shadow of a board, {d:.4} beside it\n", .{ light[0], light[1] });
    try expect(light[0] < 0.3 * light[1]);
}

test "nothing brightens the shadow of a pipe where the wide edge of a roof's lies over it" {
    // Up and down the pipe its own shadow goes on. What lies across it in the light must not outweigh that.
    const across = 640;
    var view = EntityCamera.lookingAt(math.vec3(1.6, 1.7, 2), math.vec3(1.6, 1.6, -0.1));
    view.fov_y = std.math.degreesToRadians(59.8);
    const stage = try Stage.create(view, across, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    _ = try stage.box(.{ 2.6, 2, -0.1 }, .{ 8, 4, 0.2 });
    _ = try stage.box(.{ 1.7, 2, 0.08 }, .{ 0.05, 4, 0.05 });
    _ = try stage.box(.{ 12.2, 5, 1.9 }, .{ 6, 0.2, 6 });
    const picture = try stage.draw(.{ .height = 20, .way = 75, .maps = 3, .softness = 3, .far = 80 }, true);
    defer allocator.free(picture);
    // The middle of the pipe's shadow, above and below where the roof's begins.
    var lit: u32 = 0;
    for (60..150) |row| for (290..304) |column| {
        lit += @intFromBool(picture[(row * across + column) * 4 + 1] > 16);
    };
    std.debug.print("lit pixels across a pipe's shadow: {d}\n", .{lit});
    try expect(lit <= 20);
}

test "a shadow is as feathered on a lit decal as on the ground it lies on" {
    // It asks for the sun by itself, and once a shader's end left out a soft one, with a hard edge in the decal.
    const side = 320;
    const stage = try Stage.create(.lookingAt(math.vec3(0, 4, 0.01), math.vec3(0, 0, 0)), side, side);
    defer stage.destroy();
    stage.view.fov_y = std.math.degreesToRadians(45);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 200, 1, 200 });
    _ = try stage.box(.{ 0, 10, 11.1 }, .{ 40, 0.3, 0.3 });
    const sun = Sun{ .height = 42, .way = 0, .maps = 3, .softness = 2, .far = 60 };
    const bare = try stage.draw(sun, true);
    defer allocator.free(bare);
    const mark = try stage.world.createEntity();
    try stage.world.setComponent(mark, Transform, .ident);
    try stage.world.setComponent(mark, components.Decal, .{ .size = math.vec3(6, 1, 6), .lit = true, .normal_fade = 0 });
    try stage.world.setComponent(mark, components.MaterialComponent, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 }, .roughness = 0.9 });
    const picture = try stage.draw(sun, true);
    defer allocator.free(picture);
    var full: f32 = 0;
    var least: f32 = 1;
    var most: f32 = 0;
    for (0..side) |row| {
        // The shade runs along the rows.
        var light: [2]f32 = @splat(0);
        for (0..side) |column| {
            for (&light, [_][]const u8{ bare, picture }) |*sum, seen| sum.* += lightOf(seen[(row * side + column) * 4 + 1]) / side;
        }
        full = @max(full, light[0]);
        least = @min(least, light[0]);
        most = @max(most, @abs(light[0] - light[1]));
    }
    std.debug.print("a decal in a wide edge: {d:.3} of the light apart at most, the shade's middle has {d:.3}\n", .{ most / full, least / full });
    try expect(least < 0.8 * full);
    try expect(most < 0.12 * full);
}
