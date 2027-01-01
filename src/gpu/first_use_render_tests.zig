//! What a running game first asks for costs no frame its compile
//! (docs/RENDERING.md → "Spikes"): what a scene and the prefabs it names are
//! drawn through is made before the scene is seen, and what comes later is made
//! on another thread while the frames go on without it. A picture that is read
//! back waits for all of it.
//!
//! Counted and not timed: how many pipelines the frame's own thread asks for.
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const forward = @import("forward_pipeline.zig");
const frame_costs = @import("frame_costs.zig");
const headless = @import("headless.zig");
const height_map = @import("../terrain/height_map.zig");
const lit_ahead = @import("lit_ahead.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;
const light_picture = @import("light_picture.zig");
const light_probes = @import("light_probes.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const surface_render = @import("surface_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Entity = @import("../ecs/world.zig").Entity;
const SlowDisk = @import("environment_async_render_tests.zig").SlowDisk;
const cloth = @import("../cloth/cloth.zig");
const components = @import("../components/mod.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const film_stage = @import("../story/film_stage.zig");
const prefab = @import("../scene/prefab.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Decal = components.Decal;
const Material = components.MaterialComponent;
pub const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const SurfaceWear = components.SurfaceWear;
const Texel = surface_render.Texel;
/// Small, since pictures are only told apart here: a software GPU draws many.
const size = 160;

pub const camera = world_renderer.EntityCamera.lookingAt(math.vec3(1.1, 1.5, 1.7), math.vec3(0, 0, 0));
const gray = Material{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9 };
const away = math.vec3(60, 0, 60);

/// From here on nothing is made beside the frames until `Builder.finish`, or
/// whoever calls this, has it made: a frame between is no matter of luck.
pub fn hold(builder: *pipeline_builder.Builder) !void {
    if (builder.workers == null) builder.workers = try .createWith(allocator, 1);
    builder.workers.?.stop();
}

/// A window over the slab's world: it loads as it draws, and is warmed up.
pub const Window = struct {
    slab: Slab,
    target: world_renderer.ColorTarget,
    registry: ComponentRegistry,
    prefabs: prefab.Library,
    /// What its frames asked for on their own thread, once the scene was warm:
    /// render pipelines, and compute pipelines.
    asked: u64 = 0,
    asked_compute: u64 = 0,
    /// Whether a new scene is waited for, as in a game's window, or drawn at once
    /// as in the editor's, where one is open already.
    waits: bool = true,
    settings: rendering_settings.Settings = .{},
    /// The scene's seconds in the last frame, and how many of them one takes.
    seconds: f32 = 0,
    pace: f32 = 0,

    fn init(self: *Window) !void {
        return self.initOn(false);
    }

    /// With `sparing`, as on a card whose driver takes seconds for one lit
    /// pipeline (`lit_ahead_tests.zig`); else all of them are there at the start,
    /// whatever card this is.
    pub fn initOn(self: *Window, sparing: bool) !void {
        try self.slab.init();
        errdefer self.slab.deinit();
        try self.slab.paint("heights", heights);
        var mesh = components.MeshRenderer{};
        mesh.setMesh("plane");
        mesh.setMaterial("#ffffff");
        try self.slab.world.setComponent(self.slab.floor, components.MeshRenderer, mesh);
        try self.slab.wear(gray);
        self.registry = .init(allocator);
        errdefer self.registry.deinit();
        try components.registerBuiltins(&self.registry);
        self.prefabs = .init(allocator, &self.registry, null);
        self.target = try .create(self.slab.renderer.device, size, size);
        self.asked = 0;
        self.asked_compute = 0;
        self.waits = true;
        self.settings = .{};
        self.seconds = 0;
        self.pace = 0;
        self.slab.renderer.setAssetLoading(.background);
        // However long the light that bounces takes: what a window does without is for `light_behind_tests.zig`.
        self.slab.renderer.bounced.behind.patience = null;
        self.slab.renderer.pipeline.sparing = sparing;
        // Whatever the card here gains by them.
        self.slab.renderer.pipeline.leans = true;
        self.slab.renderer.warmUp();
    }

    pub fn deinit(self: *Window) void {
        self.target.deinit();
        self.prefabs.deinit();
        self.registry.deinit();
        self.slab.deinit();
    }

    /// The first frames of the scene, until all it shows is loaded.
    fn open(self: *Window) !void {
        try self.frame();
        try self.settle();
        self.asked = 0;
    }

    /// One frame, as the hosts draw it.
    pub fn frame(self: *Window) !void {
        const before = [2]u64{ pipeline_share.asked, pipeline_share.asked_compute };
        self.seconds += self.pace;
        self.slab.renderer.warmScene(&self.slab.world, &self.prefabs, self.settings, self.waits);
        try self.slab.renderer.renderWithSettings(&self.slab.world, camera.camera(), &self.target, self.seconds, self.settings);
        self.asked += pipeline_share.asked - before[0];
        self.asked_compute += pipeline_share.asked_compute - before[1];
    }

    /// Frames until every file is there, and one more.
    pub fn settle(self: *Window) !void {
        for (0..4000) |_| {
            try self.frame();
            if (self.slab.renderer.assets.pendingCount() == 0) return self.frame();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.NeverLoaded;
    }

    /// Frames until the workers have had nothing to do for so long that a hard sun's lean pipelines are begun.
    pub fn rest(self: *Window) !void {
        for (0..lit_ahead.quiet_frames) |_| try self.frame();
    }

    /// Frames until those are there for all that is drawn.
    fn settleLean(self: *Window) !void {
        for (0..20_000) |_| {
            if (isSettled(&self.slab.renderer.pipeline)) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            try self.frame();
        }
        return error.NeverMade;
    }

    /// What the last frame shows.
    pub fn shown(self: *Window) !Shot {
        const shared = try headless.sharedDevice();
        return .{ .pixels = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &self.target) };
    }

    /// The same world on a screenshot, by a renderer that draws nothing else.
    pub fn still(self: *Window) !Shot {
        const shared = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(self.slab.root);
        return self.readBack(&renderer);
    }

    pub fn readBack(self: *Window, renderer: *world_renderer.WorldRenderer) !Shot {
        const shared = try headless.sharedDevice();
        return .{ .pixels = try headless.renderToPixels(allocator, renderer, shared.instance, &self.slab.world, camera.camera(), size, size, 0, null) };
    }

    /// How often something was not there yet when a frame asked for it.
    fn lacked(self: *const Window) u64 {
        return self.slab.renderer.pipeline.builder.lacked;
    }

    fn put(self: *Window, name: []const u8, place: math.Vec, decal: Decal) !Entity {
        const entity = try self.slab.world.createNamedEntity(name);
        try self.slab.world.setComponent(entity, Transform, Transform.ident.translate(place));
        try self.slab.world.setComponent(entity, Decal, decal);
        try self.slab.world.setComponent(entity, Material, .{ .base_color = .{ 0.8, 0.1, 0.1, 1 }, .roughness = 0.3 });
        return entity;
    }

    pub fn cube(self: *Window, name: []const u8, place: math.Vec, look: Material) !Entity {
        const entity = try self.slab.world.createNamedEntity(name);
        try self.slab.world.setComponent(entity, Transform, Transform.ident.withScale(0.4).translate(place));
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial("#ffffff");
        try self.slab.world.setComponent(entity, components.MeshRenderer, mesh);
        try self.slab.world.setComponent(entity, Material, look);
        return entity;
    }

    fn move(self: *Window, entity: Entity, place: math.Vec) !void {
        const transform = self.slab.world.getComponentMut(entity, Transform).?;
        transform.position = place;
    }
};

/// Round stones.
fn heights(u: f32, v: f32) Texel {
    return @splat(0.5 + 0.5 * @sin(u * 5 * std.math.tau) * @sin(v * 5 * std.math.tau));
}

pub fn deep(base: Material) Material {
    var look = base;
    look.depth = 0.1;
    look.setHeightTexture("assets/heights.png");
    return look;
}

/// A crate that is worn, with a mark on it, and has another thing made.
const crate =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Crate", "parent": null, "components": {
    \\    "Transform": { "position": [0, 0.2, 0], "scale": [0.4, 0.4, 0.4] },
    \\    "MeshRenderer": { "mesh": "cube", "material": "#ffffff" },
    \\    "Material": { "tiling": "scattered", "double_sided": true },
    \\    "SurfaceWear": { "dirt": 0.6, "moves": true },
    \\    "Spawner": { "prefab_path": "prefabs/leaf.json" } } },
    \\  { "id": 1, "name": "Stamp", "parent": 0, "components": {
    \\    "Transform": { "position": [0, 0.5, 0] },
    \\    "Decal": { "size": [0.5, 0.5, 0.5], "lit": true, "blend": "multiply" } } } ] }
