//! `physics/tile_colliders.zig`'s file half: a `Tilemap.map` is a path a scene
//! file wrote, and the physics world reads it relative to the project — so it
//! is held to the rule every asset path is (`asset_path.joinUnder`): a map
//! outside the project is refused, never read. And it is read the way the
//! renderer reads it (`decode.decodeTilemap`): a map the renderer draws — up
//! to 4096 x 4096 cells — is a map the physics collides with.
const std = @import("std");
const tile_colliders = @import("tile_colliders.zig");
const physics = @import("physics.zig");
const layers = @import("layers.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;

test "a tile map path that leaves the project is refused, not read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    // A perfectly good grid NEXT TO the project, and one inside it.
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.csv", .data = "1,1\n1,1\n" });
    try tmp.dir.createDirPath(io, "proj/assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/assets/level.csv", .data = "1,0\n0,1\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);

    var cache = tile_colliders.Cache.init(allocator);
    defer cache.deinit();
    cache.setRoot(root);
    try std.testing.expect(cache.get("assets/level.csv") != null);
    for ([_][]const u8{ "../outside.csv", "assets/../../outside.csv", "..\\outside.csv" }) |path| {
        if (cache.get(path) != null) {
            std.debug.print("\nthe tile map \"{s}\" was read from outside the project\n", .{path});
            return error.TestExpectedEqual;
        }
    }
}

// ─── A big map ─────────────────────────────────────────────────────────────

/// Side of the big map: the largest the tile-map parser takes.
const big_side: u32 = 4096;
/// The pit: columns `pit_first .. pit_first + pit_width` are empty all the way down.
const pit_first: u32 = 2000;
const pit_width: u32 = 4;

/// A 4096 x 4096 map, solid everywhere but a four-column pit: 32 MB of text,
/// eight times what the physics used to read (4 MB) before it read maps the
/// renderer's way.
fn bigMapText() ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    try text.ensureTotalCapacity(allocator, @as(usize, big_side) * big_side * 2 + big_side * 4);
    for (0..big_side) |_| {
        for (0..big_side) |column| {
            if (column > 0) text.appendAssumeCapacity(',');
            if (column >= pit_first and column < pit_first + pit_width) {
                text.appendSliceAssumeCapacity("-1");
            } else {
                text.appendAssumeCapacity('0');
            }
        }
        text.appendAssumeCapacity('\n');
    }
    return text.toOwnedSlice(allocator);
}

/// Where two balls came to rest over the big map — one over the floor, one
/// over the pit — and the world's digest after the run.
const BigDrop = struct { floor_y: f32, pit_y: f32, digest: u64 };

