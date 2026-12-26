//! Depth in a surface, drawn (docs/RENDERING.md → "Depth in a surface"): what a
//! height map puts under the mesh is seen where a real thing of that depth
//! would be, shades what lies lower, ends with the mesh, and costs a surface
//! without it nothing.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const forward = @import("forward_pipeline.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const png_fixture = @import("../image/png_fixture.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Entity = @import("../ecs/world.zig").Entity;
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const EntityCamera = world_renderer.EntityCamera;
const Material = components.MaterialComponent;

/// Texels of a test picture, and pixels of what is drawn, a side.
const texels = 256;
pub const size = 512;

/// Metres of the floor a side: its picture lies over it once, u with x and v
/// against z.
pub const metres = 2.0;
const depth = 0.2;

pub const Texel = [3]f32;

/// A floor of 2 x 2 m under a sun, in a project of its own.
pub const Slab = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    renderer: world_renderer.WorldRenderer,
    world: World,
    floor: Entity,
    sun: Entity,
    settings: rendering_settings.Settings,

    pub fn init(self: *Slab) !void {
        self.settings = .{};
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, "assets");
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        const shared = try headless.sharedDevice();
        self.renderer = .init(allocator, shared.device, shared.queue);
        errdefer self.renderer.deinit();
        self.renderer.setAssetRoot(self.root);
        self.world = .init(allocator);
        errdefer self.world.deinit();
        self.floor = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(self.floor, Transform, .{ .scale = math.vec3(metres / world_renderer.plane_size, 1, metres / world_renderer.plane_size) });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("plane");
        try self.world.setComponent(self.floor, components.MeshRenderer, mesh);
        self.sun = try self.world.createNamedEntity("Sun");
        try self.sunAt(60);
    }

    pub fn deinit(self: *Slab) void {
        self.world.deinit();
        self.renderer.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A cube of a metre in the floor's place, as white as it is painted.
    pub fn box(self: *Slab) !void {
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial("#ffffff");
        try self.world.setComponent(self.floor, components.MeshRenderer, mesh);
    }

    /// The sun `degrees` over the horizon, on the side the picture begins.
    pub fn sunAt(self: *Slab, degrees: f32) !void {
        const high = math.toRadians(degrees);
        try self.sunFrom(.{ 0, @sin(high), @cos(high) });
    }

    /// The sun where `way` points.
    pub fn sunFrom(self: *Slab, way: [3]f32) !void {
        // A light shines down its own -Z.
        const from = math.normalize3(math.vec3(way[0], way[1], way[2]));
        const axis = math.cross3(math.vec3(0, 0, 1), from);
        const turn = if (@reduce(.Max, @abs(axis)) < 1e-5) math.vec3(0, 1, 0) else math.normalize3(axis);
        try self.world.setComponent(self.sun, Transform, Transform.ident.withRotation(turn, std.math.acos(std.math.clamp(from[2], -1, 1))));
        try self.world.setComponent(self.sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .cast_shadows = true });
    }

    /// Write `assets/<name>.png`, whose texel at `u`, `v` is `of(u, v)`, 0 to 1.
    pub fn paint(self: *Slab, comptime name: []const u8, comptime of: fn (u: f32, v: f32) Texel) !void {
        const rgba = try allocator.alloc(u8, texels * texels * 4);
        defer allocator.free(rgba);
        for (0..texels * texels) |index| {
            const u = (@as(f32, @floatFromInt(index % texels)) + 0.5) / texels;
            const v = (@as(f32, @floatFromInt(index / texels)) + 0.5) / texels;
            for (rgba[index * 4 ..][0..3], of(u, v)) |*out, value| out.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
            rgba[index * 4 + 3] = 255;
        }
        const bytes = try png_fixture.encodeStored(allocator, texels, texels, rgba);
        defer allocator.free(bytes);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "assets/" ++ name ++ ".png", .data = bytes });
        self.renderer.assets.clear();
    }

    pub fn wear(self: *Slab, look: Material) !void {
        try self.world.setComponent(self.floor, Material, look);
    }

    /// What `camera` sees of it in `look`.
    pub fn shoot(self: *Slab, look: Material, camera: EntityCamera) !Shot {
        try self.wear(look);
        return self.draw(camera);
    }

    pub fn draw(self: *Slab, camera: EntityCamera) !Shot {
        const shared = try headless.sharedDevice();
        return .{ .pixels = try headless.renderToPixelsWithSettings(allocator, &self.renderer, shared.instance, &self.world, camera.camera(), size, size, 0, null, self.settings) };
    }
};

