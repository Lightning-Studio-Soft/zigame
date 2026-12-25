//! A small stage for the effects' render tests: a floor, a wall and a pillar,
//! at night or by day, one camera, and effects that play on it tick by tick.
//! Not a test file itself.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const compute = @import("compute.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const presets = @import("../environment/presets.zig");
const weather_rules = @import("../environment/weather.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const system_mod = @import("../effects/system.zig");
const format = @import("../effects/format.zig");
const look_at = @import("../effects/look_at.zig");

const allocator = std.testing.allocator;

pub const Light = enum { night, day, none };

pub const Studio = struct {
    device: *headless.HeadlessDevice,
    world: World,
    renderer: world_renderer.WorldRenderer,
    system: *system_mod.System,
    /// It has the environment as well.
    sun: Entity,
    camera: Entity,
    /// The world has no effects at all, not even the means to play one.
    without: bool = false,
    /// The project's `rendering`.
    settings: rendering_settings.Settings = .{},
    eye: world_renderer.EntityCamera,
    time: f32 = 0,

    pub fn init(light: Light) !Studio {
        const device = try headless.sharedDevice();
        var world = World.init(allocator);
        errdefer world.deinit();
        if (light != .none) {
            try block(&world, "Floor", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
            try block(&world, "Wall", .{ 0, 2, -4 }, .{ 12, 4, 0.4 });
            try block(&world, "Pillar", .{ 2.6, 1, -1.5 }, .{ 0.7, 2, 0.7 });
        }
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.vec3(-0.5, -0.8, -0.35)) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = if (light == .day) 3 else 0.12, .color = if (light == .day) .{ 1, 0.95, 0.86, 1 } else .{ 0.55, 0.7, 1, 1 } });
        try world.setComponent(sun, components.Environment, if (light == .day) .{} else .{
            .zenith_color = .{ 0.006, 0.010, 0.025, 1 },
            .horizon_color = .{ 0.020, 0.026, 0.045, 1 },
            .ground_color = .{ 0.006, 0.006, 0.008, 1 },
        });
        const camera = try world.createNamedEntity("Camera");
        try world.setComponent(camera, Transform, Transform.ident);
        try world.setComponent(camera, components.CameraComponent, .{});
        try world.setComponent(camera, components.PostProcess, .{ .bloom = 0.35, .bloom_threshold = 1.2 });
        const system = try allocator.create(system_mod.System);
        system.* = .init(allocator, "");
        return .{
            .device = device,
            .world = world,
            .renderer = .init(allocator, device.device, device.queue),
            .system = system,
            .sun = sun,
            .camera = camera,
            .eye = .lookingAt(math.vec3(0, 1.7, 5.2), math.vec3(0, 1.0, 0)),
        };
    }

    pub fn deinit(self: *Studio) void {
        self.renderer.deinit();
        self.system.deinit();
        allocator.destroy(self.system);
        self.world.deinit();
    }

    pub fn block(world: *World, name: []const u8, place: [3]f32, size: [3]f32) !void {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], place[1], place[2]), .rotation = Transform.ident.rotation, .scale = math.vec3(size[0], size[1], size[2]) });
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("cube");
        mesh.setMaterial("#8a8680");
        try world.setComponent(entity, components.MeshRenderer, mesh);
    }

    pub fn put(self: *Studio, name: []const u8, text: []const u8) !void {
        var why: format.Diag = .{};
        _ = self.system.library.put(name, text, &why) catch |err| {
            std.debug.print("{s} refused: {s}\n", .{ name, why.message() });
            return err;
        };
    }

    pub fn play(self: *Studio, start: *const system_mod.Start) !system_mod.Handle {
        return self.system.play(start) orelse error.NothingPlays;
    }

    pub fn run(self: *Studio, ticks: usize) void {
        for (0..ticks) |_| {
            self.system.tick(&.{ .ctx = &self.world, .place = placeOf, .wind = windAt }, 1.0 / 60.0);
            self.time += 1.0 / 60.0;
            // As a session does: what starts in another frame has another
            // handle.
            self.system.enter(self.system.frame + 1, false);
        }
    }

    fn windAt(ctx: *anyopaque, place: [3]f32) [3]f32 {
        const world: *World = @ptrCast(@alignCast(ctx));
        return weather_rules.windOn(world, place, 1);
    }

    fn placeOf(ctx: *anyopaque, entity: u32, bone: []const u8, since: u64) ?system_mod.Place {
        _ = bone;
        const world: *World = @ptrCast(@alignCast(ctx));
        if (!world.isAlive(entity) or world.bornAfter(entity, since)) return null;
        const transform = world_matrices.transformOf(world, entity);
        return .{ .position = .{ transform.position[0], transform.position[1], transform.position[2] }, .turned = transform.rotation };
    }

    /// The picture now; the caller frees it. No message from the graphics
    /// card is let pass.
    pub fn picture(self: *Studio, width: u32, height: u32) ![]u8 {
        self.world.effects = if (self.without) null else self.system;
        const scope = compute.ErrorScope.push(self.device.device, self.device.instance);
        const pixels = try headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &self.world, self.eye.camera(), width, height, self.time, null, self.settings);
        errdefer allocator.free(pixels);
        try std.testing.expectEqual(@as(usize, 0), scope.pop());
        return pixels;
    }

    /// A picture as a running game draws it, that nobody reads back.
    pub fn frame(self: *Studio, width: u32, height: u32) !void {
        var target = try self.game(width, height);
        target.deinit();
    }

    /// The same, for whoever wants to see what a player sees; the caller frees
    /// it.
    pub fn seen(self: *Studio, width: u32, height: u32) ![]u8 {
        var target = try self.game(width, height);
        defer target.deinit();
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &target);
    }

    fn game(self: *Studio, width: u32, height: u32) !world_renderer.ColorTarget {
        self.world.effects = if (self.without) null else self.system;
        const scope = compute.ErrorScope.push(self.device.device, self.device.instance);
        var target = try world_renderer.ColorTarget.create(self.device.device, width, height);
        errdefer target.deinit();
        try self.renderer.renderWithSettings(&self.world, self.eye.camera(), &target, self.time, self.settings);
        try std.testing.expectEqual(@as(usize, 0), scope.pop());
        return target;
    }

    /// Until the graphics card has done all it was given.
    pub fn wait(self: *const Studio) void {
        _ = wgpu.wgpuDevicePoll(self.device.device, @intFromBool(true), null);
    }

    /// `count` pictures side by side, `ticks` apart, for whoever wants to look.
    pub fn strip(self: *Studio, name: []const u8, count: usize, ticks: usize, width: u32, height: u32) !void {
        const sheet = try allocator.alloc(u8, width * count * height * 4);
        defer allocator.free(sheet);
        for (0..count) |number| {
            self.run(ticks);
            const pixels = try self.picture(width, height);
            defer allocator.free(pixels);
            for (0..height) |row| @memcpy(sheet[(row * count + number) * width * 4 ..][0 .. width * 4], pixels[row * width * 4 ..][0 .. width * 4]);
        }
        look_at.save(allocator, name, sheet, @intCast(width * count), height);
    }
};