/// One run over the big map on `simulation`: a fresh world, 180 steps.
fn dropOnBigMap(simulation: *physics.PhysicsWorld, registry: *const ComponentRegistry) !BigDrop {
    var world = World.init(allocator);
    defer world.deinit();
    const level = try world.createNamedEntity("Level");
    // The grid runs DOWN from the entity's origin: the top of row 0 is y = 0.
    try world.setComponent(level, Transform, .{});
    try world.setComponent(level, components.Tilemap, bigTilemap());

    const over_floor = try world.createNamedEntity("OverFloor");
    try world.setComponent(over_floor, Transform, .{ .position = math.vec3(100.5, 5, 0) });
    try world.setComponent(over_floor, components.RigidBody, .{ .motion = .dynamic, .restitution = 0 });
    try world.setComponent(over_floor, components.Collider, .{ .shape = .sphere, .radius = 0.4 });
    const over_pit = try world.createNamedEntity("OverPit");
    const pit_centre = @as(f32, @floatFromInt(pit_first)) + @as(f32, @floatFromInt(pit_width)) / 2;
    try world.setComponent(over_pit, Transform, .{ .position = math.vec3(pit_centre, 5, 0) });
    try world.setComponent(over_pit, components.RigidBody, .{ .motion = .dynamic, .restitution = 0 });
    try world.setComponent(over_pit, components.Collider, .{ .shape = .sphere, .radius = 0.4 });

    var frames: u32 = 0;
    while (frames < 180) : (frames += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    return .{
        .floor_y = world.getComponent(over_floor, Transform).?.position[1],
        .pit_y = world.getComponent(over_pit, Transform).?.position[1],
        .digest = digest.worldDigest(&world, registry),
    };
}

fn bigTilemap() components.Tilemap {
    var tilemap = components.Tilemap{ .solid = .filled, .cell_size = math.vec2(1, 1), .solid_depth = 4 };
    tilemap.setMap("assets/big.map");
    return tilemap;
}

test "a 4096 x 4096 solid map collides: a body lands on its solid cells, falls down its pit, the same every run, in both engines" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    try tmp.dir.createDirPath(io, "assets");
    const text = try bigMapText();
    defer allocator.free(text);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/big.map", .data = text });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        const simulation = try physics.PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        simulation.configure(root, layers.Matrix.init());
        const began = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const first = try dropOnBigMap(simulation, &registry);
        const took = std.Io.Timestamp.now(io, .awake).toMilliseconds() - began;

        // The boxes the body was built from: the same merge over the grid
        // the physics read.
        const grid = simulation.tileGrid("assets/big.map") orelse return error.MapNotRead;
        try std.testing.expectEqual(big_side, grid.width);
        try std.testing.expectEqual(big_side, grid.height);
        const used = try allocator.alloc(bool, grid.tiles.len);
        defer allocator.free(used);
        var runs: [tile_colliders.max_boxes]tile_colliders.Run = undefined;
        const boxes = tile_colliders.merge(bigTilemap(), grid, used, &runs);
        std.debug.print("\n[tiles] {s}: 4096x4096 map, {d} box(es) in {d} ms (read, parse, merge, 180 steps); over the floor y {d:.3}, over the pit y {d:.1}\n", .{ @tagName(engine), boxes, took, first.floor_y, first.pit_y });
        // Only the solid cells collide, merged: the two sides of the pit.
        try std.testing.expectEqual(@as(usize, 2), boxes);
        // Over the floor it rests on row 0's top (y = 0) — a 0.4 m ball.
        try std.testing.expect(first.floor_y > 0.2 and first.floor_y < 0.8);
        // Over the pit it keeps falling.
        try std.testing.expect(first.pit_y < -10);

        // Deterministic: another world reading the same map runs the same
        // run, bit for bit.
        const again = try physics.PhysicsWorld.createWith(allocator, engine);
        defer again.destroy();
        again.configure(root, layers.Matrix.init());
        const second = try dropOnBigMap(again, &registry);
        try std.testing.expectEqual(first.digest, second.digest);
        try std.testing.expectEqual(first.floor_y, second.floor_y);
        try std.testing.expectEqual(first.pit_y, second.pit_y);
    }
}

test "a map with more rectangles than max_boxes keeps the first max_boxes and counts the rest" {
    // A 40 x 40 checkerboard: 800 solid cells, no two of them mergeable.
    const side = 40;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..side) |row| {
        for (0..side) |column| {
            if (column > 0) try text.append(allocator, ',');
            try text.appendSlice(allocator, if ((row + column) % 2 == 0) "1" else "-1");
        }
        try text.append(allocator, '\n');
    }
    var grid = try @import("../assets/tilemap.zig").parse(allocator, text.items);
    defer grid.deinit(allocator);
    const used = try allocator.alloc(bool, grid.tiles.len);
    defer allocator.free(used);
    var runs: [tile_colliders.max_boxes]tile_colliders.Run = undefined;
    const settings = components.Tilemap{ .solid = .filled };
    const counted = tile_colliders.mergeCounting(settings, &grid, used, &runs);
    try std.testing.expectEqual(tile_colliders.max_boxes, counted.written);
    try std.testing.expectEqual(@as(usize, side * side / 2), counted.found);
    // `merge` is the written count, never past the buffer.
    try std.testing.expectEqual(tile_colliders.max_boxes, tile_colliders.merge(settings, &grid, used, &runs));
}