;
const leaf =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Leaf", "parent": null, "components": {
    \\    "Transform": { "position": [0.3, 0.2, 0.3], "scale": [0.3, 0.3, 0.3] },
    \\    "MeshRenderer": { "mesh": "cube", "material": "#ffffff" },
    \\    "Material": { "mapping": "object", "depth": 0.05, "height_texture": "assets/heights.png", "roughness": 0.2 } } } ] }
;

test "first use: a scene, what it hides, the prefabs it names and its other camera are drawn through what was made before its first frame" {
    const Comes = enum { worn, hidden, mark, crate, leaf, camera };
    for ([_]bool{ false, true }) |graded| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        const world = &window.slab.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = graded });
        try world.setComponent(eye, components.PostProcess, if (graded) .{ .ssr = 1 } else .{ .exposure = 0.5 });
        const worn = try window.cube("Worn", away, gray);
        try world.setComponent(worn, SurfaceWear, .{ .snow = 0.6, .wetness = 0.8 });
        const mark = try window.put("Mark", away, .{ .size = .{ 0.6, 0.3, 0.6, 0 }, .lit = true });
        const hidden = try window.cube("Hidden", math.vec3(-0.5, 0.2, 0), if (graded) deep(.{ .roughness = 0.2 }) else gray);
        world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;
        if (graded) {
            // Another kind of picture, one for a probe, and what mirrors.
            try world.setComponent(try world.createNamedEntity("Sky"), components.Environment, .{});
            const probe = try world.createNamedEntity("Probe");
            try world.setComponent(probe, Transform, .{ .position = math.vec3(0, 0.6, 0) });
            try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 3, 3, 3, 0 }, .resolution = 16, .realtime = true });
            try world.setComponent(window.slab.floor, Material, .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.1 });
            try window.prefabs.setText("prefabs/crate.json", crate);
            try window.prefabs.setText("prefabs/leaf.json", leaf);
            var spawner = components.Spawner{};
            spawner.setPrefabPath("prefabs/crate.json");
            try world.setComponent(try world.createNamedEntity("Maker"), components.Spawner, spawner);
        }

        try window.open();
        const lacked = window.lacked();
        // Few in the plain picture: a software GPU takes long over each pipeline.
        const all: []const Comes = if (graded) &.{ .worn, .hidden, .mark, .crate, .leaf } else &.{ .worn, .mark, .camera };
        for (all) |comes| {
            var diag = prefab.Diag{};
            switch (comes) {
                .worn => try window.move(worn, math.vec3(0.5, 0.2, 0.2)),
                .hidden => world.getComponentMut(hidden, components.MeshRenderer).?.visible = true,
                .mark => try window.move(mark, math.vec3(0.1, 0, 0.5)),
                .crate => _ = try prefab.instantiate(allocator, &window.prefabs, world, "prefabs/crate.json", null, null, &diag),
                .leaf => _ = try prefab.instantiate(allocator, &window.prefabs, world, "prefabs/leaf.json", null, null, &diag),
                .camera => world.getComponentMut(eye, components.CameraComponent).?.active = true,
            }
            try window.settle();
            std.debug.print("first use: graded {}, {t} comes into the picture: {d} pipelines asked for on the frame's thread, {d} not there\n", .{ graded, comes, window.asked, window.lacked() - lacked });
        }
        try expectEqual(0, window.asked);
        try expectEqual(lacked, window.lacked());
        const shown = try window.shown();
        defer shown.deinit();
        const still = try window.still();
        defer still.deinit();
        try expectEqual(0, shown.furthest(still));
    }
}

test "first use: spawning a ball with fur asks for no pipelines, even for motion and shadows, with bounced light and without" {
    for ([_]components.EnvironmentBouncedLight{ .off, .low }) |light| try spawnFur(light);
}

fn spawnFur(light: components.EnvironmentBouncedLight) !void {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const world = &window.slab.world;
    const renderer = &window.slab.renderer;
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .taa = true });
    try world.setComponent(try world.createNamedEntity("Sky"), components.Environment, .{ .bounced_light = light });
    window.settings.resolution = .{ .scale = 1, .upscaler = .spatial };
    const path = "prefabs/ball.json";
    try window.prefabs.setText(path,
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Ball","parent":null,"components":{
        \\  "Transform":{"position":[0,0.5,0]},
        \\  "MeshRenderer":{"mesh":"sphere","material":"#ffffff"},
        \\  "Fur":{"quality":"full","wind":[0.1,0,0]}}}]}
    );
    var spawner = components.Spawner{};
    spawner.setPrefabPath(path);
    try world.setComponent(try world.createNamedEntity("Maker"), components.Spawner, spawner);
    try window.open();
    try expectEqual(0, renderer.fur_draws.items.len);
    try expectEqual(light != .off, renderer.pipeline.probes);
    window.asked_compute = 0;
    var diag = prefab.Diag{};
    _ = wgpu.wgpuDevicePoll(renderer.device, @intFromBool(true), null);
    const start = std.Io.Timestamp.now(io, .awake);
    _ = try prefab.instantiate(allocator, &window.prefabs, world, path, null, null, &diag);
    try window.frame();
    const encoded: f64 = @floatFromInt(start.durationTo(.now(io, .awake)).toNanoseconds());
    _ = wgpu.wgpuDevicePoll(renderer.device, @intFromBool(true), null);
    const elapsed: f64 = @floatFromInt(start.durationTo(.now(io, .awake)).toNanoseconds());
    std.debug.print("fur spawn frame, bounced light {t}: {d:.3} ms to submit, {d:.3} ms through GPU completion, {d} render and {d} compute pipelines requested\n", .{ light, encoded / std.time.ns_per_ms, elapsed / std.time.ns_per_ms, window.asked, window.asked_compute });
    try expectEqual(1, renderer.fur_draws.items.len);
    try expectEqual(6, renderer.fur_draws.items[0].fur_shadow_layers);
    try expectEqual(0, window.asked);
    try expectEqual(0, window.asked_compute);
}

