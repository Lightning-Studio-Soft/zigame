//! **Why a cliff can stand in teeth** (docs/RENDERING.md → "Height maps"): the
//! same picture of a straight cliff, crossing the samples at a slant, one
//! sample wide, three samples wide, and three wide with detail finer than a
//! sample on its face. The edge between the lit top and the shaded face is
//! found on every column of the picture and laid against the mean of its
//! neighbours a few samples either way; how far it strays is the teeth, in
//! pixels.
//!
//! The mesh draws the samples it is given: an edge narrower than about two of
//! them, or a face whose heights jump from one sample to the next, can only be
//! drawn as a zig-zag of whole quads. `terrain/landscape_tests.zig` measures
//! the cliff of our own large landscape in samples, and how far it turns from
//! one sample to the next: a cliff that turns from flat to steep inside one
//! sample stands in teeth however wide it is.
const std = @import("std");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const HeightMap = height_map.HeightMap;
const Scale = height_map.Scale;

const width: u32 = 1280;
const height: u32 = 720;
const side: u32 = 257;
/// Metres from black to white; the cliff stands from 10 m to 30 m.
const tall: f32 = 40;
/// The cliff's slant to the samples' rows.
const slant: f32 = 0.42;

const Cliff = struct {
    /// Samples the face takes to rise.
    wide: f32,
    /// Metres the face's heights jump either way from one sample to the next.
    rough: f32 = 0,
};

/// Distance across the cliff, in samples, uphill positive.
fn across(column: u32, row: u32) f32 {
    const x = @as(f32, @floatFromInt(column)) - @as(f32, @floatFromInt(side / 2));
    const z = @as(f32, @floatFromInt(row)) - @as(f32, @floatFromInt(side / 2));
    return -@sin(slant) * x + @cos(slant) * z;
}

fn samplesOf(cliff: Cliff) ![]u16 {
    const out = try allocator.alloc(u16, side * side);
    var random = std.Random.DefaultPrng.init(0xC11F);
    for (0..side) |row| for (0..side) |column| {
        const distance = across(@intCast(column), @intCast(row));
        const rise = std.math.clamp(distance / cliff.wide + 0.5, 0, 1);
        var metres = 10 + 20 * rise * rise * (3 - 2 * rise);
        // Over the face and a sample beyond it: noise as fine as the samples.
        if (@abs(distance) <= cliff.wide / 2 + 1) metres += (random.random().float(f32) * 2 - 1) * cliff.rough;
        out[row * side + column] = @intFromFloat(@round(std.math.clamp(metres / tall, 0, 1) * 65535));
    };
    return out;
}

fn turnedTo(direction: math.Vec) Transform {
    // A light shines along its forward, -Z.
    const from = math.vec3(0, 0, -1);
    const axis = math.normalize3(math.cross3(from, direction));
    return Transform.ident.withRotation(axis, std.math.acos(std.math.clamp(math.dot3(from, direction)[0], -1, 1)));
}

fn pictureOf(device: *headless.HeadlessDevice, cliff: Cliff, name: []const u8) ![]u8 {
    var map = try HeightMap.init(allocator, side, try samplesOf(cliff));
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = side - 1, .height = tall };
    terrain.setHeightmap("cliff.r16");
    terrain.setMaterial("#a0a0a0");
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
    // The sun from the high side, 30 degrees up: the top and the foot lit,
    // the face in its own shade.
    const uphill = math.vec3(-@sin(slant), 0, @cos(slant));
    const toward = math.normalize3(math.vec3(uphill[0] * 0.866, 0.5, uphill[2] * 0.866));
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, turnedTo(-toward));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // From the low side, 120 m over and 100 m out, as the landscape's near
    // picture looks down.
    const eye = [3]f32{ -uphill[0] * 100, 120, -uphill[2] * 100 };
    const forward = math.normalize3(math.vec3(-eye[0], 20 - eye[1], -eye[2]));
    const right = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0)));
    var camera = world_renderer.EntityCamera{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = forward, .up = math.cross3(right, forward), .fov_y = 1.05, .near = 0.1, .far = 2000 };
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    errdefer allocator.free(pixels);
    if (std.c.getenv("ZIGAME_TERRAIN_PNG_DIR")) |folder| {
        const bytes = try png.encodeRgba(allocator, width, height, pixels);
        defer allocator.free(bytes);
        const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
    }
    return pixels;
}

