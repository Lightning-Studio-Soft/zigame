//! **A volume set into a landscape, drawn** (docs/PROCGEN.md → "A volume set into
//! a height map"). The map is left open where the volume is its ground, and the
//! two are one picture: no sky between them from above, from close by or from
//! kilometres off, dug or not; where nobody dug, the ground looks as it does
//! without the volume; what was dug is rock on the floor, the walls and the roof.
//! A landscape without a volume is drawn by the very buffers it was.
//! `ZIGAME_LAND_PNG_DIR` names a folder that gets the pictures.
const std = @import("std");
const headless = @import("headless.zig");
const held_memory = @import("held_memory.zig");
const land_paint = @import("land_paint_support.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const edits = @import("../procgen/edits.zig");
const planet = @import("../procgen/planet.zig");
const terrain_window = @import("../procgen/terrain_window.zig");
const height_map = @import("../terrain/height_map.zig");
const presets = @import("../environment/presets.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const HeightMap = height_map.HeightMap;
const Camera = world_renderer.EntityCamera;

const width: u32 = 960;
const height: u32 = 540;
const side: u32 = 1025;
const scale = height_map.Scale{ .size = 1024, .height = 60 };
const half = scale.size / 2;
/// The volume's middle on the terrain.
const middle = [2]f32{ 9.3, -14.2 };

const rock_graph =
    \\{"surface": "level", "nodes": [{"name": "level", "kind": "constant", "value": 0}]}
;

/// Hills with a steep ridge across them, some 20 m high.
fn hillsWithRidge() !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    var waves: [side][2]f32 = undefined;
    for (&waves, 0..) |*wave, column| {
        const x = @as(f32, @floatFromInt(column)) - half;
        wave.* = .{ 2.2 * @sin(x * 0.043 + 0.4), 0.35 * @sin(x * 0.31) };
    }
    for (0..side) |row| {
        const z = @as(f32, @floatFromInt(row)) - half;
        const across = [2]f32{ @cos(z * 0.037), @cos(z * 0.27) };
        const crest = middle[0] - 0.15 * (z - middle[1]) - 4 * @sin(z * 0.05);
        for (samples[row * side ..][0..side], &waves, 0..) |*sample, wave, column| {
            const over = @as(f32, @floatFromInt(column)) - half - crest;
            const ridge = if (@abs(over) < 60) 21 * @exp(-(over * over) / 170) else 0;
            sample.* = @round((14 + ridge + wave[0] * across[0] + wave[1] * across[1]) / scale.height * 65535);
        }
    }
    return HeightMap.init(allocator, side, samples);
}

const Dress = enum {
    /// Ground and rock are black and unlit under a white sky: what is white is a
    /// hole.
    black,
    /// Grass alone, and red rock in beds where it was dug.
    plain,
    /// Grass, and stone where it is steep, and the same red rock.
    rows,
};

const Scene = struct {
    tmp: std.testing.TmpDir,
    map: *HeightMap,
    world: World,
    registry: planet.Registry,
    renderer: world_renderer.WorldRenderer,
    land: u32 = 0,
    cave: ?*planet.Instance = null,

    fn init(self: *Scene, dress: Dress, with_volume: bool) !void {
        const device = try headless.sharedDevice();
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .map = undefined, .world = undefined, .registry = undefined, .renderer = undefined };
        errdefer self.tmp.cleanup();
        const io = std.testing.io;
        try self.tmp.dir.createDirPath(io, "assets");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "assets/black.json", .data = "{\"base_color\": [0, 0, 0, 1], \"unlit\": true}" });
        if (dress != .black) {
            var folder = try self.tmp.dir.openDir(io, "assets", .{});
            defer folder.close(io);
            try land_paint.write(allocator, io, folder, .grass, "grass", scale.size / 4);
            try land_paint.write(allocator, io, folder, .stone, "stone", 1);
            try land_paint.write(allocator, io, folder, .rock, "rock", 1);
        }
        const root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root);
        self.map = try allocator.create(HeightMap);
        errdefer allocator.destroy(self.map);
        self.map.* = try hillsWithRidge();
        errdefer self.map.deinit();
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        const sky = try self.world.createNamedEntity("Sky");
        try self.world.setComponent(sky, components.Environment, if (dress == .black) .{ .sky = .color, .sky_color = .{ 1, 1, 1, 1 } } else .{ .sky = .atmosphere });
        const sun = try self.world.createNamedEntity("Sun");
        try self.world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.normalize3(math.vec3(0.55, -0.7, 0.35))) });
        try self.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = dress != .black });
        const land = try self.world.createNamedEntity("Land");
        self.land = land;
        try self.world.setComponent(land, Transform, .{ .position = math.vec3(3, -2, 5) });
        var terrain = components.Terrain{ .size = scale.size, .height = scale.height };
        terrain.setHeightmap("land.r16");
        terrain.setMaterial(if (dress == .black) "assets/black.json" else "assets/grass.json");
        try self.world.setComponent(land, components.Terrain, terrain);
        try self.world.setComponent(land, height_map.Handle, .{ .map = self.map, .id = 1 });
        if (dress == .rows) {
            var set = components.TerrainMaterials{};
            var stone = components.GroundMaterial{ .slope_min = 38, .slope_blend = 8 };
            stone.setMaterial("assets/stone.json");
            _ = set.add(stone);
            try self.world.setComponent(land, components.TerrainMaterials, set);
        }
        self.registry = planet.Registry.init(allocator);
        errdefer self.registry.deinit();
        if (with_volume) try self.setIn(land, if (dress == .black) "assets/black.json" else "assets/rock.json");
        self.renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        self.renderer.setAssetRoot(root);
        self.renderer.chunk_source = &self.registry;
        self.renderer.chunk_stream_on_render = true;
    }

    fn setIn(self: *Scene, land: u32, material: []const u8) !void {
        const cave = try self.world.createNamedEntity("Cave");
        const lift = self.map.heightAt(scale, middle[0], middle[1]).?;
        try self.world.setComponent(cave, Transform, .{ .position = math.vec3(3 + middle[0], -2 + lift, 5 + middle[1]) });
        const at = [2]f32{ middle[0] + half, middle[1] + half };
        const window = try terrain_window.Window.create(allocator, self.map, .{
            .opening = terrain_window.Opening.over(self.map.quads(), at, .{ 64, 64 }).?,
            .corner = .{ -half - middle[0], -half - middle[1] },
            .step = 1,
            .unit = scale.unit(),
            .lift = -lift,
            .height = 60,
            .resolution = 16,
            .cell = 0.5,
        });
        errdefer window.destroy();
        const instance = try self.registry.create(cave, try planet.Graph.parse(allocator, rock_graph), .{ .kind = .volume, .size = .{ 64, 60, 64 }, .max_height = 8, .lod_distance = 1.5, .window = window }, .{}, 1);
        instance.window = window;
        instance.terrain = land;
        instance.setFallbackMaterial(material);
        self.cave = instance;
    }

    fn deinit(self: *Scene) void {
        self.renderer.deinit();
        self.registry.deinit();
        self.world.deinit();
        self.map.deinit();
        allocator.destroy(self.map);
        self.tmp.cleanup();
    }

    /// The terrain's ground at a world point.
    fn groundAt(self: *const Scene, x: f32, z: f32) f32 {
        return self.map.heightAt(scale, x - 3, z - 5).? - 2;
    }

    /// The window's edges in the world: low X, low Z, high X, high Z.
    fn edges(self: *const Scene) [4]f32 {
        const opening = self.cave.?.window.?.opening;
        const x = @as(f32, @floatFromInt(opening.column)) - half + 3;
        const z = @as(f32, @floatFromInt(opening.row)) - half + 5;
        const wide: f32 = @floatFromInt(opening.quads);
        return .{ x, z, x + wide, z + wide };
    }

    /// Balls of air (or of ground) from one point of the world to another.
    fn dig(self: *Scene, op: @FieldType(edits.Edit, "op"), from: [3]f32, to: [3]f32, radius: f32) !void {
        const cave = self.cave.?;
        const base = [3]f32{ 3 + middle[0], -2 + self.map.heightAt(scale, middle[0], middle[1]).?, 5 + middle[1] };
        var away: f32 = 0;
        for (from, to) |start, end| away += (end - start) * (end - start);
        const steps: usize = @max(1, @as(usize, @intFromFloat(@ceil(@sqrt(away) / (radius * 0.4)))));
        for (0..steps + 1) |step| {
            const part = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
            var center: [3]f32 = undefined;
            for (&center, from, to, base) |*axis, start, end, zero| axis.* = start + (end - start) * part - zero;
            _ = try cave.world.edit(.{ .op = op, .center = center, .radius = radius });
        }
    }

    /// A tunnel through the ridge with both its mouths on the grass, and a pit
    /// against the window's edge.
    fn cut(self: *Scene) !void {
        const x = 3 + middle[0];
        const z = 5 + middle[1];
        const floor = @min(self.groundAt(x - 24, z), self.groundAt(x + 24, z)) + 1.6;
        try self.dig(.dig, .{ x - 25, floor, z }, .{ x + 25, floor + 1, z + 4 }, 2.4);
        const edge = self.edges();
        try self.dig(.dig, .{ edge[0] + 2, self.groundAt(edge[0] + 2, z + 14), z + 14 }, .{ edge[0] + 6, self.groundAt(edge[0] + 6, z + 14) - 2, z + 15 }, 2.5);
    }

    fn draw(self: *Scene, camera: Camera, name: []const u8) ![]u8 {
        const device = try headless.sharedDevice();
        const pixels = try headless.renderToPixels(allocator, &self.renderer, device.instance, &self.world, camera.camera(), width, height, 0, null);
        errdefer allocator.free(pixels);
        if (std.c.getenv("ZIGAME_LAND_PNG_DIR")) |folder| {
            const bytes = try png.encodeRgba(allocator, width, height, pixels);
            defer allocator.free(bytes);
            const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
            defer allocator.free(path);
            try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
        }
        return pixels;
    }
};

