//! **Entity id → dense index**, the sparse half of a sparse set
//! (`erased_store.zig`, `sparse_set.zig`): pages of 1,024 slots, each the
//! entity's index in the dense arrays plus one (0: absent), a page made the
//! first time an id in its range is stored.
//!
//! Ids are small and dense — `EntityAllocator` recycles them, and hands out the
//! ids below a reserved one before any new one — so a lookup is two array
//! reads, and a far id costs its page. It was a hash map: 100,000 sprites
//! moved by a native system spent a third of the frame hashing ids
//! (2026-12-08).
const std = @import("std");

pub const Entity = u32;

pub const SparseIndex = struct {
    pub const page_bits = 10;
    pub const page_len = 1 << page_bits;
    pub const Page = [page_len]u32;

    /// Page `i` holds ids `i * page_len ..`; null until one of them is stored.
    pages: std.ArrayList(?*Page) = .empty,
    /// Pages made.
    page_count: usize = 0,

    pub fn deinit(self: *SparseIndex, allocator: std.mem.Allocator) void {
        for (self.pages.items) |page| if (page) |made| allocator.destroy(made);
        self.pages.deinit(allocator);
        self.* = .{};
    }

    /// `entity`'s dense index, or null.
    pub inline fn get(self: *const SparseIndex, entity: Entity) ?usize {
        const page_index = entity >> page_bits;
        if (page_index >= self.pages.items.len) return null;
        const page = self.pages.items[page_index] orelse return null;
        const stored = page[entity & (page_len - 1)];
        return if (stored == 0) null else stored - 1;
    }

    pub fn contains(self: *const SparseIndex, entity: Entity) bool {
        return self.get(entity) != null;
    }

    /// Make `entity`'s slot, so `set` on it cannot fail.
    pub fn reserve(self: *SparseIndex, allocator: std.mem.Allocator, entity: Entity) std.mem.Allocator.Error!void {
        const page_index: usize = entity >> page_bits;
        if (page_index >= self.pages.items.len) {
            try self.pages.appendNTimes(allocator, null, page_index + 1 - self.pages.items.len);
        }
        if (self.pages.items[page_index] == null) {
            const page = try allocator.create(Page);
            @memset(page, 0);
            self.pages.items[page_index] = page;
            self.page_count += 1;
        }
    }

    /// `entity`, whose slot exists (`reserve`, or it is stored), is at dense
    /// `index`.
    pub fn set(self: *SparseIndex, entity: Entity, index: usize) void {
        const page = self.pages.items[entity >> page_bits].?;
        page[entity & (page_len - 1)] = @intCast(index + 1);
    }

    /// `reserve`, then `set`.
    pub fn put(self: *SparseIndex, allocator: std.mem.Allocator, entity: Entity, index: usize) std.mem.Allocator.Error!void {
        try self.reserve(allocator, entity);
        self.set(entity, index);
    }

    /// Forget `entity` (nothing when it is not stored). Its page stays.
    pub fn remove(self: *SparseIndex, entity: Entity) void {
        const page_index = entity >> page_bits;
        if (page_index >= self.pages.items.len) return;
        const page = self.pages.items[page_index] orelse return;
        page[entity & (page_len - 1)] = 0;
    }

    /// Forget every one of `entities` (a store's dense list), keeping the
    /// pages: a clear touches what was stored, not every page.
    pub fn removeAll(self: *SparseIndex, entities: []const Entity) void {
        for (entities) |entity| self.remove(entity);
    }

    /// Bytes held: the page list by capacity, and the pages.
    pub fn storageBytes(self: *const SparseIndex) usize {
        return self.pages.capacity * @sizeOf(?*Page) + self.page_count * @sizeOf(Page);
    }
};

test {
    _ = @import("sparse_index_tests.zig");
}
