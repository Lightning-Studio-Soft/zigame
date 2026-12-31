//! The real skin, shell and depth passes on a shared headless device.
const std = @import("std");
const headless = @import("headless.zig");
const renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Quality = @import("../components/fur.zig").Quality;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const reference = @import("reference_picture.zig");
const allocator = std.testing.allocator;
const side = 320;

fn frame(device: *headless.HeadlessDevice, painter: *renderer.WorldRenderer, world: *const World) ![]u8 {
    const camera = renderer.EntityCamera.lookingAt(math.vec3(0, 1, 2.4), math.vec3(0, 1, 0));
    return headless.renderToPixels(allocator, painter, device.instance, world, camera.camera(), side, side, 0, null);
}

test "Fur leaves the frame byte identical after a cut to nothing, disable or removal" {
    const device = try headless.sharedDevice();
    var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer painter.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, components.Transform, components.Transform.ident.translate(math.vec3(0, 1, 0)));
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    const bare = try frame(device, &painter, &world);
    defer allocator.free(bare);
    try std.testing.expectEqual(0, painter.fur_draws.items.len);
    try world.setComponent(ball, components.Fur, .{});
    const grown = try frame(device, &painter, &world);
    defer allocator.free(grown);
    try std.testing.expect(!std.mem.eql(u8, bare, grown));
    try std.testing.expectEqual(2, painter.fur_draws.items[0].fur_shadow_layers);
    const near = painter.fur_draws.items[0].instance_count;
    try std.testing.expect(near > 6 and near <= 32);
    const far_camera = renderer.EntityCamera.lookingAt(math.vec3(0, 1, 25), math.vec3(0, 1, 0));
    const away = try headless.renderToPixels(allocator, &painter, device.instance, &world, far_camera.camera(), side, side, 0, null);
    defer allocator.free(away);
    try std.testing.expect(painter.fur_draws.items[0].instance_count < near);
    for ([_]?components.Fur{ .{ .length = 0 }, .{ .enabled = false }, null }) |coat| {
        if (coat) |value| try world.setComponent(ball, components.Fur, value) else world.removeComponent(ball, components.Fur);
        const pixels = try frame(device, &painter, &world);
        defer allocator.free(pixels);
        try std.testing.expectEqual(0, painter.fur_draws.items.len);
        try std.testing.expectEqualSlices(u8, bare, pixels);
    }
}

fn writeMap(dir: std.Io.Dir, path: []const u8, value: [4]u8) !void {
    const bytes = try png.encodeRgba(allocator, 1, 1, &value);
    defer allocator.free(bytes);
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

test "Fur follows a waving skinned arm with both maps and an all-zero length map reveals the skin" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const glb = try @import("../assets/toon_fixtures.zig").humanoidGlb(allocator);
    defer allocator.free(glb);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/body.glb", .data = glb });
    const shape = "assets/shape.png";
    const dye = "assets/dye.png";
    try writeMap(tmp.dir, shape, .{ 128, 156, 128, 255 });
    try writeMap(tmp.dir, dye, .{ 120, 180, 255, 255 });
    var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer painter.deinit();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    painter.setAssetRoot(path[0..try tmp.dir.realPath(std.testing.io, &path)]);
    var world = World.init(allocator);
    defer world.deinit();
    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, components.Transform, .{});
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("assets/body.glb");
    try world.setComponent(body, components.MeshRenderer, mesh);
    var animator: components.Animator = .{};
    animator.setClip("Wave");
    try world.setComponent(body, components.Animator, animator);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, components.Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -0.8, -0.6))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true });
    var coat = components.Fur{ .layers = 16, .quality = .full, .shape_map_len = shape.len, .color_map_len = dye.len };
    @memcpy(coat.part[0..4], "Body");
    coat.part_len = 4;
    @memcpy(coat.shape_map[0..shape.len], shape);
    @memcpy(coat.color_map[0..dye.len], dye);
    try world.setComponent(body, components.Fur, coat);
    const rest = try frame(device, &painter, &world);
    defer allocator.free(rest);
    animator.time = 0.5;
    try world.setComponent(body, components.Animator, animator);
    const wave = try frame(device, &painter, &world);
    defer allocator.free(wave);
    try std.testing.expect(!std.mem.eql(u8, rest, wave));
    try std.testing.expectEqual(1, painter.fur_draws.items.len);
    try std.testing.expect(painter.fur_draws.items[0].skin_vertex_buffer != null);
    // The native frame must repeat on one device. Between devices a
    // rounding difference at a strand boundary can pick a different hair.
    // Measure coverage in linear light as in the render scale tests.
    const again = try frame(device, &painter, &world);
    defer allocator.free(again);
    try reference.expectExact(device.repeats, wave, again);
    const camera = renderer.EntityCamera.lookingAt(math.vec3(0, 1, 2.4), math.vec3(0, 1, 0));
    {
        const grid = 8;
        const samples = try headless.renderToPixels(allocator, &painter, device.instance, &world, camera.camera(), side * grid, side * grid, 0, null);
        defer allocator.free(samples);
        const coat_picture = try @import("picture_error.zig").resolve(samples, side, side, grid);
        defer allocator.free(coat_picture);
        try reference.expect(.render, "fur_wave", .{ .pixels = coat_picture, .width = side, .height = side });
    }
    // A film retains the last joint pose. Exercise the depth-matched
    // velocity pipeline as well as the single-shot colour pipeline.
    try std.testing.expectEqual(6, painter.fur_draws.items[0].fur_shadow_layers);
    coat.quality = .low;
    try world.setComponent(body, components.Fur, coat);
    painter.film = true;
    for (0..3) |tick| {
        const time = @as(f32, @floatFromInt(tick)) / 60;
        world.getComponentMut(body, components.Animator).?.time = 0.5 + time;
        const film = try headless.renderToPixelsWithSettings(allocator, &painter, device.instance, &world, camera.camera(), side, side, time, null, .{ .resolution = .{} });
        allocator.free(film);
    }
    try std.testing.expect(painter.velocity.?.drew);
    try std.testing.expectEqual(1, painter.fur_draws.items[0].fur_shadow_layers);
    painter.film = false;
    world.getComponentMut(body, components.Animator).?.time = 0.5;
    try writeMap(tmp.dir, shape, .{ 128, 128, 128, 0 });
    painter.invalidateAsset(shape);
    const cropped = try frame(device, &painter, &world);
    defer allocator.free(cropped);
    try std.testing.expect(!std.mem.eql(u8, wave, cropped));
    world.removeComponent(body, components.Fur);
    const bare = try frame(device, &painter, &world);
    defer allocator.free(bare);
    try std.testing.expectEqualSlices(u8, bare, cropped);
    @memcpy(coat.part[0..4], "Oops");
    try world.setComponent(body, components.Fur, coat);
    const unknown = try frame(device, &painter, &world);
    defer allocator.free(unknown);
    try std.testing.expectEqual(0, painter.fur_draws.items.len);
    try std.testing.expect(painter.warned_unknown_fur_part);
    try std.testing.expectEqualSlices(u8, bare, unknown);
    coat.part_len = 0;
    try world.setComponent(body, components.Fur, coat);
    const whole = try frame(device, &painter, &world);
    defer allocator.free(whole);
    try std.testing.expectEqual(2, painter.fur_draws.items.len);
}

