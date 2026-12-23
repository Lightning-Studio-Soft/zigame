//! **The full sky, drawn** (docs/RENDERING.md → "The full sky"), measured in
//! pixels on the headless renderer: the shaders walk the air as the CPU half
//! does, far hills fade into blue, dusk is red and night has a moon and stars,
//! the lighting follows the sun without a step, and a scene that does not ask
//! for it holds nothing.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const apart = @import("sky_stage_fixture.zig").apart;
const atmosphere = @import("../environment/atmosphere.zig");
const sky_model = @import("../environment/sky_model.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const width: u32 = 192;
const height: u32 = 108;
const Environment = components.Environment;
const EntityCamera = world_renderer.EntityCamera;

const Stage = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    world: World,
    sky: Entity,
    view: EntityCamera,

    fn init(described: Environment) !Stage {
        const device = headless.sharedDevice() catch |err| {
            std.debug.print("no GPU ({s}); skipping a sky render test\n", .{@errorName(err)});
            return error.SkipZigTest;
        };
        var world = World.init(allocator);
        errdefer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, Environment, described);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{});
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
        var view = EntityCamera.lookingAt(math.vec3(0, 2, 0), math.vec3(0, 3, -10));
        view.far = 60_000;
        return .{ .device = device, .renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue), .world = world, .sky = sky, .view = view };
    }

    fn deinit(self: *Stage) void {
        self.renderer.deinit();
        self.world.deinit();
    }

    fn settings(self: *Stage) *Environment {
        return self.world.getComponentMut(self.sky, Environment).?;
    }

    fn picture(self: *Stage) ![]u8 {
        return headless.renderToPixels(allocator, &self.renderer, self.device.instance, &self.world, self.view.camera(), width, height, 0, null);
    }

    fn block(self: *Stage, at: [3]f32, size: [3]f32, material: []const u8) !Entity {
        const entity = try self.world.createNamedEntity("Block");
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(size[0], size[1], size[2])));
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        renderer.setMaterial(material);
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }
};

fn mean(pixels: []const u8, x0: u32, y0: u32, w: u32, h: u32) [3]f64 {
    var sum: [3]f64 = @splat(0);
    for (y0..y0 + h) |y| for (x0..x0 + w) |x| {
        for (0..3) |channel| sum[channel] += @floatFromInt(pixels[(y * width + x) * 4 + channel]);
    };
    const count: f64 = @floatFromInt(w * h);
    return .{ sum[0] / count, sum[1] / count, sum[2] / count };
}

fn brightness(color: [3]f64) f64 {
    return (color[0] + color[1] + color[2]) / 3;
}

const full = Environment{ .sky = .atmosphere, .atmosphere_model = .full, .sun_tilt = 30, .stars = 0 };

/// What `fs_sky` writes for a linear colour.
fn shown(color: [3]f32) [3]f64 {
    var out: [3]f64 = undefined;
    for (color, &out) |value, *channel| {
        const x: f64 = value;
        const mapped = std.math.clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0, 1);
        channel.* = std.math.pow(f64, mapped, 1.0 / 2.2) * 255;
    }
    return out;
}

