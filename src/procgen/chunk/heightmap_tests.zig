const std = @import("std");
const expect = std.testing.expect;
const chunk = @import("heightmap.zig");
const terrain = @import("../terrain.zig");

test "ChunkCoord equality" {
    const a = chunk.ChunkCoord{ .x = 1, .z = 2 };
    const b = chunk.ChunkCoord{ .x = 1, .z = 2 };
    const c = chunk.ChunkCoord{ .x = 1, .z = 3 };
    try expect(a.eql(b));
    try expect(!a.eql(c));
}

test "ChunkManager worldToChunk" {
    var mgr = chunk.ChunkManager.init(std.testing.allocator, 32.0, 2, .{});
    defer mgr.deinit();

    const coord = mgr.worldToChunk(50.0, -10.0);
    try expect(coord.x == 1); // 50/32 = 1.56 → floor = 1
    try expect(coord.z == -1); // -10/32 = -0.31 → floor = -1
}

test "ChunkManager loads chunks on update" {
    var mgr = chunk.ChunkManager.init(std.testing.allocator, 16.0, 1, .{ .resolution = 4, .height_scale = 1.0 });
    defer mgr.deinit();

    try mgr.update(0, 0);
    // view_distance=1: 3x3 = 9 chunks
    try expect(mgr.loadedCount() == 9);
}

test "ChunkManager unloads distant chunks" {
    var mgr = chunk.ChunkManager.init(std.testing.allocator, 16.0, 1, .{ .resolution = 4, .height_scale = 1.0 });
    defer mgr.deinit();

    try mgr.update(0, 0);
    try expect(mgr.loadedCount() == 9);

    // Move far away — old chunks should be unloaded
    try mgr.update(1000.0, 1000.0);
    // New 9 loaded, old 9 should be gone (distance > vd+1)
    try expect(mgr.loadedCount() == 9);
}
