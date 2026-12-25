//! **A picture on a surface is read as sharp as its pixel asks for**, however
//! the surface is made. A graphics driver may work out a pixel's slopes inside a
//! branch that its neighbours do not take; what it reads there is a far too
//! small copy of the picture, a grey dot (docs/RENDERING.md → "Traps", "Slopes
//! and branches"). Every kind of surface is drawn here from so near that each
//! texel covers several pixels: there it must be the same picture whether or not
//! its textures have smaller copies. What reads smaller ones on purpose has a
//! smooth picture instead, and no pixel of it may stand out from those round it.
//!
//! `ZIGAME_SMALL_COPIES=<folder>` writes the pictures. Needs a GPU; without an
//! adapter these skip.
const std = @import("std");
const surface = @import("surface_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const size = surface.size;
const metres = surface.metres;
const Decal = components.Decal;
const EntityCamera = world_renderer.EntityCamera;
const Material = components.MaterialComponent;
const Shot = surface.Shot;
const Slab = surface.Slab;
const SurfaceWear = components.SurfaceWear;

/// Texels of a picture, a side.
const texels = 128;

// ─── The pictures ───────────────────────────────────────────────────────────

/// No two texels alike: any smaller copy is another picture.
fn noise(x: usize, y: usize, lane: u32) f32 {
    var state = @as(u32, @truncate(y * texels + x)) *% 4 +% lane;
    state = (state ^ (state >> 15)) *% 0x2c1b3c6d;
    state = (state ^ (state >> 12)) *% 0x297a2d39;
    state = (state ^ (state >> 15)) *% 0x9e3779b1;
    return @as(f32, @floatFromInt((state ^ (state >> 16)) & 0xffff)) / 65535;
}

/// Three waves over the picture, which meet at its edges.
fn waves(x: usize, y: usize, lane: u32) f32 {
    const u = (@as(f32, @floatFromInt(x)) + 0.5) / texels * std.math.tau;
    const v = (@as(f32, @floatFromInt(y)) + 0.5) / texels * std.math.tau;
    return 0.5 + 0.45 * @sin(u + @as(f32, @floatFromInt(lane))) * @cos(v);
}

const Painter = *const fn (x: usize, y: usize) [4]f32;

fn noisyColors(x: usize, y: usize) [4]f32 {
    return .{ noise(x, y, 0), noise(x, y, 1), noise(x, y, 2), 1 };
}
/// Holes in it, a texel each.
fn noisyHoles(x: usize, y: usize) [4]f32 {
    return .{ noise(x, y, 0), noise(x, y, 1), noise(x, y, 2), if (noise(x, y, 3) < 0.3) 0 else 1 };
}
fn noisyLean(x: usize, y: usize) [4]f32 {
    return leaning((noise(x, y, 0) - 0.5) * 0.9, (noise(x, y, 1) - 0.5) * 0.9);
}
fn noisyNumbers(x: usize, y: usize) [4]f32 {
    return .{ 0.4 + 0.6 * noise(x, y, 0), 0.3 + 0.7 * noise(x, y, 1), noise(x, y, 2), 1 };
}
fn noisyMask(x: usize, y: usize) [4]f32 {
    return .{ noise(x, y, 0), noise(x, y, 1), noise(x, y, 2), noise(x, y, 3) };
}
/// Eight mounds a side, so that a ray meets one in a few steps.
fn mounds(x: usize, y: usize) [4]f32 {
    const u = @as(f32, @floatFromInt(x)) / texels * std.math.tau * 8;
    const v = @as(f32, @floatFromInt(y)) / texels * std.math.tau * 8;
    const high = 0.5 + 0.25 * (@sin(u) + @cos(v));
    return .{ high, high, high, 1 };
}
fn level(_: usize, _: usize) [4]f32 {
    return leaning(0, 0);
}
pub fn calmColors(x: usize, y: usize) [4]f32 {
    return .{ waves(x, y, 0), waves(x, y, 1), waves(x, y, 2), 1 };
}
pub fn calmLean(x: usize, y: usize) [4]f32 {
    return leaning((waves(x, y, 0) - 0.5) * 0.8, (waves(x, y, 2) - 0.5) * 0.8);
}

fn leaning(across: f32, down: f32) [4]f32 {
    const long = @sqrt(across * across + down * down + 1);
    return .{ (across / long + 1) / 2, (down / long + 1) / 2, (1 / long + 1) / 2, 1 };
}

const Picture = struct { name: []const u8, of: Painter };
const pictures = [_]Picture{
    .{ .name = "colors", .of = noisyColors },
    .{ .name = "holes", .of = noisyHoles },
    .{ .name = "lean", .of = noisyLean },
    .{ .name = "numbers", .of = noisyNumbers },
    .{ .name = "mask", .of = noisyMask },
    .{ .name = "mounds", .of = mounds },
    .{ .name = "level", .of = level },
    .{ .name = "calm", .of = calmColors },
    .{ .name = "calm_lean", .of = calmLean },
};

/// The PNG `of` paints. The caller frees it.
pub fn painted(of: Painter) ![]u8 {
    const rgba = try allocator.alloc(u8, texels * texels * 4);
    defer allocator.free(rgba);
    for (0..texels * texels) |index| {
        for (rgba[index * 4 ..][0..4], of(index % texels, index / texels)) |*out, value| out.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
    }
    return png.encodeRgba(allocator, texels, texels, rgba);
}

fn paintAll(slab: *Slab) !void {
    for (pictures) |picture| {
        const bytes = try painted(picture.of);
        defer allocator.free(bytes);
        var path: [64]u8 = undefined;
        try slab.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path, "assets/{s}.png", .{picture.name}), .data = bytes });
    }
}