fn cameraAt(eye: [3]f32, target: [3]f32) Camera {
    const forward = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    const across = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0.001)));
    return .{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = forward, .up = math.cross3(across, forward), .fov_y = 0.9, .near = 0.1, .far = 12000 };
}

/// Pixels of sky with ground over them.
fn holesIn(pixels: []const u8) usize {
    var holes: usize = 0;
    for (0..width) |column| {
        var under = false;
        for (0..height) |row| {
            const sky = pixels[(row * width + column) * 4 + 1] > 40;
            if (!sky) under = true;
            holes += @intFromBool(sky and under);
        }
    }
    return holes;
}

/// Eyes over the ground that was joined: straight over a corner and a side,
/// close over the line along it and across it, and further and further off, at
/// last through a long lens.
fn eyesOver(scene: *const Scene, out: *[12]Camera) []const Camera {
    const edge = scene.edges();
    const mid = [2]f32{ (edge[0] + edge[2]) / 2, (edge[1] + edge[3]) / 2 };
    const looks = [12]struct { from: [2]f32, over: f32, to: [2]f32, lens: f32 = 0.9 }{
        .{ .from = .{ edge[0] + 0.3, edge[1] + 0.2 }, .over = 9, .to = .{ edge[0], edge[1] } },
        .{ .from = .{ edge[2], mid[1] }, .over = 6, .to = .{ edge[2] + 1, mid[1] + 1 } },
        .{ .from = .{ edge[0] - 1.5, mid[1] - 8 }, .over = 1.7, .to = .{ edge[0] + 0.5, mid[1] - 5 } },
        .{ .from = .{ edge[0] + 0.5, edge[3] - 3 }, .over = 1.7, .to = .{ edge[0] - 0.5, edge[3] + 1 } },
        .{ .from = .{ mid[0] - 10, edge[1] + 3 }, .over = 2.5, .to = .{ mid[0] - 8, edge[1] - 0.5 } },
        .{ .from = .{ mid[0], mid[1] }, .over = 75, .to = .{ mid[0], mid[1] } },
        .{ .from = .{ mid[0] + 40, mid[1] + 40 }, .over = 90, .to = .{ mid[0], mid[1] } },
        .{ .from = .{ mid[0] - 20, mid[1] + 10 }, .over = 160, .to = .{ mid[0], mid[1] } },
        .{ .from = .{ mid[0], mid[1] }, .over = 330, .to = .{ mid[0], mid[1] } },
        .{ .from = .{ mid[0] + 300, mid[1] - 200 }, .over = 800, .to = .{ mid[0], mid[1] }, .lens = 0.12 },
        .{ .from = .{ mid[0] - 500, mid[1] - 300 }, .over = 2200, .to = .{ mid[0], mid[1] }, .lens = 0.05 },
        .{ .from = .{ mid[0] + 900, mid[1] + 2000 }, .over = 6000, .to = .{ mid[0], mid[1] }, .lens = 0.02 },
    };
    for (looks, out) |look, *camera| {
        const under = if (@max(@abs(look.from[0]), @abs(look.from[1])) < half - 10) scene.groundAt(look.from[0], look.from[1]) else 0;
        camera.* = cameraAt(
            .{ look.from[0], under + look.over, look.from[1] },
            .{ look.to[0], scene.groundAt(look.to[0], look.to[1]), look.to[1] },
        );
        camera.fov_y = look.lens;
    }
    return out;
}