pub const Shot = struct {
    pixels: []u8,

    pub fn deinit(self: Shot) void {
        allocator.free(self.pixels);
    }

    pub fn luma(self: Shot, x: usize, y: usize) f32 {
        const pixel = self.pixels[(y * size + x) * 4 ..][0..3];
        return 0.2126 * @as(f32, @floatFromInt(pixel[0])) + 0.7152 * @as(f32, @floatFromInt(pixel[1])) + 0.0722 * @as(f32, @floatFromInt(pixel[2]));
    }

    /// The mean of the 5 x 5 pixels round where `camera` sees `point`.
    pub fn at(self: Shot, camera: *const EntityCamera, point: [3]f32) f32 {
        const middle = pixelOf(camera, point);
        const column: usize = @intFromFloat(middle[0]);
        const row: usize = @intFromFloat(middle[1]);
        var total: f32 = 0;
        for (row - 2..row + 3) |y| for (column - 2..column + 3) |x| {
            total += self.luma(x, y);
        };
        return total / 25;
    }

    /// The picture at a point of it, between the four pixels round it.
    pub fn between(self: Shot, point: [2]f32) f32 {
        const left = @floor(point[0] - 0.5);
        const top = @floor(point[1] - 0.5);
        const x: usize = @intFromFloat(left);
        const y: usize = @intFromFloat(top);
        const right_part = point[0] - 0.5 - left;
        const low_part = point[1] - 0.5 - top;
        const upper = self.luma(x, y) * (1 - right_part) + self.luma(x + 1, y) * right_part;
        const lower = self.luma(x, y + 1) * (1 - right_part) + self.luma(x + 1, y + 1) * right_part;
        return upper * (1 - low_part) + lower * low_part;
    }

    /// How much redder than blue the same pixels are.
    pub fn rednessAt(self: Shot, camera: *const EntityCamera, point: [3]f32) f32 {
        const middle = pixelOf(camera, point);
        const column: usize = @intFromFloat(middle[0]);
        const row: usize = @intFromFloat(middle[1]);
        var total: f32 = 0;
        for (row - 2..row + 3) |y| for (column - 2..column + 3) |x| {
            const pixel = self.pixels[(y * size + x) * 4 ..][0..3];
            total += @as(f32, @floatFromInt(pixel[0])) - @as(f32, @floatFromInt(pixel[2]));
        };
        return total / 25;
    }

    /// The middle of what is bright.
    fn spot(self: Shot) [2]f32 {
        var sum = [3]f32{ 0, 0, 0 };
        for (0..size) |y| for (0..size) |x| {
            const over = self.luma(x, y) - 128;
            if (over <= 0) continue;
            sum[0] += over * (@as(f32, @floatFromInt(x)) + 0.5);
            sum[1] += over * (@as(f32, @floatFromInt(y)) + 0.5);
            sum[2] += over;
        };
        return .{ sum[0] / sum[2], sum[1] / sum[2] };
    }

    /// The largest difference from `other` in any channel of any pixel.
    pub fn furthest(self: Shot, other: Shot) u8 {
        var most: u8 = 0;
        for (self.pixels, other.pixels) |x, y| most = @max(most, @max(x, y) - @min(x, y));
        return most;
    }
};

/// Where `camera` sees `point`, in pixels from the top left.
pub fn pixelOf(camera: *const EntityCamera, point: [3]f32) [2]f32 {
    const matrix = camera.camera().viewProjection(1);
    var clip: math.Vec = matrix[3];
    inline for (0..3) |axis| clip += matrix[axis] * @as(math.Vec, @splat(point[axis]));
    return .{ (clip[0] / clip[3] * 0.5 + 0.5) * size, (0.5 - clip[1] / clip[3] * 0.5) * size };
}

