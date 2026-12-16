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
/// Destroyed entities are reused on subsequent `create()` calls.
pub const EntityAllocator = struct {
    next: Entity = 0,
    free: std.ArrayList(Entity) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) EntityAllocator {
        return .{
            .next = 0,
            .free = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *EntityAllocator) void {
        self.free.deinit(self.allocator);
    }

    pub fn create(self: *EntityAllocator) Entity {
        if (self.free.pop()) |recycled| {
            return recycled;
        }
        const id = self.next;
        self.next += 1;
        return id;
    }

    pub fn destroy(self: *EntityAllocator, entity: Entity) void {
        self.free.append(self.allocator, entity) catch {};
    }

    /// Take a specific id out of circulation so `create()` never hands it out:
    /// an id below `next` must be on the free list; a higher one pushes every
    /// skipped id onto the free list first. Fails with `EntityInUse` when the id
    /// is already allocated.
    pub fn reserve(self: *EntityAllocator, entity: Entity) error{ EntityInUse, OutOfMemory }!void {
        if (entity < self.next) {
            const index = std.mem.indexOfScalar(Entity, self.free.items, entity) orelse return error.EntityInUse;
            _ = self.free.swapRemove(index);
            return;
        }
        try self.free.ensureUnusedCapacity(self.allocator, @as(usize, entity) - self.next);
        var skipped = self.next;
        while (skipped < entity) : (skipped += 1) self.free.appendAssumeCapacity(skipped);
        self.next = entity + 1;
    }

    /// Forget every id: the next `create()` returns 0 again.
    pub fn reset(self: *EntityAllocator) void {
        self.next = 0;
        self.free.clearRetainingCapacity();
    }

    /// Number of currently alive entities (allocated minus recycled).
    pub fn alive(self: *const EntityAllocator) usize {
        return @as(usize, self.next) - self.free.items.len;
    }
};

test {
    _ = @import("sparse_set_tests.zig");
}
