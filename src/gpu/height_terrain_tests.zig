//! **Height-mapped terrain on a real device** (docs/RENDERING.md → "Height
//! maps"): the vertices the GPU writes are the ones `height_tiles.vertex`
//! works out, so what the core tests prove about edges is true of the picture;
//! no background is seen through the ground from anywhere over it; a moving
//! camera is given a few tiles a frame and never a hole; a still one writes
//! nothing; memory keeps to its ceiling.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const height_terrain = @import("height_terrain.zig");
const submit = @import("submit.zig");
const gpu_errors = @import("gpu_errors.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const height_tiles = @import("../terrain/height_tiles.zig");
const landscape = @import("../terrain/landscape.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const HeightMap = height_map.HeightMap;
const Scale = height_map.Scale;
const width: u32 = 160;
const height: u32 = 120;

fn groundOf(side: u32) !HeightMap {
    return HeightMap.init(allocator, side, try landscape.samples(allocator, side, .{}));
}

/// A world with the map in it, as the Session's side table would put it there.
fn worldOf(map: *const HeightMap, scale: Scale, unlit: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Land");
    try world.setComponent(entity, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = scale.size, .height = scale.height };
    terrain.setHeightmap("land.r16");
    terrain.setMaterial("#40c040");
    try world.setComponent(entity, components.Terrain, terrain);
    try world.setComponent(entity, height_map.Handle, .{ .map = map, .id = 1 });
    if (unlit) {
        var material = components.MaterialComponent{};
        material.unlit = true;
        material.base_color = .{ 0, 1, 0, 1 };
        try world.setComponent(entity, components.MaterialComponent, material);
    }
    return world;
}

fn lookFrom(eye: [3]f32, target: [3]f32) world_renderer.EntityCamera {
    const forward = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    const side = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0.001)));
    return .{
        .pos = .{ eye[0], eye[1], eye[2], 0 },
        .forward = forward,
        .up = math.cross3(side, forward),
        .fov_y = 1.0,
        .near = 0.1,
        .far = 20000,
    };
}

fn readVertices(buffer: wgpu.WGPUBuffer) ![]Vertex {
    const device = try headless.sharedDevice();
    const count = height_tiles.tile_vertices * height_tiles.tile_vertices;
    const size: u64 = count * @sizeOf(Vertex);
    const readback = compute.createReadbackBuffer(device.device, "tile readback", size);
    defer wgpu.wgpuBufferRelease(readback);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = .{ .data = "tile", .length = 4 } });
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, buffer, 0, readback, 0, size);
    submit.submitEncoder(device.queue, encoder, "tile");
    const mapped = compute.mapBufferSync(device.instance, readback, size) orelse return error.MapFailed;
    defer wgpu.wgpuBufferUnmap(readback);
    const out = try allocator.alloc(Vertex, count);
    @memcpy(std.mem.sliceAsBytes(out), mapped[0..@intCast(size)]);
    return out;
}

fn viewOf(map: *const HeightMap, scale: Scale, eye: [3]f32, whole: bool) height_terrain.View {
    return .{ .entity = 5, .map = map, .id = 1, .scale = scale, .stretch = .{ 1, 1, 1 }, .eye = eye, .pixels = 1080, .whole = whole, .glance = false };
}

test "height_terrain: the GPU writes the vertices the arithmetic says, and every shared edge to the bit" {
    var map = try groundOf(1025);
    defer map.deinit();
    try writesWhatIsSaid(&map);
}

test "height_terrain: the same of a map that curves between its samples" {
    const side = 257;
    var map = try HeightMap.initCurved(allocator, side, try landscape.samples(allocator, side, .{}), 4);
    defer map.deinit();
    try writesWhatIsSaid(&map);
}