/// From right over the floor, its far side at the top.
const overhead = EntityCamera{ .pos = .{ 0, 4, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 0.55, .near = 0.1, .far = 100 };

fn black(_: f32, _: f32) Texel {
    return @splat(0);
}

fn white(_: f32, _: f32) Texel {
    return @splat(1);
}

/// White on black: a dot 6 cm across, a quarter of the floor from its middle.
fn dot(u: f32, v: f32) Texel {
    return @splat(if (std.math.hypot(u - dot_uv[0], v - dot_uv[1]) * metres < 0.03) 1 else 0);
}
const dot_uv = [2]f32{ 0.7, 0.65 };

/// The first half of the picture is high, the second low.
fn step(_: f32, v: f32) Texel {
    return @splat(if (v < 0.5) 1 else 0);
}

fn material(textures: struct { color: ?[]const u8 = null, height: ?[]const u8 = null, normal: ?[]const u8 = null }, base: Material) Material {
    var out = base;
    if (textures.color) |path| out.setBaseColorTexture(path);
    if (textures.height) |path| out.setHeightTexture(path);
    if (textures.normal) |path| out.setNormalTexture(path);
    return out;
}

test "surface depth: a point under the mesh is seen where a real one of that depth would be" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("dot", dot);
    const Heights = struct {
        fn low(_: f32, _: f32) Texel {
            return @splat(0.25);
        }
        /// Highest at the picture's left edge.
        fn slope(u: f32, _: f32) Texel {
            return @splat(1 - u);
        }
    };
    try slab.paint("black", black);
    try slab.paint("low", Heights.low);
    try slab.paint("slope", Heights.slope);
    var flat_map = EntityCamera.lookingAt(math.vec3(2, 2.4, 1.5), math.vec3(0, 0, 0));
    flat_map.mode = .orthographic;
    flat_map.ortho_size = 1.4;
    const cameras = [_]EntityCamera{
        overhead,
        .lookingAt(math.vec3(2, 2, 1), math.vec3(0, 0, 0)),
        .lookingAt(math.vec3(-2.2, 1.6, -0.8), math.vec3(0, 0, 0)),
        flat_map,
    };
    const height = [_]f32{ 0, 0.25, 1 - dot_uv[0] };
    for ([_][]const u8{ "assets/black.png", "assets/low.png", "assets/slope.png" }, height) |map, high| {
        try slab.wear(material(.{ .color = "assets/dot.png", .height = map }, .{ .unlit = true, .depth = depth }));
        for (&cameras, 0..) |*camera, index| {
            const shot = try slab.draw(camera.*);
            defer shot.deinit();
            const seen = shot.spot();
            const there = pixelOf(camera, .{ (dot_uv[0] - 0.5) * metres, -depth * (1 - high), (0.5 - dot_uv[1]) * metres });
            const on_top = pixelOf(camera, .{ (dot_uv[0] - 0.5) * metres, 0, (0.5 - dot_uv[1]) * metres });
            std.debug.print("surface depth: {s}, camera {d}: seen at {d:.1} {d:.1}, a real one at {d:.1} {d:.1}, one on the floor at {d:.1} {d:.1}\n", .{ map, index, seen[0], seen[1], there[0], there[1], on_top[0], on_top[1] });
            try std.testing.expectApproxEqAbs(there[0], seen[0], 0.8);
            try std.testing.expectApproxEqAbs(there[1], seen[1], 0.8);
        }
    }
}

