//! **Lua's blocks come from the pool** (`block_pool.zig`): a warm script takes
//! nothing from the host however many tables it builds, the memory goes back,
//! and the sandbox's cap counts what it always counted.
const std = @import("std");
const block_pool = @import("block_pool.zig");
const support = @import("test_support.zig");
const bench = @import("../harness/bench.zig");
const steady_memory = @import("../util/steady_memory.zig");

const BlockPool = block_pool.BlockPool;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "blocks of every size are apart, aligned, and come back" {
    var counting: bench.CountingAllocator = .{ .child = std.testing.allocator };
    var pool: BlockPool = .{ .child = counting.allocator() };
    const gpa = pool.allocator();

    var blocks: std.ArrayList([]align(block_pool.granule) u8) = .empty;
    defer blocks.deinit(std.testing.allocator);
    for (0..3000) |index| {
        const len = 1 + (index * 37) % 1400; // some past `largest_block`
        const block = try gpa.alignedAlloc(u8, .fromByteUnits(block_pool.granule), len);
        @memset(block, @truncate(index));
        try blocks.append(std.testing.allocator, block);
    }
    for (blocks.items, 0..) |block, index| {
        for (block) |byte| try expectEqual(@as(u8, @truncate(index)), byte);
    }
    // Grown and shrunk through `realloc`, the first bytes follow.
    for (blocks.items, 0..) |*block, index| {
        const was = block.len;
        block.* = try gpa.realloc(block.*, 1 + (index * 91) % 1400);
        for (block.*[0..@min(was, block.len)]) |byte| try expectEqual(@as(u8, @truncate(index)), byte);
    }
    for (blocks.items) |block| gpa.free(block);
    try expectEqual(@as(usize, 0), pool.used_chunks);
    // Nothing in use: only the spare chunks stay, whatever the peak was.
    try expect(pool.empty_chunks <= block_pool.spare_chunks);
    try expect(counting.live_bytes <= block_pool.spare_chunks * block_pool.chunk_bytes);
    pool.deinit();
    try expectEqual(@as(u64, 0), counting.live_bytes);
}

test "a host with no memory left is a refused block, and the pool goes on" {
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = 1 });
    var pool: BlockPool = .{ .child = failing.allocator() };
    defer pool.deinit();
    const gpa = pool.allocator();
    const first = try gpa.alloc(u8, 40);
    defer gpa.free(first);
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 200));
    const second = try gpa.alloc(u8, 40); // the chunk it has still gives
    defer gpa.free(second);
    try expect(first.ptr != second.ptr);
}

test "a warm script that reads components every frame takes nothing from the host" {
    var counting: bench.CountingAllocator = .{ .child = std.testing.allocator };
    var harness: support.Harness = undefined;
    try harness.startOn(counting.allocator(), .{});
    defer harness.deinit();
    try harness.write("scripts/reader.lua",
        \\function on_update(self, dt)
        \\  for index = 1, 20 do
        \\    local at = self:get("Transform").position
        \\    local there = self:world_position()
        \\    self:set("Transform", { position = { x = at.x + 1, y = there.y, z = at.z } })
        \\  end
        \\end
    );
    const entity = try harness.spawnScript("Reader", "scripts/reader.lua");
    try harness.world.setComponent(entity, support.Transform, .{});
    // Long enough for the collector to have been round more than once.
    for (0..200) |_| harness.runtime.update(1.0 / 60.0);
    const warm = counting.count;
    const collected = harness.runtime.limiter.peak;
    for (0..200) |_| harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    try expectEqual(@as(f32, 8000), harness.world.getComponent(entity, support.Transform).?.position[0]);
    try expectEqual(collected, harness.runtime.limiter.peak);
    try expectEqual(@as(u64, 0), counting.count - warm);
}