test "first use: without spawning, only a scene with fur prepares the hidden skinned triangles" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const renderer = &window.slab.renderer;
    var plain = @import("../ecs/world.zig").World.init(allocator);
    defer plain.deinit();
    window.settings.resolution = .{ .scale = 1, .upscaler = .temporal };
    renderer.warmScene(&plain, &window.prefabs, window.settings, true);
    try expect(renderer.pipeline.fur.map_layout == null);
    try expect(renderer.velocity == null);

    const world = &window.slab.world;
    const glb = try @import("../assets/anim_fixtures.zig").walkerGlb(allocator);
    defer allocator.free(glb);
    try window.slab.tmp.dir.writeFile(io, .{ .sub_path = "assets/triangles.glb", .data = glb });
    const triangles = try world.createNamedEntity("Triangles");
    try world.setComponent(triangles, Transform, Transform.ident.withScale(0.5));
    var mesh = components.MeshRenderer{ .visible = false };
    mesh.setMesh("assets/triangles.glb");
    try world.setComponent(triangles, components.MeshRenderer, mesh);
    var animator = components.Animator{};
    animator.setClip("Idle");
    try world.setComponent(triangles, components.Animator, animator);
    try world.setComponent(triangles, components.Fur, .{});
    try window.open();
    try expect(renderer.pipeline.fur.map_layout != null);
    world.getComponentMut(triangles, components.MeshRenderer).?.visible = true;
    try window.settle();
    try expect(renderer.fur_draws.items.len != 0);
    try expect(renderer.fur_draws.items[0].skin_vertex_buffer != null);
    try expectEqual(0, window.asked);
}

test "first use: a film's first blurred shot in a game without post-processing is drawn through what was made before the scene's first frame" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const world = &window.slab.world;
    try window.slab.wear(deep(.{ .roughness = 0.2 }));
    const film = try world.createNamedEntity("Film");
    try world.setComponent(film, components.Timeline, .{});
    try window.open();
    const lacked = window.lacked();
    try film_stage.take(world, film, .{ .position = .{ 0, 1, 2 }, .focus = 2, .blur = 0.6 }, 100, .comes_on);
    try window.frame();
    // The passes that blur are the first camera's that has them; the ground is drawn whole.
    try expectEqual(lacked, window.lacked());
}

test "first use: so is a scene with bounced light: its deep surfaces, its lit marks and what mirrors them" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const world = &window.slab.world;
    try world.setComponent(try world.createNamedEntity("Sky"), components.Environment, .{ .bounced_light = .low });
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    try world.setComponent(window.slab.floor, Material, .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.1 });
    const stone = try window.cube("Stone", away, deep(.{ .roughness = 0.2 }));
    const mark = try window.put("Mark", away, .{ .size = .{ 0.6, 0.3, 0.6, 0 }, .lit = true });

    try window.open();
    try expect(window.slab.renderer.pipeline.probes);
    const lacked = window.lacked();
    try window.move(stone, math.vec3(0.5, 0.2, 0.2));
    try window.move(mark, math.vec3(0.1, 0, 0.5));
    try window.settle();
    std.debug.print("first use: with bounced light {d} pipelines asked for on the frame's thread, {d} not there\n", .{ window.asked, window.lacked() - lacked });
    try expectEqual(0, window.asked);
    try expectEqual(lacked, window.lacked());
}

/// How many pipelines `device` was asked for so far, by any thread.
fn askedOf(device: wgpu.WGPUDevice) usize {
    const asked = pipeline_share.counts(device).asked;
    return asked.get(.render_pipeline) + asked.get(.compute_pipeline);
}

/// How many pipelines a scene with such light asks for to be warm; how many its frames do then: a
/// probe's picture, the first rays, and a pane that comes later; and how many they do once it has
/// been warmed for other light.
fn askedByFrames(light: components.EnvironmentBouncedLight, then: components.EnvironmentBouncedLight) ![3]usize {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const world = &window.slab.world;
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{ .bounced_light = light });
    try world.setComponent(try world.createNamedEntity("Mirror"), components.ReflectionProbe, .{});
    const renderer = &window.slab.renderer;

    const before = askedOf(renderer.device);
    renderer.warmScene(world, &window.prefabs, window.settings, true);
    const warm = askedOf(renderer.device);
    try window.open();
    for (0..20) |_| try window.frame();
    _ = try window.cube("Pane", math.vec3(0.5, 0.2, 0.2), .{ .alpha = 0.4 });
    for (0..4) |_| try window.frame();
    try window.settleLean();
    const first = askedOf(renderer.device) - warm;
    if (light != .off) {
        try expect(renderer.bounced.live.?.probes.groups_traced > 0);
        try expect(renderer.light_picture.?.held[0].air != null and renderer.light_picture.?.held[1].room != null);
    }

    renderer.warmed = .{};
    world.getComponentMut(sky, components.Environment).?.bounced_light = then;
    renderer.warmScene(world, &window.prefabs, window.settings, true);
    const again = askedOf(renderer.device);
    for (0..20) |_| try window.frame();
    try window.settleLean();
    return .{ warm - before, first, askedOf(renderer.device) - again };
}

test "first use: all that makes a scene's bounced light is there before its first frame, for glass that comes later too" {
    const without = try askedByFrames(.off, .off);
    const with = try askedByFrames(.low, .high);
    std.debug.print("first use: a scene and its frames asked for {any} pipelines without bounced light and {any} with it\n", .{ without, with });
    // The probes' and the picture's, and the lit ones that know of them. Of the two pairs that ask the probes only the one for how far apart they stand.
    const left_out: usize = if (light_picture.findsFar(adapter_class.current())) 2 else 2 + light_picture.far_count;
    try expect(with[0] >= without[0] + light_picture.LightPicture.pipeline_count - left_out + light_probes.LightProbes.pipeline_count);
    try std.testing.expectEqualSlices(usize, without[1..], with[1..]);
}

test "first use: a scene with a weather and bounced light has its lit surfaces' pipelines made once, for both" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const sky = try window.slab.world.createNamedEntity("Sky");
    try window.slab.world.setComponent(sky, components.Environment, .{ .bounced_light = .low });
    try window.slab.world.setComponent(sky, components.Weather, .{});

    try window.frame();
    const pipeline = &window.slab.renderer.pipeline;
    try expect(pipeline.probes);
    try expect(pipeline.weathered != .none);
    for ([_]bool{ false, true }) |probes| {
        try expectEqual(probes, pipeline.lit.get(.{ .toon = false, .probes = probes, .weather = pipeline.weathered }) != null);
    }
}

/// What a script throws.
const thrown =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Stone", "parent": null, "components": {
    \\    "Transform": { "position": [0.3, 0.2, 0.3], "scale": [0.3, 0.3, 0.3] },
    \\    "MeshRenderer": { "mesh": "cube", "material": "#ffffff" },
    \\    "Material": { "tiling": "scattered" },
    \\    "SurfaceWear": { "snow": 0.6 } } } ] }
;