test "Fur stands in the shadow of what hangs over it, under a hard sun and a soft one" {
    // A lit surface asks for the sun before its lights do. One that forgets
    // is lit all over, and the coat of an animal has no dark side.
    const device = try headless.sharedDevice();
    for ([_]f32{ 0, 2 }) |softness| for ([_]bool{ true, false }) |meets| {
        var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer painter.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        world.shadows_meet_casters = meets;
        const ball = try world.createEntity();
        try world.setComponent(ball, components.Transform, components.Transform.ident.translate(math.vec3(0, 1, 0)));
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("sphere");
        try world.setComponent(ball, components.MeshRenderer, mesh);
        try world.setComponent(ball, components.Fur, .{ .length = 0.05, .gravity = 0 });
        const sun = try world.createEntity();
        try world.setComponent(sun, components.Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0, -0.8, -0.6))) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true, .shadow_softness = softness });
        const roof = try world.createEntity();
        mesh.setMesh("cube");
        try world.setComponent(roof, components.MeshRenderer, mesh);
        try world.setComponent(roof, components.Transform, .{ .position = math.vec3(0, 2.6, 1.2), .scale = math.vec3(4, 0.1, 4) });
        var light: [2]u64 = .{ 0, 0 };
        for (&light, [_]bool{ true, false }) |*sum, casts| {
            world.getComponentMut(roof, components.MeshRenderer).?.cast_shadows = casts;
            const pixels = try frame(device, &painter, &world);
            defer allocator.free(pixels);
            for (side * 2 / 5..side * 3 / 5) |y| for (side * 2 / 5..side * 3 / 5) |x| {
                sum.* += pixels[4 * (y * side + x)];
            };
        }
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur in the shade, softness {d}, meets {}: {d} of {d}\n", .{ softness, meets, light[0], light[1] });
        try std.testing.expect(light[0] * 4 < light[1] * 3);
    };
}

test "Fur that is turned from the sun has none of it, and the light ends without an edge" {
    // The underside of a jaw was as bright as its sunny side, up to 33 degrees past the line where the skin turns away, and there it broke off.
    const device = try headless.sharedDevice();
    const eye = math.vec3(0, 1, 2.4);
    const middle = math.vec3(0, 1, 0);
    const radius = 0.5;
    var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer painter.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const ball = try world.createEntity();
    try world.setComponent(ball, components.Transform, .{ .position = middle });
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    const sun = try world.createEntity();
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true });
    // From the side and low, from the front and high as over a jaw, and half behind the ball.
    const suns = [_]math.Vec{ math.vec3(0.97, 0.17, 0.17), math.vec3(0.45, 0.77, 0.45), math.vec3(0.71, 0.57, -0.41) };
    var good = true;
    // What the sun adds where it falls straight on the coat. The one behind the ball lights none of what is seen that well.
    var full: f32 = 0;
    for ([_]f32{ 0.01, 0.07 }) |length| for (suns, 0..) |toward, which| {
        const to_sun = math.normalize3(toward);
        try world.setComponent(ball, components.Fur, .{ .length = length, .gravity = 0 });
        try world.setComponent(sun, components.Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(-to_sun) });
        var pictures: [2][]u8 = undefined;
        for (&pictures, [_]f32{ 2.5, 0 }) |*picture, intensity| {
            world.getComponentMut(sun, components.LightComponent).?.intensity = intensity;
            picture.* = try frame(device, &painter, &world);
        }
        defer for (pictures) |picture| allocator.free(picture);
        // How much the sun adds, by how far the skin faces it: the sine, in steps of a twentieth.
        var sums: [40]f32 = @splat(0);
        var seen: [40]f32 = @splat(0);
        for (0..side) |y| for (0..side) |x| {
            const wide = 2.0 * @tan(math.toRadians(27.5)) / @as(f32, side);
            const way = math.normalize3(math.vec3((@as(f32, @floatFromInt(x)) + 0.5 - side / 2) * wide, (side / 2 - @as(f32, @floatFromInt(y)) - 0.5) * wide, -1));
            const from = eye - middle;
            const half = math.dot3(from, way)[0];
            const under = half * half - math.dot3(from, from)[0] + radius * radius;
            // Near the edge of the ball a pixel sees the hair of skin that lies behind it.
            if (under < 0.15 * radius * radius) continue;
            const normal = (from + way * @as(math.Vec, @splat(-half - @sqrt(under)))) * @as(math.Vec, @splat(1.0 / radius));
            const bin: usize = @intFromFloat(std.math.clamp((math.dot3(normal, to_sun)[0] + 1) * 20, 0, 39));
            const at = 4 * (y * side + x);
            sums[bin] += @as(f32, @floatFromInt(pictures[0][at])) - @as(f32, @floatFromInt(pictures[1][at]));
            seen[bin] += 1;
        };
        if (which == 0) {
            full = 0;
            for (sums[30..], seen[30..]) |sum, count| {
                if (count >= 40) full = @max(full, sum / count);
            }
            try std.testing.expect(full > 60);
        }
        // So far round the body the light comes to hair that long (`turned` in `fur_light.wgsl`), further where one looks against it. Hair that is turned
        // 24 degrees away takes none (`strand_light`).
        const against = std.math.clamp(-to_sun[2], 0, 1);
        const round = @min(3.5 * @sqrt(length) * (1 + 0.5 * against), 0.4);
        var away: f32 = 0;
        var fall: f32 = 0;
        var last: ?f32 = null;
        var edge: f32 = 0;
        for (sums, seen, 0..) |sum, count, bin| {
            if (count < 40) {
                last = null;
                continue;
            }
            const share = sum / count / full;
            const faces = (@as(f32, @floatFromInt(bin)) + 1) / 20 - 1;
            if (faces < -round) away = @max(away, share);
            if (bin == 19) edge = share;
            if (last) |before| fall = @max(fall, share - before);
            last = share;
            if (@import("render_test_support.zig").printMode()) std.debug.print(" {d:.2}:{d:.2}", .{ faces, share });
        }
        if (@import("render_test_support.zig").printMode()) std.debug.print("\nFur {d} m, sun {d}: turned away {d:.2}, steepest fall in a twentieth {d:.2}, at the edge {d:.2}\n", .{ length, which, away, fall, edge });
        // Long hair at the edge stands in the light: that is the bright rim against the sun.
        const least: f32 = if (length > 0.05) 0.4 else 0;
        // Short hair there is on its way into the dark.
        const most: f32 = if (length > 0.05) 1 else 0.5;
        if (!(away <= 0.07 and fall <= 0.25 and edge >= least and edge <= most)) {
            std.debug.print("hair of {d} m under sun {d}: {d:.2} of the light where the skin is turned well away, it falls by {d:.2} in a twentieth, and at the edge {d:.2} is left\n", .{ length, which, away, fall, edge });
            good = false;
        }
    };
    try std.testing.expect(good);
}

