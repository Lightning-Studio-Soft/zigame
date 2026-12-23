//! What a world gives rays to meet (`gpu/trace_collect.zig`), on a real device.
//! A picture traced ray by ray is held against the one the renderer draws of the
//! same world: every shape, model, pose and piece of ground stands where it is
//! drawn. And what is told from frame to frame is what changed, and nothing else.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const trace_collect = @import("trace_collect.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const landscape = @import("../terrain/landscape.zig");
const planet = @import("../procgen/planet.zig");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const testing = std.testing;
const allocator = testing.allocator;
const Collector = trace_collect.Collector;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 192;
const height: u32 = 128;

fn collectorWith(options: trace_collect.Options) !Collector {
    const device = try headless.sharedDevice();
    return .init(allocator, device.device, device.queue, options);
}

/// One look at `world`, as a frame of `renderer` takes it.
fn look(collector: *Collector, renderer: *WorldRenderer, world: *const World, eye: [3]f32, whole: bool) !void {
    renderer.assets.pump();
    _ = try renderer.world_matrices.updateWith(world, null);
    _ = renderer.frame_arena.reset(.retain_capacity);
    try collector.collect(renderer, renderer.frame_arena.allocator(), world, eye, whole);
    try collector.scene.commit();
}

fn stand(world: *World, mesh: []const u8, transform: Transform, colour: [3]f32) !u32 {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, flat(colour));
    return entity;
}

/// A material that shows its colour, whatever the light.
fn flat(colour: [3]f32) components.MaterialComponent {
    var material = components.MaterialComponent{};
    material.unlit = true;
    material.base_color = .{ colour[0], colour[1], colour[2], 1 };
    return material;
}

/// Shares of a picture's pixels.
const Difference = struct {
    /// Something is there in one picture and nothing in the other.
    outline: f32,
    /// Another colour, or `outline`.
    colour: f32,
};

/// Where the traced picture shows something else than the drawn one.
fn differing(renderer: *WorldRenderer, world: *const World, view: world_renderer.EntityCamera) !Difference {
    const device = try headless.sharedDevice();
    const camera = view.camera();
    const drawn = try headless.renderToPixels(allocator, renderer, device.instance, world, camera, width, height, 0, null);
    defer allocator.free(drawn);
    const backdrop = drawn[0..3].*;

    var collector = try collectorWith(.{ .exact = true, .tile = 1024, .background = false });
    defer collector.deinit();
    try look(&collector, renderer, world, .{ view.pos[0], view.pos[1], view.pos[2] }, true);
    const inverse = zm.inverse(zm.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / @as(f32, height))));
    const rays = try allocator.alloc(support.Ray, width * height);
    defer allocator.free(rays);
    for (rays, 0..) |*ray, pixel| {
        const across = (@as(f32, @floatFromInt(pixel % width)) + 0.5) / width * 2 - 1;
        const down = 1 - (@as(f32, @floatFromInt(pixel / width)) + 0.5) / height * 2;
        const from = projected(inverse, .{ across, down, 0 });
        const to = projected(inverse, .{ across, down, 0.5 });
        ray.* = .{ .origin = from, .direction = .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] } };
    }
    const answers = try support.ask(allocator, &collector.scene, rays, support.Wanted.fronts);
    defer allocator.free(answers);
    var outline: usize = 0;
    var wrong: usize = 0;
    var there: usize = 0;
    for (answers, 0..) |answer, pixel| {
        const shown = drawn[pixel * 4 ..][0..3];
        there += @intFromBool(answer.met());
        if (answer.met() == std.mem.eql(u8, shown, &backdrop)) {
            outline += 1;
            wrong += 1;
            continue;
        }
        if (!answer.met()) continue;
        for (answer.glow, shown) |lane, byte| {
            // The drawn picture is as a screen takes it.
            if (@abs(std.math.pow(f32, lane, 1.0 / 2.2) - @as(f32, @floatFromInt(byte)) / 255) > 0.06) {
                wrong += 1;
                break;
            }
        }
    }
    try testing.expect(there > width * height / 8);
    const pixels: f32 = width * height;
    return .{ .outline = @as(f32, @floatFromInt(outline)) / pixels, .colour = @as(f32, @floatFromInt(wrong)) / pixels };
}