/// With smaller copies of every picture, or with none. The heights keep theirs:
/// what gathers on a surface asks them how a place as wide as a joint lies.
fn smallCopies(slab: *Slab, there: bool) !void {
    for (pictures) |picture| {
        var path: [64]u8 = undefined;
        try slab.tmp.dir.writeFile(io, .{
            .sub_path = try std.fmt.bufPrint(&path, "assets/{s}.png.import.json", .{picture.name}),
            .data = if (there or picture.of == mounds) "{\"compress\": false}" else "{\"compress\": false, \"mipmaps\": false}",
        });
    }
    slab.renderer.assets.clear();
}

// ─── The surfaces ───────────────────────────────────────────────────────────

pub const Kind = enum {
    plain,
    /// Holes in its picture, and seen from both sides.
    cut_out,
    /// A clear coat over it (`pbr_layers.wgsl`).
    coated,
    /// In patches (`Material.tiling`).
    scattered,
    /// Laid in the world, from three sides, on a ball.
    in_metres,
    scattered_in_metres,
    /// A second normal map for up close.
    detailed,
    /// Depth from a height map, its edge cut.
    deep,
    deep_in_metres,
    /// Dirt, moss, water and bare edges where a painted mask has them.
    worn,
    worn_deep,
    /// Everything at once.
    all_of_it,
    /// A picture laid on the floor, and one with every map.
    decal,
    decal_lit,

    fn onBall(self: Kind) bool {
        return switch (self) {
            .in_metres, .scattered_in_metres, .deep_in_metres, .all_of_it => true,
            else => false,
        };
    }
};

/// Every map there is, 64 texels to a metre.
fn mapped() Material {
    var look = Material{ .roughness = 1, .metallic = 0.5, .uv_scale = .{ 1, 1, 0, 0 } };
    look.setBaseColorTexture("assets/colors.png");
    look.setNormalTexture("assets/lean.png");
    look.setMetallicRoughnessTexture("assets/numbers.png");
    look.setOcclusionTexture("assets/numbers.png");
    look.setEmissiveTexture("assets/colors.png");
    look.emissive = .{ 0.2, 0.2, 0.2, 1 };
    return look;
}

fn dress(slab: *Slab, kind: Kind) !void {
    const floor = slab.floor;
    var mesh = components.MeshRenderer{};
    mesh.setMesh(if (kind.onBall()) "sphere" else "plane");
    mesh.setMaterial("#ffffff");
    try slab.world.setComponent(floor, components.MeshRenderer, mesh);
    try slab.world.setComponent(floor, Transform, if (kind.onBall()) .ident else .{ .scale = math.vec3(metres / world_renderer.plane_size, 1, metres / world_renderer.plane_size) });
    slab.world.removeComponent(floor, SurfaceWear);
    for (slab.world.entitiesWith(Decal)) |old| slab.world.removeComponent(old, Decal);

    var look = mapped();
    var worn = SurfaceWear{ .dirt = 0.6, .moss = 0.5, .wetness = 0.5, .edge_wear = 0.6, .patch_size = 0.1 };
    worn.setMaskTexture("assets/mask.png");
    switch (kind) {
        .plain => {},
        .cut_out => {
            look.setBaseColorTexture("assets/holes.png");
            look.alpha_mode = .cutout;
            look.double_sided = true;
        },
        .coated => look.clearcoat = 1,
        .scattered => look.tiling = .scattered,
        .in_metres => {},
        .scattered_in_metres => look.tiling = .scattered,
        .detailed => {},
        .deep, .deep_in_metres => {},
        // Where a normal map tells of its hollows it is read at the size of a
        // joint, on purpose: a level one tells the same at every size.
        .worn => look.setNormalTexture("assets/level.png"),
        .worn_deep, .all_of_it => {},
        .decal, .decal_lit => {
            const paint = try slab.world.createNamedEntity("Paint");
            var decal = Decal{ .size = .{ 1, 0.2, 1, 0 }, .lit = kind == .decal_lit };
            if (kind == .decal) decal.setTexture("assets/holes.png");
            try slab.world.setComponent(paint, Transform, .ident);
            try slab.world.setComponent(paint, Decal, decal);
            if (kind == .decal_lit) try slab.world.setComponent(paint, Material, look);
            look = .{ .roughness = 1 };
        },
    }
    if (kind.onBall()) {
        look.mapping = .world;
        look.uv_scale = .{ 0.5, 0.5, 0, 0 };
    }
    if (kind == .detailed or kind == .all_of_it) {
        look.setDetailNormalTexture("assets/lean.png");
        look.detail_scale = 1.7;
    }
    if (kind == .deep or kind == .deep_in_metres or kind == .worn_deep or kind == .all_of_it) {
        look.setHeightTexture("assets/mounds.png");
        look.depth = 0.04;
        look.depth_cut = !kind.onBall();
    }
    if (kind == .all_of_it) {
        look.tiling = .scattered;
        look.far_scale = 4;
    }
    if (kind == .worn or kind == .worn_deep or kind == .all_of_it) try slab.world.setComponent(floor, SurfaceWear, worn);
    try slab.wear(look);
}

