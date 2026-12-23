//! **Surfaces with depth, wear or a layout of their own, and lit decals, in fog
//! and in air** (docs/RENDERING.md → "Air that light shines through"). Shaders of
//! their own draw them (`pbr_surface.wgsl`, `decals_lit.wgsl`), which lay over
//! them what `pbr.wgsl` does over everything else: all of it, and once.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const world_renderer = @import("world_renderer.zig");
const surface_render = @import("surface_render_tests.zig");
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const EntityCamera = world_renderer.EntityCamera;
const Environment = components.Environment;
const Material = components.MaterialComponent;
const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const Texel = surface_render.Texel;

const Paint = struct {
    fn red(_: f32, _: f32) Texel {
        return .{ 0.85, 0.2, 0.1 };
    }
    fn blue(_: f32, _: f32) Texel {
        return .{ 0.1, 0.2, 0.9 };
    }
    fn stones(u: f32, v: f32) Texel {
        return @splat(0.5 + 0.5 * @sin(u * 40) * @sin(v * 40));
    }
    /// As high all over as heights go: the mesh itself.
    fn high(_: f32, _: f32) Texel {
        return @splat(1);
    }
};

/// How the red picture comes to be on the floor.
const Way = enum { plain, worn, deep, in_metres, lit_decal, lit_tint };