test "Fur pictures are independent for two wearers even at identical paths" {
    const device = try headless.sharedDevice();
    var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer painter.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("sphere");
    for ([_]f32{ -0.52, 0.52 }) |x| {
        const id = try world.createEntity();
        try world.setComponent(id, components.Transform, components.Transform.ident.translate(math.vec3(x, 1, 0)));
        try world.setComponent(id, components.MeshRenderer, mesh);
        try world.setComponent(id, components.Fur, .{});
    }
    const pixels = try frame(device, &painter, &world);
    defer allocator.free(pixels);
    try std.testing.expectEqual(2, painter.fur_cache.coats.count());
    var coats = painter.fur_cache.coats.valueIterator();
    const first = coats.next().?.maps.?;
    const second = coats.next().?.maps.?;
    try std.testing.expect(first.shape.texture != second.shape.texture);
    try std.testing.expect(first.color.texture != second.color.texture);
    try std.testing.expect(first.state.texture != second.state.texture);
    try std.testing.expectEqual(1, painter.fur_cache.edges.count());
}

test "Fur stroke reaches an existing renderer, another renderer and undo" {
    const device = try headless.sharedDevice();
    var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer painter.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var library = @import("../animation/library.zig").Library.init(allocator);
    defer library.deinit();
    const surface = @import("../fur/surface.zig");
    const stroke = @import("../fur/stroke.zig");
    var cache: surface.Cache = .{};
    defer cache.deinit(allocator);
    const id = try world.createEntity();
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try world.setComponent(id, components.Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(id, components.MeshRenderer, mesh);
    try world.setComponent(id, components.Fur, .{});
    const original = try frame(device, &painter, &world);
    defer allocator.free(original);
    const animal = try cache.get(allocator, &world, &library, id, 0);
    const hit = animal.raycast(surface.Ray.init(math.vec3(0, 1, 2.4), math.vec3_forward), 4) orelse return error.NoContact;
    const result = try stroke.apply(&world, id, animal, hit, .{ .tool = .dye, .color = math.vec3(1, 0, 0), .radius = 0.2 });
    try std.testing.expect(result.changed > 0);
    const dyed = try frame(device, &painter, &world);
    defer allocator.free(dyed);
    try std.testing.expect(!std.mem.eql(u8, original, dyed));
    const texture = painter.fur_cache.coats.get(id).?.maps.?.color.texture;
    _ = try stroke.apply(&world, id, animal, hit, .{ .tool = .dye, .color = math.vec3(0, 1, 0), .radius = 0.09 });
    const green = try frame(device, &painter, &world);
    defer allocator.free(green);
    try std.testing.expect(!std.mem.eql(u8, green, dyed));
    try std.testing.expect(texture == painter.fur_cache.coats.get(id).?.maps.?.color.texture);
    var other = renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer other.deinit();
    const replayed = try frame(device, &other, &world);
    defer allocator.free(replayed);
    try reference.expectExact(device.repeats, green, replayed);
    world.fur_edits.remove(allocator, id);
    const restored = try frame(device, &painter, &world);
    defer allocator.free(restored);
    try reference.expectExact(device.repeats, original, restored);
}

const CoatFilm = struct {
    world: World,
    painter: renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    ball: u32,
    tick: usize = 0,
    taa: bool = false,
    reach: f32 = 1, // metres from the middle of the picture to its edge

    fn init() !CoatFilm {
        const device = try headless.sharedDevice();
        var world = World.init(allocator);
        errdefer world.deinit();
        const wall = try world.createEntity();
        try world.setComponent(wall, components.Transform, .{ .position = math.vec3(0, 0, -2), .scale = math.vec3(6, 6, 0.1) });
        var mesh: components.MeshRenderer = .{ .cast_shadows = false };
        mesh.setMesh("cube");
        mesh.setMaterial("#eeeeee");
        try world.setComponent(wall, components.MeshRenderer, mesh);
        try world.setComponent(wall, components.MaterialComponent, .{ .unlit = true });
        const ball = try world.createEntity();
        mesh.setMesh("sphere");
        mesh.setMaterial("#101010");
        try world.setComponent(ball, components.MeshRenderer, mesh);
        try world.setComponent(ball, components.Transform, .{});
        const dark = math.vec3(0.04, 0.04, 0.04);
        try world.setComponent(ball, components.Fur, .{ .length = 0.12, .layers = 24, .quality = .full, .gravity = 0, .root_tint = dark, .tip_tint = dark });
        var painter = renderer.WorldRenderer.init(allocator, device.device, device.queue);
        painter.film = true;
        return .{ .world = world, .painter = painter, .device = device, .ball = ball };
    }

    fn deinit(self: *CoatFilm) void {
        self.painter.deinit();
        self.world.deinit();
    }

    // Orthographic, 160 pixels per metre. Translate the ball by whole
    // pixels so that a pixel of the coat lines up exactly across the film.
    fn draw(self: *CoatFilm, offset: i32) ![]u8 {
        return self.drawAt(@floatFromInt(offset));
    }

    fn drawAt(self: *CoatFilm, offset: f32) ![]u8 {
        var camera = renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3_zero);
        camera.mode = .orthographic;
        camera.ortho_size = self.reach;
        const shift = offset / 160;
        self.world.getComponentMut(self.ball, components.Transform).?.position = math.vec3(2 * shift, -shift, 0);
        self.tick += 1;
        const time = @as(f32, @floatFromInt(self.tick)) / 60;
        return headless.renderToPixelsWithSettings(allocator, &self.painter, self.device.instance, &self.world, camera.camera(), side, side, time, null, .{ .resolution = .{ .scale = 1, .upscaler = if (self.taa) .spatial else .temporal } });
    }
};

