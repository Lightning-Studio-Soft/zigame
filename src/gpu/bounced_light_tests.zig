//! Light that bounces, in the picture a renderer makes (`gpu/bounced_light.zig`):
//! where the path tracer and the renderer must agree they do, to the last shade
//! an eye could tell, so that where they don't it is the light that bounced.
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const bounced_light = @import("bounced_light.zig");
const light_picture = @import("light_picture.zig");
const path_tracer = @import("path_tracer.zig");
const reference_picture = @import("reference_picture.zig");
const components = @import("../components/mod.zig");
const hdr = @import("../image/hdr.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const support = @import("trace_test_support.zig");
const Live = @import("light_follow_tests.zig").Live;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 192;
const height: u32 = 128;

fn newRenderer() !WorldRenderer {
    const device = try headless.sharedDevice();
    return .init(allocator, device.device, device.queue);
}

fn stand(world: *World, mesh: []const u8, transform: Transform, material: components.MaterialComponent) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, material);
}

fn painted(colour: [3]f32, metallic: f32, roughness: f32) components.MaterialComponent {
    return .{ .base_color = .{ colour[0], colour[1], colour[2], 1 }, .metallic = metallic, .roughness = roughness };
}

fn shine(world: *World, kind: @FieldType(components.LightComponent, "kind"), transform: Transform, colour: [3]f32, intensity: f32) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    try world.setComponent(entity, components.LightComponent, .{ .kind = kind, .color = .{ colour[0], colour[1], colour[2], 1 }, .intensity = intensity, .range = 14, .inner_cone = 18, .outer_cone = 30 });
}

/// Turned by `yaw`, then tipped by `pitch`: degrees.
fn aimed(position: [3]f32, pitch: f32, yaw: f32) Transform {
    const tipped = Transform.ident.withRotation(math.vec3_right, math.toRadians(pitch));
    const turned = Transform.ident.withRotation(math.vec3_up, math.toRadians(yaw));
    var both = tipped;
    both.rotation = @import("zmath").qmul(tipped.rotation, turned.rotation);
    both.position = math.vec3(position[0], position[1], position[2]);
    return both;
}

/// A sun, a lamp and a spot over shapes of every kind of surface.
fn mixedScene(world: *World) !void {
    try stand(world, "plane", .{ .position = math.vec3(0, 0, 0), .rotation = Transform.ident.rotation, .scale = math.vec3(14, 1, 14) }, painted(.{ 0.6, 0.6, 0.55 }, 0, 0.9));
    try stand(world, "cube", Transform.ident.translate(math.vec3(-1.6, 0.5, 0)), painted(.{ 0.8, 0.2, 0.15 }, 0, 0.5));
    try stand(world, "sphere", Transform.ident.translate(math.vec3(0, 0.6, -0.4)), painted(.{ 0.9, 0.7, 0.3 }, 1, 0.35));
    try stand(world, "cylinder", Transform.ident.translate(math.vec3(1.6, 0.5, 0.2)), painted(.{ 0.2, 0.4, 0.8 }, 0, 0.3));
    var neon = painted(.{ 0.1, 0.1, 0.1 }, 0, 0.6);
    neon.emissive = .{ 0.2, 1, 0.4, 1 };
    neon.emissive_strength = 0.6;
    try stand(world, "torus", Transform.ident.translate(math.vec3(0.4, 0.3, 1.4)), neon);
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -50, 30), .{ 1, 0.95, 0.85 }, 1.6);
    try shine(world, .point, aimed(.{ -2.5, 1.6, 1.8 }, 0, 0), .{ 1, 0.6, 0.3 }, 5);
    try shine(world, .spot, aimed(.{ 3, 3.4, 2 }, -52, 48), .{ 0.4, 0.7, 1 }, 14);
}

/// A sky that lights nothing, so that only the lights do.
fn darkSky(world: *World) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Environment, .{ .sky = .color, .sky_color = .{ 0.05, 0.07, 0.1, 1 }, .ambient_intensity = 0, .reflection_intensity = 0 });
}

/// Looks at the middle of the scenes here.
fn front() world_renderer.EntityCamera {
    return .lookingAt(math.vec3(0, 2.6, 5.4), math.vec3(0, 0.4, 0));
}

fn pixelsOf(renderer: *WorldRenderer, world: *const World, options: ?path_tracer.Options) ![]u8 {
    return pixelsFrom(renderer, world, front(), options);
}

fn pixelsFrom(renderer: *WorldRenderer, world: *const World, view: world_renderer.EntityCamera, options: ?path_tracer.Options) ![]u8 {
    return pixelsAt(renderer, world, view, width, height, options);
}

fn pixelsAt(renderer: *WorldRenderer, world: *const World, view: world_renderer.EntityCamera, across: u32, down: u32, options: ?path_tracer.Options) ![]u8 {
    const device = try headless.sharedDevice();
    renderer.path_traced = options;
    defer renderer.path_traced = null;
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), across, down, 0, null);
}

/// A box from corner `low` to corner `high`.
fn build(world: *World, low: [3]f32, high: [3]f32, material: components.MaterialComponent) !void {
    try stand(world, "cube", .{
        .position = math.vec3((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2),
        .rotation = Transform.ident.rotation,
        .scale = math.vec3(high[0] - low[0], high[1] - low[1], high[2] - low[2]),
    }, material);
}

/// A room 6 x 3 x 5 metres, white but for a red wall, with the sun and the sky
/// coming in through a window, a table, a ball of metal and a glossy post.
fn furnishedRoom(world: *World) !void {
    const white = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    try build(world, .{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, painted(.{ 0.5, 0.4, 0.3 }, 0, 0.7));
    try build(world, .{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, white);
    try build(world, .{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, painted(.{ 0.75, 0.08, 0.06 }, 0, 0.9));
    try build(world, .{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, white);
    try build(world, .{ 0, 0, -0.2 }, .{ 6, 3, 0 }, white);
    try build(world, .{ 0, 0, 5 }, .{ 2, 3, 5.2 }, white);
    try build(world, .{ 4, 0, 5 }, .{ 6, 3, 5.2 }, white);
    try build(world, .{ 2, 0, 5 }, .{ 4, 0.9, 5.2 }, white);
    try build(world, .{ 2, 2.3, 5 }, .{ 4, 3, 5.2 }, white);
    try build(world, .{ -40, -0.4, -40 }, .{ 40, -0.2, 40 }, painted(.{ 0.4, 0.4, 0.4 }, 0, 0.9));
    try build(world, .{ 3.6, 0, 1 }, .{ 4.8, 0.8, 2.2 }, painted(.{ 0.3, 0.5, 0.7 }, 0, 0.6));
    try stand(world, "sphere", Transform.ident.translate(math.vec3(1.3, 0.5, 2.6)), painted(.{ 0.9, 0.75, 0.5 }, 1, 0.3));
    try stand(world, "cylinder", Transform.ident.translate(math.vec3(2.2, 0.5, 0.9)), painted(.{ 0.15, 0.5, 0.25 }, 0, 0.25));
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -42, 200), .{ 1, 0.92, 0.8 }, 8);
}

const in_room = struct {
    fn view() world_renderer.EntityCamera {
        return .lookingAt(math.vec3(5.4, 1.7, 4.4), math.vec3(0.8, 1.0, 0.6));
    }
};

fn brightSky(world: *World, bounced: components.EnvironmentBouncedLight) !@import("../ecs/sparse_set.zig").Entity {
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.3, 0.5, 1, 1 }, .horizon_color = .{ 0.8, 0.85, 0.9, 1 }, .ground_color = .{ 0.3, 0.28, 0.25, 1 }, .bounced_light = bounced });
    return sky;
}

test "bounced_light: a room lit through its window" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try furnishedRoom(&world);
    const sky = try brightSky(&world, .off);
    const off = try pixelsFrom(&renderer, &world, in_room.view(), null);
    defer allocator.free(off);
    const traced = try pixelsFrom(&renderer, &world, in_room.view(), .{ .samples = 384 });
    defer allocator.free(traced);
    var pictures: [5][]const u8 = undefined;
    pictures[0] = off;
    pictures[4] = traced;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }, pictures[1..4]) |quality, *picture| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        picture.* = try pixelsFrom(&renderer, &world, in_room.view(), null);
    }
    defer for (pictures[1..4]) |picture| allocator.free(picture);
    try lab.showPictures("picture room", width, height, &pictures);
    for (pictures[0..4], [_][]const u8{ "off", "low", "medium", "high" }, [_]f64{ 255, 8, 6.5, 6 }) |picture, name, most| {
        const apart = difference(picture, traced);
        lab.say("picture room {s}: mean {d:.2} over 4 {d:.3} over 16 {d:.3}\n", .{ name, apart.mean, apart.over_4, apart.over_16 });
        try testing.expect(apart.mean < most);
    }
    // Without, the sky lights the room as if it had no walls.
    try testing.expect(difference(off, traced).mean > 100);
}

test "bounced_light: how fast a sun goes on is known from its last steps, and what changed once doesn't go on" {
    var pace: bounced_light.Pace = .{};
    // A level comes, or a switch is turned.
    try testing.expect(pace.hear(1000));
    try testing.expectEqual(@as(f32, 0), pace.now());
    // From then on it is half a step farther with every picture. Less than one nobody sees.
    for (0..4) |_| {
        try testing.expect(!pace.hear(0.5));
        try testing.expect(!pace.hear(1));
        try testing.expect(pace.hear(1.5));
        try testing.expectApproxEqAbs(@as(f32, 0.5), pace.now(), 1.0e-6);
    }
    // It leaps, and goes on as before.
    try testing.expect(pace.hear(1000));
    try testing.expectApproxEqAbs(@as(f32, 0.5), pace.now(), 1.0e-6);
    try testing.expect(pace.hear(2));
    try testing.expectApproxEqAbs(@as(f32, 2), pace.now(), 1.0e-6);
    // It stands.
    for (0..10) |_| try testing.expect(!pace.hear(0));
    try testing.expectApproxEqAbs(@as(f32, 0.1), pace.now(), 1.0e-6);
}

test "bounced_light: the first still of a world with thousands of things in it has its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    // A room without a window, and outside more than one frame makes a tree of.
    const white = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    try build(&world, .{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, white);
    try build(&world, .{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, white);
    try build(&world, .{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, white);
    try build(&world, .{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, white);
    try build(&world, .{ 0, 0, -0.2 }, .{ 6, 3, 0 }, white);
    try build(&world, .{ 0, 0, 5 }, .{ 6, 3, 5.2 }, white);
    for (0..2100) |number| {
        const across: f32 = @floatFromInt(number % 50);
        const along: f32 = @floatFromInt(number / 50);
        try stand(&world, "cube", Transform.ident.translate(math.vec3(10 + 2 * across, 0, 2 * along)), white);
    }
    // It is out: a scene without a lamp gets a sun from the renderer, and that one shines
    // past the edge of a ceiling as far as its shadow is off.
    try shine(&world, .point, Transform.ident.translate(math.vec3(3, 2, 2)), .{ 1, 1, 1 }, 0);
    _ = try brightSky(&world, .low);
    const first = try pixelsFrom(&renderer, &world, in_room.view(), null);
    defer allocator.free(first);
    const second = try pixelsFrom(&renderer, &world, in_room.view(), null);
    defer allocator.free(second);
    try lab.showPictures("still of thousands", width, height, &.{ first, second });
    try testing.expectEqual(@as(usize, 0), renderer.bounced.still.?.collector.scene.loose.items.len);
    // Nothing shines in there, and along the edge of the ceiling, where the middle of a
    // pixel may lie past it, outdoors, next to nothing.
    var lit: usize = 0;
    var brightest: u8 = 0;
    for (0..first.len / 4) |pixel| {
        const light = std.mem.max(u8, first[pixel * 4 ..][0..3]);
        lit += @intFromBool(light >= 4);
        brightest = @max(brightest, light);
    }
    lab.say("still of thousands: {d} pixels are lit, the brightest {d}\n", .{ lit, brightest });
    try testing.expect(lit * 250 < first.len / 4);
    try testing.expect(brightest < 32);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, first, second);
}

/// How far a picture is from the path traced one where no lamp shines, of 255:
/// what the worst square of 4 x 4 pixels is darker, and the worst is brighter. How far it
/// goes up and down along the worst line where the other goes evenly (`dashesOf`). And the
/// highest edge it has where the other has none (`edgeOf`).
const Shade = struct {
    darker: f64 = 0,
    darker_at: [2]usize = .{ 0, 0 },
    brighter: f64 = 0,
    dashes: f64 = 0,
    dashes_at: [2]usize = .{ 0, 0 },
    edge: f64 = 0,
    edge_at: [2]usize = .{ 0, 0 },
    squares: usize = 0,

    /// Dashes and streaks that the squares' mean hides: along a line of 14 x 2 pixels, how far
    /// what a picture shows at one place is from the middle between the places beside it, on
    /// average, over how far the traced one is there, which has its grain. Where all of the
    /// line is one thing in `things`. And where the worst one is.
    fn dashesOf(picture: []const u8, traced: []const u8, straight: []const u8, things: []const u8, across: usize) struct { f64, [2]usize } {
        const lines = picture.len / 4 / across;
        var worst: f64 = 0;
        var where = [2]usize{ 0, 0 };
        for (4..lines - 6) |line| {
            var column: usize = 4;
            next: while (column + 2 * line_places + 4 <= across) : (column += 2) {
                const own = things[(line * across + column) * 4 ..][0..4];
                for (0..line_places) |place| for (0..2) |down| for (0..2) |beside| {
                    const at = ((line + down) * across + column + 2 * place + beside) * 4;
                    if (std.mem.max(u8, straight[at..][0..3]) > 2) continue :next;
                    // One pixel more on every side, so no edge that is smoothed is among them.
                    for ([_]usize{ at - 4 * across - 4, at - 4 * across + 4, at + 4 * across - 4, at + 4 * across + 4 }) |corner| {
                        if (!std.mem.eql(u8, things[corner..][0..4], own)) continue :next;
                    }
                };
                const uneven = unevenness(picture, line * across + column, across) - unevenness(traced, line * across + column, across);
                if (uneven <= worst) continue;
                worst = uneven;
                where = .{ column, line };
            }
        }
        return .{ worst, where };
    }

    /// Places of 2 x 2 pixels along a line that `dashesOf` looks at.
    const line_places = 7;

    /// How many pixels long the lines are that `edgeOf` looks at.
    const edge_long = 12;

    /// The highest edge in the light that the traced picture doesn't have, and where: how much
    /// farther apart two lines of pixels that touch are than each is from the one behind it, over
    /// how far apart they are in the traced picture, where that is even. A patch that is only
    /// lighter than all around it has no dashes, and one sees it at once.
    fn edgeOf(picture: []const u8, traced: []const u8, straight: []const u8, things: []const u8, across: usize) struct { f64, [2]usize } {
        const lines = picture.len / 4 / across;
        const even = 6;
        var worst: f64 = 0;
        var where = [2]usize{ 0, 0 };
        for ([_][2]usize{ .{ 1, across }, .{ across, 1 } }) |ways| {
            const along, const over = ways;
            const wide: usize = if (along == 1) edge_long else 4;
            const high: usize = if (along == 1) 4 else edge_long;
            for (1..lines - high - 1) |line| next: for (1..across - wide - 1) |column| {
                const first = line * across + column;
                const own = things[first * 4 ..][0..4];
                for (0..high) |down| for (0..wide) |beside| {
                    const at = (first + down * across + beside) * 4;
                    if (std.mem.max(u8, straight[at..][0..3]) > 2) continue :next;
                    // One pixel more on every side, so no edge that is smoothed is among them.
                    for ([_]usize{ at - 4 * across - 4, at - 4 * across + 4, at + 4 * across - 4, at + 4 * across + 4 }) |corner| {
                        if (!std.mem.eql(u8, things[corner..][0..4], own)) continue :next;
                    }
                };
                const drawn = linesAt(picture, first, along, over);
                const right = linesAt(traced, first, along, over);
                const gentle = @max(@abs(drawn[1] - drawn[0]), @abs(drawn[3] - drawn[2]));
                const edge = @abs(drawn[2] - drawn[1]) - gentle - @abs(right[2] - right[1]);
                if (edge <= worst or @abs(right[3] - right[0]) > even) continue;
                worst = edge;
                where = .{ column, line };
            };
        }
        return .{ worst, where };
    }

    /// The mean light of four lines side by side, `over` from one to the next.
    fn linesAt(picture: []const u8, first: usize, along: usize, over: usize) [4]f64 {
        var light: [4]f64 = @splat(0);
        for (&light, 0..) |*sum, number| for (0..edge_long) |place| {
            sum.* += @as(f64, @floatFromInt(picture[(first + number * over + place * along) * 4 + 1])) / edge_long;
        };
        return light;
    }

    /// How far a place is from the middle between the two beside it, on average along the line
    /// that begins at pixel `first`.
    fn unevenness(picture: []const u8, first: usize, across: usize) f64 {
        var light: [line_places]f64 = @splat(0);
        for (&light, 0..) |*sum, place| for ([_]usize{ 0, 1, across, across + 1 }) |pixel| {
            sum.* += @as(f64, @floatFromInt(picture[(first + 2 * place + pixel) * 4 + 1])) / 4;
        };
        var uneven: f64 = 0;
        for (light[0 .. line_places - 2], light[1 .. line_places - 1], light[2..]) |before, here, after| uneven += @abs(here - (before + after) / 2) / (line_places - 2);
        return uneven;
    }

    /// `straight` shows only light that hasn't bounced: no lamp shines where that
    /// is black, and all around it. `things` has a colour for each thing.
    fn of(picture: []const u8, traced: []const u8, straight: []const u8, things: []const u8, across: usize) Shade {
        const square = 4;
        const columns = across / square;
        const rows = picture.len / 4 / across / square;
        const dashes, const dashes_at = dashesOf(picture, traced, straight, things, across);
        const edge, const edge_at = edgeOf(picture, traced, straight, things, across);
        var shade = Shade{ .dashes = dashes, .dashes_at = dashes_at, .edge = edge, .edge_at = edge_at };
        for (1..rows - 1) |row| for (1..columns - 1) |column| {
            var lit: u8 = 0;
            for ((row - 1) * square..(row + 2) * square) |line| for ((column - 1) * square..(column + 2) * square) |place| {
                lit = @max(lit, std.mem.max(u8, straight[(line * across + place) * 4 ..][0..3]));
            };
            if (lit > 2) continue;
            shade.squares += 1;
            for (0..3) |lane| {
                var off: f64 = 0;
                for (row * square..(row + 1) * square) |line| for (column * square..(column + 1) * square) |place| {
                    const at = (line * across + place) * 4 + lane;
                    off += @as(f64, @floatFromInt(picture[at])) - @as(f64, @floatFromInt(traced[at]));
                };
                off /= square * square;
                if (-off > shade.darker) {
                    shade.darker = -off;
                    shade.darker_at = .{ column * square, row * square };
                }
                shade.brighter = @max(shade.brighter, off);
            }
        };
        return shade;
    }
};

/// Platforms, each so high that of its quality's probes none is in the gap under
/// what stands on it: the lower ones are in the platform, and the next inside a
/// car or over the seat of a chair. For the other two qualities each is one more height.
const platforms = [_]struct { quality: components.EnvironmentBouncedLight, top: f32 }{
    .{ .quality = .low, .top = 0.8 },
    .{ .quality = .medium, .top = 0.5 },
    .{ .quality = .high, .top = 0.33 },
};

fn platformAt(index: usize) f32 {
    return 30 * @as(f32, @floatFromInt(index));
}

/// A ball, a car, an armchair, a ball larger than a probe's step, a low stage and two crates
/// with a slot between them on every one of `platforms`, the sun behind them: where they
/// touch the floor no lamp shines. The slot is halfway between the probes, none is in it.
fn platformScene(world: *World) !void {
    const stone = painted(.{ 0.6, 0.6, 0.6 }, 0, 0.9);
    const red = painted(.{ 0.8, 0.25, 0.25 }, 0, 0.9);
    const black = painted(.{ 0.1, 0.1, 0.1 }, 0, 0.9);
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -55, 165), .{ 1, 0.95, 0.85 }, 3);
    try build(world, .{ -60, -1, -60 }, .{ 120, 0, 60 }, stone);
    for (platforms, 0..) |platform, index| {
        const left = platformAt(index);
        const top = platform.top;
        try build(world, .{ left - 6, 0, -3 }, .{ left + 4, top, 3 }, stone);
        try stand(world, "sphere", Transform.ident.translate(math.vec3(left - 2, top + 0.5, 0.3)), painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9));
        try build(world, .{ left - 0.2, top + 0.24, -0.8 }, .{ left + 3.2, top + 0.9, 0.8 }, red);
        for ([_]f32{ 0.5, 2.5 }) |along| for ([_]f32{ -0.72, 0.72 }) |aside| {
            var wheel = Transform.ident.withRotation(math.vec3_right, math.toRadians(90));
            wheel.position = math.vec3(left + along, top + 0.3, aside);
            wheel.scale = math.vec3(0.6, 0.2, 0.6);
            try stand(world, "cylinder", wheel, black);
        };
        const chair = left - 4.5;
        try build(world, .{ chair - 0.36, top + 0.2, -0.16 }, .{ chair + 0.36, top + 0.44, 0.58 }, red);
        try build(world, .{ chair - 0.36, top + 0.44, -0.22 }, .{ chair + 0.36, top + 1, -0.04 }, red);
        for ([_]f32{ -0.46, 0.34 }) |arm| try build(world, .{ chair + arm, top + 0.2, -0.16 }, .{ chair + arm + 0.12, top + 0.64, 0.58 }, red);
        for ([_]f32{ -0.38, 0.34 }) |along| for ([_]f32{ -0.1, 0.48 }) |aside| {
            try build(world, .{ chair + along, top, aside }, .{ chair + along + 0.04, top + 0.2, aside + 0.04 }, black);
        };
        const beyond = left + 8;
        try build(world, .{ beyond, 0, -4 }, .{ beyond + 12, top, 4 }, stone);
        var hull = Transform.ident.translate(math.vec3(beyond + 2, top + 1.5, 0));
        hull.scale = math.vec3(3, 3, 3);
        try stand(world, "sphere", hull, painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9));
        const white = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
        try build(world, .{ beyond + 4.2, top + 0.24, -1.5 }, .{ beyond + 7.2, top + 0.9, 1.5 }, white);
        const probe_step: f32 = switch (platform.quality) {
            .low => 1,
            .medium => 0.75,
            else => 0.5,
        };
        const slot = (@floor((beyond + 9.5) / probe_step) + 0.88) * probe_step;
        for ([_][2]f32{ .{ slot - 1.2, slot - 0.12 }, .{ slot + 0.12, slot + 1.2 } }) |ends| try build(world, .{ ends[0], top, -0.8 }, .{ ends[1], top + 1.2, 0.8 }, white);
    }
}

