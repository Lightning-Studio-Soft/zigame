//! **A heap that knows how much of it is out**, for a library that several threads ask at
//! once (`jolt_world.zig`): what is under it, with a count beside.
//!
//! One number would be a cache line that every allocation of every thread writes. So there
//! are a few, each thread adds to its own, and all of them together are what is out: a piece
//! that another thread gives back takes one of them below nothing and leaves the sum right.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const lanes = 16;

const Lane = struct {
    bytes: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
};

/// Which of the lanes a thread adds to, from its first allocation on.
threadlocal var own_lane: ?u8 = null;
var next_lane: std.atomic.Value(u8) = .init(0);

pub const CountedHeap = struct {
    under: Allocator,
    counts: [lanes]Lane = @splat(.{}),

    pub fn allocator(self: *CountedHeap) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Bytes that were asked for and not given back. Of a moment, while others ask.
    pub fn bytes(self: *const CountedHeap) usize {
        var sum: usize = 0;
        for (&self.counts) |*lane| sum +%= lane.bytes.load(.monotonic);
        return sum;
    }

    /// `more` bytes are out, and `fewer` came back.
    fn note(self: *CountedHeap, more: usize, fewer: usize) void {
        const lane = own_lane orelse made: {
            const taken = next_lane.fetchAdd(1, .monotonic) % lanes;
            own_lane = taken;
            break :made taken;
        };
        _ = self.counts[lane].bytes.fetchAdd(more -% fewer, .monotonic);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, from: usize) ?[*]u8 {
        const self: *CountedHeap = @ptrCast(@alignCast(context));
        const piece = self.under.rawAlloc(len, alignment, from) orelse return null;
        self.note(len, 0);
        return piece;
    }

    fn resize(context: *anyopaque, piece: []u8, alignment: Alignment, len: usize, from: usize) bool {
        const self: *CountedHeap = @ptrCast(@alignCast(context));
        if (!self.under.rawResize(piece, alignment, len, from)) return false;
        self.note(len, piece.len);
        return true;
    }

    fn remap(context: *anyopaque, piece: []u8, alignment: Alignment, len: usize, from: usize) ?[*]u8 {
        const self: *CountedHeap = @ptrCast(@alignCast(context));
        const there = self.under.rawRemap(piece, alignment, len, from) orelse return null;
        self.note(len, piece.len);
        return there;
    }

    fn free(context: *anyopaque, piece: []u8, alignment: Alignment, from: usize) void {
        const self: *CountedHeap = @ptrCast(@alignCast(context));
        self.under.rawFree(piece, alignment, from);
        self.note(0, piece.len);
    }
};

test {
    _ = @import("counted_heap_tests.zig");
}