test "Fur clipped to a few millimetres lies in strokes along its comb" {
    // Evenly long and evenly coloured, clipped fur looks like felt. Three
    // pixels aside is another stroke, three pixels along the comb is not.
    for ([_]f32{ 0.003, 0.006 }) |length| {
        var film = try CoatFilm.init();
        defer film.deinit();
        const sun = try film.world.createEntity();
        try film.world.setComponent(sun, components.Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.8, -0.3, -0.5))) });
        try film.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
        film.world.getComponentMut(film.ball, components.Transform).?.scale = math.vec3(0.3, 0.3, 0.3);
        const grey = math.vec3(0.3, 0.3, 0.3);
        try film.world.setComponent(film.ball, components.Fur, .{ .length = length, .layers = 24, .quality = .full, .root_tint = grey, .tip_tint = grey });
        film.reach = 0.04;
        for (0..39) |_| allocator.free(try film.draw(0));
        const pixels = try film.draw(0);
        defer allocator.free(pixels);
        var aside: f32 = 0;
        var along: f32 = 0;
        var light: f32 = 0;
        for (side / 4..side * 3 / 4) |y| for (side / 4..side * 3 / 4) |x| {
            const here: f32 = @floatFromInt(pixels[4 * (y * side + x)]);
            light += here;
            aside += @abs(here - @as(f32, @floatFromInt(pixels[4 * (y * side + x + 3)])));
            along += @abs(here - @as(f32, @floatFromInt(pixels[4 * ((y + 3) * side + x)])));
        };
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur {d} mm: {d:.3} of the light aside, {d:.3} along the comb\n", .{ length * 1000, aside / light, along / light });
        try std.testing.expect(aside > 0.03 * light);
        try std.testing.expect(aside > 1.3 * along);
    }
}

test "Fur light is a number where a hair points halfway between lamp and eye, and where the lamp is behind the hair" {
    // Rounding makes a unit vector a little longer than one. The power of what that leaves under zero
    // is no number, and one such pixel is a black block once bloom has spread it.
    const compute = @import("compute.zig");
    const device = try headless.sharedDevice();
    const source = @embedFile("../shaders/fur_strand.wgsl") ++
        \\
        \\@group(0) @binding(0) var<storage, read_write> lights: array<vec4<f32>>;
        \\@compute @workgroup_size(1)
        \\fn read(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    let far = f32(id.x);
        \\    let along = vec3<f32>(0.0, 0.0, 1.0 + 1e-6 * far);
        \\    let v = vec3<f32>(0.0, 0.0, 1.0);
        \\    let l = select(v, -v, id.y == 1u);
        \\    var hair: Strand;
        \\    hair.deep = 1.0;
        \\    lights[id.y * 16u + id.x] = vec4<f32>(strand_light(hair, vec3<f32>(0.5), vec3<f32>(0.0, 1.0, 0.0), along, v, l, 1.0, 1.0), 1.0);
        \\}
    ;
    var pipeline = compute.ComputePipeline.init(device.device, "fur_light", source, "read", &.{compute.storageBufferEntry(0, false)});
    defer pipeline.deinit();
    const Lights = [32][4]f32;
    const lights = compute.createStorageBuffer(device.device, "fur_lights", @sizeOf(Lights));
    defer @import("wgpu").wgpuBufferRelease(lights);
    const back = compute.createReadbackBuffer(device.device, "fur_lights_back", @sizeOf(Lights));
    defer @import("wgpu").wgpuBufferRelease(back);
    const group = pipeline.createBindGroup(&.{compute.bufferBindGroupEntry(0, lights, @sizeOf(Lights))});
    defer @import("wgpu").wgpuBindGroupRelease(group);
    compute.ComputePass.dispatchAndCopy(device.device, device.queue, &pipeline, group, 16, 2, 1, lights, back, @sizeOf(Lights));
    const mapped = compute.mapBufferSync(device.instance, back, @sizeOf(Lights)) orelse return error.MapFailed;
    defer @import("wgpu").wgpuBufferUnmap(back);
    var seen: Lights = undefined;
    @memcpy(std.mem.asBytes(&seen), mapped[0..@sizeOf(Lights)]);
    for (seen) |light| {
        try std.testing.expectEqual(1, light[3]);
        for (light[0..3]) |channel| try std.testing.expect(std.math.isFinite(channel) and channel >= 0);
    }
}

test "Fur cut short in a long coat hides the skin and shows no bands, dry and soaked" {
    // Beside a cut one triangle carries both the short and the long hair. Layers spread up to the long tips left a bare line in the
    // short hair. Soaked, hair shorter than a lock is broad ran together sideways, in bands like the grain of wood, and long locks
    // parted down to the skin.
    var film = try CoatFilm.init();
    defer film.deinit();
    const sun = try film.world.createEntity();
    try film.world.setComponent(sun, components.Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -0.5, -0.8))) });
    try film.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.6 });
    film.world.getComponentMut(film.ball, components.MeshRenderer).?.setMaterial("#ff00ff");
    try film.world.setComponent(film.ball, components.MaterialComponent, .{ .unlit = true });
    try film.world.setComponent(film.ball, components.Fur, .{ .length = 0.09, .quality = .high, .clump = 0.7, .gravity = 0.5, .root_tint = math.vec3(0.18, 0.13, 0.09), .tip_tint = math.vec3(0.75, 0.62, 0.48) });
    var library = @import("../animation/library.zig").Library.init(allocator);
    defer library.deinit();
    var cache: @import("../fur/surface.zig").Cache = .{};
    defer cache.deinit(allocator);
    const surface = @import("../fur/surface.zig");
    const stroke = @import("../fur/stroke.zig");
    const lengths = [_]f32{ 0.006, 0.014, 0.030 };
    for (lengths, 0..) |length, i| for (0..12) |_| {
        const animal = try cache.get(allocator, &film.world, &library, film.ball, 0);
        const x = (@as(f32, @floatFromInt(i)) - 1) * 0.22;
        const hit = animal.raycast(surface.Ray.init(math.vec3(x, 0, 2), math.vec3(0, 0, -1)), 4) orelse return error.NoContact;
        _ = try stroke.apply(&film.world, film.ball, animal, hit, .{ .tool = .cut, .radius = 0.085, .guard = length });
    };
    var skin: [2]usize = .{ 0, 0 };
    var grain: [2]f32 = .{ 0, 0 };
    for (0..2) |wet| {
        if (wet == 1) for (0..6) |_| for (0..9) |across| for (0..7) |down| {
            const animal = try cache.get(allocator, &film.world, &library, film.ball, 0);
            const at = math.vec3((@as(f32, @floatFromInt(across)) - 4) * 0.09, (@as(f32, @floatFromInt(down)) - 3) * 0.09, 2);
            const hit = animal.raycast(surface.Ray.init(at, math.vec3(0, 0, -1)), 4) orelse continue;
            _ = try stroke.apply(&film.world, film.ball, animal, hit, .{ .tool = .wet, .radius = 0.12 });
        };
        film.reach = 0.32;
        for (0..39) |_| allocator.free(try film.draw(0));
        const wide = try film.draw(0);
        defer allocator.free(wide);
        for (0..side * side) |i| {
            const pixel = wide[4 * i ..][0..3];
            if (@as(i32, @min(pixel[0], pixel[2])) > @as(i32, pixel[1]) + 40) skin[wet] += 1;
        }
        film.reach = 0.07;
        for (0..39) |_| allocator.free(try film.draw(0));
        const near = try film.draw(0);
        defer allocator.free(near);
        var aside: f32 = 0;
        var along: f32 = 0;
        for (side / 8..side * 7 / 8) |y| for (side / 8..side * 7 / 8) |x| {
            const here: f32 = @floatFromInt(near[4 * (y * side + x)]);
            aside += @abs(here - @as(f32, @floatFromInt(near[4 * (y * side + x + 6)])));
            along += @abs(here - @as(f32, @floatFromInt(near[4 * ((y + 6) * side + x)])));
        };
        grain[wet] = aside / along;
    }
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur cut short: {d} pixels of skin dry and {d} soaked; {d:.2} and {d:.2} times as uneven aside as along\n", .{ skin[0], skin[1], grain[0], grain[1] });
    for (skin, grain) |bare, uneven| {
        try std.testing.expect(bare < 5);
        try std.testing.expect(uneven < 1.2);
    }
}

