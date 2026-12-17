//! **Streaming a big tile map, on a real device** (docs/RENDERING.md →
//! "Streaming big tile maps"): a generated 4096 x 4096 map draws with the
//! chunks near the camera and nothing else — the memory it holds and the time
//! a frame takes follow the view, not the map — and what is on screen is
//! exact: a streamed frame is the picture of the same map built whole.
//!
//! A whole 4096 x 4096 build is 16.7 million entries (1.6 GB) and cannot be
//! the comparison, so the big map is compared against a CROP of itself — the
//! cells around the camera, as their own small map placed where those cells
//! are — built whole the old way; and a 384 x 384 map is compared streamed
//! against whole directly, under orthographic, zoomed-out, tilted, rotated
//! and scaled views.
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const bench = @import("../harness/bench.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const tilemap_chunks = @import("tilemap_chunks.zig");
const png = @import("../image/png.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("../gpu/reference_picture.zig");

const allocator = std.testing.allocator;
const shot_width: u32 = 192;
const shot_height: u32 = 108;

/// The generated map's tile at `(col, row)`: four tile kinds and holes, in a
/// pattern that changes every cell and every chunk, so a tile drawn from the
/// wrong cell or a missing chunk shows.
fn tileAt(col: u32, row: u32) i32 {
    const value = (col *% 7 +% row *% 13 +% (col / 32) *% 3) % 5;
    return if (value == 4) -1 else @intCast(value);
}

/// The text of a `width` x `height` map of `tileAt`, starting at cell
/// `(col0, row0)` of the generated pattern.
fn mapText(alloc: std.mem.Allocator, col0: u32, row0: u32, width: u32, height: u32) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.ensureTotalCapacity(alloc, @as(usize, width) * height * 3);
    for (0..height) |row| {
        for (0..width) |col| {
            if (col > 0) text.appendAssumeCapacity(',');
            const tile = tileAt(col0 + @as(u32, @intCast(col)), row0 + @as(u32, @intCast(row)));
            if (tile < 0) {
                text.appendSliceAssumeCapacity("-1");
            } else {
                text.appendAssumeCapacity('0' + @as(u8, @intCast(tile)));
            }
        }
        try text.append(alloc, '\n');
    }
    return text.toOwnedSlice(alloc);
}

/// A 2 x 2 sheet of 8-pixel tiles: red, green, blue, yellow.
fn tilesetPng(alloc: std.mem.Allocator) ![]u8 {
    const colors = [4][4]u8{ .{ 230, 30, 30, 255 }, .{ 30, 200, 40, 255 }, .{ 40, 60, 230, 255 }, .{ 230, 210, 40, 255 } };
    var pixels: [16 * 16 * 4]u8 = undefined;
    for (0..16) |row| {
        for (0..16) |col| {
            const tile = (row / 8) * 2 + col / 8;
            @memcpy(pixels[(row * 16 + col) * 4 ..][0..4], &colors[tile]);
        }
    }
    return png.encodeRgba(alloc, 16, 16, &pixels);
}

const Project = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Project {
        var project: Project = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets");
        const sheet = try tilesetPng(allocator);
        defer allocator.free(sheet);
        try project.write("assets/tiles.png", sheet);
        return project;
    }

    fn write(self: *Project, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }
};

/// A world holding one `Tilemap` of `map` placed by `transform`.
fn mapWorld(map: []const u8, transform: Transform, width: u32, height: u32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const level = try world.createNamedEntity("Level");
    try world.setComponent(level, Transform, transform);
    var tile_map = components.Tilemap{ .tile_size = math.vec2(8, 8), .columns = 2, .width = width, .height = height, .filter = .nearest };
    tile_map.setTileset("assets/tiles.png");
    tile_map.setMap(map);
    try world.setComponent(level, components.Tilemap, tile_map);
    return world;
}

fn orthoCamera(x: f32, y: f32, half_height: f32) world_renderer.EntityCamera {
    return .{
        .pos = math.vec3(x, y, 20),
        .forward = math.vec3(0, 0, -1),
        .up = math.vec3_up,
        .fov_y = 0,
        .near = 0.1,
        .far = 100,
        .mode = .orthographic,
        .ortho_size = half_height,
    };
}