test "the sky on screen is the one the CPU half works out, at noon and at dusk" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    const tables = try allocator.create(sky_model.Tables);
    defer allocator.destroy(tables);
    for ([_]f32{ 12, 17.7, 18.3 }) |hours| {
        stage.settings().time_of_day = hours;
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        const frame = atmosphere.Frame.of(stage.settings(), .{ 0, 2, 0 }, null);
        tables.build(.of(&frame));
        const sky = sky_model.Sky.of(stage.settings(), &frame, tables);
        const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
        const tangent = @tan(stage.view.fov_y / 2);
        for ([_][2]u32{ .{ 20, 10 }, .{ 96, 10 }, .{ 170, 30 }, .{ 60, 50 } }) |place| {
            const x = ((@as(f32, @floatFromInt(place[0])) + 0.5) / width * 2 - 1) * tangent * aspect;
            const y = (1 - (@as(f32, @floatFromInt(place[1])) + 0.5) / height * 2) * tangent;
            const right = math.normalize3(math.cross3(stage.view.forward, stage.view.up));
            const up = math.cross3(right, stage.view.forward);
            const way = math.normalize3(stage.view.forward + right * @as(math.Vec, @splat(x)) + up * @as(math.Vec, @splat(y)));
            const told = shown(sky.lit(.{ way[0], way[1], way[2] }));
            const seen = mean(pixels, place[0], place[1], 1, 1);
            std.debug.print("full sky {d:.1} h: cpu {d:.0} {d:.0} {d:.0}, gpu {d:.0} {d:.0} {d:.0}\n", .{ hours, told[0], told[1], told[2], seen[0], seen[1], seen[2] });
            for (told, seen) |one, other| try std.testing.expect(@abs(one - other) < 6);
        }
    }
}

test "far black hills fade into blue, near ones stay black, and the haze can be turned off" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    _ = try stage.block(.{ -60, 0, -200 }, .{ 100, 60, 10 }, "#000000");
    _ = try stage.block(.{ 6000, 0, -20_000 }, .{ 11_000, 6000, 10 }, "#000000");
    const hazy = try stage.picture();
    defer allocator.free(hazy);
    const near = mean(hazy, 60, 50, 10, 6);
    const far = mean(hazy, 130, 50, 10, 6);
    std.debug.print("haze: near {d:.0} {d:.0} {d:.0}, far {d:.0} {d:.0} {d:.0}\n", .{ near[0], near[1], near[2], far[0], far[1], far[2] });
    try std.testing.expect(far[2] > near[2] + 40);
    try std.testing.expect(far[2] > far[0] + 15);
    stage.settings().aerial_perspective = 0;
    const clear = try stage.picture();
    defer allocator.free(clear);
    try std.testing.expect(mean(clear, 130, 50, 10, 6)[2] < near[2] + 10);
}

test "night has a moon that shows its phase, stars, and moonlight on the ground" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    stage.settings().time_of_day = 0;
    stage.settings().sun_size = 12;
    const ground = try stage.block(.{ 0, -0.5, 0 }, .{ 200, 1, 200 }, "white");
    _ = ground;
    // At midnight a full moon stands where the sun does at noon.
    stage.view = EntityCamera.lookingAt(math.vec3(0, 2, 0), math.vec3(0, 2 + @cos(0.5236), @sin(0.5236)));
    stage.view.up = math.vec3(1, 0, 0);
    const moon = try stage.picture();
    defer allocator.free(moon);
    const face = brightness(mean(moon, width / 2 - 4, height / 2 - 4, 8, 8));
    const beside = brightness(mean(moon, 10, 10, 20, 20));
    std.debug.print("moon: face {d:.0}, sky beside it {d:.0}\n", .{ face, beside });
    try std.testing.expect(face > 100 and beside < 60);

    stage.settings().stars = 1;
    const starry = try stage.picture();
    defer allocator.free(starry);
    var points: u32 = 0;
    for (0..width * height) |index| points += @intFromBool(starry[index * 4 + 1] > moon[index * 4 + 1] +| 30);
    std.debug.print("stars: {d} bright pixels\n", .{points});
    try std.testing.expect(points > 5 and points < width * height / 50);

    // The ground under a full moon, and under a new one.
    stage.view = EntityCamera.lookingAt(math.vec3(0, 4, 0), math.vec3(0, 0, -6));
    const lit = try stage.picture();
    defer allocator.free(lit);
    stage.settings().moon_phase = 0;
    const dark = try stage.picture();
    defer allocator.free(dark);
    const by_full = brightness(mean(lit, 60, 50, 60, 40));
    const by_new = brightness(mean(dark, 60, 50, 60, 40));
    std.debug.print("ground: full moon {d:.0}, new moon {d:.0}\n", .{ by_full, by_new });
    try std.testing.expect(by_full > by_new * 1.5);
}