test "Fur cut to nothing beside long hair flings no layer away, dry or soaked" {
    // Where a layer begins under the skin its place was divided by the length of the hair, and where that is exactly nothing the layer lay far
    // along the comb: dark needles from there to the next hair.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const shape = "assets/patches.png";
    const state = "assets/wet.png";
    try tmp.dir.createDirPath(std.testing.io, "assets");
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    var pixels: [64 * 64][4]u8 = undefined;
    var beyond: [2]usize = .{ 0, 0 };
    var within: [2]usize = .{ 0, 0 };
    for (0..2) |wet| {
        // Bare at the lower and the upper edge, as the maps repeat; long hair in the lower half, shorter in the upper one, and all combed down.
        // So the lower corners are bare beside hair of another length than the upper ones.
        for (&pixels, 0..) |*pixel, i| pixel.* = .{ 128, 128, 235, if (i / 64 < 4 or i / 64 >= 60) 0 else if (i / 64 < 32) 255 else 102 };
        for ([_][]const u8{ shape, state }) |name| {
            const file = try png.encodeRgba(allocator, 64, 64, std.mem.sliceAsBytes(&pixels));
            defer allocator.free(file);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = file });
            for (&pixels) |*pixel| pixel.* = .{ if (wet == 1) 255 else 0, 0, 0, 255 };
        }
        var film = try CoatFilm.init();
        defer film.deinit();
        film.painter.setAssetRoot(root[0..length]);
        // A square metre that faces the camera, with a corner of the mesh at each of its own.
        film.world.getComponentMut(film.ball, components.MeshRenderer).?.setMesh("plane");
        const square = film.world.getComponentMut(film.ball, components.Transform).?;
        square.rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), std.math.pi / 2.0);
        square.scale = math.splat(0.1);
        const coat = film.world.getComponentMut(film.ball, components.Fur).?;
        // At `full` no layer begins under the skin.
        coat.quality = .high;
        @memcpy(coat.shape_map[0..shape.len], shape);
        coat.shape_map_len = shape.len;
        @memcpy(coat.state_map[0..state.len], state);
        coat.state_map_len = state.len;
        for (0..8) |_| {
            const picture = try film.draw(0);
            defer allocator.free(picture);
            // The square ends 80 pixels below the middle.
            for (0..side * side) |i| {
                if (picture[4 * i] > 235) continue;
                if (i / side > side / 2 + 90) beyond[wet] += 1 else within[wet] += 1;
            }
        }
    }
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur beside bare skin: {d} dark pixels below the skin dry and {d} soaked, {d} and {d} within\n", .{ beyond[0], beyond[1], within[0], within[1] });
    for (beyond, within) |out, in| {
        try std.testing.expect(in > 8 * 25_000);
        try std.testing.expectEqual(0, out);
    }
}

test "Fur loses its fluff on the side that is wet" {
    var film = try CoatFilm.init();
    defer film.deinit();
    var library = @import("../animation/library.zig").Library.init(allocator);
    defer library.deinit();
    const surface = @import("../fur/surface.zig");
    const stroke = @import("../fur/stroke.zig");
    var cache: surface.Cache = .{};
    defer cache.deinit(allocator);
    for (0..3) |_| {
        const animal = try cache.get(allocator, &film.world, &library, film.ball, 0);
        const hit = animal.raycast(surface.Ray.init(math.vec3(2, 0, 0), math.vec3(-1, 0, 0)), 4) orelse return error.NoContact;
        _ = try stroke.apply(&film.world, film.ball, animal, hit, .{ .tool = .wet, .radius = 0.4 });
    }
    for (0..19) |_| allocator.free(try film.draw(0));
    const pixels = try film.draw(0);
    defer allocator.free(pixels);
    var dark: [2]f32 = .{ 0, 0 };
    for (side / 2 - 10..side / 2 + 10) |y| for (0..side) |x| {
        if (pixels[4 * (y * side + x)] < 120) dark[x / (side / 2)] += 1.0 / 20.0;
    };
    // The bare ball reaches 80 pixels from its middle. Dry the coat adds 9, wet 1.
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur reaches {d:.1} pixels dry, {d:.1} wet\n", .{ dark[0], dark[1] });
    try std.testing.expect(dark[0] > 85 and dark[1] >= 80);
    try std.testing.expect(dark[1] - 80 < 0.4 * (dark[0] - 80));
}