/// A box without an opening on a platform `top` high in bright daylight, and in its corner a
/// crate as high as `high`, a hand's breadth off both walls.
fn closedBox(world: *World, left: f32, top: f32, high: f32) !void {
    const white = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    try build(world, .{ -30, -1, -30 }, .{ 30, 0, 30 }, white);
    try build(world, .{ left - 3, 0, -3 }, .{ left + 6, top, 6 }, white);
    try build(world, .{ left - 0.15, top + 2.4, -0.15 }, .{ left + 3.15, top + 2.6, 3.15 }, white);
    for ([_][4]f32{ .{ -0.15, 0, -0.15, 3.15 }, .{ 3, 3.15, -0.15, 3.15 }, .{ 0, 3, -0.15, 0 }, .{ 0, 3, 3, 3.15 } }) |wall| {
        try build(world, .{ left + wall[0], top, wall[2] }, .{ left + wall[1], top + 2.4, wall[3] }, white);
    }
    try build(world, .{ left + 0.1, top, 0.1 }, .{ left + 1.3, top + high, 1.3 }, white);
    // It is out: a scene without a lamp gets a sun from the renderer, and that one shines
    // past the edge of a ceiling as far as its shadow is off.
    try shine(world, .point, Transform.ident.translate(math.vec3(left + 2, top + 1.5, 2)), .{ 1, 1, 1 }, 0);
}

/// The corner of a closed box from inside, and along the gap behind the crate from its end.
const box_looks = [_]struct { name: []const u8, eye: [3]f32, target: [3]f32, high: f32 }{
    .{ .name = "corner", .eye = .{ 2.8, 2.2, 2.6 }, .target = .{ 0.3, 1, 0.3 }, .high = 50 },
    .{ .name = "gap", .eye = .{ 0.15, 1, 2.7 }, .target = .{ 0.04, 0.8, 0.15 }, .high = 8 },
};

fn boxView(left: f32, top: f32, look: anytype) world_renderer.EntityCamera {
    var view = world_renderer.EntityCamera.lookingAt(
        math.vec3(left + look.eye[0], top + look.eye[1], look.eye[2]),
        math.vec3(left + look.target[0], top + look.target[1], look.target[2]),
    );
    view.fov_y = math.toRadians(look.high);
    return view;
}

test "bounced_light: a closed box is dark, and behind the crate in its corner as well" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 96;
    const down = 64;
    var worst: u8 = 0;
    for (platforms, 0..) |platform, index| for ([_]f32{ 1.2, 2.2 }) |high| {
        var world = World.init(allocator);
        defer world.deinit();
        const left = 0.37 * @as(f32, @floatFromInt(index));
        const top = platform.top;
        try closedBox(&world, left, top, high);
        const sky = try brightSky(&world, .off);
        for (platforms) |tried| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = tried.quality;
            for (box_looks) |look| {
                const drawn = try pixelsAt(&renderer, &world, boxView(left, top, look), across, down, null);
                defer allocator.free(drawn);
                var brightest: u8 = 0;
                for (0..drawn.len / 4) |pixel| brightest = @max(brightest, std.mem.max(u8, drawn[pixel * 4 ..][0..3]));
                var buffer: [96]u8 = undefined;
                const name = try std.fmt.bufPrint(&buffer, "closed box, {s}, a crate of {d:.1}, {d:.2} up, {s}", .{ look.name, high, top, @tagName(tried.quality) });
                lab.say("{s}: {d} of 255 at most\n", .{ name, brightest });
                try lab.showPictures(name, across, down, &.{drawn});
                if (brightest >= 24) std.debug.print("{s}: {d} of 255\n", .{ name, brightest });
                worst = @max(worst, brightest);
            }
        }
    };
    try testing.expect(worst < 24);
}

/// A shut room four metres wide and deep and 2.6 high, from `left` on, whose walls, floor and ceiling
/// are `thick`.
fn shutRoom(world: *World, left: f32, thick: f32, material: components.MaterialComponent) !void {
    const far = 4 + thick;
    for ([_][2][3]f32{
        .{ .{ -thick, -thick, -thick }, .{ far, 0, far } },
        .{ .{ -thick, 2.6, -thick }, .{ far, 2.6 + thick, far } },
        .{ .{ -thick, 0, -thick }, .{ 0, 2.6, far } },
        .{ .{ 4, 0, -thick }, .{ far, 2.6, far } },
        .{ .{ 0, 0, -thick }, .{ 4, 2.6, 0 } },
        .{ .{ 0, 0, 4 }, .{ 4, 2.6, far } },
    }) |box| try build(world, .{ box[0][0] + left, box[0][1], box[0][2] }, .{ box[1][0] + left, box[1][1], box[1][2] }, material);
    try build(world, .{ -30, -thick - 1, -30 }, .{ 30, -thick, 30 }, material);
}

test "bounced_light: a pipe close before a thin wall of a shut room has none of the day on it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 1280;
    const down = 720;
    const grey = painted(.{ 0.7, 0.7, 0.7 }, 0, 0.8);
    var bright: usize = 0;
    // The probes stand still in the world: the room lies elsewhere among them.
    for ([_]f32{ 0, 0.25, 0.5, 0.75 }) |left| {
        var world = World.init(allocator);
        defer world.deinit();
        try shutRoom(&world, left, 0.12, grey);
        // A scene without a light would be given one.
        try shine(&world, .directional, aimed(.{ 0, 0, 0 }, -42, 300), .{ 1, 1, 1 }, 0);
        try stand(&world, "cylinder", .{ .position = math.vec3(left + 3.92, 1.3, 0.08), .rotation = Transform.ident.rotation, .scale = math.vec3(0.06, 2.6, 0.06) }, grey);
        const sky = try brightSky(&world, .off);
        for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(left + 3.4, 1.5, 3.4), math.vec3(left + 0.8, 1.1, 0.4));
            view.fov_y = math.toRadians(70);
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            var most: u8 = 0;
            var here: usize = 0;
            for (0..drawn.len / 4) |pixel| {
                const value = std.mem.max(u8, drawn[pixel * 4 ..][0..3]);
                most = @max(most, value);
                here += @intFromBool(value >= 24);
            }
            var buffer: [96]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "pipe in a shut room, {d:.2} on, {s}", .{ left, @tagName(quality) });
            lab.say("{s}: {d} of 255 at most, {d} pixels of 24 or more\n", .{ name, most, here });
            try lab.showPictures(name, across, down, &.{drawn});
            bright += here;
        }
    }
    // One texel of the light's picture, in the corner under the roof, may still be wrong at `low`.
    try testing.expect(bright < 40);
}

/// A hall 24 metres wide, 16 high and 80 long, with a window every eight metres on both sides.
fn longHall(world: *World) !void {
    const white = painted(.{ 0.8, 0.78, 0.74 }, 0, 0.9);
    const thick = 0.6;
    try build(world, .{ -thick, -thick, -thick }, .{ 24 + thick, 0, 80 + thick }, painted(.{ 0.62, 0.6, 0.58 }, 0, 0.8));
    try build(world, .{ -thick, 16, -thick }, .{ 24 + thick, 16 + thick, 80 + thick }, white);
    try build(world, .{ 0, 0, -thick }, .{ 24, 16, 0 }, white);
    try build(world, .{ 0, 0, 80 }, .{ 24, 16, 80 + thick }, white);
    for ([_][2]f32{ .{ -thick, 0 }, .{ 24, 24 + thick } }) |wall| {
        var from: f32 = -thick;
        for (0..11) |index| {
            const window = 2 + 8 * @as(f32, @floatFromInt(index));
            const last = index == 10;
            try build(world, .{ wall[0], 0, from }, .{ wall[1], 16, if (last) 80 + thick else window }, white);
            if (last) break;
            try build(world, .{ wall[0], 0, window }, .{ wall[1], 7, window + 3 }, white);
            try build(world, .{ wall[0], 13, window }, .{ wall[1], 16, window + 3 }, white);
            from = window + 3;
        }
    }
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -38, 250), .{ 1, 0.92, 0.8 }, 20);
}

/// How far drawn pictures are from the traced one at most, by the mean of them all at each place: 3 x 3 pixels, of 255.
const Apart = struct {
    lighter: f64 = 0,
    darker: f64 = 0,
    /// Blue against red: the sky's light where the traced picture has none.
    bluer: f64 = 0,

    fn at(self: *Apart, pictures: []const []const u8, traced: []const u8, across: usize, x: usize, y: usize) void {
        var off: [3]f64 = @splat(0);
        for (&off, 0..) |*sum, channel| {
            for (pictures) |picture| sum.* += channelOf(picture, across, x, y, 3, 3, channel);
            sum.* = sum.* / @as(f64, @floatFromInt(pictures.len)) - channelOf(traced, across, x, y, 3, 3, channel);
        }
        self.lighter = @max(self.lighter, off[1]);
        self.darker = @max(self.darker, -off[1]);
        self.bluer = @max(self.bluer, off[2] - off[0]);
    }

    /// The places that begin in these columns and rows.
    fn over(pictures: []const []const u8, traced: []const u8, across: usize, columns: [2]usize, rows: [2]usize) Apart {
        var apart: Apart = .{};
        for (rows[0]..rows[1]) |y| for (columns[0]..columns[1]) |x| apart.at(pictures, traced, across, x, y);
        return apart;
    }
};

/// What is wrong with the light in the long hall, each at its worst place.
const HallLight = struct {
    /// The end wall, whole, and as blue as the sky before it.
    end: f64,
    blue: f64,
    /// Where the roof lies on the walls.
    roof: f64,
    /// Above the floor, above all where the probes end.
    dark: f64,

    fn of(pictures: []const []const u8, traced: []const u8, across: usize, down: usize, seen: math.Mat) HallLight {
        const end = Apart.over(pictures, traced, across, .{ 138, 180 }, .{ 70, 96 });
        var dark: f64 = 0;
        for (12..86) |y| for (2..across - 5) |x| {
            dark = @max(dark, darkerThanNear(pictures, traced, across, x, y));
        };
        var roof: Apart = .{};
        // A hand's breadth out on it, all along.
        for ([_]f32{ 0.12, 0.3, 23.7, 23.88 }) |x| for (0..60) |step| {
            const place = placeOf(seen, across, down, .{ x, 16, 64 - 0.8 * @as(f32, @floatFromInt(step)) }) orelse continue;
            roof.at(pictures, traced, across, place[0] - 1, place[1] - 1);
        };
        return .{ .end = end.lighter, .blue = end.bluer, .roof = roof.lighter, .dark = dark };
    }

    /// How much darker a place is than all that the traced picture has within a pixel of it. That one smooths a window's
    /// edge and a drawn one doesn't, so it may lie a pixel aside there: that is no light that is missing.
    fn darkerThanNear(pictures: []const []const u8, traced: []const u8, across: usize, x: usize, y: usize) f64 {
        var near: f64 = 255;
        for (y - 1..y + 2) |row| for (x - 1..x + 2) |column| {
            near = @min(near, channelOf(traced, across, column, row, 3, 3, 1));
        };
        var light: f64 = 0;
        for (pictures) |picture| light += channelOf(picture, across, x, y, 3, 3, 1);
        return near - light / @as(f64, @floatFromInt(pictures.len));
    }

    fn within(self: HallLight, most: HallLight) bool {
        return self.end < most.end and self.blue < most.blue and self.roof < most.roof and self.dark < most.dark;
    }
};

/// Who walks through the long hall, 1.7 metres above its floor.
fn alongHall(z: f32) world_renderer.EntityCamera {
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(12, 1.7, z), math.vec3(12, 4, z - 56));
    view.fov_y = math.toRadians(65);
    view.far = 200;
    return view;
}

