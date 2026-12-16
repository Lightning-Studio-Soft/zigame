//! **An allocator with a ceiling**, for the fuzz harness (docs/TESTING.md ->
//! "Fuzzing"). A parser fed a stranger's file must never let the FILE decide
//! how much memory it takes: a four-byte length field that says "4 GiB" is an
//! attack, not a picture. This wrapper counts the bytes a parser holds, refuses
//! (with `null`, which `std.mem.Allocator` turns into `error.OutOfMemory`) the
//! first request that would take it past `budget`, and remembers that request so
//! the harness can fail the input with the number — "asked for 2147483648 bytes
//! with 0 live, budget 16777216" — instead of a vague OOM.
//!
//! It also answers the other two memory questions the harness asks after every
//! input: is anything still live (a leak on an error path — `live` must be back
//! to zero), and how much did the parse need at its peak (`peak`, printed in the
//! report so a budget can be set from a measurement rather than a guess).
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Counts live bytes over `parent` and refuses to pass `budget`.
pub const BoundedAllocator = struct {
    parent: Allocator,
    /// The most bytes the wrapped code may hold at once.
    budget: usize,
    /// Bytes currently allocated through this wrapper.
    live: usize = 0,
    /// The largest `live` has been.
    peak: usize = 0,
    /// How many allocations are live (a leak check that survives a zero-length
    /// allocation, which `live` would not see).
    live_count: usize = 0,
    /// The first request refused for the budget, or null when none was.
    refused: ?Refusal = null,

    /// A request the budget refused: what was asked, and what was already held.
    pub const Refusal = struct {
        requested: usize,
        live: usize,
    };

    pub fn init(parent: Allocator, budget: usize) BoundedAllocator {
        return .{ .parent = parent, .budget = budget };
    }

    pub fn allocator(self: *BoundedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// Whether `extra` more bytes fit; records the refusal when they do not.
    fn admit(self: *BoundedAllocator, extra: usize) bool {
        const wanted = std.math.add(usize, self.live, extra) catch self.budget + 1;
        if (wanted <= self.budget) return true;
        if (self.refused == null) self.refused = .{ .requested = extra, .live = self.live };
        return false;
    }

    fn grow(self: *BoundedAllocator, extra: usize) void {
        self.live += extra;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BoundedAllocator = @ptrCast(@alignCast(context));
        if (!self.admit(len)) return null;
        const memory = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(len);
        self.live_count += 1;
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BoundedAllocator = @ptrCast(@alignCast(context));
        if (new_len > memory.len and !self.admit(new_len - memory.len)) return false;
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.account(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BoundedAllocator = @ptrCast(@alignCast(context));
        if (new_len > memory.len and !self.admit(new_len - memory.len)) return null;
        const moved = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.account(memory.len, new_len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *BoundedAllocator = @ptrCast(@alignCast(context));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
        self.live_count -= 1;
    }

    fn account(self: *BoundedAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            self.grow(new_len - old_len);
        } else {
            self.live -= old_len - new_len;
        }
    }
};

test {
    _ = @import("bounded_allocator_tests.zig");
}
