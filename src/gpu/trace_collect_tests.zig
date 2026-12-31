//! What a world gives rays to meet (`gpu/trace_collect.zig`), on a real device.
//! A picture traced ray by ray is held against the one the renderer draws of the
//! same world: every shape, model, pose and piece of ground stands where it is
//! drawn. And what is told from frame to frame is what changed, and nothing else.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const trace_collect = @import("trace_collect.zig");
const trace_scene = @import("trace_scene.zig");
const world_renderer = @import("world_renderer.zig");
const Cloths = @import("../cloth/cloth.zig").Cloths;
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const landscape = @import("../terrain/landscape.zig");
const planet = @import("../procgen/planet.zig");
const terrain_window = @import("../procgen/terrain_window.zig");
const glb_writer = @import("../assets/glb_writer.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const gltf = @import("../assets/gltf.zig");
const BodyPose = @import("../animation/body_pose.zig").BodyPose;
const animation = @import("../animation/animation.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const morph_pass = @import("morph_pass.zig");
const Movers = @import("light_movers.zig");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const steady_memory = @import("../util/steady_memory.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;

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
    // With its neck turned by hand, and with its hip where a fall has it.
    for ([_]bool{ false, true }) |falls| {
        var world = World.init(allocator);
        defer world.deinit();
        const fox = try foxIn(&world, "Run", 0.2);
        if (falls) {
            const hip = 4;
            var body: BodyPose = .{ .count = 1, .rocked = 1 };
            body.bones[0] = hip;
            body.rocks[0] = .{ 0, 0, 1.2 };
            try world.setComponent(fox, BodyPose, body);
        } else {
            var posed: components.PosedBones = .{};
            try posed.set("b_Neck_04", .{ .turn = .{ 70, 0, 0 } }, 0);
            try world.setComponent(fox, components.PosedBones, posed);
        }
        const share = try differing(&renderer, &world, view);
        errdefer std.debug.print("a fox that {s}: {d:.4} of the picture is another outline, {d:.4} another colour\n", .{ if (falls) "falls" else "has its neck turned", share.outline, share.colour });
        try testing.expect(share.outline < 0.002);
        try testing.expect(share.colour < 0.025);
    }
}

test "trace_collect: a face is met in the shapes it is drawn in, whoever moves them, with a skin and without" {
    const device = try headless.sharedDevice();
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0.5, 1.2, 1.8), math.vec3(0, 1, 0));
    for ([_]bool{ true, false }) |skinned| {
        var folder = testing.tmpDir(.{});
        defer folder.cleanup();
        try folder.dir.createDirPath(testing.io, "assets");
        const model = try face_fixture.glb(allocator, .{ .shapes = 200, .skinned = skinned });
        defer allocator.free(model);
        try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/face.glb", .data = model });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
        // The graphics card moves the vertices that are drawn, or the processor.
        for ([_]morph_pass.Way{ .card, .processor }) |way| {
            var renderer = WorldRenderer.init(allocator, device.device, device.queue);
            defer renderer.deinit();
            renderer.setAssetRoot(root);
            renderer.morphs.way = way;
            var world = World.init(allocator);
            defer world.deinit();
            const head = try stand(&world, "assets/face.glb", Transform.ident, .{ 0.2, 0.7, 0.9 });
            var rest = components.BlendShapes{};
            const quiet = try outlineOf(&renderer, &world, view);
            defer allocator.free(quiet);
            // Shapes on all sides of it, past the 64th as well, and one for this picture alone.
            var name: [16]u8 = undefined;
            for (0..20) |index| try rest.set(face_fixture.nameOf(&name, index * 9 + 4), 1);
            try world.setComponent(head, components.BlendShapes, rest);
            var shown = animation.shown_shapes.ShownShapes{};
            for (0..6) |index| try shown.worn.set(face_fixture.nameOf(&name, index * 30 + 11), 1.5);
            try world.setComponent(head, animation.shown_shapes.ShownShapes, shown);
            const worn = try outlineOf(&renderer, &world, view);
            defer allocator.free(worn);
            var moved: usize = 0;
            for (quiet, worn) |before, after| moved += @intFromBool(before != after);
            const share = try differing(&renderer, &world, view);
            errdefer std.debug.print("a face {s} a skin, moved by the {t}: {d:.4} of the picture is another outline; its shapes move {d} pixels of it\n", .{ if (skinned) "with" else "without", way, share.outline, moved });
            // They are to be seen, or this shows nothing.
            try testing.expect(moved > width * height / 100);
            try testing.expect(share.outline < 0.002);
        }
    }
}

/// Which pixels show something.
fn outlineOf(renderer: *WorldRenderer, world: *const World, view: world_renderer.EntityCamera) ![]bool {
    const device = try headless.sharedDevice();
    const drawn = try headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, 0, null);
    defer allocator.free(drawn);
    const shows = try allocator.alloc(bool, width * height);
    for (shows, 0..) |*one, pixel| one.* = !std.mem.eql(u8, drawn[pixel * 4 ..][0..3], drawn[0..3]);
    return shows;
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
    // Exported again it has the new file's limbs, and nobody keeps the old one's.
    const count = parts.len;
    renderer.invalidateAsset("assets/fox.glb");
    try look(&collector, &renderer, &world, .{ 0, 1, 3 }, false);
    try testing.expectEqual(count, collector.renderers.items[fox].parts.items.len);
    try testing.expectEqual(1, collector.bodies.count());
    var bodies = collector.bodies.valueIterator();
    try testing.expectEqual(renderer.assets.mesh("assets/fox.glb").?.load, bodies.next().?.load);
}

/// Another fox that runs on the spot, behind the first one.
fn runBeside(world: *World, number: usize) !void {
    const other = try foxIn(world, "Run", 0.2);
    world.getComponentMut(other, Transform).?.position = math.vec3(@as(f32, @floatFromInt(number % 6)) * 3 - 7, 0, -4 - 3 * @as(f32, @floatFromInt(number / 6)));
}