test "surface depth: every pixel of a slope shows what lies under it" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const Waves = struct {
        /// Two round ridges with round valleys, the steepest at 32 degrees.
        fn heights(_: f32, v: f32) Texel {
            return @splat(0.5 - 0.5 * @cos(v * 2 * std.math.tau));
        }
        fn bands(_: f32, v: f32) Texel {
            return @splat(0.5 - 0.4 * @cos(v * 8 * std.math.tau + 1));
        }
    };
    try slab.paint("waves", Waves.heights);
    try slab.paint("bands", Waves.bands);
    // As bright as its picture.
    var white_mesh = components.MeshRenderer{};
    white_mesh.setMesh("plane");
    white_mesh.setMaterial("#ffffff");
    try slab.world.setComponent(slab.floor, components.MeshRenderer, white_mesh);
    try slab.wear(material(.{ .color = "assets/bands.png", .height = "assets/waves.png" }, .{ .unlit = true, .depth = depth }));
    // Steeper than any slope, so nothing hides what is behind it.
    const camera = EntityCamera.lookingAt(math.vec3(0.3, 2.2, 1.6), math.vec3(0, 0, 0));
    const shot = try slab.draw(camera);
    defer shot.deinit();
    const points = 300;
    var worst: f32 = 0;
    var total: f32 = 0;
    var wrong: usize = 0;
    for (0..points) |row| for (0..points) |column| {
        const u = 0.2 + 0.6 * (@as(f32, @floatFromInt(column)) + 0.5) / points;
        const v = 0.2 + 0.6 * (@as(f32, @floatFromInt(row)) + 0.5) / points;
        const seen = shot.between(pixelOf(&camera, .{ (u - 0.5) * metres, -depth * (1 - Waves.heights(u, v)[0]), (0.5 - v) * metres }));
        const away = @abs(seen - Waves.bands(u, v)[0] * 255);
        worst = @max(worst, away);
        total += away;
        if (away > 8) wrong += 1;
    };
    std.debug.print("surface depth: {d} points of a slope are {d:.2} levels from what lies there, at most {d:.1}; {d} are more than 8 off\n", .{ points * points, total / (points * points), worst, wrong });
    try std.testing.expectEqual(0, wrong);
}

test "surface depth: something thin is whole when the eye looks along the surface" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const Wall = struct {
        fn from(u: f32, v: f32) f32 {
            return @abs(v - 0.5 - 0.1 * (u - 0.5)) * texels;
        }
        /// Three texels thick, 2.3 cm, and as high as the heights go.
        fn heights(u: f32, v: f32) Texel {
            return @splat(if (from(u, v) < 1.5) 1 else 0);
        }
        fn paint(u: f32, v: f32) Texel {
            return @splat(if (from(u, v) < 6) 1 else 0);
        }
    };
    try slab.paint("wall", Wall.heights);
    try slab.paint("white_wall", Wall.paint);
    // Cut, or the wall of the next repeat stands past the far edge.
    try slab.wear(material(.{ .color = "assets/white_wall.png", .height = "assets/wall.png" }, .{ .unlit = true, .depth = depth, .depth_cut = true }));
    // 11 degrees over the floor: a ray passes 150 texels on its way down.
    const shot = try slab.draw(.lookingAt(math.vec3(0, 0.5, 2.6), math.vec3(0, 0, 0)));
    defer shot.deinit();
    var holes: usize = 0;
    var wall: usize = 0;
    for (size / 4..size * 3 / 4) |x| {
        var first: ?usize = null;
        var last: usize = 0;
        var seen: usize = 0;
        for (0..size) |y| if (shot.luma(x, y) > 100) {
            if (first == null) first = y;
            last = y;
            seen += 1;
        };
        holes += last + 1 - (first orelse 0) - seen;
        wall += seen;
    }
    std.debug.print("surface depth: a thin wall is {d:.1} pixels high, with holes of {d:.1}\n", .{ perColumn(wall), perColumn(holes) });
    try expect(perColumn(wall) > 25 and holes * 20 < wall);
}

fn perColumn(pixels: usize) f32 {
    return @as(f32, @floatFromInt(pixels)) / (size / 2);
}

test "surface depth: what is high shades what lies lower, as far as the light is low" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("step", step);
    const base = material(.{ .height = "assets/step.png" }, .{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 1, .depth = depth });
    // The high half ends at z = 0; the light comes over it. Its shadow is as
    // long as the step is deep over the slope of the light.
    for ([_]f32{ 45, 26.565 }, [_]f32{ 0.2, 0.4 }) |degrees, reach| {
        try slab.sunAt(degrees);
        try slab.wear(base);
        const shot = try slab.draw(overhead);
        defer shot.deinit();
        const inside = shot.at(&overhead, .{ 0.1, -depth, -reach * 0.5 });
        const near_end = shot.at(&overhead, .{ 0.1, -depth, -reach * 0.85 });
        const past = shot.at(&overhead, .{ 0.1, -depth, -reach * 1.3 });
        const high = shot.at(&overhead, .{ 0.1, 0, 0.3 });
        std.debug.print("surface depth: sun at {d:.0} degrees: in the shadow {d:.1}, near its end {d:.1}, past it {d:.1}, on the high half {d:.1}\n", .{ degrees, inside, near_end, past, high });
        try expect(inside < past * 0.6);
        // Softer the farther off what is in the way.
        try expect(near_end > inside + 20 and near_end < past - 15);
        try expect(@abs(past - high) < 3);
        // Without shadows the low half is as bright as the high one.
        var bare = base;
        bare.depth_shadow = 0;
        try slab.wear(bare);
        const lit = try slab.draw(overhead);
        defer lit.deinit();
        try expect(@abs(lit.at(&overhead, .{ 0.1, -depth, -reach * 0.5 }) - high) < 3);
    }
}

