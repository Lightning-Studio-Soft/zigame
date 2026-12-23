/// Minimal ECS foundation — sparse-set entity storage.
/// Designed for comptime component registration (future: archetype tables).
const std = @import("std");
const SparseIndex = @import("sparse_index.zig").SparseIndex;

pub const Entity = u32;
pub const null_entity: Entity = std.math.maxInt(Entity);

/// Type-erased component storage using sparse sets.
/// Each component type gets its own SparseSet, keyed by Entity.
pub fn SparseSet(comptime T: type) type {
    return struct {
        const Self = @This();

        sparse: SparseIndex = .{},
        dense_entities: std.ArrayList(Entity) = .empty,
        dense_data: std.ArrayList(T) = .empty,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .dense_entities = .empty,
                .dense_data = .empty,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.sparse.deinit(self.allocator);
            self.dense_entities.deinit(self.allocator);
            self.dense_data.deinit(self.allocator);
        }

        pub fn insert(self: *Self, entity: Entity, component: T) !void {
            if (self.sparse.get(entity)) |idx| {
                // Update existing
                self.dense_data.items[idx] = component;
            } else {
                // Insert new
                const idx = self.dense_entities.items.len;
                try self.sparse.reserve(self.allocator, entity);
                try self.dense_entities.ensureUnusedCapacity(self.allocator, 1);
                try self.dense_data.ensureUnusedCapacity(self.allocator, 1);
                self.sparse.set(entity, idx);
                self.dense_entities.appendAssumeCapacity(entity);
                self.dense_data.appendAssumeCapacity(component);
            }
        }

        pub fn get(self: *const Self, entity: Entity) ?*const T {
            const idx = self.sparse.get(entity) orelse return null;
            return &self.dense_data.items[idx];
        }

        pub fn getMut(self: *Self, entity: Entity) ?*T {
            const idx = self.sparse.get(entity) orelse return null;
            return &self.dense_data.items[idx];
        }

        pub fn remove(self: *Self, entity: Entity) void {
            const idx = self.sparse.get(entity) orelse return;
            const last = self.dense_entities.items.len - 1;

            if (idx != last) {
                // Swap-remove: move last element into the gap
                const last_entity = self.dense_entities.items[last];
                self.dense_entities.items[idx] = last_entity;
                self.dense_data.items[idx] = self.dense_data.items[last];
                self.sparse.set(last_entity, idx);
            }

            _ = self.dense_entities.pop();
            _ = self.dense_data.pop();
            self.sparse.remove(entity);
        }

        pub fn has(self: *const Self, entity: Entity) bool {
            return self.sparse.contains(entity);
        }

        pub fn len(self: *const Self) usize {
            return self.dense_entities.items.len;
        }

        /// Bytes held, by capacity: the dense arrays and the sparse index's pages.
        pub fn storageBytes(self: *const Self) usize {
            return self.dense_entities.capacity * @sizeOf(Entity) + self.dense_data.capacity * @sizeOf(T) + self.sparse.storageBytes();
        }

        /// Remove every element, keeping the allocations.
        pub fn clear(self: *Self) void {
            self.sparse.removeAll(self.dense_entities.items);
            self.dense_entities.clearRetainingCapacity();
            self.dense_data.clearRetainingCapacity();
        }

        /// Iterate over all (entity, component) pairs.
        pub fn iter(self: *const Self) struct {
            entities: []const Entity,
            data: []const T,
            idx: usize,

            pub fn next(it: *@This()) ?struct { entity: Entity, component: *const T } {
                if (it.idx >= it.entities.len) return null;
                const i = it.idx;
                it.idx += 1;
                return .{ .entity = it.entities[i], .component = &it.data[i] };
            }
        } {
            return .{
                .entities = self.dense_entities.items,
                .data = self.dense_data.items,
                .idx = 0,
            };
        }
    };
}

