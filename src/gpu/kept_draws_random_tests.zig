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
const png_fixture = @import("../image/png_fixture.zig");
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
    shape,
    unshape,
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

/// What lies on a surface and over it, what it is laid out by, and pictures too
/// large for all of them to be there: in runs of their own, so that the others
/// find what they always found.
const Surface = enum {
    soil,
    wash,
    dig,
    lay_out,
    paint,
    takes,
    decal,
    own_decal,
    undecal,
    move_decal,
    change_decal,
    origin,
};

/// After these every draw is made again, which hides what one was not told of:
/// they are done a quarter as often.
const starts_over = std.EnumSet(Edit).initMany(&.{ .edit_picture, .edit_material, .edit_model, .restore, .other_world });

const meshes = [_][]const u8{ "cube", "cube", "cube", "sphere", "plane", "cone", "torus", "assets/two.gltf", "assets/two.gltf#Left", "assets/statue.glb", "assets/walker.glb", "assets/morph.glb", "assets/face.glb", "assets/looks.glb", "", "assets/none.glb" };
const materials = [_][]const u8{ "", "blue", "#8040c0", "metal", "gold", "assets/tiles.png", "assets/leaf.png", "assets/materials/clay.json", "assets/none.png" };
/// 256 pixels a side. All of these can be there at once, but not with those of
/// what stands far away, which nobody comes near to.
const large = [_][]const u8{ "assets/large_0.png", "assets/large_1.png", "assets/large_2.png", "assets/large_3.png" };
const far_away = [_][]const u8{ "assets/far_0.png", "assets/far_1.png", "assets/far_2.png" };
const large_side = 256;
const large_megabytes = 2;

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
        for (world.entitiesWith(components.MeshRenderer)) |entity| if (world.getName(entity) == null) try self.things.append(allocator, entity);
    }

    /// What has a name, which no edit finds: three things that nobody comes near
    /// to, each with a large picture of its own; and with `wall` one that hides
    /// the left half of the yard from `before_the_wall`, whatever is in it, and
    /// something that stands right behind it.
    fn addLasting(self: *Yard, world: *World, wall: bool) !void {
        for (far_away, 0..) |picture, index| {
            try stand(world, "Far away", picture, Transform.ident.withScale(6).translate(.{ @as(f32, @floatFromInt(index)) * 20 - 20, 2, -70, 0 }));
        }
        if (wall) {
            try stand(world, "Wall", "white", .{ .position = .{ -3.75, 2, 6.5, 0 }, .scale = .{ 8.5, 6, 0.3, 0 } });
            try stand(world, "Behind the wall", large[0], .{ .position = .{ -2.5, 1, 5, 0 } });
        }
        const now = try WorldSnapshot.capture(allocator, world);
        self.before.?.deinit(allocator);
        self.before = now;
    }
};

const before_the_wall = [2]math.Vec{ .{ 0, 1.2, 11, 1 }, .{ 0, 1, 0, 1 } };

fn stand(world: *World, name: []const u8, material: []const u8, place: Transform) !void {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, place);
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
}

fn writeLarge(pair: *Pair) !void {
    const texels = try allocator.alloc(u8, large_side * large_side * 4);
    defer allocator.free(texels);
    for (large ++ far_away, 0..) |path, seed| {
        var prng = std.Random.DefaultPrng.init(seed + 1);
        const random = prng.random();
        // Blotches of eight pixels and of one: every level is another picture.
        for (0..large_side) |row| for (0..large_side) |column| {
            const blotch: u8 = @truncate(((row / 8) *% 2654435761 +% (column / 8) *% 40503 +% seed *% 97) >> 5);
            const value = blotch / 2 + random.uintLessThan(u8, 90);
            texels[(row * large_side + column) * 4 ..][0..4].* = .{ value, value / 2 + 60, 255 - value, 255 };
        };
        const bytes = try png_fixture.encodeStored(allocator, large_side, large_side, texels);
        defer allocator.free(bytes);
        try pair.write(path, bytes);
        var buffer: [64]u8 = undefined;
        try pair.write(try std.fmt.bufPrint(&buffer, "{s}.import.json", .{path}), "{\"compress\": false}");
    }
}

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

/// How large a picture lies on a thing: from many times over to a tenth of it.
fn scaleOf(random: std.Random) math.Vec {
    const scale = [_]f32{ 0.1, 0.25, 0.5, 1, 3 };
    return @splat(scale[random.uintLessThan(usize, scale.len)]);
}