test "Fur that is soaked goes dark, keeps its colour and shines along its locks" {
    // Water that only darkened the coat looked like dry feathers, and dark fur went black. What lies three pixels aside is another lock or the gap beside it.
    var film = try CoatFilm.init();
    defer film.deinit();
    const sun = try film.world.createEntity();
    try film.world.setComponent(sun, components.Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -0.5, -0.8))) });
    try film.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 4 });
    film.world.getComponentMut(film.ball, components.Transform).?.scale = math.vec3(0.3, 0.3, 0.3);
    const blue = math.vec3(0.10, 0.12, 0.20);
    try film.world.setComponent(film.ball, components.Fur, .{ .length = 0.05, .layers = 48, .quality = .full, .clump = 0.7, .gravity = 0.5, .root_tint = blue, .tip_tint = blue });
    film.reach = 0.12;
    var library = @import("../animation/library.zig").Library.init(allocator);
    defer library.deinit();
    var cache: @import("../fur/surface.zig").Cache = .{};
    defer cache.deinit(allocator);
    var light: [2]f32 = .{ 0, 0 };
    var aside: [2]f32 = .{ 0, 0 };
    var along: [2]f32 = .{ 0, 0 };
    var colour: [2]f32 = .{ 0, 0 };
    for (0..2) |wet| {
        if (wet == 1) for (0..12) |_| {
            const animal = try cache.get(allocator, &film.world, &library, film.ball, 0);
            const hit = animal.raycast(@import("../fur/surface.zig").Ray.init(math.vec3(0, 0, 2), math.vec3(0, 0, -1)), 4) orelse return error.NoContact;
            _ = try @import("../fur/stroke.zig").apply(&film.world, film.ball, animal, hit, .{ .tool = .wet, .radius = 0.3 });
        };
        for (0..39) |_| allocator.free(try film.draw(0));
        const pixels = try film.draw(0);
        defer allocator.free(pixels);
        for (side / 3..side * 2 / 3) |y| for (side / 3..side * 2 / 3) |x| {
            const here: f32 = @floatFromInt(pixels[4 * (y * side + x)]);
            light[wet] += here;
            aside[wet] += @abs(here - @as(f32, @floatFromInt(pixels[4 * (y * side + x + 3)])));
            along[wet] += @abs(here - @as(f32, @floatFromInt(pixels[4 * ((y + 3) * side + x)])));
            colour[wet] += @floatFromInt(pixels[4 * (y * side + x) + 2]);
        };
        colour[wet] /= light[wet];
        aside[wet] /= light[wet];
        along[wet] /= light[wet];
        light[wet] /= (side / 3) * (side / 3);
    }
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur is {d:.1} bright dry and {d:.1} wet, its blue {d:.2} and {d:.2} of its red; aside {d:.3} and {d:.3}, along {d:.3} wet\n", .{ light[0], light[1], colour[0], colour[1], aside[0], aside[1], along[1] });
    try std.testing.expect(light[1] < 0.7 * light[0] and light[1] > 0.2 * light[0]);
    try std.testing.expect(colour[1] > colour[0]);
    try std.testing.expect(aside[1] > 2 * aside[0] and aside[1] > 1.3 * along[1]);
}

test "Fur temporal edge follows a moving ball across a light wall for 30 frames" {
    // What is still on the wrong side of the outline is less than one pixel
    // in ten frames, also in the fewer layers a game draws.
    for ([_]Quality{ .full, .medium }) |quality| try std.testing.expect(try movingEdge(false, quality) <= 2);
}

test "Fur TAA follows a moving ball across a light wall for 30 frames" {
    _ = try movingEdge(true, .full);
}

/// How many of the pixels of 30 frames show the wall inside the coat or the coat outside it.
fn movingEdge(taa: bool, quality: Quality) !usize {
    var film = try CoatFilm.init();
    defer film.deinit();
    film.world.getComponentMut(film.ball, components.Fur).?.quality = quality;
    if (taa) {
        const camera = try film.world.createEntity();
        try film.world.setComponent(camera, components.CameraComponent, .{ .active = true });
        try film.world.setComponent(camera, components.PostProcess, .{ .taa = true, .fxaa = false });
        film.taa = true;
    }
    const frames = 30;
    const width = 208;
    const track = try allocator.alloc([frames]u8, width * width);
    defer allocator.free(track);
    for (0..6) |tick| allocator.free(try film.draw(@as(i32, @intCast(tick)) - 21));
    for (0..frames) |tick| {
        const pixels = try film.draw(@as(i32, @intCast(tick)) - 15);
        defer allocator.free(pixels);
        const left = (side - width) / 2 + 2 * tick - 30;
        const top = (side - width) / 2 + tick - 15;
        for (track, 0..) |*samples, index| {
            samples[tick] = pixels[4 * ((top + index / width) * side + left + index % width)];
        }
    }
    // Define the outline by the aligned time average. A sample of the
    // opposite surface well inside either region is a speck.
    var inside: usize = 0;
    var outside: usize = 0;
    var solid: usize = 0;
    for (track) |samples| {
        var total: usize = 0;
        for (samples) |sample| total += sample;
        solid += @intFromBool(total < frames * 80);
        for (samples) |sample| {
            inside += @intFromBool(total < frames * 110 and sample > 195);
            outside += @intFromBool(total > frames * 195 and sample < 110);
        }
    }
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur {s} {t} 30 frames: {d} solid, {d} wall inside, {d} fur outside\n", .{ if (taa) "TAA" else "temporal", quality, solid, inside, outside });
    // A bare sphere only fills about 20,100 pixels.
    try std.testing.expect(solid > 21000 and solid < 32000);
    try std.testing.expect(inside < 25);
    try std.testing.expect(outside < 20);
    return inside + outside;
}

test "Fur temporal comes to rest on an animal that holds still or only breathes" {
    // Every frame draws the hairs by chance. What is left of the chance is
    // how far a pixel jumps between two frames that show the same place.
    for ([_]struct { what: []const u8, step: f32, most: f32, far: f32 }{
        .{ .what = "still", .step = 0, .most = 1.6, .far = 4.5 },
        .{ .what = "breathing", .step = 0.125, .most = 4.5, .far = 14 },
    }) |case| {
        var film = try CoatFilm.init();
        defer film.deinit();
        // At 0.125 the ball moves a quarter of a pixel across and an eighth down.
        const apart: usize = if (case.step == 0) 1 else 8;
        for (0..48) |tick| allocator.free(try film.drawAt(case.step * @as(f32, @floatFromInt(tick))));
        const start: i32 = @intFromFloat(case.step * 48);
        var before = try film.draw(start);
        defer allocator.free(before);
        const wall = before[0];
        var jumped: f64 = 0;
        var far: usize = 0;
        var fur: usize = 0;
        for (1..4 * apart + 1) |tick| {
            const pixels = try film.drawAt(@as(f32, @floatFromInt(start)) + case.step * @as(f32, @floatFromInt(tick)));
            if (tick % apart != 0) {
                allocator.free(pixels);
                continue;
            }
            defer {
                allocator.free(before);
                before = pixels;
            }
            const down: usize = if (case.step == 0) 0 else 1;
            for (0..side - 1) |y| for (0..side - 2) |x| {
                const old = before[4 * (y * side + x)];
                const new = pixels[4 * ((y + down) * side + x + 2 * down)];
                if (old == wall and new == wall) continue;
                const jump = @abs(@as(i32, old) - new);
                jumped += @floatFromInt(jump);
                far += @intFromBool(jump > 8);
                fur += 1;
            };
        }
        const mean = jumped / @as(f64, @floatFromInt(fur));
        const share = 100 * @as(f64, @floatFromInt(far)) / @as(f64, @floatFromInt(fur));
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur temporal {s}: {d:.2} mean jump, {d:.2} % over 8, of {d} pixels\n", .{ case.what, mean, share, fur });
        try std.testing.expect(fur > 4 * 20000);
        try std.testing.expect(mean < case.most);
        try std.testing.expect(share < case.far);
    }
}

