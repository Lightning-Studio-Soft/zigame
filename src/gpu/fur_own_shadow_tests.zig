//! What a coat takes from the shadow maps (docs/RENDERING.md → "Fur"): the shadow of what lies outside it, and none of its own.
const std = @import("std");
const headless = @import("headless.zig");
const renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Quality = @import("../components/fur.zig").Quality;
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const testing = std.testing;
const allocator = testing.allocator;

const width = 320;
const height = 240;
const radius = 0.4;
const hair = 0.075;
/// Steep, and from the side the camera stands on.
const to_sun = [3]f32{ 0.3595, 0.7949, 0.4888 };

const Light = enum { soft_sun, hard_sun, spot, point };

/// How many maps a sun has, and how many metres they reach.
const Map = struct { cascades: u32 = 3, far: f32 = 3 };

/// A pale coat on a ball that fills the picture, and one light.
const Scene = struct {
    world: World,
    painter: renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    light: Entity,
    ball: Entity,
    /// What the ball is made of. The engine's own has its corners 8 cm apart here.
    mesh: []const u8,
    /// What a thing on it is made of.
    thing: []const u8,
    /// How far to the right the camera stands, and how far off, in metres.
    aside: f32,
    off: f32,
    /// How much darker the darkest 8 x 8 pixels were in the last `shadowOf`.
    darkest: f32 = 0,
    /// The way from the ball to the light.
    to_light: math.Vec,

    fn init(self: *Scene) !void {
        const device = try headless.sharedDevice();
        self.device = device;
        self.mesh = "sphere";
        self.thing = "cube";
        self.aside = 0;
        self.off = 1.02;
        self.to_light = math.vec3(to_sun[0], to_sun[1], to_sun[2]);
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        self.light = try self.world.createEntity();
        self.ball = try self.world.createEntity();
        try self.world.setComponent(self.ball, components.Transform, .{ .position = math.vec3(0, 1, 0), .scale = @as(math.Vec, @splat(2 * radius)) });
        try self.casts(self.ball, true);
        try self.world.setComponent(self.ball, components.Fur, .{ .length = hair, .density = 640, .root_tint = math.vec3(0.32, 0.17, 0.08), .tip_tint = math.vec3(0.85, 0.62, 0.38) });
        self.painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    }

    fn deinit(self: *Scene) void {
        self.painter.deinit();
        self.world.deinit();
    }

    fn shine(self: *Scene, light: Light, map: Map) !void {
        const from = self.to_light;
        try self.world.setComponent(self.light, components.Transform, .{
            .position = math.vec3(0, 1, 0) + from * @as(math.Vec, @splat(1.8)),
            .rotation = @import("../environment/presets.zig").rotationToward(-from),
        });
        try self.world.setComponent(self.light, components.LightComponent, switch (light) {
            .soft_sun, .hard_sun => .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true, .shadow_cascades = map.cascades, .shadow_distance = map.far, .shadow_softness = if (light == .soft_sun) 1 else 0 },
            .spot => .{ .kind = .spot, .intensity = 12, .range = 6, .cast_shadows = true },
            .point => .{ .kind = .point, .intensity = 12, .range = 6, .cast_shadows = true },
        });
    }

    fn casts(self: *Scene, entity: Entity, does: bool) !void {
        var mesh: components.MeshRenderer = .{ .cast_shadows = does };
        mesh.setMesh(if (entity == self.ball) self.mesh else self.thing);
        mesh.setMaterial("#b08868");
        try self.world.setComponent(entity, components.MeshRenderer, mesh);
    }

    fn draw(self: *Scene) ![]u8 {
        var camera = renderer.EntityCamera.lookingAt(math.vec3(self.aside, 1, self.off), math.vec3(self.aside, 1, 0));
        // From further off through a longer lens.
        if (self.off > 1.02) camera.fov_y = 1.14 / self.off;
        return headless.renderToPixels(allocator, &self.painter, self.device.instance, &self.world, camera.camera(), width, height, 0, null);
    }

    /// How much darker the middle of the coat is where `entity` throws a shadow: over all of it, in steps of 255.
    fn shadowOf(self: *Scene, entity: Entity) !f32 {
        try self.casts(entity, true);
        const with = try self.draw();
        defer allocator.free(with);
        try self.casts(entity, false);
        const without = try self.draw();
        defer allocator.free(without);
        var sum: f32 = 0;
        var count: f32 = 0;
        var patches: [height / 8][width / 8]f32 = @splat(@splat(0));
        for (0..height) |y| for (0..width) |x| {
            const dx = @as(f32, @floatFromInt(x)) - width / 2;
            const dy = @as(f32, @floatFromInt(y)) - height / 2;
            if (dx * dx + dy * dy > (0.38 * height) * (0.38 * height)) continue;
            for (0..3) |channel| {
                const at = 4 * (y * width + x) + channel;
                const darker = @as(f32, @floatFromInt(without[at])) - @as(f32, @floatFromInt(with[at]));
                sum += darker;
                patches[y / 8][x / 8] += darker / (3 * 8 * 8);
            }
            count += 3;
        };
        self.darkest = 0;
        for (patches) |row| for (row) |patch| {
            self.darkest = @max(self.darkest, patch);
        };
        return sum / count;
    }

    /// How much darker the coat is where `entity` throws a shadow, in a patch 4 cm wide and 8 cm high that is `right` metres from the middle
    /// of the picture, at the height where `out` in the tests meets the coat: 10 cm above it.
    fn behind(self: *Scene, entity: Entity, right: f32) !f32 {
        try self.casts(entity, true);
        const with = try self.draw();
        defer allocator.free(with);
        try self.casts(entity, false);
        const without = try self.draw();
        defer allocator.free(without);
        // A pixel is 3 mm there.
        const from: usize = @intFromFloat(width / 2 + right / 0.003 - 6.5);
        var sum: f32 = 0;
        for (height / 2 - 45..height / 2 - 19) |y| for (from..from + 13) |x| {
            const at = 4 * (y * width + x) + 1;
            sum += (@as(f32, @floatFromInt(without[at])) - @as(f32, @floatFromInt(with[at]))) / (26 * 13);
        };
        return sum;
    }

    fn changed(before: []const u8, after: []const u8, pixel: usize, steps: u8) bool {
        const a = before[4 * pixel + 1];
        const b = after[4 * pixel + 1];
        return @max(a, b) - @min(a, b) > steps;
    }

    /// How many single dots there are in the shadow of `entity` that come from the lowest bits of its depth in the sun's map. A tenth of a
    /// millimetre nearer to the sun it throws the same shadow, with other bits: what changes by a lot between the two, deep in the shadow, is one.
    fn dotsIn(self: *Scene, entity: Entity) !usize {
        const wide = 960;
        const tall = 720;
        const stands = self.world.getComponent(entity, components.Transform).?.*;
        // The last one has no shadow.
        var pictures: [5][]u8 = undefined;
        for (&pictures, 0..) |*picture, turn| {
            var moved = stands;
            moved.position += self.to_light * @as(math.Vec, @splat(0.0001 * @as(f32, @floatFromInt(turn % 4))));
            try self.world.setComponent(entity, components.Transform, moved);
            try self.casts(entity, turn < 4);
            const camera = renderer.EntityCamera.lookingAt(math.vec3(0, 1, 1.02), math.vec3(0, 1, 0));
            picture.* = try headless.renderToPixels(allocator, &self.painter, self.device.instance, &self.world, camera.camera(), wide, tall, 0, null);
        }
        defer for (pictures) |picture| allocator.free(picture);
        try self.world.setComponent(entity, components.Transform, stands);
        var dots: usize = 0;
        const reach = 2;
        const across = 2 * reach + 1;
        for (pictures[0..3], pictures[1..4]) |before, after| for (reach..tall - reach) |y| for (reach..wide - reach) |x| {
            if (!changed(before, after, y * wide + x, 20)) continue;
            var dark: usize = 0;
            for (0..across * across) |step| {
                const near = 4 * ((y - reach + step / across) * wide + x - reach + step % across) + 1;
                if (@max(before[near], after[near]) +| 20 < pictures[4][near]) dark += 1;
            }
            if (dark >= 20) dots += 1;
        };
        return dots;
    }
};

test "Fur throws no dark blotches on itself, however fine the shadow map is" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    var good = true;
    for ([_]Quality{ .low, .medium, .high, .full }) |quality| {
        scene.world.getComponentMut(scene.ball, components.Fur).?.quality = quality;
        for ([_]Light{ .soft_sun, .hard_sun, .spot, .point }) |light| for ([_]Map{ .{}, .{ .far = 10 }, .{ .cascades = 1, .far = 40 }, .{ .cascades = 1, .far = 2000 } }) |map| {
            if (light != .soft_sun and map.far != 3) continue;
            try scene.shine(light, map);
            const own = try scene.shadowOf(scene.ball);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur own shadow, {t}, {t}, {d} x {d} m: {d:.2}\n", .{ quality, light, map.cascades, map.far, own });
            if (@abs(own) < 1) continue;
            std.debug.print("{t} coat, {t}, {d} maps over {d} m: its own shadow makes it {d:.1} darker\n", .{ quality, light, map.cascades, map.far, own });
            good = false;
        };
    }
    try testing.expect(good);
}