test "surface depth: heights lean the light on them where there is no normal map" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const Heights = struct {
        /// Ridges across the light, as steep on both sides: 0.05 m up in 0.125.
        fn ridges(_: f32, v: f32) Texel {
            return @splat(1 - @abs(@mod(v * 8, 1) * 2 - 1));
        }
    };
    try slab.paint("ridges", Heights.ridges);
    try slab.sunAt(45);
    try slab.wear(material(.{ .height = "assets/ridges.png" }, .{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 1, .depth = 0.05, .depth_shadow = 0 }));
    const shot = try slab.draw(overhead);
    defer shot.deinit();
    // v grows away from the light, and a ridge rises over its first half: that
    // one leans to the light.
    const toward = shot.at(&overhead, .{ 0.1, -0.025, (0.5 - (4.25 / 8.0)) * metres });
    const away = shot.at(&overhead, .{ 0.1, -0.025, (0.5 - (4.75 / 8.0)) * metres });
    std.debug.print("surface depth: a slope to the light {d:.1}, one from it {d:.1}\n", .{ toward, away });
    try expect(toward > away + 30);
}

test "surface depth: the edge is cut where a ray leaves the mesh, and the picture goes on without" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("black", black);
    // All of it 0.2 m down, seen at 45 degrees: past the far edge there is
    // nothing to see for the last 0.2 m of the mesh.
    const camera = EntityCamera.lookingAt(math.vec3(3, 3, 0), math.vec3(0, 0, 0));
    var base = material(.{ .height = "assets/black.png" }, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .unlit = true, .depth = depth });
    try slab.wear(base);
    const whole = try slab.draw(camera);
    defer whole.deinit();
    base.depth_cut = true;
    try slab.wear(base);
    const cut = try slab.draw(camera);
    defer cut.deinit();
    const edge = [3]f32{ -0.93, 0, 0 };
    const inside = [3]f32{ -0.7, 0, 0 };
    std.debug.print("surface depth: at the far edge {d:.1}, cut {d:.1}; inside {d:.1}, cut {d:.1}\n", .{ whole.at(&camera, edge), cut.at(&camera, edge), whole.at(&camera, inside), cut.at(&camera, inside) });
    try expect(whole.at(&camera, edge) > 200 and cut.at(&camera, edge) < 60);
    try expect(whole.at(&camera, inside) > 200 and cut.at(&camera, inside) > 200);
}

test "surface depth: with none a frame makes nothing; flat heights and a surface far off are the plain picture" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("dot", dot);
    try slab.paint("white", white);
    try slab.paint("step", step);
    const near = EntityCamera.lookingAt(math.vec3(2, 2, 1), math.vec3(0, 0, 0));
    // A pixel is 0.4 m there.
    const far = EntityCamera.lookingAt(math.vec3(120, 150, 60), math.vec3(0, 0, 0));
    const plain = material(.{ .color = "assets/dot.png" }, .{ .roughness = 0.4 });
    try slab.wear(plain);
    const reference = try slab.draw(near);
    defer reference.deinit();
    const from_far = try slab.draw(far);
    defer from_far.deinit();
    try expect(slab.renderer.pipeline.surfaced.made == null);
    try std.testing.expectEqual(@as(usize, 0), slab.renderer.surfaces.params.items.len);

    try slab.wear(material(.{ .color = "assets/dot.png", .height = "assets/white.png" }, .{ .roughness = 0.4, .depth = depth }));
    const flat = try slab.draw(near);
    defer flat.deinit();
    // A picture by a card whose driver takes seconds for each has no twin made for a fade.
    try std.testing.expectEqual(@as(u32, if (slab.renderer.pipeline.sparing) 1 else 2), slab.renderer.pipeline.surfaced.built);
    try slab.wear(material(.{ .color = "assets/dot.png", .height = "assets/step.png" }, .{ .roughness = 0.4, .depth = depth, .normal_scale = 0 }));
    const deep_far = try slab.draw(far);
    defer deep_far.deinit();
    std.debug.print("surface depth: flat heights {d} levels from the plain picture, deep ones from afar {d}\n", .{ reference.furthest(flat), from_far.furthest(deep_far) });
    try expect(reference.furthest(flat) <= 2);
    try expect(from_far.furthest(deep_far) <= 2);
}