test "first use: so is what a distance or a script brings, a ground, a cloth and an unlit mark; and none of it is loaded for that" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const world = &window.slab.world;
    // Every one of them is drawn as none of the others is.
    const far = try window.cube("Far", math.vec3(0.5, 0.2, 0.3), .{ .double_sided = true, .mapping = .object });
    try world.setComponent(far, SurfaceWear, .{ .snow = 0.6 });
    world.getComponentMut(far, components.MeshRenderer).?.setMesh("");
    var levels = components.Lod{ .distance1 = 3 };
    levels.setMesh1("cube");
    try world.setComponent(far, components.Lod, levels);

    var dark = Material{ .base_color = .{ 0.5, 0.5, 0.5, 1 } };
    dark.setOcclusionTexture("assets/heights.png");
    var one_file = dark;
    one_file.mapping = .world;
    one_file.setMetallicRoughnessTexture("assets/heights.png");
    const hollow = try window.cube("Hollow", math.vec3(-0.5, 0.2, 0), dark);
    const metal = try window.cube("Metal", math.vec3(-0.5, 0.2, 0.6), one_file);
    for ([_]Entity{ hollow, metal }) |entity| {
        try world.setComponent(entity, SurfaceWear, .{ .dirt = 0.6 });
        world.getComponentMut(entity, components.MeshRenderer).?.visible = false;
    }

    try window.prefabs.setText("prefabs/stone.json", thrown);
    var script = components.ScriptComponent{};
    script.values[0..4].* = @splat(7);
    script.values[4..][0.."prefabs/stone.json".len].* = "prefabs/stone.json".*;
    try world.setComponent(try world.createNamedEntity("Thrower"), components.ScriptComponent, script);

    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, .{ .position = math.vec3(0.5, 0.02, -0.5) });
    var ground = components.Terrain{ .size = 0.6, .height = 0.1 };
    ground.setHeightmap("assets/land.r16");
    try world.setComponent(land, components.Terrain, ground);
    try world.setComponent(land, Material, .{ .tiling = .scattered, .double_sided = true });
    try world.setComponent(land, SurfaceWear, .{ .moss = 0.6 });
    const heights_of = try allocator.alloc(u16, 65 * 65);
    @memset(heights_of, 30_000);
    var map = try height_map.HeightMap.init(allocator, 65, heights_of);
    defer map.deinit();

    const flag = try world.createNamedEntity("Flag");
    try world.setComponent(flag, Transform, .{ .position = math.vec3(-0.2, 0.9, -0.6) });
    try world.setComponent(flag, components.Cloth, .{});
    try world.setComponent(flag, Material, .{ .mapping = .world });
    var cloths = cloth.Cloths.init(allocator, io);
    defer cloths.deinit();

    // With no lit decal in the scene only what has depth is asked what it is,
    // and what takes no decals.
    const mark = try window.put("Mark", away, .{ .size = .{ 0.9, 0.9, 0.5, 0 } });
    world.getComponentMut(mark, Decal).?.color = .{ 0.1, 0.2, 0.9, 1 };
    const carved = try window.cube("Carved", math.vec3(0.1, 0.2, -0.2), deep(.{ .double_sided = true }));
    const clean = try window.cube("Clean", math.vec3(0.5, 0.2, -0.2), .{ .double_sided = true });
    world.getComponentMut(clean, components.MeshRenderer).?.receive_decals = false;
    for ([_]Entity{ carved, clean }) |entity| world.getComponentMut(entity, components.MeshRenderer).?.visible = false;

    try window.open();
    try expectEqual(0, window.slab.renderer.assets.loads);
    // While a picture loads, what wears it is drawn as if it had none: here
    // something else has had them loaded.
    _ = window.slab.renderer.assets.materialTexture("assets/heights.png", .single);
    _ = window.slab.renderer.assets.materialTexture("assets/heights.png", .numbers);
    try window.settle();
    var before = try window.shown();
    defer before.deinit();
    var missed = false;
    for (std.enums.values(enum { distance, occlusion, one_file, script, ground, cloth, carved, clean })) |comes| {
        var diag = prefab.Diag{};
        switch (comes) {
            .distance => try window.move(far, math.vec3(-1.1, 0.2, -1.1)),
            .occlusion => world.getComponentMut(hollow, components.MeshRenderer).?.visible = true,
            .one_file => world.getComponentMut(metal, components.MeshRenderer).?.visible = true,
            .script => _ = try prefab.instantiate(allocator, &window.prefabs, world, "prefabs/stone.json", null, null, &diag),
            // As the Session hands on what it has read, and what it has sewn.
            .ground => try world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 }),
            .cloth => try cloths.sync(world, null),
            .carved => {
                world.getComponentMut(carved, components.MeshRenderer).?.visible = true;
                try window.move(mark, math.vec3(0.3, 0.2, -0.2));
            },
            .clean => world.getComponentMut(clean, components.MeshRenderer).?.visible = true,
        }
        const lacked = window.lacked();
        try window.settle();
        const after = try window.shown();
        std.debug.print("first use: {t} comes into the picture, which changes by {d}: {d} pipelines asked for on the frame's thread, {d} not there\n", .{ comes, after.furthest(before), window.asked, window.lacked() - lacked });
        missed = missed or window.asked > 0 or window.lacked() > lacked or after.furthest(before) < 10;
        before.deinit();
        before = after;
    }
    try expect(!missed);
}

test "first use: a model that stands elsewhere is made for as soon as its file has said how it is drawn" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const world = &window.slab.world;
    const bytes = try material_fixture.glb(allocator, .{
        .uv1 = material_fixture.quad_uv0,
        .pictures = &.{.solid(.{ 200, 60, 60, 255 })},
        .materials = "{\"doubleSided\":true,\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0,\"texCoord\":1}}}",
    });
    defer allocator.free(bytes);
    try window.slab.tmp.dir.writeFile(io, .{ .sub_path = "assets/sign.glb", .data = bytes });
    const sign = try world.createNamedEntity("Sign");
    try world.setComponent(sign, Transform, Transform.ident.withScale(0.3).translate(away));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/sign.glb");
    try world.setComponent(sign, components.MeshRenderer, mesh);
    try world.setComponent(sign, SurfaceWear, .{ .snow = 0.6 });
    try window.open();
    window.slab.renderer.pipeline.builder.finish();
    const lacked = window.lacked();
    try window.move(sign, math.vec3(0, 0.4, 0));
    try window.settle();
    const shown = try window.shown();
    defer shown.deinit();
    const still = try window.still();
    defer still.deinit();
    try expectEqual(0, window.asked);
    try expectEqual(lacked, window.lacked());
    try expectEqual(0, shown.furthest(still));
}

test "first use: what a material file asks for is made before it is shown, and a frame that keeps nobody waiting reads no file for that" {
    for ([_]bool{ true, false }) |waits| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        window.waits = waits;
        const world = &window.slab.world;
        try window.slab.tmp.dir.createDirPath(io, "assets/materials");
        try window.slab.tmp.dir.writeFile(io, .{ .sub_path = "assets/materials/stones.json", .data = "{\"height_texture\":\"assets/heights.png\",\"depth\":0.1,\"double_sided\":true}" });
        const hidden = try window.cube("Hidden", math.vec3(-0.5, 0.2, 0), gray);
        world.removeComponent(hidden, Material);
        world.getComponentMut(hidden, components.MeshRenderer).?.setMaterial("assets/materials/stones.json");
        world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;

        // No frame that goes on may ask this disk for anything itself.
        var disk = SlowDisk.init();
        if (waits) disk.open();
        window.slab.renderer.assets.reader = disk.reader();
        defer disk.open();
        try window.frame();
        try expectEqual(0, disk.frame_reads.load(.acquire));
        try expectEqual(@as(u32, @intFromBool(waits)), disk.completed.load(.acquire));
        disk.open();
        try window.settle();
        window.slab.renderer.pipeline.builder.finish();
        window.asked = 0;
        const lacked = window.lacked();
        world.getComponentMut(hidden, components.MeshRenderer).?.visible = true;
        try window.settle();
        const shown = try window.shown();
        defer shown.deinit();
        const still = try window.still();
        defer still.deinit();
        try expectEqual(0, window.asked);
        try expectEqual(lacked, window.lacked());
        try expectEqual(0, shown.furthest(still));
    }
}