test "the sun, the moon among its stars and the air before them are the same five kilometres from zero" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    stage.settings().sun_tilt = 0;
    stage.settings().sun_size = 3;
    stage.settings().stars = 3;
    const Seen = struct { name: []const u8, hour: f32, moon_phase: f32 = 0.5, intensity: f32, air: bool = false };
    for ([_]Seen{
        .{ .name = "the low sun", .hour = 17.75, .intensity = 0.2 },
        // The moon stands where the sun did.
        .{ .name = "the moon", .hour = 1, .moon_phase = 7.25 / 24.0, .intensity = 4 },
        .{ .name = "the low sun in the air", .hour = 17.75, .intensity = 0.2, .air = true },
    }) |seen| {
        const sky = stage.settings();
        sky.time_of_day = seen.hour;
        sky.moon_phase = seen.moon_phase;
        sky.sky_intensity = seen.intensity;
        // So thin that the sky shows through it, and brightest before the sun.
        sky.air = seen.air;
        sky.air_density = 1e-4;
        sky.air_height_falloff = 0;
        sky.air_anisotropy = 0.9;
        sky.air_light = 0.02;
        var pictures: [2][]u8 = undefined;
        for (&pictures, [_]f32{ 0, 5120 }, 0..) |*picture, away, taken| {
            errdefer for (pictures[0..taken]) |held| allocator.free(held);
            stage.view = EntityCamera.lookingAt(math.vec3(0, 2, away), math.vec3(-1, 2, away));
            // In 1024ths, so that the camera is turned the same to the last bit.
            stage.view.forward = math.vec3(-1, 67.0 / 1024.0, 0);
            stage.view.fov_y = math.toRadians(6.0);
            stage.view.far = 60_000;
            picture.* = try stage.picture();
        }
        defer for (pictures) |picture| allocator.free(picture);
        const disc = brightness(mean(pictures[0], width / 2 - 4, height / 2 - 4, 8, 8));
        const beside = brightness(mean(pictures[0], 0, 0, 16, 8));
        const change = apart(pictures[0], pictures[1]);
        std.debug.print("{s}: the disc {d:.0}, beside it {d:.0}, {d:.3} of 255 apart\n", .{ seen.name, disc, beside, change });
        try std.testing.expect(disc > beside + 20);
        try std.testing.expect(change < 1);
    }
}

test "an evening dims without a step, in the picture and in the light on a wall" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    _ = try stage.block(.{ -5, 2, -12 }, .{ 6, 6, 1 }, "white");
    var before: ?[2]f64 = null;
    var hours: f32 = 17;
    while (hours < 19.5) : (hours += 0.02) {
        stage.settings().time_of_day = hours;
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        const now = [2]f64{ brightness(mean(pixels, 52, 50, 12, 12)), brightness(mean(pixels, 130, 5, 40, 20)) };
        if (before) |then| for (now, then) |one, other| {
            if (@abs(one - other) > 7) {
                std.debug.print("a step at {d:.2} h: wall and sky {d:.1} {d:.1}, before {d:.1} {d:.1}\n", .{ hours, now[0], now[1], then[0], then[1] });
                return error.TheLightJumped;
            }
        };
        before = now;
    }
    try std.testing.expect(before.?[1] < 60);
}

test "from space the full sky's planet has a glowing edge and black behind it" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    stage.settings().sun_tilt = 0;
    const planet = try stage.world.createNamedEntity("World");
    try stage.world.setComponent(planet, Transform, .{});
    try stage.world.setComponent(planet, components.Planet, .{ .radius = 240, .max_height = 20, .collision = false });
    stage.view = EntityCamera.lookingAt(math.vec3(0, 1400, 0.01), math.vec3(0, 0, 0));
    stage.view.up = math.vec3(0, 0, -1);
    const space = try stage.picture();
    defer allocator.free(space);
    const corner = mean(space, 0, 0, 8, 8);
    const centre = mean(space, width / 2 - 6, height / 2 - 6, 12, 12);
    std.debug.print("space: corner {d:.0} {d:.0} {d:.0}, centre {d:.0} {d:.0} {d:.0}\n", .{ corner[0], corner[1], corner[2], centre[0], centre[1], centre[2] });
    try std.testing.expect(brightness(corner) < 3);
    try std.testing.expect(centre[2] > 60);
}