test "Fur has the shadow of a bar that lies five or ten centimetres before it" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.world.getComponentMut(scene.ball, components.Fur).?.quality = .low;
    const bar = try scene.world.createEntity();
    // The mark falls a little above the middle of the picture.
    const out = math.normalize3(math.vec3(0, 0.25, 1));
    const from = math.vec3(to_sun[0], to_sun[1], to_sun[2]);
    var good = true;
    for ([_]f32{ 0.05, 0.10 }) |gap| {
        const way = (gap + 0.015) / math.dot3(out, from)[0];
        const place = math.vec3(0, 1, 0) + out * @as(math.Vec, @splat(radius + hair)) + from * @as(math.Vec, @splat(way));
        try scene.world.setComponent(bar, components.Transform, .{ .position = place, .scale = math.vec3(1.4, 0.03, 0.03) });
        // The mark is weaker in the coarse map, where a texel is wider than the bar.
        for ([_]Light{ .soft_sun, .hard_sun, .spot, .point, .soft_sun }, [_]Map{ .{}, .{}, .{}, .{}, .{ .cascades = 1, .far = 40 } }, [_]f32{ 8, 8, 8, 8, 3 }) |light, map, least| {
            try scene.shine(light, map);
            const mark = try scene.shadowOf(bar);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur mark of a bar {d:.2} m out, {t}, {d} x {d} m: {d:.2}\n", .{ gap, light, map.cascades, map.far, mark });
            if (mark > least) continue;
            std.debug.print("a bar {d} m before the coat, {t}, {d} maps over {d} m: its shadow makes it only {d:.1} darker\n", .{ gap, light, map.cascades, map.far, mark });
            good = false;
        }
    }
    try testing.expect(good);
}

/// The ball with its corners 2 cm apart, as a finer model's are: there the shells follow the hair, and what is uneven in it is in the length map.
fn writeFineBall(folder: *testing.TmpDir, name: []const u8) !void {
    return writeBall(folder, name, 128, 72);
}

fn writeBall(folder: *testing.TmpDir, name: []const u8, round: u32, down: u32) !void {
    const glb_writer = @import("../assets/glb_writer.zig");
    var ball = try @import("../scene/mesh/sphere.zig").sphere(allocator, 0.5, round, down);
    defer ball.deinit();
    const positions = try allocator.alloc([3]f32, ball.vertices.len);
    defer allocator.free(positions);
    const normals = try allocator.alloc([3]f32, ball.vertices.len);
    defer allocator.free(normals);
    const uvs = try allocator.alloc([2]f32, ball.vertices.len);
    defer allocator.free(uvs);
    for (ball.vertices, positions, normals, uvs) |vertex, *position, *normal, *uv| {
        position.* = .{ vertex.px, vertex.py, vertex.pz };
        normal.* = .{ vertex.nx, vertex.ny, vertex.nz };
        uv.* = .{ vertex.u, vertex.v };
    }
    const file = try glb_writer.encode(allocator, &.{
        .nodes = &.{.{ .name = "Ball", .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{ .name = "Ball", .primitives = &.{.{ .positions = positions, .normals = normals, .uvs = uvs, .indices = ball.indices }} }},
    });
    defer allocator.free(file);
    try folder.dir.writeFile(testing.io, .{ .sub_path = name, .data = file });
}

/// A length map of `cells` x `cells` places, each at random 0.3, 0.45, 0.7 or 1 of the length, drawn smoothly to `side` x `side`. All lie as `red` and `green` say.
fn unevenMap(comptime side: comptime_int, comptime cells: comptime_int, red: u8, green: u8) [side * side][4]u8 {
    var random = std.Random.DefaultPrng.init(3);
    var lengths: [cells][cells]f32 = undefined;
    for (&lengths) |*row| for (row) |*cell| {
        cell.* = ([4]f32{ 0.3, 0.45, 0.7, 1 })[random.random().uintLessThan(usize, 4)];
    };
    const smooth = struct {
        fn at(place: f32) struct { usize, usize, f32 } {
            const low = @floor(place);
            const share = place - low;
            const last: f32 = cells - 1;
            return .{ @intFromFloat(std.math.clamp(low, 0, last)), @intFromFloat(std.math.clamp(low + 1, 0, last)), share * share * (3 - 2 * share) };
        }
    }.at;
    var pixels: [side * side][4]u8 = undefined;
    for (0..side) |y| for (0..side) |x| {
        const left, const right, const across = smooth((@as(f32, @floatFromInt(x)) + 0.5) * cells / side - 0.5);
        const top, const bottom, const down = smooth((@as(f32, @floatFromInt(y)) + 0.5) * cells / side - 0.5);
        const above = std.math.lerp(lengths[top][left], lengths[top][right], across);
        const below = std.math.lerp(lengths[bottom][left], lengths[bottom][right], across);
        pixels[y * side + x] = .{ red, green, 128, @intFromFloat(@round(255 * std.math.lerp(above, below, down))) };
    };
    return pixels;
}

test "Fur has the shadow of what lies on it, and next to none of its own, however the hair lies" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    // Combed flat to one side, soaked, and with hair that is longer in some places than in others.
    const combed: [64][4]u8 = @splat(.{ 128, 0, 128, 255 });
    const wet: [64][4]u8 = @splat(.{ 255, 0, 0, 255 });
    const uneven = unevenMap(128, 16, 128, 128);
    const uneven_combed = unevenMap(128, 16, 128, 0);
    // Long hair beside short within 2 to 4 cm: there the shell of another triangle stands in the way of the light.
    const quick = unevenMap(256, 64, 128, 128);
    const quick_combed = unevenMap(256, 64, 128, 0);
    for ([_][]const u8{ "assets/combed.png", "assets/wet.png", "assets/uneven.png", "assets/uneven_combed.png", "assets/quick.png", "assets/quick_combed.png" }, [_][]const [4]u8{ &combed, &wet, &uneven, &uneven_combed, &quick, &quick_combed }) |name, pixels| {
        const side: u32 = std.math.sqrt(pixels.len);
        const file = try @import("../image/png.zig").encodeRgba(allocator, side, side, std.mem.sliceAsBytes(pixels));
        defer allocator.free(file);
        try folder.dir.writeFile(testing.io, .{ .sub_path = name, .data = file });
    }
    const fine = "assets/ball.glb";
    try writeFineBall(&folder, fine);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.painter.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
    const thing = try scene.world.createEntity();
    const out = math.normalize3(math.vec3(0, 0.25, 1));
    // The second sun has the one map a scene begins with: its texel is as wide as a thin thing, and it stands off by two of them.
    const lights = [_]Light{ .hard_sun, .hard_sun, .spot, .point };
    const maps = [lights.len]Map{ .{}, .{ .cascades = 1, .far = 40 }, .{}, .{} };
    // How high the hair rises, as a share of its length, and how much darker a thing 4 cm thick and one of 1.5 cm must make the coat
    // under each light. Under the lamps the uneven coats need less than the rest: their light comes in at a slant, so the coat has less of it
    // (`turned` in `fur_light.wgsl`), with the thing and without. A place straight above the skin, by the hair's length, is over such a thing: on combed and wet hair its shadow is lost.
    // How dark an uneven coat may make itself. Under a lamp that is less than its long hair darkens the tips of the short.
    // `slit` is how much darker its darkest 8 x 8 pixels may be under a sun.
    const slit = 8;
    const Coat = struct { name: []const u8, mesh: []const u8 = "sphere", shape: []const u8 = "", state: []const u8 = "", rises: f32, own: [lights.len]f32 = @splat(1), least: [lights.len][2]f32 };
    var good = true;
    for ([_]Coat{
        .{ .name = "upright", .rises = 1, .least = .{ .{ 17, 10.5 }, .{ 4.1, 0.5 }, .{ 24.5, 14.7 }, .{ 24, 14.7 } } },
        .{ .name = "combed", .shape = "assets/combed.png", .rises = 0.35, .least = .{ .{ 8.9, 4.1 }, .{ 0.2, 0 }, .{ 13, 5 }, .{ 13, 3.2 } } },
        .{ .name = "wet", .state = "assets/wet.png", .rises = 0.25, .least = .{ .{ 7.9, 4.6 }, .{ 1.5, 0 }, .{ 9.6, 5.6 }, .{ 9, 5 } } },
        // Under the spot this one measures 1.86. A form that stayed under 1.5 took true shadow away: a hand on short hair darkened it by 0.14, not 6.
        .{ .name = "uneven", .shape = "assets/uneven.png", .rises = 1, .own = .{ 1, 1, 2.2, 1.5 }, .least = .{ .{ 17.4, 11 }, .{ 3.7, 0.9 }, .{ 15.1, 11.6 }, .{ 15.5, 11.9 } } },
        .{ .name = "uneven combed", .shape = "assets/uneven_combed.png", .rises = 0.35, .least = .{ .{ 11.5, 6.7 }, .{ 1.9, 0 }, .{ 15.7, 8.7 }, .{ 15.7, 7.6 } } },
        .{ .name = "uneven, fine mesh", .mesh = fine, .shape = "assets/uneven.png", .rises = 1, .own = .{ 1, 1, 3.3, 1.8 }, .least = .{ .{ 17.4, 11 }, .{ 3.5, 0.85 }, .{ 16.7, 12.9 }, .{ 17.2, 13.3 } } },
        .{ .name = "uneven combed, fine mesh", .mesh = fine, .shape = "assets/uneven_combed.png", .rises = 0.35, .own = .{ 1, 1, 1.2, 1 }, .least = .{ .{ 11, 6.2 }, .{ 1.5, 0 }, .{ 15.6, 7.8 }, .{ 15.5, 6.7 } } },
        .{ .name = "quickly uneven, fine mesh", .mesh = fine, .shape = "assets/quick.png", .rises = 1, .own = .{ 1, 1, 4.4, 1.4 }, .least = .{ .{ 17.8, 11 }, .{ 3.6, 0.85 }, .{ 14.7, 11.2 }, .{ 15.3, 11.6 } } },
        .{ .name = "quickly uneven combed, fine mesh", .mesh = fine, .shape = "assets/quick_combed.png", .rises = 0.35, .least = .{ .{ 11, 6.3 }, .{ 1.3, 0 }, .{ 16, 7.8 }, .{ 15.8, 6 } } },
    }) |coat| {
        const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
        @memcpy(fur.shape_map[0..coat.shape.len], coat.shape);
        fur.shape_map_len = @intCast(coat.shape.len);
        @memcpy(fur.state_map[0..coat.state.len], coat.state);
        fur.state_map_len = @intCast(coat.state.len);
        scene.mesh = coat.mesh;
        for (lights, maps, coat.own, coat.least) |light, map, most, least| {
            try scene.shine(light, map);
            const own = try scene.shadowOf(scene.ball);
            const darkest = scene.darkest;
            try scene.casts(scene.ball, true);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur own shadow, {s}, {t} {d} m: {d:.2}, its darkest patch {d:.1}\n", .{ coat.name, light, map.far, own, darkest });
            // A slit of a few pixels says nothing in the mean over all the coat, and a player sees it. A lamp leaves some.
            if (light == .hard_sun and darkest >= slit) {
                std.debug.print("{s} coat, {t}, a map of {d} m: a place in it is {d:.1} darker by its own shadow\n", .{ coat.name, light, map.far, darkest });
                good = false;
            }
            if (@abs(own) >= most) {
                std.debug.print("{s} coat, {t}, a map of {d} m: its own shadow makes it {d:.1} darker\n", .{ coat.name, light, map.far, own });
                good = false;
            }
            for ([_]f32{ 0.04, 0.015 }, least) |thick, wanted| {
                try scene.world.setComponent(thing, components.Transform, .{
                    .position = math.vec3(0, 1, 0) + out * @as(math.Vec, @splat(radius + hair * coat.rises + thick / 2)),
                    .rotation = math.quatFromAxisAngle(math.vec3_right, -std.math.atan2(@as(f32, 0.25), @as(f32, 1))),
                    .scale = math.vec3(0.22, 0.05, thick),
                });
                const mark = try scene.shadowOf(thing);
                if (@import("render_test_support.zig").printMode()) std.debug.print("Fur mark of a thing on it, {s}, {t} {d} m, {d} m thick: {d:.2}\n", .{ coat.name, light, map.far, thick, mark });
                if (mark >= wanted) continue;
                std.debug.print("a thing {d} m thick on a {s} coat, {t}, a map of {d} m: its shadow makes it only {d:.1} darker, not {d:.1}\n", .{ thick, coat.name, light, map.far, mark, wanted });
                good = false;
            }
        }
    }
    try testing.expect(good);
}