test "bounced_light: who walks through a long hall sees its roof stay as light as it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Nothing in there changes, so a place on the roof stays as light as it is while one level hands over to the next, and
    // while the last one draws in before it moves on.
    var places: [70][3]f32 = undefined;
    for (&places, 0..) |*place, index| place.* = .{ 4 + 4 * @as(f32, @floatFromInt(index % 5)), 16, 58 - 3 * @as(f32, @floatFromInt(index / 5)) };
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try longHall(&live.world);
        _ = try brightSky(&live.world, quality);
        const start = 76.0;
        live.from = alongHall(start);
        try live.rest();
        var light: [360][places.len]?f64 = undefined;
        // At 1.4 metres a second and 60 pictures, as far as from one probe of the last level to the next at `low`.
        for (&light, 1..) |*now, picture| {
            live.from = alongHall(start - @as(f32, @floatFromInt(picture)) * 1.4 / 60.0);
            try live.frames(1);
            const shown = try live.shown();
            defer allocator.free(shown);
            const seen = math.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / @as(f32, height)));
            for (now, places) |*one, place| one.* = if (placeOf(seen, width, height, place)) |at| channelOf(shown, width, at[0] - 1, at[1] - 1, 3, 3, 1) else null;
        }
        // The most that one of them changes in a third of a second.
        var most: f64 = 0;
        var where: [3]f32 = undefined;
        var when: usize = 0;
        for (light[20..], light[0 .. light.len - 20], 21..) |now, before, picture| for (now, before, places) |after, was, place| {
            const change = @abs((after orelse continue) - (was orelse continue));
            if (change <= most) continue;
            most = change;
            where = place;
            when = picture;
        };
        const said = "hall {s}: a place on its roof changes by {d:.1} in a third of a second, at {d:.0} {d:.0}, picture {d}\n";
        const told = .{ @tagName(quality), most, where[0], where[2], when };
        lab.say(said, told);
        if (most < 6) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "bounced_light: who walks through a hall with pillars sees its far end stay as light as it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The far end lies past the last level. What is there asks at the last place that level knows, which goes along with
    // who walks and with how far the level is spread: now and then it stands before a pillar with a probe in it.
    var places: [8 * 6][3]f32 = undefined;
    for (&places, 0..) |*place, index| place.* = .{ 13 + 0.75 * @as(f32, @floatFromInt(index % 8)), 3 + 2 * @as(f32, @floatFromInt(index / 8)), 0 };
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try longHall(&live.world);
        const white = painted(.{ 0.8, 0.78, 0.74 }, 0, 0.9);
        for ([_]f32{ 5, 19 }) |x| for (0..9) |index| {
            const pillar: Transform = .{ .position = math.vec3(x, 7, 3.5 + 8 * @as(f32, @floatFromInt(index))), .rotation = Transform.ident.rotation, .scale = math.vec3(1.1, 14, 1.1) };
            try stand(&live.world, "cylinder", pillar, white);
        };
        _ = try brightSky(&live.world, quality);
        const start = 76.0;
        live.from = alongHall(start);
        live.from.fov_y = math.toRadians(22);
        try live.rest();
        var light: [150][places.len]?f64 = undefined;
        for (&light, 1..) |*now, picture| {
            live.from = alongHall(start - @as(f32, @floatFromInt(picture)) * 1.4 / 60.0);
            live.from.fov_y = math.toRadians(22);
            try live.frames(1);
            const shown = try live.shown();
            defer allocator.free(shown);
            const seen = math.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / @as(f32, height)));
            for (now, places) |*one, place| one.* = if (placeOf(seen, width, height, place)) |at| channelOf(shown, width, at[0] - 1, at[1] - 1, 3, 3, 1) else null;
        }
        var most: f64 = 0;
        var where: [3]f32 = undefined;
        var when: usize = 0;
        for (light[20..], light[0 .. light.len - 20], 21..) |now, before, picture| for (now, before, places) |after, was, place| {
            const change = @abs((after orelse continue) - (was orelse continue));
            if (change <= most) continue;
            most = change;
            where = place;
            when = picture;
        };
        const said = "hall {s}: a place at its far end changes by {d:.1} in a third of a second, at {d:.1} {d:.1} {d:.1}, picture {d}\n";
        const told = .{ @tagName(quality), most, where[0], where[1], where[2], when };
        lab.say(said, told);
        if (most < 12) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "bounced_light: a long hall is lit evenly to its far end, and along its roof" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 320;
    const down = 180;
    var world = World.init(allocator);
    defer world.deinit();
    try longHall(&world);
    const sky = try brightSky(&world, .low);
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(12, 1.7, 76), math.vec3(12, 4, 20));
    view.fov_y = math.toRadians(65);
    view.far = 200;
    const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
    // With fewer its own grain is as large as what is looked for.
    const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 8192 });
    defer allocator.free(traced);
    const Limit = struct { quality: components.EnvironmentBouncedLight, mean: HallLight, one: HallLight };
    // The mean of all whichever rays meet the light first, and each alone, for that is what a player sees.
    const limits = [_]Limit{
        .{ .quality = .low, .mean = .{ .end = 49, .blue = 9, .roof = 27, .dark = 8 }, .one = .{ .end = 52, .blue = 10, .roof = 29, .dark = 10 } },
        .{ .quality = .medium, .mean = .{ .end = 42, .blue = 11, .roof = 19, .dark = 15 }, .one = .{ .end = 44, .blue = 12, .roof = 21, .dark = 19 } },
        .{ .quality = .high, .mean = .{ .end = 32, .blue = 10, .roof = 23, .dark = 6 }, .one = .{ .end = 35, .blue = 11, .roof = 25, .dark = 8 } },
    };
    var pictures: [limits.len][turned_by.len][]const u8 = @splat(@splat(&.{}));
    defer for (pictures) |of_one| for (of_one) |picture| allocator.free(picture);
    // The probes of another quality are made anew.
    for (turned_by, 0..) |rounds, index| for (limits, &pictures) |limit, *of_one| {
        renderer.bounced.turned = rounds;
        world.getComponentMut(sky, components.Environment).?.bounced_light = limit.quality;
        of_one[index] = try pixelsAt(&renderer, &world, view, across, down, null);
    };
    var good = true;
    for (limits, pictures) |limit, of_one| {
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "hall {s}", .{@tagName(limit.quality)}), across, down, &.{ of_one[0], traced });
        const mean: HallLight = .of(&of_one, traced, across, down, seen);
        var worst = mean;
        for (of_one) |picture| {
            const one: HallLight = .of(&.{picture}, traced, across, down, seen);
            worst = .{ .end = @max(worst.end, one.end), .blue = @max(worst.blue, one.blue), .roof = @max(worst.roof, one.roof), .dark = @max(worst.dark, one.dark) };
        }
        const said = "hall {s}: {s} its end wall {d:.1} lighter and {d:.1} bluer, its roof {d:.1} lighter along the walls, {d:.1} darker above the floor\n";
        for ([_]HallLight{ mean, worst }, [_]HallLight{ limit.mean, limit.one }, [_][]const u8{ "on average", "at worst" }) |light, most, which| {
            lab.say(said, .{ @tagName(limit.quality), which, light.end, light.blue, light.roof, light.dark });
            if (light.within(most)) continue;
            std.debug.print(said, .{ @tagName(limit.quality), which, light.end, light.blue, light.roof, light.dark });
            good = false;
        }
    }
    try testing.expect(good);
}

/// A shed 5 metres wide, 2.6 high and 10 deep in bright daylight, open in front, with walls so many metres thick. The
/// sun is on the outside of its back wall.
fn openShed(world: *World, thick: f32) !void {
    const paint = painted(.{ 0.42, 0.4, 0.34 }, 0, 0.95);
    const out = 2.5 + thick;
    try build(world, .{ -14, -0.3, -16 }, .{ 14, 0, 28 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    try build(world, .{ -out, 0, -10 - thick }, .{ -2.5, 2.6, 0.2 }, paint);
    try build(world, .{ 2.5, 0, -10 - thick }, .{ out, 2.6, 0.2 }, paint);
    try build(world, .{ -2.5, 0, -10 - thick }, .{ 2.5, 2.6, -10 }, paint);
    try build(world, .{ -out, 2.6, -10 - thick }, .{ out, 2.6 + thick, 0.2 }, paint);
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -35, 180), .{ 1, 0.92, 0.78 }, 20);
}

/// What stands before the back wall of a shed: a cupboard, a shelf and a ladder. Along the roof the wall is free.
fn fillShed(world: *World) !void {
    const wood = painted(.{ 0.5, 0.42, 0.34 }, 0, 0.95);
    try build(world, .{ -2.4, 0, -10 }, .{ -1.8, 2.1, -9.5 }, wood);
    for ([_]f32{ 0.5, 1, 1.5, 2 }) |high| try build(world, .{ 0.4, high, -10 }, .{ 1.6, high + 0.03, -9.65 }, wood);
    for ([_]f32{ 0.37, 1.6 }) |left| try build(world, .{ left, 0, -10 }, .{ left + 0.03, 2.1, -9.65 }, wood);
    for ([_]f32{ 1.9, 2.26 }) |left| try build(world, .{ left, 0, -9.8 }, .{ left + 0.04, 2.1, -9.76 }, wood);
    for (1..8) |rung| {
        const high = 0.28 * @as(f32, @floatFromInt(rung));
        try build(world, .{ 1.94, high, -9.79 }, .{ 2.26, high + 0.03, -9.77 }, wood);
    }
}

test "bounced_light: no daylight comes through the walls of a shed, however far off the camera is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 320;
    const down = 180;
    var good = true;
    for ([_]f32{ 0.1, 0.2, 0.2 }, [_]bool{ false, false, true }) |thick, filled| {
        var world = World.init(allocator);
        defer world.deinit();
        try openShed(&world, thick);
        if (filled) try fillShed(&world);
        const sky = try brightSky(&world, .low);
        for ([_]f32{ 13, 22, 30, 45 }) |far| {
            // Its back wall is always as large in the picture.
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.5, far - 10), math.vec3(0, 1.3, -10));
            view.fov_y = 2 * std.math.atan(1.9 / far);
            view.far = 200;
            const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 1024 });
            defer allocator.free(traced);
            for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
                // At `low` only the outermost grid is there from 27 metres on, whose probes stand 8 metres apart: none is in
                // the shed, and it is as light in there as without light that bounces.
                if (quality == .low and far > 27) continue;
                world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
                const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
                defer allocator.free(drawn);
                var name: [48]u8 = undefined;
                try lab.showPictures(try std.fmt.bufPrint(&name, "shed {d} {d} {s}{s}", .{ thick, far, @tagName(quality), if (filled) " filled" else "" }), across, down, &.{ drawn, traced });
                // The wall, up to a hand's breadth from its corners, or what of it is over the things.
                const wall = Apart.over(&.{drawn}, traced, across, .{ 45, 273 }, .{ 32, if (filled) 43 else 145 });
                // And the ladder with the wall behind it: its rails are a hand's breadth before it, and as dark.
                const ladder: Apart = if (filled) .over(&.{drawn}, traced, across, .{ 246, 272 }, .{ 50, 110 }) else .{};
                const said = "{s}shed with walls of {d:.1} m from {d} m, {s}: its back wall {d:.1} lighter, {d:.1} darker, {d:.1} bluer at most, its ladder {d:.1} lighter\n";
                const told = .{ if (filled) "filled " else "", thick, far, @tagName(quality), wall.lighter, wall.darker, wall.bluer, ladder.lighter };
                lab.say(said, told);
                // 30 is no slack: at `medium` it is 27 in the corner over the cupboard. One probe stands in the gap of
                // 10 cm between that and the side wall, learns too much light in there and gives it to the corner.
                // From 30 metres on the shed has one probe or two in it, none of them near the back wall: at `high` all of the
                // wall is 24 lighter, evenly, and a rail of the ladder is narrower than what a pixel of the light covers.
                const most: f64 = if (far > 27 or (filled and quality == .medium)) 30 else 24;
                const most_ladder: f64 = if (far > 27) 36 else 28;
                // 10 is for this case alone. At 13 metres the probes of `high` stand two metres apart there, and what one learns of a
                // wall is the light of the one spot right behind it. Here that spot lies in a compartment of the shelf, and the
                // free wall over the things gets the same: it is 3 to 7 darker all along, without an edge.
                const most_dark: f64 = if (filled and quality == .high and far == 13) 10 else 8;
                if (wall.lighter < most and wall.darker < most_dark and wall.bluer < 8 and ladder.lighter < most_ladder) continue;
                std.debug.print(said, told);
                good = false;
            }
        }
    }
    try testing.expect(good);
}

/// A room 5 metres wide, 2.6 high and 10 deep in bright daylight, with a door and no window, and a crate before its
/// back wall. The sun is on the outside of that.
fn darkRoom(world: *World) !void {
    const paint = painted(.{ 0.42, 0.4, 0.34 }, 0, 0.95);
    try build(world, .{ -14, -0.3, -16 }, .{ 16, 0, 28 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    try build(world, .{ 0, 0, -10.2 }, .{ 0.2, 2.6, 0 }, paint);
    try build(world, .{ 5, 0, -10.2 }, .{ 5.2, 2.6, 0 }, paint);
    try build(world, .{ 0.2, 0, -10.2 }, .{ 5, 2.6, -10 }, paint);
    try build(world, .{ 0, 2.6, -10.2 }, .{ 5.2, 2.8, 0 }, paint);
    try build(world, .{ 0.2, 0, -0.2 }, .{ 1.8, 2.6, 0 }, paint);
    try build(world, .{ 3.2, 0, -0.2 }, .{ 5, 2.6, 0 }, paint);
    try build(world, .{ 1.8, 1.9, -0.2 }, .{ 3.2, 2.6, 0 }, paint);
    try build(world, .{ 3.4, 0, -8 }, .{ 4.2, 0.8, -7.2 }, painted(.{ 0.5, 0.42, 0.34 }, 0, 0.95));
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -35, 180), .{ 1, 0.92, 0.78 }, 20);
}

/// A closed room 6 metres wide, 8 deep and 2.6 high with something bright on its floor, moved by `x` and `z`. Outside it
/// is dark: a probe out there brings none.
fn closedRoom(world: *World, x: f32, z: f32, level: components.EnvironmentBouncedLight) !void {
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(world, .{ x - 3, -0.3, z - 5 }, .{ x + 3, 0, z + 3 }, painted(.{ 0.5, 0.42, 0.34 }, 0, 0.95));
    try build(world, .{ x - 3.2, 0, z - 5.2 }, .{ x - 3, 2.6, z + 3.2 }, white);
    try build(world, .{ x + 3, 0, z - 5.2 }, .{ x + 3.2, 2.6, z + 3.2 }, white);
    try build(world, .{ x - 3, 0, z - 5.2 }, .{ x + 3, 2.6, z - 5 }, white);
    try build(world, .{ x - 3, 0, z + 3 }, .{ x + 3, 2.6, z + 3.2 }, white);
    try build(world, .{ x - 3.2, 2.6, z - 5.2 }, .{ x + 3.2, 2.8, z + 3.2 }, white);
    var bright = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    bright.emissive = .{ 0.35, 0.6, 1, 1 };
    bright.emissive_strength = 3;
    try build(world, .{ x - 1.6, 0, z - 3.6 }, .{ x + 1.6, 0.04, z - 0.4 }, bright);
    const sky = world.getComponentMut(try brightSky(world, level), components.Environment).?;
    sky.zenith_color = .{ 0, 0, 0, 1 };
    sky.horizon_color = sky.zenith_color;
    sky.ground_color = sky.zenith_color;
}

test "bounced_light: in a closed room with something bright on its floor no corner is darker than the wall beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 320;
    const down = 180;
    var good = true;
    // Where the room stands among the probes, which are a metre apart at `low` and 0.75 at `medium`.
    for ([_]components.EnvironmentBouncedLight{ .low, .medium }) |level| for ([_][2]f32{ .{ 0, 0 }, .{ 0.25, 0.5 }, .{ 0.5, 0.75 } }) |by| {
        var world = World.init(allocator);
        defer world.deinit();
        const x = by[0];
        const z = by[1];
        try closedRoom(&world, x, z, level);
        // The back wall from 7.4 metres, 50 pixels a metre.
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(x, 1.3, z + 2.4), math.vec3(x, 1.3, z - 5));
        view.fov_y = 2 * std.math.atan(@as(f32, 1.8 / 7.4));
        const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
        defer allocator.free(drawn);
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "bright floor {t} {d} {d}", .{ level, x, z }), across, down, &.{drawn});
        for ([_][2]usize{ .{ 12, 40 }, .{ 303, 275 } }, [_][]const u8{ "left", "right" }) |columns, side| {
            for ([_]usize{ 27, 148 }, [_][]const u8{ "upper", "lower" }) |row, end| {
                const corner = channelOf(drawn, across, columns[0], row, 5, 5, 1);
                const beside = channelOf(drawn, across, columns[1], row, 5, 5, 1);
                const said = "bright floor, {t}, room at {d} {d}: its {s} {s} corner {d:.0}, the wall beside it {d:.0}\n";
                const told = .{ level, x, z, end, side, corner, beside };
                lab.say(said, told);
                if (@abs(corner - beside) < 15) continue;
                std.debug.print(said, told);
                good = false;
            }
        }
    };
    try testing.expect(good);
}

/// How the corners of a closed room are looked at: from where in it, how many degrees the picture shows from top to
/// bottom, and how far past the corner who looks aims, in metres.
const CornerLook = struct {
    levels: []const components.EnvironmentBouncedLight,
    from: [3]f32,
    high: f32,
    size: [2]u32,
    past: f32 = 0,
};

/// Whether all four corners of its back wall are as light as the wall half a metre beside them, with the room at three
/// places among the probes. The corner itself is a little darker: up to 14 of 255. At the floor, where what glows lies flat, a
/// traced picture has it 25 darker.
fn cornersAreClean(look: CornerLook) !bool {
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = look.size[0];
    const down = look.size[1];
    var good = true;
    for (look.levels) |level| for ([_][2]f32{ .{ 0, 0 }, .{ 0.25, 0.5 }, .{ 0.75, 0.5 } }) |by| {
        var world = World.init(allocator);
        defer world.deinit();
        const x = by[0];
        const z = by[1];
        try closedRoom(&world, x, z, level);
        for ([_]f32{ -1, 1 }) |side| for ([_]f32{ 0, 2.6 }) |up| {
            const eye = math.vec3(x + side * look.from[0], look.from[1], z + look.from[2]);
            var view: world_renderer.EntityCamera = .lookingAt(eye, math.vec3(x + side * (3 + look.past), up, z - 5));
            view.fov_y = math.toRadians(look.high);
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            var name: [64]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "corner {t} {d} {d} {d} {d} side {d} up {d}", .{ level, x, z, look.high, look.past, side, up }), across, down, &.{drawn});
            // How far to the side of the picture's middle the corner is, by the turn from where who looks aims.
            const ahead = look.from[2] + 5;
            const turn = std.math.atan2(3 - look.from[0], ahead) - std.math.atan2(3 + look.past - look.from[0], ahead);
            const pixels = @as(f32, @floatFromInt(down)) * 0.5 / @tan(view.fov_y * 0.5);
            const column: usize = @intFromFloat(@as(f32, @floatFromInt(across / 2)) + side * @tan(turn) * pixels);
            const row = down / 2;
            const corner = channelOf(drawn, across, if (side < 0) column + 2 else column - 7, if (up > 0) row + 2 else row - 7, 5, 5, 1);
            const beside = channelOf(drawn, across, if (side < 0) column + 35 else column - 40, if (up > 0) row + 25 else row - 30, 5, 5, 1);
            const said = "a corner, {t}, room at {d} {d}, {d} degrees, aimed {d} m past it, side {d}, {d} m up: {d:.0}, the wall beside it {d:.0}\n";
            const told = .{ level, x, z, look.high, look.past, side, up, corner, beside };
            lab.say(said, told);
            if (corner - beside < 18 and beside - corner < @as(f32, if (up > 0) 18 else 28)) continue;
            std.debug.print(said, told);
            good = false;
        };
    };
    return good;
}

test "bounced_light: from across a closed room and from near by no corner of it has a dark speck" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const across = try cornersAreClean(.{ .levels = &.{.high}, .from = .{ 1.8, 1.65, 2.4 }, .high = 17, .size = .{ 320, 180 } });
    // At `low` the grid whose probes stand a metre apart is right before who looks.
    const near = try cornersAreClean(.{ .levels = &.{.low}, .from = .{ 1.35, 1.4, -3.2 }, .high = 45, .size = .{ 640, 360 } });
    try testing.expect(across and near);
}

test "bounced_light: through a scope and at the edge of the picture no corner of a closed room has a dark speck" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const all = &.{ .low, .medium, .high };
    // A metre of the wall is more than the picture shows.
    const scope = try cornersAreClean(.{ .levels = all, .from = .{ 1.8, 1.65, 2.4 }, .high = 8.5, .size = .{ 160, 90 } });
    // And here two thirds of a metre are between the corner and the picture's edge.
    const edge = try cornersAreClean(.{ .levels = all, .from = .{ 1.8, 1.65, 2.4 }, .high = 17, .size = .{ 320, 180 }, .past = 1.4 });
    try testing.expect(scope and edge);
}

