//! **Characters nobody sees are not posed** (docs/RENDERING.md → "Unseen
//! characters"): people around a turning camera, each doing something else, are
//! the same picture to the byte as with culling off, where every one of them is
//! posed; and an outline, a shadow, a morph or a piece of cloth just outside the
//! frame is not lost. Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const animation = @import("../animation/animation.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const cloth = @import("../cloth/cloth.zig");
const culling = @import("culling.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const WorldRenderer = world_renderer.WorldRenderer;

/// A round body 2.4 m long lying along +X, 1 m up, on six joints: `Curl` turns
/// each `bend` degrees further than the last (55: until it is a ring), `Dart`
/// moves all of it `ahead` metres. Dense, so it has detail levels.
fn eelGlb(bend: f32, ahead: f32) ![]u8 {
    const rings = 48;
    const sides = 14;
    const bones = 6;
    const bone_long = 0.4;
    var builder = anim_fixtures.Builder{ .allocator = allocator };
    defer builder.deinit();
    var positions: std.ArrayList(f32) = .empty;
    defer positions.deinit(allocator);
    var normals: std.ArrayList(f32) = .empty;
    defer normals.deinit(allocator);
    var joints: std.ArrayList(u8) = .empty;
    defer joints.deinit(allocator);
    var weights: std.ArrayList(f32) = .empty;
    defer weights.deinit(allocator);
    const round = struct {
        fn turn(side: usize) f32 {
            return @as(f32, @floatFromInt(side % sides)) / sides * std.math.tau;
        }
    };
    for (0..rings) |ring| for (0..sides) |side| for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } }) |corner| {
        const along = @as(f32, @floatFromInt(ring + corner[0])) / rings * bones * bone_long;
        const angle = round.turn(side + corner[1]);
        const thick = 0.14 * @sqrt(@max(0.02, @sin(along / (bones * bone_long) * std.math.pi)));
        try positions.appendSlice(allocator, &.{ along, 1 + @cos(angle) * thick, @sin(angle) * thick });
        try normals.appendSlice(allocator, &.{ 0, @cos(angle), @sin(angle) });
        const at = @min(along / bone_long, bones - 1);
        const bone: u8 = @intFromFloat(@floor(at));
        const next = @min(bone + 1, bones - 1);
        const part = at - @floor(at);
        try joints.appendSlice(allocator, &.{ bone, next, 0, 0 });
        try weights.appendSlice(allocator, &.{ 1 - part, part, 0, 0 });
    };
    const count = rings * sides * 6;
    const position = try builder.floats(positions.items, "VEC3", count);
    const normal = try builder.floats(normals.items, "VEC3", count);
    const joint = try builder.unsignedBytes(joints.items, "VEC4", count);
    const weight = try builder.floats(weights.items, "VEC4", count);
    var binds: [bones * 16]f32 = @splat(0);
    for (0..bones) |bone| {
        for (0..4) |lane| binds[bone * 16 + lane * 5] = 1;
        binds[bone * 16 + 12] = -@as(f32, @floatFromInt(bone)) * bone_long;
        binds[bone * 16 + 13] = -1;
    }
    const bind = try builder.floats(&binds, "MAT4", bones);
    const times = try builder.floats(&.{ 0, 1 }, "SCALAR", 2);
    const half = std.math.degreesToRadians(bend) * 0.5;
    const curls = try builder.floats(&.{ 0, 0, 0, 1, 0, 0, @sin(half), @cos(half) }, "VEC4", 2);
    const darts = try builder.floats(&.{ 0, 1, 0, ahead, 1, 0 }, "VEC3", 2);

    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"materials":[{{"pbrMetallicRoughness":{{"baseColorFactor":[0.2,0.7,0.6,1]}}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"material":0}}]}}],
        \\"skins":[{{"joints":[0,1,2,3,4,5],"inverseBindMatrices":{d}}}],
        \\"animations":[
        \\  {{"name":"Curl","samplers":[{{"input":{d},"output":{d}}}],"channels":[
        \\    {{"sampler":0,"target":{{"node":1,"path":"rotation"}}}},{{"sampler":0,"target":{{"node":2,"path":"rotation"}}}},
        \\    {{"sampler":0,"target":{{"node":3,"path":"rotation"}}}},{{"sampler":0,"target":{{"node":4,"path":"rotation"}}}},
        \\    {{"sampler":0,"target":{{"node":5,"path":"rotation"}}}}]}},
        \\  {{"name":"Dart","samplers":[{{"input":{d},"output":{d}}}],"channels":[{{"sampler":0,"target":{{"node":0,"path":"translation"}}}}]}}],
        \\"nodes":[
        \\  {{"name":"Root","translation":[0,1,0],"children":[1]}},{{"translation":[0.4,0,0],"children":[2]}},
        \\  {{"translation":[0.4,0,0],"children":[3]}},{{"translation":[0.4,0,0],"children":[4]}},
        \\  {{"translation":[0.4,0,0],"children":[5]}},{{"translation":[0.4,0,0]}},{{"name":"Body","mesh":0,"skin":0}}],
        \\"scenes":[{{"nodes":[0,6]}}],"scene":0}}
    , .{ builder.bin.items.len, builder.views.items, builder.accessors.items, position, normal, joint, weight, bind, times, curls, times, darts });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, builder.bin.items);
}