test "a simple sky holds none of it, and going back gives everything back" {
    var stage = try Stage.init(.{ .sky = .atmosphere });
    defer stage.deinit();
    const before = try stage.picture();
    defer allocator.free(before);
    try std.testing.expect(stage.renderer.air == null and stage.renderer.sky_tables == null);
    stage.settings().atmosphere_model = .full;
    const during = try stage.picture();
    defer allocator.free(during);
    try reference_picture.expectNotSame(before, during);
    stage.settings().atmosphere_model = .simple;
    const after = try stage.picture();
    defer allocator.free(after);
    try std.testing.expect(!stage.renderer.air.?.air.holdsMemory());
    try reference_picture.expectSame(before, after);
}

test "a window's probe follows the sky one face a frame, a screenshot's at once" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    const probe = try stage.world.createNamedEntity("Probe");
    try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 2, 0)));
    try stage.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 32 });
    allocator.free(try stage.picture());
    try std.testing.expectEqual(@as(u32, 1), stage.renderer.probe_captures_total);
    var target = try world_renderer.ColorTarget.create(stage.device.device, width, height);
    defer target.deinit();
    stage.renderer.setAssetLoading(.background);
    // A hair of sun keeps the capture; a degree and a half takes it again.
    stage.settings().time_of_day += 0.001;
    try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 1), stage.renderer.probe_captures_total);
    stage.settings().time_of_day += 0.1;
    for (0..5) |_| try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 1), stage.renderer.probe_captures_total);
    try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 2), stage.renderer.probe_captures_total);
    stage.settings().time_of_day += 0.14;
    allocator.free(try stage.picture());
    try std.testing.expectEqual(@as(u32, 3), stage.renderer.probe_captures_total);
}

test "a sun that jumps lights nothing with the hour it left, and a day that goes by is not waited for" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    // Its underside has only the sky's light, and the mirror only the probe's.
    _ = try stage.block(.{ 0, 5, -2 }, .{ 12, 1, 6 }, "white");
    const probe = try stage.world.createNamedEntity("Probe");
    try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 2, 0)));
    try stage.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 32 });
    var target = try world_renderer.ColorTarget.create(stage.device.device, width, height);
    defer target.deinit();
    stage.renderer.setAssetLoading(.background);
    stage.settings().time_of_day = 12;
    try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);

    const builds = stage.renderer.environment_maps.builds;
    stage.settings().time_of_day = 18.5;
    try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);
    const first = try headless.readback(allocator, stage.device.instance, stage.device.device, stage.device.queue, &target);
    defer allocator.free(first);
    const alone = try stage.picture();
    defer allocator.free(alone);
    var most: u8 = 0;
    for (first, alone) |a, b| most = @max(most, @max(a, b) - @min(a, b));
    std.debug.print("sky after a jump: {d} from the picture of that hour, {d} maps built\n", .{ most, stage.renderer.environment_maps.builds - builds });
    try std.testing.expectEqual(builds + 1, stage.renderer.environment_maps.builds);
    try std.testing.expectEqual(@as(u32, 2), stage.renderer.probe_captures_total);
    try std.testing.expect(most <= 2);

    // Five minutes a frame: a worker makes the maps, and no frame waits.
    const waited = stage.renderer.environment_maps.builds;
    stage.settings().time_of_day += 5.0 / 60.0;
    try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);
    try std.testing.expect(!stage.renderer.sun_jumped);
    try std.testing.expect(stage.renderer.environment_maps.isPending());
    try std.testing.expectEqual(waited, stage.renderer.environment_maps.builds);
}