test "bounced_light: at night a lit sign leaves no stain on the wall above it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 1280;
    const down = 720;
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(1.6, 1.65, 0.5), math.vec3(-0.4, 1.6, -5));
    view.fov_y = math.toRadians(65);
    const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
    var good = true;
    for ([_]f32{ 2.6, 4 }) |up| {
        var world = World.init(allocator);
        defer world.deinit();
        // The wall stands in the open, with the sky over its edge.
        try build(&world, .{ -15, -0.3, -15 }, .{ 15, 0, 15 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
        try build(&world, .{ -6, 0, -6 }, .{ 6, 5, -5 }, painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95));
        var sign = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
        sign.emissive = .{ 1, 0.3, 0.25, 1 };
        sign.emissive_strength = 10;
        try build(&world, .{ -1.2, up - 0.15, -4.98 }, .{ 0, up + 0.15, -4.9 }, sign);
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.011, 0.017, 0.034, 1 }, .horizon_color = .{ 0.03, 0.034, 0.04, 1 }, .ground_color = .{ 0.009, 0.0084, 0.0072, 1 } });
        const eye = try world.createEntity();
        try world.setComponent(eye, components.PostProcess, .{ .exposure = 2 });
        world.getComponentMut(sky, components.Environment).?.bounced_light = .high;
        const finest = try pixelsAt(&renderer, &world, view, across, down, null);
        defer allocator.free(finest);
        for ([_]components.EnvironmentBouncedLight{ .low, .medium }) |quality| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            var name: [32]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "sign {d} {s}", .{ up, @tagName(quality) }), across, down, &.{ drawn, finest });
            // The farther over the sign the darker is the wall, and never by a hard edge: how much lighter it is 20 cm
            // higher, and how much darker than with the finest probes.
            var lighter: f64 = 0;
            var darker: f64 = 0;
            for (0..17) |column| for (0..23) |row| {
                const place: [2]f32 = .{ -3 + 0.25 * @as(f32, @floatFromInt(column)), up + 0.5 + 0.1 * @as(f32, @floatFromInt(row)) };
                if (place[1] > 4.85) break;
                const below = placeOf(seen, across, down, .{ place[0], place[1] - 0.2, -5 }) orelse continue;
                const at = placeOf(seen, across, down, .{ place[0], place[1], -5 }) orelse continue;
                const here = channelOf(drawn, across, at[0] - 2, at[1] - 2, 5, 5, 0);
                lighter = @max(lighter, here - channelOf(drawn, across, below[0] - 2, below[1] - 2, 5, 5, 0));
                darker = @max(darker, channelOf(finest, across, at[0] - 2, at[1] - 2, 5, 5, 0) - here);
            };
            const said = "sign at {d} m, {s}: the wall over it is up to {d:.1} lighter 20 cm higher, and {d:.1} darker than at `high`\n";
            const told = .{ up, @tagName(quality), lighter, darker };
            lab.say(said, told);
            // `medium` with its longer steps has less light close over a sign that hangs high, with a soft edge: 81.
            const least: f64 = if (up > 3 and quality == .low) 255 else 100;
            if (lighter < 5 and darker < least) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

/// A closed corridor 2.4 metres wide and 46 long that ends at z = -43, with white panels under its ceiling. All that is
/// outside is red.
fn closedCorridor(world: *World) !@import("../ecs/sparse_set.zig").Entity {
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(world, .{ -1.2, -0.2, -43 }, .{ 1.2, 0, 3 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    try build(world, .{ -1.4, 0, -43 }, .{ -1.2, 2.6, 3 }, white);
    try build(world, .{ 1.2, 0, -43 }, .{ 1.4, 2.6, 3 }, white);
    try build(world, .{ -1.4, 2.6, -43 }, .{ 1.4, 2.8, 3 }, white);
    for ([_]f32{ -43.2, 3 }) |z| try build(world, .{ -1.4, -0.2, z }, .{ 1.4, 2.8, z + 0.2 }, white);
    var panel = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    panel.emissive = .{ 1, 0.97, 0.9, 1 };
    panel.emissive_strength = 10;
    for (0..15) |index| {
        const z = 1.5 - 3 * @as(f32, @floatFromInt(index));
        try build(world, .{ -0.3, 2.58, z - 0.3 }, .{ 0.3, 2.6, z + 0.3 }, panel);
    }
    return try redOutside(world, 1.2);
}

test "bounced_light: the far wall of a closed corridor has the light in there, and none from outside" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const sky = try closedCorridor(&world);
    const across = 640;
    const down = 360;
    const wall = math.vec3(0, 1.4, -43);
    const traced = try pixelsAt(&renderer, &world, .lookingAt(math.vec3(0.2, 1.65, -33), wall), across, down, .{ .samples = 256 });
    defer allocator.free(traced);
    const lit = channelOf(traced, across, across / 2 - 8, down / 2 - 8, 16, 16, 1);
    var good = true;
    // From 14 metres on at `low` the wall lies in a grid of which no probe stands inside, from 30 on at every level.
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| for ([_]f32{ 6, 10, 14, 18, 24, 30, 40 }) |far| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0.2, 1.65, far - 43), wall);
        view.fov_y = math.toRadians(65);
        const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
        defer allocator.free(drawn);
        const green = channelOf(drawn, across, across / 2 - 2, down / 2 - 2, 4, 4, 1);
        const redder = channelOf(drawn, across, across / 2 - 2, down / 2 - 2, 4, 4, 0) - green;
        const said = "corridor, {t}, from {d} m: its far wall {d:.0}, traced {d:.0}, {d:.0} redder than green\n";
        const told = .{ quality, far, green, lit, redder };
        lab.say(said, told);
        if (green > lit * 0.75 and redder < 25) continue;
        std.debug.print(said, told);
        good = false;
    };
    try testing.expect(good);
}

/// What is seen of a wall past a corner, a door's frame, and the wall above what stands before it is a strip narrower than a
/// metre. How much redder than green the light is there, on the mean and at worst: red is only outside.
const Strip = struct {
    sum: f64 = 0,
    worst: f64 = -255,
    dark: f64 = 255,
    count: f64 = 0,

    fn add(self: *Strip, drawn: []const u8, across: usize, down: usize, seen: math.Mat, place: [3]f32) void {
        const at = placeOf(seen, across, down, place) orelse return;
        const green = channelOf(drawn, across, at[0], at[1], 1, 1, 1);
        const redder = channelOf(drawn, across, at[0], at[1], 1, 1, 0) - green;
        self.sum += @max(redder, 0);
        self.worst = @max(self.worst, redder);
        self.dark = @min(self.dark, green);
        self.count += 1;
    }
};

test "bounced_light: past the corner of a closed corridor and round its doors no light comes from outside" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 1280;
    const down = 720;
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    var good = true;
    for ([_]bool{ false, true }) |doors| {
        var world = World.init(allocator);
        defer world.deinit();
        const sky = if (doors) try closedCorridor(&world) else try crossedCorridor(&world);
        if (doors) for (0..5) |index| {
            const z = -7 - 4 * @as(f32, @floatFromInt(index));
            for ([_]f32{ -1.2, 0.9 }) |x| try build(&world, .{ x, 0, z - 0.1 }, .{ x + 0.3, 2.2, z + 0.1 }, white);
            try build(&world, .{ -1.2, 2.2, z - 0.1 }, .{ 1.2, 2.6, z + 0.1 }, white);
        };
        for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| for ([_]f32{ 2, -3 }) |stands| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0.2, 1.65, stands), math.vec3(0, 1.4, -43));
            view.fov_y = math.toRadians(65);
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
            var strip: Strip = .{};
            if (doors) {
                for (0..5) |index| for ([_]f32{ -1.05, 1.05 }) |x| for ([_]f32{ 0.1, 0.5, 1.2, 1.9 }) |y| {
                    strip.add(drawn, across, down, seen, .{ x, y, -6.9 - 4 * @as(f32, @floatFromInt(index)) });
                };
            } else for ([_]f32{ 0.3, 0.8, 1.3, 1.8, 2.3 }) |y| strip.add(drawn, across, down, seen, .{ -1.28, y, -21.2 });
            const said = "{s}, {t}, from {d}: {d:.1} redder than green on average, {d:.0} at worst, darkest {d:.0}\n";
            const told = .{ if (doors) "door frames" else "past the corner", quality, stands, strip.sum / strip.count, strip.worst, strip.dark };
            lab.say(said, told);
            // From 23 metres off the strip past the corner is still a little pink at `low`. It was all red.
            if (strip.sum / strip.count < 40 and strip.worst < 100 and strip.dark > 80) continue;
            std.debug.print(said, told);
            good = false;
        };
    }
    try testing.expect(good);
}

/// A corridor as `closedCorridor`, with another across it from 18.8 metres on, 2.4 wide too and lit as well.
fn crossedCorridor(world: *World) !@import("../ecs/sparse_set.zig").Entity {
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    const grey = painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95);
    try build(world, .{ -1.4, -0.2, -43 }, .{ 1.4, 0, 3 }, grey);
    try build(world, .{ -1.4, 2.6, -43 }, .{ 1.4, 2.8, 3 }, white);
    for ([_]f32{ -43.2, 3 }) |z| try build(world, .{ -1.4, -0.2, z }, .{ 1.4, 2.8, z + 0.2 }, white);
    for ([_]f32{ -1.4, 1.2 }) |x| {
        try build(world, .{ x, 0, -43 }, .{ x + 0.2, 2.6, -21.2 }, white);
        try build(world, .{ x, 0, -18.8 }, .{ x + 0.2, 2.6, 3 }, white);
    }
    for ([_][2]f32{ .{ -12, -1.4 }, .{ 1.4, 12 } }) |x| {
        try build(world, .{ x[0], -0.2, -21.4 }, .{ x[1], 0, -18.6 }, grey);
        try build(world, .{ x[0], 2.6, -21.4 }, .{ x[1], 2.8, -18.6 }, white);
        try build(world, .{ x[0], 0, -21.4 }, .{ x[1], 2.6, -21.2 }, white);
        try build(world, .{ x[0], 0, -18.8 }, .{ x[1], 2.6, -18.6 }, white);
    }
    for ([_]f32{ -12.2, 12 }) |x| try build(world, .{ x, -0.2, -21.4 }, .{ x + 0.2, 2.8, -18.6 }, white);
    var panel = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    panel.emissive = .{ 1, 1, 1, 1 };
    panel.emissive_strength = 10;
    for (0..15) |index| {
        const z = 1.5 - 3 * @as(f32, @floatFromInt(index));
        try build(world, .{ -0.3, 2.58, z - 0.3 }, .{ 0.3, 2.6, z + 0.3 }, panel);
    }
    for ([_]f32{ -9.5, -6.5, -3.5, 3.5, 6.5, 9.5 }) |x| try build(world, .{ x - 0.3, 2.58, -20.3 }, .{ x + 0.3, 2.6, -19.7 }, panel);
    return try redOutside(world, 1.2);
}

/// A sky of nothing but red: what of it is seen indoors came through a wall.
fn redOutside(world: *World, exposure: f32) !@import("../ecs/sparse_set.zig").Entity {
    const eye = try world.createEntity();
    try world.setComponent(eye, components.PostProcess, .{ .exposure = exposure });
    const sky = try world.createEntity();
    const red: [4]f32 = .{ 1, 0, 0, 1 };
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = red, .horizon_color = red, .ground_color = red });
    return sky;
}

test "bounced_light: above the racks of a closed hall the wall and the roof have the light in there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const grey = painted(.{ 0.55, 0.56, 0.58 }, 0, 0.95);
    const end = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(&world, .{ -12.2, -0.2, -100.2 }, .{ 12.2, 0, 4.2 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    try build(&world, .{ -12.2, 8, -100.2 }, .{ 12.2, 8.2, 4.2 }, grey);
    for ([_]f32{ -12.2, 12 }) |x| try build(&world, .{ x, 0, -100.2 }, .{ x + 0.2, 8, 4.2 }, grey);
    for ([_]f32{ -100.2, 4 }) |z| try build(&world, .{ -12, 0, z }, .{ 12, 8, z + 0.2 }, end);
    var panel = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    panel.emissive = .{ 1, 0.95, 0.85, 1 };
    panel.emissive_strength = 12;
    for (0..10) |index| for ([_]f32{ -6, 6 }) |x| {
        const z = -5 - 10 * @as(f32, @floatFromInt(index));
        try build(&world, .{ x - 0.8, 7.58, z - 0.8 }, .{ x + 0.8, 7.62, z + 0.8 }, panel);
    };
    for (0..9) |index| for ([_]f32{ -9, 0, 9 }) |x| {
        const z = -11 - 10 * @as(f32, @floatFromInt(index));
        try build(&world, .{ x - 0.6, 0, z - 3 }, .{ x + 0.6, 4.48, z + 3 }, painted(.{ 0.25, 0.32, 0.5 }, 0, 0.95));
    };
    const eye = try world.createEntity();
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 1.3 });
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{
        .sky = .gradient,
        .zenith_color = .{ 0.011, 0.017, 0.034, 1 },
        .horizon_color = .{ 0.03, 0.034, 0.04, 1 },
        .ground_color = .{ 0.009, 0.0084, 0.0072, 1 },
    });
    const across = 640;
    const down = 360;
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(4.5, 1.65, 2), math.vec3(4.5, 1.63, -98));
    view.fov_y = math.toRadians(45);
    view.far = 200;
    const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
    const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 1024 });
    defer allocator.free(traced);
    // On the wall and on the roof beside it.
    const beside = [_][2]f32{ .{ 12, 6.2 }, .{ 12, 6.6 }, .{ 12, 7 }, .{ 12, 7.4 }, .{ 12, 7.8 }, .{ 11.5, 8 }, .{ 11, 8 }, .{ 10.5, 8 }, .{ 10, 8 }, .{ 9.5, 8 } };
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
        defer allocator.free(drawn);
        var least: f64 = 1;
        var where: [3]f32 = undefined;
        for (0..60) |index| {
            const z = -8 - 0.75 * @as(f32, @floatFromInt(index));
            for (beside) |side| {
                const place: [3]f32 = .{ side[0], side[1], z };
                const at = placeOf(seen, across, down, place) orelse continue;
                const share = brightness(drawn, across, at) / brightness(traced, across, at);
                if (share >= least) continue;
                least = share;
                where = place;
            }
        }
        const said = "above the racks, {t}: the darkest place has {d:.2} of the traced light, at {any}\n";
        lab.say(said, .{ quality, least, where });
        // The roof far off has a grey spot of a fifth: there the nearest probes stand behind the racks.
        if (least > 1.0 / 6.0) continue;
        std.debug.print(said, .{ quality, least, where });
        good = false;
    }
    // The night outside isn't black. What comes in from there shows when it is red.
    const night = world.getComponentMut(sky, components.Environment).?;
    night.zenith_color = .{ 1, 0, 0, 1 };
    night.horizon_color = night.zenith_color;
    night.ground_color = night.zenith_color;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
        defer allocator.free(drawn);
        var strip: Strip = .{};
        for (0..40) |index| for (beside) |side| {
            strip.add(drawn, across, down, seen, .{ side[0], side[1], -8 - 0.75 * @as(f32, @floatFromInt(index)) });
        };
        const said = "above the racks, {t}: {d:.1} redder than green on average, {d:.0} at worst\n";
        const told = .{ quality, strip.sum / strip.count, strip.worst };
        lab.say(said, told);
        if (strip.sum / strip.count < 4 and strip.worst < 80) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// How much light the nine pixels round one show, not how light they look.
fn brightness(picture: []const u8, across: usize, at: [2]usize) f64 {
    var sum: f64 = 0;
    for (0..3) |channel| for (0..3) |row| for (0..3) |column| {
        const shown: f64 = @floatFromInt(picture[((at[1] + row - 1) * across + at[0] + column - 1) * 4 + channel]);
        sum += std.math.pow(f64, shown / 255, 2.2);
    };
    return sum;
}

test "bounced_light: through its door a dark room has none of the day in its corners, however far off the camera is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try darkRoom(&world);
    const sky = try brightSky(&world, .low);
    const across = 320;
    const down = 180;
    var good = true;
    for ([_]f32{ 13, 22 }) |far| {
        // Its back wall is always as large in the picture: 60 pixels a metre.
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(2.5, 1.2, far - 10), math.vec3(2.5, 1.2, -10));
        view.fov_y = 2 * std.math.atan(1.5 / far);
        view.far = 200;
        const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 4096 });
        defer allocator.free(traced);
        for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            var name: [48]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "dark room {d} {s}", .{ far, @tagName(quality) }), across, down, &.{ drawn, traced });
            // What the door shows of the wall over the crate, up to 10 cm from the corners, and beside its foot.
            const over: Apart = if (far < 20) .over(&.{drawn}, traced, across, .{ 40, 301 }, .{ 15, 100 }) else .over(&.{drawn}, traced, across, .{ 88, 230 }, .{ 20, 100 });
            const foot = Apart.over(&.{drawn}, traced, across, .{ 180, 206 }, .{ 120, 156 });
            const said = "dark room from {d} m, {s}: its back wall {d:.1} lighter, {d:.1} bluer, beside the crate's foot {d:.1} lighter\n";
            const told = .{ far, @tagName(quality), over.lighter, over.bluer, foot.lighter };
            lab.say(said, told);
            if (over.lighter < 16 and over.bluer < 8 and foot.lighter < 10) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

fn meanOf(numbers: []const f64) f64 {
    var sum: f64 = 0;
    for (numbers) |number| sum += number;
    return sum / @as(f64, @floatFromInt(numbers.len));
}

/// The pixel that shows a place, twelve or more from the picture's edge.
fn placeOf(seen: math.Mat, across: usize, down: usize, place: [3]f32) ?[2]usize {
    const clip = math.mul(math.vec4(place[0], place[1], place[2], 1), seen);
    const x = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(across));
    const y = (0.5 - clip[1] / clip[3] * 0.5) * @as(f32, @floatFromInt(down));
    if (clip[3] <= 0 or @min(x, y) < 12 or x > @as(f32, @floatFromInt(across)) - 12 or y > @as(f32, @floatFromInt(down)) - 12) return null;
    return .{ @intFromFloat(x), @intFromFloat(y) };
}