test "Fur cut short beside long hair has the shadow of a hand on it and of a head over it, and none of the long hair" {
    const surface = @import("../fur/surface.zig");
    const stroke = @import("../fur/stroke.zig");
    const edits = @import("../fur/edits.zig");
    const png = @import("../image/png.zig");
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.painter.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
    const middle = math.vec3(0, 1, 0);
    const out = math.normalize3(math.vec3(0, 0.25, 1));
    const short = 0.02;
    {
        var library = @import("../animation/library.zig").Library.init(allocator);
        defer library.deinit();
        var cache: surface.Cache = .{};
        defer cache.deinit(allocator);
        const animal = try cache.get(allocator, &scene.world, &library, scene.ball, 0);
        const hit = animal.raycast(surface.Ray.init(middle + out, -out), 4) orelse return error.NoContact;
        _ = try stroke.apply(&scene.world, scene.ball, animal, hit, .{ .tool = .cut, .radius = 0.11, .guard = short, .fade = 0.03 });
        const patch = scene.world.fur_edits.by_entity.getPtr(scene.ball).?;
        const pixels = try allocator.alloc(edits.Pixel, @as(usize, patch.width) * patch.height);
        defer allocator.free(pixels);
        @memset(pixels, @import("../fur/maps.zig").defaults[0]);
        // A cut changes the lengths only.
        patch.apply(.{ pixels, pixels, pixels });
        for ([_][]const u8{ "assets/upright.png", "assets/combed.png" }, [_]u8{ 128, 0 }) |name, green| {
            for (pixels) |*pixel| pixel[1] = green;
            const file = try png.encodeRgba(allocator, patch.width, patch.height, std.mem.sliceAsBytes(pixels));
            defer allocator.free(file);
            try folder.dir.writeFile(testing.io, .{ .sub_path = name, .data = file });
        }
        scene.world.fur_edits.remove(allocator, scene.ball);
    }
    const thing = try scene.world.createEntity();
    const steep = scene.to_light;
    // Twenty degrees over the skin of the patch. Whoever takes the longest hair on that way for hair that stands right here loses the hand.
    const low = out * @as(math.Vec, @splat(@sin(std.math.degreesToRadians(20)))) + math.vec3(@cos(std.math.degreesToRadians(20)), 0, 0);
    const lights = [_]Light{ .hard_sun, .hard_sun, .spot, .point };
    const names = [lights.len][]const u8{ "a steep sun", "a low sun", "a spot", "a point" };
    // How high the short hair rises, as a share of its length, and how much darker a hand on it and a head 15 cm over it must make the
    // coat under each light: at least four fifths of what they do where every hair asks from its own place.
    const Coat = struct { name: []const u8, rises: f32, least: [lights.len][2]f32 };
    var good = true;
    for ([_]Coat{
        .{ .name = "assets/upright.png", .rises = 1, .least = .{ .{ 4.1, 13.4 }, .{ 2.4, 11.4 }, .{ 5.1, 21.7 }, .{ 5.2, 22.9 } } },
        .{ .name = "assets/combed.png", .rises = 0.35, .least = .{ .{ 3.1, 13.5 }, .{ 2.3, 12.1 }, .{ 4.3, 22.2 }, .{ 4.1, 22.8 } } },
    }) |coat| {
        const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
        @memcpy(fur.shape_map[0..coat.name.len], coat.name);
        fur.shape_map_len = @intCast(coat.name.len);
        const place = middle + out * @as(math.Vec, @splat(radius + short * coat.rises));
        for (lights, names, [lights.len]math.Vec{ steep, low, steep, steep }, coat.least) |light, called, from, least| {
            scene.to_light = from;
            try scene.shine(light, .{});
            try scene.world.setComponent(thing, components.Transform, .{ .position = math.vec3(0, 9, 0), .scale = math.vec3(0.01, 0.01, 0.01) });
            const own = try scene.shadowOf(scene.ball);
            try scene.casts(scene.ball, true);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur own shadow, cut short, {s}, {s}: {d:.2}\n", .{ coat.name, called, own });
            if (@abs(own) >= 1.3) {
                std.debug.print("{s}, {s}: its own shadow makes it {d:.1} darker\n", .{ coat.name, called, own });
                good = false;
            }
            const to_light = if (light == .hard_sun) from else math.normalize3(middle + from * @as(math.Vec, @splat(1.8)) - place);
            for ([_][]const u8{ "hand", "head" }, [_]math.Vec{ math.vec3(0.1, 0.07, 0.03), math.vec3(0.1, 0.1, 0.1) }, [_]math.Vec{ out * @as(math.Vec, @splat(0.015)), to_light * @as(math.Vec, @splat(0.2)) }, least) |what, size, away, wanted| {
                try scene.world.setComponent(thing, components.Transform, .{
                    .position = place + away,
                    .rotation = math.quatFromAxisAngle(math.vec3_right, -std.math.atan2(@as(f32, 0.25), @as(f32, 1))),
                    .scale = size,
                });
                const mark = try scene.shadowOf(thing);
                if (@import("render_test_support.zig").printMode()) std.debug.print("Fur mark of a {s} on short hair, {s}, {s}: {d:.2}\n", .{ what, coat.name, called, mark });
                if (mark >= wanted) continue;
                std.debug.print("a {s} on short hair, {s}, {s}: its shadow makes it only {d:.1} darker, not {d:.1}\n", .{ what, coat.name, called, mark, wanted });
                good = false;
            }
        }
    }
    try testing.expect(good);
}

