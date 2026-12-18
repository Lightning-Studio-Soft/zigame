//! **An HDRI sky that lands in the background never leaves the pipeline
//! naming freed maps** (docs/RENDERING.md → "Environment", "Traps").
//!
//! The editor's preview builds a new HDRI on a worker and uploads it when it
//! lands. The upload used to happen first thing in the frame
//! (`WorldRenderer.render` → `EnvironmentMaps.pump`), which freed the old maps
//! at once — while the forward pipeline still named their views until the
//! frame's `bindEnvironmentMaps`, eighty lines later. Anything in between that
//! rebuilt the scene bind group (the sun's shadow map resized for a new
//! `shadow_quality` or cascade count, the light buffers grown) built it from
//! released views: on the frame an agent's `set_environment` landed together
//! with a `Light` change, the editor died in wgpu-native. A synchronous
//! renderer (tests, `zigame screenshot`, `zigame mcp`) builds inside
//! `prepare`, right before the bind, so it never showed.
//!
//! Every test here holds the HDRI read with a gate (the asset cache's
//! `reader`, which the sky reads through too), lets the worker finish, and
//! lands the maps on the very frame it chooses, inside an error scope.
const std = @import("std");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const world_renderer = @import("world_renderer.zig");
const decode = @import("../assets/decode.zig");
const fixtures = @import("../assets/fixtures.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const size: u32 = 96;
const Environment = components.Environment;

/// A disk whose every read waits until `open`, however long the test takes
/// to get there: no deadline, so a busy machine never lets through a read the
/// test holds to land the maps on the frame it chooses (`Rig.deinit` opens it
/// on every path before the renderer goes).
const Gate = struct {
    opened: std.atomic.Value(bool) = .init(false),

    fn reader(self: *Gate) decode.Reader {
        return .{ .ctx = self, .readFn = read };
    }

    fn open(self: *Gate) void {
        self.opened.store(true, .release);
    }

    fn read(ctx: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        var patience: Patience = .start(io, "the test to open the gate");
        while (!self.opened.load(.acquire)) {
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
    }
};

/// A temp project with `assets/skies/summer.hdr`: the shape of an ordinary
/// sky a person makes in Blender, a 1024 × 512 run-length Radiance file.
const Project = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Project {
        var project: Project = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets/skies");
        const bytes = try fixtures.skyHdr(allocator, 1024);
        defer allocator.free(bytes);
        try project.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/skies/summer.hdr", .data = bytes });
        return project;
    }

    fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }
};

/// A shadow-casting sun with one cascade, a gradient sky at medium shadow
/// quality, and a mirror ball and floor so the frame samples every map.
fn sceneWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-55)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true, .shadow_cascades = 1 });
    const holder = try world.createNamedEntity("Environment");
    try world.setComponent(holder, Environment, .{ .sky = .gradient, .shadow_quality = .medium });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(0.6, 0, -3)));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    try world.setComponent(ball, components.MaterialComponent, .{ .base_color = .{ 0.95, 0.95, 0.95, 1 }, .metallic = 1, .roughness = 0.1 });
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -1, -3), .scale = math.vec3(8, 0.2, 8) });
    var cube = components.MeshRenderer{};
    cube.setMesh("cube");
    try world.setComponent(floor, components.MeshRenderer, cube);
    return world;
}

fn environmentOf(world: *World) *Environment {
    return world.getComponentMut(world.entitiesWith(Environment)[0], Environment).?;
}

fn sunOf(world: *World) *components.LightComponent {
    return world.getComponentMut(world.entitiesWith(components.LightComponent)[0], components.LightComponent).?;
}

const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.5, 2), math.vec3(0, -0.2, -3));

/// What the agent's `set_environment` did: the panorama and high shadows.
fn setHdri(world: *World) void {
    const value = environmentOf(world);
    value.sky = .hdri;
    value.setHdri("assets/skies/summer.hdr");
    value.shadow_quality = .high;
}

