//! **Who is alive, and when each id was last born, by entity id** (`World`).
//!
//! The ids a game uses are dense from 0 (`EntityAllocator` recycles them),
//! so they live in flat arrays, a flag and a birth per id, and a lookup is
//! one array read. An id far past them (a scene or a save naming entity
//! 1,000,000) goes to pages instead (`entity_pages.zig`): it costs its page,
//! not a slot for every id below it.
//!
//! An id is near, and joins the flat side, while it is below `near_slack +
//! near_factor * count`; the flat side then grows over it, and over the far
//! pages below it, which move across. So the flat side covers at most
//! `near_slack` plus `near_factor` times the most ids ever alive at once, and
//! a file that names a few far ids costs a page for each.
const std = @import("std");
const entity_pages = @import("entity_pages.zig");

/// The far side's pages.
pub const EntityPages = entity_pages.EntityPages;
/// An entity id, as `World` hands them out.
pub const Entity = entity_pages.Entity;

/// Who is alive and each id's birth: flat for the dense ids, pages past them.
pub const EntityTable = struct {
    /// Ids the flat side takes on with nobody alive.
    pub const near_slack = 4096;
    /// How many ids the flat side may cover per id alive.
    pub const near_factor = 8;
    const page_len = EntityPages.page_len;

    /// Who is alive among the flat ids, trimmed to one past the highest
    /// alive one.
    alive: std.ArrayList(bool) = .empty,
    /// The `World.write_revision` each flat id's latest create moved the
    /// world to; 0 for an id never created. Its length, a multiple of the
    /// page length, is where the flat ids end, and it never shrinks.
    births: std.ArrayList(u64) = .empty,
    /// Alive ids, flat and far.
    count: usize = 0,
    /// The ids from `births.items.len` up.
    far: EntityPages = .{},

    /// Free the arrays and the pages.
    pub fn deinit(self: *EntityTable, allocator: std.mem.Allocator) void {
        self.alive.deinit(allocator);
        self.births.deinit(allocator);
        self.far.deinit(allocator);
        self.* = .{};
    }

    /// True when `entity` is alive: one array read for a flat id.
    pub inline fn isAlive(self: *const EntityTable, entity: Entity) bool {
        const index: usize = entity;
        if (index < self.alive.items.len) return self.alive.items[index];
        return self.far.count != 0 and self.isFarAlive(entity);
    }

    noinline fn isFarAlive(self: *const EntityTable, entity: Entity) bool {
        return self.far.isAlive(entity);
    }

    /// The revision `entity`'s latest create moved the world to; 0 if never.
    pub inline fn birth(self: *const EntityTable, entity: Entity) u64 {
        const index: usize = entity;
        if (index < self.births.items.len) return self.births.items[index];
        return self.far.birth(entity);
    }

    /// The alive `entity` counts as born at revision `born` from here on: a
    /// `WorldSnapshot` put it back on an id that another one had since, or a
    /// `WorldJournal` did and it is still the one it was.
    pub fn setBirth(self: *EntityTable, entity: Entity, born: u64) void {
        std.debug.assert(self.isAlive(entity));
        const index: usize = entity;
        if (index < self.births.items.len) {
            self.births.items[index] = born;
        } else self.far.setBirth(entity, born);
    }

    /// One past the highest alive id; 0 when nobody is.
    pub inline fn limit(self: *const EntityTable) usize {
        return if (self.far.count != 0) self.far.limit else self.alive.items.len;
    }

    /// `entity`, which is not alive, is alive, born at revision `born`.
    pub inline fn markAlive(self: *EntityTable, allocator: std.mem.Allocator, entity: Entity, born: u64) std.mem.Allocator.Error!void {
        const index: usize = entity;
        if (index >= self.births.items.len) {
            if (index >= near_slack +| near_factor *| self.count) return self.markFarAlive(allocator, entity, born);
            try self.growFlat(allocator, index + 1);
        }
        if (index >= self.alive.items.len) {
            try self.alive.appendNTimes(allocator, false, index + 1 - self.alive.items.len);
        }
        self.alive.items[index] = true;
        self.count += 1;
        self.births.items[index] = born;
    }

    noinline fn markFarAlive(self: *EntityTable, allocator: std.mem.Allocator, entity: Entity, born: u64) std.mem.Allocator.Error!void {
        try self.far.reserve(allocator, entity);
        self.far.markAlive(entity, born);
        self.count += 1;
    }

    /// The alive `entity` is gone. The flat side is trimmed to one past its
    /// highest alive id, so `limit` needs no scan: amortised O(1), each id
    /// trimmed at most once per time it was marked alive.
    pub inline fn markDead(self: *EntityTable, entity: Entity) void {
        const index: usize = entity;
        self.count -= 1;
        if (index >= self.births.items.len) return self.markFarDead(entity);
        self.alive.items[index] = false;
        var len = self.alive.items.len;
        while (len > 0 and !self.alive.items[len - 1]) len -= 1;
        self.alive.shrinkRetainingCapacity(len);
    }

    noinline fn markFarDead(self: *EntityTable, entity: Entity) void {
        self.far.markDead(entity);
    }

    /// Nobody is alive; every birth stays, and the flat side keeps its length.
    pub fn clear(self: *EntityTable) void {
        self.alive.clearRetainingCapacity();
        self.count = 0;
        self.far.clear();
    }

    /// Grow the flat ids to cover `min_len`, rounded up to a page; a far
    /// page under the new end moves across, its births and who is alive.
    noinline fn growFlat(self: *EntityTable, allocator: std.mem.Allocator, min_len: usize) std.mem.Allocator.Error!void {
        const old_len = self.births.items.len;
        const new_len = std.mem.alignForward(usize, min_len, page_len);
        if (new_len <= old_len) return;
        // Room first, so no page is left half moved.
        try self.births.ensureTotalCapacity(allocator, new_len);
        if (self.far.count != 0) try self.alive.ensureTotalCapacity(allocator, new_len);
        self.births.appendNTimesAssumeCapacity(0, new_len - old_len);
        const end_page = @min(new_len / page_len, self.far.pages.items.len);
        var page_index = old_len / page_len;
        while (page_index < end_page) : (page_index += 1) {
            if (self.far.pages.items[page_index] == null) continue;
            const page = self.far.takePage(page_index);
            defer allocator.destroy(page);
            const first = page_index * page_len;
            @memcpy(self.births.items[first..][0..page_len], &page.births);
            const top = (std.mem.lastIndexOfScalar(bool, &page.alive, true) orelse continue) + 1;
            if (self.alive.items.len < first + top) {
                self.alive.appendNTimesAssumeCapacity(false, first + top - self.alive.items.len);
            }
            for (page.alive[0..top], first..) |alive, index| {
                if (alive) self.alive.items[index] = true;
            }
        }
    }

    /// Who is alive, a byte per id below `limit` (1 alive, 0 not): what a
    /// `WorldSnapshot` keeps.
    pub fn appendAliveBytes(self: *const EntityTable, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
        try out.ensureUnusedCapacity(allocator, self.limit());
        out.appendSliceAssumeCapacity(std.mem.sliceAsBytes(self.alive.items));
        if (self.far.count == 0) return;
        out.appendNTimesAssumeCapacity(0, self.births.items.len - self.alive.items.len);
        try self.far.appendAliveBytes(allocator, out, self.births.items.len);
    }

    /// Put back what `appendAliveBytes` wrote, onto a table with nobody alive
    /// (`clear`): `bytes[id]` non-zero is alive, and `count` ids are, as
    /// captured. The flat side grows over as many ids as `count` lets it;
    /// births stay as they are.
    pub fn restoreAliveBytes(self: *EntityTable, allocator: std.mem.Allocator, bytes: []const u8, count: usize) std.mem.Allocator.Error!void {
        std.debug.assert(self.count == 0 and self.alive.items.len == 0 and self.far.count == 0);
        try self.growFlat(allocator, @min(bytes.len, near_slack +| near_factor *| count));
        const flat_end = @min(bytes.len, self.births.items.len);
        var top = flat_end;
        while (top > 0 and bytes[top - 1] == 0) top -= 1;
        try self.alive.resize(allocator, top);
        for (bytes[0..top], self.alive.items) |byte, *alive| alive.* = byte != 0;
        try self.far.restoreAliveBytes(allocator, bytes[flat_end..], flat_end);
        self.count = count;
    }

    /// Room for what `restoreAliveBytes` is given, so that it cannot fail. Who is alive and every
    /// birth stay.
    pub fn makeRoom(self: *EntityTable, allocator: std.mem.Allocator, bytes: []const u8, count: usize) std.mem.Allocator.Error!void {
        try self.growFlat(allocator, @min(bytes.len, near_slack +| near_factor *| count));
        const flat_end = @min(bytes.len, self.births.items.len);
        try self.alive.ensureTotalCapacity(allocator, flat_end);
        try self.far.makeRoom(allocator, bytes[flat_end..], flat_end);
    }

    /// The birth of every alive id, in ascending order of id: what `putBirthsBack` needs. The
    /// caller frees it.
    pub fn aliveBirths(self: *const EntityTable, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u64 {
        const births = try allocator.alloc(u64, self.count);
        var ids = self.iterator();
        for (births) |*born| born.* = self.birth(ids.next().?);
        return births;
    }

    /// Give the ids their births from before back, once the ids alive then are alive again
    /// (`WorldSnapshot.restore`). An id destroyed and handed out again in between was born anew, and
    /// what keeps a body or a sound by entity would take the old entity for a new one
    /// (`World.bornAfter`).
    pub fn putBirthsBack(self: *EntityTable, births: []const u64) void {
        std.debug.assert(births.len == self.count);
        var ids = self.iterator();
        for (births) |born| {
            const entity = ids.next().?;
            const index: usize = entity;
            if (index < self.births.items.len) self.births.items[index] = born else self.far.setBirth(entity, born);
        }
    }

    /// Bytes held, by capacity.
    pub fn storageBytes(self: *const EntityTable) usize {
        return self.alive.capacity * @sizeOf(bool) +
            self.births.capacity * @sizeOf(u64) +
            self.far.storageBytes();
    }

    /// The alive ids in ascending order, the flat ones then the far ones. It
    /// reads the table as it is at each step.
    pub const Iterator = struct {
        table: *const EntityTable,
        next_index: usize = 0,

        /// The next alive id, or null past the last.
        pub inline fn next(self: *Iterator) ?Entity {
            while (self.next_index < self.table.alive.items.len) {
                const index = self.next_index;
                self.next_index += 1;
                if (self.table.alive.items[index]) return @intCast(index);
            }
            if (self.table.far.count == 0) return null;
            return self.nextFar();
        }

        noinline fn nextFar(self: *Iterator) ?Entity {
            var far = self.table.far.iterator(@max(self.next_index, self.table.births.items.len));
            defer self.next_index = far.next_index;
            return far.next();
        }
    };

    /// Walk the alive ids in ascending order.
    pub fn iterator(self: *const EntityTable) Iterator {
        return .{ .table = self };
    }
};

test {
    _ = @import("entity_table_tests.zig");
    _ = @import("entity_pages.zig");
}