fn greenOf(picture: []const u8, across: usize, x: usize, y: usize, wide: usize, high: usize) f64 {
    return channelOf(picture, across, x, y, wide, high, 1);
}

/// The mean of one channel over a rectangle that begins at a pixel.
fn channelOf(picture: []const u8, across: usize, x: usize, y: usize, wide: usize, high: usize, channel: usize) f64 {
    var sum: f64 = 0;
    for (y..y + high) |row| for (x..x + wide) |column| {
        sum += @floatFromInt(picture[(row * across + column) * 4 + channel]);
    };
    return sum / @as(f64, @floatFromInt(wide * high));
}

/// Which rays meet the light first, for a test that has to hold whatever they meet by chance.
const turned_by = [_]u16{ 0, 331, 662, 993, 1324, 1655, 1986, 2317 };

test "bounced_light: beside a window's edge the wall has the light that is there, whichever rays met it first" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 320;
    const down = 180;
    var world = World.init(allocator);
    defer world.deinit();
    const white = painted(.{ 0.9, 0.92, 0.92 }, 0, 0.9);
    try build(&world, .{ -0.25, -0.25, -0.25 }, .{ 3.25, 0, 2.85 }, painted(.{ 0.2, 0.22, 0.24 }, 0, 0.9));
    try build(&world, .{ -0.25, 2.5, -0.25 }, .{ 3.25, 2.75, 2.85 }, white);
    // The window's edge is at 1.7, and at 1.69 stands a probe, a hand's breadth into the room.
    try build(&world, .{ -0.25, 0, -0.25 }, .{ 0, 2.5, 1 }, white);
    try build(&world, .{ -0.25, 0, 1 }, .{ 0, 1.3, 1.7 }, white);
    try build(&world, .{ -0.25, 2.1, 1 }, .{ 0, 2.5, 1.7 }, white);
    try build(&world, .{ -0.25, 0, 1.7 }, .{ 0, 2.5, 2.85 }, white);
    try build(&world, .{ 3, 0, -0.25 }, .{ 3.25, 2.5, 2.85 }, white);
    try build(&world, .{ -0.25, 0, -0.25 }, .{ 3, 2.5, 0 }, white);
    try build(&world, .{ -0.25, 0, 2.6 }, .{ 3, 2.5, 2.85 }, white);
    try shine(&world, .directional, .{ .position = math.vec3(0, 20, 0), .rotation = .{ -0.21985, -0.71985, -0.262, 0.60402 }, .scale = Transform.ident.scale }, .{ 1, 0.92, 0.78 }, 20);
    _ = try brightSky(&world, .high);
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(2.2, 1.5, 1.4), math.vec3(0, 1.6, 1.9));
    view.fov_y = math.toRadians(60);
    const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
    const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 512 });
    defer allocator.free(traced);
    const place = placeOf(seen, across, down, .{ 0, 1.64, 1.76 }).?;
    const right = greenOf(traced, across, place[0] - 2, place[1] - 2, 5, 5);
    var lights: [turned_by.len]f64 = undefined;
    for (&lights, turned_by) |*light, turned| {
        // Another renderer has other probes.
        var other = try newRenderer();
        defer other.deinit();
        other.bounced.turned = turned;
        const drawn = try pixelsAt(&other, &world, view, across, down, null);
        defer allocator.free(drawn);
        light.* = greenOf(drawn, across, place[0] - 2, place[1] - 2, 5, 5);
        if (turned == 0) try lab.showPictures("beside a window", across, down, &.{ drawn, traced });
    }
    const ends = std.mem.minMax(f64, &lights);
    lab.say("beside a window's edge: {d:.0} to {d:.0}, traced {d:.0}\n", .{ ends[0], ends[1], right });
    errdefer std.debug.print("beside a window's edge: {d:.0} to {d:.0}, traced {d:.0}\n", .{ ends[0], ends[1], right });
    // Where the first rays decided it, it was 100 to 160.
    try testing.expect(ends[1] - ends[0] < 12);
    try testing.expect(@max(@abs(ends[0] - right), @abs(ends[1] - right)) < 25);
}

/// A room four metres wide and deep with a door in the wall at x = 0, which stands ajar: outwards, into the sun.
const openDoor = struct {
    const at = [3]f32{ -0.265, 1.02, 1.618 };
    const sides = [3]f32{ 0.03, 2.03, 0.88 };
    const turned: f32 = -22;

    fn put(world: *World) !void {
        const white = painted(.{ 0.8, 0.78, 0.72 }, 0, 0.9);
        const thick = 0.25;
        const far = 4 + thick;
        for ([_][2][3]f32{
            .{ .{ -thick, -thick, -thick }, .{ far, 0, far } },
            .{ .{ -thick, 2.7, -thick }, .{ far, 2.7 + thick, far } },
            .{ .{ -thick, 0, -thick }, .{ 0, 2.7, 1.2 } },
            .{ .{ -thick, 2.05, 1.2 }, .{ 0, 2.7, 2.1 } },
            .{ .{ -thick, 0, 2.1 }, .{ 0, 2.7, far } },
            .{ .{ 4, 0, -thick }, .{ far, 2.7, far } },
            .{ .{ 0, 0, -thick }, .{ 4, 2.7, 0 } },
            .{ .{ 0, 0, 4 }, .{ 4, 2.7, far } },
            .{ .{ -20, -0.26, -13 }, .{ -0.3, -0.01, 17 } },
        }) |box| try build(world, box[0], box[1], white);
        const turns = Transform.ident.withRotation(math.vec3_up, math.toRadians(turned));
        try stand(world, "cube", .{ .position = math.vec3(at[0], at[1], at[2]), .rotation = turns.rotation, .scale = math.vec3(sides[0], sides[1], sides[2]) }, painted(.{ 0.15, 0.42, 0.28 }, 0, 0.6));
        try shine(world, .directional, aimed(.{ 0, 0, 0 }, -35, 300), .{ 1, 0.92, 0.8 }, 20);
    }

    /// A place on its inner face, `along` from its middle and `up` from the floor.
    fn on(along: f32, up: f32) [3]f32 {
        const turn = math.toRadians(turned);
        const out = sides[0] / 2;
        return .{ at[0] + out * @cos(turn) + along * @sin(turn), up, at[2] - out * @sin(turn) + along * @cos(turn) };
    }
};

test "bounced_light: a door that stands open into the sun is no lighter inside than it should be, nor is its frame patched" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 640;
    const down = 720;
    const aspect = @as(f32, across) / @as(f32, down);
    var world = World.init(allocator);
    defer world.deinit();
    try openDoor.put(&world);
    const sky = try brightSky(&world, .high);
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(1.2, 1.5, 1.2), math.vec3(-0.1, 1.1, 1.7));
    view.fov_y = math.toRadians(65);
    const seen = math.mul(view.viewMatrix(), view.projectionMatrix(aspect));
    const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 256 });
    defer allocator.free(traced);
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
        defer allocator.free(drawn);
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "open door {s}", .{@tagName(quality)}), across, down, &.{ drawn, traced });
        var brighter: f64 = -255;
        for ([_]f32{ 0.7, 1.1, 1.5 }) |up| for (0..12) |step| {
            const along = openDoor.sides[2] * ((@as(f32, @floatFromInt(step)) + 0.5) / 12 - 0.5);
            const place = placeOf(seen, across, down, openDoor.on(along, up)).?;
            brighter = @max(brighter, greenOf(drawn, across, place[0] - 4, place[1] - 12, 8, 24) - greenOf(traced, across, place[0] - 4, place[1] - 12, 8, 24));
        };
        // Up the end of the wall beside it: how much lighter or darker a small place is than what is above and below.
        var patch: f64 = 0;
        for ([_]f32{ -0.24, -0.21, -0.18, -0.15, -0.12, -0.09, -0.06, -0.03 }) |x| {
            var line: [72]f64 = undefined;
            for (&line, 0..) |*light, step| {
                const place = placeOf(seen, across, down, .{ x, 0.5 + 1.42 * @as(f32, @floatFromInt(step)) / line.len, 2.1 }).?;
                light.* = greenOf(drawn, across, place[0] - 1, place[1] - 1, 3, 3);
            }
            for (12..line.len - 1) |step| patch = @max(patch, @abs(meanOf(line[step - 1 ..][0..3]) - meanOf(line[step - 12 .. @min(step + 13, line.len)])));
        }
        lab.say("open door {s}: {d:.1} lighter at most than traced; a patch of {d:.1}\n", .{ @tagName(quality), brighter, patch });
        errdefer std.debug.print("open door {s}: {d:.1} lighter at most than traced; a patch of {d:.1}\n", .{ @tagName(quality), brighter, patch });
        try testing.expect(brighter < 70);
        try testing.expect(patch < 8);
    }
}

test "bounced_light: the leaf of a door ajar, seen from inside, is lit evenly from its foot to its top" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 480;
    const down = 480;
    var world = World.init(allocator);
    defer world.deinit();
    try openDoor.put(&world);
    _ = try brightSky(&world, .medium);
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(2.8, 1.5, 3.2), math.vec3(-0.2, 1.05, 1.5));
    view.fov_y = math.toRadians(60);
    const seen = math.mul(view.viewMatrix(), view.projectionMatrix(1));
    const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 256 });
    defer allocator.free(traced);
    const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
    defer allocator.free(drawn);
    try lab.showPictures("a leaf from inside", across, down, &.{ drawn, traced });
    // Up twelve lines on it: how far the lightest place is from the darkest. A place as far off the leaf as its
    // probes see well, but no nearer to who looks, is one step before what stands in the way for some and past it for others.
    var uneven: [2]f64 = @splat(0);
    for (0..12) |line| {
        const along = openDoor.sides[2] * ((@as(f32, @floatFromInt(line)) + 0.5) / 12 - 0.5);
        for (&uneven, [_][]const u8{ drawn, traced }) |*most, picture| {
            var ends = [2]f64{ 255, 0 };
            for (0..40) |step| {
                const place = placeOf(seen, across, down, openDoor.on(along, 0.3 + 1.4 * @as(f32, @floatFromInt(step)) / 39)).?;
                const light = greenOf(picture, across, place[0] - 1, place[1] - 2, 3, 5);
                ends = .{ @min(ends[0], light), @max(ends[1], light) };
            }
            most.* = @max(most.*, ends[1] - ends[0]);
        }
    }
    lab.say("a door's leaf from inside: up a line its light goes by {d:.1} at most, traced by {d:.1}\n", .{ uneven[0], uneven[1] });
    errdefer std.debug.print("a door's leaf from inside: up a line its light goes by {d:.1} at most, traced by {d:.1}\n", .{ uneven[0], uneven[1] });
    try testing.expect(uneven[0] < uneven[1] + 25);
}

test "bounced_light: in a closed room the day shows nowhere beside the light of its own lamp" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 96;
    const down = 64;
    const square = 4;
    var worst: f64 = 0;
    for (platforms, 0..) |platform, index| {
        var world = World.init(allocator);
        defer world.deinit();
        const left = 0.37 * @as(f32, @floatFromInt(index));
        const top = platform.top;
        try closedBox(&world, left, top, 1.2);
        for (world.entitiesWith(components.LightComponent)) |lamp| world.getComponentMut(lamp, components.LightComponent).?.intensity = 0.1;
        const sky = try brightSky(&world, .off);
        const day = world.getComponent(sky, components.Environment).?.*;
        for (platforms) |tried| for (box_looks) |look| {
            var pictures: [2][]u8 = undefined;
            for (&pictures, [_]f32{ 1, 0 }) |*picture, light| {
                var environment = day;
                environment.bounced_light = tried.quality;
                for ([_]*math.Vec{ &environment.zenith_color, &environment.horizon_color, &environment.ground_color }) |colour| colour.* *= @splat(light);
                world.getComponentMut(sky, components.Environment).?.* = environment;
                picture.* = try pixelsAt(&renderer, &world, boxView(left, top, look), across, down, null);
            }
            defer for (pictures) |picture| allocator.free(picture);
            var brighter: f64 = 0;
            var lit: f64 = 0;
            for (0..down / square) |row| for (0..across / square) |column| {
                var sums = [2]f64{ 0, 0 };
                for (row * square..(row + 1) * square) |line| for (column * square..(column + 1) * square) |place| {
                    for (&sums, pictures) |*sum, picture| sum.* += @as(f64, @floatFromInt(picture[(line * across + place) * 4 + 1])) / (square * square);
                };
                brighter = @max(brighter, @abs(sums[0] - sums[1]));
                lit += sums[1] / (across * down / (square * square));
            };
            var buffer: [96]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "a lamp in a closed room, {s}, {d:.2} up, {s}", .{ look.name, top, @tagName(tried.quality) });
            lab.say("{s}: {d:.1} of 255 by day at most, where {d:.1} are the lamp's\n", .{ name, brighter, lit });
            try lab.showPictures(name, across, down, &.{ pictures[0], pictures[1] });
            try testing.expect(lit > 2);
            worst = @max(worst, brighter);
        };
    }
    try testing.expect(worst < 12);
}

/// A room of six planes that face into it, with a lamp panel under its roof.
fn planeRoom(world: *World, low: [3]f32, high: [3]f32) !void {
    const white = painted(.{ 0.75, 0.72, 0.68 }, 0, 0.9);
    var middle: [3]f32 = undefined;
    for (&middle, low, high) |*lane, first, last| lane.* = (first + last) / 2;
    const wide = high[0] - low[0];
    const tall = high[1] - low[1];
    const deep = high[2] - low[2];
    // A plane is ten metres wide and faces up. It is turned around x, or around z.
    const Wall = struct { at: [3]f32, around: math.Vec, turned: f32, size: [2]f32 };
    for ([_]Wall{
        .{ .at = .{ middle[0], low[1], middle[2] }, .around = math.vec3_right, .turned = 0, .size = .{ wide, deep } },
        .{ .at = .{ middle[0], high[1], middle[2] }, .around = math.vec3_right, .turned = 180, .size = .{ wide, deep } },
        .{ .at = .{ middle[0], middle[1], low[2] }, .around = math.vec3_right, .turned = 90, .size = .{ wide, tall } },
        .{ .at = .{ middle[0], middle[1], high[2] }, .around = math.vec3_right, .turned = -90, .size = .{ wide, tall } },
        .{ .at = .{ low[0], middle[1], middle[2] }, .around = math.vec3(0, 0, 1), .turned = -90, .size = .{ tall, deep } },
        .{ .at = .{ high[0], middle[1], middle[2] }, .around = math.vec3(0, 0, 1), .turned = 90, .size = .{ tall, deep } },
    }) |wall| {
        var place = Transform.ident.withRotation(wall.around, math.toRadians(wall.turned));
        place.position = math.vec3(wall.at[0], wall.at[1], wall.at[2]);
        place.scale = math.vec3(wall.size[0] / 10, 1, wall.size[1] / 10);
        try stand(world, "plane", place, white);
    }
    var panel = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    panel.emissive = .{ 1, 0.95, 0.85, 1 };
    panel.emissive_strength = 8;
    try build(world, .{ middle[0] - 0.5, high[1] - 0.35, middle[2] - 0.5 }, .{ middle[0] + 0.5, high[1] - 0.3, middle[2] + 0.5 }, panel);
}

test "bounced_light: a room of planes is as light where others or a house around it touch it as two centimetres off them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const across = 160;
    const down = 90;
    const square = 10;
    // A ray met the back of the plane next door as often as its own room's front: a probe took itself for inside of something, and left.
    const Beside = enum { rooms, house };
    const Tried = struct { beside: Beside, quality: components.EnvironmentBouncedLight, start: u16 };
    const tries = [_]Tried{
        .{ .beside = .rooms, .quality = .low, .start = 0 }, .{ .beside = .rooms, .quality = .high, .start = 0 }, .{ .beside = .rooms, .quality = .high, .start = 331 },
        .{ .beside = .house, .quality = .low, .start = 0 }, .{ .beside = .house, .quality = .high, .start = 0 },
    };
    var pictures: [2][tries.len][]u8 = undefined;
    var made: usize = 0;
    defer for (0..made) |number| allocator.free(pictures[number / tries.len][number % tries.len]);
    for ([_]f32{ 0.02, 0 }, 0..) |gap, which| for (std.enums.values(Beside)) |beside| {
        var renderer = try newRenderer();
        defer renderer.deinit();
        renderer.bounced.rounds = 40;
        var world = World.init(allocator);
        defer world.deinit();
        try planeRoom(&world, .{ 0, 3 + gap, 0 }, .{ 6, 6, 5 });
        switch (beside) {
            .rooms => {
                try planeRoom(&world, .{ 0, 0, 0 }, .{ 6, 3, 5 });
                try planeRoom(&world, .{ 6 + gap, 3 + gap, 0 }, .{ 12, 6, 5 });
            },
            .house => try build(&world, .{ -gap, 3, -gap }, .{ 6 + gap, 6 + gap, 5 + gap }, painted(.{ 0.6, 0.6, 0.6 }, 0, 0.9)),
        }
        try shine(&world, .directional, Transform.ident, .{ 1, 1, 1 }, 0);
        const sky = try brightSky(&world, .off);
        const day = world.getComponentMut(sky, components.Environment).?;
        for ([_]*math.Vec{ &day.zenith_color, &day.horizon_color, &day.ground_color }) |colour| colour.* *= math.vec4(0.005, 0.005, 0.005, 1);
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0.6, 5, 4.4), math.vec3(5, 3.6, 1));
        view.fov_y = math.toRadians(65);
        for (tries, pictures[which][0..]) |tried, *picture| {
            if (tried.beside != beside) continue;
            world.getComponentMut(sky, components.Environment).?.bounced_light = tried.quality;
            renderer.bounced.turned = tried.start;
            picture.* = try pixelsAt(&renderer, &world, view, across, down, null);
            made += 1;
        }
    };
    var worst: f64 = 0;
    for (tries, 0..) |tried, number| {
        var farthest: f64 = 0;
        var light: f64 = 0;
        for (0..down / square) |row| for (0..across / square) |column| {
            var sums = [2]f64{ 0, 0 };
            for (row * square..(row + 1) * square) |line| for (column * square..(column + 1) * square) |place| {
                for (&sums, pictures) |*sum, of| sum.* += @as(f64, @floatFromInt(of[number][(line * across + place) * 4 + 1])) / (square * square);
            };
            farthest = @max(farthest, @abs(sums[1] - sums[0]));
            light += sums[0] / (across * down / (square * square));
        };
        var buffer: [96]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "a room of planes, {t} beside it, {t} from {d}", .{ tried.beside, tried.quality, tried.start });
        lab.say("{s}: {d:.1} of 255 off at most where it touches, of {d:.1}\n", .{ name, farthest, light });
        try lab.showPictures(name, across, down, &.{ pictures[0][number], pictures[1][number] });
        if (farthest >= 40) std.debug.print("{s}: a square {d:.1} of 255 off where it touches\n", .{ name, farthest });
        try testing.expect(light > 100);
        worst = @max(worst, farthest);
    }
    try testing.expect(worst < 40);
}