/// Two renderers over one world: `[0]` leaves out what is not seen, `[1]` draws
/// everything (`culling_enabled` off).
const Rig = struct {
    tmp: std.testing.TmpDir,
    device: *headless.HeadlessDevice,
    world: World,
    renderers: [2]WorldRenderer,
    targets: [2]world_renderer.ColorTarget,
    view: world_renderer.EntityCamera = .lookingAt(.{ 0, 1.4, 0, 1 }, .{ 0, 1.2, -1, 1 }),
    time: f32 = 0,
    /// Poses and morphed copies made by each, all frames together.
    posed: [2]u64 = @splat(0),
    morphed: [2]u64 = @splat(0),
    /// The picture with nothing to look for in it, and how many pixels of the
    /// last one drawn by `[1]` were not its.
    backdrop: ?[]u8 = null,
    shown: usize = 0,

    fn create(width: u32, height: u32) !*Rig {
        const io = std.testing.io;
        const device = try headless.sharedDevice();
        const rig = try allocator.create(Rig);
        errdefer allocator.destroy(rig);
        rig.* = .{ .tmp = std.testing.tmpDir(.{}), .device = device, .world = World.init(allocator), .renderers = undefined, .targets = undefined };
        try rig.tmp.dir.createDirPath(io, "assets");
        for ([_][]const u8{ "assets/puppet.glb", "assets/walker.glb", "assets/morph.glb", "assets/eel.glb", "assets/straight.glb" }, 0..) |path, index| {
            const bytes = try switch (index) {
                0 => puppet.puppetGlb(allocator),
                1 => anim_fixtures.walkerGlb(allocator),
                2 => anim_fixtures.morphGlb(allocator),
                3 => eelGlb(55, 1.5),
                else => eelGlb(0, 0),
            };
            defer allocator.free(bytes);
            try rig.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        }
        const root = try rig.tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root);
        for (&rig.renderers, &rig.targets, 0..) |*renderer, *target, index| {
            renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
            renderer.setAssetRoot(root);
            // Frame after frame, with detail levels.
            renderer.setAssetUse(.measured);
            renderer.culling_enabled = index == 0;
            target.* = try .create(device.device, width, height);
        }
        return rig;
    }

    fn destroy(self: *Rig) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        for (&self.targets) |*target| target.deinit();
        if (self.backdrop) |picture| allocator.free(picture);
        self.world.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn add(self: *Rig, mesh: []const u8, clip: []const u8, clock: f32, transform: Transform) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, transform);
        var renderer = components.MeshRenderer{};
        renderer.setMesh(mesh);
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        if (clip.len == 0) return entity;
        var animator = components.Animator{ .time = clock };
        animator.setClip(clip);
        try self.world.setComponent(entity, components.Animator, animator);
        return entity;
    }

    fn floorAndSun(self: *Rig) !void {
        const floor = try self.add("plane", "", 0, .{ .scale = math.vec3(40, 1, 40) });
        self.world.getComponentMut(floor, components.MeshRenderer).?.setMaterial("#b0a890");
        const sun = try self.world.createEntity();
        try self.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3(1, 0.3, 0), -0.8));
        try self.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = true });
    }

    /// Another world for the same renderers.
    fn empty(self: *Rig) !void {
        self.world.deinit();
        self.world = World.init(allocator);
        try self.floorAndSun();
    }

    fn look(self: *Rig, from: math.Vec, turn: f32, up: f32) void {
        self.view.pos = from;
        self.view.forward = math.normalize3(math.vec3(@sin(turn), up, @cos(turn)));
    }

    /// Draw the world both ways, and hold the pictures to each other.
    fn same(self: *Rig, what: []const u8) !void {
        var pictures: [2][]u8 = undefined;
        for (&self.renderers, &self.targets, &pictures, 0..) |*renderer, *target, *picture, index| {
            try renderer.renderWithSettings(&self.world, self.view.camera(), target, self.time, .{});
            picture.* = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target);
            self.posed[index] += renderer.pose_evaluations;
            self.morphed[index] += renderer.morph_buffers.count();
        }
        defer for (pictures) |picture| allocator.free(picture);
        if (self.backdrop) |backdrop| self.shown = differing(pictures[1], backdrop);
        var differ: usize = 0;
        var first: usize = 0;
        for (0..pictures[0].len / 4) |index| {
            if (std.mem.eql(u8, pictures[0][index * 4 ..][0..4], pictures[1][index * 4 ..][0..4])) continue;
            if (differ == 0) first = index;
            differ += 1;
        }
        if (differ == 0) return;
        const across = self.targets[0].width;
        std.debug.print("\n[unseen] {s}: {d} pixels differ, the first at {d}, {d}\n", .{ what, differ, first % across, first / across });
        return error.AnotherPicture;
    }
};