/// The renderer the editor's preview has: assets and the sky load in the
/// background, here through `gate`.
const Rig = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    gate: Gate = .{},

    fn init(self: *Rig, root: []const u8) !void {
        self.device = try headless.sharedDevice();
        self.gate = .{};
        self.renderer = world_renderer.WorldRenderer.init(allocator, self.device.device, self.device.queue);
        errdefer self.renderer.deinit();
        self.renderer.setAssetRoot(root);
        self.renderer.assets.reader = self.gate.reader();
        self.renderer.setAssetLoading(.background);
        self.target = try world_renderer.ColorTarget.create(self.device.device, size, size);
    }

    fn deinit(self: *Rig) void {
        self.gate.open();
        self.target.deinit();
        self.renderer.deinit();
    }

    fn frame(self: *Rig, world: *const World) !void {
        try self.renderer.render(world, camera.camera(), &self.target, 0);
    }

    /// Let the held read go and wait until the worker has built the maps —
    /// without taking them: the next frame's first `pump` lands them.
    fn finishBuild(self: *Rig) void {
        self.gate.open();
        self.renderer.environment_maps.building.waitBuilt();
    }
};

test "a sky built in the background changes nothing the pipeline names until prepare hands it over" {
    var project = try Project.init();
    defer project.deinit();
    var world = try sceneWorld();
    defer world.deinit();
    var rig: Rig = undefined;
    try rig.init(project.root());
    defer rig.deinit();

    try rig.frame(&world);
    setHdri(&world);
    try rig.frame(&world);
    try rig.frame(&world);
    try std.testing.expect(rig.renderer.environment_maps.isPending());
    rig.finishBuild();

    // What every frame does first. The maps it lands must not replace the
    // ones the pipeline names: they are bound eighty lines later, and
    // everything in between that rebuilds the scene bind group reads them.
    const bound = rig.renderer.pipeline.env_generation;
    rig.renderer.environment_maps.pump();
    try std.testing.expectEqual(bound, rig.renderer.environment_maps.builds);

    // And the frame itself lands and binds them.
    try rig.frame(&world);
    try std.testing.expect(!rig.renderer.environment_maps.isPending());
    try std.testing.expect(rig.renderer.environment_maps.hdri_ready);
    try std.testing.expectEqual(rig.renderer.environment_maps.builds, rig.renderer.pipeline.env_generation);
}

/// What changes on the frame the maps land, besides them.
const Change = enum {
    /// The agent's `Light` edit: one cascade becomes two.
    sun_cascades,
    /// A `shadow_quality` edit: the sun's map is resized.
    shadow_quality,
    /// Twenty point lights appear: the light buffers grow.
    lights,
    /// A spot light starts casting: the spot shadow array is made.
    spot_shadows,
    /// Seventy toon cubes: the style buffer grows past its first 64.
    styles,
    /// The Environment is deleted while its HDRI builds.
    environment_removed,
};