test "first use: while a surface waits for one of its two pipelines, what it mirrors is what its plain mesh does" {
    for ([_]bool{ true, false }) |mirrored_first| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        const world = &window.slab.world;
        try world.setComponent(try world.createNamedEntity("Sky"), components.Environment, .{});
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
        const bright = try window.cube("Bright", math.vec3(-0.4, 0.2, 0), .{ .base_color = .{ 1, 0.1, 0.1, 1 }, .roughness = 0.9 });
        _ = bright;
        // It mirrors that, and is about to get wet.
        try world.setComponent(window.slab.floor, Material, .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.1 });
        try window.open();
        const plain = try window.shown();
        defer plain.deinit();

        const builder = &window.slab.renderer.pipeline.builder;
        try hold(builder);
        try world.setComponent(window.slab.floor, SurfaceWear, .{ .snow = 0.9 });
        try window.frame();
        var made: [2]u32 = @splat(0);
        for (builder.orders.items) |order| {
            const mirrored = order.recipe == .pass;
            made[@intFromBool(mirrored)] += 1;
            if (mirrored != mirrored_first) continue;
            builder.workers.?.claim(&order.job, builder.workers.?.io);
            order.done = true;
        }
        try expect(made[0] > 0 and made[1] > 0);
        try window.frame();
        const half = try window.shown();
        defer half.deinit();
        builder.finish();
        try window.settle();
        const whole = try window.shown();
        defer whole.deinit();
        const still = try window.still();
        defer still.deinit();
        std.debug.print("first use: with the mirror's pipeline first {}, a floor under new snow is {d} from the plain one, {d} from the whole one\n", .{ mirrored_first, half.furthest(plain), half.furthest(whole) });
        try expectEqual(0, window.asked);
        if (mirrored_first) try expectEqual(0, half.furthest(plain)) else try expect(half.furthest(plain) > 20);
        try expectEqual(0, whole.furthest(still));
    }
}

test "first use: a scene of many things has what lays them out and hides them made, one of few has not" {
    // What the first camera with an effect of the screen makes in its first
    // frame, however many things there are.
    var by_effects: u64 = 0;
    for ([_]bool{ false, true }) |taa| for ([_]usize{ 1, 180 }) |many| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        const renderer = &window.slab.renderer;
        renderer.kept.gather_from = 100;
        const world = &window.slab.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .taa = taa });
        // A wall, and behind it as many triangles as hiding is tried with.
        _ = try window.cube("Wall", math.vec3(0.3, 0.4, 0.5), gray);
        for (0..many) |index| {
            const column: f32 = @floatFromInt(index % 14);
            const row: f32 = @floatFromInt(index / 14);
            const entity = try world.createEntity();
            try world.setComponent(entity, Transform, Transform.ident.withScale(0.1).translate(math.vec3(column * 0.09 - 0.6, 0.1, row * 0.09 - 0.6)));
            var mesh = components.MeshRenderer{};
            mesh.setMesh("sphere");
            mesh.setMaterial("blue");
            try world.setComponent(entity, components.MeshRenderer, mesh);
        }
        renderer.warmScene(world, &window.prefabs, .{}, true);
        // What the GPU has hidden is known two frames later.
        for (0..4) |_| try window.frame();
        std.debug.print("first use: {d} spheres, taa {}: {d} render and {d} compute pipelines asked for by their first frames, {d} triangles\n", .{ many, taa, window.asked, window.asked_compute, renderer.kept.in_picture });
        if (taa and many == 1) by_effects = window.asked;
        try expectEqual(by_effects, window.asked);
        try expectEqual(0, window.asked_compute);
        try expect(renderer.kept.ready);
        try expectEqual(many > 1, renderer.kept.gather != null and renderer.kept.gather.?.hider != null);
    };
}

test "first use: many things in the picture of a probe, which asks for no motion though the camera does, have what lays them out made" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const renderer = &window.slab.renderer;
    // The floor and the crate.
    renderer.kept.gather_from = 2;
    const world = &window.slab.world;
    _ = try window.cube("Crate", math.vec3(0.3, 0.4, 0.5), gray);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .taa = true });
    try world.setComponent(try world.createNamedEntity("Probe"), components.ReflectionProbe, .{ .resolution = 16 });
    renderer.warmScene(world, &window.prefabs, .{}, true);
    try expect(renderer.kept.gather != null);
    const untested = &renderer.kept.gather.?.gathers[0];
    try expect(untested[1] != null);
    try expect(untested[0] != null);
}

test "first use: a scene with a weather is made for it before its first frame, and for the day it rains" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.settings = .{ .weather_quality = .high };
    const world = &window.slab.world;
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{});
    var weather = components.Weather{ .kind = .clear, .begun = true, .heading = .clear, .change = 1 };
    try world.setComponent(sky, components.Weather, weather);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    try world.setComponent(window.slab.floor, SurfaceWear, .{ .dirt = 0.3 });
    _ = try window.put("Stain", math.vec3(0.3, 0, 0.3), .{ .size = .{ 0.7, 0.3, 0.7, 0 }, .lit = true });
    // Too rough to mirror anything until water stands on it.
    var rough = gray;
    rough.tiling = .scattered;
    _ = try window.cube("Crate", math.vec3(-0.4, 0.2, 0), rough);

    try window.frame();
    const pipeline = &window.slab.renderer.pipeline;
    try expectEqual(.full, pipeline.weathered);
    try expect(!pipeline.wet);
    try expectEqual(0, window.lacked());
    const known = pipeline.surfaced.built;

    weather.wetness = 1;
    weather.snow_depth = 0.05;
    try world.setComponent(sky, components.Weather, weather);
    try window.frame();
    try expect(pipeline.wet);
    try expect(window.slab.renderer.reflections != null);
    try expectEqual(0, window.lacked());
    try expectEqual(known, pipeline.surfaced.built);
}

const New = enum {
    wear,
    depth,
    decal,

    fn add(self: New, window: *Window) !void {
        switch (self) {
            .wear => try window.slab.world.setComponent(window.slab.floor, SurfaceWear, .{ .snow = 0.7 }),
            .depth => try window.slab.wear(deep(gray)),
            .decal => _ = try window.put("Hole", math.vec3(0.3, 0, 0.3), .{ .size = .{ 0.7, 0.3, 0.7, 0 }, .lit = true }),
        }
    }
};

