//! What one import may spend undoing compression: bytes held and steps taken.
//! A few hundred bytes can honestly say "ten million triangles", so the file's
//! own size bounds nothing; every decoder here asks this first
//! (docs/ASSETS.md → "Compressed models").
//!
//! The memory half is an allocator: it hands out until the limit and then says
//! `OutOfMemory`, so no decoder needs a check of its own before it allocates
//! and none can forget one. `hitLimit` tells that refusal from a machine that
//! really ran out.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Most bytes a conversion holds at once. The largest model the reader takes
/// is 256 MiB (`gltf.max_file_bytes`); its corner tables and the encoded and
/// decoded copies fit in eight times that.
pub const max_bytes: usize = if (@sizeOf(usize) >= 8) 2 * 1024 * 1024 * 1024 else 768 * 1024 * 1024;

/// Most steps (symbols read, table entries built, corners walked, pixels
/// written) a conversion takes: some ten seconds of an optimised build.
pub const max_work: u64 = 6_000_000_000;

pub const Budget = struct {
    child: Allocator,
    bytes_left: usize = max_bytes,
    work_left: u64 = max_work,
    refused: bool = false,

    pub fn init(child: Allocator) Budget {
        return .{ .child = child };
    }

    /// The allocator whose memory counts. Valid while the `Budget` stays where
    /// it is.
    pub fn allocator(self: *Budget) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Whether an `OutOfMemory` was this limit, not the machine's.
    pub fn hitLimit(self: *const Budget) bool {
        return self.refused;
    }

    /// Take `steps` from what is left.
    pub fn spend(self: *Budget, steps: u64) error{TooComplex}!void {
        if (steps > self.work_left) return error.TooComplex;
        self.work_left -= steps;
    }

    const vtable = Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn take(self: *Budget, length: usize) bool {
        if (length > self.bytes_left) {
            self.refused = true;
            return false;
        }
        self.bytes_left -= length;
        return true;
    }

    fn alloc(context: *anyopaque, length: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(context));
        if (!self.take(length)) return null;
        return self.child.rawAlloc(length, alignment, return_address) orelse {
            self.bytes_left += length;
            return null;
        };
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_length: usize, return_address: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(context));
        if (new_length > memory.len and !self.take(new_length - memory.len)) return false;
        if (self.child.rawResize(memory, alignment, new_length, return_address)) {
            if (new_length < memory.len) self.bytes_left += memory.len - new_length;
            return true;
        }
        if (new_length > memory.len) self.bytes_left += new_length - memory.len;
        return false;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_length: usize, return_address: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(context));
        if (new_length > memory.len and !self.take(new_length - memory.len)) return null;
        if (self.child.rawRemap(memory, alignment, new_length, return_address)) |moved| {
            if (new_length < memory.len) self.bytes_left += memory.len - new_length;
            return moved;
        }
        if (new_length > memory.len) self.bytes_left += new_length - memory.len;
        return null;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const self: *Budget = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
        self.bytes_left += memory.len;
    }
};

test "a budget refuses past its bytes and gives back what is freed" {
    var budget = Budget{ .child = std.testing.allocator, .bytes_left = 100 };
    const held = try budget.allocator().alloc(u8, 60);
    try std.testing.expect(!budget.hitLimit());
    try std.testing.expectError(error.OutOfMemory, budget.allocator().alloc(u8, 60));
    try std.testing.expect(budget.hitLimit());
    budget.allocator().free(held);
    try std.testing.expectEqual(@as(usize, 100), budget.bytes_left);
}

test "a budget stops a decoder that never ends" {
    var budget = Budget{ .child = std.testing.allocator, .work_left = 10 };
    try budget.spend(8);
    try std.testing.expectError(error.TooComplex, budget.spend(3));
}