/// Entity allocator with ID recycling via a free list.
/// Destroyed entities are reused on subsequent `create()` calls, the one
/// destroyed last first.
///
/// The free list is a stack of single ids, as a game's destroys leave them,
/// plus runs: `min_run` or more ascending ids pushed in a row (the ids a
/// `reserve` skips) are one run, which sits between two single ids and is
/// popped from its top. So reserving a far id (a scene or a save naming entity
/// 1,000,000) costs one run, not a slot for every id it skips, and `create()`
/// hands out exactly the ids one flat list of every free id would.
pub const EntityAllocator = struct {
    /// Ids pushed in a row from this many on are kept as one run.
    pub const min_run = 16;

    /// Ids `first .. first + len`, pushed in that order (the next pop is
    /// `first + len - 1`), on top of the first `at` single ids.
    pub const FreeRun = struct { at: usize, first: Entity, len: Entity };

    next: Entity = 0,
    /// The single free ids, bottom first.
    free: std.ArrayList(Entity) = .empty,
    /// The runs, bottom first: `at` never goes down.
    runs: std.ArrayList(FreeRun) = .empty,
    /// How many ids the runs hold.
    run_ids: usize = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) EntityAllocator {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EntityAllocator) void {
        self.free.deinit(self.allocator);
        self.runs.deinit(self.allocator);
    }

    /// True when the top of the stack is a run, not a single id.
    inline fn runOnTop(self: *const EntityAllocator) bool {
        const runs = self.runs.items;
        return runs.len != 0 and runs[runs.len - 1].at == self.free.items.len;
    }

    pub fn create(self: *EntityAllocator) Entity {
        if (self.runs.items.len != 0 and self.runOnTop()) return self.popRun();
        if (self.free.pop()) |recycled| {
            return recycled;
        }
        const id = self.next;
        self.next += 1;
        return id;
    }

    noinline fn popRun(self: *EntityAllocator) Entity {
        const top = &self.runs.items[self.runs.items.len - 1];
        top.len -= 1;
        const recycled = top.first + top.len;
        if (top.len == 0) _ = self.runs.pop();
        self.run_ids -= 1;
        return recycled;
    }

    pub fn destroy(self: *EntityAllocator, entity: Entity) void {
        self.free.append(self.allocator, entity) catch {};
    }

    /// Push `count` ids from `first` up, in ascending order, onto the free
    /// stack: as single ids when fewer than `min_run`, else as a run (one
    /// already on top grows when they carry on from it).
    pub fn pushFree(self: *EntityAllocator, first: Entity, count: Entity) error{OutOfMemory}!void {
        if (count < min_run) {
            try self.free.ensureUnusedCapacity(self.allocator, count);
            for (0..count) |offset| self.free.appendAssumeCapacity(first + @as(Entity, @intCast(offset)));
            return;
        }
        return self.pushRun(first, count);
    }

    fn pushRun(self: *EntityAllocator, first: Entity, count: Entity) error{OutOfMemory}!void {
        if (self.runOnTop()) {
            const top = &self.runs.items[self.runs.items.len - 1];
            if (@as(u64, top.first) + top.len == first) {
                top.len += count;
                self.run_ids += count;
                return;
            }
        }
        try self.runs.append(self.allocator, .{ .at = self.free.items.len, .first = first, .len = count });
        self.run_ids += count;
    }

    /// Take a specific id out of circulation so `create()` never hands it out:
    /// an id below `next` must be on the free list, and the free list's top
    /// takes its place (as a flat list's swap-remove would, so later `create()`
    /// calls hand out the same ids they always have); a higher one pushes every
    /// skipped id onto the free list first. Fails with `EntityInUse` when the
    /// id is already allocated.
    pub inline fn reserve(self: *EntityAllocator, entity: Entity) error{ EntityInUse, OutOfMemory }!void {
        if (entity < self.next) return self.takeFree(entity);
        const skipped = entity - self.next;
        if (skipped >= min_run) return self.reserveAfterRun(entity);
        try self.free.ensureUnusedCapacity(self.allocator, skipped);
        var id = self.next;
        while (id < entity) : (id += 1) self.free.appendAssumeCapacity(id);
        self.next = entity + 1;
    }

    noinline fn reserveAfterRun(self: *EntityAllocator, entity: Entity) error{OutOfMemory}!void {
        try self.pushRun(self.next, entity - self.next);
        self.next = entity + 1;
    }

    noinline fn takeFree(self: *EntityAllocator, entity: Entity) error{ EntityInUse, OutOfMemory }!void {
        if (std.mem.indexOfScalar(Entity, self.free.items, entity)) |index| {
            const top = self.create();
            // Not the top itself: the top's id takes its slot.
            if (top != entity) self.free.items[index] = top;
            return;
        }
        const at = for (self.runs.items, 0..) |run, index| {
            if (entity >= run.first and entity - run.first < run.len) break index;
        } else return error.EntityInUse;
        // The run splits around `entity`, with the top id in its place: at
        // most two more runs, made room for before anything changes.
        try self.runs.ensureUnusedCapacity(self.allocator, 2);
        const found = self.runs.items[at];
        const top_was_found = self.runOnTop() and at == self.runs.items.len - 1;
        const top = self.create();
        if (top == entity) return;
        // When the top was this run, it lost its last id; otherwise the pop
        // left this run where it was.
        const remaining = if (top_was_found) found.len - 1 else found.len;
        const offset = entity - found.first;
        var pieces: [3]FreeRun = undefined;
        var piece_count: usize = 0;
        if (offset > 0) {
            pieces[piece_count] = .{ .at = found.at, .first = found.first, .len = offset };
            piece_count += 1;
        }
        pieces[piece_count] = .{ .at = found.at, .first = top, .len = 1 };
        piece_count += 1;
        if (remaining - offset - 1 > 0) {
            pieces[piece_count] = .{ .at = found.at, .first = entity + 1, .len = remaining - offset - 1 };
            piece_count += 1;
        }
        self.runs.replaceRangeAssumeCapacity(at, 1, pieces[0..piece_count]);
    }

    /// The free ids in stack order, bottom first: the order a flat list of
    /// them would hold, which `WorldSnapshot` writes.
    pub const FreeIterator = struct {
        allocator: *const EntityAllocator,
        single: usize = 0,
        run: usize = 0,
        offset: Entity = 0,

        /// The next free id, or null past the top.
        pub fn next(self: *FreeIterator) ?Entity {
            const runs = self.allocator.runs.items;
            while (self.run < runs.len and runs[self.run].at == self.single) {
                const run = runs[self.run];
                if (self.offset < run.len) {
                    self.offset += 1;
                    return run.first + self.offset - 1;
                }
                self.run += 1;
                self.offset = 0;
            }
            if (self.single == self.allocator.free.items.len) return null;
            self.single += 1;
            return self.allocator.free.items[self.single - 1];
        }
    };

    /// Walk the free ids, bottom first.
    pub fn freeIds(self: *const EntityAllocator) FreeIterator {
        return .{ .allocator = self };
    }

    /// Builds the free list from its ids one at a time, bottom first, as a
    /// `WorldSnapshot` lists them: ascending ids in a row join into a run
    /// once there are `min_run` of them, so the list costs what it did
    /// before the snapshot. Call `finish` after the last id.
    pub const FreeBuilder = struct {
        target: *EntityAllocator,
        first: Entity = 0,
        len: Entity = 0,

        /// The next free id up the stack.
        pub fn push(self: *FreeBuilder, entity: Entity) error{OutOfMemory}!void {
            if (self.len != 0 and @as(u64, self.first) + self.len == entity) {
                self.len += 1;
                return;
            }
            try self.target.pushFree(self.first, self.len);
            self.first = entity;
            self.len = 1;
        }

        /// Push what is still held back; the list is complete.
        pub fn finish(self: *FreeBuilder) error{OutOfMemory}!void {
            try self.target.pushFree(self.first, self.len);
            self.len = 0;
        }
    };

    /// How much room a `FreeBuilder` needs for the same ids, counted by its own
    /// rule. `make` then gets it, and the builder cannot fail.
    pub const FreeRoom = struct {
        singles: usize = 0,
        runs: usize = 0,
        first: Entity = 0,
        len: Entity = 0,

        /// The next free id up the stack.
        pub fn push(self: *FreeRoom, entity: Entity) void {
            if (self.len != 0 and @as(u64, self.first) + self.len == entity) {
                self.len += 1;
                return;
            }
            self.count();
            self.first = entity;
            self.len = 1;
        }

        fn count(self: *FreeRoom) void {
            if (self.len < min_run) self.singles += self.len else self.runs += 1;
            self.len = 0;
        }

        /// Make room for all that was pushed in `target`'s free list, which
        /// stays as it is.
        pub fn make(self: *FreeRoom, target: *EntityAllocator) error{OutOfMemory}!void {
            self.count();
            try target.free.ensureTotalCapacity(target.allocator, self.singles);
            try target.runs.ensureTotalCapacity(target.allocator, self.runs);
        }
    };

    /// Push free ids onto this allocator's list through a `FreeBuilder`.
    pub fn freeBuilder(self: *EntityAllocator) FreeBuilder {
        return .{ .target = self };
    }

    /// How many ids are free.
    pub fn freeCount(self: *const EntityAllocator) usize {
        return self.free.items.len + self.run_ids;
    }

    /// Bytes held, by capacity.
    pub fn storageBytes(self: *const EntityAllocator) usize {
        return self.free.capacity * @sizeOf(Entity) + self.runs.capacity * @sizeOf(FreeRun);
    }

    /// Forget every id: the next `create()` returns 0 again.
    pub fn reset(self: *EntityAllocator) void {
        self.next = 0;
        self.free.clearRetainingCapacity();
        self.runs.clearRetainingCapacity();
        self.run_ids = 0;
    }

    /// Number of currently alive entities (allocated minus recycled).
    pub fn alive(self: *const EntityAllocator) usize {
        return @as(usize, self.next) - self.freeCount();
    }
};

test {
    _ = @import("sparse_set_tests.zig");
}