test "first use: a sun that gets a size in the middle of a scene keeps no frame waiting for a surface, and the picture is right at once" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    // A plain surface, one with depth and one with a layer.
    _ = try window.cube("Crate", math.vec3(0.3, 0.4, 0.5), gray);
    var worn = gray;
    worn.tiling = .scattered;
    _ = try window.cube("Worn", math.vec3(-0.5, 0.2, 0.1), worn);
    var varnished = gray;
    varnished.clearcoat = 1;
    _ = try window.cube("Varnished", math.vec3(-0.1, 0.2, -0.5), varnished);
    try window.open();
    window.slab.renderer.pipeline.builder.finish();
    try window.settle();
    window.asked = 0;
    const pipeline = &window.slab.renderer.pipeline;
    const own = forward.LitVariant{ .toon = false, .holes = false, .soft_sun = true };
    try expect(!pipeline.soft_sun and pipeline.lit.get(own) == null);
    const hard = try window.shown();
    defer hard.deinit();

    const light = window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?;
    light.shadow_softness = 4;
    try window.frame();
    try expect(pipeline.soft_sun and pipeline.lit.get(own) == null);
    try expectEqual(0, window.asked);
    const first = try window.shown();
    defer first.deinit();
    const still = try window.still();
    defer still.deinit();
    try expect(first.furthest(hard) > 5);
    try expectEqual(0, first.furthest(still));

    // Its own is made behind the frames, and gives that picture too.
    for (0..4000) |_| {
        if (pipeline.lit.get(own) != null) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        try window.frame();
    } else return error.NeverMade;
    try window.frame();
    try expectEqual(0, window.asked);
    const later = try window.shown();
    defer later.deinit();
    try expectEqual(0, later.furthest(still));

    // Layers have theirs with the next scene, before its first frame is drawn.
    const layered = pipeline.layered.built;
    window.slab.renderer.warmed = .{};
    try window.frame();
    try expect(pipeline.layered.built > layered);
    const next = try window.shown();
    defer next.deinit();
    try expectEqual(0, next.furthest(still));

    // Hard again: all of it is there.
    light.shadow_softness = 0;
    window.asked = 0;
    try window.frame();
    try expectEqual(0, window.asked);
    const again = try window.shown();
    defer again.deinit();
    try expectEqual(0, again.furthest(hard));
}

test "first use: a game that starts under a soft sun has its pipelines made in the place of a hard one's" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const shared = try headless.sharedDevice();
    const light = window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?;
    light.shadow_softness = 0.5;
    light.shadow_cascades = 1;
    var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
    defer renderer.deinit();
    renderer.pipeline.sparing = false;
    const at_start = renderer.pipeline.lit.built;
    renderer.warmUpFor(&window.slab.world, .{});
    var variants: [forward.most_warmed]forward.LitVariant = undefined;
    const warmed = forward.warmedVariants(.none, false, true, &variants);
    try expectEqual(48, warmed.len);
    for (warmed) |variant| try expect(renderer.pipeline.lit.get(variant) != null);
    try expectEqual(at_start + 48, renderer.pipeline.lit.built);
    // What makes the blocks too, and for a sun too wide for its map those of a shadow with 1.0's bias.
    const made = &renderer.pipeline.sun_blocks.made;
    try expect(made[0] == null and made[1] != null);
    light.shadow_softness = 4;
    renderer.warmUpFor(&window.slab.world, .{});
    try expect(made[0] != null);
}

test "first use: a scene under a soft sun has its soft edges in its first picture, though one under a hard sun went before it" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    _ = try window.cube("Above", math.vec3(0.1, 0.9, 0), gray);
    // Nothing is made behind the frames.
    const pipeline = &window.slab.renderer.pipeline;
    try hold(&pipeline.builder);
    try window.open();
    const hard = try window.shown();
    defer hard.deinit();

    const built = pipeline.lit.built;
    window.asked = 0;
    window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?.shadow_softness = 4;
    window.slab.renderer.warmed = .{};
    try window.frame();
    // And that picture waited for nothing.
    try expectEqual(built, pipeline.lit.built);
    try expectEqual(0, window.asked);
    const soft = try window.shown();
    defer soft.deinit();
    const still = try window.still();
    defer still.deinit();
    std.debug.print("first use: a scene's first picture under a soft sun is {d} from the last under a hard one, {d} from a screenshot\n", .{ soft.furthest(hard), soft.furthest(still) });
    try expect(soft.furthest(hard) > 20);
    try expectEqual(0, soft.furthest(still));
}

/// What a hard sun shines on while its lean pipelines are made behind the frames.
const Shone = enum {
    clear,
    /// The green thing starts to fade in the middle of it.
    fades,
    lamps,
    rain,
    graded,
    bounced,

    /// One thing of each plain kind, and the sky, lamp or camera of this one. The things, in the order of `plain_looks`.
    fn set(self: Shone, window: *Window) ![plain_looks.len]Entity {
        const world = &window.slab.world;
        var things: [plain_looks.len]Entity = undefined;
        for (plain_looks, &things, 0..) |look, *thing, index| {
            const turn = @as(f32, @floatFromInt(index)) * std.math.tau / plain_looks.len;
            thing.* = try window.cube("Thing", math.vec3(0.6 * @cos(turn), 0.25, 0.6 * @sin(turn)), look);
        }
        const other = try world.createNamedEntity("Other");
        switch (self) {
            .clear, .fades => {},
            .lamps => for ([_]components.LightKind{ .point, .spot }) |kind| {
                const lamp = try world.createNamedEntity("Lamp");
                try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(if (kind == .spot) -0.5 else 0.5, 1.5, 0.2)));
                try world.setComponent(lamp, components.LightComponent, .{ .kind = kind, .color = .{ 1, 0.5, 0.2, 1 }, .intensity = 6, .range = 6 });
            },
            .rain => {
                window.settings = .{ .weather_quality = .high };
                try world.setComponent(other, components.Environment, .{});
                try world.setComponent(other, components.Weather, .{ .kind = .rain, .begun = true, .heading = .rain, .change = 1, .wetness = 0.8, .snow_depth = 0.02 });
            },
            .graded => {
                try world.setComponent(other, components.CameraComponent, .{ .active = true });
                try world.setComponent(other, components.PostProcess, .{ .exposure = 0.5 });
            },
            .bounced => try world.setComponent(other, components.Environment, .{ .bounced_light = .low }),
        }
        return things;
    }

    /// `after` frames of a window over it from its first on. With `taken` the lean pipelines come one by one, each between two
    /// of these frames; else none ever does.
    fn film(self: Shone, taken: bool, comptime after: usize) ![after]Shot {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        const pipeline = &window.slab.renderer.pipeline;
        const things = try self.set(&window);
        // What its first picture waits for, its light too, and from then on nothing.
        window.slab.renderer.warmScene(&window.slab.world, &window.prefabs, window.settings, true);
        try hold(&pipeline.builder);
        try window.open();
        try window.rest();
        try expectEqual(1, pipeline.builder.ahead);
        try expectEqual(0, leanOnes(pipeline));
        try expectEqual(self == .rain, pipeline.weathered != .none);
        try expectEqual(self == .bounced, pipeline.probes);
        try expectEqual(self == .graded, pipeline.picture_hdr);
        const waited = pipeline.builder.waited_for;
        var shots: [after]Shot = undefined;
        var count: usize = 0;
        errdefer for (shots[0..count]) |shot| shot.deinit();
        while (count < after) : (count += 1) {
            if (taken and count > 0) try makeOneLean(pipeline);
            if (self == .fades and count == 3) window.slab.world.getComponentMut(things[2], Material).?.alpha_mode = .cutout;
            if (self == .fades and count >= 3) window.slab.world.getComponentMut(things[2], Material).?.alpha = 0.9 - 0.1 * @as(f32, @floatFromInt(count - 3));
            try window.frame();
            shots[count] = try window.shown();
        }
        try expectEqual(0, window.asked);
        // One for each look that is drawn, and none for what only may come: a wall that fades, something that moves by bones.
        const drawn = plain_looks.len + @as(usize, @intFromBool(self == .fades));
        try expectEqual(if (taken) drawn else 0, leanOnes(pipeline));
        if (taken) try expect(isSettled(pipeline));
        if (!taken) try expectEqual(waited, pipeline.builder.waited_for);
        return shots;
    }
};