fn projected(inverse: math.Mat, at: [3]f32) [3]f32 {
    const point: [4]f32 = zm.mul(math.vec4(at[0], at[1], at[2], 1), inverse);
    return .{ point[0] / point[3], point[1] / point[3], point[2] / point[3] };
}

test "trace_collect: every built-in shape is met where it is drawn, in its colour" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try stand(&world, "plane", .{}, .{ 0.2, 0.2, 0.25 });
    const turned = Transform.ident.withRotation(math.normalize3(math.vec3(1, 2, 0.5)), 0.8);
    const cube = try stand(&world, "cube", movedTo(turned, math.vec3(-1.6, 1, 0)), .{ 0.9, 0.1, 0.1 });
    _ = try stand(&world, "sphere", movedTo(turned, math.vec3(0, 0.8, 0.5)), .{ 0.1, 0.9, 0.1 });
    _ = try stand(&world, "cylinder", movedTo(turned, math.vec3(1.6, 1, 0)), .{ 0.1, 0.1, 0.9 });
    _ = try stand(&world, "cone", movedTo(turned, math.vec3(-0.8, 0.8, 1.8)), .{ 0.9, 0.9, 0.1 });
    _ = try stand(&world, "torus", movedTo(turned, math.vec3(1, 0.7, 1.9)), .{ 0.9, 0.1, 0.9 });
    // A child stretched by its parent, one that isn't shown and one seen through.
    const child = try stand(&world, "cube", .{ .position = math.vec3(0, 1, 0), .scale = math.vec3(0.4, 0.8, 0.4) }, .{ 0.1, 0.9, 0.9 });
    try world.setParent(child, cube);
    const hidden = try stand(&world, "cube", .{ .position = math.vec3(0, 2.5, 0), .scale = @splat(3) }, .{ 1, 1, 1 });
    world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0.5, 3.4, 5.6), math.vec3(0, 0.7, 0.4));
    // Edges alone: a pixel's centre on one side or the other.
    try testing.expect((try differing(&renderer, &world, view)).colour < 0.002);
}

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

const Project = struct {
    tmp: testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Project {
        var project: Project = .{ .tmp = testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(testing.io, "assets");
        try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/fox.glb", .data = fox_bytes });
        return project;
    }

    fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }
};

fn foxIn(world: *World, clip: ?[]const u8, time: f32) !u32 {
    const fox = try stand(world, "assets/fox.glb", .{ .position = math.vec3(0.2, 0, 0), .scale = @splat(0.02) }, .{ 1, 1, 1 });
    if (clip) |name| {
        var animator = components.Animator{ .playing = false, .loop = true, .time = time };
        animator.setClip(name);
        try world.setComponent(fox, components.Animator, animator);
    }
    return fox;
}

test "trace_collect: a character is met in the pose and the picture it is drawn in" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var project = try Project.init();
    defer project.tmp.cleanup();
    renderer.setAssetRoot(project.root());
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(1.4, 1.1, 2.0), math.vec3(0, 0.6, -0.3));
    for ([_]?f32{ null, 0.2, 0.45 }) |time| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try foxIn(&world, if (time == null) null else "Run", time orelse 0);
        const share = try differing(&renderer, &world, view);
        try testing.expect(share.outline < 0.002);
        // Its picture is drawn from smaller levels, which blur where colours meet.
        try testing.expect(share.colour < 0.025);
    }
}