test "height_window: no sky shows between a landscape and a volume set into it, from any distance, dug or not" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene: Scene = undefined;
    try scene.init(.black, true);
    defer scene.deinit();
    var cameras: [12]Camera = undefined;
    for ([_]bool{ false, true }) |dug| {
        if (dug) try scene.cut();
        for (eyesOver(&scene, &cameras), 0..) |camera, index| {
            var text: [40]u8 = undefined;
            const pixels = try scene.draw(camera, try std.fmt.bufPrint(&text, "window-holes-{d}{s}.png", .{ index, if (dug) "-dug" else "" }));
            defer allocator.free(pixels);
            const holes = holesIn(pixels);
            errdefer std.debug.print("eye {d}, dug {}: {d} of {d} pixels are sky\n", .{ index, dug, holes, width * height });
            try expectEqual(@as(usize, 0), holes);
        }
        try expect(scene.renderer.height_terrains.stats.cuts > 0);
    }
    // What its tiles are cut with is in the list of what the card holds too.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var list: held_memory.List = .init(arena.allocator());
    try held_memory.collect(&list, &scene.renderer, &scene.world, &.{});
    const after = headless.census(device.instance);
    try expectEqual([2]usize{ after.textures - before.textures, after.buffers - before.buffers }, .{ list.textures, list.buffers });
}

