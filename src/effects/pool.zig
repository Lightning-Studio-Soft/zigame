//! **Memory for what plays**: blocks of a few sizes, each a power of two,
//! kept when an effect ends and handed to the next one. A fight that plays a
//! thousand hits asks the allocator for the blocks of the most that ever
//! played at once.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Every block starts where a vector may.
const alignment: std.mem.Alignment = .@"16";
const Block = []align(16) u8;

/// The smallest block, and how many sizes there are: 256 bytes to 128 MiB.
const smallest_log2 = 8;
const class_count = 20;

/// The most bytes effects hold at once: a file of a stranger can ask for four
/// thousand trails sixteen times over, and a game can play it all the time.
pub const most_held = 256 << 20;

pub const Pool = struct {
    allocator: Allocator,
    idle: [class_count]std.ArrayList(Block) = @splat(.empty),
    /// Blocks of each size there are, in use and idle: `idle` has room for
    /// all of them, so giving one back never fails.
    made: [class_count]usize = @splat(0),
    /// Bytes held, in use and idle.
    held: usize = 0,
    most: usize = most_held,

    pub fn init(allocator: Allocator) Pool {
        return .{ .allocator = allocator };
    }

    /// Every block must have been given back.
    pub fn deinit(self: *Pool) void {
        self.trim();
        for (&self.idle) |*list| list.deinit(self.allocator);
    }

    /// Free what nobody uses (a scene went away).
    pub fn trim(self: *Pool) void {
        for (&self.idle, &self.made) |*list, *made| {
            for (list.items) |block| {
                self.held -= block.len;
                self.allocator.free(block);
            }
            made.* -= list.items.len;
            list.clearRetainingCapacity();
        }
    }

    fn classOf(bytes: usize) ?usize {
        const log2 = std.math.log2_int_ceil(usize, @max(bytes, 1));
        const class = @as(usize, log2) -| smallest_log2;
        return if (class < class_count) class else null;
    }

    /// `count` items, their bytes as the last user left them. Out of memory
    /// past `most`: what asked does not play.
    pub fn take(self: *Pool, comptime Item: type, count: usize) error{OutOfMemory}![]Item {
        comptime std.debug.assert(@alignOf(Item) <= 16);
        if (count == 0) return &.{};
        const bytes = std.math.mul(usize, count, @sizeOf(Item)) catch return error.OutOfMemory;
        const class = classOf(bytes) orelse return error.OutOfMemory;
        const block: Block = self.idle[class].pop() orelse fresh: {
            try self.idle[class].ensureTotalCapacity(self.allocator, self.made[class] + 1);
            const size = @as(usize, 1) << @intCast(class + smallest_log2);
            // What nobody uses goes before anybody is refused.
            if (self.held + size > self.most) self.trim();
            if (self.held + size > self.most) return error.OutOfMemory;
            const made = try self.allocator.alignedAlloc(u8, alignment, size);
            self.made[class] += 1;
            self.held += size;
            break :fresh made;
        };
        return std.mem.bytesAsSlice(Item, block[0..bytes]);
    }

    /// Give back what `take` gave, whole.
    pub fn give(self: *Pool, comptime Item: type, items: []Item) void {
        if (items.len == 0) return;
        const bytes = std.mem.sliceAsBytes(items);
        const class = classOf(bytes.len).?;
        const size = @as(usize, 1) << @intCast(class + smallest_log2);
        const start: [*]align(16) u8 = @alignCast(bytes.ptr);
        self.idle[class].appendAssumeCapacity(start[0..size]);
    }
};

test {
    _ = @import("pool_tests.zig");
}