test "trace_collect: light meets a running character as boxes around its joints" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var project = try Project.init();
    defer project.tmp.cleanup();
    renderer.setAssetRoot(project.root());
    var world = World.init(allocator);
    defer world.deinit();
    const fox = try foxIn(&world, "Run", 0.2);
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    try look(&collector, &renderer, &world, .{ 0, 1, 3 }, true);
    const parts = collector.renderers.items[fox].parts.items;
    try testing.expect(parts.len >= 6 and parts.len <= 28);
    // They hold the skin in that very pose: half of it inside a ball, and next
    // to none past the corner of the box the ball stands for.
    var skin = try collectorWith(.{ .exact = true, .background = false });
    defer skin.deinit();
    try look(&skin, &renderer, &world, .{ 0, 1, 3 }, true);
    const part = skin.renderers.items[fox].parts.items[0];
    var outside: usize = 0;
    var inside: usize = 0;
    var corners: usize = 0;
    for (part.mesh.built.?.shapes()) |*shape| {
        const at: [4]f32 = zm.mul(math.vec4(shape.corner[0], shape.corner[1], shape.corner[2], 1), renderer.world_matrices.worldOf(fox));
        corners += 1;
        var nearest: f32 = 10;
        for (parts) |*limb| {
            const local: [4]f32 = zm.mul(math.vec4(at[0], at[1], at[2], 1), zm.inverse(math.mul(limb.local, renderer.world_matrices.worldOf(fox))));
            nearest = @min(nearest, @sqrt(local[0] * local[0] + local[1] * local[1] + local[2] * local[2]));
        }
        inside += @intFromBool(nearest < 0.55);
        outside += @intFromBool(nearest > 0.8);
    }
    try testing.expect(inside * 2 > corners);
    try testing.expect(outside * 50 < corners);
    // It runs on: the same boxes elsewhere, and no mesh built for it.
    const before = collector.scene.boxOf(parts[2].id).?;
    const meshes = collector.scene.meshes.count();
    collector.scene.changed_all = false;
    world.getComponentMut(fox, components.Animator).?.time = 0.5;
    try look(&collector, &renderer, &world, .{ 0, 1, 3 }, false);
    try testing.expect(!std.meta.eql(before, collector.scene.boxOf(parts[2].id).?));
    try testing.expectEqual(meshes, collector.scene.meshes.count());
    try testing.expect(collector.scene.changes.items.len > 0);
}

test "trace_collect: ground from noise is met where it is drawn, and light builds it off the frame" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const land = try world.createEntity();
    try world.setComponent(land, Transform, .{});
    try world.setComponent(land, components.Terrain, .{ .size = 60, .resolution = 48, .height = 9 });
    try world.setComponent(land, components.MaterialComponent, flat(.{ 0.1, 0.8, 0.2 }));
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(2, 14, 34), math.vec3(0, 0, 0));
    try testing.expect((try differing(&renderer, &world, view)).colour < 0.002);
}

test "trace_collect: a height map is met where it is drawn, in fewer triangles far away" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var map = try height_map.HeightMap.init(allocator, 513, try landscape.samples(allocator, 513, .{}));
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const land = try world.createEntity();
    try world.setComponent(land, Transform, .{ .position = math.vec3(3, -20, 1) });
    var terrain = components.Terrain{ .size = 1024, .height = 120 };
    terrain.setHeightmap("land.r16");
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
    try world.setComponent(land, components.MaterialComponent, flat(.{ 0.1, 0.8, 0.2 }));
    const scale = height_map.Scale.of(1024, 120);
    const ground = map.heightAt(scale, 0, 0).? - 20;
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(3, ground + 30, 1), math.vec3(200, ground, -260));
    view.far = 4000;
    try testing.expect((try differing(&renderer, &world, view)).colour < 0.005);

    // For light: the ground under the eye to the centimetre, the rest roughly,
    // in few triangles, a few tiles a frame until it is all there.
    var collector = try collectorWith(.{});
    defer collector.deinit();
    const eye = [3]f32{ 3, ground + 2, 1 };
    var looks: usize = 0;
    while (looks < 400) : (looks += 1) {
        try look(&collector, &renderer, &world, eye, false);
        try testing.expect(collector.pieces <= 6);
        if (!collector.behind and collector.scene.building() == 0) break;
        try collector.scene.finishBuilding(null);
    }
    try testing.expect(looks > 4 and looks < 400);
    try collector.scene.commit();
    const whole = 512 * 512 * 2;
    try testing.expect(collector.scene.triangleCount() < whole / 4);
    for ([_][2]f32{ .{ 5, -3 }, .{ -14, 8 }, .{ 200, 150 }, .{ -420, 390 } }, [_]f32{ 0.35, 0.35, 5, 9 }) |at, slack| {
        const hit = collector.scene.trace(.{ .origin = .{ at[0] + 3, 500, at[1] + 1 }, .direction = .{ 0, -1, 0 } }, 1e6) orelse return error.TestExpectedGround;
        try testing.expectApproxEqAbs(map.heightAt(scale, at[0], at[1]).? - 20, 500 - hit.hit.at, slack);
    }
    // Walking on keeps it whole all the way, and one mesh a place.
    for (0..40) |step| {
        try look(&collector, &renderer, &world, .{ 3 + @as(f32, @floatFromInt(step)) * 12, ground + 2, 1 }, false);
        try collector.scene.finishBuilding(null);
        const under = @as(f32, @floatFromInt(step)) * 12;
        try testing.expect(collector.scene.trace(.{ .origin = .{ 3 + under, 500, 1 }, .direction = .{ 0, -1, 0 } }, 1e6) != null);
    }
}

