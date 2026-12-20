//! **A large landscape, flown across and walked across** (docs/RENDERING.md →
//! "Height maps"), in a whole Session with its physics, on a window's live path:
//! nothing is built ahead for a picture, so what a player would see is what is
//! counted. The landscape is our own (`terrain/landscape.zig`), written to a
//! scratch project and never kept.
//!
//! The suite runs it at 1025 x 1025. The numbers in the docs are the largest
//! map's, from a ReleaseFast build on a quiet machine:
//! `ZIGAME_TERRAIN_SIDE=8193` (it prints then), and `ZIGAME_TERRAIN_PNG_DIR` for
//! pictures from near, far and above.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const height_terrain = @import("height_terrain.zig");
const png = @import("../image/png.zig");
const project_mod = @import("../project/project.zig");
const world_renderer = @import("world_renderer.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const height_terrain_ops = @import("../ops/height_terrain_ops.zig");

const landscape = @import("../terrain/landscape.zig");
const math = @import("../math/vec.zig");
const Session = @import("../ops/ops.zig").Session;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const width: u32 = 1920;
const height: u32 = 1080;

fn now() i96 {
    return std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds;
}

fn millisecondsSince(start: i96) f64 {
    return @as(f64, @floatFromInt(now() - start)) / 1.0e6;
}

/// The process's memory in bytes, or 0 where `/proc` is not there.
fn resident() u64 {
    var buffer: [256]u8 = undefined;
    const file = std.Io.Dir.cwd().openFile(blocking_io.io(), "/proc/self/statm", .{}) catch return 0;
    defer file.close(blocking_io.io());
    const length = file.readPositionalAll(blocking_io.io(), &buffer, 0) catch return 0;
    var words = std.mem.tokenizeScalar(u8, buffer[0..length], ' ');
    _ = words.next();
    return (std.fmt.parseInt(u64, words.next() orelse return 0, 10) catch 0) * std.heap.pageSize();
}

fn megabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024 * 1024);
}

const Times = struct {
    frames: std.ArrayList(f64) = .empty,
    most_triangles: u64 = 0,
    most_tiles: usize = 0,
    most_copied: u64 = 0,
    copied_before: u64 = 0,
    frames_waiting: usize = 0,

    fn add(self: *Times, milliseconds: f64, renderer: *world_renderer.WorldRenderer) !void {
        const stats = renderer.height_terrains.stats;
        try self.frames.append(allocator, milliseconds);
        self.most_triangles = @max(self.most_triangles, renderer.frameStats().triangles);
        self.most_tiles = @max(self.most_tiles, stats.tiles);
        if (self.frames.items.len > 1) self.most_copied = @max(self.most_copied, stats.copied - self.copied_before);
        self.copied_before = stats.copied;
        if (stats.missing > 0) self.frames_waiting += 1;
    }

    fn print(self: *Times, what: []const u8) void {
        const first = self.frames.items[0];
        const rest = self.frames.items[1..];
        std.mem.sort(f64, rest, {}, std.sort.asc(f64));
        std.debug.print("[landscape] {s}: first frame {d:.1} ms, then worst {d:.2} ms, median {d:.2} ms, 99th {d:.2} ms; at most {d} triangles, {d} tiles ({d:.0} MB), {d} tiles copied a frame, {d} of {d} frames waiting for a tile\n", .{
            what,
            first,
            rest[rest.len - 1],
            rest[rest.len / 2],
            rest[rest.len * 99 / 100],
            self.most_triangles,
            self.most_tiles,
            megabytes(self.most_tiles * height_terrain.tile_bytes),
            self.most_copied,
            self.frames_waiting,
            rest.len + 1,
        });
    }
};

fn cameraAt(eye: [3]f32, target: [3]f32) world_renderer.EntityCamera {
    const forward = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    const side = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0.001)));
    return .{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = forward, .up = math.cross3(side, forward), .fov_y = 1.05, .near = 0.1, .far = 12000 };
}

fn savePicture(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, session: *Session, name: []const u8, camera: *world_renderer.EntityCamera) !void {
    const folder = std.c.getenv("ZIGAME_TERRAIN_PNG_DIR") orelse return;
    const pixels = try headless.renderSessionToPixels(allocator, renderer, device.instance, session, camera.camera(), 1280, 720, null);
    defer allocator.free(pixels);
    const bytes = try png.encodeRgba(allocator, 1280, 720, pixels);
    defer allocator.free(bytes);
    const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
}