fn differing(picture: []const u8, other: []const u8) usize {
    var count: usize = 0;
    for (0..picture.len / 4) |index| {
        if (!std.mem.eql(u8, picture[index * 4 ..][0..4], other[index * 4 ..][0..4])) count += 1;
    }
    return count;
}

/// People around the origin, each of a kind the renderer bends in its own way.
fn ringOf(rig: *Rig, random: std.Random) !void {
    const world = &rig.world;
    for (0..56) |index| {
        const turn = random.float(f32) * std.math.tau;
        // Some near enough to fill the picture, most of them down the street.
        const away = 2.5 + random.float(f32) * 26;
        const transform = (Transform{
            .position = math.vec3(@sin(turn) * away, random.float(f32) * 0.8, @cos(turn) * away),
            .scale = math.splat3(0.6 + random.float(f32) * 0.8),
        }).withRotation(math.vec3(random.float(f32) * 0.4 - 0.2, 1, 0), random.float(f32) * std.math.tau);
        const clock = random.float(f32);
        const entity = switch (index % 7) {
            // Curled, on its way there, or darting ahead of its place.
            0, 1 => try rig.add("assets/eel.glb", "Curl", clock, transform),
            2 => try rig.add("assets/eel.glb", "Dart", clock, transform),
            // Layers over a clip, one of them added on top.
            3 => blk: {
                const one = try rig.add("assets/puppet.glb", "Walk", clock, transform);
                var stack = components.AnimationLayers{};
                stack.add("Hit", "Recoil").?.mode = .additive;
                stack.add("Arms", "Slash").?.weight = 0.6;
                try world.setComponent(one, components.AnimationLayers, stack);
                break :blk one;
            },
            // The body moved by the limbs' tick.
            4 => blk: {
                const one = try rig.add("assets/puppet.glb", "Stand", clock, transform);
                try world.setComponent(one, animation.limb_ik.Solve, .{ .body = @intCast(puppet.at(.hips)), .offset = .{ random.float(f32) - 0.5, 0.5, random.float(f32) - 0.5, 0 } });
                break :blk one;
            },
            // A foot planted where the ground is.
            5 => blk: {
                const one = try rig.add("assets/walker.glb", "Walk", clock, transform);
                var targets = animation.foot_ik.Targets{ .weight = 1 };
                targets.chains[0] = .{ .hip = 1, .knee = 2, .foot = 3 };
                targets.positions[0] = math.vec3(0.4, 0.5, random.float(f32));
                targets.active[0] = true;
                try world.setComponent(one, animation.foot_ik.Targets, targets);
                break :blk one;
            },
            // A sheet grown to twice its height, leaning.
            else => blk: {
                const one = try rig.add("assets/morph.glb", "", 0, transform);
                try world.setComponent(one, components.Morph, .{ .weights = .{ 2 * random.float(f32), 3 * random.float(f32), 0, 0 } });
                break :blk one;
            },
        };
        if (random.uintLessThan(u8, 3) == 0) try world.setComponent(entity, components.Outline, .{ .width = 4 + random.float(f32) * 28, .color = .{ 1, 0.1, 0, 1 } });
    }
}

