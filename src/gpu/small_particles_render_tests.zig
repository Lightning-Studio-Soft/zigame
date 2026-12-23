//! Small particles on a picture whose scene is drawn smaller (docs/RENDERING.md →
//! "Render scale" → "Small particles"): as bright, as small and as many as when every
//! pixel is drawn, hidden by what stands before them, and nothing of one is lost or
//! drawn twice while it grows.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const picture_error = @import("picture_error.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;
const width: u32 = 320;
const height: u32 = 180;
const Settings = rendering_settings.Settings;

const eye = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 6), math.vec3(0, 0, 0));

/// A grey wall far behind, a dark post in the middle of the picture before it, and an
/// emitter between the two.
const Stage = struct {
    world: World,
    renderer: world_renderer.WorldRenderer,
    frame: u32 = 0,

    fn open(emitter: components.ParticleEmitter, at: math.Vec, post: ?components.PostProcess) !Stage {
        const device = try headless.sharedDevice();
        var world = World.init(allocator);
        errdefer world.deinit();
        if (post) |look| {
            const camera = try world.createNamedEntity("Camera");
            try world.setComponent(camera, components.CameraComponent, .{ .active = true });
            try world.setComponent(camera, components.PostProcess, look);
        }
        for ([_][]const u8{ "Wall", "Post" }, [_]math.Vec{ math.vec3(0, 0, -4), math.vec3(0, 0, 2) }, [_]math.Vec{ math.vec3(40, 30, 0.1), math.vec3(0.5, 8, 0.1) }, [_][]const u8{ "#303030", "#101010" }) |name, position, scale, color| {
            const thing = try world.createNamedEntity(name);
            try world.setComponent(thing, Transform, .{ .position = position, .scale = scale });
            var mesh = components.MeshRenderer{ .cast_shadows = false };
            mesh.setMesh("cube");
            mesh.setMaterial(color);
            try world.setComponent(thing, components.MeshRenderer, mesh);
            try world.setComponent(thing, components.MaterialComponent, .{ .unlit = true });
        }
        const fire = try world.createNamedEntity("Fire");
        try world.setComponent(fire, Transform, .{ .position = at });
        try world.setComponent(fire, components.ParticleEmitter, emitter);
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        renderer.film = true;
        return .{ .world = world, .renderer = renderer };
    }

    fn close(self: *Stage) void {
        self.renderer.deinit();
        self.world.deinit();
    }

    /// The picture after `frames` more frames, sixty a second.
    fn play(self: *Stage, frames: u32, settings: Settings) ![]u8 {
        const device = try headless.sharedDevice();
        var last: ?[]u8 = null;
        errdefer if (last) |pixels| allocator.free(pixels);
        for (0..frames) |_| {
            self.frame += 1;
            particles.tick(&self.world, 1.0 / 60.0);
            const pixels = try headless.renderToPixelsWithSettings(allocator, &self.renderer, device.instance, &self.world, eye.camera(), width, height, @as(f32, @floatFromInt(self.frame)) / 60.0, null, settings);
            if (last) |before| allocator.free(before);
            last = pixels;
        }
        return last.?;
    }
};

/// The stage with no particle on it.
fn emptyStage(at: math.Vec, post: ?components.PostProcess, frames: u32, settings: Settings) ![]u8 {
    var bare = try Stage.open(.{ .rate = 0 }, at, post);
    defer bare.close();
    return bare.play(frames, settings);
}

/// Sparks two or three pixels wide that fly every way.
fn sparks(simulation: components.ParticleSimulation) components.ParticleEmitter {
    return .{ .rate = 600, .max_particles = 512, .seed = 7, .lifetime = 1, .speed = 3, .spread_deg = 180, .size_start = 0.13, .size_end = 0.12, .color_start = .{ 1, 0.8, 0.4, 1 }, .color_end = .{ 1, 0.5, 0.2, 1 }, .blend = .additive, .gravity = .{ 0, 0, 0, 0 }, .simulation = simulation };
}

/// How much brighter `pixels` are than `without`, all together but for the pixels of
/// `but`, in pixels of white light.
fn light(pixels: []const u8, without: []const u8, but: ?[]const bool) f64 {
    var sum: f64 = 0;
    for (pixels, without, 0..) |with, dark, index| {
        if (index % 4 == 3) continue;
        if (but) |left_out| if (left_out[index / 4]) continue;
        const one = std.math.pow(f64, @as(f64, @floatFromInt(with)) / 255, 2.2) - std.math.pow(f64, @as(f64, @floatFromInt(dark)) / 255, 2.2);
        sum += one / 3;
    }
    return sum;
}

const middle = math.vec3(0, 0, 0);

const smaller = [_]Settings{
    .{ .resolution = .{ .scale = 0.5 } },
    .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } },
    .{ .resolution = .{ .scale = 0.33 } },
    .{ .resolution = .{} },
};