test "bounced_light: what stands on the floor has a soft shade under it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try platformScene(&world);
    const sky = try brightSky(&world, .off);
    // The same with a plain colour for each thing.
    var named = World.init(allocator);
    defer named.deinit();
    try platformScene(&named);
    for (named.entitiesWith(components.MaterialComponent), 1..) |entity, number| {
        var colour: [4]f32 = .{ 0, 0, 0, 1 };
        for (colour[0..3], [_]usize{ 1, 7, 49 }) |*lane, unit| lane.* = @as(f32, @floatFromInt(number / unit % 7 + 1)) / 8;
        named.getComponentMut(entity, components.MaterialComponent).?.* = .{ .base_color = colour, .unlit = true };
    }
    // From low down, close to where each touches the floor.
    // How much light a slot narrower than the step at `low` has hangs on the one probe in it, and that stands where its first
    // rays tell it to. It gets out into the slot from every start, and is dark there as close to the floor: no start may differ.
    const looks = [_]struct { name: []const u8, eye: [3]f32, target: [3]f32, high: f32, narrow: bool = false }{
        .{ .name = "ball", .eye = .{ -1.6, 0.62, 3.2 }, .target = .{ -2, 0.12, 0.3 }, .high = 10 },
        .{ .name = "car", .eye = .{ 2.1, 0.8, 5.5 }, .target = .{ 1.5, 0.14, 0 }, .high = 14 },
        .{ .name = "chair", .eye = .{ -4, 0.62, 3.4 }, .target = .{ -4.5, 0.12, 0.2 }, .high = 12 },
        .{ .name = "hull", .eye = .{ 10.4, 0.5, 5 }, .target = .{ 10, 0.1, 0.6 }, .high = 14 },
        .{ .name = "stage", .eye = .{ 14.4, 0.4, 6.5 }, .target = .{ 13.7, 0.05, 0.5 }, .high = 12 },
        .{ .name = "slot", .eye = .{ 17.3, 2.6, 4 }, .target = .{ 17.6, 0.6, 0 }, .high = 24, .narrow = true },
    };
    const across = 256;
    const down = 128;
    const lightest = 105;
    const darkest_narrow = 40;
    const same = 10;
    const evenest = 6;
    var dashes: f64 = 0;
    var edge: f64 = 0;
    var darker: f64 = 0;
    var narrow_darker: f64 = 0;
    var apart: f64 = 0;
    var brighter: f64 = 0;
    for (platforms, 0..) |platform, index| for (looks) |look| {
        const middle = math.vec3(platformAt(index), platform.top, 0);
        const from = math.vec3(middle[0] + look.eye[0], middle[1] + look.eye[1], look.eye[2]);
        const to = math.vec3(middle[0] + look.target[0], middle[1] + look.target[1], look.target[2]);
        var view = world_renderer.EntityCamera.lookingAt(from, to);
        view.fov_y = math.toRadians(look.high);
        world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
        const straight = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 16, .bounces = 0, .jitter = false });
        defer allocator.free(straight);
        const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 384, .jitter = false });
        defer allocator.free(traced);
        const things = try pixelsAt(&renderer, &named, view, across, down, null);
        defer allocator.free(things);
        for (platforms) |tried| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = tried.quality;
            const starts: []const u16 = if (look.narrow and tried.quality == .low) &turned_by else turned_by[0..1];
            const sums = try allocator.alloc(u32, traced.len);
            defer allocator.free(sums);
            @memset(sums, 0);
            var least = [2]f64{ 255, 255 };
            var most = [2]f64{ 0, 0 };
            for (starts) |start| {
                // The probes of a quality that had none are made with it.
                renderer.bounced.turned = start;
                if (renderer.bounced.still) |field| field.probes.turned = start;
                const one = try pixelsAt(&renderer, &world, view, across, down, null);
                defer allocator.free(one);
                for (sums, one) |*sum, value| sum.* += value;
                const own = Shade.of(one, traced, straight, things, across);
                for (&least, &most, [_]f64{ own.darker, own.brighter }) |*low, *high, value| {
                    low.* = @min(low.*, value);
                    high.* = @max(high.*, value);
                }
            }
            const drawn = try allocator.alloc(u8, traced.len);
            defer allocator.free(drawn);
            for (drawn, sums) |*value, sum| value.* = @intCast((sum + starts.len / 2) / starts.len);
            const shade = Shade.of(drawn, traced, straight, things, across);
            const differ = @max(most[0] - least[0], most[1] - least[1]);
            var buffer: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "under a {s} {d:.2} up, {s}", .{ look.name, platform.top, @tagName(tried.quality) });
            lab.say("{s}: {d:.1} darker, {d:.1} brighter at most, in {d} squares; dashes {d:.1} at {d},{d}; darkest at {d},{d}; an edge of {d:.1} at {d},{d}; {d:.1} darker at worst from {d} starts, {d:.1} apart\n", .{ name, shade.darker, shade.brighter, shade.squares, shade.dashes, shade.dashes_at[0], shade.dashes_at[1], shade.darker_at[0], shade.darker_at[1], shade.edge, shade.edge_at[0], shade.edge_at[1], most[0], starts.len, differ });
            try lab.showPictures(name, across, down, &.{ straight, drawn, traced });
            if (most[0] >= darkest_narrow or (starts.len == 1 and shade.darker >= 25) or differ >= same or shade.brighter >= lightest or shade.dashes >= evenest or shade.edge >= evenest) std.debug.print("{s}: {d:.1} of 255 darker than traced, {d:.1} from its worst start, the starts {d:.1} apart, {d:.1} brighter, dashes of {d:.1}, an edge of {d:.1}\n", .{ name, shade.darker, most[0], differ, shade.brighter, shade.dashes, shade.edge });
            dashes = @max(dashes, shade.dashes);
            edge = @max(edge, shade.edge);
            if (starts.len > 1) narrow_darker = @max(narrow_darker, most[0]) else darker = @max(darker, shade.darker);
            apart = @max(apart, differ);
            brighter = @max(brighter, shade.brighter);
            try testing.expect(shade.squares > 100);
        }
    };
    try testing.expect(dashes < evenest);
    try testing.expect(edge < evenest);
    try testing.expect(darker < 25);
    try testing.expect(narrow_darker < darkest_narrow);
    try testing.expect(apart < same);
    try testing.expect(brighter < lightest);
}

const Difference = struct {
    /// The mean over every channel, of 255.
    mean: f64,
    /// Shares of the pixels off by more than so much of 255 in some channel.
    over_4: f64,
    over_16: f64,
};

fn difference(first: []const u8, second: []const u8) Difference {
    var sum: f64 = 0;
    var over_4: f64 = 0;
    var over_16: f64 = 0;
    const pixels = first.len / 4;
    for (0..pixels) |pixel| {
        var most: i32 = 0;
        for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |left, right| {
            const apart: i32 = @intCast(@abs(@as(i32, left) - right));
            sum += @floatFromInt(apart);
            most = @max(most, apart);
        }
        over_4 += @floatFromInt(@intFromBool(most > 4));
        over_16 += @floatFromInt(@intFromBool(most > 16));
    }
    const count: f64 = @floatFromInt(pixels);
    return .{ .mean = sum / count / 3, .over_4 = over_4 / count, .over_16 = over_16 / count };
}

test "bounced_light: a scene without an environment goes on after one whose light bounced" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createEntity();
    try world.setComponent(floor, Transform, Transform.ident);
    var plane = components.MeshRenderer{};
    plane.setMesh("plane");
    try world.setComponent(floor, components.MeshRenderer, plane);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 2, 4), math.vec3(0, 0, 0));
    // The measured pictures let go of their probes at once, all others when nobody has asked for a while.
    for ([_]bool{ false, true }) |measured| {
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.4, 0.5, 0.8, 1 }, .bounced_light = .low });
        renderer.measured = measured;
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 48, 0, null));
        const use = renderer.bounced.use;
        try testing.expect(use == .measured or !measured);
        const probes = renderer.bounced.used.?.probes.view;
        try testing.expectEqual(probes, renderer.pipeline.env_views[2]);
        world.destroyEntity(sky);
        if (measured) renderer.bounced.endMeasuring(&renderer.pipeline) else for (0..400) |_| {
            renderer.bounced.open(&renderer.pipeline, use, math.vec3(0, 2, 4), math.vec3(0, 0, -1));
        }
        for (renderer.bounced.fields()) |field| try testing.expect(field == null);
        // Whoever makes a bind group next names no texture that is gone.
        try testing.expect(renderer.pipeline.env_views[2] != probes);
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 48, 0, null));
    }
}

test "bounced_light: off, a picture is what it was before anything bounced" {
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    const sky = try brightSky(&world, .off);
    var renderer = try newRenderer();
    defer renderer.deinit();
    const before = try pixelsOf(&renderer, &world, null);
    defer allocator.free(before);
    // Nothing of it was made: no probes, and no pipeline that knows of them.
    try testing.expectEqual(@as(u64, 0), renderer.bounced.byteCount());
    try testing.expect(!renderer.pipeline.lit.probes_ready);

    // A few rounds tell the two apart, and one where a software card follows their rays for minutes.
    renderer.bounced.rounds = if ((try headless.sharedDevice()).software) 1 else 8;
    world.getComponentMut(sky, components.Environment).?.bounced_light = .low;
    const lit = try pixelsOf(&renderer, &world, null);
    defer allocator.free(lit);
    lab.say("off: {d:.3} from on\n", .{difference(before, lit).mean});
    try testing.expect(difference(before, lit).mean > 0.5);
    try testing.expect(renderer.bounced.byteCount() > 0);

    world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
    const after = try pixelsOf(&renderer, &world, null);
    defer allocator.free(after);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, before, after);
}

test "bounced_light: off, a surface shows as much of an even sky as a hand works out" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    const sky = [3]f32{ 0.95, 0.7, 0.4 };
    const colour = [3]f32{ 0.9, 0.8, 0.9 };
    for ([_]bool{ false, true }) |polished| {
        var world = World.init(allocator);
        defer world.deinit();
        // It fills the picture, whose middle looks at it straight on.
        try build(&world, .{ -20, -20, -1 }, .{ 20, 20, 0 }, painted(colour, if (polished) 1 else 0, if (polished) 0 else 1));
        const around = try world.createEntity();
        try world.setComponent(around, components.Environment, .{ .sky = .color, .sky_color = .{ sky[0], sky[1], sky[2], 1 }, .ambient_intensity = if (polished) 0 else 1, .reflection_intensity = if (polished) 1 else 0 });
        const night = try world.createEntity();
        try world.setComponent(night, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
        const eye = try world.createEntity();
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .tonemap = .none });
        const picture = try pixelsFrom(&renderer, &world, .lookingAt(math.vec3(0, 0, 4), math.vec3(0, 0, 0)), null);
        defer allocator.free(picture);
        const middle = picture[(height / 2 * width + width / 2) * 4 ..][0..3];
        for (middle, sky, colour) |shown, light, share| {
            // A matte surface mirrors a twenty-fifth, which isn't in this picture.
            const sent = share * light * @as(f32, if (polished) 1 else 0.96);
            const wanted = 255 * std.math.pow(f32, sent, 1.0 / 2.2);
            lab.say("off, {s}: {d} where {d:.1} is right\n", .{ if (polished) "polished" else "matte", shown, wanted });
            // Two hundredths more light would be two of 255.
            try testing.expectApproxEqAbs(wanted, @as(f32, @floatFromInt(shown)), 1.01);
        }
    }
}

/// The drawn picture, once the traced one without a bounce is like it.
fn drawnAsTraced(renderer: *WorldRenderer, world: *const World) ![]u8 {
    const drawn = try pixelsOf(renderer, world, null);
    errdefer allocator.free(drawn);
    const traced = try pixelsOf(renderer, world, .{ .samples = 64, .bounces = 0, .jitter = false });
    defer allocator.free(traced);
    const apart = difference(drawn, traced);
    try testing.expect(apart.mean < 0.6);
    try testing.expect(apart.over_16 < 0.01);
    return drawn;
}

test "bounced_light: light that hasn't bounced is the same in both pictures, through fog as well" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    try darkSky(&world);
    const clear = try drawnAsTraced(&renderer, &world);
    defer allocator.free(clear);
    const air = world.getComponentMut(world.entitiesWith(components.Environment)[0], components.Environment).?;
    air.fog = .linear;
    air.fog_color = .{ 0.5, 0.6, 0.7, 1 };
    air.fog_start = 3;
    air.fog_end = 14;
    const foggy = try drawnAsTraced(&renderer, &world);
    defer allocator.free(foggy);
    try testing.expect(difference(clear, foggy).mean > 5);
}

test "bounced_light: both pictures have the same sky behind them and the same air before them" {
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    // A panorama of another colour whichever way one looks.
    const across = 64;
    const down = 32;
    var colours: [across * down * 3]f32 = undefined;
    for (0..down) |row| for (0..across) |column| {
        const right = @as(f32, @floatFromInt(column)) / across;
        const low = @as(f32, @floatFromInt(row)) / down;
        colours[(row * across + column) * 3 ..][0..3].* = .{ 0.1 + 0.5 * right, 0.6 - 0.5 * low, 0.6 - 0.5 * right };
    };
    const panorama = try hdr.encode(allocator, across, down, &colours, .rle);
    defer allocator.free(panorama);
    try folder.dir.createDirPath(testing.io, "assets");
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/sky.hdr", .data = panorama });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try folder.dir.realPath(testing.io, &root);

    var renderer = try newRenderer();
    defer renderer.deinit();
    renderer.setAssetRoot(root[0..length]);
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    try darkSky(&world);
    const environment = world.getComponentMut(world.entitiesWith(components.Environment)[0], components.Environment).?;
    var skies: [2]components.Environment = @splat(environment.*);
    skies[0].sky = .hdri;
    skies[0].setHdri("assets/sky.hdr");
    // The planet's own air, over a low sun.
    skies[1].sky = .atmosphere;
    skies[1].atmosphere_model = .full;
    skies[1].time_of_day = 8;
    for (skies) |sky| {
        environment.* = sky;
        const clear = try drawnAsTraced(&renderer, &world);
        defer allocator.free(clear);
        environment.air = true;
        environment.air_distance = 30;
        // So thin that the sky's own colours are seen through it.
        environment.air_density = 0.01;
        allocator.free(try drawnAsTraced(&renderer, &world));
        environment.air_density = 0.08;
        const foggy = try drawnAsTraced(&renderer, &world);
        defer allocator.free(foggy);
        try testing.expect(difference(clear, foggy).mean > 5);
    }
}

test "bounced_light: clouds take from the sun's light that bounces what they take over the land" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    renderer.bounced.rounds = 1;
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere, .bounced_light = .low });
    var suns: [2]f32 = undefined;
    for (&suns, 0..) |*sun, clouded| {
        if (clouded == 1) try world.setComponent(sky, components.Clouds, .{ .coverage = 1 });
        allocator.free(try pixelsFrom(&renderer, &world, in_room.view(), null));
        sun.* = renderer.bounced.still.?.collector.scene.lights.items[0].col_w;
    }
    const share = @import("../environment/cloud_cover.zig").meanShade(&@import("../environment/clouds.zig").of(&world, 0).?);
    try testing.expect(share < 0.9);
    try testing.expectApproxEqAbs(suns[0] * share, suns[1], 1.0e-4);
}

test "bounced_light: a flash of lightning is no other sky" {
    var uniforms: @import("../environment/uniforms.zig").EnvUniforms = .{ .lighting = .{ 1, 1, 1, 0 } };
    uniforms.rotation[2] = 1;
    uniforms.sh[0] = .{ 0.1, 0.1, 0.1, 0 };
    const before = bounced_light.SkyLight.of(&uniforms, null);
    uniforms.sh[0] = .{ 0.9, 0.9, 0.9, 0 };
    try testing.expect(before.stepsTo(&.of(&uniforms, before)) > 1);
    uniforms.probe_flags[3] = 0.4;
    try testing.expectEqual(@as(f32, 0), before.stepsTo(&.of(&uniforms, before)));
}

/// A floor, and at one end of it a room of 6 x 3 x 6 metres without a window.
fn windowlessRoom(world: *World, paint: components.MaterialComponent) !void {
    try build(world, .{ -12, -0.4, -8 }, .{ 12, 0, 16 }, paint);
    try build(world, .{ -3.4, 3, -6.4 }, .{ 3.4, 3.4, 0.4 }, paint);
    try build(world, .{ -3.4, 0, -6.4 }, .{ -3, 3, 0.4 }, paint);
    try build(world, .{ 3, 0, -6.4 }, .{ 3.4, 3, 0.4 }, paint);
    try build(world, .{ -3, 0, -6.4 }, .{ 3, 3, -6 }, paint);
    try build(world, .{ -3, 0, 0 }, .{ 3, 3, 0.4 }, paint);
}

/// The mean over every channel of a picture's upper half, of 255.
fn upperHalf(picture: []const u8) f64 {
    var sum: f64 = 0;
    const half = picture[0 .. picture.len / 2];
    for (half, 0..) |value, index| sum += if (index % 4 == 3) 0 else @floatFromInt(value);
    return sum / @as(f64, @floatFromInt(half.len / 4 * 3));
}

test "bounced_light: fog has the light that gets to it, in a closed room none and outdoors the sky's" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    // What there is of light here is there after a few rounds.
    renderer.bounced.rounds = 16;
    var world = World.init(allocator);
    defer world.deinit();
    try windowlessRoom(&world, painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9));
    try shine(&world, .directional, Transform.ident, .{ 1, 1, 1 }, 0);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.5, 0.5, 1 }, .air = true, .air_density = 0.15, .air_distance = 30 });
    const views = [2]world_renderer.EntityCamera{
        .lookingAt(math.vec3(-2.5, 1.6, -0.6), math.vec3(1.5, 1.2, -5)),
        .lookingAt(math.vec3(0, 1.6, 2), math.vec3(0, 2.4, 14)),
    };
    var shown: [2][2]f64 = undefined;
    for ([_]components.EnvironmentBouncedLight{ .off, .low }, &shown) |quality, *means| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        for (views, means) |view, *mean| {
            const picture = try pixelsFrom(&renderer, &world, view, null);
            defer allocator.free(picture);
            mean.* = upperHalf(picture);
        }
    }
    lab.say("fog in a closed room {d:.1}, with light that bounces {d:.1}; outdoors {d:.1} and {d:.1}\n", .{ shown[0][0], shown[1][0], shown[0][1], shown[1][1] });
    // Without, the sky lights the fog as if there were no walls.
    try testing.expect(shown[0][0] > 100);
    try testing.expect(shown[1][0] < 6);
    try testing.expect(shown[0][1] > 100);
    try testing.expectApproxEqAbs(shown[0][1], shown[1][1], 12);
}