/// Eyes on what the volume is the ground of: from the grass before the tunnel's
/// mouth, over the line beside the pit, over the whole of it, and along the ridge.
fn eyesOn(scene: *const Scene) [4]Camera {
    const x = 3 + middle[0];
    const z = 5 + middle[1];
    return .{
        cameraAt(.{ x - 41, scene.groundAt(x - 41, z - 5) + 2.4, z - 5 }, .{ x - 10, scene.groundAt(x - 24, z) + 3, z }),
        cameraAt(.{ x - 38, scene.groundAt(x - 38, z + 8) + 2.2, z + 8 }, .{ x - 28, scene.groundAt(x - 28, z + 15), z + 15 }),
        cameraAt(.{ x - 66, scene.groundAt(x - 66, z - 40) + 42, z - 40 }, .{ x, scene.groundAt(x, z) - 8, z }),
        cameraAt(.{ x - 6, scene.groundAt(x - 6, z - 38) + 2, z - 38 }, .{ x, scene.groundAt(x, z), z }),
    };
}

/// How far two pictures are apart: the mean of a channel's difference, the share of
/// pixels one of whose channels differs by more than 16, and the furthest.
const Apart = struct { mean: f64, share: f64, most: u8 };

fn apart(left: []const u8, right: []const u8) Apart {
    var sum: u64 = 0;
    var off: usize = 0;
    var most: u8 = 0;
    for (0..width * height) |pixel| {
        var worst: u8 = 0;
        for (0..3) |channel| {
            const one = left[pixel * 4 + channel];
            const other = right[pixel * 4 + channel];
            const between = @max(one, other) - @min(one, other);
            sum += between;
            worst = @max(worst, between);
        }
        off += @intFromBool(worst > 16);
        most = @max(most, worst);
    }
    const count: f64 = width * height;
    return .{ .mean = @as(f64, @floatFromInt(sum)) / (3 * count), .share = @as(f64, @floatFromInt(off)) / count, .most = most };
}

test "height_window: ground nobody dug looks as it does without the volume" {
    for ([_]Dress{ .plain, .rows }) |dress| {
        var bare: Scene = undefined;
        try bare.init(dress, false);
        defer bare.deinit();
        var with: Scene = undefined;
        try with.init(dress, true);
        defer with.deinit();
        for (eyesOn(&with), 0..) |camera, index| {
            var text: [48]u8 = undefined;
            const before = try bare.draw(camera, try std.fmt.bufPrint(&text, "window-{t}-{d}-without.png", .{ dress, index }));
            defer allocator.free(before);
            const after = try with.draw(camera, try std.fmt.bufPrint(&text, "window-{t}-{d}-whole.png", .{ dress, index }));
            defer allocator.free(after);
            const off = apart(before, after);
            errdefer std.debug.print("{t} eye {d}: mean {d:.3}, over 16: {d:.4} %, most {d}\n", .{ dress, index, off.mean, off.share * 100, off.most });
            // The finer cells round the map's creases a little, and a skyline is a
            // pixel higher here and there.
            try expect(off.mean < 0.8);
            try expect(off.share < 0.002);
        }
        // A landscape without a volume is drawn by the buffers every tile shares.
        try expectEqual(@as(usize, 0), bare.renderer.height_terrains.stats.cuts);
        try expect(with.renderer.height_terrains.stats.cuts > 0);

        // The volume gone, the map is whole: the same bytes as if it never was.
        const camera = eyesOn(&with)[2];
        with.registry.remove(with.cave.?.entity);
        const before = try bare.draw(camera, "window-again-without.png");
        defer allocator.free(before);
        const after = try with.draw(camera, "window-again-gone.png");
        defer allocator.free(after);
        try reference_picture.expectExact((try headless.sharedDevice()).repeats, before, after);
    }
}