fn writesWhatIsSaid(map: *const HeightMap) !void {
    const device = try headless.sharedDevice();
    const scale = Scale.of(1024, 200);
    var field = height_terrain.Field{};
    defer field.deinit(allocator);
    field.begin();
    const picks = try field.choose(allocator, device.device, device.queue, viewOf(map, scale, .{ 30, 130, -80 }, true));
    try expect(picks.len > 20);
    for (picks) |pick| try field.need(allocator, pick);
    field.finish(allocator, device.device, device.queue);

    const chosen = field.chosen;
    // Edge vertices by the sample they are of: two tiles that both have one
    // there, of one level or of two, must have written the same bits. (Not by
    // where they stand: one that has slid all the way stands on its neighbour,
    // which may have a hair of its own slide to go.)
    var shared: std.AutoHashMap([2]u32, [6]u32) = .init(allocator);
    defer shared.deinit();
    var blended: usize = 0;
    for (picks) |pick| {
        const vertices = try readVertices((try field.meshOf(allocator, device.device, pick)).?.vertex_buffer);
        defer allocator.free(vertices);
        const blend = height_tiles.Blend.of(chosen.grid, chosen.eye, &chosen.reach, pick.key);
        if (blend == .some) blended += 1;
        for (vertices, 0..) |vertex, index| {
            const across: u32 = @intCast(index % height_tiles.tile_vertices);
            const down: u32 = @intCast(index / height_tiles.tile_vertices);
            const wanted = height_tiles.vertex(map, scale, chosen.grid, chosen.eye, &chosen.reach, pick.key, across, down);
            errdefer std.debug.print("tile {any} vertex {d},{d}: {any} for {any}\n", .{ pick.key, across, down, vertex, wanted });
            try std.testing.expectApproxEqAbs(wanted[0], vertex.px, 0.01);
            try std.testing.expectApproxEqAbs(wanted[1], vertex.py, 0.01);
            try std.testing.expectApproxEqAbs(wanted[2], vertex.pz, 0.01);
            const length = @sqrt(vertex.nx * vertex.nx + vertex.ny * vertex.ny + vertex.nz * vertex.nz);
            try std.testing.expectApproxEqAbs(@as(f32, 1), length, 1e-4);
            try expect(vertex.ny > 0);
            if (across % 64 != 0 and down % 64 != 0) continue;
            // Only where the tile is drawn, its own quadrants' edges.
            const quadrant = (@min(across, 63) / 32) + (@min(down, 63) / 32) * 2;
            if (pick.quadrants & (@as(u4, 1) << @intCast(quadrant)) == 0) continue;
            const bits: [6]u32 = @bitCast([6]f32{ vertex.px, vertex.py, vertex.pz, vertex.nx, vertex.ny, vertex.nz });
            const seen = try shared.getOrPutValue(height_tiles.sampleOf(map, pick.key, across, down), bits);
            try expectEqual(seen.value_ptr.*, bits);
        }
    }
    try expect(blended > 4);
}

/// Whether every ray of a picture meets the map: its corners reach the lowest
/// the ground can be, height 0, inside the square.
fn landsOnMap(camera: world_renderer.EntityCamera, scale: Scale) bool {
    const tall = @tan(camera.fov_y * 0.5);
    const wide = tall * @as(f32, width) / @as(f32, height);
    const side = math.normalize3(math.cross3(camera.forward, camera.up));
    for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } }) |corner| {
        const way = camera.forward + camera.up * math.splat3(tall * corner[1]) + side * math.splat3(wide * corner[0]);
        if (way[1] >= 0) return false;
        const along = camera.pos[1] / -way[1];
        const x = camera.pos[0] + way[0] * along;
        const z = camera.pos[2] + way[2] * along;
        if (@max(@abs(x), @abs(z)) >= scale.size * 0.5) return false;
    }
    return true;
}

test "height_terrain: no background is seen through the ground, near, far and from above" {
    const device = try headless.sharedDevice();
    var map = try groundOf(2049);
    defer map.deinit();
    const scale = Scale.of(4096, 500);
    var world = try worldOf(&map, scale, true);
    defer world.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var random = std.Random.DefaultPrng.init(0x7E24);
    for (0..24) |trial| {
        // Walking height, over the hills, and far up, nearer the middle there.
        const over: f32, const spread: f32 = switch (trial % 3) {
            0 => .{ 1.7, 2000 },
            1 => .{ 120, 1800 },
            else => .{ 900, 600 },
        };
        const x = (random.random().float(f32) - 0.5) * spread;
        const z = (random.random().float(f32) - 0.5) * spread;
        const ground = map.heightAt(scale, x, z).?;
        const eye = [3]f32{ x, ground + over, z };
        // Down steeply enough that every ray ends on the map.
        const away: f32 = over * @as(f32, if (trial % 3 == 2) 0.25 else 0.6);
        const turn = random.random().float(f32) * std.math.tau;
        var camera = lookFrom(eye, .{ x + away * @cos(turn), ground, z + away * @sin(turn) });
        try expect(landsOnMap(camera, scale));
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(pixels);
        for (0..height) |row| for (0..width) |column| {
            const pixel = support.pixelAt(pixels, width, @intCast(column), @intCast(row));
            if (pixel[1] > 200 and pixel[0] < 60 and pixel[2] < 60) continue;
            std.debug.print("eye {any}: {any} at {d},{d}\n", .{ eye, pixel, column, row });
            return error.HoleInTheGround;
        };
    }
    try expect(renderer.height_terrains.stats.bytes() <= height_terrain.most_tiles * height_terrain.tile_bytes);
}