test "small particles: a spark is what it is when every pixel is drawn, whatever the scene's size" {
    for ([_]components.ParticleSimulation{ .cpu, .gpu }) |simulation| for ([_]?components.PostProcess{ null, .{ .tonemap = .none } }) |post| {
        var stage = try Stage.open(sparks(simulation), middle, post);
        defer stage.close();
        const every = try stage.play(20, .{});
        defer allocator.free(every);
        try std.testing.expect(stage.renderer.small_particles == null);
        const dark = try emptyStage(middle, post, 20, .{});
        defer allocator.free(dark);
        const spark = try allocator.alloc(bool, width * height);
        defer allocator.free(spark);
        // The post hides what is behind it by the scene's own pixels, so along its
        // edges a spark ends up to one of them early or late: nothing is compared there.
        const behind = try allocator.alloc(bool, width * height);
        defer allocator.free(behind);
        const beside = try allocator.alloc(bool, width * height);
        defer allocator.free(beside);
        var seen: usize = 0;
        var hiding: usize = 0;
        for (spark, behind, beside, 0..) |*is, *hides, *edge, pixel| {
            const column = pixel % width;
            var posts: usize = 0;
            for (column -| 3..@min(column + 4, width)) |near| posts += @intFromBool(dark[(pixel - column + near) * 4] + 16 < dark[0]);
            hides.* = posts == 7;
            edge.* = posts > 0 and posts < 7;
            hiding += @intFromBool(hides.*);
            is.* = !edge.* and @abs(@as(i32, every[pixel * 4]) - dark[pixel * 4]) > 40;
            seen += @intFromBool(is.*);
        }
        errdefer std.debug.print("\n[small particles] {t}: {d} pixels of sparks, {d} of the post before them\n", .{ simulation, seen, hiding });
        try std.testing.expect(seen > 100 and hiding > height * 8);
        for (smaller) |settings| {
            var other = try Stage.open(sparks(simulation), middle, post);
            defer other.close();
            const pixels = try other.play(20, settings);
            defer allocator.free(pixels);
            const same = try emptyStage(middle, post, 20, settings);
            defer allocator.free(same);
            const off = picture_error.rmsWhere(spark, every, pixels);
            const all = [2]f64{ light(every, dark, beside), light(pixels, same, beside) };
            for (behind, 0..) |hides, pixel| if (hides) try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(same[pixel * 4])), @as(f32, @floatFromInt(pixels[pixel * 4])), 1);
            errdefer std.debug.print("\n[small particles] {t}, post {}, at {d}, {t}: {d} pixels {d:.2} of 255 off, light {d:.1}, all of it {d:.1}\n", .{ simulation, post != null, settings.resolution.?.scale, settings.resolution.?.upscaler, seen, off, all[1], all[0] });
            if (support.printMode()) std.debug.print("small particles, {t}, post {}, at {d}, {t}: {d} pixels {d:.2} of 255 off, light {d:.1}, all of it {d:.1}\n", .{ simulation, post != null, settings.resolution.?.scale, settings.resolution.?.upscaler, seen, off, all[1], all[0] });
            try std.testing.expect(off < 6);
            try std.testing.expectApproxEqRel(all[0], all[1], 0.03);
        }
    };
}

test "small particles: nothing of one is lost, or drawn twice, while it grows" {
    for ([_]components.ParticleBlend{ .additive, .alpha }) |blend| for ([_]f32{ 3, 6, 10, 13, 16, 19, 24, 40 }) |across| {
        // One flake that hangs in the air, `across` pixels wide.
        const metres = across * 6 * 2 * @tan(eye.fov_y * 0.5) / @as(f32, @floatFromInt(height));
        const flake = components.ParticleEmitter{ .rate = 0, .burst = 1, .lifetime = 100, .speed = 0, .speed_jitter = 0, .size_start = metres, .size_end = metres, .color_start = .{ 1, 1, 1, 0.9 }, .color_end = .{ 1, 1, 1, 0.9 }, .blend = blend, .gravity = .{ 0, 0, 0, 0 } };
        const aside = math.vec3(2, 0, 0);
        const dark = try emptyStage(aside, null, 1, .{});
        defer allocator.free(dark);
        var stage = try Stage.open(flake, aside, null);
        defer stage.close();
        const every = try stage.play(1, .{});
        defer allocator.free(every);
        const whole = light(every, dark, null);
        try std.testing.expect(whole > 1);
        for ([_]rendering_settings.Resolution.Upscaler{ .temporal, .spatial }) |upscaler| {
            const settings = Settings{ .resolution = .{ .scale = 0.5, .upscaler = upscaler } };
            var other = try Stage.open(flake, aside, null);
            defer other.close();
            const pixels = try other.play(4, settings);
            defer allocator.free(pixels);
            const same = try emptyStage(aside, null, 4, settings);
            defer allocator.free(same);
            const there = light(pixels, same, null);
            errdefer std.debug.print("\n[small particles] {t}, {t}, {d} pixels wide: light {d:.2} of {d:.2}\n", .{ blend, upscaler, across, there, whole });
            if (support.printMode()) std.debug.print("small particles, {t}, {t}, {d} pixels wide: light {d:.2} of {d:.2}\n", .{ blend, upscaler, across, there, whole });
            try std.testing.expectApproxEqRel(whole, there, 0.06);
        }
    };
}

test "small particles: only a frame drawn smaller, or rebuilt, draws them apart" {
    const Case = struct { settings: Settings, post: ?components.PostProcess = null, apart: bool = false };
    for ([_]Case{
        .{ .settings = .{} },
        .{ .settings = .{ .resolution = .{ .upscaler = .spatial } } },
        .{ .settings = .{ .resolution = .{ .scale = 0.5 } }, .apart = true },
        .{ .settings = .{ .resolution = .{ .scale = 0.5 } }, .post = .{ .bloom = 0.5 }, .apart = true },
        // What is done to all the scene is done to its particles too.
        .{ .settings = .{ .resolution = .{ .scale = 0.5 } }, .post = .{ .depth_of_field = 1 } },
        .{ .settings = .{ .resolution = .{ .scale = 0.5 } }, .post = .{ .painterly = 1 } },
    }) |case| {
        var stage = try Stage.open(sparks(.cpu), middle, case.post);
        defer stage.close();
        allocator.free(try stage.play(2, case.settings));
        try std.testing.expectEqual(case.apart, stage.renderer.small_particles != null);
    }
}