test "Fur temporal keeps its own past when a tuft of other fur falls past it" {
    // Both are fur. The coat took the pale tuft for its own past: a pale trail stayed where it had been, and where only a part of
    // that was pale the rest was put right by it as well, down to black.
    const torn = try tuftFallsPast(0.10, 0.80, 4);
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur a tuft falls past: {d} pixels torn, its trail of {d} pixels {d:.1} % darker\n", .{ torn.black, torn.seen, torn.darker });
    try std.testing.expect(torn.seen > 10000);
    try std.testing.expect(torn.black < 60);
    try std.testing.expect(@abs(torn.darker) < 1.5);
}

const Torn = struct { black: usize = 0, seen: usize = 0, darker: f64 = 0 };

/// A pale tuft falls past a coat, so many pixels a frame. How many pixels of the coat are far darker than in the same frames
/// without it, and how much darker all of them are that it covered a moment ago, percent.
fn tuftFallsPast(tint: f32, pale: f32, step: i32) !Torn {
    var films: [2]CoatFilm = undefined;
    var tufts: [2]u32 = undefined;
    for (&films, &tufts) |*film, *tuft| {
        film.* = try CoatFilm.init();
        const coat = film.world.getComponentMut(film.ball, components.Fur).?;
        coat.root_tint = math.vec3(0.5 * tint, 0.5 * tint, 0.5 * tint);
        coat.tip_tint = math.vec3(tint, tint, tint);
        tuft.* = try film.world.createEntity();
        var mesh: components.MeshRenderer = .{ .cast_shadows = false };
        mesh.setMesh("sphere");
        mesh.setMaterial("#bbbbbb");
        try film.world.setComponent(tuft.*, components.MeshRenderer, mesh);
        try film.world.setComponent(tuft.*, components.Fur, .{ .length = 0.05, .layers = 24, .quality = .full, .gravity = 0, .root_tint = math.vec3(pale, pale, pale), .tip_tint = math.vec3(pale, pale, pale) });
    }
    defer for (&films) |*film| film.deinit();
    var torn: Torn = .{};
    var light: f64 = 0;
    for (0..64) |tick| {
        // It waits above the picture while the coat settles, then it falls. In the second film it stays there.
        const middle = (@as(i32, @intCast(tick)) - 30) * step + side / 2 - 60;
        for (&films, tufts, 0..) |*film, tuft, second| {
            const down: f32 = if (second == 1 or tick < 26) -300 else @floatFromInt(middle);
            try film.world.setComponent(tuft, components.Transform, .{ .position = math.vec3(0, 1 - down / 160, 1.2), .scale = math.vec3(0.2, 0.2, 0.2) });
        }
        const pixels = try films[0].draw(0);
        defer allocator.free(pixels);
        const alone = try films[1].draw(0);
        defer allocator.free(alone);
        if (tick < 30 or middle > side / 2 + 60) continue;
        for (side / 2 - 50..side / 2 + 50) |y| for (side / 2 - 36..side / 2 + 36) |x| {
            const pixel = 4 * (y * side + x);
            const own: f32 = @floatFromInt(alone[pixel]);
            const now: f32 = @floatFromInt(pixels[pixel]);
            torn.black += @intFromBool(now < 0.6 * own);
            // What it covered up to six frames ago and covers no more.
            const above = middle - @as(i32, @intCast(y));
            if (above < 28 or above > 24 + 6 * step or @abs(@as(i32, @intCast(x)) - side / 2) > 16) continue;
            torn.darker += own - now;
            light += own;
            torn.seen += 1;
        };
    }
    torn.darker *= 100 / light;
    return torn;
}

test "Fur temporal shows a dye at once and without spots on a coat that has rested" {
    var film = try CoatFilm.init();
    defer film.deinit();
    const fur = film.world.getComponentMut(film.ball, components.Fur).?;
    var all_spots: f32 = 0;
    for ([_]f32{ 0.30, 0.12, 0.20 }, 0..) |tint, turn| {
        fur.root_tint = math.vec3(tint, tint, tint);
        fur.tip_tint = fur.root_tint;
        var early: f32 = 0;
        var settled: f32 = 0;
        // Every pixel of the middle, a little later and in the long run.
        const width = 80;
        var later: [width * width]f32 = undefined;
        var truth: [width * width]f32 = @splat(0);
        for (0..88) |tick| {
            const pixels = try film.draw(0);
            defer allocator.free(pixels);
            settled = meanOfBall(pixels, 0);
            if (tick == 3) early = settled;
            for (&later, &truth, 0..) |*soon, *mean, index| {
                const value: f32 = @floatFromInt(pixels[4 * (((side - width) / 2 + index / width) * side + (side - width) / 2 + index % width)]);
                if (tick == 14) soon.* = value;
                if (tick >= 56) mean.* += value / 32;
            }
        }
        // Spots are what is off from the long run by another amount than the
        // pixels around, so the mean of all is taken away.
        var off: f32 = 0;
        for (later, truth) |soon, mean| off += (soon - mean) / (width * width);
        var spots: f32 = 0;
        for (later, truth) |soon, mean| spots += (soon - mean - off) * (soon - mean - off) / (width * width);
        spots = @sqrt(spots);
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur temporal dye {d}: {d:.1} after four frames, {d:.1} settled, spots {d:.2}\n", .{ tint, early, settled, spots });
        if (turn > 0) {
            try std.testing.expectApproxEqAbs(settled, early, 3);
            all_spots += spots;
        }
    }
    try std.testing.expect(all_spots < 8.5);
}

test "Fur temporal follows a coat that changes colour while it moves" {
    try movingColour(false);
}