const plain_looks = [_]Material{
    .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9 },
    .{ .base_color = .{ 0.8, 0.3, 0.2, 1 }, .model = .toon },
    .{ .base_color = .{ 0.2, 0.7, 0.3, 1 }, .roughness = 0.3, .double_sided = true },
    .{ .base_color = .{ 0.7, 0.7, 0.2, 1 }, .alpha = 0.9, .alpha_mode = .cutout, .alpha_cutoff = 0.5 },
    .{ .base_color = .{ 0.2, 0.3, 0.9, 1 }, .alpha = 0.5, .alpha_mode = .blend },
};

/// Whether nothing is made behind the frames, nor will be for what they show.
fn isSettled(pipeline: *const forward.ForwardPipeline) bool {
    return pipeline.builder.ahead == 0 and pipeline.ahead.next(&pipeline.lit, pipeline.weathered, pipeline.probes, pipeline.soft_sun, pipeline.picture_hdr) == null;
}

/// How many of a hard sun's lean pipelines there are.
pub fn leanOnes(pipeline: *const forward.ForwardPipeline) usize {
    var count: usize = 0;
    for (0..lit_ahead.Set.bit_length) |place| {
        const variant = lit_ahead.variantAt(place);
        count += @intFromBool(variant.lean and pipeline.lit.get(variant) != null);
    }
    return count;
}

/// What a worker has in hand of the lit ones is made now, if that is any: which it is.
fn makeInHand(pipeline: *forward.ForwardPipeline) !?forward.LitVariant {
    var places = pipeline.ahead.making.iterator(.{});
    const variant = lit_ahead.variantAt(places.next() orelse return null);
    // One at a time, with one worker.
    try expectEqual(null, places.next());
    pipeline.builder.waitAhead(variant);
    return variant;
}

/// The same, and it is a hard sun's lean one.
fn makeOneLean(pipeline: *forward.ForwardPipeline) !void {
    if (try makeInHand(pipeline)) |variant| try expect(variant.lean);
}

test "first use: no frame waits for a hard sun's lean pipelines, and none shows that they have come" {
    for (std.enums.values(Shone)) |scene| {
        errdefer std.debug.print("under a hard sun: {s}\n", .{@tagName(scene)});
        const count = plain_looks.len + 3;
        const before = try scene.film(false, count);
        defer for (before) |shot| shot.deinit();
        const taken = try scene.film(true, count);
        defer for (taken) |shot| shot.deinit();
        for (before, taken, 0..) |one, other, index| {
            errdefer std.debug.print("frame {d} is {d} from the one without them\n", .{ index, one.furthest(other) });
            try std.testing.expectEqualSlices(u8, one.pixels, other.pixels);
        }
    }
}

test "first use: a frame that makes nothing waits for no worker that parses a shader" {
    for (std.enums.values(Shone)) |scene| {
        errdefer std.debug.print("in the scene {s}\n", .{@tagName(scene)});
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        _ = try scene.set(&window);
        try window.open();
        try window.settle();
        try window.settleLean();
        for (0..8) |_| try window.frame();
        const before = pipeline_share.locks;
        for (0..lit_ahead.quiet_frames) |_| try window.frame();
        try expectEqual(before, pipeline_share.locks);
    }
}

test "first use: a sun that gets a size, a weather or another scene finds all it needs while a hard sun's lean pipeline is in hand" {
    const Then = enum { soft, soft_scene, weather, closes };
    for (std.enums.values(Then)) |then| {
        errdefer std.debug.print("then: {s}\n", .{@tagName(then)});
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        const pipeline = &window.slab.renderer.pipeline;
        _ = try Shone.clear.set(&window);
        try hold(&pipeline.builder);
        try window.open();
        try window.rest();
        const hard = try window.shown();
        defer hard.deinit();
        try expectEqual(1, pipeline.builder.ahead);
        const light = window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?;
        switch (then) {
            .soft => light.shadow_softness = 4,
            .soft_scene => {
                light.shadow_softness = 4;
                window.slab.renderer.warmed = .{};
            },
            .weather => {
                const sky = try window.slab.world.createNamedEntity("Sky");
                try window.slab.world.setComponent(sky, components.Environment, .{});
                try window.slab.world.setComponent(sky, components.Weather, .{ .kind = .snow, .begun = true, .heading = .snow, .change = 1, .snow_depth = 0.2 });
            },
            .closes => continue,
        }
        // It is ready in that very frame.
        try makeOneLean(pipeline);
        const built = pipeline.lit.built;
        try window.frame();
        // That one is taken over, and nothing else was made for the sun.
        if (then != .weather) try expectEqual(built + 1, pipeline.lit.built);
        for (0..3) |_| {
            const shown = try window.shown();
            defer shown.deinit();
            const still = try window.still();
            defer still.deinit();
            errdefer std.debug.print("{d} from the picture before, {d} from a screenshot\n", .{ shown.furthest(hard), shown.furthest(still) });
            try expect(shown.furthest(hard) > 20);
            try expectEqual(0, shown.furthest(still));
            // What a soft sun's own shaders hold more comes behind the frames, and nothing of a hard one's any more.
            if (try makeInHand(pipeline)) |variant| try expectEqual(then != .weather, variant.soft_sun and !variant.lean);
            try window.frame();
        }
        try expectEqual(@as(usize, if (then == .weather) 4 else 1), leanOnes(pipeline));
    }
}

test "first use: a screenshot by a window's own renderer waits for no lean pipeline, and pictures that are measured have them made between two" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    const renderer = &window.slab.renderer;
    _ = try Shone.clear.set(&window);
    try hold(&renderer.pipeline.builder);
    try window.open();
    try window.rest();
    const built = renderer.pipeline.lit.built;
    const shown = try window.shown();
    defer shown.deinit();
    const shot = try window.readBack(renderer);
    defer shot.deinit();
    try expectEqual(0, shot.furthest(shown));
    try expectEqual(built, renderer.pipeline.lit.built);
    try expectEqual(0, leanOnes(&renderer.pipeline));

    renderer.measured = true;
    defer renderer.measured = false;
    try window.frame();
    try expectEqual(built, renderer.pipeline.lit.built);
    lit_ahead.catchUp(&renderer.pipeline);
    try expectEqual(plain_looks.len, leanOnes(&renderer.pipeline));
    const measured = renderer.pipeline.lit.built;
    try window.frame();
    try expectEqual(measured, renderer.pipeline.lit.built);
    const last = try window.shown();
    defer last.deinit();
    try expectEqual(0, last.furthest(shown));
}