test "trace_collect: a character that sets off goes the way it went, and one that is put there or painted goes nowhere" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.tmp.cleanup();
    // In a crowd not everybody comes into their pose in every picture: more of them come at once here, and are painted, than do.
    for ([_]usize{ 0, 40 }) |others| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(project.root());
        var world = World.init(allocator);
        defer world.deinit();
        const fox = try foxIn(&world, "Run", 0.2);
        for (0..others / 2) |number| try runBeside(&world, number);
        var collector = try collectorWith(.{ .background = true });
        defer collector.deinit();
        var movers = Movers{};
        const eye = [3]f32{ 0, 1, 3 };
        for (0..16) |picture| {
            if (picture == 5) for (others / 2..others + 1) |number| try runBeside(&world, number);
            if (picture == 10) for (world.entitiesWith(components.MeshRenderer)) |one| try world.setComponent(one, components.MaterialComponent, flat(.{ 1, 0.2, 0.2 }));
            try look(&collector, &renderer, &world, eye, picture < 3);
            movers.follow(&collector.scene, eye);
            if (movers.all().len == 0) continue;
            std.debug.print("in picture {d}, with {d} others, somebody goes {any}\n", .{ picture, others, movers.all()[0].way });
            return error.TestUnexpectedResult;
        }
        // Five centimetres in a picture, while it runs: they go from where each limb was in the picture before, and not from where one
        // was that had come along and wasn't in its pose yet.
        const parts = collector.renderers.items[fox].parts.items;
        var were: [32][4]f32 = undefined;
        for (parts, were[0..parts.len]) |*part, *was| was.* = collector.scene.instances.items[part.id].matrix[3];
        world.getComponentMut(fox, Transform).?.position[2] += 0.05;
        world.getComponentMut(fox, components.Animator).?.time += 0.016;
        try look(&collector, &renderer, &world, eye, false);
        movers.follow(&collector.scene, eye);
        try testing.expect(movers.all().len > 0);
        for (parts, were[0..parts.len]) |*part, was| {
            for (collector.scene.bodyOf(part.id).?.from, was[0..3]) |from, lane| try testing.expectApproxEqAbs(lane, from, 1.0e-4);
        }
    }
}

test "trace_collect: a character that wears glass has its other parts in their pose" {
    const device = try headless.sharedDevice();
    var whole: [16]math.Mat = undefined;
    var count: usize = 0;
    // A head, whose limbs come first, and a band around it. Light goes by the one that is glass.
    for ([_]?usize{ null, 0, 1 }) |glass| {
        var folder = testing.tmpDir(.{});
        defer folder.cleanup();
        try folder.dir.createDirPath(testing.io, "assets");
        const model = try face_fixture.glb(allocator, .{ .shapes = 2, .band = true });
        defer allocator.free(model);
        try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/face.glb", .data = model });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(buffer[0..try folder.dir.realPath(testing.io, &buffer)]);
        var world = World.init(allocator);
        defer world.deinit();
        const face = try world.createEntity();
        try world.setComponent(face, Transform, .{});
        var wears = components.MeshRenderer{};
        wears.setMesh("assets/face.glb");
        try world.setComponent(face, components.MeshRenderer, wears);
        var animator = components.Animator{ .playing = false, .loop = true, .time = 0.5 };
        animator.setClip("Turn");
        try world.setComponent(face, components.Animator, animator);
        var collector = try collectorWith(.{ .background = true });
        defer collector.deinit();
        const asset = for (0..500) |_| {
            renderer.assets.pump();
            if (renderer.assets.mesh("assets/face.glb")) |loaded| break loaded;
            std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
        } else return error.NeverLoaded;
        if (glass) |number| @constCast(&asset.model.materials[number]).layers.transmission = 1;
        for (0..5) |picture| try look(&collector, &renderer, &world, .{ 0, 1, 3 }, picture < 3);
        const group = &collector.renderers.items[face];
        const parts = group.parts.items;
        errdefer std.debug.print("part {any} is glass, {d} of {d} limbs are there\n", .{ glass, parts.len, count });
        // It isn't put into its pose in every picture past those whose turn it is.
        try testing.expect(!group.rests);
        if (glass == null) {
            count = parts.len;
            for (parts, whole[0..count]) |*part, *place| place.* = part.local;
            continue;
        }
        try testing.expect(parts.len > 0 and parts.len < count);
        const same = if (glass.? == 0) whole[count - parts.len .. count] else whole[0..parts.len];
        for (parts, same) |*part, place| {
            for (part.local, place) |row, other| for (@as([4]f32, row), @as([4]f32, other)) |lane, wanted| try testing.expectApproxEqAbs(wanted, lane, 1.0e-4);
        }
    }
}

test "trace_collect: a character that glows throws the light of all of it, not of each limb by itself" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var project = try Project.init();
    defer project.tmp.cleanup();
    renderer.setAssetRoot(project.root());
    var world = World.init(allocator);
    defer world.deinit();
    const fox = try foxIn(&world, "Run", 0.2);
    try world.setComponent(fox, components.MaterialComponent, .{ .emissive = .{ 1, 0.6, 0.3, 1 }, .emissive_strength = 4 });
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const stood = world.getComponent(fox, Transform).?.scale;
    var last: f32 = 0;
    for (0..12) |step| {
        const larger = std.math.pow(f32, 1.6, @as(f32, @floatFromInt(step)) - 6);
        world.getComponentMut(fox, Transform).?.scale = stood * @as(math.Vec, @splat(larger));
        try look(&collector, &renderer, &world, .{ 0, 1, 3 }, true);
        const parts = collector.renderers.items[fox].parts.items;
        const first = collector.scene.instances.items[parts[0].id].throws;
        for (parts) |*part| try testing.expectApproxEqAbs(first, collector.scene.instances.items[part.id].throws, 0.1);
        if (step == 0) try testing.expectEqual(@as(f32, 0), first);
        try testing.expect(first >= last);
        last = first;
    }
    try testing.expectEqual(@as(f32, 1), last);
}

const sheet_side = 40;

/// Where a column or a row of the sheet's corners is.
fn onSheet(corner: usize) f32 {
    return (@as(f32, @floatFromInt(corner)) / sheet_side - 0.5) * 4;
}

