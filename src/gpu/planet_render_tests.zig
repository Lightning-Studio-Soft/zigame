//! **A planet drawn** (docs/PROCGEN.md → "Drawing"): the renderer's chunk pass
//! over a `planet.Registry` — every visible chunk's parts drawn with their
//! biome's material, uploaded once and kept while the chunk stands, dropped
//! with the instance; a renderer with no source renders exactly as before.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const planet = @import("../procgen/planet.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");
const behaviour = @import("../project/behaviour.zig");
const Project = @import("../project/project.zig").Project;
const Session = @import("../ops/ops.zig").Session;

const allocator = std.testing.allocator;
const width: u32 = 160;
const height: u32 = 120;

fn sun(world: *World) !void {
    const light = try world.createNamedEntity("Sun");
    try world.setComponent(light, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
    try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
}

/// A camera 12 m above the north pole of a 40 m planet, looking down at it.
fn render(renderer: *world_renderer.WorldRenderer, world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    var view = world_renderer.EntityCamera.fallback();
    view.pos = math.vec3(0, 56, 0.01);
    view.forward = math.vec3(0, -1, 0);
    view.up = math.vec3(0, 0, -1);
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, 0, null);
}

const hills_json =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3},
    \\  {"name": "biome", "kind": "biome", "rules": [{"id": 1, "height_min": 0.2}, {"id": 0}]}
    \\], "biome": "biome"}
;

test "a planet's visible chunks draw through the forward pipeline, once uploaded, and go with the instance" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try sun(&world);
    const entity = try world.createNamedEntity("World");
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.Planet, .{ .radius = 40, .max_height = 4, .resolution = 8, .detail = 3 });

    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    const graph = try planet.Graph.parse(allocator, hills_json);
    const instance = try registry.create(entity, graph, .{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 }, .{}, 1);
    instance.setFallbackMaterial("ground");

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // No source: nothing of the planet is drawn, as every host rendered before.
    const empty = try render(&renderer, &world);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(u64, 0), renderer.frameStats().triangles);

    renderer.chunk_source = &registry;
    renderer.chunk_stream_on_render = true;
    const first = try render(&renderer, &world);
    defer allocator.free(first);
    const triangles = renderer.frameStats().triangles;
    try std.testing.expect(triangles > 500);
    try std.testing.expect(instance.world.stats().visible > 0);
    const uploads = renderer.chunk_uploads_total;
    try std.testing.expect(uploads > 0);
    // Two biomes, two materials: more draws than chunks with a mesh.
    try std.testing.expect(renderer.frameStats().draw_calls > 1);
    try std.testing.expect(support.differingBytes(empty, first) > 1000);

    // The same frame again: nothing re-uploaded, the same bytes.
    const again = try render(&renderer, &world);
    defer allocator.free(again);
    try std.testing.expectEqual(uploads, renderer.chunk_uploads_total);
    try std.testing.expectEqual(triangles, renderer.frameStats().triangles);
    try reference_picture.expectSame(first, again);

    // A dig changes the chunks it touches: those parts are uploaded again, no others.
    const surface = instance.world.surfacePoint(.{ 0, 1, 0 });
    const dug = try instance.world.edit(.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 2 });
    const crater = try render(&renderer, &world);
    defer allocator.free(crater);
    try std.testing.expect(renderer.chunk_uploads_total > uploads);
    try std.testing.expect(renderer.chunk_uploads_total - uploads <= dug.chunks * 2);
    try std.testing.expect(support.differingBytes(first, crater) > 100);

    // The instance gone: its buffers are dropped and nothing of it is drawn.
    registry.remove(entity);
    const gone = try render(&renderer, &world);
    defer allocator.free(gone);
    try std.testing.expectEqual(@as(u64, 0), renderer.frameStats().triangles);
    try std.testing.expectEqual(@as(usize, 0), renderer.chunk_buffers.count());
    try reference_picture.expectSame(empty, gone);
}

test "a planet made again between two pictures is drawn as it is now" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try sun(&world);
    const entity = try world.createNamedEntity("World");
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.Planet, .{ .radius = 40, .max_height = 4, .resolution = 8, .detail = 3 });
    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.chunk_source = &registry;
    renderer.chunk_stream_on_render = true;
    const spec: planet.Spec = .{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 };
    _ = try registry.create(entity, try planet.Graph.parse(allocator, hills_json), spec, .{}, 1);
    const before = try render(&renderer, &world);
    defer allocator.free(before);

    // Another ground in as many chunks, whose versions count from the start too.
    var other = spec;
    other.seed = 11;
    registry.remove(entity);
    _ = try registry.create(entity, try planet.Graph.parse(allocator, hills_json), other, .{}, 2);
    const after = try render(&renderer, &world);
    defer allocator.free(after);
    var fresh = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer fresh.deinit();
    fresh.chunk_source = &registry;
    fresh.chunk_stream_on_render = true;
    const now = try render(&fresh, &world);
    defer allocator.free(now);
    try std.testing.expect(support.differingBytes(before, now) > 1000);
    try reference_picture.expectSame(now, after);
}

// ─── Ground whose numbers a script changes ─────────────────────────────────