/// So near that a texel is several pixels wide.
fn close(kind: Kind) EntityCamera {
    // On a ball: where all three sides count, and round it where one stops.
    if (kind.onBall()) return seen(.{ 1.2, 1.2, 1.2 }, .{ 0.28, 0.28, 0.28 }, 0.55);
    return seen(.{ 0.55, 0.8, 0.75 }, .{ 0.1, 0, 0.05 }, 0.45);
}

/// What `width` metres round `target` look like from `eye`.
fn seen(eye: [3]f32, target: [3]f32, width: f32) EntityCamera {
    const away = math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]);
    const far = @sqrt(@reduce(.Add, away * away));
    return .{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = math.normalize3(away), .up = .{ 0, 1, 0, 0 }, .fov_y = 2 * std.math.atan(width / 2 / far), .near = 0.05, .far = 100 };
}

// ─── Looking ────────────────────────────────────────────────────────────────

/// Pixels that are more than a little another in `other`.
fn others(one: Shot, other: Shot) usize {
    var count: usize = 0;
    for (0..size * size) |index| {
        var most: u8 = 0;
        for (one.pixels[index * 4 ..][0..3], other.pixels[index * 4 ..][0..3]) |x, y| most = @max(most, @max(x, y) - @min(x, y));
        count += @intFromBool(most > 6);
    }
    return count;
}

/// How far the light of the picture's pixels lies from their mean.
fn spread(shot: Shot) f32 {
    var total: f64 = 0;
    for (0..size) |y| for (0..size) |x| {
        total += shot.luma(x, y);
    };
    const mean = total / (size * size);
    var away: f64 = 0;
    for (0..size) |y| for (0..size) |x| {
        away += (shot.luma(x, y) - mean) * (shot.luma(x, y) - mean);
    };
    return @floatCast(@sqrt(away / (size * size)));
}

/// Pixels of a smooth picture `wide` pixels wide that are `off` or more from the
/// middle one of the eight round them.
pub fn standOut(pixels: []const u8, wide: usize, off: u8) usize {
    const high = pixels.len / 4 / wide;
    var count: usize = 0;
    for (1..high - 1) |y| for (1..wide - 1) |x| {
        for (0..3) |lane| {
            var round: [8]u8 = undefined;
            var filled: usize = 0;
            for (y - 1..y + 2) |row| for (x - 1..x + 2) |column| {
                if (row == y and column == x) continue;
                round[filled] = pixels[(row * wide + column) * 4 + lane];
                filled += 1;
            };
            std.mem.sort(u8, &round, {}, std.sort.asc(u8));
            const middle = (@as(u16, round[3]) + round[4]) / 2;
            const own = pixels[(y * wide + x) * 4 + lane];
            if (@max(own, middle) - @min(own, middle) >= off) {
                count += 1;
                break;
            }
        }
    };
    return count;
}

pub fn keep(pixels: []const u8, wide: u32, name: []const u8) !void {
    const folder = std.c.getenv("ZIGAME_SMALL_COPIES") orelse return;
    const bytes = try png.encodeRgba(allocator, wide, @intCast(pixels.len / 4 / wide), pixels);
    defer allocator.free(bytes);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = try std.fmt.bufPrint(&path, "{s}/{s}.png", .{ std.mem.span(folder), name }), .data = bytes });
}