test "unseen characters are not posed, and the picture is the same as with all of them posed" {
    var prng = std.Random.DefaultPrng.init(0x5EE);
    const random = prng.random();
    const rig = try Rig.create(320, 180);
    defer rig.destroy();
    for ([_]bool{ false, true }) |smoothed| {
        for (0..2) |round| {
            try rig.empty();
            try ringOf(rig, random);
            // A wall that hides who is behind it, and a lamp that throws their
            // shadows past it.
            if (round == 1) {
                const wall = try rig.add("cube", "", 0, .{ .position = math.vec3(3, 1.5, 2), .scale = math.vec3(4, 3, 0.2) });
                try rig.world.setComponent(wall, components.Occluder, .{});
                const lamp = try rig.world.createEntity();
                try rig.world.setComponent(lamp, Transform, .{ .position = math.vec3(-3, 2.5, 3) });
                try rig.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 40, .range = 12, .cast_shadows = true });
            }
            if (smoothed) {
                const eye = try rig.world.createNamedEntity("Camera");
                try rig.world.setComponent(eye, components.CameraComponent, .{ .active = true });
                try rig.world.setComponent(eye, components.PostProcess, .{ .taa = true });
            }
            const start = random.float(f32) * std.math.tau;
            for (0..24) |step| {
                rig.time += 1.0 / 30.0;
                for (rig.world.entitiesWith(components.Animator)) |entity| rig.world.getComponentMut(entity, components.Animator).?.time += 1.0 / 30.0;
                // Around once, looking a little up and down, and forth and back
                // so that the levels change.
                const along = @as(f32, @floatFromInt(step)) / 24;
                const turn = start + along * std.math.tau;
                rig.look(math.vec3(@sin(along * 9) * 2, 1.4, @cos(along * 7) * 2), turn, 0.25 * @sin(turn * 3));
                var name: [64]u8 = undefined;
                try rig.same(try std.fmt.bufPrint(&name, "ring {d}, step {d}, smoothed {}", .{ round, step, smoothed }));
            }
        }
    }
    // A quarter of the way round is in view, and a shadow can still come from a
    // little further. The puppets count from far away: their clips carry them
    // four metres, and one on top of another as far again.
    std.debug.print("\n[unseen] posed {d} of {d}, morphed {d} of {d}\n", .{ rig.posed[0], rig.posed[1], rig.morphed[0], rig.morphed[1] });
    try expect(rig.posed[0] * 5 < rig.posed[1] * 3);
    try expect(rig.morphed[0] * 2 < rig.morphed[1]);
}