test "bounced_light: in a room without a window a contact shadow takes nearly all the light there is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    renderer.bounced.rounds = 16;
    var world = World.init(allocator);
    defer world.deinit();
    const dark = painted(.{ 0.2, 0.2, 0.2 }, 0, 1);
    try windowlessRoom(&world, dark);
    // A strip two centimetres high, and a lamp to the left of it.
    try build(&world, .{ -0.005, 0, -3.4 }, .{ 0.005, 0.02, -2.6 }, dark);
    try shine(&world, .point, Transform.ident.translate(math.vec3(-1.5, 1.1, -3)), .{ 1, 1, 1 }, 5);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.5, 0.5, 1 } });
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.35, -2.55), math.vec3(0, 0, -3));
    // The most that one takes of a pixel's light.
    var taken: [2]f32 = @splat(0);
    for ([_]components.EnvironmentBouncedLight{ .off, .low }, &taken) |quality, *most| {
        const environment = world.getComponentMut(sky, components.Environment).?;
        environment.bounced_light = quality;
        environment.contact_shadows = 0;
        const without = try pixelsFrom(&renderer, &world, view, null);
        defer allocator.free(without);
        environment.contact_shadows = 0.3;
        const with = try pixelsFrom(&renderer, &world, view, null);
        defer allocator.free(with);
        for (0..without.len / 4) |pixel| {
            const before: f32 = @floatFromInt(without[pixel * 4]);
            const after: f32 = @floatFromInt(with[pixel * 4]);
            if (before > 40) most.* = @max(most.*, 1 - std.math.pow(f32, after / before, 2.2));
        }
    }
    lab.say("a contact shadow in a closed room takes {d:.2} of the light, with light that bounces {d:.2}\n", .{ taken[0], taken[1] });
    // Without, most of the light there is the sky's.
    try testing.expect(taken[0] > 0.1 and taken[0] < 0.5);
    try testing.expect(taken[1] > 0.7);
}

test "bounced_light: a lone thing gets from the sky in both pictures the same light" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    // Nothing stands near enough to another to throw light at it.
    try stand(&world, "sphere", Transform.ident.translate(math.vec3(-1.1, 0.6, 0)), painted(.{ 0.8, 0.8, 0.8 }, 0, 1));
    try stand(&world, "sphere", Transform.ident.translate(math.vec3(1.1, 0.6, -40)), painted(.{ 0.9, 0.6, 0.3 }, 1, 0.5));
    try stand(&world, "sphere", Transform.ident.translate(math.vec3(1.1, 0.6, 0)), painted(.{ 0.9, 0.6, 0.3 }, 1, 0.5));
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.2, 0.4, 1, 1 }, .horizon_color = .{ 0.8, 0.8, 0.7, 1 }, .ground_color = .{ 0.3, 0.2, 0.1, 1 } });
    const night = try world.createEntity();
    try world.setComponent(night, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    const drawn = try pixelsOf(&renderer, &world, null);
    defer allocator.free(drawn);
    const traced = try pixelsOf(&renderer, &world, .{ .samples = 256, .bounces = 1, .jitter = false });
    defer allocator.free(traced);
    const apart = difference(drawn, traced);
    try testing.expect(apart.mean < 0.6);
    try testing.expect(apart.over_16 < 0.005);
}

test "bounced_light: what the rays don't know, a drawing without light and the look of the camera stay in a traced picture" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    try darkSky(&world);
    var sign = painted(.{ 0.1, 0.9, 0.9 }, 0, 1);
    sign.unlit = true;
    try stand(&world, "cube", Transform.ident.translate(math.vec3(-0.5, 2.1, 0)), sign);
    // Pieces of a burst, each a mesh of its own: rays go through them.
    const burst = try world.createEntity();
    try world.setComponent(burst, Transform, Transform.ident.translate(math.vec3(1.2, 1.9, 1)));
    try world.setComponent(burst, components.ParticleEmitter, .{ .burst = 24, .rate = 0, .seed = 3, .render = .mesh, .color_start = .{ 1, 0.1, 0.8, 1 }, .color_end = .{ 1, 0.1, 0.8, 1 }, .size_start = 0.2, .size_end = 0.2, .speed = 1, .lifetime = 4, .shape = .box, .shape_size = .{ 0.8, 0.8, 0.8, 0 } });
    @import("../particles/particles.zig").tick(&world, 0);
    @import("../particles/particles.zig").tick(&world, 0.4);
    const eye = try world.createEntity();
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.4, .ssao = 1, .vignette = 0.3 });
    const drawn = try pixelsOf(&renderer, &world, null);
    defer allocator.free(drawn);
    const traced = try pixelsOf(&renderer, &world, .{ .samples = 64, .bounces = 0, .jitter = false });
    defer allocator.free(traced);
    // How many pixels show the burst's pink, in each picture.
    var pink = [2]f32{ 0, 0 };
    for ([_][]const u8{ drawn, traced }, &pink) |picture, *count| {
        for (0..picture.len / 4) |pixel| {
            const red: u32, const green: u32, const blue: u32 = .{ picture[pixel * 4], picture[pixel * 4 + 1], picture[pixel * 4 + 2] };
            if (red + blue > 4 * green + 40) count.* += 1;
        }
    }
    try testing.expect(pink[0] > 60);
    try testing.expectApproxEqAbs(pink[0], pink[1], pink[0] * 0.05);
    // The sign's own pixels, but for the last bit (one picture went through the occlusion pass).
    for (24..32) |row| for (78..86) |column| {
        const at = (row * width + column) * 4;
        try testing.expect(drawn[at + 1] > 150 and drawn[at] < 150);
        for (drawn[at..][0..3], traced[at..][0..3]) |shown, kept| try testing.expect(@abs(@as(i32, shown) - kept) <= 1);
    };
    // What guesses at light from the screen has no part in it.
    const post = world.getComponentMut(eye, components.PostProcess).?;
    post.ssao = 0;
    post.ssr = 1;
    post.taa = true;
    const again = try pixelsOf(&renderer, &world, .{ .samples = 64, .bounces = 0, .jitter = false });
    defer allocator.free(again);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, traced, again);
}

test "bounced_light: a window's light is there after a film of any length, and what nobody asks for goes" {
    var world = World.init(allocator);
    defer world.deinit();
    try stand(&world, "plane", Transform.ident, painted(.{ 0.6, 0.6, 0.6 }, 0, 0.9));
    _ = try brightSky(&world, .low);
    var renderer = try newRenderer();
    defer renderer.deinit();
    var target: world_renderer.ColorTarget = try .create((try headless.sharedDevice()).device, 16, 16);
    defer target.deinit();
    const light = &renderer.bounced;
    light.rounds = 3;
    try renderer.render(&world, front().camera(), &target, 0);
    allocator.free(try pixelsAt(&renderer, &world, front(), 16, 16, null));
    const window = light.live;
    try testing.expect(window != null and light.still != null);

    // The window's next picture comes when the film is done.
    const eye = math.vec3(0, 2, 5);
    const ahead = math.vec3(0, 0, -1);
    for (0..1000) |_| light.open(&renderer.pipeline, .film, eye, ahead);
    try testing.expectEqual(window, light.live);
    try renderer.render(&world, front().camera(), &target, 0);
    try testing.expectEqual(window, light.live);

    // A game of which no picture has light that bounces gives all of it back.
    for (0..1000) |_| light.open(&renderer.pipeline, .live, eye, ahead);
    try testing.expectEqual(@as(u64, 0), light.byteCount());
}

test "bounced_light: a picture that is measured shows the reflections a window has, and its own are no window's" {
    const place = [4]f32{ 0, 1, 0, 1 };
    var light: bounced_light.BouncedLight = .{};
    const windows = light.lightAt(place, true);
    light.use = .measured;
    const measured = light.lightAt(place, true);
    const plain = light.lightAt(place, false);
    try testing.expect(!light.relights(windows, place, true));
    try testing.expect(!light.relights(measured, place, true));
    light.use = .live;
    try testing.expect(!light.relights(windows, place, true));
    try testing.expect(light.relights(measured, place, true));
    light.relit = false;
    // Where no light bounces one is as good as the other.
    try testing.expect(!light.relights(plain, place, false));

    // The window's light came to rest: its own next picture takes them again.
    light.settled += 1;
    light.use = .measured;
    try testing.expect(!light.relights(windows, place, true));
    light.use = .live;
    try testing.expect(light.relights(windows, place, true));
    light.relit = false;

    // Beside no window, as in a bench, they are taken again as a window's are.
    light.use = .measured;
    light.settled_measured += 1;
    try testing.expect(light.relights(measured, place, true));
    // One a picture.
    try testing.expect(!light.relights(measured, place, true));
}

test "bounced_light: a still is the same to the byte whatever stills there were before it, with a mirror in the room" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var world = World.init(allocator);
    defer world.deinit();
    try furnishedRoom(&world);
    _ = try brightSky(&world, .low);
    // Its six small pictures are drawn, and the light is learned, before the camera's.
    const probe = try world.createEntity();
    try world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(1.3, 0.5, 2.6)));
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 20, 10, 20, 0 }, .resolution = 16 });
    var renderer = try newRenderer();
    defer renderer.deinit();
    // Enough of them that a rounding in the first shows.
    renderer.bounced.rounds = 16;
    const first = try pixelsAt(&renderer, &world, in_room.view(), 96, 64, null);
    defer allocator.free(first);
    const again = try pixelsAt(&renderer, &world, in_room.view(), 96, 64, null);
    defer allocator.free(again);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, first, again);
    allocator.free(try pixelsAt(&renderer, &world, in_room.view(), 160, 96, null));
    const after = try pixelsAt(&renderer, &world, in_room.view(), 96, 64, null);
    defer allocator.free(after);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, first, after);
}

test "bounced_light: the last rows of a picture are lit as those above them, however high it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var world = World.init(allocator);
    defer world.deinit();
    // Its floor goes on below the picture, and above it is the sky.
    try mixedScene(&world);
    _ = try brightSky(&world, .low);
    var renderer = try newRenderer();
    defer renderer.deinit();
    renderer.bounced.rounds = 4;
    var most: f64 = 0;
    for ([_]u32{ 60, 62, 64, 66, 68, 70 }) |down| for (0..3) |more| {
        // So many rows of the probes' texture are below what the picture takes.
        if (renderer.bounced.still) |field| field.captured = .{ 0, @intCast(576 + down + more) };
        const picture = try pixelsAt(&renderer, &world, front(), 96, down, null);
        defer allocator.free(picture);
        var rows: [2]f64 = undefined;
        for (&rows, [_]usize{ down - 3, down - 1 }) |*row, at| {
            var sum: usize = 0;
            for (picture[at * 96 * 4 ..][0 .. 96 * 4], 0..) |value, lane| sum += if (lane % 4 == 3) 0 else value;
            row.* = @as(f64, @floatFromInt(sum)) / (96 * 3);
        }
        lab.say("bounced: the last row of {d} is {d:.2} beside {d:.2}\n", .{ down, rows[1], rows[0] });
        most = @max(most, @abs(rows[1] - rows[0]));
    };
    errdefer std.debug.print("the last row is {d:.2} of 255 off\n", .{most});
    try testing.expect(most < 1.5);
}

test "bounced_light: a picture that ends before it is drawn leaves the next one nothing to draw" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    const sky = try brightSky(&world, .low);
    var renderer = try newRenderer();
    defer renderer.deinit();
    renderer.bounced.rounds = 2;
    allocator.free(try pixelsOf(&renderer, &world, null));

    // As a frame does it, up to where memory may be refused (`layOutOnGpu`).
    const camera = front().camera();
    const view = camera.viewMatrix();
    const projection = camera.projectionMatrix(@as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height)));
    try bounced_light.preparePicture(&renderer, &.{ .view = view, .projection = projection, .eye = camera.position(), .forward = .{ 0, 0, -1, 0 }, .reach = 0 }, @import("zmath").mul(view, projection), &.{}, &.{}, .{ width, height });

    world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
    allocator.free(try pixelsOf(&renderer, &world, null));
}

test "bounced_light: the back wall of an open garage far away has the light of its inside, by day and with a lamp at night" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    // The probes there stand four, eight or twelve metres apart, none of them in it, or have ended before it. By day those
    // outdoors made the wall as light as the day, and at night as dark as the night.
    const across = 640;
    const down = 360;
    var good = true;
    for ([_]bool{ true, false }) |day| {
        var world = World.init(allocator);
        defer world.deinit();
        const sky = try openGarage(&world, day);
        // How far away it is, and at which of them.
        for ([_]f32{ 30, 45, 60 }) |metres| {
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.5, metres - 10), math.vec3(0, 1.3, -10));
            view.fov_y = 2 * std.math.atan(@as(f32, 4) / metres);
            const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
            // Few rays meet a small lamp, and the mean of noisy pixels is too dark: with 128 of them the wall had 33 of its 48.
            const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = if (day) 256 else 4096 });
            defer allocator.free(traced);
            const right = backWall(traced, across, down, seen);
            for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
                world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
                const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
                defer allocator.free(drawn);
                const has = backWall(drawn, across, down, seen);
                const said = "{s}, {t}, from {d} m: {d:.0}, traced {d:.0}\n";
                const told = .{ if (day) "day" else "night", quality, metres, has, right };
                lab.say(said, told);
                if (@abs(has - right) < 10) continue;
                std.debug.print(said, told);
                good = false;
            }
        }
    }
    try testing.expect(good);
}

/// How bright the middle of the back wall of `openGarage` is, of 255.
fn backWall(drawn: []const u8, across: usize, down: usize, seen: math.Mat) f64 {
    var sum: f64 = 0;
    var count: f64 = 0;
    for ([_]f32{ -1.6, -0.8, 0, 0.8, 1.6 }) |x| for ([_]f32{ 0.7, 1.2, 1.7 }) |y| {
        const at = placeOf(seen, across, down, .{ x, y, -10 }) orelse continue;
        sum += channelOf(drawn, across, at[0], at[1], 2, 2, 1);
        count += 1;
    };
    return sum / count;
}

/// A garage of 5 x 2.6 x 10 metres that is open towards +z, on open ground: with the sun behind it, or at night with a lamp in it.
fn openGarage(world: *World, day: bool) !@import("../ecs/sparse_set.zig").Entity {
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(world, .{ -60, -0.3, -80 }, .{ 60, 0, 120 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    try build(world, .{ -2.7, 0, -10.2 }, .{ -2.5, 2.6, 0.2 }, white);
    try build(world, .{ 2.5, 0, -10.2 }, .{ 2.7, 2.6, 0.2 }, white);
    try build(world, .{ -2.5, 0, -10.2 }, .{ 2.5, 2.6, -10 }, white);
    try build(world, .{ -2.7, 2.6, -10.2 }, .{ 2.7, 2.8, 0.2 }, white);
    const eye = try world.createEntity();
    try world.setComponent(eye, components.PostProcess, .{ .exposure = if (day) 0.3 else 1 });
    if (day) {
        try shine(world, .directional, aimed(.{ 0, 20, 0 }, -35, 180), .{ 1, 0.92, 0.78 }, 20);
    } else {
        var panel = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
        panel.emissive = .{ 1, 0.85, 0.6, 1 };
        panel.emissive_strength = 10;
        try build(world, .{ -0.3, 2.56, -5.3 }, .{ 0.3, 2.6, -4.7 }, panel);
        // A world without a sun has one of its own.
        try shine(world, .directional, aimed(.{ 0, 20, 0 }, -35, 180), .{ 1, 1, 1 }, 0);
    }
    const sky = try world.createEntity();
    const share: f32 = if (day) 1 else 0.004;
    try world.setComponent(sky, components.Environment, .{
        .sky = .gradient,
        .zenith_color = .{ 0.55 * share, 0.85 * share, 1.7 * share, 1 },
        .horizon_color = .{ 1.5 * share, 1.7 * share, 2 * share, 1 },
        .ground_color = .{ 0.45 * share, 0.42 * share, 0.36 * share, 1 },
    });
    return sky;
}

test "bounced_light: the lawn's last row before a house far away isn't black" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 640;
    const down = 360;
    var world = World.init(allocator);
    defer world.deinit();
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(&world, .{ -60, -0.3, -80 }, .{ 60, 0, 120 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    // A house two centimetres over its lawn, with a low sun behind it.
    try build(&world, .{ -6, 0.02, -8 }, .{ 6, 5, 0 }, white);
    const eye = try world.createEntity();
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.3 });
    try shine(&world, .directional, aimed(.{ 0, 20, 0 }, -12, 180), .{ 1, 0.92, 0.78 }, 20);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 } });
    var darkest: f64 = 1;
    var where: f32 = 0;
    const half_angle: f32 = math.toRadians(20.0);
    for ([_]components.EnvironmentBouncedLight{ .low, .medium }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        // So many rows below the middle one looks under the house's edge, half a metre behind it: from about 96 and 65 metres.
        for ([_]f32{ 8.5, 12.5 }) |rows| {
            const metres = 1.65 / (rows / 180.0 * @tan(half_angle)) - 0.5;
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.65, metres), math.vec3(0, 1.65, 0));
            view.fov_y = 2 * half_angle;
            const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            const foot = placeOf(seen, across, down, .{ 0, 0, 0 }).?;
            const wall = channelOf(drawn, across, across / 2 - 30, foot[1] - 8, 60, 1, 1);
            const lawn = channelOf(drawn, across, across / 2 - 30, foot[1] + 6, 60, 1, 1);
            for (foot[1] - 2..foot[1] + 3) |row| {
                const share = channelOf(drawn, across, across / 2 - 30, row, 60, 1, 1) / @min(wall, lawn);
                if (share < darkest) {
                    darkest = share;
                    where = metres;
                }
            }
        }
        lab.say("foot {t}: {d:.2} of what is beside it at least, {d:.1} m away\n", .{ quality, darkest, where });
    }
    errdefer std.debug.print("a row has {d:.2} of the light beside it, {d:.1} m away\n", .{ darkest, where });
    try testing.expect(darkest > 0.7);
}