/// A floor twelve metres a side, seen from right above it.
const Yard = struct {
    slab: Slab = undefined,
    weather: Entity = undefined,
    mark: Entity = undefined,

    const across = 12.0;

    fn init(self: *Yard) !void {
        try self.slab.init();
        errdefer self.slab.deinit();
        const world = &self.slab.world;
        try self.slab.paint("red", Paint.red);
        try self.slab.paint("blue", Paint.blue);
        try self.slab.paint("stones", Paint.stones);
        try self.slab.paint("high", Paint.high);
        const scale = across / world_renderer.plane_size;
        try world.setComponent(self.slab.floor, Transform, .{ .scale = math.vec3(scale, 1, scale) });
        // As light as its material says: a mesh that names none is grey, and
        // what lies on it is not.
        var mesh = components.MeshRenderer{};
        mesh.setMesh("plane");
        mesh.setMaterial("#ffffff");
        try world.setComponent(self.slab.floor, components.MeshRenderer, mesh);
        self.weather = try world.createNamedEntity("Weather");
        self.mark = try world.createNamedEntity("Mark");
        try world.setComponent(self.mark, Transform, .ident);
    }

    fn deinit(self: *Yard) void {
        self.slab.deinit();
    }

    /// Through the effects from now on, which bring the light to the screen in
    /// place of each shader.
    fn grade(self: *Yard) !void {
        const eye = try self.slab.world.createNamedEntity("Camera");
        try self.slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try self.slab.world.setComponent(eye, components.PostProcess, .{});
    }

    /// What `from` metres over it sees of the floor laid `way`, under `weather`.
    fn shoot(self: *Yard, way: Way, unlit: bool, from: f32, weather: Environment, heights: []const u8) !Shot {
        const world = &self.slab.world;
        try world.setComponent(self.weather, Environment, weather);
        var red = Material{ .roughness = 1, .unlit = unlit };
        red.setBaseColorTexture("assets/red.png");
        world.removeComponent(self.mark, components.Decal);
        world.removeComponent(self.slab.floor, components.SurfaceWear);
        switch (way) {
            .plain => {},
            .worn => try world.setComponent(self.slab.floor, components.SurfaceWear, .{ .moss = 0.6 }),
            .deep => {
                red.setHeightTexture(heights);
                red.depth = 0.1;
            },
            .in_metres => red.mapping = .world,
            .lit_decal, .lit_tint => {
                const size = math.vec3(across, 0.4, across);
                try world.setComponent(self.mark, components.Decal, .{ .lit = true, .size = size, .blend = if (way == .lit_tint) .multiply else .alpha });
                try world.setComponent(self.mark, Material, red);
                red = .{ .roughness = 1, .unlit = unlit };
                if (way == .lit_decal) red.setBaseColorTexture("assets/blue.png");
            },
        }
        const camera = EntityCamera{ .pos = .{ 0, from, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 0.5, .near = 0.1, .far = 200 };
        return self.slab.shoot(red, camera);
    }
};

/// The widest step between a picture's first pixel and any other.
fn unevenness(shot: Shot) u8 {
    var most: u8 = 0;
    for (shot.pixels, 0..) |value, index| {
        const first = shot.pixels[index % 4];
        most = @max(most, @max(value, first) - @min(value, first));
    }
    return most;
}

/// How far two pictures are from each other in a channel, on average.
fn apart(one: Shot, other: Shot) f32 {
    var total: u64 = 0;
    for (one.pixels, other.pixels) |x, y| total += @max(x, y) - @min(x, y);
    return @as(f32, @floatFromInt(total)) / @as(f32, @floatFromInt(one.pixels.len / 4 * 3));
}

test "in the air: far off, what is worn, deep or laid in metres vanishes into it, and so does a lit decal" {
    var yard = Yard{};
    try yard.init();
    defer yard.deinit();
    for ([_]bool{ false, true }) |graded| {
        if (graded) try yard.grade();
        for (std.enums.values(Way)) |way| {
            var steps: [2]u8 = undefined;
            for (&steps, [_]bool{ false, true }) |*step, air| {
                // The floor is past the grid that the air is worked out in, and
                // the picture goes on round it.
                const shot = try yard.shoot(way, false, 48, .{ .sky = .color, .sky_color = .{ 0.4, 0.4, 0.4, 1 }, .air = air, .air_density = 0.2, .air_height_falloff = 0, .air_anisotropy = 0, .air_distance = 30 }, "assets/stones.png");
                defer shot.deinit();
                step.* = unevenness(shot);
            }
            std.debug.print("in the air: {t}{s}, far off: {d} levels from the sky, {d} without air\n", .{ way, if (graded) ", graded" else "", steps[1], steps[0] });
            try expect(steps[0] > 40 and steps[1] <= 3);
        }
    }
}

test "in the air: a surface and what lies on it are veiled once, as much as the plain picture of them is" {
    var yard = Yard{};
    try yard.init();
    defer yard.deinit();
    const thick = Environment{ .sky = .color, .sky_color = .{ 0.3, 0.35, 0.5, 1 }, .fog = .exponential, .fog_color = .{ 0.1, 0.5, 0.2, 1 }, .fog_density = 0.03, .air = true, .air_density = 0.05, .air_height_falloff = 0, .air_distance = 40 };
    var clear = thick;
    clear.fog = .none;
    clear.air = false;
    for ([_]bool{ false, true }) |graded| {
        if (graded) try yard.grade();
        for ([_]bool{ false, true }) |unlit| {
            // So near that the floor is all there is to see.
            const plain = try yard.shoot(.plain, unlit, 11, thick, "assets/high.png");
            defer plain.deinit();
            const bare = try yard.shoot(.plain, unlit, 11, clear, "assets/high.png");
            defer bare.deinit();
            const veil = apart(plain, bare);
            // Not a tint: it darkens what is veiled already, by as much less as
            // the air hides, which comes near it.
            for ([_]Way{ .deep, .in_metres, .lit_decal }) |way| {
                const shot = try yard.shoot(way, unlit, 11, thick, "assets/high.png");
                defer shot.deinit();
                const off = apart(shot, plain);
                std.debug.print("in the air: {t}{s}{s}: {d:.2} levels from the plain picture, which its air makes {d:.1}\n", .{ way, if (unlit) ", unlit" else "", if (graded) ", graded" else "", off, veil });
                try expect(off < 1 and veil > 10);
            }
        }
    }
}