/// The share of pixels that are red rock, and of those that are grass.
fn shares(pixels: []const u8) struct { rock: f64, grass: f64 } {
    var rock: usize = 0;
    var grass: usize = 0;
    for (0..width * height) |pixel| {
        const red: u32 = pixels[pixel * 4];
        const green: u32 = pixels[pixel * 4 + 1];
        const blue: u32 = pixels[pixel * 4 + 2];
        rock += @intFromBool(red * 4 > green * 5 and red * 4 > blue * 5);
        grass += @intFromBool(green * 8 > red * 9 and green * 4 > blue * 5);
    }
    const count: f64 = width * height;
    return .{ .rock = @as(f64, @floatFromInt(rock)) / count, .grass = @as(f64, @floatFromInt(grass)) / count };
}

test "height_window: what was dug is the volume's rock, on the floor, the walls and the roof, and what was not is not" {
    for ([_]Dress{ .plain, .rows }) |dress| {
        var scene: Scene = undefined;
        try scene.init(dress, true);
        defer scene.deinit();
        try scene.cut();
        const x = 3 + middle[0];
        const z = 5 + middle[1];
        const floor = @min(scene.groundAt(x - 24, z), scene.groundAt(x + 24, z)) + 1.6;
        // In the middle of the tunnel: along it, at its floor and at its roof.
        const eye = [3]f32{ x - 6, floor + 0.7, z + 1.5 };
        for ([_][3]f32{ .{ x + 20, floor + 0.7, z + 3.5 }, .{ x - 3, floor - 2, z + 1.8 }, .{ x - 3, floor + 4, z + 1.8 } }, [_][]const u8{ "along", "floor", "roof" }) |target, name| {
            var text: [48]u8 = undefined;
            const pixels = try scene.draw(cameraAt(eye, target), try std.fmt.bufPrint(&text, "window-{t}-in-{s}.png", .{ dress, name }));
            defer allocator.free(pixels);
            const seen = shares(pixels);
            errdefer std.debug.print("{t}, {s}: rock {d:.3}, grass {d:.3}\n", .{ dress, name, seen.rock, seen.grass });
            try expect(seen.rock > 0.95);
            try expect(seen.grass < 0.002);
        }
        // From outside: red at the mouth and in the pit alone.
        for (eyesOn(&scene), [_][2]f64{ .{ 0.01, 0.06 }, .{ 0.03, 0.16 }, .{ 0.004, 0.03 }, .{ 0, 0.001 } }, 0..) |camera, within, index| {
            var text: [48]u8 = undefined;
            const pixels = try scene.draw(camera, try std.fmt.bufPrint(&text, "window-{t}-{d}-dug.png", .{ dress, index }));
            defer allocator.free(pixels);
            const seen = shares(pixels);
            errdefer std.debug.print("{t} eye {d}: rock {d:.4}, grass {d:.3}\n", .{ dress, index, seen.rock, seen.grass });
            try expect(seen.rock >= within[0] and seen.rock <= within[1]);
        }
    }
}

