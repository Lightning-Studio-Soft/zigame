//! **A border between two detail levels, drawn** (docs/PROCGEN.md → "Where
//! detail levels meet"). Rolling land made of dark glass, from above, over a
//! white sky: a pixel says how many surfaces lie over it. A `seamless` land is
//! one everywhere, so nothing shows through a border and nothing lies on it;
//! without it the coarser chunk's apron lies over the finer ground in a band.
//! `ZIGAME_LAND_PNG_DIR` names a folder that gets the pictures.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const planet = @import("../procgen/planet.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const presets = @import("../environment/presets.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const width: u32 = 960;
const height: u32 = 540;

/// Long hills with smaller ones on them, and no overhang.
const rolling =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 5}]}
;

const rolling_spec = planet.Spec{ .kind = .volume, .size = .{ 400, 80, 400 }, .seed = 5, .max_height = 22, .resolution = 8, .detail = 5, .lod_distance = 0.8, .seamless = true };

/// Where most of the ground in view is some levels away from the finest.
const above = [3]f32{ 10, 75, -6 };

const glass =
    \\{"base_color": [0, 0, 0, 1], "unlit": true, "alpha": 0.5}
;

const Scene = struct {
    world: World,
    registry: planet.Registry,
    renderer: world_renderer.WorldRenderer,
    instance: *planet.Instance,

    fn init(self: *Scene, graph_json: []const u8, spec: planet.Spec, material: []const u8, root: ?[]const u8) !void {
        const device = try headless.sharedDevice();
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        const sky = try self.world.createNamedEntity("Sky");
        try self.world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 1, 1, 1, 1 } });
        const land = try self.world.createNamedEntity("Land");
        try self.world.setComponent(land, Transform, .{});
        self.registry = planet.Registry.init(allocator);
        errdefer self.registry.deinit();
        self.instance = try self.registry.create(land, try planet.Graph.parse(allocator, graph_json), spec, .{}, 1);
        self.instance.setFallbackMaterial(material);
        self.renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        self.renderer.chunk_source = &self.registry;
        self.renderer.chunk_stream_on_render = true;
        if (root) |folder| self.renderer.setAssetRoot(folder);
    }

    fn deinit(self: *Scene) void {
        self.renderer.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn draw(self: *Scene, camera: world_renderer.EntityCamera, name: []const u8) ![]u8 {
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

/// Straight down from `eye`.
fn downFrom(eye: [3]f32) world_renderer.EntityCamera {
    return .{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = math.vec3(0, -1, 0), .up = math.vec3(0, 0, -1), .fov_y = 0.9, .near = 0.1, .far = 2000 };
}

const Layers = struct {
    /// Pixels with nothing over them, with one surface and with more.
    none: usize = 0,
    one: usize = 0,
    more: usize = 0,

    /// By the brightness most of the picture has, which is one surface's.
    fn of(pixels: []const u8) Layers {
        var histogram: [256]usize = @splat(0);
        for (0..width * height) |pixel| histogram[pixels[pixel * 4 + 1]] += 1;
        const common = std.mem.indexOfMax(usize, &histogram);
        var self = Layers{};
        for (histogram, 0..) |count, level| {
            if (level > common + 6) self.none += count else if (level + 6 < common) self.more += count else self.one += count;
        }
        return self;
    }
};

test "chunk_join_render: a seamless land of glass is one layer at every pixel, and without it two at the borders and none in places" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/glass.json", .data = glass });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    for ([_]bool{ true, false }) |seamless| {
        var spec = rolling_spec;
        spec.seamless = seamless;
        var scene: Scene = undefined;
        try scene.init(rolling, spec, "assets/glass.json", root);
        defer scene.deinit();
        const pixels = try scene.draw(downFrom(above), if (seamless) "glass-after.png" else "glass-before.png");
        defer allocator.free(pixels);
        const levels = scene.instance.world.stats().per_level;
        try expect(levels[1] > 8 and levels[2] > 8 and levels[3] > 8);
        const layers = Layers.of(pixels);
        if (seamless) {
            try expectEqual(@as(usize, 0), layers.none);
            // A crease the vertices of a steep cell make, a level or several: a land of
            // one level has as many.
            try expect(layers.more < 100);
        } else {
            try expect(layers.none > 500);
            try expect(layers.more > 50_000);
        }
    }
}

test "chunk_join_render: no sky shows through a seamless hillside, and a dig on a border sends the chunks it changes alone" {
    for ([_]bool{ true, false }) |seamless| {
        var spec = rolling_spec;
        spec.seamless = seamless;
        var scene: Scene = undefined;
        try scene.init(rolling, spec, "#7d8f5a", null);
        defer scene.deinit();
        const sun = try scene.world.createNamedEntity("Sun");
        try scene.world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.normalize3(math.vec3(0.9, -0.34, 0.25))) });
        try scene.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.6 });

        // The levels one camera wants, seen by another from beside a place where two meet.
        allocator.free(try scene.draw(downFrom(above), if (seamless) "lit-down-after.png" else "lit-down-before.png"));
        scene.renderer.chunk_stream_on_render = false;
        const ground = scene.instance.world.surfacePoint(.{ -11, 0, -8.6 });
        const target = math.vec3(-11, ground[1], -8.6);
        const eye = target + math.vec3(11, 6, 13);
        const forward = math.normalize3(target - eye);
        const across = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0)));
        const beside = world_renderer.EntityCamera{ .pos = eye, .forward = forward, .up = math.cross3(across, forward), .fov_y = 0.9, .near = 0.1, .far = 2000 };
        const pixels = try scene.draw(beside, if (seamless) "lit-near-after.png" else "lit-near-before.png");
        defer allocator.free(pixels);
        var sky: usize = 0;
        // Under the skyline all is ground; the picture's first pixel is sky.
        for (width * height / 2..width * height) |pixel| {
            if (std.mem.eql(u8, pixels[pixel * 4 ..][0..4], pixels[0..4])) sky += 1;
        }
        if (!seamless) {
            try expect(sky > 1000);
            continue;
        }
        try expectEqual(@as(usize, 0), sky);

        // The same again sends nothing; a dig on the border sends what it changed.
        const sent = scene.renderer.chunk_uploads_total;
        allocator.free(try scene.draw(beside, "lit-near-again.png"));
        try expectEqual(sent, scene.renderer.chunk_uploads_total);
        var versions: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer versions.deinit(allocator);
        for (scene.instance.world.visibleChunks()) |key| try versions.put(allocator, key.pack(), scene.instance.world.chunkAt(key).?.drawnVersion());
        _ = try scene.instance.world.edit(.{ .op = .dig, .shape = .sphere, .center = .{ -11, ground[1], -8.6 }, .radius = 3 });
        try scene.instance.world.flush();
        allocator.free(try scene.draw(beside, "lit-near-dug.png"));
        var changed: usize = 0;
        for (scene.instance.world.visibleChunks()) |key| {
            const chunk = scene.instance.world.chunkAt(key).?;
            const mesh = chunk.drawn() orelse continue;
            if (versions.get(key.pack()) != chunk.drawnVersion()) changed += mesh.parts.len;
        }
        try expect(changed > 1 and changed < versions.count() / 3);
        try expect(scene.renderer.chunk_uploads_total - sent <= changed);
    }
}