test "Fur TAA follows a coat that changes colour while it moves" {
    try movingColour(true);
}

/// Mean red of a square in the middle of the ball: over so many hairs, only a
/// wrong colour moves it, not their grain.
fn meanOfBall(pixels: []const u8, offset: i32) f32 {
    const left: usize = @intCast(side / 2 - 40 + 2 * offset);
    const top: usize = @intCast(side / 2 - 40 + offset);
    var total: usize = 0;
    for (0..80 * 80) |index| total += pixels[4 * ((top + index / 80) * side + left + index % 80)];
    return @as(f32, @floatFromInt(total)) / (80 * 80);
}

// An animal that turns shows another side: here its coat goes from pale to dark at
// once. What the smoothing holds of the old side is a stain on the new one.
fn movingColour(taa: bool) !void {
    var film = try CoatFilm.init();
    defer film.deinit();
    if (taa) {
        const camera = try film.world.createEntity();
        try film.world.setComponent(camera, components.CameraComponent, .{ .active = true });
        try film.world.setComponent(camera, components.PostProcess, .{ .taa = true, .fxaa = false });
        film.taa = true;
    }
    const fur = film.world.getComponentMut(film.ball, components.Fur).?;
    const pale = math.vec3(0.30, 0.30, 0.30);
    const dark = math.vec3(0.12, 0.12, 0.12);
    fur.root_tint = pale;
    fur.tip_tint = pale;
    for (0..14) |tick| allocator.free(try film.draw(@as(i32, @intCast(tick)) - 14));
    fur.root_tint = dark;
    fur.tip_tint = dark;
    var early: f32 = 0;
    for (0..4) |tick| {
        const offset: i32 = @intCast(tick);
        const pixels = try film.draw(offset);
        defer allocator.free(pixels);
        early = meanOfBall(pixels, offset);
    }
    var settled: f32 = 0;
    for (0..40) |_| {
        const pixels = try film.draw(4);
        defer allocator.free(pixels);
        settled = meanOfBall(pixels, 4);
    }
    if (@import("render_test_support.zig").printMode()) std.debug.print("Fur {s} colour: {d:.1} after four frames, {d:.1} settled\n", .{ if (taa) "TAA" else "temporal", early, settled });
    try std.testing.expectApproxEqAbs(settled, early, 3);
}

test "Fur temporal edge leaves the wall clear when the ball stops and leaves" {
    try leavesTheWall(0);
}

test "Fur temporal edge leaves the wall clear when the ball leaves after a long rest" {
    try leavesTheWall(48);
}

fn leavesTheWall(rest: usize) !void {
    var film = try CoatFilm.init();
    defer film.deinit();
    for (0..12) |tick| allocator.free(try film.draw(@as(i32, @intCast(tick)) * 2 - 22));
    for (0..rest) |_| allocator.free(try film.draw(0));
    for ([_]i32{ 0, 0, 400, 400 }) |offset| {
        const pixels = try film.draw(offset);
        defer allocator.free(pixels);
        const wall = pixels[0];
        try std.testing.expect(wall > 195);
        var trails: usize = 0;
        for (0..side * side) |index| {
            const across = @as(i32, @intCast(index % side)) - side / 2;
            const down = @as(i32, @intCast(index / side)) - side / 2;
            if (offset == 0 and across * across + down * down < 103 * 103) continue;
            trails += @intFromBool(pixels[4 * index] +| 4 < wall);
        }
        if (@import("render_test_support.zig").printMode()) std.debug.print("Fur temporal wall {d}, trails {d}\n", .{ wall, trails });
        try std.testing.expectEqual(0, trails);
    }
}

test "picture quality: only auto coats follow a cheaper light and a photo never inherits the window's choice" {
    var film = try CoatFilm.init();
    defer film.deinit();
    film.painter.film = false;
    film.painter.frame_rate.on = true;
    const sun = try film.world.createEntity();
    try film.world.setComponent(sun, components.Transform, .{});
    try film.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = true, .shadow_softness = 1.5 });
    try film.world.setComponent(sun, components.Environment, .{ .contact_shadows = 0.06 });
    const lens = try film.world.createEntity();
    try film.world.setComponent(lens, components.CameraComponent, .{ .active = true });
    try film.world.setComponent(lens, components.Transform, .{});
    try film.world.setComponent(lens, components.PostProcess, .{ .enabled = true, .taa = true, .ssao = 0.6, .fxaa = true });
    film.world.getComponentMut(film.ball, components.Fur).?.quality = .auto;
    var camera = renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3_zero);
    camera.mode = .orthographic;
    camera.ortho_size = 0.25;
    const Level = @import("../project/rendering_settings.zig").Resolution.Quality;
    const levels = [_]Level{ .project, .standard, .balanced, .low, .minimum, .auto };
    var original: ?[]u8 = null;
    defer if (original) |pixels| allocator.free(pixels);
    for (levels) |level| {
        const pixels = try headless.renderToPixelsWithSettings(allocator, &film.painter, film.device.instance, &film.world, camera.camera(), side, side, 0, null, .{
            .resolution = .{ .quality = level, .frame_rate = 60, .scale = if (level == .minimum) 0.5 else 1 },
        });
        defer allocator.free(pixels);
        const coat = film.painter.fur_draws.items[0];
        try std.testing.expectEqual(if (level.hardSun()) @as(f32, 0) else 1.5, film.painter.frame_sun.softness);
        if (level == .project) original = try allocator.dupe(u8, pixels);
        if (level == .auto) try reference.expectExact(film.device.repeats, original.?, pixels);
        if (level == .standard or level == .balanced) try std.testing.expect(coat.instance_count > 12);
        if (level.economical()) {
            try std.testing.expect(coat.instance_count <= 12);
            try std.testing.expectEqual(1, coat.fur_shadow_layers);
        }
        if (level == .minimum) {
            try std.testing.expectEqual(1024, film.painter.pipeline.sun_shadow_size);
            try std.testing.expectEqual(side / 2, film.painter.pipeline.width);
        }
    }
    try std.testing.expect(film.painter.frame_rate.quality.request == null);
    film.world.getComponentMut(film.ball, components.Fur).?.quality = .full;
    const explicit = try headless.renderToPixelsWithSettings(allocator, &film.painter, film.device.instance, &film.world, camera.camera(), side, side, 0, null, .{ .resolution = .{ .quality = .low } });
    defer allocator.free(explicit);
    try std.testing.expectEqual(24, film.painter.fur_draws.items[0].instance_count);
    try std.testing.expectEqual(6, film.painter.fur_draws.items[0].fur_shadow_layers);
}