test "Fur that is cut stroke by stroke looks as if its map had been so from the start" {
    const surface = @import("../fur/surface.zig");
    const stroke = @import("../fur/stroke.zig");
    const edits = @import("../fur/edits.zig");
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    try scene.shine(.hard_sun, .{});
    var library = @import("../animation/library.zig").Library.init(allocator);
    defer library.deinit();
    var cache: surface.Cache = .{};
    defer cache.deinit(allocator);
    const animal = try cache.get(allocator, &scene.world, &library, scene.ball, 0);
    // The second beside the first, over a part of it, so the levels it renews hold hair of both.
    for ([_]f32{ -0.12, 0.05 }, [_]f32{ 0.02, 0.035 }) |x, guard| {
        const hit = animal.raycast(surface.Ray.init(math.vec3(x, 1.05, 1.02), math.vec3_forward), 4) orelse return error.NoContact;
        const result = try stroke.apply(&scene.world, scene.ball, animal, hit, .{ .tool = .cut, .radius = 0.13, .guard = guard });
        try testing.expect(result.changed > 0);
        allocator.free(try scene.draw());
    }
    const cut = try scene.draw();
    defer allocator.free(cut);

    const patch = scene.world.fur_edits.by_entity.getPtr(scene.ball).?;
    const pixels = try allocator.alloc(edits.Pixel, @as(usize, patch.width) * patch.height);
    defer allocator.free(pixels);
    @memset(pixels, @import("../fur/maps.zig").defaults[0]);
    // A cut changes the lengths only.
    patch.apply(.{ pixels, pixels, pixels });
    const file = try @import("../image/png.zig").encodeRgba(allocator, patch.width, patch.height, std.mem.sliceAsBytes(pixels));
    defer allocator.free(file);
    const name = "assets/cut.png";
    try folder.dir.writeFile(testing.io, .{ .sub_path = name, .data = file });
    scene.world.fur_edits.remove(allocator, scene.ball);
    const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
    @memcpy(fur.shape_map[0..name.len], name);
    fur.shape_map_len = name.len;
    scene.painter.setAssetRoot(root);
    const from_file = try scene.draw();
    defer allocator.free(from_file);
    try @import("reference_picture.zig").expectExact(scene.device.repeats, from_file, cut);
}

test "Fur that is short on a long coat has the shadow of what stands up on it, under a low sun and a high one" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const fine = "assets/ball.glb";
    try writeFineBall(&folder, fine);
    const middle = "assets/middle.glb";
    try writeBall(&folder, middle, 48, 27);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.painter.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
    const thing = try scene.world.createEntity();
    const out = math.normalize3(math.vec3(0, 0.25, 1));
    // A peg 3.4 cm high in hair of 2.8 cm, and a ridge of 1.8 cm in hair of 1 cm, on a coat of 10 cm. The shells in the map are at 55 % of the
    // hair. Whoever takes them for as high as it is long, or keeps clear of them by a share of the longest hair of the coat, asks from over these.
    // How much darker they must make the coat, over all of it: on the ball with its corners 8 cm apart, and on the fine one.
    const Case = struct { name: []const u8, long: u8, high: f32, wide: math.Vec, sun: f32, least: [2]f32 };
    var good = true;
    for ([_]Case{
        .{ .name = "peg", .long = 71, .high = 0.034, .wide = math.vec3(0.02, 0.02, 0), .sun = 18, .least = .{ 0.74, 0.65 } },
        .{ .name = "ridge", .long = 26, .high = 0.018, .wide = math.vec3(0.02, 0.08, 0), .sun = 50, .least = .{ 0.52, 0.45 } },
    }) |case| {
        const pixels: [64][4]u8 = @splat(.{ 128, 128, 128, case.long });
        const file = try @import("../image/png.zig").encodeRgba(allocator, 8, 8, std.mem.sliceAsBytes(&pixels));
        defer allocator.free(file);
        var name: [32]u8 = undefined;
        const map = try std.fmt.bufPrint(&name, "assets/{s}.png", .{case.name});
        try folder.dir.writeFile(testing.io, .{ .sub_path = map, .data = file });
        const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
        fur.length = 0.1;
        @memcpy(fur.shape_map[0..map.len], map);
        fur.shape_map_len = @intCast(map.len);
        const turn = std.math.degreesToRadians(case.sun);
        scene.to_light = out * @as(math.Vec, @splat(@sin(turn))) + math.vec3(@cos(turn), 0, 0);
        try scene.shine(.hard_sun, .{});
        try scene.world.setComponent(thing, components.Transform, .{
            .position = math.vec3(0, 1, 0) + out * @as(math.Vec, @splat(radius + case.high / 2 - 0.01)),
            .rotation = math.quatFromAxisAngle(math.vec3_right, -std.math.atan2(@as(f32, 0.25), @as(f32, 1))),
            .scale = case.wide + math.vec3(0, 0, case.high + 0.02),
        });
        for ([_][]const u8{ "sphere", fine }, case.least) |mesh, wanted| {
            scene.mesh = mesh;
            try scene.casts(scene.ball, true);
            const mark = try scene.shadowOf(thing);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur mark of a {s} on short hair of a long coat, {s}: {d:.3}\n", .{ case.name, mesh, mark });
            if (mark >= wanted) continue;
            std.debug.print("a {s} on short hair of a long coat, {s}: its shadow makes it only {d:.2} darker, not {d:.2}\n", .{ case.name, mesh, mark, wanted });
            good = false;
        }
    }
    // And a post 8 cm high, or 4, that is 6 cm from the middle, with hair of 3 cm before it and of 10 cm behind. Whoever asks from beyond
    // the long hair, along the way of a sun that only grazes the skin, asks from beyond the post as well, and tears a bright gap into its
    // shadow. And whoever takes for hair what stands little higher than the hair does loses the low one, here with the corners 5 cm apart.
    const Beside = struct { name: []const u8, mesh: []const u8 = fine, short: u8, long: u8, from: f32, to: f32, sun: f32, post: f32, least: f32, dots: usize = 5 };
    for ([_]Beside{
        .{ .name = "a post", .short = 77, .long = 255, .from = 0.105, .to = 0.6, .sun = 10, .post = 0.08, .least = 12.6 },
        .{ .name = "a low post", .mesh = middle, .short = 77, .long = 255, .from = 0.105, .to = 0.6, .sun = 20, .post = 0.04, .least = 5.3, .dots = 35 },
        .{ .name = "a low post under a higher sun", .mesh = middle, .short = 77, .long = 255, .from = 0.105, .to = 0.6, .sun = 35, .post = 0.04, .least = 3.6, .dots = 10 },
    }) |case| {
        var pixels: [512][4]u8 = undefined;
        for (&pixels, 0..) |*pixel, x| {
            const toward = radius * 2 * std.math.pi * (0.25 - (@as(f32, @floatFromInt(x)) + 0.5) / 512);
            pixel.* = .{ 128, 128, 128, if (toward > case.from and toward < case.to) case.long else case.short };
        }
        const file = try @import("../image/png.zig").encodeRgba(allocator, 512, 1, std.mem.sliceAsBytes(&pixels));
        defer allocator.free(file);
        var name: [32]u8 = undefined;
        const map = try std.fmt.bufPrint(&name, "assets/beside{d}.png", .{case.long});
        try folder.dir.writeFile(testing.io, .{ .sub_path = map, .data = file });
        const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
        @memcpy(fur.shape_map[0..map.len], map);
        fur.shape_map_len = @intCast(map.len);
        const turn = std.math.degreesToRadians(case.sun);
        scene.to_light = out * @as(math.Vec, @splat(@sin(turn))) + math.vec3(@cos(turn), 0, 0);
        try scene.shine(.hard_sun, .{});
        scene.mesh = case.mesh;
        try scene.casts(scene.ball, true);
        try scene.world.setComponent(thing, components.Transform, .{
            .position = math.vec3(0, 1, 0) + math.normalize3(out + math.vec3(@tan(0.06 / radius), 0, 0)) * @as(math.Vec, @splat(radius + case.post / 2 - 0.01)),
            .rotation = math.quatFromAxisAngle(math.vec3_right, -std.math.atan2(@as(f32, 0.25), @as(f32, 1))),
            .scale = math.vec3(0.015, 0.2, case.post + 0.02),
        });
        const mark = try scene.shadowOf(thing);
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur mark of {s} on short hair beside long, {s}: {d:.3}\n", .{ case.name, case.mesh, mark });
        // A thing has the mark of a coat by chance in one texel of 256. Taken for hair there, it had light dots in its shadow.
        const dots = try scene.dotsIn(thing);
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur dots in the shadow of {s}, {s}: {d}\n", .{ case.name, case.mesh, dots });
        // Some are left: behind the low post under the low sun about ten single pixels a step, in a shadow of 12,000.
        if (dots > case.dots) {
            std.debug.print("{s} on short hair beside long: {d} light dots in its shadow, not {d}\n", .{ case.name, dots, case.dots });
            good = false;
        }
        if (mark < case.least) {
            std.debug.print("{s} on short hair beside long: its shadow makes it only {d:.1} darker, not {d:.1}\n", .{ case.name, mark, case.least });
            good = false;
        }
    }
    try testing.expect(good);
}