test "surface depth: a normal map alone gives the depth it was made from" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const Bumps = struct {
        const waves = 3.0;
        /// Of the picture's side: how high a wave is, so that its slopes are
        /// the normal map's.
        const high = 0.03;

        fn height(u: f32, v: f32) f32 {
            return 0.5 + 0.25 * @cos(u * std.math.tau * waves) + 0.25 * @cos(v * std.math.tau * waves);
        }
        fn heights(u: f32, v: f32) Texel {
            return @splat(height(u, v));
        }
        fn normals(u: f32, v: f32) Texel {
            const slope = 0.25 * std.math.tau * waves * high;
            const across = -slope * @sin(u * std.math.tau * waves);
            const down = -slope * @sin(v * std.math.tau * waves);
            const long = @sqrt(across * across + down * down + 1);
            return .{ (-across / long + 1) / 2, (down / long + 1) / 2, (1 / long + 1) / 2 };
        }
    };
    try slab.paint("heights", Bumps.heights);
    try slab.paint("normals", Bumps.normals);
    try slab.paint("grid", struct {
        fn of(u: f32, v: f32) Texel {
            return @splat(if (@mod(u * 16, 1) < 0.2 or @mod(v * 16, 1) < 0.2) 1 else 0.1);
        }
    }.of);
    const camera = EntityCamera.lookingAt(math.vec3(1.6, 1.6, 0.9), math.vec3(0, 0, 0));
    const base = Material{ .unlit = true, .depth = 0.12 };
    try slab.wear(material(.{ .color = "assets/grid.png", .height = "assets/heights.png" }, base));
    const given = try slab.draw(camera);
    defer given.deinit();
    try slab.wear(material(.{ .color = "assets/grid.png", .normal = "assets/normals.png" }, base));
    const made = try slab.draw(camera);
    defer made.deinit();
    try slab.wear(material(.{ .color = "assets/grid.png" }, .{ .unlit = true }));
    const flat = try slab.draw(camera);
    defer flat.deinit();
    const Mean = struct {
        fn of(one: Shot, two: Shot) f64 {
            var total: f64 = 0;
            for (one.pixels, two.pixels) |x, y| total += @floatFromInt(@max(x, y) - @min(x, y));
            return total / @as(f64, @floatFromInt(one.pixels.len));
        }
    };
    std.debug.print("surface depth: made from the normal map {d:.2} levels from its own heights on average, flat {d:.2}\n", .{ Mean.of(given, made), Mean.of(given, flat) });
    try expect(Mean.of(given, made) < Mean.of(given, flat) * 0.25);
}