test "height_window: what wears a landscape wears the ground of a volume set into it as well, and not its rock" {
    var bare: Scene = undefined;
    try bare.init(.plain, false);
    defer bare.deinit();
    var with: Scene = undefined;
    try with.init(.plain, true);
    defer with.deinit();
    const eyes = eyesOn(&with);
    const clean = try bare.draw(eyes[1], "window-worn-clean.png");
    defer allocator.free(clean);
    for ([_]*Scene{ &bare, &with }) |scene| try scene.world.setComponent(scene.land, components.SurfaceWear, .{ .snow = 0.9 });
    for (eyes[1..3], 1..) |camera, index| {
        var text: [48]u8 = undefined;
        const before = try bare.draw(camera, try std.fmt.bufPrint(&text, "window-worn-{d}-without.png", .{index}));
        defer allocator.free(before);
        const after = try with.draw(camera, try std.fmt.bufPrint(&text, "window-worn-{d}-whole.png", .{index}));
        defer allocator.free(after);
        const off = apart(before, after);
        errdefer std.debug.print("eye {d}: mean {d:.3}, over 16: {d:.4} %, most {d}\n", .{ index, off.mean, off.share * 100, off.most });
        try expect(off.mean < 0.8);
        try expect(off.share < 0.002);
        if (index == 1) try expect(apart(clean, before).mean > 10);
    }

    try with.cut();
    const x = 3 + middle[0];
    const z = 5 + middle[1];
    const floor = @min(with.groundAt(x - 24, z), with.groundAt(x + 24, z)) + 1.6;
    const inside = try with.draw(cameraAt(.{ x - 6, floor + 0.7, z + 1.5 }, .{ x - 3, floor - 2, z + 1.8 }), "window-worn-floor.png");
    defer allocator.free(inside);
    const seen = shares(inside);
    errdefer std.debug.print("the floor: rock {d:.3}\n", .{seen.rock});
    try expect(seen.rock > 0.95);
    var rocks: usize = 0;
    for (with.renderer.draws.items) |draw| if (draw.ground != null) {
        rocks += 1;
        try expect(draw.surface.eql(.empty));
    };
    try expect(rocks > 0);
}

/// Tufts of grass near the eye, and young firs.
fn plant(scene: *Scene) !void {
    var growth = components.TerrainScatter{};
    var tufts = components.ScatterRule{ .density = 1.5, .scale = .{ 0.1, 0.45, 0.1, 0 }, .scale_jitter = 0.4, .slope_max = 40, .draw_distance = 45, .cast_shadows = false };
    tufts.setMaterial("#6f9a3c");
    _ = growth.add(tufts);
    var firs = components.ScatterRule{ .density = 0.04, .scale = .{ 0.9, 2.6, 0.9, 0 }, .slope_max = 40, .draw_distance = 120, .seed = 3 };
    firs.setMaterial("#2f5a2c");
    _ = growth.add(firs);
    try scene.world.setComponent(scene.land, components.TerrainScatter, growth);
}

test "height_window: what grew where it was dug is gone, and the rest stands as it did" {
    var bare: Scene = undefined;
    try bare.init(.rows, false);
    defer bare.deinit();
    try plant(&bare);
    var with: Scene = undefined;
    try with.init(.rows, true);
    defer with.deinit();
    try plant(&with);

    const camera = eyesOn(&with)[1];
    const before = try bare.draw(camera, "window-growth-without.png");
    allocator.free(before);
    const all = bare.renderer.height_scatter.drawn;
    try expect(all > 1000);
    // A volume nobody dug in grows what the map does.
    allocator.free(try with.draw(camera, "window-growth-whole.png"));
    try expectEqual(all, with.renderer.height_scatter.drawn);

    // Dug: gone from there, in a picture that was there before as in a new one.
    try with.cut();
    const dug = try with.draw(camera, "window-growth-dug.png");
    defer allocator.free(dug);
    const left = with.renderer.height_scatter.drawn;
    try expect(left < all - 20 and left > all * 9 / 10);
    var fresh = world_renderer.WorldRenderer.init(allocator, with.renderer.device, with.renderer.queue);
    defer fresh.deinit();
    const root = try with.tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    fresh.setAssetRoot(root);
    fresh.chunk_source = &with.registry;
    fresh.chunk_stream_on_render = true;
    const device = try headless.sharedDevice();
    const anew = try headless.renderToPixels(allocator, &fresh, device.instance, &with.world, camera.camera(), width, height, 0, null);
    defer allocator.free(anew);
    try expectEqual(left, fresh.height_scatter.drawn);
    try reference_picture.expectExact(device.repeats, anew, dug);

    // The digging taken back, and the volume with it: all of it again.
    _ = try with.cave.?.world.truncateEdits(0);
    allocator.free(try with.draw(camera, "window-growth-back.png"));
    try expectEqual(all, with.renderer.height_scatter.drawn);
    try with.cut();
    allocator.free(try with.draw(camera, "window-growth-dug.png"));
    try expectEqual(left, with.renderer.height_scatter.drawn);
    with.registry.remove(with.cave.?.entity);
    allocator.free(try with.draw(camera, "window-growth-gone.png"));
    try expectEqual(all, with.renderer.height_scatter.drawn);
}