/// A model of 1,681 corners, a sheet 4 metres wide, with one of them a metre up.
fn sheetWith(peak: [2]usize) ![]u8 {
    const across = sheet_side + 1;
    var positions: [across * across][3]f32 = undefined;
    const normals: [across * across][3]f32 = @splat(.{ 0, 1, 0 });
    for (&positions, 0..) |*position, corner| {
        position.* = .{ onSheet(corner % across), 0, onSheet(corner / across) };
    }
    positions[peak[1] * across + peak[0]][1] = 1;
    var indices: [sheet_side * sheet_side * 6]u32 = undefined;
    for (0..sheet_side * sheet_side) |square| {
        const corner: u32 = @intCast(square / sheet_side * across + square % sheet_side);
        indices[square * 6 ..][0..6].* = .{ corner, corner + across, corner + 1, corner + 1, corner + across, corner + across + 1 };
    }
    return glb_writer.encode(allocator, &.{
        .nodes = &.{.{ .name = "sheet", .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{ .name = "sheet", .primitives = &.{.{ .positions = &positions, .normals = &normals, .indices = &indices }} }},
    });
}

test "trace_collect: a model exported again is another one, however little of it changed" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var project = try Project.init();
    defer project.tmp.cleanup();
    renderer.setAssetRoot(project.root());
    var world = World.init(allocator);
    defer world.deinit();
    _ = try stand(&world, "assets/sheet.glb", .{}, .{ 0.5, 0.5, 0.5 });
    var collector = try collectorWith(.{});
    defer collector.deinit();
    for ([_][2]usize{ .{ 4, 1 }, .{ 17, 9 }, .{ 23, 30 }, .{ 36, 38 } }) |peak| {
        const file = try sheetWith(peak);
        defer allocator.free(file);
        try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/sheet.glb", .data = file });
        renderer.invalidateAsset("assets/sheet.glb");
        for (0..3) |_| {
            try look(&collector, &renderer, &world, .{ 0, 2, 0 }, false);
            collector.scene.finishBuilding(null);
        }
        try look(&collector, &renderer, &world, .{ 0, 2, 0 }, false);
        // Beside the peak's own edges.
        const from = [3]f32{ onSheet(peak[0]) + 0.002, 5, onSheet(peak[1]) + 0.001 };
        const met = collector.scene.trace(.{ .origin = from, .direction = .{ 0, -1, 0 } }, 100) orelse return error.TestExpectedSheet;
        try testing.expectApproxEqAbs(@as(f32, 4), met.hit.at, 0.1);
    }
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

/// A kilometre of ground from `map`, its middle at `place`.
fn landIn(world: *World, map: *const height_map.HeightMap, place: math.Vec) !void {
    const land = try world.createEntity();
    try world.setComponent(land, Transform, .{ .position = place });
    var terrain = components.Terrain{ .size = 1024, .height = 120 };
    terrain.setHeightmap("land.r16");
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = map, .id = 1 });
    try world.setComponent(land, components.MaterialComponent, flat(.{ 0.1, 0.8, 0.2 }));
}

test "trace_collect: a height map is met where it is drawn, in fewer triangles far away" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var map = try height_map.HeightMap.init(allocator, 513, try landscape.samples(allocator, 513, .{}));
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try landIn(&world, &map, math.vec3(3, -20, 1));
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
        collector.scene.finishBuilding(null);
    }
    try testing.expect(looks > 4 and looks < 400);
    try collector.scene.commit();
    const whole = 512 * 512 * 2;
    try testing.expect(collector.scene.triangleCount() < whole / 4);
    for ([_][2]f32{ .{ 5, -3 }, .{ -14, 8 }, .{ 200, 150 }, .{ -420, 390 } }, [_]f32{ 0.35, 0.35, 5, 9 }) |at, slack| {
        const hit = collector.scene.trace(.{ .origin = .{ at[0] + 3, 500, at[1] + 1 }, .direction = .{ 0, -1, 0 } }, 1e6) orelse return error.TestExpectedGround;
        try testing.expectApproxEqAbs(map.heightAt(scale, at[0], at[1]).? - 20, 500 - hit.hit.at, slack);
    }
}

/// Whether rays meet ground in the middle of each of the 256 smallest tiles that
/// `landIn` around the world's middle may be covered with.
fn isWhole(land: *const trace_scene.TraceScene) bool {
    for (0..16) |row| for (0..16) |column| {
        const at = [2]f32{ (@as(f32, @floatFromInt(column)) - 7.5) * 64, (@as(f32, @floatFromInt(row)) - 7.5) * 64 };
        for (0..land.instances.items.len) |id| {
            const box = land.boxOf(@intCast(id)) orelse continue;
            if (box.min[0] < at[0] and at[0] < box.max[0] and box.min[2] < at[1] and at[1] < box.max[2]) break;
        } else return false;
    };
    return true;
}

/// The scene holds as much as that of somebody who looks for the first time.
fn expectNothingLeftOver(collector: *const Collector, renderer: *WorldRenderer, world: *const World, eye: [3]f32) !void {
    var fresh = try collectorWith(.{});
    defer fresh.deinit();
    try look(&fresh, renderer, world, eye, true);
    try testing.expectEqual(fresh.scene.instanceCount(), collector.scene.instanceCount());
}

test "trace_collect: ground that is run over has no hole in it, however long the next pieces take" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var map = try height_map.HeightMap.init(allocator, 513, try landscape.samples(allocator, 513, .{}));
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try landIn(&world, &map, math.vec3(0, 0, 0));
    var collector = try collectorWith(.{});
    defer collector.deinit();
    const scene = &collector.scene;
    // The tree of what stands still is made off the frame as well.
    scene.options.still_at_once = 56;
    var eye = [3]f32{ -240, 60, 1 };
    for (0..2) |_| {
        try look(&collector, &renderer, &world, eye, true);
        scene.finishBuilding(null);
    }
    try testing.expect(isWhole(scene));
    // Thirty metres a second at ten pictures a second, and nobody waits for a mesh.
    for (0..160) |step| {
        eye[0] += 3;
        // One picture of them is a film's: all is there for it, and nothing else.
        const filmed = step == 80;
        try look(&collector, &renderer, &world, eye, filmed);
        if (filmed) {
            try scene.commitWhole();
            try expectNothingLeftOver(&collector, &renderer, &world, eye);
        }
        try testing.expect(isWhole(scene));
    }
    // What the ground was covered with on the way goes once he stands.
    for (0..200) |_| {
        scene.finishBuilding(null);
        try look(&collector, &renderer, &world, eye, false);
        try testing.expect(isWhole(scene));
        if (!collector.behind) break;
    }
    try expectNothingLeftOver(&collector, &renderer, &world, eye);

    // In another world there is none of it from the first look on, though its own
    // ground takes some more.
    var next = World.init(allocator);
    defer next.deinit();
    _ = try next.createEntity();
    try landIn(&next, &map, math.vec3(0, 0, 0));
    try look(&collector, &renderer, &next, eye, false);
    try testing.expect(collector.behind and scene.instanceCount() <= 6);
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

/// A volume of red rock, 64 metres wide, set into the middle of the landscape of `landIn`.
fn rockIn(world: *World, registry: *planet.Registry, map: *const height_map.HeightMap, place: [3]f32) !*planet.Instance {
    const scale = height_map.Scale.of(1024, 120);
    const lift = map.heightAt(scale, 0, 0).?;
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1] + lift, place[2]) });
    const middle: f32 = @floatFromInt(map.quads() / 2);
    const window = try terrain_window.Window.create(allocator, map, .{
        .opening = terrain_window.Opening.over(map.quads(), .{ middle, middle }, .{ 32, 32 }).?,
        .corner = .{ -512, -512 },
        .step = scale.step(map),
        .unit = scale.unit(),
        .lift = -lift,
        .height = 60,
        .resolution = 16,
        .cell = 1,
    });
    errdefer window.destroy();
    const instance = try registry.create(entity, try levelGround(0), .{ .kind = .volume, .size = .{ 64, 60, 64 }, .max_height = 8, .lod_distance = 1.5, .window = window }, .{}, 1);
    instance.window = window;
    instance.terrain = world.entitiesWith(components.Terrain)[0];
    instance.setFallbackMaterial("#cc2010");
    return instance;
}

