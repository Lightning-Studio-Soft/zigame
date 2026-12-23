//! **What grows on the ground, on a real device** (docs/RENDERING.md → "What
//! grows on the ground"): red cones grown by rule on a flat map are drawn
//! near the eye, fewer where the eye stands far enough that the growth thins,
//! none past its draw distance; a cell nobody looks at is let go.
const std = @import("std");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const height_scatter = @import("height_scatter.zig");
const scatter = @import("../terrain/scatter.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const HeightMap = height_map.HeightMap;

const width: u32 = 400;
const height: u32 = 300;
const side: u32 = 257;
/// The ground stands 10 m over black.
const ground: f32 = 10;

fn flatWorld(world: *World, map: *const HeightMap) !void {
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = side - 1, .height = 40 };
    terrain.setHeightmap("flat.r16");
    terrain.setMaterial("#8a8a8a");
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = map, .id = 1 });
    var growth = components.TerrainScatter{};
    var cones = components.ScatterRule{ .density = 0.05, .spacing = 1.5, .slope_max = 90, .draw_distance = 60, .scale = .{ 0.6, 2, 0.6, 0 }, .seed = 3 };
    cones.setMesh("cone");
    cones.setMaterial("#d02020");
    _ = growth.add(cones);
    try world.setComponent(land, components.TerrainScatter, growth);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -1, 0.2))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
}

const Seen = struct { drawn: usize, red: usize };

fn look(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *World, eye: [3]f32, target: [3]f32, name: []const u8) !Seen {
    const forward = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    const across = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0.001)));
    const camera = world_renderer.EntityCamera{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = forward, .up = math.cross3(across, forward), .fov_y = 1.05, .near = 0.1, .far = 4000 };
    const pixels = try headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    if (std.c.getenv("ZIGAME_TERRAIN_PNG_DIR")) |folder| {
        const bytes = try png.encodeRgba(allocator, width, height, pixels);
        defer allocator.free(bytes);
        const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
    }
    var red: usize = 0;
    for (0..height) |row| for (0..width) |column| {
        const pixel = support.pixelAt(pixels, width, @intCast(column), @intCast(row));
        if (pixel[0] > 90 and @as(u32, pixel[0]) > @as(u32, pixel[1]) * 2 and @as(u32, pixel[0]) > @as(u32, pixel[2]) * 2) red += 1;
    };
    return .{ .drawn = renderer.height_scatter.drawn, .red = red };
}

fn reachOf(world: *World, metres: f32) void {
    const land = world.entitiesWith(components.TerrainScatter)[0];
    world.getComponentMut(land, components.TerrainScatter).?.rules[0].draw_distance = metres;
}

test "height_scatter: the growth is drawn near the eye, thinned farther off and gone past its draw distance" {
    const device = try headless.sharedDevice();
    const samples = try allocator.alloc(u16, side * side);
    @memset(samples, @intFromFloat(ground / 40 * 65535));
    var map = try HeightMap.init(allocator, side, samples);
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try flatWorld(&world, &map);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    // Standing in it, looking along the ground.
    const near = try look(device, &renderer, &world, .{ 0, ground + 4, 30 }, .{ 0, ground, 0 }, "scatter-near.png");
    // 50 m straight over it: everything in view is 50 to 60 m off, where a
    // reach of 60 m keeps half or less; a reach of 1000 m keeps it all.
    const over = [3]f32{ 0, ground + 50, 0.5 };
    const thinned = try look(device, &renderer, &world, over, .{ 0, ground, 0 }, "scatter-thinned.png");
    reachOf(&world, 1000);
    const whole = try look(device, &renderer, &world, over, .{ 0, ground, 0 }, "scatter-whole.png");
    reachOf(&world, 60);
    // 200 m up: nothing within reach.
    const far = try look(device, &renderer, &world, .{ 0, ground + 200, 0.5 }, .{ 0, ground, 0 }, "scatter-far.png");
    if (support.printMode()) std.debug.print("\n[scatter] drawn near {d} ({d} red px); 50 m over it {d} with a reach of 60 m, {d} with 1000 m; 200 m up {d} ({d} red px); {d} places kept\n", .{ near.drawn, near.red, thinned.drawn, whole.drawn, far.drawn, far.red, renderer.height_scatter.held });
    try expect(near.drawn > 100);
    try expect(near.red > 2000);
    try expect(thinned.drawn > 0 and thinned.drawn * 2 <= whole.drawn);
    try std.testing.expectEqual(@as(usize, 0), far.drawn);
    try std.testing.expectEqual(@as(usize, 0), far.red);
    try expect(renderer.height_scatter.held <= height_scatter.most_held);
}

test "height_scatter: a cell nobody has looked at for a while is let go" {
    var world = World.init(allocator);
    defer world.deinit();
    var cache = height_scatter.Cache{};
    defer cache.deinit(allocator);
    const placed = try allocator.alloc(scatter.Placed, 10);
    @memset(placed, std.mem.zeroes(scatter.Placed));
    _ = try cache.hold(allocator, .{ .entity = 1, .rule = 0, .x = 0, .z = 0 }, .{ .placed = placed, .low = 0, .high = 0, .signature = 1, .seen = 0 });
    for (0..500) |_| cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(@as(usize, 1), cache.cells.count());
    for (0..200) |_| cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(@as(usize, 0), cache.cells.count());
    try std.testing.expectEqual(@as(usize, 0), cache.held);
}

test "height_scatter: the wind of the frame before is kept beside this frame's, but not over a jump in time" {
    var world = World.init(allocator);
    defer world.deinit();
    var cache = height_scatter.Cache{};
    defer cache.deinit(allocator);
    cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(@as(u32, 0), cache.air[0].blows);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Weather, .{ .kind = .clear, .begun = true, .now_wind = .{ 22, 6, 0, 0 } });
    // The first windy frame has nothing before it.
    cache.begin(allocator, &world, 0);
    const first = cache.air[0];
    try std.testing.expectEqual(@as(u32, 1), first.blows);
    try std.testing.expectEqual(first, cache.air[1]);
    world.getComponentMut(sky, components.Weather).?.age += 9;
    cache.begin(allocator, &world, 0);
    const second = cache.air[0];
    try expect(second.round != first.round);
    try std.testing.expectEqual(first, cache.air[1]);
    // The other half of a split screen, drawn at the same moments: its own last
    // frame was the first moment too, not the picture drawn right before it.
    cache.begin(allocator, &world, 1);
    world.getComponentMut(sky, components.Weather).?.age += 9;
    cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(second, cache.air[1]);
    const third = cache.air[0];
    cache.begin(allocator, &world, 1);
    try std.testing.expectEqual(third, cache.air[0]);
    try std.testing.expectEqual(second, cache.air[1]);
    // The same moment drawn again stands still.
    cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(third, cache.air[0]);
    try std.testing.expectEqual(third, cache.air[1]);
    world.getComponentMut(sky, components.Weather).?.age += 100;
    cache.begin(allocator, &world, 0);
    try expect(cache.air[0].round != third.round);
    try std.testing.expectEqual(cache.air[0], cache.air[1]);
}