fn anyDecal(random: std.Random, own: bool) components.Decal {
    var decal = components.Decal{
        .color = .{ random.float(f32), random.float(f32), random.float(f32), 0.5 + random.float(f32) / 2 },
        .size = .{ 0.5 + random.float(f32) * 4, 0.5 + random.float(f32) * 3, 0.5 + random.float(f32) * 4, 0 },
        .blend = if (random.uintLessThan(u8, 4) == 0) .multiply else .alpha,
        .normal_fade = random.float(f32),
        .order = random.intRangeAtMost(i32, -1, 1),
        .lit = random.boolean(),
        .only_parent = own,
        .fade_distance = if (random.uintLessThan(u8, 4) == 0) 4 + random.float(f32) * 10 else 0,
    };
    decal.setTexture(if (random.boolean()) "assets/tiles.png" else oneOf(random, &large));
    return decal;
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
                .shape => std.mem.eql(u8, mesh, "assets/face.glb"),
                .unshape => world.getComponent(entity, components.BlendShapes) != null,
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

    fn change(self: *Run, what: Surface) !void {
        const random = self.random;
        const yard = &self.yard;
        const world = &self.pair.world;
        if (yard.things.items.len == 0) return;
        const entity = yard.things.items[random.uintLessThan(usize, yard.things.items.len)];
        const decals = world.entitiesWith(components.Decal);
        const some: ?Entity = if (decals.len > 0) decals[random.uintLessThan(usize, decals.len)] else null;
        switch (what) {
            .soil => {
                var wear = components.SurfaceWear{ .patch_size = 0.2 + random.float(f32), .moves = random.boolean() };
                for (0..2) |_| switch (random.uintLessThan(u8, 6)) {
                    0 => wear.dirt = random.float(f32),
                    1 => wear.dust = random.float(f32),
                    2 => wear.moss = random.float(f32),
                    3 => wear.snow = random.float(f32),
                    4 => wear.wetness = random.float(f32),
                    else => wear.edge_wear = random.float(f32),
                };
                if (random.uintLessThan(u8, 3) == 0) wear.setMaskTexture(oneOf(random, &large));
                try world.setComponent(entity, components.SurfaceWear, wear);
            },
            .wash => {
                const worn = world.entitiesWith(components.SurfaceWear);
                if (worn.len > 0) world.removeComponent(worn[random.uintLessThan(usize, worn.len)], components.SurfaceWear);
            },
            .dig => {
                var deep = anyMaterial(random, 8);
                deep.depth = 0.02 + random.float(f32) * 0.3;
                deep.depth_cut = random.uintLessThan(u8, 4) == 0;
                deep.setHeightTexture(oneOf(random, &large));
                if (random.boolean()) deep.setBaseColorTexture(oneOf(random, &large));
                try world.setComponent(entity, components.MaterialComponent, deep);
            },
            .lay_out => {
                var laid = anyMaterial(random, 8);
                laid.mapping = if (random.boolean()) .world else .object;
                laid.uv_scale = scaleOf(random);
                laid.setBaseColorTexture(oneOf(random, &large));
                try world.setComponent(entity, components.MaterialComponent, laid);
            },
            .paint => {
                var painted = anyMaterial(random, random.uintLessThan(usize, 10));
                painted.uv_scale = scaleOf(random);
                painted.setBaseColorTexture(oneOf(random, &large));
                if (random.uintLessThan(u8, 3) == 0) painted.setNormalTexture(oneOf(random, &large));
                try world.setComponent(entity, components.MaterialComponent, painted);
            },
            .takes => self.shown(entity).receive_decals = !self.shown(entity).receive_decals,
            .decal, .own_decal => {
                const mark = try world.createNamedEntity("Mark");
                var laid = Transform.ident.withRotation(math.normalize3(math.vec3(random.float(f32) - 0.5, 1, random.float(f32) - 0.5)), random.float(f32) * std.math.tau);
                if (what == .decal) laid = laid.translate(somewhere(random));
                try world.setComponent(mark, Transform, laid);
                if (what == .own_decal) try world.setParent(mark, entity);
                try world.setComponent(mark, components.Decal, anyDecal(random, what == .own_decal));
            },
            .undecal => if (some) |mark| world.destroyEntity(mark),
            .move_decal => if (some) |mark| {
                self.place(mark).position += math.vec3(random.float(f32) - 0.5, random.float(f32) * 0.4 - 0.2, random.float(f32) - 0.5);
            },
            .change_decal => if (some) |mark| {
                const own = world.getComponent(mark, components.Decal).?.only_parent;
                world.getComponentMut(mark, components.Decal).?.* = anyDecal(random, own);
            },
            .origin => {
                const cells = [_]i32{ 0, 3, -2, 40 };
                try world.setComponent(yard.eye, components.FloatingOrigin, .{ .cell = 1, .origin_x = cells[random.uintLessThan(usize, 4)], .origin_y = cells[random.uintLessThan(usize, 3)], .origin_z = cells[random.uintLessThan(usize, 4)] });
            },
        }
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
            .shape => {
                var worn = components.BlendShapes{};
                for ([_][]const u8{ "Shape012", "Shape077", "Shape150", "199" }) |name| if (random.boolean()) try worn.set(name, random.float(f32) * 2);
                try world.setComponent(entity, components.BlendShapes, worn);
            },
            .unshape => world.removeComponent(entity, components.BlendShapes),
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
        self.pair.hasty = false;
        self.pair.asked = true;
        defer self.pair.asked = false;
        for (&self.pair.renderers) |*renderer| renderer.readback = true;
        defer for (&self.pair.renderers) |*renderer| {
            renderer.readback = false;
        };
        _ = try self.pair.frame("a picture asked for");
    }
};