test "a line around a mesh is seen for as long as it reaches into the picture" {
    const rig = try Rig.create(320, 180);
    defer rig.destroy();
    rig.look(math.vec3(0, 1.4, 0), 0, 0);
    try rig.same("nothing");
    const target = &rig.targets[1];
    rig.backdrop = try headless.readback(allocator, rig.device.instance, rig.device.device, rig.device.queue, target);
    const view = rig.renderers[0].cull_view.?;
    const deep = 4;
    const pixel = 2 * deep * @tan(rig.view.fov_y * 0.5) / 180;
    const Body = struct { mesh: []const u8, clip: []const u8, box: culling.Box };
    const straight = culling.Box{ .min = .{ 0, 0.86, -0.14 }, .max = .{ 2.4, 1.14, 0.14 } };
    for ([_]Body{
        .{ .mesh = "cube", .clip = "", .box = .{ .min = @splat(-0.5), .max = @splat(0.5) } },
        // As its file has it, and posed by clips that keep it so.
        .{ .mesh = "assets/straight.glb", .clip = "", .box = straight },
        .{ .mesh = "assets/straight.glb", .clip = "Curl", .box = straight },
    }) |body| for ([_][2]f32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |way| {
        const entity = try rig.add(body.mesh, body.clip, 0, .{});
        defer rig.world.destroyEntity(entity);
        rig.world.getComponentMut(entity, components.MeshRenderer).?.cast_shadows = false;
        try rig.world.setComponent(entity, components.Outline, .{ .width = 32, .color = .{ 1, 0.1, 0, 1 } });
        const at = struct {
            fn slid(along: [2]f32, by: f32) math.Vec {
                return math.vec3(along[0] * by, along[1] * by, deep);
            }
        };
        // Slid out of the picture, its box has just left it.
        var inside: f32 = 0;
        var outside: f32 = 9;
        for (0..24) |_| {
            const middle = (inside + outside) * 0.5;
            if (view.intersects(culling.transformBox(body.box, (Transform{ .position = at.slid(way, middle) }).toMat4()))) inside = middle else outside = middle;
        }
        // The line is 5.3 pixels wide in this picture.
        var seen: usize = 0;
        for (0..8) |step| {
            const by = outside + @as(f32, @floatFromInt(step)) * pixel;
            rig.world.getComponentMut(entity, Transform).?.position = at.slid(way, by);
            var name: [96]u8 = undefined;
            try rig.same(try std.fmt.bufPrint(&name, "{s} {s}, {d} pixels out along {d} {d}", .{ body.mesh, body.clip, step, way[0], way[1] }));
            if (rig.shown > 0) seen += 1;
        }
        // Nothing is drawn beyond the eel's ends: its line runs along it.
        if (body.clip.len + body.mesh.len == 4 or way[0] == 0) try expect(seen > 2);
    };
}

test "cloth nobody sees hangs in the wind but is not uploaded, and is where it should be when it is seen again" {
    const rig = try Rig.create(320, 180);
    defer rig.destroy();
    try rig.floorAndSun();
    var cloths = cloth.Cloths.init(allocator, std.testing.io);
    defer cloths.deinit();
    const flag = try rig.world.createEntity();
    try rig.world.setComponent(flag, Transform, .{ .position = math.vec3(0, 2.2, 4) });
    try rig.world.setComponent(flag, components.Cloth, .{ .cols = 10, .rows = 10, .wind = .{ 6, 0, -8, 0 }, .turbulence = 2, .cast_shadows = false });
    // A screen faster than the clock: drawn between two steps.
    var still = smooth_motion.Motion{ .allocator = allocator };
    defer still.deinit();
    var skipped: usize = 0;
    for (0..90) |step| {
        try cloths.tick(&rig.world, null, 1.0 / 60.0);
        for (&rig.renderers) |*renderer| renderer.presentation = if (step % 3 == 0) null else .{ .motion = &still, .alpha = 0.3 };
        // It goes out of the frame to one side, is behind the camera for a
        // while, and comes back in from the other.
        rig.look(math.vec3(0, 1.6, 0), @as(f32, @floatFromInt(step)) / 90 * std.math.tau, 0);
        var name: [64]u8 = undefined;
        try rig.same(try std.fmt.bufPrint(&name, "cloth, step {d}", .{step}));
        const version = cloths.instanceOf(flag).?.sim.version;
        try expectEqual(version, rig.renderers[1].cloth_meshes.get(flag).?.written_version);
        if (rig.renderers[0].cloth_meshes.get(flag).?.written_version != version) skipped += 1;
    }
    try expect(skipped > 45);
}

test "cloth drawn between two steps is seen while it is on its way out of the picture" {
    const rig = try Rig.create(320, 180);
    defer rig.destroy();
    try rig.floorAndSun();
    var cloths = cloth.Cloths.init(allocator, std.testing.io);
    defer cloths.deinit();
    const flag = try rig.world.createEntity();
    try rig.world.setComponent(flag, components.Cloth, .{ .cols = 8, .rows = 8, .cast_shadows = false });
    var still = smooth_motion.Motion{ .allocator = allocator };
    defer still.deinit();
    for (&rig.renderers) |*renderer| renderer.presentation = .{ .motion = &still, .alpha = 0.2 };
    rig.look(math.vec3(0, 1.6, 0), 0, 0);
    // To and fro over the picture's edge, up to twenty centimetres in a step.
    const edge = 4 * @tan(rig.view.fov_y / 2) * 320.0 / 180.0;
    var skipped: usize = 0;
    for (0..160) |step| {
        const beyond = @sin(@as(f32, @floatFromInt(step)) * 0.12) * 1.6;
        try rig.world.setComponent(flag, Transform, .{ .position = math.vec3(-edge - beyond, 2, 4) });
        try cloths.tick(&rig.world, null, 1.0 / 60.0);
        var name: [64]u8 = undefined;
        try rig.same(try std.fmt.bufPrint(&name, "cloth on its way, step {d}", .{step}));
        const version = cloths.instanceOf(flag).?.sim.version;
        if (rig.renderers[0].cloth_meshes.get(flag)) |kept| {
            if (kept.written_version != version) skipped += 1;
        } else skipped += 1;
    }
    std.debug.print("\n[unseen] cloth on its way: {d} of 160 steps not uploaded\n", .{skipped});
    try expect(skipped > 20 and skipped < 140);
}