/// Look until rays meet all of it as it is now, a few pieces of ground a frame.
fn lookOn(collector: *Collector, renderer: *WorldRenderer, world: *const World, eye: [3]f32) !void {
    for (0..400) |_| {
        try look(collector, renderer, world, eye, false);
        if (!collector.behind and collector.scene.building() == 0) return;
    }
    return error.TestExpectedGround;
}

/// All of its chunks for an eye there, in its own space.
fn built(instance: *planet.Instance, eye: [3]f32) !void {
    try instance.world.update(eye);
    try instance.world.flush();
}

/// Flat ground at a share of the height it may have.
fn levelGround(comptime share: f32) !planet.Graph {
    return planet.Graph.parse(allocator, std.fmt.comptimePrint("{{\"surface\": \"level\", \"nodes\": [{{\"name\": \"level\", \"kind\": \"constant\", \"value\": {d}}}]}}", .{share}));
}

/// The first thing a ray meets straight down from the height of `from`.
const Below = struct { height: f32, colour: [3]f32 };

fn below(collector: *const Collector, from: [3]f32) !Below {
    const found = collector.scene.trace(.{ .origin = from, .direction = .{ 0, -1, 0 } }, 1e4) orelse return error.TestExpectedGround;
    return .{ .height = from[1] - found.hit.at, .colour = collector.scene.instances.items[found.instance].surface.base };
}

test "trace_collect: a volume set into a landscape is its ground for rays, and what was dug in it is open" {
    const device = try headless.sharedDevice();
    var map = try height_map.HeightMap.init(allocator, 513, try landscape.samples(allocator, 513, .{}));
    defer map.deinit();
    const scale = height_map.Scale.of(1024, 120);
    // With the landscape's one material, and with another that lies all over it.
    for ([_]bool{ false, true }) |rows| {
        var world = World.init(allocator);
        defer world.deinit();
        try landIn(&world, &map, math.vec3(3, -20, 1));
        if (rows) {
            var set = components.TerrainMaterials{};
            var row = components.GroundMaterial{};
            row.setMaterial("#2040c0");
            _ = set.add(row);
            try world.setComponent(world.entitiesWith(components.Terrain)[0], components.TerrainMaterials, set);
        }
        var registry = planet.Registry.init(allocator);
        defer registry.deinit();
        const rock = try rockIn(&world, &registry, &map, .{ 3, -20, 1 });
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.chunk_source = &registry;
        const lift = map.heightAt(scale, 0, 0).?;
        try built(rock, .{ 0, 2, 0 });

        var collector = try collectorWith(.{ .background = false });
        defer collector.deinit();
        const eye = [3]f32{ 3, lift - 18, 1 };
        try look(&collector, &renderer, &world, eye, true);
        // Nobody dug yet: the map's ground, in the landscape's colours, as beside the volume.
        const at = [2]f32{ 5, -3 };
        const from = [3]f32{ at[0] + 3, 500, at[1] + 1 };
        const ground = map.heightAt(scale, at[0], at[1]).? - 20;
        const untouched = try below(&collector, from);
        try testing.expectApproxEqAbs(ground, untouched.height, 0.35);
        try testing.expectEqual((try below(&collector, .{ 60, 500, 40 })).colour, untouched.colour);

        // Rays go down a hole, to its rock.
        _ = try rock.world.edit(.{ .op = .dig, .shape = .sphere, .center = .{ at[0], ground + 20 - lift, at[1] }, .radius = 6 });
        try built(rock, .{ 0, 2, 0 });
        try lookOn(&collector, &renderer, &world, eye);
        const dug = try below(&collector, from);
        try testing.expectApproxEqAbs(ground - 6, dug.height, 0.6);
        try testing.expect(dug.colour[0] > 4 * dug.colour[1]);

        // Without the volume the map is whole again.
        registry.remove(rock.entity);
        try lookOn(&collector, &renderer, &world, eye);
        try testing.expectApproxEqAbs(ground, (try below(&collector, from)).height, 0.35);
    }
}

test "trace_collect: voxel ground that is made anew is another one for rays, and the one before it for as long as that is drawn" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    const spec: planet.Spec = .{ .kind = .volume, .size = .{ 40, 24, 40 }, .max_height = 8, .resolution = 8, .detail = 3, .seamless = true };
    const eye = [3]f32{ 2, 6, 2 };
    const first = try registry.create(entity, try levelGround(0.2), spec, .{}, 1);
    try built(first, eye);
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.chunk_source = &registry;
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    try look(&collector, &renderer, &world, eye, true);
    const from = [3]f32{ 2, 20, 2 };
    try testing.expectApproxEqAbs(@as(f32, 1.6), (try below(&collector, from)).height, 0.1);

    // Every version of it counts from the start.
    const second = try registry.create(entity, try levelGround(0.5), spec, .{}, 2);
    try built(second, eye);
    try lookOn(&collector, &renderer, &world, eye);
    try testing.expectApproxEqAbs(@as(f32, 4), (try below(&collector, from)).height, 0.1);

    // In a game of 1.0.0 what stands before the camera stays until it has left it.
    const before = planet.Registry.hold(second);
    const third = try registry.create(entity, try levelGround(0.2), spec, .{}, 3);
    try registry.goOnFrom(third, before, eye, 20);
    try built(third, eye);
    try lookOn(&collector, &renderer, &world, eye);
    try testing.expectApproxEqAbs(@as(f32, 4), (try below(&collector, from)).height, 0.1);
    registry.leaveBehind(third);
    try lookOn(&collector, &renderer, &world, eye);
    try testing.expectApproxEqAbs(@as(f32, 1.6), (try below(&collector, from)).height, 0.1);
}

test "trace_collect: houses on voxel ground that is made anew stand on it, not where the ones before stood" {
    const device = try headless.sharedDevice();
    const posts =
        \\{"size": [3, 3], "tile_size": 2, "placement": {"count": 4, "slope_max": 5},
        \\ "tiles": [{"name": "post", "sockets": ["o", "o", "o", "o"], "pieces": [{"mesh": "cube", "material": "#b5ad9c", "offset": [0, 1, 0], "scale": [1, 2, 1]}]}]}
    ;
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    // The allocator a released editor has: what is given back is the next one's.
    var registry = planet.Registry.init(std.heap.smp_allocator);
    defer registry.deinit();
    const spec: planet.Spec = .{ .kind = .volume, .size = .{ 40, 24, 40 }, .max_height = 8, .resolution = 8, .detail = 3, .seamless = true };
    const eye = [3]f32{ 2, 6, 2 };
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.chunk_source = &registry;
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const first = try registry.create(entity, try levelGround(0.2), spec, .{}, 1);
    try first.setTileSet(try planet.wfc.TileSet.parse(posts, allocator));
    try built(first, eye);
    try look(&collector, &renderer, &world, eye, true);
    const were = first.world.structures.?.pieces;
    try testing.expect(were.len > 0);
    const post = were[0].position;
    try testing.expectApproxEqAbs(post[1] + 1, (try below(&collector, .{ post[0], 20, post[2] })).height, 0.05);

    const second = try registry.create(entity, try levelGround(0.5), spec, .{}, 2);
    try second.setTileSet(try planet.wfc.TileSet.parse(posts, allocator));
    try built(second, eye);
    try lookOn(&collector, &renderer, &world, eye);
    const place = second.world.structures.?.pieces[0].position;
    try testing.expectApproxEqAbs(place[1] + 1, (try below(&collector, .{ place[0], 20, place[2] })).height, 0.05);
}