test "bounced_light: the lawn's last row before a low deck far away isn't black" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Rays from what looks under a deck's edge would begin in the deck. In the bar of a fence they begin closer then
    // (`probe_far_begins`); here that is the gap under it.
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 640;
    const down = 360;
    var world = World.init(allocator);
    defer world.deinit();
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(&world, .{ -60, -0.3, -80 }, .{ 60, 0, 120 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    // In the shade of a house, one of fourteen centimetres and one of thirty side by side, two centimetres over the lawn.
    try build(&world, .{ -6, 0, -8 }, .{ 6, 5, -3 }, white);
    try build(&world, .{ -6, 0.02, -3 }, .{ 0, 0.16, 0 }, white);
    try build(&world, .{ 0, 0.02, -3 }, .{ 6, 0.32, 0 }, white);
    const eye = try world.createEntity();
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.3 });
    try shine(&world, .directional, aimed(.{ 0, 20, 0 }, -12, 180), .{ 1, 0.92, 0.78 }, 20);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 } });
    const half_angle: f32 = math.toRadians(20.0);
    var darkest: f64 = 1;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        // So many rows below the middle one looks under the edge, a centimetre over the lawn there: from 24 to 95 metres away.
        for ([_]f32{ 33.5, 24.5, 20.5, 16.5, 14.5, 12.5, 8.5 }) |rows| {
            const metres = 1.64 / (rows / 180.0 * @tan(half_angle));
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.65, metres), math.vec3(0, 1.65, 0));
            view.fov_y = 2 * half_angle;
            const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            const foot = placeOf(seen, across, down, .{ 0, 0, 0 }).?;
            var least: [2]f64 = @splat(1);
            for ([_]usize{ across / 2 - 24, across / 2 + 4 }, &least) |from, *share| {
                const lawn = channelOf(drawn, across, from, foot[1] + 6, 20, 1, 1);
                for (foot[1] - 1..foot[1] + 3) |row| share.* = @min(share.*, channelOf(drawn, across, from, row, 20, 1, 1) / lawn);
            }
            lab.say("deck {t}, {d:.1} m: the darkest row has {d:.2} of the lawn's light before the thin one, {d:.2} before the thick one\n", .{ quality, metres, least[0], least[1] });
            darkest = @min(darkest, least[0], least[1]);
        }
    }
    errdefer std.debug.print("a row has {d:.2} of the lawn's light\n", .{darkest});
    try testing.expect(darkest > 0.75);
}

test "bounced_light: the side of a niche far away has its own light, and not that of the wall beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 640;
    const down = 360;
    var world = World.init(allocator);
    defer world.deinit();
    const white = painted(.{ 0.82, 0.8, 0.76 }, 0, 0.95);
    try build(&world, .{ -60, -0.3, -80 }, .{ 60, 0, 120 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    // Two metres wide and forty centimetres deep, in the shade: its side lies within a few centimetres of the wall's edge.
    try build(&world, .{ -6, 0, -0.8 }, .{ 6, 5, -0.4 }, white);
    try build(&world, .{ -6, 0, -0.4 }, .{ -1, 5, 0 }, white);
    try build(&world, .{ 1, 0, -0.4 }, .{ 6, 5, 0 }, white);
    try build(&world, .{ -1, 2.2, -0.4 }, .{ 1, 5, 0 }, white);
    // Something black, which that side looks at and the wall doesn't.
    try build(&world, .{ -14.4, 0, 0 }, .{ -14, 14, 24 }, painted(.{ 0.03, 0.03, 0.03 }, 0, 0.95));
    const eye = try world.createEntity();
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.1 });
    try shine(&world, .directional, aimed(.{ 0, 20, 0 }, -35, 180), .{ 1, 0.92, 0.78 }, 20);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 } });
    var good = true;
    for ([_]f32{ 22, 30 }) |metres| {
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(-0.4 * metres, 1.65, metres), math.vec3(0, 1.2, 0));
        view.fov_y = math.toRadians(25.0);
        const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
        const traced = try pixelsAt(&renderer, &world, view, across, down, .{ .samples = 512 });
        defer allocator.free(traced);
        for ([_]components.EnvironmentBouncedLight{ .low, .medium }) |quality| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
            const drawn = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(drawn);
            var has: [2]f64 = .{ 0, 0 };
            for ([_][]const u8{ drawn, traced }, &has) |picture, *sum| for ([_]f32{ 0.6, 0.9, 1.2, 1.5, 1.8 }) |y| {
                const at = placeOf(seen, across, down, .{ 1, y, -0.2 }).?;
                sum.* += channelOf(picture, across, at[0], at[1], 1, 2, 1) / 5;
            };
            const wall = placeOf(seen, across, down, .{ 1.6, 1.2, 0 }).?;
            const said = "niche from {d} m, {t}: its side has {d:.1}, traced {d:.1}, the wall beside it {d:.1}\n";
            const told = .{ metres, quality, has[0], has[1], channelOf(traced, across, wall[0], wall[1], 4, 4, 1) };
            lab.say(said, told);
            if (@abs(has[0] - has[1]) < 8) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

/// `check` as Windows draws in software: no ray finds the light of what is far away there, and the probes have the last word on it
/// (`light_picture.findsFar`). On that driver itself this is what the test without it does.
fn withoutFarRays(check: *const fn () anyerror!void) !void {
    // Which card it is is known once there is one.
    _ = try headless.sharedDevice();
    const before = adapter_class.current();
    if (before.isWindowsSoftware()) return error.SkipZigTest;
    defer adapter_class.note(before);
    adapter_class.note(.{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_D3D12 });
    try testing.expect(!light_picture.findsFar(adapter_class.current()));
    try check();
}

/// A house front 40 metres wide and 9 high, `metres` before who looks, in the sun and under a blue sky. With `inside` who looks stands at the
/// closed end of a tunnel half as long.
fn farFront(world: *World, quality: components.EnvironmentBouncedLight, metres: f32, inside: bool) !void {
    const paint = painted(.{ 0.62, 0.58, 0.5 }, 0, 0.95);
    try build(world, .{ -60, -0.3, -metres - 20 }, .{ 60, 0, 20 }, painted(.{ 0.45, 0.44, 0.42 }, 0, 0.95));
    try build(world, .{ -20, 0, -metres - 2 }, .{ 20, 9, -metres }, paint);
    if (inside) {
        const out = -metres / 2;
        for ([_][2]f32{ .{ -4.6, -4 }, .{ 4, 4.6 } }) |wall| try build(world, .{ wall[0], 0, out }, .{ wall[1], 5, 6 }, paint);
        try build(world, .{ -4.6, 5, out }, .{ 4.6, 5.6, 6 }, paint);
        try build(world, .{ -4, 0, 5.4 }, .{ 4, 5, 6 }, paint);
    }
    try shine(world, .directional, aimed(.{ 0, 20, 0 }, -40, 25), .{ 1, 0.95, 0.85 }, 4);
    _ = try brightSky(world, quality);
}

test "bounced_light: far_front: past the last probes a house front is as light from inside a tunnel as from outdoors" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 480;
    const down = 270;
    var good = true;
    // Where no rays go out for it (`light_picture.findsFar`) the way out of the dark tunnel has a say in it.
    const most: f64 = if (light_picture.findsFar(adapter_class.current())) 6 else 25;
    // At 50 metres the last probes at `low` fade out on it, and at 60 there are none. A software adapter would draw `medium` for minutes.
    const ways: []const struct { components.EnvironmentBouncedLight, f32 } = if ((try headless.sharedDevice()).software) &.{ .{ .low, 50 }, .{ .low, 60 } } else &.{ .{ .low, 47 }, .{ .low, 50 }, .{ .low, 60 }, .{ .medium, 100 }, .{ .medium, 120 } };
    for (ways) |way| {
        const quality, const metres = way;
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, 0), math.vec3(0, 1.7 + metres / 100, -metres));
        view.fov_y = math.toRadians(20);
        view.far = 300;
        const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
        var pictures: [2][]const u8 = @splat(&.{});
        defer for (pictures) |picture| allocator.free(picture);
        for ([_]bool{ false, true }, &pictures) |inside, *picture| {
            var world = World.init(allocator);
            defer world.deinit();
            try farFront(&world, quality, metres, inside);
            picture.* = try pixelsAt(&renderer, &world, view, across, down, null);
        }
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "far front {t} {d:.0}", .{ quality, metres }), across, down, &.{ pictures[0], pictures[1] });
        for ([_]f32{ -6.5, 0, 6.5 }) |x| for ([_]f32{ 0.6, 1.4, 2.5, 4, 5.5, 7 }) |y| {
            const at = placeOf(seen, across, down, .{ x, y, -metres }).?;
            const right = greenOf(pictures[0], across, at[0] - 1, at[1] - 1, 3, 3);
            const has = greenOf(pictures[1], across, at[0] - 1, at[1] - 1, 3, 3);
            const said = "{t}: {d:.0} m off the front has {d:.0} at {d:.1} m to the side and {d:.1} m up, and {d:.0} from outdoors\n";
            lab.say(said, .{ quality, metres, has, x, y, right });
            if (@abs(has - right) <= most) continue;
            std.debug.print(said, .{ quality, metres, has, x, y, right });
            good = false;
        };
    }
    try testing.expect(good);
}

test "bounced_light: far_front: nothing is lit in a closed tunnel longer than the rays reach" {
    try closedTunnel();
}

test "bounced_light: far_front: nothing is lit in a closed tunnel either where no rays go out for what is far away" {
    try withoutFarRays(closedTunnel);
}

fn closedTunnel() !void {
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 480;
    const down = 270;
    const long = 400;
    var world = World.init(allocator);
    defer world.deinit();
    const paint = painted(.{ 0.75, 0.72, 0.68 }, 0, 0.95);
    try build(&world, .{ -2.6, -0.3, -long }, .{ 2.6, 0, 3 }, paint);
    try build(&world, .{ -2.6, 3, -long }, .{ 2.6, 3.3, 3 }, paint);
    for ([_][2]f32{ .{ -2.6, -2 }, .{ 2, 2.6 } }) |wall| try build(&world, .{ wall[0], 0, -long }, .{ wall[1], 3, 3 }, paint);
    for ([_]f32{ -long, 3 }) |end| try build(&world, .{ -2.6, -0.3, end - 0.3 }, .{ 2.6, 3.3, end + 0.3 }, paint);
    // The rays end between 250 and 300 metres. Edges on both sides of that: a pixel there has a second surface.
    for ([_]f32{ 200, 240, 265, 285, 330, 380 }, 0..) |away, i| {
        const x: f32 = if (i % 2 == 0) -2 else 1.2;
        try build(&world, .{ x, 0, -away - 0.8 }, .{ x + 0.8, 1.6, -away }, paint);
    }
    _ = try brightSky(&world, .low);
    // A scene without a sun has the one that every scene begins with, and past its shadows that shines through a roof.
    try shine(&world, .directional, aimed(.{ 0, 20, 0 }, -40, 0), .{ 1, 1, 1 }, 0);
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, 0), math.vec3(0, 1.55, -long));
    view.fov_y = math.toRadians(1.6);
    view.far = 600;
    const picture = try pixelsAt(&renderer, &world, view, across, down, null);
    defer allocator.free(picture);
    try lab.showPictures("far front closed", across, down, &.{picture});
    var most: f64 = 0;
    var lit: u32 = 0;
    for (0..down) |y| for (0..across) |x| {
        const has = greenOf(picture, across, x, y, 1, 1);
        most = @max(most, has);
        if (has > 40) lit += 1;
    };
    lab.say("the closed tunnel has {d:.0} at most and {d} light pixels\n", .{ most, lit });
    if (lit == 0) return;
    std.debug.print("the closed tunnel has {d} light pixels, {d:.0} at most\n", .{ lit, most });
    return error.TestUnexpectedResult;
}

test "bounced_light: far_front: past the last probes the end wall of a closed hall is as light as from near" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    const across = 480;
    const down = 270;
    var good = true;
    // The end wall stands a few metres past the last probes. A software adapter would draw `medium` for minutes.
    const halls: []const struct { components.EnvironmentBouncedLight, f32 } = if ((try headless.sharedDevice()).software) &.{.{ .low, 53 }} else &.{ .{ .low, 53 }, .{ .medium, 105 } };
    for (halls) |hall| {
        const quality, const long = hall;
        var world = World.init(allocator);
        defer world.deinit();
        const paint = painted(.{ 0.7, 0.62, 0.45 }, 0, 0.95);
        try build(&world, .{ -4.3, -0.3, -long - 0.3 }, .{ 4.3, 0, 5 }, paint);
        try build(&world, .{ -4.3, 5, -long - 0.3 }, .{ 4.3, 5.3, 5 }, paint);
        for ([_][2]f32{ .{ -4.3, -4 }, .{ 4, 4.3 } }) |wall| try build(&world, .{ wall[0], 0, -long - 0.3 }, .{ wall[1], 5, 5 }, paint);
        for ([_][2]f32{ .{ -long - 0.3, -long }, .{ 5, 5.3 } }) |end| try build(&world, .{ -4, 0, end[0] }, .{ 4, 5, end[1] }, paint);
        var panel = paint;
        panel.emissive = .{ 1, 0.95, 0.85, 1 };
        panel.emissive_strength = 5;
        var z: f32 = 12 - long;
        while (z < 3) : (z += 15) try build(&world, .{ -1, 4.95, z - 1 }, .{ 1, 4.99, z + 1 }, panel);
        _ = try brightSky(&world, quality);
        // Else it would have the sun that every scene begins with, and past its shadows that shines through a roof.
        try shine(&world, .directional, aimed(.{ 0, 20, 0 }, -40, 0), .{ 1, 1, 1 }, 0);
        var means: [2]f64 = @splat(0);
        for ([_]f32{ 14 - long, 0 }, &means) |stands, *mean| {
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, stands), math.vec3(0, 2.5, -long));
            view.fov_y = 2 * std.math.atan(3.5 / (long + stands));
            view.far = 200;
            const seen = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, across) / @as(f32, down)));
            const picture = try pixelsAt(&renderer, &world, view, across, down, null);
            defer allocator.free(picture);
            var name: [40]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "far front hall {t} {d:.0}", .{ quality, long + stands }), across, down, &.{picture});
            var places: f64 = 0;
            for ([_]f32{ -3, -1.5, 0, 1.5, 3 }) |x| for ([_]f32{ 1, 2.5, 4 }) |y| {
                const at = placeOf(seen, across, down, .{ x, y, -long }).?;
                mean.* += greenOf(picture, across, at[0] - 2, at[1] - 2, 5, 5);
                places += 1;
            };
            mean.* /= places;
        }
        const said = "{t}: the hall's end wall has {d:.1} from {d:.0} m, and {d:.1} from near\n";
        lab.say(said, .{ quality, means[1], long, means[0] });
        if (means[1] < means[0] * 1.25 and means[1] > means[0] * 0.8) continue;
        std.debug.print(said, .{ quality, means[1], long, means[0] });
        good = false;
    }
    try testing.expect(good);
}

test "bounced_light: far_front: whoever turns round or walks in a dark closed hall sees no sky beside thin things" {
    try turnsRound();
}

test "bounced_light: far_front: where no rays go out for what is far away a dark closed hall has no sky beside thin things either" {
    try withoutFarRays(turnsRound);
}

fn turnsRound() !void {
    // Longer than the last probes at `low` reach, and with a bright sky around it.
    const long = 100;
    const live = try Live.init();
    defer live.deinit();
    const paint = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.95);
    for ([_][2][3]f32{
        .{ .{ -4.5, -0.3, -long - 0.5 }, .{ 4.5, 0, 6 } }, .{ .{ -4.5, 5, -long - 0.5 }, .{ 4.5, 5.5, 6 } },
        .{ .{ -4.5, 0, -long - 0.5 }, .{ -4, 5, 6 } },     .{ .{ 4, 0, -long - 0.5 }, .{ 4.5, 5, 6 } },
        .{ .{ -4, 0, -long - 0.5 }, .{ 4, 5, -long } },    .{ .{ -4, 0, 5.5 }, .{ 4, 5, 6 } },
        // Past the last probes a rail and two crates.
        .{ .{ -3, 1, -80.1 }, .{ 3, 1.08, -80 } },         .{ .{ -3.4, 0, -76 }, .{ -2, 1.4, -74.6 } },
        .{ .{ 2, 0, -92 }, .{ 3.2, 1.2, -90.8 } },
    }) |box| try build(&live.world, box[0], box[1], paint);
    // And poles thinner than a texel.
    for ([_]f32{ -66, -72, -78, -84, -90, -96 }, 0..) |z, i| {
        const x: f32 = @as(f32, @floatFromInt(i)) - 2.5;
        try build(&live.world, .{ x, 0, z - 0.06 }, .{ x + 0.12, 5, z }, paint);
    }
    // Past its shadows the sun shines through a roof, and a scene without one has the engine's own.
    try shine(&live.world, .directional, aimed(.{ 0, 20, 0 }, -40, 25), .{ 1, 0.95, 0.85 }, 0);
    _ = try brightSky(&live.world, .low);
    var back: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, 0), math.vec3(0, 1.7, 5));
    back.far = 400;
    var ahead: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, 0), math.vec3(0, 1.7, -long));
    ahead.fov_y = math.toRadians(20);
    ahead.far = 400;
    live.from = back;
    try live.frames(200);
    var good = true;
    for ([_][]const u8{ "the first turn", "the second turn", "the walk" }, 0..) |name, time| {
        live.from = ahead;
        for (0..12) |frame| {
            // Ten centimetres a picture to one side: what stood behind a pole comes into view.
            if (time == 2) live.from.pos[0] = 0.1 * @as(f32, @floatFromInt(frame));
            try live.frames(1);
            const picture = try live.shown();
            defer allocator.free(picture);
            var lit: usize = 0;
            var most: f64 = 0;
            for (0..live.target.height) |y| for (0..live.target.width) |x| {
                const has = greenOf(picture, live.target.width, x, y, 1, 1);
                most = @max(most, has);
                lit += @intFromBool(has > 12);
            };
            lab.say("{s}, picture {d}: {d} light pixels, {d:.0} at most\n", .{ name, frame, lit, most });
            if (lit == 0) continue;
            std.debug.print("{s}, picture {d}: {d} light pixels, {d:.0} at most\n", .{ name, frame, lit, most });
            good = false;
        }
        live.from = back;
        try live.frames(30);
    }
    try testing.expect(good);
}