test "surface depth: the screen is mirrored where what lies under the mesh is smooth" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const Smooth = struct {
        /// Metal, a mirror past the floor's middle and dull before it.
        fn far(_: f32, v: f32) Texel {
            return .{ 1, if (v < 0.5) 1 else 0.05, 1 };
        }
        fn near(_: f32, v: f32) Texel {
            return .{ 1, if (v < 0.5) 0.05 else 1, 1 };
        }
    };
    try slab.paint("black", black);
    try slab.paint("far", Smooth.far);
    try slab.paint("near", Smooth.near);
    try slab.world.setComponent(try slab.world.createNamedEntity("Sky"), components.Environment, .{});
    const eye = try slab.world.createNamedEntity("Camera");
    try slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try slab.world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    const box = try slab.world.createNamedEntity("Box");
    try slab.world.setComponent(box, Transform, .{ .position = math.vec3(0, 0.6, -0.8), .scale = math.vec3(1.4, 1, 0.2) });
    var cube = components.MeshRenderer{ .cast_shadows = false };
    cube.setMesh("cube");
    try slab.world.setComponent(box, components.MeshRenderer, cube);
    try slab.world.setComponent(box, Material, .{ .base_color = .{ 0.9, 0.02, 0.02, 1 }, .unlit = true });
    // The floor lies 0.2 m under its mesh, so what is right behind its middle
    // is seen through the mesh up to 0.4 m before it.
    const camera = EntityCamera.lookingAt(math.vec3(0, 1.4, 3.4), math.vec3(0, 0.1, 0));
    const point = [3]f32{ 0, 0, 0.2 };
    var redness: [2]f32 = undefined;
    for ([_][]const u8{ "assets/far.png", "assets/near.png" }, &redness) |map, *red| {
        var floor = material(.{ .height = "assets/black.png" }, .{ .metallic = 1, .roughness = 1, .depth = depth });
        floor.setMetallicRoughnessTexture(map);
        try slab.wear(floor);
        const shot = try slab.draw(camera);
        defer shot.deinit();
        red.* = shot.rednessAt(&camera, point);
    }
    std.debug.print("surface depth: the box in the floor: {d:.0} redder than blue where the mirror is under the pixel, {d:.0} where only the mesh has it there\n", .{ redness[0], redness[1] });
    try expect(redness[0] > 60);
    try expect(redness[1] < 10);
}

test "surface depth: every pipeline a surface can ask for is built" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const pipeline = &slab.renderer.pipeline;
    // Each with its twin, whatever card this is.
    pipeline.sparing = false;
    // A look at the plain ones first: `litVariant` asks for them.
    try slab.wear(.{});
    (try slab.draw(overhead)).deinit();
    var expected: u32 = 0;
    for ([_]surface_pipeline.PartSet{ .initOne(.depth), .full }) |parts| {
        for ([_]bool{ false, true }) |hdr| for ([_]bool{ false, true }) |skinned| for ([_]bool{ false, true }) |second| {
            var draw = bareDraw(parts);
            if (skinned) draw.skin_vertex_buffer = pipeline.joint_buffer;
            if (second) draw.uv_pair_buffer = pipeline.joint_buffer;
            draw.occlusion_map = second;
            surface_pipeline.SurfacePipelines.prepare(pipeline, &.{draw}, hdr);
            expected += 2;
            try std.testing.expectEqual(expected, pipeline.surfaced.built);
            try expect(pipeline.surfaced.pipelineFor(pipeline, draw, hdr) != null);
        };
    }
    try expect(pipeline.surfaced.pipelineFor(pipeline, bareDraw(.empty), false) == null);
}

test "surface depth: past the last pipeline there is room for a surface is plain, and that is said" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const pipeline = &slab.renderer.pipeline;
    const surfaced = &pipeline.surfaced;
    // Each with its twin, whatever card this is.
    pipeline.sparing = false;
    try slab.wear(.{});
    (try slab.draw(overhead)).deinit();
    surfaced.most = 2;
    const kinds = [_]surface_pipeline.PartSet{ .initOne(.depth), .initOne(.detail) };
    for (kinds, 0..) |parts, index| {
        const draw = bareDraw(parts);
        for (0..2) |_| surface_pipeline.SurfacePipelines.prepare(pipeline, &.{draw}, false);
        try std.testing.expectEqual(@as(u32, 2), surfaced.built);
        try std.testing.expectEqual(index == 0, surfaced.pipelineFor(pipeline, draw, false) != null);
        try std.testing.expectEqual(index == 1, surfaced.warned);
    }
}

/// A draw of nothing with these parts, to ask for its pipeline.
fn bareDraw(parts: surface_pipeline.PartSet) forward.DrawCommand {
    return .{
        .vertex_buffer = null,
        .vertex_count = 0,
        .index_buffer = null,
        .index_count = 0,
        .instance_buffer = null,
        .instance_offset = 0,
        .instance_count = 0,
        .surface = parts,
        .toon = false,
        .holes = false,
    };
}