test "Fur has the shadow at the foot of what stands before longer hair, of a board and of a part of the body with fur on it" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.painter.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
    // Hair of 3 cm all around, and from 10.5 cm off the middle toward the sun as long as the name says.
    const maps = [_][]const u8{ "assets/even.png", "assets/long.png" };
    for (maps, [_]u8{ 77, 255 }) |map, long| {
        var pixels: [512][4]u8 = undefined;
        for (&pixels, 0..) |*pixel, x| {
            const toward = radius * 2 * std.math.pi * (0.25 - (@as(f32, @floatFromInt(x)) + 0.5) / 512);
            pixel.* = .{ 128, 128, 128, if (toward > 0.105 and toward < 0.6) long else 77 };
        }
        const file = try @import("../image/png.zig").encodeRgba(allocator, 512, 1, std.mem.sliceAsBytes(&pixels));
        defer allocator.free(file);
        try folder.dir.writeFile(testing.io, .{ .sub_path = map, .data = file });
    }
    const out = math.normalize3(math.vec3(0, 0.25, 1));
    // 6 cm off the middle, so 4.5 cm before the long hair.
    const lean = math.normalize3(out + math.vec3(@tan(0.06 / radius), 0, 0));
    const turn = std.math.degreesToRadians(20);
    scene.to_light = out * @as(math.Vec, @splat(@sin(turn))) + math.vec3(@cos(turn), 0, 0);
    try scene.shine(.hard_sun, .{});
    const thing = try scene.world.createEntity();
    var good = true;
    // Over long hair the shells climb from corner to corner of the mesh. Whoever looks for the thing from where the sun's way leaves them looks from
    // beyond it, and the shadow began 4 cm behind its foot.
    const Case = struct { name: []const u8, part: bool = false, coat: f32 = 0, high: f32, least: f32 };
    for ([_]Case{
        .{ .name = "a low board", .high = 0.04, .least = 0.65 },
        .{ .name = "a board", .high = 0.08, .least = 0.65 },
        .{ .name = "a bare part of the body", .part = true, .high = 0.08, .least = 0.65 },
        .{ .name = "a low part with hair of 3 cm", .part = true, .coat = 0.03, .high = 0.06, .least = 0.65 },
        .{ .name = "a part with hair of 3 cm", .part = true, .coat = 0.03, .high = 0.08, .least = 0.65 },
        .{ .name = "a low part with hair of 6 cm", .part = true, .coat = 0.06, .high = 0.06, .least = 0.65 },
        .{ .name = "a part with hair of 6 cm", .part = true, .coat = 0.06, .high = 0.08, .least = 0.65 },
    }) |case| {
        scene.thing = if (case.part) "sphere" else "cube";
        try scene.world.setComponent(thing, components.Transform, if (case.part) .{
            .position = math.vec3(0, 1, 0) + lean * @as(math.Vec, @splat(radius + case.high - 0.05)),
            .scale = @as(math.Vec, @splat(0.1)),
        } else .{
            .position = math.vec3(0, 1, 0) + lean * @as(math.Vec, @splat(radius + case.high / 2 - 0.01)),
            .rotation = math.quatFromAxisAngle(math.vec3_right, -std.math.atan2(@as(f32, 0.25), @as(f32, 1))),
            .scale = math.vec3(0.015, 0.2, case.high + 0.02),
        });
        // The shadow it throws without a coat, on a coat without long hair, is the whole of it.
        var dark: [2]f32 = undefined;
        for (maps, &dark, 0..) |map, *share, which| {
            const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
            fur.length = 0.1;
            @memcpy(fur.shape_map[0..map.len], map);
            fur.shape_map_len = @intCast(map.len);
            if (which == 1 and case.coat > 0) {
                var own = scene.world.getComponent(scene.ball, components.Fur).?.*;
                own.length = case.coat;
                own.shape_map_len = 0;
                try scene.world.setComponent(thing, components.Fur, own);
            }
            share.* = try scene.behind(thing, if (case.part) -0.075 else 0.029);
        }
        if (case.coat > 0) scene.world.removeComponent(thing, components.Fur);
        const left = dark[1] / dark[0];
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur foot of {s}: {d:.1} darker, before longer hair {d:.1}\n", .{ case.name, dark[0], dark[1] });
        if (dark[0] < 20 or left < case.least) {
            std.debug.print("{s} before longer hair: {d:.0} % of the shadow at its foot is left, not {d:.0}\n", .{ case.name, 100 * left, 100 * case.least });
            good = false;
        }
    }
    try testing.expect(good);
}

test "Fur in the fold between two parts of a body has no dark streaks from the long hair across it" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const fine = "assets/ball.glb";
    try writeFineBall(&folder, fine);
    const map = "assets/combed.png";
    const pixels = unevenMap(128, 16, 128, 0);
    const file = try @import("../image/png.zig").encodeRgba(allocator, 128, 128, std.mem.sliceAsBytes(&pixels));
    defer allocator.free(file);
    try folder.dir.writeFile(testing.io, .{ .sub_path = map, .data = file });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.painter.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
    scene.mesh = fine;
    scene.thing = fine;
    const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
    fur.length = hair;
    @memcpy(fur.shape_map[0..map.len], map);
    fur.shape_map_len = map.len;
    const same = fur.*;
    const part = try scene.world.createEntity();
    try scene.world.setComponent(part, components.Fur, same);
    for ([_]Entity{ scene.ball, part }, [_]f32{ -1, 1 }) |entity, side| {
        try scene.world.setComponent(entity, components.Transform, .{ .position = math.vec3(0.08 * side, 1, 0), .rotation = math.quatFromAxisAngle(math.vec3_up, 0.7 * side), .scale = math.vec3(0.6, 0.6, 0.6) });
    }
    // Long hair of the one part leans over the fold, and stands a little higher over the skin of the other than it is long.
    scene.to_light = math.normalize3(math.vec3(0.7, 0.1, 0.7));
    try scene.shine(.hard_sun, .{});
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]bool{ false, true }) |*picture, throws| {
        try scene.casts(scene.ball, throws);
        try scene.casts(part, throws);
        picture.* = try scene.draw();
    }
    defer for (pictures) |picture| allocator.free(picture);
    var darkest: f32 = 0;
    for (8..22) |row| for (12..28) |column| {
        var sum: f32 = 0;
        for (0..8) |y| for (0..8) |x| {
            const at = 4 * ((row * 8 + y) * width + column * 8 + x) + 1;
            sum += (@as(f32, @floatFromInt(pictures[0][at])) - @as(f32, @floatFromInt(pictures[1][at]))) / 64;
        };
        darkest = @max(darkest, sum);
    };
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur in a fold: its darkest patch {d:.1}\n", .{darkest});
    if (darkest > 17) {
        std.debug.print("the fold between two long coats: a place in it is {d:.1} darker\n", .{darkest});
        return error.TestUnexpectedResult;
    }
}

