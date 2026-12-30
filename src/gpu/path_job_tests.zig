//! A path-traced picture made a little at a time (`path_job.zig`), asked for as the
//! editor asks for it (`headless.zig`): it is the one made at once, of the moment it
//! began in, whatever the window draws meanwhile.
const std = @import("std");
const wgpu = @import("wgpu");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const path_trace_ops = @import("../ops/path_trace_ops.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const allocator = testing.allocator;
const Session = ops_mod.Session;
const width = 96;
const height = 64;

/// The sandbox project in a folder of its own, and a renderer of it.
const Sandbox = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    session: *Session,
    renderer: headless.SessionRenderer,

    fn open() !Sandbox {
        const device = try headless.sharedDevice();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .renderer = try .initOn(allocator, device, root) };
    }

    fn close(self: *Sandbox) void {
        self.renderer.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The render that makes `part` of a path-traced picture. The caller owns the pixels.
    fn draw(self: *Sandbox, part: path_trace_ops.Part) ![]u8 {
        self.session.render_path_traced = .{ .samples = 40 };
        self.session.render_path_part = part;
        defer {
            self.session.render_path_traced = null;
            self.session.render_path_part = .whole;
        }
        const backend = self.renderer.renderer();
        return backend.vtable.renderSession.?(backend.ctx, allocator, self.session, .game, width, height);
    }

    fn start(self: *Sandbox) !void {
        const pixels = try self.draw(.start);
        defer allocator.free(pixels);
        try testing.expectEqual(@as(usize, 0), pixels.len);
    }

    fn follow(self: *Sandbox, nanoseconds: u64) !bool {
        return self.renderer.renderer().followPaths(nanoseconds);
    }

    /// A frame of the window, of another size than the picture.
    fn frame(self: *Sandbox) !void {
        _ = try self.renderer.renderer().renderFrame(self.session, 200, 120);
    }

    fn sky(self: *Sandbox) *components.Environment {
        const world = &self.session.world;
        return world.getComponentMut(world.entitiesWith(components.Environment)[0], components.Environment).?;
    }

    /// What a game does in a few seconds: a thing goes, one moves and a lamp comes, and
    /// the camera, the sun and the sky aren't what they were, nor is there air. And
    /// whoever looks has asked for all of a hit's flash.
    fn liveOn(self: *Sandbox) !void {
        const world = &self.session.world;
        const things = world.entitiesWith(components.MeshRenderer);
        const gone = things[1];
        world.getComponentMut(things[2], Transform).?.position[0] -= 2;
        world.destroyEntity(gone);
        const lamp = try world.createEntity();
        try world.setComponent(lamp, Transform, .{ .position = math.vec3(0, 2, 2) });
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 20 });
        const sun = world.entitiesWith(components.LightComponent)[0];
        world.getComponentMut(sun, components.LightComponent).?.color = .{ 0.1, 0.2, 1, 1 };
        const camera = world.entitiesWith(components.CameraComponent)[0];
        world.getComponentMut(camera, Transform).?.position[1] += 1;
        self.sky().zenith_color = .{ 0.9, 0.2, 0.1, 1 };
        self.sky().air = false;
        world.viewer.flash = 1;
        self.session.elapsed += 3;
    }
};

test "path_job: a picture made a little at a time is the one made at once, of the moment it began in" {
    // As the project is, and in air, which the window gives back meanwhile, in an impact
    // frame that whoever looks has a quarter of.
    for ([_]bool{ false, true }) |air| {
        var sandbox = try Sandbox.open();
        defer sandbox.close();
        sandbox.sky().air = air;
        sandbox.sky().air_density = 0.1;
        if (air) {
            const world = &sandbox.session.world;
            try world.setComponent(world.entitiesWith(components.CameraComponent)[0], components.PostProcess, .{ .impact_frames = 1000 });
            world.viewer.flash = 0.25;
        }
        try sandbox.frame();
        const whole = try sandbox.draw(.whole);
        defer allocator.free(whole);

        try sandbox.start();
        try testing.expect(!try sandbox.follow(1));
        try sandbox.liveOn();
        const revision = sandbox.session.world.write_revision;
        // A sky that another one replaced is given back two frames later, and the picture
        // goes on naming it.
        for (0..4) |_| {
            try sandbox.frame();
            try testing.expect(!try sandbox.follow(1));
        }
        while (!try sandbox.follow(5 * std.time.ns_per_ms)) {}
        const pixels = try sandbox.draw(.end);
        defer allocator.free(pixels);
        try reference_picture.expectExact((try headless.sharedDevice()).repeats, whole, pixels);
        // Nothing of it is left, and the game is where it was.
        try testing.expect(sandbox.renderer.world.bounced.job == null);
        try testing.expectEqual(revision, sandbox.session.world.write_revision);

        const next = try sandbox.draw(.whole);
        defer allocator.free(next);
        try reference_picture.expectNotSame(whole, next);
    }
}