test "height_terrain: a still camera writes nothing again and draws the same bytes" {
    const device = try headless.sharedDevice();
    var map = try groundOf(1025);
    defer map.deinit();
    const scale = Scale.of(1024, 200);
    var world = try worldOf(&map, scale, false);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = lookFrom(.{ 0, 180, 200 }, .{ 0, 60, 0 });
    const first = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(first);
    const stats = renderer.height_terrains.stats;
    try expect(stats.copied > 0 and stats.written > 0);
    // Some of the map is behind the camera: not all of it was drawn.
    try expect(renderer.frameStats().triangles < 1024 * 1024 * 2);
    const second = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(second);
    try expectEqual(stats.copied, renderer.height_terrains.stats.copied);
    try expectEqual(stats.written, renderer.height_terrains.stats.written);
    try reference_picture.expectExact(device.repeats, first, second);

    // The map gone (its file is being read again), nothing is drawn and the
    // tiles are let go.
    for (world.entitiesWith(height_map.Handle)) |entity| {
        world.removeComponent(entity, height_map.Handle);
        break;
    }
    for (0..3) |_| allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null));
    try expectEqual(@as(usize, 0), renderer.height_terrains.stats.tiles);
}

test "height_terrain: tiles whose vertices a GPU error drops are written for the next frame" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const device = try headless.sharedDevice();
    var map = try groundOf(257);
    defer map.deinit();
    var world = try worldOf(&map, Scale.of(256, 60), true);
    defer world.deinit();
    var camera = lookFrom(.{ 0, 60, 120 }, .{ 0, 20, 0 });
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]bool{ false, true }) |*picture, lost| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        if (lost) {
            // They are the first thing a frame submits.
            gpu_errors.report("validation", "one a test makes");
            allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null));
            try expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
            try expectEqual(@as(u64, 0), renderer.height_terrains.stats.written);
        }
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    }
    defer for (pictures) |picture| allocator.free(picture);
    try reference_picture.expectSame(pictures[0], pictures[1]);
}

/// Samples squared of the map under the drawn quadrants.
fn areaOf(map: *const HeightMap, picks: []const height_tiles.Pick) u64 {
    var area: u64 = 0;
    for (picks) |pick| for (0..4) |quadrant| {
        if (pick.quadrants & (@as(u4, 1) << @intCast(quadrant)) == 0) continue;
        const right: u32 = @intCast(quadrant & 1);
        const down: u32 = @intCast(quadrant >> 1);
        const low = height_tiles.sampleOf(map, pick.key, right * 32, down * 32);
        const high = height_tiles.sampleOf(map, pick.key, right * 32 + 32, down * 32 + 32);
        area += @as(u64, high[0] - low[0]) * (high[1] - low[1]);
    };
    return area;
}

test "height_terrain: a flight is given a few tiles a frame, the whole map is drawn in every one, and memory keeps to what the view needs" {
    const device = try headless.sharedDevice();
    var map = try groundOf(2049);
    defer map.deinit();
    const scale = Scale.of(2048, 300);
    var field = height_terrain.Field{};
    defer field.deinit(allocator);
    var copied: u64 = 0;
    var most: usize = 0;
    // Low over the hills at 600 m/s (60 frames a second), where no tile is ever
    // late, and at 3,600, where some are and a coarser one stands in.
    for ([_]f32{ 10, 60 }, [_]usize{ 190, 31 }, [_]bool{ false, true }) |speed, frames, late| {
        var waited = false;
        for (0..frames) |frame| {
            const along = @as(f32, @floatFromInt(frame)) * speed - 950;
            field.begin();
            const picks = try field.choose(allocator, device.device, device.queue, viewOf(&map, scale, .{ along, 220, along * 0.4 }, false));
            try expectEqual(@as(u64, 2048 * 2048), areaOf(&map, picks));
            for (picks) |pick| try field.need(allocator, pick);
            field.finish(allocator, device.device, device.queue);
            // The first look copies all it needs; after it, no frame does.
            if (frame > 0) try expect(field.stats.copied - copied <= height_terrain.tiles_per_frame);
            copied = field.stats.copied;
            if (field.stats.missing > 0) waited = true;
            most = @max(most, field.stats.tiles);
        }
        try expectEqual(late, waited);
    }
    try expect(most < 520);

    // A cut to the far corner: everything there in the one frame.
    field.begin();
    _ = try field.choose(allocator, device.device, device.queue, viewOf(&map, scale, .{ -900, 150, 900 }, false));
    field.finish(allocator, device.device, device.queue);
    try expectEqual(@as(usize, 0), field.stats.missing);
}