test "trace_collect: a curtain hangs in a traced picture, and bounced light passes through it" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var cloths = Cloths.init(allocator, testing.io);
    defer cloths.deinit();
    const curtain = try world.createEntity();
    try world.setComponent(curtain, Transform, .{ .position = math.vec3(0, 2, 0) });
    try world.setComponent(curtain, components.Cloth, .{ .cols = 8, .rows = 8, .width = 2, .height = 2 });
    try cloths.tick(&world, null, 1.0 / 60.0);
    for ([_]bool{ true, false }) |exact| {
        var collector = try collectorWith(.{ .exact = exact, .background = false });
        defer collector.deinit();
        try look(&collector, &renderer, &world, .{ 0, 1, 4 }, true);
        const met = collector.scene.trace(.{ .origin = .{ 0.1, 1.1, 4 }, .direction = .{ 0, 0, -1 } }, 100);
        try testing.expectEqual(exact, met != null);
        if (met) |curtained| try testing.expectApproxEqAbs(@as(f32, 4), curtained.hit.at, 0.1);
    }
}

test "trace_collect: clear glass is in the way of no light, and what only shows a little through is" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var project = try Project.init();
    defer project.tmp.cleanup();
    renderer.setAssetRoot(project.root());
    const glass = "{\"extensions\":{\"KHR_materials_transmission\":{\"transmissionFactor\":1}}}";
    const painted = "{\"extensions\":{\"KHR_materials_transmission\":{\"transmissionFactor\":1,\"transmissionTexture\":{\"index\":0}}}}";
    const cases = [_]struct { file: ?[]const u8 = null, material: ?components.MaterialComponent = null, there: usize }{
        .{ .material = .{ .transmission = 1 }, .there = 0 },
        .{ .material = .{ .transmission = 0.3 }, .there = 1 },
        // A bulb.
        .{ .material = .{ .transmission = 1, .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 4 }, .there = 1 },
        .{ .file = glass, .there = 0 },
        // The window in a wall of one material with it: the wall is there.
        .{ .file = painted, .there = 1 },
        .{ .file = painted, .material = .{ .transmission = 1, .keep_base = true }, .there = 0 },
        .{ .file = glass, .material = .{}, .there = 1 },
    };
    for (cases, 0..) |case, number| {
        var world = World.init(allocator);
        defer world.deinit();
        const pane = try stand(&world, if (case.file != null) "assets/pane.glb" else "cube", .{}, .{ 1, 1, 1 });
        if (case.material) |material| try world.setComponent(pane, components.MaterialComponent, material) else world.removeComponent(pane, components.MaterialComponent);
        if (case.file) |materials| {
            const file = try material_fixture.glb(allocator, .{ .materials = materials, .pictures = &.{material_fixture.Picture.solid(.{ 255, 255, 255, 255 })} });
            defer allocator.free(file);
            try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/pane.glb", .data = file });
            renderer.invalidateAsset("assets/pane.glb");
        }
        var collector = try collectorWith(.{});
        defer collector.deinit();
        for (0..4) |_| {
            try look(&collector, &renderer, &world, .{ 0, 2, 4 }, false);
            collector.scene.finishBuilding(null);
        }
        testing.expectEqual(case.there, collector.scene.still.count + collector.scene.moving.count) catch |err| {
            std.debug.print("trace_collect: pane {d}\n", .{number});
            return err;
        };
    }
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
    scene.finishBuilding(null);
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, count), scene.still.count + scene.moving.count);
    scene.changed_all = false;
    scene.changes.clearRetainingCapacity();
    for (0..4) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 0), scene.changes.items.len);
    try testing.expectEqual(@as(usize, 0), collector.waiting.items.len);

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
    // One begins to glow and one stops: how much light came or went is told.
    for ([_]f32{ 5, 0 }) |strength| {
        const paint = world.getComponentMut(ids[1400], components.MaterialComponent).?;
        paint.unlit = false;
        paint.emissive = .{ 1, 0.5, 0, 1 };
        paint.emissive_strength = strength;
        try look(&collector, &renderer, &world, eye, false);
        var glow: f32 = 0;
        for (scene.changes.items) |change| glow = @max(glow, change.glow);
        try testing.expectApproxEqAbs(@as(f32, 5), glow, 1e-3);
        scene.changes.clearRetainingCapacity();
    }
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
    scene.finishBuilding(null);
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

test "trace_collect: the glass of a lamp that comes on at dusk glows for light no sooner than it is drawn so" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere, .time_of_day = 12 });
    const lamp = try stand(&world, "sphere", .{ .position = math.vec3(0, 3, 0) }, .{ 0.5, 0.5, 0.5 });
    const glass = world.getComponentMut(lamp, components.MaterialComponent).?;
    glass.unlit = false;
    glass.emissive = .{ 1, 0.5, 0, 1 };
    glass.emissive_strength = 5;
    try world.setComponent(lamp, components.NightLight, .{});
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const scene = &collector.scene;
    const eye = [3]f32{ 0, 2, 0 };
    renderer.day = .of(&world);
    for (0..3) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 1), scene.still.count + scene.moving.count);
    scene.changed_all = false;
    scene.changes.clearRetainingCapacity();
    // Into the night, on through it, into the next day, and then nothing more dims it.
    for ([_]f32{ 23, 23, 12, 12 }, [_]f32{ 5, 0, 5, 0 }) |hour, told| {
        world.getComponentMut(sky, components.Environment).?.time_of_day = hour;
        renderer.day = .of(&world);
        for (0..2) |_| try look(&collector, &renderer, &world, eye, false);
        var glow: f32 = 0;
        for (scene.changes.items) |change| glow = @max(glow, change.glow);
        try testing.expectApproxEqAbs(told, glow, 1e-3);
        scene.changes.clearRetainingCapacity();
    }
    world.removeComponent(lamp, components.NightLight);
    for (0..2) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expect(scene.changes.items.len != 0);
}