test "path_job: a picture that is given up leaves nothing behind" {
    var sandbox = try Sandbox.open();
    defer sandbox.close();
    try testing.expectError(error.NoPictureStarted, sandbox.follow(1));
    try testing.expectError(error.RenderFailed, sandbox.draw(.end));
    // Another one in its place.
    for (0..2) |_| {
        try sandbox.start();
        try testing.expect(!try sandbox.follow(1));
    }

    gpu_errors.test_expects_errors = true;
    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_Unknown, "one a test stands in for");
    const lost = sandbox.follow(1);
    gpu_errors.resetForTest();
    try testing.expectError(error.DeviceLost, lost);
    try testing.expect(sandbox.renderer.world.bounced.job == null);
    // And one that goes with its renderer.
    try sandbox.start();
}

test "path_job: a game's smoke goes on after a picture of a moment that is over" {
    var sandbox = try Sandbox.open();
    defer sandbox.close();
    const world = &sandbox.session.world;
    const fire = try world.createEntity();
    try world.setComponent(fire, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(fire, components.ParticleEmitter, .{ .simulation = .gpu, .max_particles = 200, .rate = 60, .burst = 0, .lifetime = 5 });
    try sandbox.session.ops().setPlayState(.playing);
    const device = try headless.sharedDevice();
    const smoke = &sandbox.renderer.world.gpu_particles;
    var alive: [3]u32 = undefined;
    for (0..60) |_| {
        _ = sandbox.session.advance(1.0 / 60.0);
        try sandbox.frame();
    }
    alive[0] = try smoke.aliveCount(device.instance, fire);
    try sandbox.start();
    for (0..60) |_| {
        _ = sandbox.session.advance(1.0 / 60.0);
        try sandbox.frame();
    }
    alive[1] = try smoke.aliveCount(device.instance, fire);
    while (!try sandbox.follow(5 * std.time.ns_per_ms)) {}
    allocator.free(try sandbox.draw(.end));
    try sandbox.frame();
    alive[2] = try smoke.aliveCount(device.instance, fire);
    try testing.expect(alive[1] > alive[0]);
    try testing.expect(alive[2] >= alive[1]);
}

/// Whether `thing` still points at what a system made for it.
fn holdsMade(world: anytype, thing: u32) bool {
    inline for (.{ @import("../cloth/cloth.zig").Handle, @import("../crowd/crowd.zig").Handle, @import("../water/water.zig").Handle }) |Held| {
        if (world.getComponent(thing, Held) != null) return true;
    }
    return false;
}

test "path_job: a picture whose play is stopped before its end draws nothing that is gone" {
    for ([_]enum { cloth, crowd, water }{ .cloth, .crowd, .water }) |kind| {
        var sandbox = try Sandbox.open();
        defer sandbox.close();
        const world = &sandbox.session.world;
        const thing = try world.createEntity();
        try world.setComponent(thing, Transform, .{ .position = math.vec3(0, 2, 0) });
        switch (kind) {
            .crowd => try world.setComponent(thing, components.Crowd, .{ .capacity = 64, .spawn_at_start = 32, .spawn_radius = 2, .region_size = 40, .radius = 0.4, .unit_height = 1 }),
            .cloth => try world.setComponent(thing, components.Cloth, .{ .cols = 8, .rows = 8, .width = 2, .height = 2 }),
            // And something in it, that stirs it.
            .water => {
                try world.setComponent(thing, components.Water, .{ .size = .{ 12, 12, 0, 0 }, .clarity = 4 });
                const buoy = try world.createEntity();
                try world.setComponent(buoy, Transform, .{ .position = math.vec3(0, 2, 0) });
                try world.setComponent(buoy, components.RigidBody, .{});
                try world.setComponent(buoy, components.Collider, .{ .shape = .sphere, .radius = 0.5 });
            },
        }
        try sandbox.session.ops().setPlayState(.playing);
        for (0..3) |_| _ = sandbox.session.advance(1.0 / 60.0);
        try sandbox.frame();
        try sandbox.start();
        try testing.expect(holdsMade(world, thing));
        // Somebody presses Stop while its paths are followed.
        try sandbox.session.ops().setPlayState(.stopped);
        var copy: ?@TypeOf(world.*) = null;
        defer if (copy) |*made| made.deinit();
        const then = try sandbox.renderer.world.bounced.job.?.moment.?.worldThen(allocator, world, &copy);
        try testing.expect(then != world and !holdsMade(then, thing));
        try sandbox.frame();
        while (!try sandbox.follow(5 * std.time.ns_per_ms)) {}
        const pixels = try sandbox.draw(.end);
        defer allocator.free(pixels);
        try testing.expectEqual(@as(usize, width * height * 4), pixels.len);
    }
}

test "path_job: a picture of a moment that is over keeps to what the game was made with" {
    var sandbox = try Sandbox.open();
    defer sandbox.close();
    const world = &sandbox.session.world;
    world.glass_lets_light_in = false;
    world.rules_grow_models = false;
    try sandbox.start();
    try sandbox.liveOn();
    var copy: ?@TypeOf(world.*) = null;
    defer if (copy) |*made| made.deinit();
    const then = try sandbox.renderer.world.bounced.job.?.moment.?.worldThen(allocator, world, &copy);
    try testing.expect(then != world);
    try testing.expect(!then.glass_lets_light_in and !then.rules_grow_models);
    try testing.expect(then.shadows_meet_casters and then.shaders_on_every_surface);
    while (!try sandbox.follow(5 * std.time.ns_per_ms)) {}
    const pixels = try sandbox.draw(.end);
    allocator.free(pixels);
}