const hills_json =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3},
    \\  {"name": "biome", "kind": "biome", "rules": [{"id": 1, "height_min": 0.2}, {"id": 0}]}
    \\], "biome": "biome"}
;

test "trace_collect: a planet is met where it is drawn, and a hole dug in it is there for light" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.Planet, .{ .radius = 40, .max_height = 4, .resolution = 8, .detail = 3 });
    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    const graph = try planet.Graph.parse(allocator, hills_json);
    const instance = try registry.create(entity, graph, .{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 }, .{}, 1);
    instance.setFallbackMaterial("ground");
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.chunk_source = &registry;
    renderer.chunk_stream_on_render = true;
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 130, 0.01), math.vec3(0, 0, 0));
    view.far = 400;
    view.up = math.vec3(0, 0, -1);
    try testing.expect((try differing(&renderer, &world, view)).outline < 0.002);

    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const eye = [3]f32{ 0, 56, 0 };
    // Its fine chunks, for an eye this near.
    try instance.world.update(eye);
    try instance.world.flush();
    try look(&collector, &renderer, &world, eye, true);
    const down: @import("trace_bvh.zig").Ray = .{ .origin = .{ 0.1, 56, 0.1 }, .direction = .{ 0, -1, 0 } };
    const top = collector.scene.trace(down, 100).?.hit.at;
    collector.scene.changed_all = false;
    collector.scene.changes.clearRetainingCapacity();
    _ = try instance.world.edit(.{ .op = .dig, .shape = .sphere, .center = instance.world.surfacePoint(.{ 0, 1, 0 }), .radius = 3 });
    try instance.world.update(eye);
    try instance.world.flush();
    for (0..8) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expect(collector.scene.trace(down, 100).?.hit.at > top + 1.5);
    try testing.expect(collector.scene.changes.items.len > 0 and !collector.scene.changed_all);
}

test "trace_collect: a frame says what changed and nothing else" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const count = 1500;
    var ids: [count]u32 = undefined;
    for (&ids, 0..) |*id, number| {
        const along: f32 = @floatFromInt(number % 40);
        const across: f32 = @floatFromInt(number / 40);
        id.* = try stand(&world, "cube", .{ .position = math.vec3(along * 2, 0, across * 2) }, .{ 0.5, 0.5, 0.5 });
    }
    var collector = try collectorWith(.{});
    defer collector.deinit();
    const scene = &collector.scene;
    const eye = [3]f32{ 0, 2, 0 };
    // The first frame asks for the mesh; the cubes stand once it is there.
    try look(&collector, &renderer, &world, eye, false);
    try scene.finishBuilding(null);
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, count), scene.still.count + scene.moving.count);
    scene.changed_all = false;
    scene.changes.clearRetainingCapacity();
    for (0..4) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 0), scene.changes.items.len);
    try testing.expectEqual(@as(usize, 0), collector.unchecked);

    // One moves: where it was and where it is.
    world.getComponentMut(ids[700], Transform).?.position[1] = 5;
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 2), scene.changes.items.len);
    try testing.expectApproxEqAbs(@as(f32, 5.5), scene.changes.items[1].box.max[1], 1e-4);
    scene.changes.clearRetainingCapacity();
    // One is repainted: seen within a few frames of so many.
    world.getComponentMut(ids[1400], components.MaterialComponent).?.base_color = .{ 1, 0, 0, 1 };
    for (0..3) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 1), scene.changes.items.len);
    scene.changes.clearRetainingCapacity();
    // Who goes, comes, or is somebody else now with the same number is seen at once.
    world.destroyEntity(ids[3]);
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, count - 1), scene.still.count + scene.moving.count);
    ids[3] = try stand(&world, "cube", .{ .position = math.vec3(0, 9, 0) }, .{ 0.5, 0.5, 0.5 });
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, count), scene.still.count + scene.moving.count);
    world.destroyEntity(ids[3]);
    try testing.expectEqual(ids[3], try stand(&world, "plane", .{ .position = math.vec3(0, 7, 0) }, .{ 0.5, 0.5, 0.5 }));
    const cube = collector.renderers.items[ids[3]].parts.items[0].mesh;
    try look(&collector, &renderer, &world, eye, false);
    try scene.finishBuilding(null);
    for (0..2) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expect(collector.renderers.items[ids[3]].parts.items[0].mesh != cube);
    try testing.expectEqual(@as(usize, count), scene.still.count + scene.moving.count);
    // Who hides or shows itself, within the frames it takes to go through so many.
    for (0..7) |number| for ([_]bool{ false, true }) |visible| {
        world.getComponentMut(ids[100 + 200 * number], components.MeshRenderer).?.visible = visible;
        for (0..2) |_| try look(&collector, &renderer, &world, eye, false);
        try testing.expectEqual(@as(usize, count) - @intFromBool(!visible), scene.still.count + scene.moving.count);
    };
}

