//! **The test allocator, with every growth in place refused**: for a test that counts allocations.
//!
//! A list or an arena grows where it lies when the allocator below lets it, and that depends on
//! what happens to lie beside it. So the same work made 3 allocations on one run and 4 on the next,
//! and a test that makes each one fail in turn failed itself about once in sixty runs, or let the
//! last of them go by unseen. Here a growth is always a new block: the same allocations, in the
//! same order, on every run. `steady_memory_tests.zig` holds the tests in `src/` to it.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const allocator: Allocator = .{ .ptr = undefined, .vtable = &vtable };

const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
    return std.testing.allocator.rawAlloc(len, alignment, return_address);
}

fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
    return false;
}

fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
    return null;
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
    std.testing.allocator.rawFree(memory, alignment, return_address);
}
