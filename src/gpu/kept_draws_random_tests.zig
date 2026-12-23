//! **Whatever is done, in whatever order, a frame drawn from the kept draws is
//! the frame drawn without them** (docs/RENDERING.md → "Kept draws"). A yard of
//! two dozen things of every kind, some of them on their way, looked at from
//! anywhere, near and far. Before each frame some of what a game, the editor or
//! an agent can do to it is done, picked by a fixed seed, and
//! `kept_draws_render_tests.zig`'s two renderers draw it: one from what it kept,
//! one collecting everything anew. Now and then the scene is drawn at another
//! size, or rebuilt over time, and somebody asks for a picture in between.
//!
//! A failure prints the seed, the frame, and what was done before it.
const std = @import("std");
const kept_tests = @import("kept_draws_render_tests.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const fixtures = @import("../assets/fixtures.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;
const Pair = kept_tests.Pair;
const Way = kept_tests.Way;

const Edit = enum {
    move,
    turn,
    stretch,
    mirror,
    flatten,
    parent,
    unparent,
    mesh,
    material,
    wear,
    unwear,
    visible,
    casts,
    receives,
    detail,
    lod,
    unlod,
    outline,
    unoutline,
    face,
    unface,
    flash,
    unflash,
    animate,
    unanimate,
    morph,
    unmorph,
    occluder,
    add,
    remove,
    probe,
    unprobe,
    sun,
    lamp,
    environment,
    air,
    cloud,
    full_sky,
    edit_picture,
    edit_material,
    edit_model,
    snapshot,
    restore,
    other_world,
    look,
    look_closely,
    lens,
    culling,
    post,
};

/// After these every draw is made again, which hides what one was not told of:
/// they are done a quarter as often.
const starts_over = std.EnumSet(Edit).initMany(&.{ .edit_picture, .edit_material, .edit_model, .restore, .other_world });

const meshes = [_][]const u8{ "cube", "cube", "cube", "sphere", "plane", "cone", "torus", "assets/two.gltf", "assets/two.gltf#Left", "assets/statue.glb", "assets/walker.glb", "assets/morph.glb", "assets/looks.glb", "", "assets/none.glb" };
const materials = [_][]const u8{ "", "blue", "#8040c0", "metal", "gold", "assets/tiles.png", "assets/leaf.png", "assets/materials/clay.json", "assets/none.png" };

/// What a project may ask of the size the scene is drawn at (docs/RENDERING.md →
/// "Render scale"); the first is one that asks nothing, as in 1.0.
const sizes = [_]?rendering_settings.Resolution{ null, .{ .scale = 0.5 }, .{ .scale = 0.8 }, .{}, .{ .scale = 0.5, .upscaler = .spatial } };

/// What stands in a world.
const Yard = struct {
    things: std.ArrayList(Entity) = .empty,
    sun: Entity,
    lamp: Entity,
    eye: Entity,
    before: ?WorldSnapshot = null,

    fn init(world: *World, random: std.Random, things: usize) !Yard {
        var yard = Yard{ .sun = try world.createNamedEntity("Sun"), .lamp = try world.createNamedEntity("Lamp"), .eye = try world.createNamedEntity("Camera") };
        errdefer yard.deinit();
        try world.setComponent(yard.sun, Transform, Transform.ident.withRotation(math.vec3_right, -0.9));
        try world.setComponent(yard.sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
        try world.setComponent(yard.lamp, Transform, Transform.ident.translate(.{ 3, 4, 3, 0 }));
        try world.setComponent(yard.lamp, components.LightComponent, .{ .kind = .point, .intensity = 20, .range = 14 });
        try world.setComponent(yard.eye, components.CameraComponent, .{ .active = true });
        for (0..things) |index| {
            const thing = try yard.add(world, random, meshes[index % meshes.len]);
            // Every other one wears something, of each kind in turn.
            if (index % 2 == 1) try world.setComponent(thing, components.MaterialComponent, anyMaterial(random, index / 2));
        }
        // A floor, and two walls to hide behind.
        for ([_]Transform{
            .{ .position = .{ 0, -0.5, 0, 0 }, .scale = .{ 14, 0.4, 14, 0 } },
            .{ .position = .{ -2, 1, 2, 0 }, .scale = .{ 3, 3, 0.2, 0 } },
            .{ .position = .{ 2.5, 1, 1, 0 }, .scale = .{ 3, 2.4, 0.2, 0 } },
        }, yard.things.items[0..3]) |place, thing| {
            world.getComponentMut(thing, Transform).?.* = place;
            world.getComponentMut(thing, components.MeshRenderer).?.setMesh("cube");
        }
        yard.before = try WorldSnapshot.capture(allocator, world);
        return yard;
    }

    fn deinit(self: *Yard) void {
        if (self.before) |*snapshot| snapshot.deinit(allocator);
        self.things.deinit(allocator);
    }

    fn add(self: *Yard, world: *World, random: std.Random, mesh: []const u8) !Entity {
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, Transform.ident.withScale(0.4 + random.float(f32) * 0.8).translate(somewhere(random)));
        var renderer = components.MeshRenderer{};
        renderer.setMesh(mesh);
        renderer.setMaterial(oneOf(random, &materials));
        try world.setComponent(entity, components.MeshRenderer, renderer);
        try self.things.append(allocator, entity);
        return entity;
    }

    /// Which things there are, once some may be gone.
    fn count(self: *Yard, world: *const World) !void {
        self.things.clearRetainingCapacity();
        try self.things.appendSlice(allocator, world.entitiesWith(components.MeshRenderer));
    }
};

fn oneOf(random: std.Random, names: []const []const u8) []const u8 {
    return names[random.uintLessThan(usize, names.len)];
}

fn somewhere(random: std.Random) math.Vec {
    return .{ random.float(f32) * 9 - 4.5, random.float(f32) * 2.5, random.float(f32) * 9 - 5, 0 };
}

fn anyMaterial(random: std.Random, kind: usize) components.MaterialComponent {
    var material = components.MaterialComponent{ .base_color = .{ random.float(f32), random.float(f32), random.float(f32), 1 }, .roughness = random.float(f32), .metallic = random.float(f32) };
    switch (kind % 10) {
        0 => material.alpha = 0.5,
        1 => {
            material.alpha_mode = .cutout;
            material.setBaseColorTexture("assets/leaf.png");
        },
        2 => material.double_sided = true,
        3 => material.model = .toon,
        4 => material.clearcoat = random.float(f32),
        // How deep it is grows with its size.
        5 => {
            material.transmission = 0.9;
            material.thickness = 0.5;
            material.attenuation_distance = 0.4;
            material.attenuation_color = .{ 0.2, 0.8, 0.4, 1 };
        },
        6 => material.unlit = true,
        7 => material.setShader("assets/shaders/stripes.wgsl"),
        else => {},
    }
    return material;
}

const Run = struct {
    pair: *Pair,
    yard: Yard,
    /// Another project's, which the same renderers draw now and then.
    other: World,
    other_yard: Yard,
    random: std.Random,
    edition: u8 = 0,
    /// Frames left in the other world.
    visit: usize = 0,
    /// How far the eye goes in a frame.
    drift: math.Vec = @splat(0),

    /// For who writes it alone: a component that is handed out counts as changed.
    fn place(self: *Run, entity: Entity) *Transform {
        return self.pair.world.getComponentMut(entity, Transform).?;
    }

    fn shown(self: *Run, entity: Entity) *components.MeshRenderer {
        return self.pair.world.getComponentMut(entity, components.MeshRenderer).?;
    }

    /// Every fourth thing goes on in a circle, some of them growing or
    /// shrinking, and so does the eye. They stand still for two frames in six,
    /// and after ten it is the next ones' turn.
    fn walk(self: *Run, step: usize) void {
        if (step % 6 < 2) return;
        self.pair.view.pos += self.drift;
        for (self.yard.things.items, 0..) |thing, index| {
            if (index % 4 != (step / 10) % 4) continue;
            const along = @as(f32, @floatFromInt(step)) * 0.3 + @as(f32, @floatFromInt(index));
            self.place(thing).position += .{ @sin(along) * 0.4, 0, @cos(along) * 0.4, 0 };
            if (index % 8 < 4) self.place(thing).scale *= @splat(1 + 0.1 * @sin(along));
        }
    }

    fn swapWorlds(self: *Run) void {
        std.mem.swap(World, &self.pair.world, &self.other);
        std.mem.swap(Yard, &self.yard, &self.other_yard);
    }

    /// A thing that `what` shows on, if a few looks find one.
    fn pick(self: *Run, what: Edit) Entity {
        const world = &self.pair.world;
        var entity: Entity = undefined;
        for (0..24) |_| {
            entity = self.yard.things.items[self.random.uintLessThan(usize, self.yard.things.items.len)];
            const mesh = world.getComponent(entity, components.MeshRenderer).?.getMesh();
            const worn = world.getComponent(entity, components.MaterialComponent);
            if (switch (what) {
                .animate => std.mem.eql(u8, mesh, "assets/walker.glb"),
                .morph => std.mem.eql(u8, mesh, "assets/morph.glb"),
                .face => worn != null and worn.?.isToon(),
                .unwear => worn != null,
                .unlod => world.getComponent(entity, components.Lod) != null,
                .unoutline => world.getComponent(entity, components.Outline) != null,
                .unface => world.getComponent(entity, components.FaceShading) != null,
                .unflash => world.getComponent(entity, components.HitFlash) != null,
                .unanimate => world.getComponent(entity, components.Animator) != null,
                .unmorph => world.getComponent(entity, components.Morph) != null,
                else => true,
            }) break;
        }
        return entity;
    }

    /// The environment of the world that is shown, one made now if it has none.
    fn weather(self: *Run) !*components.Environment {
        const world = &self.pair.world;
        if (world.getComponent(self.yard.eye, components.Environment) == null) try world.setComponent(self.yard.eye, components.Environment, .{});
        return world.getComponentMut(self.yard.eye, components.Environment).?;
    }

    fn edit(self: *Run, what: Edit) !void {
        const random = self.random;
        const pair = self.pair;
        const yard = &self.yard;
        const world = &pair.world;
        if (yard.things.items.len == 0) return;
        const entity = self.pick(what);
        switch (what) {
            .move => self.place(entity).position = somewhere(random),
            .turn => self.place(entity).rotation = math.quatFromNormAxisAngle(math.normalize3(math.vec3(random.float(f32) - 0.5, 0.3, random.float(f32) - 0.5)), random.float(f32) * std.math.tau),
            .stretch => self.place(entity).scale = .{ 0.2 + random.float(f32) * 2, 0.2 + random.float(f32) * 2, 0.2 + random.float(f32) * 2, 0 },
            .mirror => self.place(entity).scale[0] = -self.place(entity).scale[0],
            .flatten => self.place(entity).scale[1] = if (self.place(entity).scale[1] == 0) 1 else 0,
            // Not under what is under it.
            .parent => world.setParent(entity, yard.things.items[random.uintLessThan(usize, yard.things.items.len)]) catch {},
            .unparent => world.clearParent(entity),
            .mesh => self.shown(entity).setMesh(oneOf(random, &meshes)),
            .material => self.shown(entity).setMaterial(oneOf(random, &materials)),
            .wear => try world.setComponent(entity, components.MaterialComponent, anyMaterial(random, random.uintLessThan(usize, 10))),
            .unwear => world.removeComponent(entity, components.MaterialComponent),
            .visible => self.shown(entity).visible = !self.shown(entity).visible,
            .casts => self.shown(entity).cast_shadows = !self.shown(entity).cast_shadows,
            .receives => self.shown(entity).receive_shadows = !self.shown(entity).receive_shadows,
            .detail => self.shown(entity).detail_levels = !self.shown(entity).detail_levels,
            .lod => {
                var steps = components.Lod{ .distance1 = 4 + random.float(f32) * 8, .cull_distance = if (random.boolean()) 14 else 0 };
                steps.setMesh1("sphere");
                try world.setComponent(entity, components.Lod, steps);
            },
            .unlod => world.removeComponent(entity, components.Lod),
            .outline => try world.setComponent(entity, components.Outline, .{ .width = random.float(f32) * 12 }),
            .unoutline => world.removeComponent(entity, components.Outline),
            .face => {
                var face = components.FaceShading{ .head = yard.things.items[0] };
                face.setTexture("assets/tiles.png");
                try world.setComponent(entity, components.FaceShading, face);
            },
            .unface => world.removeComponent(entity, components.FaceShading),
            .flash => try world.setComponent(entity, components.HitFlash, .{ .strength = 1 }),
            .unflash => world.removeComponent(entity, components.HitFlash),
            .animate => {
                var animator = components.Animator{ .time = random.float(f32) };
                animator.setClip("Walk");
                try world.setComponent(entity, components.Animator, animator);
            },
            .unanimate => world.removeComponent(entity, components.Animator),
            .morph => try world.setComponent(entity, components.Morph, .{ .weights = .{ random.float(f32) * 2, random.float(f32), 0, 0 } }),
            .unmorph => world.removeComponent(entity, components.Morph),
            .occluder => if (world.getComponent(entity, components.Occluder) == null) try world.setComponent(entity, components.Occluder, .{}) else world.removeComponent(entity, components.Occluder),
            .add => _ = try yard.add(world, random, oneOf(random, &meshes)),
            .remove => {
                world.destroyEntity(entity);
                try yard.count(world);
            },
            .probe => try world.setComponent(entity, components.ReflectionProbe, .{ .size = .{ 2 + random.float(f32) * 6, 5, 2 + random.float(f32) * 6, 0 }, .resolution = 16 }),
            .unprobe => if (world.entitiesWith(components.ReflectionProbe).len > 0) world.removeComponent(world.entitiesWith(components.ReflectionProbe)[0], components.ReflectionProbe),
            .sun => {
                world.getComponentMut(yard.sun, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3_right, -0.3 - random.float(f32) * 1.2);
                world.getComponentMut(yard.sun, components.LightComponent).?.shadow_cascades = 1 + random.uintLessThan(u32, 4);
            },
            .lamp => {
                world.getComponentMut(yard.lamp, Transform).?.position = somewhere(random) + math.vec3(0, 2, 0);
                world.getComponentMut(yard.lamp, components.LightComponent).?.kind = if (random.boolean()) .point else .spot;
            },
            .environment => if (world.getComponent(yard.eye, components.Environment) == null) try world.setComponent(yard.eye, components.Environment, .{ .fog = .linear }) else world.removeComponent(yard.eye, components.Environment),
            .air => {
                const environment = try self.weather();
                environment.air = !environment.air;
                environment.air_density = 0.02 + random.float(f32) * 0.2;
            },
            .cloud => if (world.entitiesWith(components.FogVolume).len == 0)
                try world.setComponent(yard.lamp, components.FogVolume, .{ .size = @splat(2 + random.float(f32) * 6), .density = 0.5 })
            else
                world.removeComponent(yard.lamp, components.FogVolume),
            .full_sky => {
                const environment = try self.weather();
                environment.sky = .atmosphere;
                environment.atmosphere_model = if (environment.atmosphere_model == .full) .simple else .full;
                environment.time_of_day = random.float(f32) * 24;
            },
            .edit_picture => {
                self.edition +%= 37;
                try pair.checker("assets/tiles.png", .{ self.edition, 90, 200, 255 }, .{ 250, 240, self.edition, 255 });
                pair.edited("assets/tiles.png");
            },
            .edit_material => {
                self.edition +%= 1;
                var buffer: [96]u8 = undefined;
                try pair.write("assets/materials/clay.json", try std.fmt.bufPrint(&buffer, "{{\"base_color\":[0.{d},0.5,0.2,1],\"roughness\":0.5}}", .{self.edition % 10}));
                pair.edited("assets/materials/clay.json");
            },
            .edit_model => {
                self.edition +%= 1;
                const bytes = try if (self.edition % 2 == 0) fixtures.twoNodeGltf(allocator) else fixtures.triangleGltf(allocator);
                defer allocator.free(bytes);
                try pair.write("assets/two.gltf", bytes);
                pair.edited("assets/two.gltf");
            },
            .snapshot => {
                const now = try WorldSnapshot.capture(allocator, world);
                yard.before.?.deinit(allocator);
                yard.before = now;
            },
            .restore => {
                try yard.before.?.restore(world);
                try yard.count(world);
            },
            .other_world => if (self.visit == 0) {
                self.swapWorlds();
                self.visit = 1 + random.uintLessThan(usize, 3);
            },
            .look => {
                const turn = random.float(f32) * std.math.tau;
                const away = 1 + random.float(f32) * 12;
                pair.view.pos = .{ @sin(turn) * away, 0.3 + random.float(f32) * 4, @cos(turn) * away, 1 };
                pair.view.forward = math.normalize3(math.vec3(random.float(f32) * 2 - 1, 1, random.float(f32) * 2 - 1) - pair.view.pos);
                self.drift = if (random.boolean()) .{ random.float(f32) * 0.4 - 0.2, 0, random.float(f32) * 0.4 - 0.2, 0 } else @splat(0);
            },
            .look_closely => {
                pair.view.pos = world.getComponent(entity, Transform).?.position + math.vec3(0.4, 0.2, 0.7);
                pair.view.pos[3] = 1;
                pair.view.forward = math.normalize3(math.vec3(-0.4, -0.2, -0.7));
            },
            .lens => {
                pair.view.fov_y = math.toRadians(10 + random.float(f32) * 90);
                pair.view.mode = if (random.uintLessThan(u8, 3) == 0) .orthographic else .perspective;
            },
            .culling => for (&pair.renderers) |*renderer| {
                renderer.culling_enabled = !renderer.culling_enabled;
            },
            .post => try world.setComponent(yard.eye, components.PostProcess, .{ .taa = random.boolean(), .motion_blur = if (random.boolean()) 1 else 0, .ssr = if (random.boolean()) 1 else 0 }),
        }
    }

    /// A picture somebody asks for between two of the window's frames.
    fn ask(self: *Run) !void {
        for (&self.pair.renderers) |*renderer| renderer.readback = true;
        defer for (&self.pair.renderers) |*renderer| {
            renderer.readback = false;
        };
        _ = try self.pair.frame("a picture asked for");
    }
};

/// `patient`: as a program keeps them (`Keeping.patient`).
fn play(way: Way, seed: u64, patient: bool) !void {
    const pair = try Pair.create(way);
    defer pair.destroy();
    pair.kept().kept.patient = patient;
    try kept_tests.writeFiles(pair);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var run = Run{ .pair = pair, .yard = try .init(&pair.world, random, 24), .other = World.init(allocator), .other_yard = undefined, .random = random };
    defer run.yard.deinit();
    defer run.other.deinit();
    run.other_yard = try .init(&run.other, random, 6);
    defer run.other_yard.deinit();
    var done: std.ArrayList(u8) = .empty;
    defer done.deinit(allocator);
    var most_hidden: u64 = 0;
    // Its own numbers: what is edited stays what the seeds were chosen for.
    var drawing = std.Random.DefaultPrng.init(seed ^ 0x5ca1e);
    const how = drawing.random();
    for (0..30) |step| {
        done.clearRetainingCapacity();
        run.walk(step);
        if (how.uintLessThan(u8, 4) == 0) {
            const size = how.uintLessThan(usize, sizes.len);
            pair.settings.resolution = sizes[size];
            try done.print(allocator, " size-{d}", .{size});
        }
        // Many before the first frame: some of everything is there from the start.
        for (0..if (step == 0) 40 else random.uintLessThan(usize, 8)) |_| {
            const what = random.enumValue(Edit);
            if (starts_over.contains(what) and random.uintLessThan(u8, 4) > 0) continue;
            try done.print(allocator, " {t}", .{what});
            try run.edit(what);
        }
        pair.time += 1.0 / 60.0;
        errdefer std.debug.print("\n[kept draws] seed 0x{x}, frame {d}, after:{s}\n", .{ seed, step, done.items });
        if (how.uintLessThan(u8, 5) == 0) try run.ask();
        _ = try pair.frame("something else is done");
        if (way == .hiding) most_hidden = @max(most_hidden, pair.hidden().instances);
        if (run.visit > 0) {
            run.visit -= 1;
            if (run.visit == 0) run.swapWorlds();
        }
    }
    if (way == .hiding) try std.testing.expect(most_hidden > 0);
}

// The seeds are chosen for what they catch: with any one of the things a draw is
// made from not heard of, at least one of these fails.

test "kept draws: whatever is done at random, the picture is the one collected anew" {
    try play(.here, 1, false);
}

test "kept draws: and so when the GPU lays them out" {
    try play(.gpu, 2, false);
}

test "kept draws: and so when what others hide is left out" {
    try play(.hiding, 6, false);
}

test "kept draws: and so when only what changed of a shadow map is drawn" {
    try play(.shadows, 3, false);
}

test "kept draws: and so as a program keeps them, which draws a world twice first" {
    try play(.gpu, 8, true);
}