fn shoot(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *const World, camera: world_renderer.EntityCamera) ![]u8 {
    return headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), shot_width, shot_height, 0, null);
}

/// How many pixels are not the clear colour.
fn drawnPixels(pixels: []const u8) usize {
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    const clear_b: u8 = @intFromFloat(@round(world_renderer.clear_color[2] * 255.0));
    var drawn: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (pixels[index] != clear_r or pixels[index + 2] != clear_b) drawn += 1;
    }
    return drawn;
}

fn expectSamePixels(what: []const u8, expected: []const u8, actual: []const u8) !void {
    reference_picture.expectSame(expected, actual) catch |err| {
        std.debug.print("[tilemap stream] {s}\n", .{what});
        return err;
    };
}

test "a streamed map is the picture of the same map built whole, under every kind of view" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    const side: u32 = 384;
    const text = try mapText(allocator, 0, 0, side, side);
    defer allocator.free(text);
    try project.write("assets/level.map", text);

    var streamed = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer streamed.deinit();
    streamed.setAssetRoot(project.root());
    var whole = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer whole.deinit();
    whole.setAssetRoot(project.root());
    whole.tilemap_streaming.stream_above_cells = std.math.maxInt(u64);

    const turned = Transform.ident.withRotation(math.vec3(0, 0, 1), math.toRadians(30)).translate(math.vec3(40, -25, 0));
    var tilted = turned;
    tilted.scale = math.vec3(1.5, 0.75, 1);
    const cases = [_]struct { name: []const u8, transform: Transform, camera: world_renderer.EntityCamera, streams_less: bool }{
        .{ .name = "ortho, a few chunks", .transform = Transform.ident, .camera = orthoCamera(192, 192, 20), .streams_less = true },
        .{ .name = "ortho, the whole map", .transform = Transform.ident, .camera = orthoCamera(192, 192, 200), .streams_less = false },
        .{ .name = "ortho, a corner half off the map", .transform = Transform.ident, .camera = orthoCamera(2, 381, 15), .streams_less = true },
        .{ .name = "perspective, tilted to the horizon", .transform = Transform.ident, .camera = world_renderer.EntityCamera.lookingAt(math.vec3(120, 60, 30), math.vec3(220, 240, 0)), .streams_less = true },
        .{ .name = "rotated and scaled map, perspective", .transform = tilted, .camera = world_renderer.EntityCamera.lookingAt(math.vec3(150, 120, 60), math.vec3(200, 260, 0)), .streams_less = true },
    };
    for (cases) |case| {
        var world = try mapWorld("assets/level.map", case.transform, side, side);
        defer world.deinit();
        const expected = try shoot(device, &whole, &world, case.camera);
        defer allocator.free(expected);
        const actual = try shoot(device, &streamed, &world, case.camera);
        defer allocator.free(actual);
        // The premise: the map is on screen, and the whole build drew it whole.
        try std.testing.expect(drawnPixels(expected) > shot_width * shot_height / 8);
        try std.testing.expectEqual(@as(usize, 0), whole.tilemap_streams.count());
        try std.testing.expect(streamed.tilemapStreamStats().resident_chunks > 0);
        // A view of part of the map drew part of it: streaming, not a whole
        // build under another name.
        if (case.streams_less) try std.testing.expect(streamed.sprite_instances.items.len < whole.sprite_instances.items.len);
        try expectSamePixels(case.name, expected, actual);
    }
}

/// Milliseconds since `began`.
fn since(began: i64) i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - began;
}

fn now() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