/// A body with a hollow neck, turned on a lathe round the middle of its height, with its front in the middle of its picture.
const Neck = struct {
    /// How far from its axis the neck is, how much further out the chest and the jaw stand, how far over and under the neck, and how far the
    /// body goes on.
    round: f32,
    out: f32,
    apart: f32,
    long: f32,
    /// How long the hair is, and the place on the neck that is cut: to how much, how wide around and between which heights.
    hair: f32,
    cut: f32,
    around: [2]f32,
    up: [2]f32,
    /// The hair of the jaw, and how high it begins.
    jaw: f32,
    from: f32,
    eye: math.Vec,
    fov: f32,
    suns: []const [2]f32,

    fn write(neck: *const Neck, folder: *testing.TmpDir, name: []const u8, from: f32, more: f32) !void {
        const glb_writer = @import("../assets/glb_writer.zig");
        const round = 72;
        const down = 60;
        var positions: [(round + 1) * (down + 1)][3]f32 = undefined;
        var normals: [positions.len][3]f32 = undefined;
        var uvs: [positions.len][2]f32 = undefined;
        var indices: [6 * round * down]u32 = undefined;
        for (0..down + 1) |j| for (0..round + 1) |k| {
            const up = std.math.lerp(from, neck.long, @as(f32, @floatFromInt(j)) / down);
            const turn = std.math.pi * std.math.clamp(up / neck.apart, -1, 1);
            const slope = 0.5 * neck.out * std.math.pi / neck.apart * @sin(turn);
            const long = @sqrt(1 + slope * slope);
            const out = neck.round + 0.5 * neck.out * (1 - @cos(turn)) + more / long;
            const around = std.math.tau * (@as(f32, @floatFromInt(k)) / round - 0.5);
            const at = j * (round + 1) + k;
            positions[at] = .{ out * @sin(around), up - more * slope / long, out * @cos(around) };
            normals[at] = .{ @sin(around) / long, -slope / long, @cos(around) / long };
            uvs[at] = .{ @as(f32, @floatFromInt(k)) / round, 0.5 - 0.5 * up / neck.long };
        };
        for (0..down) |j| for (0..round) |k| {
            const a: u32 = @intCast(j * (round + 1) + k);
            const b = a + round + 1;
            indices[6 * (j * round + k) ..][0..6].* = .{ a, a + 1, b + 1, a, b + 1, b };
        };
        const file = try glb_writer.encode(allocator, &.{
            .nodes = &.{.{ .name = "Neck", .mesh = 0 }},
            .roots = &.{0},
            .meshes = &.{.{ .name = "Neck", .primitives = &.{.{ .positions = &positions, .normals = &normals, .uvs = &uvs, .indices = &indices }} }},
        });
        defer allocator.free(file);
        try folder.dir.writeFile(testing.io, .{ .sub_path = name, .data = file });
    }
};

test "Fur cut short on a neck has the shadow of the hair of the jaw over it" {
    const necks = [_]Neck{
        // A large one, all of long hair but for the place that is cut.
        .{ .round = 0.2, .out = 0.25, .apart = 0.55, .long = 0.55, .hair = 0.08, .cut = 0.02, .around = .{ -55, 15 }, .up = .{ -0.26, 0.16 }, .jaw = 0.08, .from = 0.16, .eye = math.vec3(0, 1, 1.02), .fov = 55, .suns = &.{ .{ 45, 50 }, .{ -45, 50 } } },
        // One as large as an animal's, with the jaw close over it: the hair in the way stands no higher over the neck than the hair beside the
        // cut is long.
        .{ .round = 0.1, .out = 0.09, .apart = 0.14, .long = 0.3, .hair = 0.07, .cut = 0.01, .around = .{ -33, 33 }, .up = .{ -0.075, 0.06 }, .jaw = 0.025, .from = 0.06, .eye = math.vec3(0.246, 0.98, 0.777), .fov = 35, .suns = &.{.{ 45, 50 }} },
    };
    var good = true;
    for (&necks, 0..) |*neck, number| {
        var folder = testing.tmpDir(.{});
        defer folder.cleanup();
        try folder.dir.createDirPath(testing.io, "assets");
        const body = "assets/neck.glb";
        try neck.write(&folder, body, -neck.long, 0);
        // The jaw alone with a little of its hair as if that were solid, and with all of it and more: where the first throws a shadow there has
        // to be one, and where the second throws none there may be none.
        const jaws = [_][]const u8{ "assets/jaw.glb", "assets/wide.glb" };
        for (jaws, [_]f32{ 0.4 * neck.jaw, 1.1 * neck.jaw }) |name, more| try neck.write(&folder, name, neck.from, more);
        const map = "assets/cut.png";
        const side = 256;
        const pixels = try allocator.alloc([4]u8, side * side);
        defer allocator.free(pixels);
        for (0..side) |y| for (0..side) |x| {
            const around = 360 * ((@as(f32, @floatFromInt(x)) + 0.5) / side - 0.5);
            const up = neck.long * (1 - 2 * (@as(f32, @floatFromInt(y)) + 0.5) / side);
            const short = around > neck.around[0] and around < neck.around[1] and up > neck.up[0] and up < neck.up[1];
            const long = if (short) neck.cut else if (up > neck.from) neck.jaw else neck.hair;
            pixels[y * side + x] = .{ 128, 128, 128, @intFromFloat(@round(255 * long / neck.hair)) };
        };
        const file = try @import("../image/png.zig").encodeRgba(allocator, side, side, std.mem.sliceAsBytes(pixels));
        defer allocator.free(file);
        try folder.dir.writeFile(testing.io, .{ .sub_path = map, .data = file });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();
        scene.painter.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
        scene.mesh = body;
        try scene.world.setComponent(scene.ball, components.Transform, .{ .position = math.vec3(0, 1, 0) });
        const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
        fur.length = neck.hair;
        fur.gravity = 0;
        @memcpy(fur.shape_map[0..map.len], map);
        fur.shape_map_len = map.len;
        const jaw = try scene.world.createEntity();
        try scene.world.setComponent(jaw, components.Transform, .{ .position = math.vec3(0, 1, 0) });
        var camera = renderer.EntityCamera.lookingAt(neck.eye, math.vec3(0, if (number == 0) 1 else 1.01, if (number == 0) 0 else 0.1));
        camera.fov_y = std.math.degreesToRadians(neck.fov);
        for (neck.suns) |sun| {
            const around = std.math.degreesToRadians(sun[0]);
            const up = std.math.degreesToRadians(sun[1]);
            scene.to_light = math.vec3(@sin(around) * @cos(up), @sin(up), @cos(around) * @cos(up));
            try scene.shine(.hard_sun, .{});
            // Lit, under the coat's own shadow, under the jaw's, and under that of the wide one. The coat's comes first: the picture without it
            // must not keep any of it.
            var pictures: [4][]u8 = undefined;
            for ([_]usize{ 1, 0, 2, 3 }) |index| {
                const picture = &pictures[index];
                scene.thing = jaws[index / 3];
                try scene.casts(scene.ball, index == 1);
                if (index < 2) scene.world.removeComponent(jaw, components.MeshRenderer) else try scene.casts(jaw, true);
                picture.* = try headless.renderToPixels(allocator, &scene.painter, scene.device.instance, &scene.world, camera.camera(), width, height, 0, null);
            }
            defer for (pictures) |picture| allocator.free(picture);
            var due: f32 = 0;
            var there: f32 = 0;
            var darkest: f32 = 0;
            for (0..height / 8) |row| for (0..width / 8) |column| {
                // Of the place that is cut, not of the long hair beside it.
                const right = (@as(f32, @floatFromInt(column)) * 8 + 4 - width / 2) / (height / 2) * @tan(0.5 * camera.fov_y);
                const high = -(@as(f32, @floatFromInt(row)) * 8 + 4 - height / 2) / (height / 2) * @tan(0.5 * camera.fov_y);
                const across = math.normalize3(math.cross3(camera.forward, camera.up));
                const way = camera.forward + across * @as(math.Vec, @splat(right)) + math.cross3(across, camera.forward) * @as(math.Vec, @splat(high));
                // Where the way comes to the neck, taken for a pillar as wide as it is there.
                var far: f32 = 0;
                while (far < 2) : (far += 0.002) {
                    const at = neck.eye + way * @as(math.Vec, @splat(far));
                    const over = at[1] - 1;
                    const turn = std.math.pi * std.math.clamp(over / neck.apart, -1, 1);
                    if (@sqrt(at[0] * at[0] + at[2] * at[2]) < neck.round + 0.5 * neck.out * (1 - @cos(turn)) + neck.cut) break;
                }
                if (far >= 2) continue;
                const at = neck.eye + way * @as(math.Vec, @splat(far));
                const degrees = std.math.radiansToDegrees(std.math.atan2(at[0], at[2]));
                const edge = 0.01 / neck.round * 57;
                if (degrees < neck.around[0] + edge or degrees > neck.around[1] - edge or at[1] - 1 < neck.up[0] + 0.01 or at[1] - 1 > neck.up[1] - 0.01) continue;
                var darker: [3]f32 = @splat(0);
                for (0..8) |y| for (0..8) |x| {
                    const pixel = 4 * ((row * 8 + y) * width + column * 8 + x) + 1;
                    for (&darker, pictures[1..]) |*sum, picture| sum.* += (@as(f32, @floatFromInt(pictures[0][pixel])) - @as(f32, @floatFromInt(picture[pixel]))) / 64;
                };
                if (darker[1] > 30) {
                    due += darker[1];
                    there += std.math.clamp(darker[0], 0, darker[1]);
                }
                if (darker[1] < 2 and darker[2] < 2) darkest = @max(darkest, darker[0]);
            };
            const share = there / @max(due, 1);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur neck {d}, sun {d}/{d}: {d:.0} % of the jaw's shadow of {d:.0}, {d:.1} where none is due\n", .{ number, sun[0], sun[1], 100 * share, due, darkest });
            if (due > 1200 and share > 0.85 and darkest < 17) continue;
            std.debug.print("neck {d} under a sun {d}/{d}: {d:.0} % of the shadow of the jaw's hair ({d:.0}), and {d:.1} darker where none is due\n", .{ number, sun[0], sun[1], 100 * share, due, darkest });
            good = false;
        }
    }
    try testing.expect(good);
}