test "a sun that comes back while a probe is on its way begins the next capture anew" {
    var stage = try Stage.init(full);
    defer stage.deinit();
    const probe = try stage.world.createNamedEntity("Probe");
    try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 2, 0)));
    try stage.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 32 });
    allocator.free(try stage.picture());
    var target = try world_renderer.ColorTarget.create(stage.device.device, width, height);
    defer target.deinit();
    stage.renderer.setAssetLoading(.background);
    const noon = stage.settings().time_of_day;
    for ([_]f32{ noon + 0.1, noon + 0.1, noon + 0.1, noon, noon + 0.1 }) |hour| {
        stage.settings().time_of_day = hour;
        try stage.renderer.render(&stage.world, stage.view.camera(), &target, 0);
    }
    // One face of the new capture is taken, not a fourth of the old.
    try std.testing.expectEqual(@as(usize, 1), stage.renderer.probes.get(probe).?.next_face);
}

test "a probe takes the full sky where the camera has post effects too" {
    // A mirror in the probe's box, which shows the sky behind the camera.
    var seen: [2]f64 = undefined;
    for (&seen, [_]bool{ false, true }) |*blue, graded| {
        var stage = try Stage.init(full);
        defer stage.deinit();
        const mirror = try stage.block(.{ 0, 3, -6 }, .{ 6, 6, 0.2 }, "metal");
        try stage.world.setComponent(mirror, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.05 });
        const probe = try stage.world.createNamedEntity("Probe");
        try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 3, -4)));
        try stage.world.setComponent(probe, components.ReflectionProbe, .{ .size = math.vec3(20, 20, 20), .resolution = 32 });
        if (graded) {
            const camera = try stage.world.createNamedEntity("Camera");
            try stage.world.setComponent(camera, Transform, Transform.ident);
            try stage.world.setComponent(camera, components.CameraComponent, .{ .active = true });
            try stage.world.setComponent(camera, components.PostProcess, .{ .contrast = 1.001 });
        }
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        try std.testing.expect(stage.renderer.probes.get(probe).?.captured_key != null);
        blue.* = mean(pixels, width / 2 - 8, height / 2 - 20, 16, 16)[2];
    }
    std.debug.print("sky in a mirror: {d:.1}, and with post effects {d:.1}\n", .{ seen[0], seen[1] });
    try std.testing.expect(seen[0] > 20);
    try std.testing.expectApproxEqAbs(seen[0], seen[1], 3);
}

test "a dark sky has no bands, and two pictures are the same" {
    // Drawn straight to the screen's format, and through the post passes.
    for ([_]bool{ false, true }) |graded| {
        var stage = try Stage.init(full);
        defer stage.deinit();
        stage.settings().time_of_day = 19.2;
        if (graded) {
            const camera = try stage.world.createNamedEntity("Camera");
            try stage.world.setComponent(camera, Transform, Transform.ident);
            try stage.world.setComponent(camera, components.CameraComponent, .{ .active = true });
            try stage.world.setComponent(camera, components.PostProcess, .{ .contrast = 1.01 });
        }
        const seen = try stage.picture();
        defer allocator.free(seen);
        const again = try stage.picture();
        defer allocator.free(again);
        try reference_picture.expectSame(seen, again);
        // Along a row the sky hardly changes: a band is a row of one level, and
        // between two bands the pixels take turns.
        var turns: u32 = 0;
        for (0..50) |y| for (80..112) |x| {
            turns += @intFromBool(seen[(y * width + x) * 4 + 2] != seen[(y * width + x + 1) * 4 + 2]);
        };
        std.debug.print("sky at 19:12{s}: brightness {d:.1}, {d} of 1600 pixels take turns\n", .{ if (graded) " graded" else "", brightness(mean(seen, 0, 0, width, 50)), turns });
        try std.testing.expect(turns > 400);
    }
}