/// The surfaces in groups, a test file for each (`small_copies_flat_render_tests.zig` and those
/// beside it): one file of them all took most of a minute, and a pull request that changed the
/// shader they are for left it out, for want of time.
pub const flat = [_]Kind{ .plain, .cut_out, .coated, .scattered, .detailed };
pub const in_metres = [_]Kind{ .in_metres, .scattered_in_metres, .deep_in_metres, .all_of_it };
pub const deep = [_]Kind{ .deep, .worn, .worn_deep, .decal, .decal_lit };

comptime {
    const every = flat ++ in_metres ++ deep;
    for (std.enums.values(Kind)) |kind| {
        if (std.mem.count(Kind, &every, &.{kind}) != 1) @compileError("small copies: " ++ @tagName(kind) ++ " belongs in one group");
    }
}

/// Near by, each of `kinds` is the same with small copies of its textures and without.
pub fn expectSameNearBy(kinds: []const Kind) !void {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try paintAll(&slab);
    var wrong: usize = 0;
    for (kinds) |kind| {
        errdefer std.debug.print("small copies: {t}\n", .{kind});
        try dress(&slab, kind);
        try smallCopies(&slab, true);
        const with = try slab.draw(close(kind));
        defer with.deinit();
        try smallCopies(&slab, false);
        const without = try slab.draw(close(kind));
        defer without.deinit();
        var name: [48]u8 = undefined;
        try keep(with.pixels, size, try std.fmt.bufPrint(&name, "{t}", .{kind}));
        const count = others(with, without);
        std.debug.print("small copies: {t}: {d} pixels another, the picture spreads {d:.1}\n", .{ kind, count, spread(with) });
        // It shows its pictures at all.
        try expect(spread(with) > 8);
        wrong += count;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "small copies: from afar a surface with them is another than without" {
    // The sidecar does what it says.
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try paintAll(&slab);
    try dress(&slab, .plain);
    const afar = seen(.{ 0.5, 24, 1 }, .{ 0, 0, 0 }, 24);
    try smallCopies(&slab, true);
    const with = try slab.draw(afar);
    defer with.deinit();
    try smallCopies(&slab, false);
    const without = try slab.draw(afar);
    defer without.deinit();
    try expect(others(with, without) > 200);
}

test "small copies: where a surface reads them on purpose, no pixel stands out" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try paintAll(&slab);
    try smallCopies(&slab, true);
    const Calm = enum { far, far_in_metres, worn_by_normals, worn_by_normals_scattered };
    var wrong: usize = 0;
    for (std.enums.values(Calm)) |kind| {
        try dress(&slab, if (kind == .far_in_metres) .in_metres else .plain);
        var look = mapped();
        look.metallic = 0;
        look.setBaseColorTexture("assets/calm.png");
        look.setNormalTexture("assets/calm_lean.png");
        look.setMetallicRoughnessTexture("");
        look.setOcclusionTexture("");
        look.setEmissiveTexture("assets/calm.png");
        const camera = switch (kind) {
            // A repeat is some 50 pixels wide, where the maps begin to be laid
            // larger, and the surface fills the picture: its edge would stand out.
            .far, .far_in_metres => blk: {
                look.far_scale = 4;
                look.uv_scale = .{ 28, 28, 0, 0 };
                if (kind == .far_in_metres) look.mapping = .world;
                break :blk if (kind == .far) seen(.{ 0.2, 0.75, 0.75 }, .{ 0, 0, -0.05 }, 0.7) else seen(.{ 1.2, 1.2, 1.2 }, .{ 0.28, 0.28, 0.28 }, 0.45);
            },
            .worn_by_normals, .worn_by_normals_scattered => blk: {
                if (kind == .worn_by_normals_scattered) look.tiling = .scattered;
                var worn = SurfaceWear{ .dirt = 0.5, .edge_wear = 0.5, .patch_size = 1.5 };
                worn.edge_color = .{ 0.3, 0.3, 0.3, 1 };
                try slab.world.setComponent(slab.floor, SurfaceWear, worn);
                look.uv_scale = .{ 2, 2, 0, 0 };
                break :blk close(.plain);
            },
        };
        try slab.wear(look);
        const shot = try slab.draw(camera);
        defer shot.deinit();
        var name: [48]u8 = undefined;
        try keep(shot.pixels, size, try std.fmt.bufPrint(&name, "calm_{t}", .{kind}));
        const count = standOut(shot.pixels, size, 24);
        std.debug.print("small copies: {t}: {d} pixels stand out, the picture spreads {d:.1}\n", .{ kind, count, spread(shot) });
        try expect(spread(shot) > 8);
        wrong += count;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}