test "Fur under a soft sun is the same whether or not the blocks of the sun's map are asked" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const thing = try scene.world.createEntity();
    try scene.casts(thing, true);
    try scene.world.setComponent(thing, components.Transform, .{ .position = math.vec3(0.1, 1.2, radius + 0.1), .scale = math.vec3(0.3, 0.04, 0.04) });
    try scene.shine(.soft_sun, .{});
    var pictures: [2][]u8 = undefined;
    // The blocks are of the whole map, with the coats in it, and that is not the one a hair asks.
    for (&pictures, [_]bool{ false, true }) |*picture, asks| {
        const blocks = &scene.painter.pipeline.sun_blocks;
        blocks.on = asks;
        blocks.worth = if (asks) std.math.maxInt(u64) else 0;
        picture.* = try scene.draw();
        errdefer allocator.free(picture.*);
        try testing.expectEqual(asks, blocks.asked);
    }
    defer for (pictures) |picture| allocator.free(picture);
    var other: usize = 0;
    for (pictures[0], pictures[1]) |a, b| other += @intFromBool(@max(a, b) - @min(a, b) > 1);
    try testing.expectEqual(0, other);
}

test "The shadow of hair on hair has as even an edge under a soft sun as that of a bare thing" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.world.getComponentMut(scene.ball, components.Fur).?.length = 0.01;
    scene.thing = "sphere";
    const other = try scene.world.createEntity();
    scene.to_light = math.normalize3(math.vec3(0.2, 0.25, 1));
    try scene.shine(.soft_sun, .{});
    scene.world.getComponentMut(scene.light, components.LightComponent).?.shadow_softness = 3;
    // With hair of a centimetre, and bare but as wide as its undercoat.
    var uneven: [2]f32 = undefined;
    var edges: [2]f32 = undefined;
    for (&uneven, &edges, [_]f32{ 0.06, 0.0655 }, [_]bool{ true, false }) |*found, *edge, wide, furry| {
        try scene.world.setComponent(other, components.Transform, .{ .position = math.vec3(0, 1, 0) + scene.to_light * @as(math.Vec, @splat(1.4)), .scale = @splat(2 * wide) });
        if (furry) try scene.world.setComponent(other, components.Fur, .{ .length = 0.01, .gravity = 0 }) else scene.world.removeComponent(other, components.Fur);
        try scene.casts(other, true);
        const with = try scene.draw();
        defer allocator.free(with);
        try scene.casts(other, false);
        const without = try scene.draw();
        defer allocator.free(without);
        var darker: [height][width]f32 = undefined;
        var most: f32 = 0;
        for (&darker, 0..) |*row, y| for (row, 0..) |*one, x| {
            const at = 4 * (y * width + x) + 1;
            one.* = @as(f32, @floatFromInt(without[at])) - @as(f32, @floatFromInt(with[at]));
            most = @max(most, one.*);
        };
        // How far a pixel in the half shadow is from what lies around it.
        found.* = 0;
        edge.* = 0;
        for (2..height - 2) |y| for (2..width - 2) |x| {
            var around: f32 = 0;
            for (darker[y - 2 .. y + 3]) |*row| for (row[x - 2 .. x + 3]) |one| {
                around += one / 25;
            };
            if (around < 0.2 * most or around > 0.7 * most) continue;
            found.* += @abs(darker[y][x] - around) / most;
            edge.* += 1;
        };
        found.* /= @max(edge.*, 1);
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur soft edge, {s}: {d} pixels wide, uneven by {d:.3} of the shadow, {d:.0} deep\n", .{ if (furry) "of hair" else "of a bare thing", edge.*, found.*, most });
        try testing.expect(edge.* > 100 and most > 40);
    }
    // 0.08 and 0.12. Reads turned by a noise that runs in lines combed the edge of hair into streaks: 0.11.
    try testing.expect(uneven[0] < 0.097 and uneven[1] < 0.15);
    try testing.expect(edges[0] > 0.6 * edges[1]);
}

test "Long hair in the half shadow of a thing is no darker for its own coat" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.off = 6;
    const plate = try scene.world.createEntity();
    const out = math.normalize3(math.vec3(0, 0.25, 1));
    var good = true;
    for ([_]f32{ hair, 0.2 }) |length| {
        scene.world.getComponentMut(scene.ball, components.Fur).?.length = length;
        const way = 0.615 / math.dot3(out, scene.to_light)[0];
        const place = math.vec3(0, 1.5, 0) + out * @as(math.Vec, @splat(radius + length)) + scene.to_light * @as(math.Vec, @splat(way));
        try scene.world.setComponent(plate, components.Transform, .{ .position = place, .scale = math.vec3(1.4, 1, 0.03) });
        try scene.casts(plate, true);
        try scene.shine(.soft_sun, .{ .far = 8 });
        scene.world.getComponentMut(scene.light, components.LightComponent).?.shadow_softness = 3;
        const own = try scene.shadowOf(scene.ball);
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur of {d} m in a half shadow: its coat makes it {d:.2} darker, its darkest patch {d:.1}\n", .{ length, own, scene.darkest });
        if (scene.darkest > 3) good = false;
    }
    try testing.expect(good);
}

test "The shadow of a thing on fur is the same wherever the camera was before" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const thing = try scene.world.createEntity();
    try scene.casts(thing, true);
    try scene.world.setComponent(thing, components.Transform, .{ .position = math.vec3(0.1, 1.25, radius + 0.15), .scale = math.vec3(0.3, 0.05, 0.05), .rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), 0.3) });
    try scene.world.setComponent(scene.light, components.Environment, .{ .shadow_quality = .high });
    try scene.shine(.hard_sun, .{ .far = 10 });
    var first: ?[]u8 = null;
    defer if (first) |picture| allocator.free(picture);
    var most: usize = 0;
    for (0..8) |step| {
        // A film's maps begin where its camera is, and go along with it from there.
        scene.painter.film = true;
        scene.painter.film_number = step + 1;
        scene.aside = 0.0017 * @as(f32, @floatFromInt(step));
        allocator.free(try scene.draw());
        scene.aside = 0;
        const picture = try scene.draw();
        const before = first orelse {
            first = picture;
            continue;
        };
        defer allocator.free(picture);
        var other: usize = 0;
        for (0..width * height) |pixel| other += @intFromBool(Scene.changed(before, picture, pixel, 8));
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur after a walk of {d} steps: {d} pixels are others\n", .{ step, other });
        most = @max(most, other);
    }
    try testing.expect(most <= 5);
}

test "The shadow of a thin post in fur begins at its foot, however many maps the sun has" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.to_light = math.vec3(@cos(std.math.degreesToRadians(20.0)), 0, @sin(std.math.degreesToRadians(20.0)));
    const post = try scene.world.createEntity();
    try scene.world.setComponent(post, components.Transform, .{ .position = math.vec3(0.03, 1, radius + 0.03), .scale = math.vec3(0.008, 0.3, 0.12) });
    try scene.world.setComponent(scene.light, components.Environment, .{ .shadow_quality = .high });
    for ([_]Map{ .{ .cascades = 2, .far = 25 }, .{ .cascades = 3, .far = 40 }, .{ .cascades = 4, .far = 60 } }) |map| {
        try scene.shine(.hard_sun, map);
        try scene.casts(post, true);
        const with = try scene.draw();
        defer allocator.free(with);
        try scene.casts(post, false);
        const without = try scene.draw();
        defer allocator.free(without);
        // How much darker it is in the last 2 cm before the post, from top to bottom of the picture's middle. A pixel is 3 mm there.
        var darker: [7]f32 = @splat(0);
        for (&darker, width / 2 + 1..) |*column, x| for (height / 2 - 15..height / 2 + 15) |y| {
            const at = 4 * (y * width + x) + 1;
            column.* += (@as(f32, @floatFromInt(without[at])) - @as(f32, @floatFromInt(with[at]))) / 30;
        };
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur beside a post, {d} maps over {d} m: {any}\n", .{ map.cascades, map.far, darker });
        for (darker) |column| try testing.expect(column > 80);
    }
}

test "Fur that comes in view waits for no pipeline of its shadows where the scene was warmed up" {
    const share = @import("pipeline_share.zig");
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var prefabs = @import("../scene/prefab.zig").Library.init(allocator, &registry, null);
    defer prefabs.deinit();
    for ([_]bool{ false, true }) |warm| {
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();
        try scene.world.setComponent(scene.light, components.Environment, .{ .shadow_quality = .high });
        try scene.shine(.hard_sun, .{});
        if (warm) scene.painter.warmScene(&scene.world, &prefabs, .{}, true);
        // The camera looks past the coat, then turns to it.
        scene.aside = 60;
        for (0..3) |_| allocator.free(try scene.draw());
        const pipeline = &scene.painter.pipeline;
        // The maps are there, and none of them is drawn.
        try testing.expectEqual(pipeline.sun_shadow_layers, pipeline.coat_maps.layers);
        try testing.expectEqual(0, pipeline.coat_reach);
        try testing.expectEqual(warm, scene.painter.shadow_maps.drawer.?.short_kept != null);
        const made = pipeline.coat_maps_made;
        scene.aside = 0;
        for (0..3) |frame| {
            const waited = share.waitedNs();
            const from = std.Io.Clock.awake.now(testing.io);
            allocator.free(try scene.draw());
            const took = from.untilNow(testing.io, .awake);
            if (@import("render_test_support.zig").printMode()) std.debug.print("Fur comes in view, warmed up {}: picture {d} took {d:.2} ms, {d:.2} of them for pipelines\n", .{ warm, frame, @as(f64, @floatFromInt(took.toNanoseconds())) / 1e6, @as(f64, @floatFromInt(share.waitedNs() - waited)) / 1e6 });
        }
        try testing.expect(pipeline.coat_reach > 0);
        try testing.expectEqual(made, pipeline.coat_maps_made);
    }
}