test "trace_collect: a strip glows in a traced picture and throws no light on others, a panel in both, and what grows does by and by" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const lit = [3]f32{ 5, 2.5, 1 };
    const sizes = [_][3]f32{ .{ 4, 0.02, 0.02 }, .{ 0.6, 0.6, 0.01 }, .{ 1.2, 0.01, 0.01 }, .{ 0.2, 0.2, 0.2 } };
    var ids: [sizes.len]u32 = undefined;
    for (&ids, sizes, 0..) |*id, size, number| {
        id.* = try stand(&world, "cube", .{ .position = math.vec3(0, @floatFromInt(number * 2), 0), .scale = math.vec3(size[0], size[1], size[2]) }, .{ 0, 0, 0 });
        const paint = world.getComponentMut(id.*, components.MaterialComponent).?;
        paint.emissive = .{ lit[0], lit[1], lit[2], 1 };
        paint.unlit = false;
    }
    // The last is an unlit cube, whose colour is its glow.
    world.getComponentMut(ids[3], components.MaterialComponent).?.* = flat(.{ 1, 0.5, 0.2 });
    var rays: [sizes.len]support.Ray = undefined;
    for (&rays, 0..) |*ray, number| ray.* = .{ .origin = .{ 0, @floatFromInt(number * 2), 5 }, .direction = .{ 0, 0, -1 } };
    const eye = [3]f32{ 0, 2, 0 };
    for ([_]bool{ true, false }) |exact| {
        var collector = try collectorWith(.{ .exact = exact, .background = false });
        defer collector.deinit();
        try look(&collector, &renderer, &world, eye, true);
        const answers = try support.ask(allocator, &collector.scene, &rays, support.Wanted.nearest);
        defer allocator.free(answers);
        for (answers) |answer| try testing.expect(answer.met());
        for (answers[0].glow[0..3], answers[1].glow[0..3], answers[2].glow[0..3], lit) |strip, panel, tube, lane| {
            try testing.expectApproxEqAbs(if (exact) lane else 0, strip, 1e-3);
            try testing.expectApproxEqAbs(lane, panel, 1e-3);
            try testing.expectApproxEqAbs(if (exact) lane else 0, tube, 1e-3);
        }
        for (answers[3].glow[0..3], [3]f32{ 1, 0.5, 0.2 }) |found, lane| try testing.expectApproxEqAbs(if (exact) lane else 0, found, 1e-3);
        if (exact) continue;
        // The tube grows to 24 cm and shrinks again, half a centimetre a picture, and each time it is told how
        // much light came or went.
        const scene = &collector.scene;
        var before: f32 = 0;
        for (0..92) |step| {
            const wide = 1 + @as(f32, @floatFromInt(@min(step, 92 - step))) / 2;
            world.getComponentMut(ids[2], Transform).?.scale = math.vec3(1.2, wide * 0.01, wide * 0.01);
            scene.changed_all = false;
            scene.changes.clearRetainingCapacity();
            try look(&collector, &renderer, &world, eye, false);
            const now = try support.ask(allocator, scene, rays[2..3], support.Wanted.nearest);
            defer allocator.free(now);
            const glow = now[0].glow[0];
            try testing.expect(@abs(glow - before) < 0.35 * lit[0]);
            var told: f32 = 0;
            for (scene.changes.items) |change| told = @max(told, change.glow);
            try testing.expectApproxEqAbs(@max(glow, before), told, 1e-3);
            if (step == 46) try testing.expectApproxEqAbs(lit[0], glow, 1e-3);
            before = glow;
        }
        try testing.expectApproxEqAbs(@as(f32, 0), before, 1e-3);
    }
}

test "trace_collect: tiles of a floor throw their light together, and come on and go out one after another without a jump beside them" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const across = 5;
    var ids: [across * across]u32 = undefined;
    var rays: [across * across]support.Ray = undefined;
    for (&ids, &rays, 0..) |*id, *ray, number| {
        const at = [2]f32{ @as(f32, @floatFromInt(number % across)) * 0.2, @as(f32, @floatFromInt(number / across)) * 0.2 };
        id.* = try stand(&world, "cube", .{ .position = math.vec3(at[0], 0, at[1]), .scale = math.vec3(0.19, 0.02, 0.19) }, .{ 0, 0, 0 });
        const paint = world.getComponentMut(id.*, components.MaterialComponent).?;
        paint.unlit = false;
        paint.emissive = .{ 1, 0.5, 0.2, 1 };
        paint.emissive_strength = 0;
        ray.* = .{ .origin = .{ at[0], 4, at[1] }, .direction = .{ 0, -1, 0 } };
    }
    const eye = [3]f32{ 0, 2, 0 };
    var collector = try collectorWith(.{ .exact = false, .background = false });
    defer collector.deinit();
    try look(&collector, &renderer, &world, eye, true);
    const scene = &collector.scene;
    var before: [ids.len]f32 = @splat(0);
    const steps = 10;
    for ([_]bool{ true, false }) |comes| {
        for (0..ids.len * steps) |step| {
            const turn = step / steps;
            const part = @as(f32, @floatFromInt(step % steps + 1)) / steps;
            world.getComponentMut(ids[turn], components.MaterialComponent).?.emissive_strength = 8 * if (comes) part else 1 - part;
            scene.changed_all = false;
            scene.changes.clearRetainingCapacity();
            try look(&collector, &renderer, &world, eye, false);
            const answers = try support.ask(allocator, scene, &rays, support.Wanted.nearest);
            defer allocator.free(answers);
            var most: f32 = 0;
            for (answers, &before, 0..) |answer, *was, index| {
                const now = answer.glow[0];
                errdefer std.debug.print("tile {d} from {d:.3} to {d:.3} while tile {d} is at {d:.1} of its light\n", .{ index, was.*, now, turn, part });
                if (now != was.*) most = @max(most, now, was.*);
                try testing.expect(@abs(now - was.*) < 0.35 * 8);
                was.* = now;
            }
            var told: f32 = 0;
            for (scene.changes.items) |change| told = @max(told, change.glow);
            try testing.expect(told >= most - 1e-3);
        }
        // All of them on throw all they have, and none is left with light of its own.
        for (before) |glow| try testing.expectApproxEqAbs(@as(f32, if (comes) 8 else 0), glow, 1e-3);
    }
    // One alone is as small as it is.
    world.getComponentMut(ids[12], components.MaterialComponent).?.emissive_strength = 8;
    try look(&collector, &renderer, &world, eye, false);
    const alone = try support.ask(allocator, scene, rays[12..13], support.Wanted.nearest);
    defer allocator.free(alone);
    try testing.expectApproxEqAbs(@as(f32, 0), alone[0].glow[0], 1e-3);
}