test "first use: where no thread is to be had a sun that turns soft has its soft edges at once" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    _ = try window.cube("Above", math.vec3(0.1, 0.9, 0), gray);
    try window.open();
    window.slab.renderer.pipeline.builder.finish();
    window.slab.renderer.pipeline.builder.alone = true;
    window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?.shadow_softness = 4;
    try window.frame();
    const soft = try window.shown();
    defer soft.deinit();
    const still = try window.still();
    defer still.deinit();
    try expectEqual(0, soft.furthest(still));
}

test "first use: what comes later is made beside the frames, which go on without it and keep what they had" {
    for (std.enums.values(New)) |new| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        // One that is lit by nothing lies there from the start.
        const old = try window.put("Old", math.vec3(-0.4, 0, 0.2), .{ .size = .{ 0.5, 0.3, 0.5, 0 } });
        window.slab.world.getComponentMut(old, Decal).?.color = .{ 0.1, 0.2, 0.9, 1 };
        try window.open();
        const plain = try window.shown();
        defer plain.deinit();

        try new.add(&window);
        try window.frame();
        const first = try window.shown();
        defer first.deinit();
        std.debug.print("first use: a new {t}: {d} pipelines asked for on the frame's thread, and that frame is {d} from the one before\n", .{ new, window.asked, first.furthest(plain) });
        try expectEqual(0, window.asked);
        try expectEqual(0, first.furthest(plain));

        window.slab.renderer.pipeline.builder.finish();
        try window.settle();
        const later = try window.shown();
        defer later.deinit();
        const still = try window.still();
        defer still.deinit();
        std.debug.print("first use: and once it is made {d} from that, {d} from a screenshot\n", .{ later.furthest(plain), later.furthest(still) });
        try expectEqual(0, window.asked);
        try expectEqual(0, later.furthest(still));
        try expect(later.furthest(plain) > 20);
        // Drawn from what is kept, which found it all the same.
        try expect(window.slab.renderer.kept.ready);
    }
}

test "first use: a picture that is read back waits for what is being made" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    try window.open();
    for (std.enums.values(New)) |new| try new.add(&window);
    try window.frame();
    try expectEqual(0, window.asked);
    // By the window's own renderer, as the editor's preview answers an agent.
    const shot = try window.readBack(&window.slab.renderer);
    defer shot.deinit();
    const still = try window.still();
    defer still.deinit();
    try expectEqual(0, shot.furthest(still));
    // And the window has it from then on.
    try window.settle();
    const shown = try window.shown();
    defer shown.deinit();
    try expectEqual(0, window.asked);
    try expectEqual(0, shown.furthest(still));
}

test "first use: a picture that is measured goes on too, and the next one has what it lacked" {
    var scene = try Scene.init();
    defer scene.deinit();
    const backend = scene.session.renderer.?;
    const builder = &scene.renderer.world.pipeline.builder;
    _ = try scene.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    // The second has gone over all the first one loaded.
    for (0..2) |_| _ = try backend.renderFrame(scene.session, size, size);
    const before = try backend.renderFrame(scene.session, size, size);
    try hold(builder);

    _ = try scene.spawn("Old crate", "{\"Transform\":{\"position\":[0.6,0.6,0]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"SurfaceWear\":{\"dirt\":0.6}}");
    const lacked = builder.lacked;
    const without = try backend.renderFrame(scene.session, size, size);
    try expect(builder.lacked > lacked);
    const still = builder.lacked;
    const with = try backend.renderFrame(scene.session, size, size);
    try expectEqual(still, builder.lacked);
    // And neither is told to have been slow for it.
    try expectEqual(before.made.pipelines, without.made.pipelines);
    try expectEqual(before.made.pipelines, with.made.pipelines);
}

test "first use: what is made beside the frames held none of them up, and what one waits for held up that one" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    try window.open();
    const renderer = &window.slab.renderer;
    const builder = &renderer.pipeline.builder;
    try New.wear.add(&window);
    // The device keeps what the tests before this one had made for them: of
    // these looks not all.
    var looks: [3]Material = @splat(deep(gray));
    for (&looks) |*look| {
        look.far_scale = 4;
        look.tiling = .scattered;
    }
    looks[0].depth_cut = true;
    looks[1].mapping = .object;
    looks[2].mapping = .object;
    looks[2].depth = 0;
    var compiled: usize = 0;
    for (looks) |look| {
        const made = pipeline_share.counts(renderer.device).made.get(.render_pipeline);
        const told = frame_costs.madeBy(renderer).pipelines;
        try window.slab.wear(look);
        try window.frame();
        builder.catchUp();
        try window.settle();
        try expectEqual(told, frame_costs.madeBy(renderer).pipelines);
        compiled += pipeline_share.counts(renderer.device).made.get(.render_pipeline) - made;
    }
    try expect(compiled > 0);

    try hold(builder);
    try New.decal.add(&window);
    try window.frame();
    const told = frame_costs.madeBy(renderer).pipelines;
    const shot = try window.readBack(renderer);
    defer shot.deinit();
    try expect(frame_costs.madeBy(renderer).pipelines > told);
}

test "first use: a reflection probe keeps no picture of a surface that was not ready" {
    // One that is there and moves, and one that comes with the snow.
    for ([_]bool{ true, false }) |there| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        const world = &window.slab.world;
        // A mirror over the floor.
        try world.setComponent(try world.createNamedEntity("Sky"), components.Environment, .{});
        const mirror = try window.cube("Mirror", math.vec3(0, 0.5, 0), .{ .metallic = 1, .roughness = 0 });
        _ = mirror;
        const probe = try world.createNamedEntity("Probe");
        try world.setComponent(probe, Transform, .{ .position = math.vec3(0, 0.5, 0) });
        const takes = components.ReflectionProbe{ .size = .{ 2, 2, 2, 0 }, .resolution = 64 };
        if (there) try world.setComponent(probe, components.ReflectionProbe, takes);
        try window.open();
        const dry = try window.shown();
        defer dry.deinit();
        try hold(&window.slab.renderer.pipeline.builder);
        // It is taken again when it moves, in the very frame the snow is new.
        try New.wear.add(&window);
        try window.move(probe, math.vec3(0, 0.45, 0));
        if (!there) try world.setComponent(probe, components.ReflectionProbe, takes);
        for (0..3) |_| try window.frame();
        window.slab.renderer.pipeline.builder.finish();
        try window.settle();
        const shown = try window.shown();
        defer shown.deinit();
        const still = try window.still();
        defer still.deinit();
        try expectEqual(0, window.asked);
        try expectEqual(0, shown.furthest(still));
        try expect(shown.furthest(dry) > 20);
    }
}

test "first use: a window that closes meanwhile waits for no more than what is being made" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    try window.open();
    for (std.enums.values(New)) |new| try new.add(&window);
    try window.frame();
    try expectEqual(0, window.asked);
}

test "first use: where no thread can be had a frame makes what it needs, as a browser's does" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    try window.open();
    window.slab.renderer.pipeline.builder.alone = true;
    for (std.enums.values(New)) |new| {
        try new.add(&window);
        const before = window.asked;
        try window.frame();
        try expect(window.asked > before);
    }
    try window.settle();
    const shown = try window.shown();
    defer shown.deinit();
    const still = try window.still();
    defer still.deinit();
    try expectEqual(0, shown.furthest(still));
}