test "a 4096 x 4096 map streams: memory and frame time follow the view, and what is on screen is exact" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    const side: u32 = 4096;
    const generating = now();
    const text = try mapText(allocator, 0, 0, side, side);
    try project.write("assets/huge.map", text);
    const text_bytes = text.len;
    allocator.free(text);
    const generated_ms = since(generating);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(project.root());
    var world = try mapWorld("assets/huge.map", Transform.ident, side, side);
    defer world.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, shot_width, shot_height);
    defer target.deinit();

    // The first frame reads and parses the 16.7-million-cell file.
    const parsing = now();
    try renderer.render(&world, orthoCamera(100, 100, 12).camera(), &target, 0);
    const first_ms = since(parsing);
    const grid = renderer.assets.tilemap("assets/huge.map").?;
    try std.testing.expectEqual(side, grid.width);
    try std.testing.expectEqual(side, grid.height);

    // A tour: the four corners, the middle, then a pan of forty frames.
    var stops: std.ArrayList([2]f32) = .empty;
    defer stops.deinit(allocator);
    try stops.appendSlice(allocator, &.{ .{ 12, 12 }, .{ 4084, 12 }, .{ 12, 4084 }, .{ 4084, 4084 }, .{ 2048, 2048 } });
    for (0..40) |step| try stops.append(allocator, .{ 1000 + @as(f32, @floatFromInt(step)) * 9.5, 3000 - @as(f32, @floatFromInt(step)) * 4.25 });
    var slowest_ms: i64 = 0;
    var total_ms: i64 = 0;
    var most_chunks: usize = 0;
    var most_entries: usize = 0;
    var most_instances: usize = 0;
    for (stops.items) |stop| {
        const began = now();
        try renderer.render(&world, orthoCamera(stop[0], stop[1], 12).camera(), &target, 0);
        const took = since(began);
        slowest_ms = @max(slowest_ms, took);
        total_ms += took;
        const stats = renderer.tilemapStreamStats();
        most_chunks = @max(most_chunks, stats.resident_chunks);
        most_entries = @max(most_entries, stats.resident_entries);
        most_instances = @max(most_instances, renderer.sprite_instances.items.len);
    }
    // A kept entry: the 80-byte instance plus its layer, y and bind group.
    const entry_bytes = @sizeOf(@import("../gpu/gpu_types.zig").SpriteInstance) + 16;
    std.debug.print("\n[tilemap stream] 4096x4096: {d} MB of text generated in {d} ms; first frame (read + parse) {d} ms; " ++
        "{d} frames, slowest {d} ms, mean {d} ms; at most {d} chunks / {d} entries (~{d} KB) kept, {d} instances drawn; " ++
        "a whole build would hold {d} entries (~{d} MB)\n", .{
        text_bytes / (1024 * 1024),
        generated_ms,
        first_ms,
        stops.items.len,
        slowest_ms,
        @divTrunc(total_ms, @as(i64, @intCast(stops.items.len))),
        most_chunks,
        most_entries,
        most_entries * entry_bytes / 1024,
        most_instances,
        @as(usize, side) * side,
        @as(usize, side) * side * entry_bytes / (1024 * 1024),
    });
    // Memory: what is kept is bounded by the budget, never by the map.
    try std.testing.expect(most_chunks <= renderer.tilemap_streaming.max_resident_chunks);
    try std.testing.expect(most_entries <= @as(usize, renderer.tilemap_streaming.max_resident_chunks) * tilemap_chunks.chunk_cells * tilemap_chunks.chunk_cells);
    // What is drawn is the view's handful of chunks (a 43 x 24 m window
    // touches at most 3 x 2 of them), not sixteen million quads.
    try std.testing.expect(most_instances <= 3 * 3 * tilemap_chunks.chunk_cells * tilemap_chunks.chunk_cells);
    try std.testing.expect(renderer.sprite_instance_capacity <= 16 * 1024);
    // Time: a frame costs what the view costs. The slowest of many frames is
    // the one a busy machine stalls, so it fails a run only on a clock that
    // can be trusted (`bench.clockVerdict`: not in CI, not beside another
    // build); the numbers above are the measurement either way.
    const clock = bench.clockVerdict();
    if (clock.trusted) {
        try std.testing.expect(slowest_ms < 250);
    } else std.debug.print("tilemap streaming: the slowest frame is not judged: {s}\n", .{clock.reason});

    // Exact: three views of the big map against a crop of it built whole.
    var whole = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer whole.deinit();
    whole.setAssetRoot(project.root());
    const crop_width: u32 = 64;
    const crop_height: u32 = 40;
    for ([_][2]u32{ .{ 100, 100 }, .{ 2048, 1200 }, .{ 4060, 4070 } }, 0..) |center, index| {
        // Cells [col0, col0 + 64) x [row0, row0 + 40), the camera over their middle.
        const col0 = center[0] - crop_width / 2;
        const row0 = center[1] - crop_height / 2;
        const crop = try mapText(allocator, col0, row0, crop_width, crop_height);
        defer allocator.free(crop);
        var name_buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "assets/crop{d}.map", .{index});
        try project.write(name, crop);
        // Cell (col, row) of the big map sits at local (col, 4095 - row); the
        // crop's cell (c, r) at (c, 39 - r). Moving the crop by
        // (col0, 4096 - row0 - 40) puts every cell where the big map has it.
        const offset = Transform.ident.translate(math.vec3(@floatFromInt(col0), @floatFromInt(side - row0 - crop_height), 0));
        var crop_world = try mapWorld(name, offset, crop_width, crop_height);
        defer crop_world.deinit();
        // The camera over the middle of the crop, in world units.
        const camera = orthoCamera(@floatFromInt(center[0]), @floatFromInt(side - center[1]), 12);
        const expected = try shoot(device, &whole, &crop_world, camera);
        defer allocator.free(expected);
        const actual = try shoot(device, &renderer, &world, camera);
        defer allocator.free(actual);
        try std.testing.expect(drawnPixels(expected) > shot_width * shot_height / 2);
        try std.testing.expectEqual(@as(usize, 0), whole.tilemap_streams.count());
        var what_buffer: [64]u8 = undefined;
        try expectSamePixels(try std.fmt.bufPrint(&what_buffer, "4096 map around ({d}, {d})", .{ center[0], center[1] }), expected, actual);
    }
}

