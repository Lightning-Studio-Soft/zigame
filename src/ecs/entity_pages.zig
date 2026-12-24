//! **The far ids of an `EntityTable`** (`entity_table.zig`): who is alive
//! and when each id was last born, in pages of 256 ids, a page made the first
//! time one of its ids is created. An entity at a far id (a scene or a save
//! naming entity 1,000,000) costs its page and one pointer per page below it,
//! never a slot for every id below it.
//!
//! A lookup is two array reads, as in `sparse_index.zig`. A page counts its
//! alive ids, so a walk over the ids (`Iterator`, the trim in `markDead`)
//! steps over a page with nobody in it at once.
const std = @import("std");

/// An entity id, as `World` hands them out.
pub const Entity = u32;

/// Who is alive and each id's birth, in pages made on first use.
pub const EntityPages = struct {
    /// A page holds `1 << page_bits` ids.
    pub const page_bits = 8;
    /// Ids per page.
    pub const page_len = 1 << page_bits;

    /// The ids `i * page_len ..` of page `i`.
    pub const Page = struct {
        alive: [page_len]bool,
        /// The `World.write_revision` each id's latest create moved the world
        /// to; 0 for an id never created. Never cleared (`World.bornAfter`).
        births: [page_len]u64,
        /// How many of `alive` are true.
        alive_count: u16,
    };

    /// Page `i` holds ids `i * page_len ..`; null until one of them is created.
    pages: std.ArrayList(?*Page) = .empty,
    /// Pages made.
    page_count: usize = 0,
    /// One past the highest alive id; 0 when nobody is.
    limit: usize = 0,
    /// Alive ids.
    count: usize = 0,

    /// Free the pages and the page list.
    pub fn deinit(self: *EntityPages, allocator: std.mem.Allocator) void {
        for (self.pages.items) |page| if (page) |made| allocator.destroy(made);
        self.pages.deinit(allocator);
        self.* = .{};
    }

    inline fn pageOf(self: *const EntityPages, entity: Entity) ?*Page {
        const page_index = entity >> page_bits;
        if (page_index >= self.pages.items.len) return null;
        return self.pages.items[page_index];
    }

    /// True when `entity` is alive.
    pub inline fn isAlive(self: *const EntityPages, entity: Entity) bool {
        const page = self.pageOf(entity) orelse return false;
        return page.alive[entity & (page_len - 1)];
    }

    /// The revision `entity`'s latest create moved the world to; 0 if never.
    pub inline fn birth(self: *const EntityPages, entity: Entity) u64 {
        const page = self.pageOf(entity) orelse return 0;
        return page.births[entity & (page_len - 1)];
    }

    /// `entity`, whose page exists, counts as born at revision `born` from here
    /// on; who is alive stays.
    pub fn setBirth(self: *EntityPages, entity: Entity, born: u64) void {
        self.pages.items[entity >> page_bits].?.births[entity & (page_len - 1)] = born;
    }

    /// Make `entity`'s page, so `markAlive` on it cannot fail.
    pub fn reserve(self: *EntityPages, allocator: std.mem.Allocator, entity: Entity) std.mem.Allocator.Error!void {
        const page_index: usize = entity >> page_bits;
        if (page_index >= self.pages.items.len) {
            try self.pages.appendNTimes(allocator, null, page_index + 1 - self.pages.items.len);
        }
        if (self.pages.items[page_index] == null) {
            const page = try allocator.create(Page);
            @memset(&page.alive, false);
            @memset(&page.births, 0);
            page.alive_count = 0;
            self.pages.items[page_index] = page;
            self.page_count += 1;
        }
    }

    /// `entity`, whose page exists (`reserve`) and which is not alive, is
    /// alive, born at revision `born`.
    pub fn markAlive(self: *EntityPages, entity: Entity, born: u64) void {
        const page = self.pages.items[entity >> page_bits].?;
        const slot = entity & (page_len - 1);
        std.debug.assert(!page.alive[slot]);
        page.alive[slot] = true;
        page.births[slot] = born;
        page.alive_count += 1;
        self.count += 1;
        self.limit = @max(self.limit, @as(usize, entity) + 1);
    }

    /// The alive `entity` is gone. `limit` comes down to one past the highest
    /// id still alive: amortised O(1), a page with nobody alive skipped whole.
    pub fn markDead(self: *EntityPages, entity: Entity) void {
        const page = self.pages.items[entity >> page_bits].?;
        const slot = entity & (page_len - 1);
        std.debug.assert(page.alive[slot]);
        page.alive[slot] = false;
        page.alive_count -= 1;
        self.count -= 1;
        var limit = self.limit;
        while (limit > 0) {
            const page_index = (limit - 1) >> page_bits;
            const below = self.pages.items[page_index] orelse {
                limit = page_index << page_bits;
                continue;
            };
            if (below.alive_count == 0) {
                limit = page_index << page_bits;
                continue;
            }
            if (below.alive[(limit - 1) & (page_len - 1)]) break;
            limit -= 1;
        }
        self.limit = limit;
    }

    /// Nobody is alive; the pages and every birth stay.
    pub fn clear(self: *EntityPages) void {
        for (self.pages.items) |maybe| {
            const page = maybe orelse continue;
            if (page.alive_count == 0) continue;
            @memset(&page.alive, false);
            page.alive_count = 0;
        }
        self.limit = 0;
        self.count = 0;
    }

    /// Who is alive, a byte per id from `first` (a multiple of `page_len`)
    /// up to `limit` (1 alive, 0 not): what a `WorldSnapshot` keeps. Appends
    /// `limit - first` bytes to `out`, none when `limit <= first`.
    pub fn appendAliveBytes(self: *const EntityPages, allocator: std.mem.Allocator, out: *std.ArrayList(u8), first: usize) std.mem.Allocator.Error!void {
        std.debug.assert(first % page_len == 0);
        if (self.limit <= first) return;
        try out.ensureUnusedCapacity(allocator, self.limit - first);
        var start = first;
        while (start < self.limit) {
            const length = @min(page_len, self.limit - start);
            const page_index = start >> page_bits;
            const page = if (page_index < self.pages.items.len) self.pages.items[page_index] else null;
            if (page) |made| {
                out.appendSliceAssumeCapacity(std.mem.sliceAsBytes(made.alive[0..length]));
            } else {
                out.appendNTimesAssumeCapacity(0, length);
            }
            start += length;
        }
    }

    /// Put back what `appendAliveBytes` wrote, onto pages with nobody alive
    /// (`clear`): `bytes[index]` non-zero is id `first + index` alive. Births
    /// stay as they are. A page is made only for an id alive in it.
    pub fn restoreAliveBytes(self: *EntityPages, allocator: std.mem.Allocator, bytes: []const u8, first: usize) std.mem.Allocator.Error!void {
        std.debug.assert(self.limit == 0 and self.count == 0);
        for (bytes, first..) |byte, index| {
            if (byte == 0) continue;
            const entity: Entity = @intCast(index);
            try self.reserve(allocator, entity);
            const page = self.pages.items[entity >> page_bits].?;
            page.alive[entity & (page_len - 1)] = true;
            page.alive_count += 1;
            self.count += 1;
            self.limit = index + 1;
        }
    }

    /// Make the pages `restoreAliveBytes` needs for the same `bytes`, so that
    /// it cannot fail. Who is alive stays.
    pub fn makeRoom(self: *EntityPages, allocator: std.mem.Allocator, bytes: []const u8, first: usize) std.mem.Allocator.Error!void {
        for (bytes, first..) |byte, index| {
            if (byte != 0) try self.reserve(allocator, @intCast(index));
        }
    }

    /// Hand page `page_index` (made) over to the caller, who keeps what it
    /// holds and destroys it: the flat side of an `EntityTable` grew over its
    /// ids.
    pub fn takePage(self: *EntityPages, page_index: usize) *Page {
        const page = self.pages.items[page_index].?;
        self.pages.items[page_index] = null;
        self.page_count -= 1;
        self.count -= page.alive_count;
        // The flat side grows over the lowest ids first, so while anybody is
        // left, the highest alive id is on a page above this one.
        if (self.count == 0) self.limit = 0;
        return page;
    }

    /// Bytes held: the page list by capacity, and the pages.
    pub fn storageBytes(self: *const EntityPages) usize {
        return self.pages.capacity * @sizeOf(?*Page) + self.page_count * @sizeOf(Page);
    }

    /// The alive ids in ascending order; a page with nobody alive is skipped
    /// whole. It reads the pages as they are at each step.
    pub const Iterator = struct {
        pages: *const EntityPages,
        next_index: usize = 0,

        /// The next alive id, or null past the last.
        pub fn next(self: *Iterator) ?Entity {
            const table = self.pages;
            while (self.next_index < table.limit) {
                const page_index = self.next_index >> page_bits;
                const page = table.pages.items[page_index] orelse {
                    self.next_index = (page_index + 1) << page_bits;
                    continue;
                };
                if (page.alive_count == 0) {
                    self.next_index = (page_index + 1) << page_bits;
                    continue;
                }
                const end = @min(table.limit, (page_index + 1) << page_bits);
                while (self.next_index < end) {
                    const index = self.next_index;
                    self.next_index += 1;
                    if (page.alive[index & (page_len - 1)]) return @intCast(index);
                }
            }
            return null;
        }
    };

    /// Walk the alive ids from `first` up.
    pub fn iterator(self: *const EntityPages, first: usize) Iterator {
        return .{ .pages = self, .next_index = first };
    }
};

test {
    _ = @import("entity_pages_tests.zig");
}