const other_seed = 9;

/// The scene's one volume of ground, seen from above and felt from above.
const Seen = struct {
    pixels: []u8,
    heights: [4]f32,

    fn of(renderer: *world_renderer.WorldRenderer, session: *Session) !Seen {
        const simulation = session.physics orelse return error.NoPhysics;
        var heights: [4]f32 = undefined;
        for (&heights, [_][2]f32{ .{ 9, 9 }, .{ 9, -9 }, .{ -9, 9 }, .{ -9, -9 } }) |*felt, at| {
            const hit = simulation.raycast(math.vec3(at[0], 40, at[1]), math.vec3(0, -1, 0), 80) orelse return error.NothingSolid;
            felt.* = hit.point[1];
        }
        return .{ .pixels = try render(renderer, &session.world), .heights = heights };
    }

    fn deinit(self: Seen) void {
        allocator.free(self.pixels);
    }

    fn expectSame(self: Seen, other: Seen) !void {
        for (self.heights, other.heights) |one, two| try std.testing.expectApproxEqAbs(one, two, 0.01);
        try reference_picture.expectSame(self.pixels, other.pixels);
    }

    fn expectOther(self: Seen, other: Seen) !void {
        var most: f32 = 0;
        for (self.heights, other.heights) |one, two| most = @max(most, @abs(one - two));
        errdefer std.debug.print("[ground] {d:.2} m and {d} bytes apart\n", .{ most, support.differingBytes(self.pixels, other.pixels) });
        try std.testing.expect(most > 0.5);
        try std.testing.expect(support.differingBytes(self.pixels, other.pixels) > 1000);
    }
};

/// Frames as a host has them: the part between two ticks builds ground too.
fn play(session: *Session, frames: usize) void {
    for (0..frames) |_| {
        _ = session.pump();
        _ = session.advance(1.0 / 60.0);
    }
}

test "behaviour ground_made_anew: ground whose seed a script changes looks and holds things up as before in a game of 1.0.0, as it did, and as the new ground once that is on" {
    const device = try headless.sharedDevice();
    for ([_]?[]const u8{ null, "\"1.0.0\"", "\"1.0.0\"" }, [_]?[]const u8{ null, null, "{\"ground_made_anew\":true}" }, [_]bool{ true, false, true }) |engine, block, is_anew| {
        errdefer std.debug.print("[ground] a game of {s}, {s}\n", .{ engine orelse "this version", block orelse "nothing turned" });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        defer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        {
            // Before it is opened: a file the watcher reports while the game plays is somebody's edit,
            // and an edit makes the ground anew in every game.
            defer project.deinit();
            if (engine) |version| try project.setManifestKey(allocator, "engine", version);
            if (block) |said| try project.setManifestKey(allocator, behaviour.key, said);
            try project.writeFile("scripts/season.lua",
                \\function on_update(self, dt)
                \\  self.state.ticks = (self.state.ticks or 0) + 1
                \\  if self.state.ticks == 30 then self:set("TerrainVolume", { seed = 9 }) end
                \\end
            );
            // One chunk of one material: nothing hangs on the order in which several are built, or
            // on a material that only one of the two grounds has.
            try project.writeFile("assets/plain.gen.json",
                \\{"surface": "hills", "materials": ["#3f7a34"], "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.06, "octaves": 3}]}
            );
        }
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        const ground = try ops.spawn(.{ .name = "Ground", .components_json = "{\"Transform\":{},\"TerrainVolume\":{\"size\":[32,16,32],\"resolution\":32,\"detail\":0,\"max_height\":6,\"graph\":\"assets/plain.gen.json\"},\"Script\":{\"path\":\"scripts/season.lua\"}}" });
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.chunk_source = &session.procgen.registry;

        try ops.setPlayState(.playing);
        play(session, 10);
        const before = try Seen.of(&renderer, session);
        defer before.deinit();
        play(session, 40);
        // The new ground is there in every game: its numbers, and what `zigame.planet` answers.
        try std.testing.expectEqual(other_seed, session.world.getComponent(ground, components.TerrainVolume).?.seed);
        try std.testing.expectEqual(other_seed, session.procgen.registry.get(ground).?.world.currentSpec().seed);
        const after = try Seen.of(&renderer, session);
        defer after.deinit();

        // In the stopped game an edit makes the ground anew, whatever is turned on.
        try ops.setPlayState(.stopped);
        session.flushProcgen(null);
        const stopped = try render(&renderer, &session.world);
        defer allocator.free(stopped);
        try reference_picture.expectSame(before.pixels, stopped);
        try ops.setComponent(.{ .entity = ground, .component = "TerrainVolume", .fields_json = "{\"seed\":9}" });
        session.flushProcgen(null);
        const edited = try render(&renderer, &session.world);
        defer allocator.free(edited);
        try ops.setPlayState(.playing);
        play(session, 10);
        const anew = try Seen.of(&renderer, session);
        defer anew.deinit();
        try reference_picture.expectSame(anew.pixels, edited);
        try before.expectOther(anew);
        try after.expectSame(if (is_anew) anew else before);
    }
}