const Options = struct {
    /// As a program keeps them (`Keeping.patient`).
    patient: bool = false,
    /// With all that `Surface` is about.
    surfaces: bool = false,
};

fn play(way: Way, seed: u64, options: Options) !void {
    const pair = try Pair.create(way);
    defer pair.destroy();
    // Both, for where the other keeps its draws too.
    for (&pair.renderers) |*renderer| renderer.kept.patient = options.patient;
    try kept_tests.writeFiles(pair);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var run = Run{ .pair = pair, .yard = try .init(&pair.world, random, 24), .other = World.init(allocator), .other_yard = undefined, .random = random };
    defer run.yard.deinit();
    if (options.surfaces) {
        try writeLarge(pair);
        pair.stream(large_megabytes);
        try run.yard.addLasting(&pair.world, way == .hiding);
    }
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
            if (options.surfaces and random.boolean()) {
                const what = random.enumValue(Surface);
                try done.print(allocator, " {t}", .{what});
                try run.change(what);
                continue;
            }
            const what = random.enumValue(Edit);
            if (starts_over.contains(what) and random.uintLessThan(u8, 4) > 0) continue;
            try done.print(allocator, " {t}", .{what});
            try run.edit(what);
        }
        pair.time += 1.0 / 60.0;
        // Two frames in ten from where something is hidden, whatever was done:
        // two, since a wall that was hidden itself hides nothing in the next.
        const walled = options.surfaces and way == .hiding and step % 10 >= 6 and step % 10 < 8;
        const seen_from = pair.view;
        const culled = pair.kept().culling_enabled;
        if (walled) {
            pair.view = .lookingAt(before_the_wall[0], before_the_wall[1]);
            for (&pair.renderers) |*renderer| renderer.culling_enabled = true;
        }
        // Without a `resolution` a window's frame goes into the ones after it.
        const hasty = options.surfaces and random.uintLessThan(u8, 3) == 0 and pair.world.entitiesWith(components.ReflectionProbe).len == 0 and pair.world.entitiesWith(components.PostProcess).len == 0;
        errdefer std.debug.print("\n[kept draws] seed 0x{x}, frame {d}{s}{s}, after:{s}\n", .{ seed, step, if (hasty) " (a window's)" else "", if (walled) " before the wall" else "", done.items });
        if (how.uintLessThan(u8, 5) == 0) try run.ask();
        pair.hasty = hasty;
        _ = try pair.frame("something else is done");
        if (way == .hiding) most_hidden = @max(most_hidden, pair.hidden().instances);
        if (walled) {
            pair.view = seen_from;
            for (&pair.renderers) |*renderer| renderer.culling_enabled = culled;
        }
        if (run.visit > 0) {
            run.visit -= 1;
            if (run.visit == 0) run.swapWorlds();
        }
    }
    if (way == .hiding) try std.testing.expect(most_hidden > 0);
}

// The seeds of the first five are chosen for what they catch: with any one of the
// things a draw is made from not heard of, at least one of these fails. What the
// five after them play has a test for each rule: `surface_changes` in
// `kept_draws_render_tests.zig`, `kept_textures_render_tests.zig` and
// `kept_decals_render_tests.zig`.

test "kept draws: whatever is done at random, the picture is the one collected anew" {
    try play(.here, 1, .{});
}

test "kept draws: and so when the GPU lays them out" {
    try play(.gpu, 2, .{});
}

test "kept draws: and so when what others hide is left out" {
    try play(.hiding, 6, .{});
}

test "kept draws: and so when only what changed of a shadow map is drawn" {
    try play(.shadows, 3, .{});
}

test "kept draws: and so as a program keeps them, which draws a world twice first" {
    try play(.gpu, 8, .{ .patient = true });
}

test "kept draws: whatever is done to surfaces, decals and large pictures, the picture is the one collected anew" {
    try play(.here, 1, .{ .surfaces = true });
}

test "kept draws: and so when the GPU lays such surfaces out" {
    try play(.gpu, 2, .{ .surfaces = true });
}

test "kept draws: and so when what others hide of them is left out" {
    try play(.hiding, 137, .{ .surfaces = true });
}

test "kept draws: and so when only what they changed of a shadow map is drawn" {
    try play(.shadows, 5, .{ .surfaces = true });
}

test "kept draws: and so as a program keeps them" {
    try play(.gpu, 4, .{ .surfaces = true, .patient = true });
}
