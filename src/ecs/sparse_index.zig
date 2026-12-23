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
//!
//! A component store's pages (`StampedIndex`) also hold when each id's row
//! was last written (`change_stamps.zig`): the lookup a writer makes already
//! has the page in hand, so noting the write is two stores more, and a reader
//! pays nothing. The stamp stays when the row goes, which is how a removed
//! component is seen.
const std = @import("std");
const change_stamps = @import("change_stamps.zig");

pub const Entity = u32;

/// The index a set with no record of its writes uses (`sparse_set.zig`).
pub const SparseIndex = IndexOf(false);
/// A component store's index: its pages also hold each row's stamp.
pub const StampedIndex = IndexOf(true);

fn IndexOf(comptime stamped: bool) type {
    return struct {
        const Self = @This();

        pub const page_bits = change_stamps.page_bits;
        pub const page_len = change_stamps.page_len;
        pub const Page = if (stamped) extern struct {
            /// First, so a page reads as its stamps (`changesSince`).
            stamps: change_stamps.StampPage,
            slots: [page_len]u32,
        } else extern struct {
            slots: [page_len]u32,
        };

        /// Page `i` holds ids `i * page_len ..`; null until one of them is stored.
        pages: std.ArrayList(?*Page) = .empty,
        /// Pages made.
        page_count: usize = 0,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.pages.items) |page| if (page) |made| allocator.destroy(made);
            self.pages.deinit(allocator);
            self.* = .{};
        }

        /// `entity`'s dense index, or null.
        pub inline fn get(self: *const Self, entity: Entity) ?usize {
            const page_index = entity >> page_bits;
            if (page_index >= self.pages.items.len) return null;
            const page = self.pages.items[page_index] orelse return null;
            const stored = page.slots[entity & (page_len - 1)];
            return if (stored == 0) null else stored - 1;
        }

        /// `get`, noting a stored `entity` as written at `stamp`.
        pub inline fn getNoting(self: *Self, entity: Entity, stamp: u64) ?usize {
            comptime std.debug.assert(stamped);
            const page_index = entity >> page_bits;
            if (page_index >= self.pages.items.len) return null;
            const page = self.pages.items[page_index] orelse return null;
            const stored = page.slots[entity & (page_len - 1)];
            if (stored == 0) return null;
            page.stamps.note(entity, stamp);
            return stored - 1;
        }

        /// Note `entity`, whose slot exists (it is stored, or was), as written
        /// at `stamp`.
        pub fn note(self: *Self, entity: Entity, stamp: u64) void {
            comptime std.debug.assert(stamped);
            self.pages.items[entity >> page_bits].?.stamps.note(entity, stamp);
        }

        /// The pages as the stamps they begin with.
        pub fn stampPages(self: *const Self) []const ?*const change_stamps.StampPage {
            comptime std.debug.assert(stamped and @offsetOf(Page, "stamps") == 0);
            return @ptrCast(self.pages.items);
        }

        pub fn contains(self: *const Self, entity: Entity) bool {
            return self.get(entity) != null;
        }

        /// Make `entity`'s slot, so `set` on it cannot fail.
        pub fn reserve(self: *Self, allocator: std.mem.Allocator, entity: Entity) std.mem.Allocator.Error!void {
            const page_index: usize = entity >> page_bits;
            if (page_index >= self.pages.items.len) {
                try self.pages.appendNTimes(allocator, null, page_index + 1 - self.pages.items.len);
            }
            if (self.pages.items[page_index] == null) {
                const page = try allocator.create(Page);
                @memset(std.mem.asBytes(page), 0);
                self.pages.items[page_index] = page;
                self.page_count += 1;
            }
        }

        /// `entity`, whose slot exists (`reserve`, or it is stored), is at dense
        /// `index`.
        pub fn set(self: *Self, entity: Entity, index: usize) void {
            const page = self.pages.items[entity >> page_bits].?;
            page.slots[entity & (page_len - 1)] = @intCast(index + 1);
        }

        /// `reserve`, then `set`.
        pub fn put(self: *Self, allocator: std.mem.Allocator, entity: Entity, index: usize) std.mem.Allocator.Error!void {
            try self.reserve(allocator, entity);
            self.set(entity, index);
        }

        /// Forget `entity` (nothing when it is not stored). Its page stays.
        pub fn remove(self: *Self, entity: Entity) void {
            const page_index = entity >> page_bits;
            if (page_index >= self.pages.items.len) return;
            const page = self.pages.items[page_index] orelse return;
            page.slots[entity & (page_len - 1)] = 0;
        }

        /// Forget every one of `entities` (a store's dense list), keeping the
        /// pages: a clear touches what was stored, not every page.
        pub fn removeAll(self: *Self, entities: []const Entity) void {
            for (entities) |entity| self.remove(entity);
        }

        /// Bytes held: the page list by capacity, and the pages.
        pub fn storageBytes(self: *const Self) usize {
            return self.pages.capacity * @sizeOf(?*Page) + self.page_count * @sizeOf(Page);
        }
    };
}

test {
    _ = @import("sparse_index_tests.zig");
    _ = @import("change_stamps.zig");
}