test "trace_collect: a frame looks at what was written or moved, however much stands still" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var things: [2000]u32 = undefined;
    for (&things, 0..) |*thing, index| {
        thing.* = try stand(&world, "cube", .{ .position = math.vec3(@floatFromInt(index % 50 * 2), 0, @floatFromInt(index / 50 * 2)) }, .{ 0.5, 0.5, 0.5 });
    }
    const beside = try world.createNamedEntity("Beside");
    try world.setComponent(beside, Transform, .{});
    try world.setComponent(beside, components.Variables, .{});
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const eye = [3]f32{ 0, 2, 0 };
    for (0..3) |_| try look(&collector, &renderer, &world, eye, false);
    var looked = collector.looked;
    // What a game writes in every frame: a camera on its way, a count of a script's.
    for (0..3) |step| {
        world.getComponentMut(beside, Transform).?.position[0] = @floatFromInt(step + 1);
        world.getComponentMut(beside, components.Variables).?.* = .{};
        try look(&collector, &renderer, &world, eye, false);
    }
    try testing.expectEqual(looked, collector.looked);
    // One thing that moves is looked at once, and one that is painted when it is
    // heard of and when it is compared.
    world.getComponentMut(things[7], Transform).?.position[1] = 1;
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(looked + 1, collector.looked);
    looked = collector.looked;
    world.getComponentMut(things[8], components.MaterialComponent).?.base_color = .{ 1, 0, 0, 1 };
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(looked + 2, collector.looked);
    looked = collector.looked;
    // Which level a `Lod` shows hangs on where the camera is: those few are asked.
    try world.setComponent(things[9], components.Lod, .{});
    try look(&collector, &renderer, &world, eye, false);
    looked = collector.looked;
    for (0..3) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(looked + 3, collector.looked);
}

test "trace_collect: more painted at once than a frame compares is all there some frames later" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var things: [3000]u32 = undefined;
    for (&things, 0..) |*thing, index| {
        thing.* = try stand(&world, "cube", .{ .position = math.vec3(@floatFromInt(index % 50 * 2), 0, @floatFromInt(index / 50 * 2)) }, .{ 0.5, 0.5, 0.5 });
    }
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const eye = [3]f32{ 0, 2, 0 };
    for (0..4) |_| try look(&collector, &renderer, &world, eye, false);
    const scene = &collector.scene;
    scene.changes.clearRetainingCapacity();
    scene.changed_all = false;
    // While the first thing is painted anew in every frame, none of the others is kept waiting for good.
    for (things) |thing| world.getComponentMut(thing, components.MaterialComponent).?.base_color = .{ 1, 0, 0, 1 };
    var painted: usize = 0;
    for (0..4) |step| {
        world.getComponentMut(things[0], components.MaterialComponent).?.roughness = 0.1 * @as(f32, @floatFromInt(step + 1));
        try look(&collector, &renderer, &world, eye, false);
        painted += scene.changes.items.len;
        scene.changes.clearRetainingCapacity();
    }
    try testing.expect(painted >= things.len);
    try testing.expect(collector.waiting.items.len <= 1);
}

test "trace_collect: a world put back as it was is seen as it is, at once" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    for (0..5) |index| _ = try stand(&world, "cube", .{ .position = math.vec3(@floatFromInt(index * 2), 0, 0) }, .{ 0.5, 0.5, 0.5 });
    var snapshot = try WorldSnapshot.capture(allocator, &world);
    defer snapshot.deinit(allocator);
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    const scene = &collector.scene;
    const eye = [3]f32{ 0, 2, 0 };
    for (0..2) |_| try look(&collector, &renderer, &world, eye, false);
    // Two go, one comes, one stands elsewhere: and all of it is undone.
    const entities = world.entitiesWith(components.MeshRenderer);
    const gone = [2]u32{ entities[1], entities[3] };
    world.getComponentMut(entities[0], Transform).?.position[1] = 7;
    for (gone) |entity| world.destroyEntity(entity);
    for (0..3) |_| _ = try stand(&world, "cube", .{ .position = math.vec3(0, 20, 0) }, .{ 0.5, 0.5, 0.5 });
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 6), scene.still.count + scene.moving.count);
    try snapshot.restore(&world);
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 5), scene.still.count + scene.moving.count);
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        const group = &collector.renderers.items[entity];
        try testing.expectEqual(@as(usize, 1), group.parts.items.len);
        try testing.expectEqual(renderer.world_matrices.worldOf(entity), group.matrix);
    }
}

test "trace_collect: a world too large for the light is seen as far as there is room, and the next one whole" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var things: [60]u32 = undefined;
    for (&things, 0..) |*thing, index| thing.* = try stand(&world, "cube", .{ .position = math.vec3(@floatFromInt(index * 2), 0, 0) }, .{ 0.5, 0.5, 0.5 });
    var collector = try collectorWith(.{ .background = false, .most = 40 });
    defer collector.deinit();
    const scene = &collector.scene;
    const eye = [3]f32{ 0, 2, 0 };
    for (0..2) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 40), scene.still.count + scene.moving.count);
    try testing.expect(scene.warned_crowded);
    // What was left out comes in by itself once others are gone, where it stands by then.
    for (things[0..30]) |thing| world.destroyEntity(thing);
    world.getComponentMut(things[59], Transform).?.position[1] = 5;
    for (0..18) |_| try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 30), scene.still.count + scene.moving.count);
    for (things[30..]) |thing| {
        const parts = collector.renderers.items[thing].parts.items;
        try testing.expectEqual(@as(usize, 1), parts.len);
        const box = scene.boxOf(parts[0].id) orelse return error.LeftOut;
        try testing.expectApproxEqAbs(@as(f32, if (thing == things[59]) 5 else 0), (box.min[1] + box.max[1]) / 2, 1e-4);
    }
    // Another world, as a game loads one: all of it is there in its first picture, though the last was too large again.
    for (0..40) |index| _ = try stand(&world, "cube", .{ .position = math.vec3(@floatFromInt(index * 2), 0, 8) }, .{ 0.5, 0.5, 0.5 });
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(@as(usize, 40), scene.still.count + scene.moving.count);
    var next = World.init(allocator);
    defer next.deinit();
    for (0..35) |index| _ = try stand(&next, "cube", .{ .position = math.vec3(@floatFromInt(index * 2), 0, 0) }, .{ 0.5, 0.5, 0.5 });
    try look(&collector, &renderer, &next, eye, false);
    try testing.expectEqual(@as(usize, 35), scene.still.count + scene.moving.count);
    try testing.expectEqual(@as(usize, 35), scene.instanceCount());
}

