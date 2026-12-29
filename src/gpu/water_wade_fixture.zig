//! What the render tests of wading share: a character of the ragdoll tests that
//! walks through shallow water under a sky, with the ripples ticked as a session
//! ticks them (`water_wade_render_tests.zig`).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const look = @import("water_look_fixture.zig");
const sky_stage = @import("sky_stage_fixture.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ragdoll_fixture = @import("../physics/ragdoll_fixture.zig");
const water = @import("../water/water.zig");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/world.zig").Entity;

const allocator = std.testing.allocator;
const step_seconds: f32 = 1.0 / 60.0;

pub const Walker = struct {
    who: ragdoll_fixture.Who,
    clip: []const u8,
    /// Metres a second along +Z, and how many times its size it is.
    speed: f32,
    size: f32 = 1,
    /// Metres of water it stands in.
    depth: f32,
};

pub const Wade = struct {
    stage: *ragdoll_fixture.Stage,
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    waters: water.Waters,
    lake: Entity,
    eye: Entity,
    speed: f32,
    time: f32 = 0,

    pub fn init(walker: Walker, described: components.Water) !Wade {
        const device = headless.sharedDevice() catch return error.SkipZigTest;
        const stage = try ragdoll_fixture.Stage.init(walker.who);
        errdefer stage.deinit();
        const world = &stage.world;
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere, .time_of_day = 10, .sun_tilt = 25 });
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .ident);
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
        // The bed, so that who walks on it stands `depth` deep.
        const bed = try world.createNamedEntity("Bed");
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try world.setComponent(bed, Transform, Transform.ident.translate(math.vec3(0, -walker.depth - 0.5, 0)).withScaleVec(math.vec3(400, 1, 400)));
        try world.setComponent(bed, components.MeshRenderer, mesh);
        try world.setComponent(bed, components.MaterialComponent, look.sand);
        const lake = try world.createNamedEntity("Lake");
        try world.setComponent(lake, Transform, .ident);
        try world.setComponent(lake, components.Water, described);
        const eye = try world.createNamedEntity("Eye");
        try world.setComponent(eye, Transform, .ident);
        try world.setComponent(eye, components.CameraComponent, .{});
        const model = world.getComponentMut(stage.model, Transform).?;
        model.scale *= math.splat3(walker.size);
        model.position[1] *= walker.size;
        const body = world.getComponentMut(stage.hero, components.CharacterBody).?;
        body.height *= walker.size;
        body.radius *= walker.size;
        world.getComponentMut(stage.hero, Transform).?.position = math.vec3(0, body.height / 2 - walker.depth, 0);
        stage.clips().setClip(walker.clip);
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        renderer.setAssetRoot(stage.root());
        return .{ .stage = stage, .device = device, .renderer = renderer, .waters = .init(allocator), .lake = lake, .eye = eye, .speed = walker.speed };
    }

    pub fn deinit(self: *Wade) void {
        self.waters.deinit();
        self.renderer.deinit();
        self.stage.deinit();
    }

    pub fn at(self: *Wade) [3]f32 {
        const place = self.stage.world.getComponent(self.stage.hero, Transform).?.position;
        return .{ place[0], 0, place[2] };
    }

    /// Look from `from` to `to`, both from whoever walks, on the water.
    pub fn view(self: *Wade, from: [3]f32, to: [3]f32) world_renderer.EntityCamera {
        const middle = self.at();
        return sky_stage.lookingFrom(
            .{ middle[0] + from[0], middle[1] + from[1], middle[2] + from[2] },
            .{ middle[0] + to[0], middle[1] + to[1], middle[2] + to[2] },
        );
    }

    /// `count` steps of the walk, the camera beside it.
    pub fn walk(self: *Wade, count: usize) !void {
        const world = &self.stage.world;
        for (0..count) |_| {
            world.getComponentMut(self.stage.hero, Transform).?.position[2] += self.speed * step_seconds;
            const place = self.at();
            world.getComponentMut(self.eye, Transform).?.position = math.vec3(place[0], 2, place[2] + 5);
            self.stage.animate();
            try self.waters.tick(world, &self.stage.library, self.time, step_seconds);
            self.time += step_seconds;
        }
    }

    /// Caller frees.
    pub fn picture(self: *Wade, camera: world_renderer.EntityCamera, wide: u32, tall: u32, settings: rendering_settings.Settings) ![]u8 {
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &self.stage.world, camera.camera(), wide, tall, self.time, null, settings);
    }

    pub fn photograph(self: *Wade, name: []const u8, camera: world_renderer.EntityCamera) !void {
        const pixels = try self.picture(camera, 1280, 720, .{ .weather_quality = .high, .post_process = .{ .bloom = 0.1, .fxaa = true } });
        defer allocator.free(pixels);
        try sky_stage.keep(name, 1280, 720, pixels);
    }
};
