//! Small worlds with one thing in them that moves by itself, a kind each: what
//! the motion vectors must follow (docs/RENDERING.md → "Motion vectors"). For
//! `motion_blur_render_tests.zig` and `velocity_render_tests.zig`, which draw
//! one, move it on by a frame and draw it again. Not a test file itself.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const crowd = @import("../crowd/crowd.zig");
const cloth = @import("../cloth/cloth.zig");
const particles = @import("../particles/particles.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;

pub const width: u32 = 256;
pub const height: u32 = 192;

/// What moves.
pub const Mover = enum {
    /// A textured cube, by its transform.
    body,
    /// The Fox's Walk, by its skeleton alone.
    limb,
    /// The morph fixture's quad growing.
    morph,
    /// A head of 200 shapes that the 151st carries along.
    face,
    /// A lake's waves.
    wave,
    /// A sheet of cloth in the wind.
    cloth,
    /// Cubes a crowd's rows place.
    crowd,
    /// A crowd of walking foxes, by their places and their baked walk.
    crowd_walk,
    /// The same crowd as cards.
    crowd_card,
    /// Cubes thrown by a mesh emitter.
    particles,
    /// A small cube inside a wide outline.
    outline,
    /// A flat picture in the scene, by its transform.
    sprite,
    /// Four by four tiles, by their map's transform.
    tiles,

    pub const all = std.enums.values(Mover);
};

/// Seconds between the two frames.
pub const step_seconds: f32 = 1.0 / 30.0;

pub const Scene = struct {
    mover: Mover,
    world: World,
    thing: Entity,
    seconds: f32 = 0.4,
    /// Which way `step` moves what no simulation does: -1 for back the way it came.
    way: f32 = 1,
    /// What the project says about drawing. Only with a `rendering.resolution`
    /// block is everything followed.
    settings: rendering_settings.Settings = .{ .resolution = .{ .upscaler = .spatial } },
    crowds: ?crowd.Crowds = null,
    cloths: ?cloth.system.Cloths = null,
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    /// The world of `mover`, seen through `camera` with `post`.
    pub fn init(mover: Mover, post: components.PostProcess) !Scene {
        var scene = Scene{ .mover = mover, .world = World.init(allocator), .thing = undefined, .tmp = std.testing.tmpDir(.{}) };
        errdefer scene.deinit();
        scene.root_len = try scene.tmp.dir.realPath(std.testing.io, &scene.root_buffer);
        try scene.tmp.dir.createDirPath(std.testing.io, "assets");
        try scene.writeAssets();
        const world = &scene.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, post);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.9) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .cast_shadows = false });
        scene.thing = try world.createNamedEntity("Thing");
        try scene.dress();
        if (scene.cloths != null) for (0..20) |_| try scene.cloths.?.tick(world, null, 1.0 / 60.0);
        if (mover == .particles) for (0..12) |_| particles.tick(world, 1.0 / 60.0);
        return scene;
    }

    pub fn deinit(self: *Scene) void {
        if (self.crowds) |*crowds| crowds.deinit();
        if (self.cloths) |*cloths| cloths.deinit();
        self.world.deinit();
        self.tmp.cleanup();
    }

    pub fn root(self: *const Scene) []const u8 {
        return self.root_buffer[0..self.root_len];
    }

    /// The things' world from the front, near enough that they fill it.
    pub fn camera(self: *const Scene) world_renderer.EntityCamera {
        return switch (self.mover) {
            .limb => world_renderer.EntityCamera.lookingAt(math.vec3(3.2, 1.1, 0.3), math.vec3(0, 0.8, 0)),
            .morph => world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.8, 2.2), math.vec3(0, 0.8, 0)),
            .wave => world_renderer.EntityCamera.lookingAt(math.vec3(0, 4, 5), math.vec3(0, 0, 0)),
            .crowd, .crowd_walk, .crowd_card => world_renderer.EntityCamera.lookingAt(math.vec3(0, 3, 6), math.vec3(0, 0.4, 0)),
            else => world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0)),
        };
    }

    /// A renderer that finds the scene's files and films it: each picture goes on
    /// from the one before.
    pub fn renderer(self: *const Scene, device: *headless.HeadlessDevice) world_renderer.WorldRenderer {
        var made = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        made.setAssetRoot(self.root());
        made.film = true;
        return made;
    }

    /// One frame of the scene as it is now.
    pub fn draw(self: *const Scene, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, view: world_renderer.EntityCamera) ![]u8 {
        return headless.renderToPixelsWithSettings(allocator, through, device.instance, &self.world, view.camera(), width, height, self.seconds, null, self.settings);
    }

    /// The thing and all that belongs to it `by` further off. The camera has to go with it.
    pub fn carryOff(self: *Scene, by: math.Vec) void {
        self.world.getComponentMut(self.thing, Transform).?.position += by;
        const crowds = if (self.crowds) |*made| made else return;
        const units = &crowds.instanceOf(self.thing).?.sim.units;
        for (units.x[0..units.count], units.z[0..units.count]) |*x, *z| {
            x.* += by[0];
            z.* += by[2];
        }
    }

    /// Move the thing on by one frame.
    pub fn step(self: *Scene) !void {
        self.seconds += step_seconds;
        const world = &self.world;
        switch (self.mover) {
            .body, .outline, .sprite, .tiles => world.getComponentMut(self.thing, Transform).?.position[0] += 0.12 * self.way,
            .limb => world.getComponentMut(self.thing, components.Animator).?.time += step_seconds,
            .morph => world.getComponentMut(self.thing, components.Morph).?.weights[0] += 0.3 * self.way,
            .face => {
                const worn = world.getComponentMut(self.thing, components.BlendShapes).?;
                worn.set(face_shape, worn.weight(face_shape) + 0.12 / face_fixture.carried * self.way) catch unreachable;
            },
            .wave => {},
            .cloth => for (0..2) |_| try self.cloths.?.tick(world, null, 1.0 / 60.0),
            .crowd, .crowd_walk, .crowd_card => {
                const units = &self.crowds.?.instanceOf(self.thing).?.sim.units;
                for (0..units.count) |row| {
                    units.x[row] += 0.1 * self.way;
                    units.z[row] += 0.04 * self.way;
                }
            },
            .particles => for (0..2) |_| particles.tick(world, 1.0 / 60.0),
        }
    }

    fn dress(self: *Scene) !void {
        const world = &self.world;
        const thing = self.thing;
        switch (self.mover) {
            .body, .outline => {
                try world.setComponent(thing, Transform, .{ .position = math.vec3(-0.06, 0, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 0.5), .scale = math.splat3(if (self.mover == .body) 1 else 0.5) });
                var mesh = components.MeshRenderer{ .cast_shadows = false };
                mesh.setMesh("cube");
                mesh.setMaterial(speckles);
                try world.setComponent(thing, components.MeshRenderer, mesh);
                if (self.mover == .outline) try world.setComponent(thing, components.Outline, .{ .width = 32, .color = .{ 1, 0.2, 0.1, 1 } });
            },
            .sprite => {
                try world.setComponent(thing, Transform, .{ .position = math.vec3(-0.06, 0, 0) });
                var sprite = components.Sprite{ .size = math.vec2(1.6, 1.6), .filter = .nearest };
                sprite.setTexture(speckles);
                try world.setComponent(thing, components.Sprite, sprite);
            },
            .tiles => {
                try world.setComponent(thing, Transform, .{ .position = math.vec3(-0.86, -0.8, 0) });
                var map = components.Tilemap{ .tile_size = math.vec2(16, 16), .columns = 4, .cell_size = math.vec2(0.4, 0.4), .width = 4, .height = 4, .filter = .nearest };
                map.setTileset(speckles);
                map.setMap("assets/speckles.tiles.txt");
                try world.setComponent(thing, components.Tilemap, map);
            },
            .limb => {
                try world.setComponent(thing, Transform, .{ .scale = math.splat3(0.02) });
                var mesh = components.MeshRenderer{ .cast_shadows = false };
                mesh.setMesh("assets/fox.glb");
                try world.setComponent(thing, components.MeshRenderer, mesh);
                var animator = components.Animator{ .speed = 1, .playing = false, .loop = true, .time = 0.2 };
                animator.setClip("Walk");
                try world.setComponent(thing, components.Animator, animator);
            },
            .morph => {
                try world.setComponent(thing, Transform, .{});
                var mesh = components.MeshRenderer{ .cast_shadows = false };
                mesh.setMesh("assets/morph.glb");
                try world.setComponent(thing, components.MeshRenderer, mesh);
                try world.setComponent(thing, components.Morph, .{ .weights = .{ 0.2, 0, 0, 0 } });
            },
            .face => {
                try world.setComponent(thing, Transform, .{ .position = math.vec3(-0.06 - 0.6, -1.6, 0), .scale = math.splat3(1.6) });
                var mesh = components.MeshRenderer{ .cast_shadows = false };
                mesh.setMesh("assets/face.glb");
                mesh.setMaterial(speckles);
                try world.setComponent(thing, components.MeshRenderer, mesh);
                var worn = components.BlendShapes{};
                try worn.set(face_shape, 0.6 / 1.6 / face_fixture.carried);
                try world.setComponent(thing, components.BlendShapes, worn);
            },
            .wave => {
                try world.setComponent(thing, Transform, .{});
                try world.setComponent(thing, components.Water, .{ .size = .{ 6, 6, 0, 0 }, .resolution = 65, .wave_height = 0.5, .wave_length = 1.5, .wave_speed = 2, .color = .{ 0.3, 0.6, 0.8, 1 } });
            },
            .cloth => {
                try world.setComponent(thing, Transform, .{ .position = math.vec3(0, 0.9, 0) });
                var sheet = components.Cloth{ .cols = 24, .rows = 24, .width = 1.6, .height = 1.6, .wind = .{ 14, 0, 9, 0 }, .cast_shadows = false };
                sheet.setMaterial(speckles);
                try world.setComponent(thing, components.Cloth, sheet);
                // Unlit: the light running over its folds is not its motion.
                try world.setComponent(thing, components.MaterialComponent, .{ .unlit = true });
                self.cloths = cloth.system.Cloths.init(allocator, std.testing.io);
            },
            .crowd, .crowd_walk, .crowd_card => {
                try world.setComponent(thing, Transform, .{});
                var settings = components.Crowd{ .capacity = 256, .spawn_at_start = 24, .spawn_radius = 2, .region_size = 20, .radius = 0.25, .unit_height = 0.9 };
                if (self.mover != .crowd) {
                    settings.setModel("assets/fox.glb");
                    settings.setWalkClip("Walk");
                    settings.setIdleClip("Walk");
                    settings.look = .model;
                }
                if (self.mover == .crowd_card) settings.impostor_distance = 0.1;
                try world.setComponent(thing, components.Crowd, settings);
                self.crowds = crowd.Crowds.init(allocator, std.testing.io);
                self.crowds.?.threads = 1;
                try self.crowds.?.sync(world);
            },
            .particles => {
                try world.setComponent(thing, Transform, .{ .position = math.vec3(0, -0.6, 0) });
                var emitter = components.ParticleEmitter{ .burst = 24, .rate = 0, .seed = 3, .render = .mesh, .lifetime = 4, .size_start = 0.25, .size_end = 0.25, .spin_deg = 90, .color_start = .{ 1, 1, 1, 1 }, .color_end = .{ 1, 1, 1, 1 } };
                emitter.setMesh("cube");
                emitter.setTexture(speckles);
                try world.setComponent(thing, components.ParticleEmitter, emitter);
            },
        }
    }

    fn writeAssets(self: *Scene) !void {
        const dir = self.tmp.dir;
        const io = std.testing.io;
        const picture = try specklePng();
        defer allocator.free(picture);
        try dir.writeFile(io, .{ .sub_path = speckles, .data = picture });
        switch (self.mover) {
            .limb, .crowd_walk, .crowd_card => try dir.writeFile(io, .{ .sub_path = "assets/fox.glb", .data = @embedFile("../assets/fixtures/Fox.glb") }),
            .morph => {
                const bytes = try anim_fixtures.morphGlb(allocator);
                defer allocator.free(bytes);
                try dir.writeFile(io, .{ .sub_path = "assets/morph.glb", .data = bytes });
            },
            .face => {
                const bytes = try face_fixture.glb(allocator, .{ .skinned = false, .far = 150 });
                defer allocator.free(bytes);
                try dir.writeFile(io, .{ .sub_path = "assets/face.glb", .data = bytes });
            },
            .tiles => try dir.writeFile(io, .{ .sub_path = "assets/speckles.tiles.txt", .data = "0,5,10,15\n4,9,14,3\n8,13,2,7\n12,1,6,11\n" }),
            else => {},
        }
    }
};

/// The shape that carries the head.
const face_shape = "Shape151";

/// A surface with something to see on it: blocks of grey, no two alike.
const speckles = "assets/speckles.png";

fn specklePng() ![]u8 {
    const side = 64;
    var pixels: [side * side * 4]u8 = undefined;
    for (0..side) |row| {
        for (0..side) |column| {
            const block: u32 = @intCast((row / 8) * 8 + column / 8);
            const grey: u8 = @truncate(60 + (block *% 0x9E3779B1 >> 24) % 180);
            pixels[(row * side + column) * 4 ..][0..4].* = .{ grey, grey, grey, 255 };
        }
    }
    return png.encodeRgba(allocator, side, side, &pixels);
}