test "trace_collect: a colour below nothing is none, of a thing and of water" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const thing = try stand(&world, "cube", .{}, .{ 0.5, 0.5, 0.5 });
    world.getComponentMut(thing, components.MaterialComponent).?.* = .{ .base_color = .{ -1.0e4, 0.5, -0.0, 1 } };
    const pool = try world.createEntity();
    try world.setComponent(pool, Transform, .{ .position = math.vec3(4, 0, 0) });
    try world.setComponent(pool, components.Water, .{ .color = .{ 0.1, -3.0e38, 0.2, 1 } });
    var collector = try collectorWith(.{ .background = false });
    defer collector.deinit();
    for (0..2) |_| try look(&collector, &renderer, &world, .{ 0, 2, 0 }, false);
    try testing.expectEqual(@as(usize, 2), collector.scene.instanceCount());
    for (collector.scene.instances.items) |*instance| for (instance.surface.base) |lane| try testing.expect(lane >= 0 and lane <= 1);
}

test "trace_collect: light goes by water that is blended or seen into, and ends at the rest" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const pool = try world.createEntity();
    try world.setComponent(pool, Transform, .{});
    for ([_]components.Water{ .{ .color = .{ 0.1, 0.2, 0.3, 1 } }, .{ .color = .{ 0.1, 0.2, 0.3, 0.5 } }, .{ .color = .{ 0.1, 0.2, 0.3, 1 }, .clarity = 2 } }, [_]usize{ 1, 0, 0 }) |water, solid| {
        try world.setComponent(pool, components.Water, water);
        var collector = try collectorWith(.{ .background = false });
        defer collector.deinit();
        for (0..2) |_| try look(&collector, &renderer, &world, .{ 0, 2, 0 }, false);
        try testing.expectEqual(solid, collector.scene.instanceCount());
    }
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
    collector.scene.finishBuilding(null);
    try look(&collector, &renderer, &world, eye, false);
    try testing.expectEqual(1, collector.scene.still.count + collector.scene.moving.count);

    world.getComponentMut(thing, components.MeshRenderer).?.setMesh("torus");
    // The cube stands in for it, and then nothing is written any more.
    try look(&collector, &renderer, &world, eye, false);
    const cube = collector.renderers.items[thing].parts.items[0].mesh;
    collector.scene.finishBuilding(null);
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

/// What became of some looks at a world.
const Outcome = struct {
    /// One of them ran out of memory.
    refused: bool,
    /// Instances that rays can meet in the end.
    met: usize,
    /// Characters that are moved with their poses.
    posed: usize,
};

/// Look at `world`, whose things are painted anew and read again in between. Allocation
/// number `refused` fails, and with it all that follow until its look is over.
fn looksWithout(refused: usize, renderer: *WorldRenderer, world: *World, exact: bool) !Outcome {
    const device = try headless.sharedDevice();
    var failing: testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = refused });
    var outcome: Outcome = .{ .refused = false, .met = 0, .posed = 0 };
    const eye = [3]f32{ 0, 2, 0 };
    {
        var collector: Collector = .init(failing.allocator(), device.device, device.queue, .{ .exact = exact, .background = false });
        defer collector.deinit();
        // A picture traced ray by ray looks once.
        for (@as([]const f32, if (exact) &.{0.2} else &.{ 0.2, 0.6, 0.6 })) |shade| {
            for (world.entitiesWith(components.MeshRenderer)) |entity| try world.setComponent(entity, components.MaterialComponent, flat(@splat(shade)));
            for ([_][]const u8{ "assets/fox.glb", "assets/square.glb" }) |file| renderer.assets.meshes.get(file).?.?.load += 1;
            look(&collector, renderer, world, eye, true) catch |err| try testing.expectEqual(error.OutOfMemory, err);
            if (failing.has_induced_failure) failing.fail_index = std.math.maxInt(usize);
        }
        outcome.refused = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        for (0..4) |_| try look(&collector, renderer, world, eye, true);
        for (0..collector.scene.instances.items.len) |id| outcome.met += @intFromBool(collector.scene.boxOf(@intCast(id)) != null);
        outcome.posed = collector.posed.items.len;
    }
    // Every byte came back, once.
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try support.flush();
    return outcome;
}

test "trace_collect: memory refused at any time is made good, and all of it given back once" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.tmp.cleanup();
    const square = try glb_writer.encode(allocator, &.{
        .nodes = &.{.{ .name = "square", .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{ .name = "square", .primitives = &.{.{
            .positions = &.{ .{ -1, 0, -1 }, .{ 1, 0, -1 }, .{ -1, 0, 1 }, .{ 1, 0, 1 } },
            .normals = &.{ .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 } },
            .indices = &.{ 0, 2, 1, 1, 2, 3 },
        }} }},
    });
    defer allocator.free(square);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/square.glb", .data = square });

    // One of each whose triangles are copied: a shape, a model, a character, a piece of
    // a planet and a cloth.
    var world = World.init(allocator);
    defer world.deinit();
    _ = try stand(&world, "cube", .{}, @splat(0.5));
    _ = try stand(&world, "assets/square.glb", .{ .position = math.vec3(5, 0, 0) }, @splat(0.5));
    _ = try foxIn(&world, "Run", 0.2);
    const ground = try world.createEntity();
    try world.setComponent(ground, Transform, .{ .position = math.vec3(20, 0, 0) });
    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    const graph = try planet.Graph.parse(allocator, hills_json);
    const instance = try registry.create(ground, graph, .{ .kind = .planet, .radius = 4, .seed = 3, .max_height = 0.5, .resolution = 8, .detail = 0 }, .{}, 1);
    instance.setFallbackMaterial("ground");
    try instance.world.update(@splat(0));
    try instance.world.flush();
    const curtain = try world.createEntity();
    try world.setComponent(curtain, Transform, .{ .position = math.vec3(0, 2, 5) });
    try world.setComponent(curtain, components.Cloth, .{ .cols = 4, .rows = 4 });
    var cloths = Cloths.init(allocator, testing.io);
    defer cloths.deinit();
    try cloths.tick(&world, null, 1.0 / 60.0);

    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(project.root());
    renderer.chunk_source = &registry;
    for ([_][]const u8{ "assets/fox.glb", "assets/square.glb" }) |file| try testing.expect(renderer.assets.mesh(file) != null);
    for ([_]bool{ false, true }) |exact| {
        const all = try looksWithout(std.math.maxInt(usize), &renderer, &world, exact);
        try testing.expect(!all.refused and all.met >= 5);
        try testing.expectEqual(@as(usize, if (exact) 0 else 1), all.posed);
        var refused: usize = 0;
        while (true) : (refused += 1 + refused / 64) {
            const outcome = try looksWithout(refused, &renderer, &world, exact);
            if (!outcome.refused) break;
            try testing.expectEqual(all.met, outcome.met);
            try testing.expectEqual(all.posed, outcome.posed);
        }
        try testing.expect(refused > 40);
    }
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