fn luma(pixels: []const u8, column: u32, row: u32) f32 {
    const pixel = support.pixelAt(pixels, width, column, row);
    return 0.299 * @as(f32, @floatFromInt(pixel[0])) + 0.587 * @as(f32, @floatFromInt(pixel[1])) + 0.114 * @as(f32, @floatFromInt(pixel[2]));
}

/// How far, in pixels, the top edge of the shaded face zig-zags: the root mean
/// square over the middle columns of the picture, where the cliff runs across
/// it. On each column the edge is where the light falls
/// past halfway from the lit top to the face, to a fraction of a pixel.
fn teethOf(pixels: []const u8) !f32 {
    const first: u32 = width / 8;
    const last: u32 = width * 7 / 8;
    // The lit ground and the face, from the picture itself.
    var lit: f32 = 0;
    var shade: f32 = 255;
    for (height / 3..height * 2 / 3) |row| for (first..last) |column| {
        const value = luma(pixels, @intCast(column), @intCast(row));
        lit = @max(lit, value);
        shade = @min(shade, value);
    };
    try expect(lit - shade > 40);
    const half = (lit + shade) / 2;
    var places: [width]f32 = undefined;
    var count: usize = 0;
    for (first..last) |column| {
        // The first fall below halfway from the top: the top's edge.
        var row: u32 = height / 3 + 1;
        while (row < height * 2 / 3) : (row += 1) {
            const before = luma(pixels, @intCast(column), row - 1);
            const here = luma(pixels, @intCast(column), row);
            if (before >= half and here < half) {
                places[count] = @as(f32, @floatFromInt(row - 1)) + (before - half) / (before - here);
                count += 1;
                break;
            }
        }
    }
    try expect(count > (last - first) * 9 / 10);
    // How far each place strays from the mean of its neighbours a few samples
    // either way: the zig-zag, without the slow bend shading and perspective
    // give the whole edge.
    var strays: f32 = 0;
    var measured: usize = 0;
    for (reach..count -| reach) |index| {
        var sum: f32 = 0;
        for (places[index - reach .. index + reach + 1]) |place| sum += place;
        const off = places[index] - sum / @as(f32, @floatFromInt(2 * reach + 1));
        strays += off * off;
        measured += 1;
    }
    return @sqrt(strays / @as(f32, @floatFromInt(measured)));
}

/// Columns either side of a place its neighbours are taken from: a few
/// samples' width in the picture.
const reach = 12;

// Measured on the reference GPU: one sample 0.76 px, three 0.51, three with
// detail finer than a sample 1.08. A sampled edge crossing the rows at a slant
// always zig-zags a little, one sample's width of it: a wider cliff halves
// what is left of that, and noise from one sample to the next doubles it.
test "height_cliff: a cliff zig-zags less three samples wide than one, and most with detail finer than a sample" {
    const device = try headless.sharedDevice();
    const narrow = try pictureOf(device, .{ .wide = 1 }, "cliff-1-sample.png");
    defer allocator.free(narrow);
    const wide = try pictureOf(device, .{ .wide = 3 }, "cliff-3-samples.png");
    defer allocator.free(wide);
    const rough = try pictureOf(device, .{ .wide = 3, .rough = 1.5 }, "cliff-3-samples-rough.png");
    defer allocator.free(rough);
    const teeth = [3]f32{ try teethOf(narrow), try teethOf(wide), try teethOf(rough) };
    if (support.printMode()) std.debug.print("\n[cliff] teeth in pixels: one sample {d:.2}, three {d:.2}, three with detail finer than a sample {d:.2}\n", .{ teeth[0], teeth[1], teeth[2] });
    try expect(teeth[1] < 0.75);
    try expect(teeth[0] > 1.25 * teeth[1]);
    try expect(teeth[2] > 1.6 * teeth[1]);
    try expect(teeth[2] > teeth[0]);
}
