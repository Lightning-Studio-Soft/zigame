//! A photo that a game takes of itself where light bounces (docs/RENDERING.md → "Bounced light"): it has
//! the light its window shows, and the window goes on as if there had been none.
const std = @import("std");
const api = @import("../ops/api.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const photos = @import("../ops/photo_ops.zig");
const reference_picture = @import("reference_picture.zig");
const standalone = @import("../runtime/standalone.zig");
const surface_format = @import("surface_format.zig");
const world_renderer = @import("world_renderer.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;
const Wanted = @import("../components/environment.zig").BouncedLight;

const testing = std.testing;
const allocator = testing.allocator;

/// Two rooms with an open doorway between them. The lamp hangs in the one, and the camera stands in the
/// other: all the light it sees has bounced.
const Rooms = struct {
    scene: Scene,
    graphics: standalone.Graphics,
    target: world_renderer.ColorTarget,
    lamp: api.Entity,

    const width = 160;
    const height = 90;

    fn start(self: *Rooms) !void {
        self.scene = try furnished(&self.lamp);
        errdefer self.scene.deinit();
        const session = self.scene.session;
        const device = self.scene.device;
        const plan = surface_format.choose(&.{surface_format.rgba8_unorm}, &surface_format.world_direct);
        self.graphics = .init(allocator, device.device, device.queue, plan, self.scene.root, &session.world, .{});
        errdefer self.graphics.deinit();
        self.target = try .create(device.device, width, height);
        session.photos.camera = self.graphics.photoCamera(device.instance);
    }

    fn deinit(self: *Rooms) void {
        self.scene.session.photos.camera = null;
        self.target.deinit();
        self.graphics.deinit();
        self.scene.deinit();
    }

    fn furnished(lamp: *api.Entity) !Scene {
        var scene: Scene = try .init();
        errdefer scene.deinit();
        const ops = scene.session.ops();
        // Floor, ceiling, the four sides and what stands between the rooms.
        for ([_][2][]const u8{
            .{ "[0,-0.15,0]", "[8.6,0.3,8.6]" }, .{ "[0,3.15,0]", "[8.6,0.3,8.6]" },
            .{ "[-4.15,1.5,0]", "[0.3,3,8.6]" }, .{ "[4.15,1.5,0]", "[0.3,3,8.6]" },
            .{ "[0,1.5,-4.15]", "[8.6,3,0.3]" }, .{ "[0,1.5,4.15]", "[8.6,3,0.3]" },
            .{ "[0,1.5,-1.25]", "[0.3,3,5.5]" },
        }) |wall| {
            var buffer: [256]u8 = undefined;
            _ = try scene.spawn("Wall", try std.fmt.bufPrint(&buffer, "{{\"Transform\":{{\"position\":{s},\"scale\":{s}}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"#c8c8c8\"}}}}", .{ wall[0], wall[1] }));
        }
        lamp.* = try scene.spawn("Lamp",
            \\{"Transform":{"position":[2.2,2,-1.5]},"Light":{"kind":"point","intensity":4,"range":12}}
        );
        try ops.setComponent(.{ .entity = try scene.weather(), .component = "Environment", .fields_json = "{\"bounced_light\":\"low\"}" });
        try ops.setComponent(.{ .entity = scene.session.findEntityByName("Camera").?, .component = "Transform", .fields_json = "{\"position\":[-2.4,1.6,3.2],\"rotation\":[0,0,0,1]}" });
        try ops.setPlayState(.playing);
        return scene;
    }

    fn shine(self: *Rooms, intensity: f32) !void {
        var buffer: [64]u8 = undefined;
        try self.scene.session.ops().setComponent(.{ .entity = self.lamp, .component = "Light", .fields_json = try std.fmt.bufPrint(&buffer, "{{\"intensity\":{d}}}", .{intensity}) });
    }

    /// The window's next picture but `count` - 1.
    fn show(self: *Rooms, count: usize) ![]u8 {
        for (0..count) |_| {
            try self.scene.session.ops().step(1);
            try testing.expect(standalone.drawFrame(self.scene.session, &self.graphics, self.target));
        }
        const device = self.scene.device;
        return headless.readback(allocator, device.instance, device.device, device.queue, &self.target);
    }
};

/// What the game's next photo shows. The session's, until it takes two more.
fn photo(scene: *Scene, width: u32, height: u32) ![]const u8 {
    const session = scene.session;
    session.photos.limits = .{};
    const slot = session.photos.album.next;
    try testing.expectEqual(null, photos.request(session, .{ .width = width, .height = height, .save = false }));
    photos.finishFrame(session);
    return session.photos.album.images[slot].?.pixels;
}

fn brightness(pixels: []const u8) f64 {
    var sum: u64 = 0;
    for (0..pixels.len / 4) |pixel| {
        for (pixels[pixel * 4 ..][0..3]) |value| sum += value;
    }
    return @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(pixels.len / 4 * 3));
}

test "player photo: light that bounces is the window's in it, as far as that has come" {
    var rooms: Rooms = undefined;
    try rooms.start();
    defer rooms.deinit();
    allocator.free(try rooms.show(90));
    // Now it is on its way, and not all there.
    try rooms.shine(40);
    const window = try rooms.show(3);
    defer allocator.free(window);
    const light = &rooms.graphics.renderer.bounced;
    const field = light.live.?;
    const rounds = field.probes.updates;
    const sides = field.probes.sides;
    const taken = brightness(try photo(&rooms.scene, 2 * Rooms.width, 2 * Rooms.height));
    const updates = field.probes.updates;
    const others = light.film != null or light.still != null;
    try testing.expect(light.photo == null);
    try testing.expectEqual(sides, field.probes.sides);
    const settled = try rooms.show(200);
    defer allocator.free(settled);
    const shown = brightness(window);
    const all = brightness(settled);
    std.debug.print("[photo light] window {d:.2}, photo {d:.2}, the window once all of it is there {d:.2}\n", .{ shown, taken, all });
    try testing.expect(all > shown * 1.15);
    try testing.expect(@abs(taken - shown) < 0.25 * (all - shown));
    // None of its drawings had the probes learn anything, and it needed none of its own.
    try testing.expectEqual(rounds, updates);
    try testing.expect(!others);

    // Where the camera leaps to, the window has no light yet: a photo there has its own.
    try rooms.scene.session.ops().setComponent(.{ .entity = rooms.scene.session.findEntityByName("Camera").?, .component = "Transform", .fields_json = "{\"position\":[300,1.6,3.2]}" });
    _ = try photo(&rooms.scene, 64, 64);
    try testing.expect(light.still != null and light.film == null);
}

test "player photo: where the picture quality makes less light than the scene asks for, it has the window's" {
    var rooms: Rooms = undefined;
    try rooms.start();
    defer rooms.deinit();
    const session = rooms.scene.session;
    const light = &rooms.graphics.renderer.bounced;
    allocator.free(try rooms.show(20));
    for ([_]Wanted{ .low, .high }) |asked| {
        if (asked == .high) {
            try session.ops().setRenderingSettings("{\"resolution\":{\"quality\":\"low\"}}");
            try session.ops().setComponent(.{ .entity = try rooms.scene.weather(), .component = "Environment", .fields_json = "{\"bounced_light\":\"high\"}" });
            allocator.free(try rooms.show(2));
        }
        try testing.expectEqual(.low, light.live.?.quality);
        const window = try rooms.show(1);
        defer allocator.free(window);
        const rounds = light.live.?.probes.updates;
        const taken = brightness(try photo(&rooms.scene, Rooms.width, Rooms.height));
        // The game stands still while a photo is drawn: it makes no light of its own.
        try testing.expect(light.still == null and light.film == null);
        try testing.expectApproxEqRel(brightness(window), taken, 0.1);
        // And the window's stays what it was.
        try testing.expectEqual(rounds, light.live.?.probes.updates);
        allocator.free(try rooms.show(1));
        try testing.expectEqual(light.live, light.used);
        try testing.expectEqual(.low, light.used.?.quality);
    }
}

test "player photo: where light bounces the window goes on as if there had been none" {
    var rooms: [2]Rooms = undefined;
    try rooms[0].start();
    defer rooms[0].deinit();
    try rooms[1].start();
    defer rooms[1].deinit();
    for (&rooms) |*one| {
        allocator.free(try one.show(20));
        try one.shine(12);
        allocator.free(try one.show(2));
    }
    _ = try photo(&rooms[0].scene, 3 * Rooms.width, 2 * Rooms.height);
    for (0..12) |_| {
        const after = try rooms[0].show(1);
        defer allocator.free(after);
        const without = try rooms[1].show(1);
        defer allocator.free(without);
        try reference_picture.expectExact(rooms[0].scene.device.repeats, without, after);
    }
}

test "player photo: with no window it has all the light of its moment, which is made once" {
    var lamp: api.Entity = undefined;
    var scene = try Rooms.furnished(&lamp);
    defer scene.deinit();
    const session = scene.session;
    try session.ops().step(1);
    const taken = brightness(try photo(&scene, Rooms.width, Rooms.height));
    const light = &scene.renderer.world.bounced;
    try testing.expect(light.film == null);
    // The first of the 32 drawings learned it.
    try testing.expectEqual(31, light.picture - light.still.?.learned);
    const still = try scene.renderer.renderer().renderSession(allocator, session, .game, Rooms.width, Rooms.height);
    defer allocator.free(still);
    std.debug.print("[photo light] photo {d:.2}, still {d:.2}\n", .{ taken, brightness(still) });
    try testing.expect(brightness(still) > 4);
    try testing.expectApproxEqRel(brightness(still), taken, 0.06);
}

test "player photo: the window goes on as if there had been none when the graphics card refuses a sample, or all of them" {
    defer gpu_errors.resetForTest();
    // Once, in the middle of its samples, and for good.
    for ([_][2]u32{ .{ 40, 1 }, .{ 0, std.math.maxInt(u32) } }) |refused| {
        var rooms: [2]Rooms = undefined;
        try rooms[0].start();
        defer rooms[0].deinit();
        try rooms[1].start();
        defer rooms[1].deinit();
        for (&rooms) |*one| {
            // Each of the window's pictures goes on from the one before.
            const camera = one.scene.session.findEntityByName("Camera").?;
            try one.scene.session.ops().setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json = "{\"taa\":true}" });
            allocator.free(try one.show(20));
            try one.shine(12);
            allocator.free(try one.show(2));
        }
        const session = rooms[0].scene.session;
        const taken = session.photos.album.next;
        session.photos.limits = .{};
        gpu_errors.refuseForTest(refused[0], refused[1]);
        try testing.expectEqual(null, photos.request(session, .{ .width = 96, .height = 54, .save = false }));
        photos.finishFrame(session);
        try testing.expect(gpu_errors.submitsForTest() > refused[0]);
        gpu_errors.refuseForTest(0, 0);
        try testing.expectEqual(refused[1] == 1, session.photos.album.next != taken);
        for (0..8) |number| {
            errdefer std.debug.print("\nrefused: {d} from {d} on, the window's picture {d} after it\n", .{ refused[1], refused[0], number });
            const after = try rooms[0].show(1);
            defer allocator.free(after);
            const without = try rooms[1].show(1);
            defer allocator.free(without);
            try reference_picture.expectExact(rooms[0].scene.device.repeats, without, after);
        }
    }
}