test "a still camera builds nothing, a pan builds only the new edge, and far chunks are evicted" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    const side: u32 = 512;
    const text = try mapText(allocator, 0, 0, side, side);
    defer allocator.free(text);
    try project.write("assets/level.map", text);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(project.root());
    renderer.tilemap_streaming.max_resident_chunks = 12;
    var world = try mapWorld("assets/level.map", Transform.ident, side, side);
    defer world.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, shot_width, shot_height);
    defer target.deinit();

    try renderer.render(&world, orthoCamera(100, 100, 10).camera(), &target, 0);
    const first = renderer.tilemapStreamStats();
    try std.testing.expect(first.chunk_builds > 0);
    // Still frames: not one chunk rebuilt.
    for (0..3) |_| try renderer.render(&world, orthoCamera(100, 100, 10).camera(), &target, 0);
    try std.testing.expectEqual(first.chunk_builds, renderer.tilemapStreamStats().chunk_builds);

    // A pan to the right, one chunk width at a time: each step builds the
    // column of chunks that came into view and no more.
    var previous = renderer.tilemapStreamStats().chunk_builds;
    for (1..12) |step| {
        const x = 100 + @as(f32, @floatFromInt(step * tilemap_chunks.chunk_cells));
        try renderer.render(&world, orthoCamera(x, 100, 10).camera(), &target, 0);
        const stats = renderer.tilemapStreamStats();
        try std.testing.expect(stats.chunk_builds - previous <= 2);
        try std.testing.expect(stats.resident_chunks <= 12);
        previous = stats.chunk_builds;
    }
    // Twelve chunks wide of travel with room for twelve: the start was evicted.
    // Going back builds it again.
    try renderer.render(&world, orthoCamera(100, 100, 10).camera(), &target, 0);
    try std.testing.expect(renderer.tilemapStreamStats().chunk_builds > previous);

    // Dropping the component drops what was kept.
    world.removeComponent(world.entitiesWith(components.Tilemap)[0], components.Tilemap);
    try renderer.render(&world, orthoCamera(100, 100, 10).camera(), &target, 0);
    try std.testing.expectEqual(@as(usize, 0), renderer.tilemap_streams.count());
}