fn landWith(change: Change) !void {
    var project = try Project.init();
    defer project.deinit();
    var world = try sceneWorld();
    defer world.deinit();
    var rig: Rig = undefined;
    try rig.init(project.root());
    defer rig.deinit();

    try rig.frame(&world);
    const scope = compute.ErrorScope.push(rig.device.device, rig.device.instance);
    // Popped once, whatever happens: a scope left on the shared device would
    // swallow the next test's errors.
    var popped = false;
    defer if (!popped) {
        _ = scope.pop();
    };
    setHdri(&world);
    try rig.frame(&world);
    try rig.frame(&world);
    rig.finishBuild();

    switch (change) {
        .sun_cascades => {
            sunOf(&world).shadow_cascades = 2;
            sunOf(&world).shadow_softness = 1.8;
        },
        .shadow_quality => environmentOf(&world).shadow_quality = .low,
        .lights => for (0..20) |index| {
            const light = try world.createNamedEntity("Lamp");
            const offset: f32 = @floatFromInt(index);
            try world.setComponent(light, Transform, Transform.ident.translate(math.vec3(offset * 0.3 - 3, 1, -4)));
            try world.setComponent(light, components.LightComponent, .{ .kind = .point, .intensity = 1, .range = 3, .cast_shadows = false });
        },
        .spot_shadows => {
            const spot = try world.createNamedEntity("Spot");
            try world.setComponent(spot, Transform, Transform.ident.translate(math.vec3(0, 2, -3)).withRotation(math.vec3_right, math.toRadians(-90)));
            try world.setComponent(spot, components.LightComponent, .{ .kind = .spot, .intensity = 3, .range = 6, .cast_shadows = true });
        },
        .styles => for (0..70) |index| {
            const toon = try world.createNamedEntity("Toon");
            const offset: f32 = @floatFromInt(index);
            try world.setComponent(toon, Transform, .{ .position = math.vec3(@mod(offset, 10) * 0.4 - 2, -0.6, -2 - @floor(offset / 10) * 0.4), .scale = math.vec3(0.2, 0.2, 0.2) });
            var box = components.MeshRenderer{};
            box.setMesh("cube");
            try world.setComponent(toon, components.MeshRenderer, box);
            try world.setComponent(toon, components.MaterialComponent, .{ .model = .toon, .base_color = .{ 0.9, 0.4, 0.2, 1 } });
        },
        .environment_removed => world.removeComponent(world.entitiesWith(Environment)[0], Environment),
    }
    // The frame the maps land on.
    try rig.frame(&world);
    // A frame after, with one more shadow rebuild: no view may be stale.
    sunOf(&world).shadow_cascades = 3;
    try rig.frame(&world);
    if (change == .environment_removed) {
        const again = try world.createNamedEntity("Environment");
        try world.setComponent(again, Environment, .{ .sky = .gradient });
        try rig.frame(&world);
    }
    const pixels = try headless.readback(allocator, rig.device.instance, rig.device.device, rig.device.queue, &rig.target);
    defer allocator.free(pixels);
    popped = true;
    try std.testing.expectEqual(@as(usize, 0), scope.pop());
    if (change != .environment_removed) try std.testing.expect(rig.renderer.environment_maps.hdri_ready);
}

test "an HDRI that lands on the frame the sun gets a second cascade draws without a GPU error" {
    try landWith(.sun_cascades);
}

test "an HDRI that lands on the frame the shadow quality changes draws without a GPU error" {
    try landWith(.shadow_quality);
}

test "an HDRI that lands on the frame the light buffers grow draws without a GPU error" {
    try landWith(.lights);
}

test "an HDRI that lands on the frame a spot light starts casting draws without a GPU error" {
    try landWith(.spot_shadows);
}

test "an HDRI that lands on the frame the style buffer grows draws without a GPU error" {
    try landWith(.styles);
}

test "an HDRI that lands after its Environment was deleted draws without a GPU error" {
    try landWith(.environment_removed);
}

// The same class, without a sky: the spot shadow array is made the first
// time a spot casts, inside the frame's render — after the frame has already
// built each reflection probe's group 0 around the 1 × 1 placeholder it
// replaces. Destroying the placeholder there left every draw inside a
// captured probe naming a destroyed texture, and the submit was fatal.
test "a spot light that starts casting inside a captured reflection probe draws without a GPU error" {
    const device = try headless.sharedDevice();
    var world = try sceneWorld();
    defer world.deinit();
    const probe = try world.createNamedEntity("Probe");
    try world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 0, -3)));
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 6, 6, 6, 0 }, .resolution = 32 });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    try renderer.render(&world, camera.camera(), &target, 0);
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 1), renderer.probe_captures_total);

    const scope = compute.ErrorScope.push(device.device, device.instance);
    var popped = false;
    defer if (!popped) {
        _ = scope.pop();
    };
    const spot = try world.createNamedEntity("Spot");
    try world.setComponent(spot, Transform, Transform.ident.translate(math.vec3(0, 2, -3)).withRotation(math.vec3_right, math.toRadians(-90)));
    try world.setComponent(spot, components.LightComponent, .{ .kind = .spot, .intensity = 3, .range = 6, .cast_shadows = true });
    try renderer.render(&world, camera.camera(), &target, 0);
    try renderer.render(&world, camera.camera(), &target, 0);
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(pixels);
    popped = true;
    try std.testing.expectEqual(@as(usize, 0), scope.pop());
    // The probe was not captured again: its groups were the ones at risk.
    try std.testing.expectEqual(@as(u32, 1), renderer.probe_captures_total);
}