test "height_terrain: a large landscape is flown across and walked across with no hole, no fall and few triangles" {
    const device = try headless.sharedDevice();
    const asked = std.c.getenv("ZIGAME_TERRAIN_SIDE");
    const measured = asked != null;
    const side: u32 = if (asked) |text| try std.fmt.parseInt(u32, std.mem.span(text), 10) else 1025;
    const size: f32 = @floatFromInt(side - 1);
    const tall: f32 = if (measured) 900 else 160;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Landscape", .{ .git = false });
    project.deinit();
    try tmp.dir.createDirPath(std.testing.io, "proj/assets");
    {
        // The largest map's features stay as large as a smaller one's.
        const samples = try makeLandscape(side, .{ .features = 6 * @max(size / 2048, 1), .octaves = if (measured) 10 else 5 });
        defer allocator.free(samples);
        if (@import("builtin").cpu.arch.endian() != .little) return error.SkipZigTest;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/land.r16", .data = std.mem.sliceAsBytes(samples) });
    }

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    const world = &session.world;
    const ops = session.ops();
    var terrain = components.Terrain{ .size = size, .height = tall };
    terrain.setHeightmap("land.r16");
    terrain.setMaterial("#6b7f4a");
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, Transform.ident);
    try world.setComponent(land, components.Terrain, terrain);
    const sun = try world.createNamedEntity("Low sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });

    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, Transform, Transform.ident);
    try world.setComponent(sky, components.Environment, .{});

    const resident_before = resident();
    const load_start = now();
    const map_height = (try heightFrom(session, 0, 0)) orelse return error.NoGround;
    const load_ms = millisecondsSince(load_start);
    const resident_loaded = resident();

    // A character at the middle, and bodies over the whole map: a grid that
    // runs along borders between drawn tiles.
    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(0, map_height + 1.2, 0) });
    try world.setComponent(walker, components.CharacterBody, .{ .max_slope_deg = 70 });
    var balls: [17 * 17]u32 = undefined;
    for (&balls, 0..) |*entity, index| {
        const at_x = spotAt(index % 17, size);
        const at_z = spotAt(index / 17, size);
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Transform, .{ .position = math.vec3(at_x, (try heightFrom(session, at_x, at_z)).? + 25, at_z) });
        try world.setComponent(entity.*, components.RigidBody, .{ .motion = .dynamic, .angular_damping = 0.9, .linear_damping = 0.3 });
        try world.setComponent(entity.*, components.Collider, .{ .shape = .sphere, .size = math.vec3(0.3, 0.3, 0.3) });
    }
    try ops.setPlayState(.playing);
    const solid_start = now();
    try ops.step(1);
    const solid_ms = millisecondsSince(solid_start);
    const resident_solid = resident();

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();

    // ─── Flown: corner to corner, low, at 200 m/s ───
    const frames: usize = if (measured) 2400 else 90;
    var flight = Times{};
    defer flight.frames.deinit(allocator);
    for (0..frames) |frame| {
        const along = (@as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(frames)) - 0.5) * size * 0.95;
        const ground = (try heightFrom(session, along, along * 0.8)).?;
        var camera = cameraAt(.{ along, ground + 60, along * 0.8 }, .{ along + 100, ground + 35, along * 0.8 + 80 });
        const start = now();
        try renderer.render(world, camera.camera(), &target, 0);
        _ = wgpu.wgpuDevicePoll(device.device, @intFromBool(true), null);
        try flight.add(millisecondsSince(start), &renderer);
    }

    // ─── Walked: the character at 6 m/s, the camera at its eyes ───
    var walk = Times{};
    defer walk.frames.deinit(allocator);
    var lowest: f32 = 1000;
    var worst_tick: f64 = 0;
    const steps: usize = if (measured) 1800 else 180;
    for (0..steps) |step| {
        _ = session.physics.?.move(walker, math.vec3(6, 0, 2));
        const tick_start = now();
        try ops.step(1);
        if (step > 0) worst_tick = @max(worst_tick, millisecondsSince(tick_start));
        const feet = world.getComponent(walker, Transform).?.position;
        lowest = @min(lowest, feet[1] - 0.9 - (try heightFrom(session, feet[0], feet[2])).?);
        for (balls) |entity| {
            const place = world.getComponent(entity, Transform).?.position;
            // Past the map's edge there is nothing to stand on.
            const ground = (try heightFrom(session, place[0], place[2])) orelse continue;
            lowest = @min(lowest, place[1] - ground);
        }
        var camera = cameraAt(.{ feet[0], feet[1] + 0.8, feet[2] }, .{ feet[0] + 30, feet[1] - 1, feet[2] + 10 });
        const start = now();
        try renderer.render(world, camera.camera(), &target, 0);
        _ = wgpu.wgpuDevicePoll(device.device, @intFromBool(true), null);
        try walk.add(millisecondsSince(start), &renderer);
    }
    // Nobody under the ground, anywhere on it.
    try expect(lowest > -0.1);
    try expect(flight.most_copied <= height_terrain.tiles_per_frame and walk.most_copied <= height_terrain.tiles_per_frame);
    try expect(flight.most_tiles <= height_terrain.most_tiles);
    // Whole, the largest map is 134 million triangles.
    try expect(flight.most_triangles < 2_000_000);

    if (measured) {
        std.debug.print("\n[landscape] {d} x {d} samples, {d:.1} km a side, {s}\n", .{ side, side, size / 1000, @tagName(@import("builtin").mode) });
        std.debug.print("[landscape] read in {d:.0} ms ({d:.0} MB more resident); solid in {d:.0} ms ({d:.0} MB more), {d} height field of {d:.0} MB by Jolt's count\n", .{
            load_ms,
            megabytes(resident_loaded -| resident_before),
            solid_ms,
            megabytes(resident_solid -| resident_loaded),
            session.physics.?.heightFieldCount(),
            megabytes(height_terrain_ops.groundBytes(session)),
        });
        flight.print("flown at 1920 x 1080");
        walk.print("walked at 1920 x 1080");
        std.debug.print("[landscape] {d} bodies and a character: nobody lower than {d:.3} m over the ground; worst tick {d:.2} ms\n", .{ balls.len, lowest, worst_tick });
    }

    const feet = world.getComponent(walker, Transform).?.position;
    // Down onto the walker from 120 m over the lowest of four places 100 m
    // off, so no hill stands between: the finest level and the next ones.
    var eye = [3]f32{ feet[0], feet[1] + 120, feet[2] + 1 };
    var lowest_there = std.math.inf(f32);
    for ([_][2]f32{ .{ -80, -60 }, .{ 80, -60 }, .{ -80, 60 }, .{ 80, 60 } }) |offset| {
        const there = (try heightFrom(session, feet[0] + offset[0], feet[2] + offset[1])) orelse continue;
        if (there >= lowest_there) continue;
        lowest_there = there;
        eye = .{ feet[0] + offset[0], @max(there, feet[1]) + 120, feet[2] + offset[1] };
    }
    var near = cameraAt(eye, .{ feet[0], feet[1], feet[2] });
    try savePicture(&renderer, device, session, "near.png", &near);
    const middle = (try heightFrom(session, 0, 0)).?;
    var far = cameraAt(.{ -size * 0.45, middle + size * 0.12, -size * 0.45 }, .{ 0, middle, 0 });
    try savePicture(&renderer, device, session, "far.png", &far);
    var above = cameraAt(.{ 0, size * 0.95, size * 0.05 }, .{ 0, 0, 0 });
    try savePicture(&renderer, device, session, "above.png", &above);
}

/// The `index`th of 17 places across the map, a sixteenth of it apart: on a
/// map of 1024 quads or more each is on a border between drawn tiles (64 quads
/// at the finest detail); the first and last are four metres in.
fn spotAt(index: usize, size: f32) f32 {
    const even = @as(f32, @floatFromInt(index)) / 16 * size;
    return std.math.clamp(even, 4, size - 4) - size / 2;
}

fn heightFrom(session: *Session, x: f32, z: f32) !?f32 {
    const terrains = session.world.entitiesWith(components.Terrain);
    const terrain = session.world.getComponent(terrains[0], components.Terrain).?;
    const map = height_terrain_ops.mapOf(session, terrains[0]) orelse return error.NoMap;
    return map.heightAt(.of(terrain.size, terrain.height), x, z);
}

/// `landscape.samples` on every core: the largest map is 67 million samples.
fn makeLandscape(side: u32, options: landscape.Options) ![]u16 {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    errdefer allocator.free(samples);
    const workers = 8;
    var threads: [workers]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, landscape.fillRows, .{ samples, side, side * index / workers, side * (index + 1) / workers, options });
    }
    for (threads) |thread| thread.join();
    return samples;
}