test "A coat is ready before it comes in view: some in a scene's first picture, then one a picture, the nearest first" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const cache = &scene.painter.fur_cache;
    try scene.shine(.hard_sun, .{});
    scene.aside = 60;
    allocator.free(try scene.draw());
    try testing.expectEqual(1, cache.undercoats.count());
    try testing.expectEqual(0, cache.drawn.items.len);
    // Four more come at once, the last one the nearest, each on a mesh of its own.
    var coats: [4]Entity = undefined;
    for (&coats, [_][]const u8{ "cube", "cylinder", "torus", "cone" }, 0..) |*coat, mesh, index| {
        coat.* = try scene.world.createEntity();
        const along: f32 = @floatFromInt(4 * index + 4);
        try scene.world.setComponent(coat.*, components.Transform, .{ .position = math.vec3(along, 1, 0) });
        scene.thing = mesh;
        try scene.casts(coat.*, true);
        try scene.world.setComponent(coat.*, components.Fur, .{ .length = hair });
    }
    for (1..coats.len + 1) |done| {
        allocator.free(try scene.draw());
        try testing.expectEqual(1 + done, cache.undercoats.count());
        for (coats, 0..) |coat, index| try testing.expectEqual(index >= coats.len - done, cache.coats.contains(coat));
    }
    try testing.expectEqual(5, cache.places.count());
    // And one that gets another mesh there.
    scene.thing = "sphere";
    try scene.casts(coats[3], true);
    allocator.free(try scene.draw());
    try testing.expectEqual(6, cache.undercoats.count());
    // What is there stays while other files land, and is what the picture with the coat takes.
    const hull = cache.undercoats.keys()[0].hull;
    const made = cache.places.get(hull).?.of.ptr;
    const edges = cache.edges.get(hull).?.handle;
    const heights = cache.undercoats.values()[0].heights.handle;
    scene.painter.assets.generation +%= 1;
    scene.aside = 0;
    allocator.free(try scene.draw());
    try testing.expectEqual(1, cache.drawn.items.len);
    try testing.expectEqual(edges, cache.edges.get(hull).?.handle);
    try testing.expectEqual(made, cache.places.get(hull).?.of.ptr);
    try testing.expectEqual(heights, cache.undercoats.values()[0].heights.handle);
    // Another scene has nothing of them.
    for (coats) |coat| scene.world.destroyEntity(coat);
    allocator.free(try scene.draw());
    try testing.expectEqual(1, cache.undercoats.count());
}

test "A painted coat that nobody sees reads none of its maps, and has what its mesh gives" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const cache = &scene.painter.fur_cache;
    try scene.shine(.hard_sun, .{});
    // A file that isn't there: whoever reads it notes that there is nothing to have.
    const fur = scene.world.getComponentMut(scene.ball, components.Fur).?;
    const name = "assets/shape.png";
    @memcpy(fur.shape_map[0..name.len], name);
    fur.shape_map_len = name.len;
    scene.aside = 60;
    for (0..3) |_| {
        allocator.free(try scene.draw());
        try testing.expectEqual(0, cache.coats.count());
        try testing.expectEqual(0, cache.undercoats.count());
        try testing.expectEqual(1, cache.places.count());
        try testing.expectEqual(1, cache.edges.count());
    }
    // It waits no longer, so that the others have their turns.
    try testing.expectEqual(0, cache.waiting.items.len);
    scene.aside = 0;
    allocator.free(try scene.draw());
    try testing.expect(cache.coats.contains(scene.ball));
}

test "Fur has the shadow of a crowd over it, of its units and of the cards for those far off" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    var crowds = @import("../crowd/crowd.zig").Crowds.init(allocator, testing.io);
    defer crowds.deinit();
    try scene.shine(.hard_sun, .{});
    // One unit beside the camera, on the way to the sun.
    const swarm = try scene.world.createEntity();
    try scene.world.setComponent(swarm, components.Transform, .{ .position = math.vec3(0, 0.85, 0) + scene.to_light * @as(math.Vec, @splat(1.1)) });
    try scene.world.setComponent(swarm, components.Crowd, .{ .capacity = 1, .spawn_at_start = 1, .spawn_radius = 0.01, .region_size = 16, .radius = 0.1, .unit_height = 0.3 });
    try crowds.sync(&scene.world);
    var pictures: [3][]u8 = undefined;
    for (&pictures, 0..) |*picture, turn| {
        // Its mesh, its card, and out of the sun's way.
        if (turn == 1) scene.world.getComponentMut(swarm, components.Crowd).?.impostor_distance = 0.01;
        if (turn == 2) crowds.instanceOf(swarm).?.sim.units.x[0] = 32;
        allocator.free(try scene.draw());
        picture.* = try scene.draw();
    }
    defer for (pictures) |picture| allocator.free(picture);
    for (pictures[0..2]) |picture| {
        var darker: usize = 0;
        for (0..width * height) |pixel| darker += @intFromBool(pictures[2][4 * pixel + 1] > picture[4 * pixel + 1] +| 30);
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur under a crowd: {d} pixels are darker\n", .{darker});
        try testing.expect(darker > 300);
    }
}

test "The maps a hair asks take 10 MB at the most at low, 40 at medium and 160 at high" {
    const CoatMaps = @import("forward_pipeline.zig").ForwardPipeline.CoatMaps;
    for ([_][2]u32{ .{ 1024, 10 }, .{ 2048, 40 }, .{ 4096, 160 } }) |quality| {
        const side, const megabytes = quality;
        for (1..5) |layers| {
            const maps = CoatMaps.of(side, @intCast(layers));
            try testing.expectEqual((@as(u64, megabytes * layers) << 20) / 4, maps.bytes());
            // A shadow of a thing is as fine on fur as on all else.
            try testing.expectEqual(side, maps.things);
        }
        try testing.expect(CoatMaps.of(side, 0).bytes() <= 8);
    }
}

test "Fur has the maps of its undercoat while the scene has a coat, and draws the cascades it reaches" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const pipeline = &scene.painter.pipeline;
    const CoatMaps = @TypeOf(pipeline.*).CoatMaps;
    const Step = struct { map: Map, away: f32 = 0, layers: u32 };
    // Near, across the end of the first map, and beyond the last one.
    for ([_]Step{ .{ .map = .{ .far = 40 }, .layers = 1 }, .{ .map = .{}, .layers = 3 }, .{ .map = .{ .cascades = 1 }, .layers = 1 } }) |step| {
        try scene.shine(.hard_sun, step.map);
        pipeline.coat_maps_rest = @TypeOf(pipeline.*).coat_maps_keep;
        allocator.free(try scene.draw());
        try testing.expectEqual(step.layers, pipeline.coat_reach);
        try testing.expectEqual(CoatMaps.of(pipeline.sun_shadow_size, pipeline.sun_shadow_layers), pipeline.coat_maps);
    }
    // The memory report names them.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const held_memory = @import("held_memory.zig");
    var list = held_memory.List.init(arena.allocator());
    try held_memory.collect(&list, &scene.painter, &scene.world, &.{});
    var bytes: u64 = 0;
    for (list.held.items) |*held| {
        if (std.mem.eql(u8, held.name, "the sun's shadows on fur")) bytes += held.room.card;
    }
    try testing.expectEqual(pipeline.coat_maps.bytes(), bytes);
    // A lamp has none of them, and what is there stays for a while.
    try scene.shine(.spot, .{});
    allocator.free(try scene.draw());
    try testing.expect(pipeline.coat_maps.things > 1);
    try testing.expectEqual(0, pipeline.coat_reach);
    pipeline.coat_maps_rest = @TypeOf(pipeline.*).coat_maps_keep;
    allocator.free(try scene.draw());
    try testing.expectEqual(CoatMaps.least, pipeline.coat_maps);
    // Without a coat there is nothing.
    scene.world.removeComponent(scene.ball, components.Fur);
    pipeline.coat_maps_rest = @TypeOf(pipeline.*).coat_maps_keep;
    allocator.free(try scene.draw());
    try testing.expectEqual(0, pipeline.coat_maps.layers);
    try testing.expect(pipeline.things_texture == null);
}