test "trace_collect: another mesh is there as soon as it is built, whatever else happens" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const thing = try stand(&world, "cube", .{}, .{ 0.5, 0.5, 0.5 });
    var collector = try collectorWith(.{});
    defer collector.deinit();
    const eye = [3]f32{ 0, 2, 5 };
    try look(&collector, &renderer, &world, eye, false);
    try collector.scene.finishBuilding(null);
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(1, collector.scene.still.count + collector.scene.moving.count);

    world.getComponentMut(thing, components.MeshRenderer).?.setMesh("torus");
    // The cube stands in for it, and then nothing is written any more.
    try look(&collector, &renderer, &world, eye, false);
    const cube = collector.renderers.items[thing].parts.items[0].mesh;
    try collector.scene.finishBuilding(null);
    for (0..3) |_| try look(&collector, &renderer, &world, eye, false);
    const torus = collector.renderers.items[thing].parts.items[0].mesh;
    try testing.expect(torus != cube and torus.ready());
    try testing.expectEqual(1, collector.scene.still.count + collector.scene.moving.count);

    // A still picture looks once.
    world.getComponentMut(thing, components.MeshRenderer).?.setMesh("cone");
    try look(&collector, &renderer, &world, eye, true);
    const cone = collector.renderers.items[thing].parts.items[0].mesh;
    try testing.expect(cone != torus and cone.ready());
}

test "trace_collect: a skin's small joints go to the nearest large one, and none is left out" {
    var vertices: [90]mesh_mod.Vertex = undefined;
    var skins: [90]gltf.SkinVertex = undefined;
    var generator: std.Random.DefaultPrng = .init(4);
    const random = generator.random();
    for (&vertices, &skins, 0..) |*vertex, *skin, index| {
        // A long limb, one across it, and a finger at the second one's end.
        const joint = index % 3;
        const share = random.float(f32);
        const at: [3]f32 = switch (joint) {
            0 => .{ 0, share, 0 },
            1 => .{ share, 1, 0 },
            else => .{ 1 + share * 0.05, 1, 0.02 },
        };
        vertex.* = .{ .px = at[0], .py = at[1], .pz = at[2], .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 };
        skin.* = .{ .joints = .{ @intCast(joint), 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } };
    }
    const limbs = try trace_collect.limbsOf(allocator, &vertices, &skins, 3);
    defer allocator.free(limbs);
    try testing.expectEqual(@as(usize, 2), limbs.len);
    for (vertices) |vertex| {
        for (limbs) |limb| {
            const inside = @abs(vertex.px - limb.centre[0]) <= limb.half[0] + 1e-4 and @abs(vertex.py - limb.centre[1]) <= limb.half[1] + 1e-4 and @abs(vertex.pz - limb.centre[2]) <= limb.half[2] + 1e-4;
            if (inside) break;
        } else return error.TestVertexLeftOut;
    }
}

fn movedTo(transform: Transform, position: math.Vec) Transform {
    var moved = transform;
    moved.position = position;
    return moved;
}
