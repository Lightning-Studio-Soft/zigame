//! Type-erased sparse-set component storage: one `ErasedStore` per component
//! type, holding raw bytes with the component's size and alignment. The World's
//! comptime API (`setComponent(entity, T, value)`) and its runtime API
//! (`ensureComponentByMeta(entity, meta)`) both read and write these stores, so a
//! component added by name from JSON and one added by type from Zig land in the
//! same place.
//!
//! Layout: `dense_data` is a 16-byte-aligned byte array with one element of
//! `elem_size` bytes per stored component, in the same order as
//! `dense_entities`. `elem_size` is the struct's `@sizeOf`, already padded to a
//! multiple of its alignment, so element `i` is at `i * elem_size` and stays
//! aligned for any alignment up to `component_meta.max_component_alignment`.
//!
//! Both writing entry points (`insertBytes`, `ensure`) accept a source that
//! points INTO this store's own `dense_data` — copying a component from one
//! entity to another is exactly that — and survive the reallocation the insert
//! may cause. See `insertBytes`.
//!
//! **When each row was last written** is kept beside its slot
//! (`sparse_index.zig`), noted by the World's own calls: the store does not know
//! the world's revision, so writing to one directly notes nothing. A reader asks
//! `changesSince` (`World.changesSince`).
const std = @import("std");
const sparse_set = @import("sparse_set.zig");
const change_stamps = @import("change_stamps.zig");
const StampedIndex = @import("sparse_index.zig").StampedIndex;
const component_meta = @import("component_meta.zig");

pub const Entity = sparse_set.Entity;
pub const Changes = change_stamps.Changes;

const data_alignment: std.mem.Alignment = .fromByteUnits(component_meta.max_component_alignment);

pub const ErasedStore = struct {
    allocator: std.mem.Allocator,
    /// The component's `typeId`.
    type_id: u64,
    /// Bytes per component.
    elem_size: usize,
    /// The component's alignment (≤ 16).
    alignment: usize,
    /// Entity → index into the dense arrays, and when its row was last written.
    sparse: StampedIndex = .{},
    /// The latest stamp of all.
    newest: u64 = 0,
    /// The last write that may have reached every row: the world cleared or
    /// restored, or this store handed out whole (`noteAll`).
    all_noted: u64 = 0,
    dense_entities: std.ArrayList(Entity) = .empty,
    dense_data: std.ArrayListAligned(u8, data_alignment) = .empty,

    pub const Error = error{
        /// `alignment` is above `max_component_alignment`.
        AlignmentTooLarge,
        OutOfMemory,
    };

    pub fn init(allocator: std.mem.Allocator, type_id: u64, elem_size: usize, alignment: usize) Error!ErasedStore {
        if (alignment > component_meta.max_component_alignment) return error.AlignmentTooLarge;
        return .{
            .allocator = allocator,
            .type_id = type_id,
            .elem_size = elem_size,
            .alignment = alignment,
        };
    }

    pub fn deinit(self: *ErasedStore) void {
        self.sparse.deinit(self.allocator);
        self.dense_entities.deinit(self.allocator);
        self.dense_data.deinit(self.allocator);
    }

    /// Number of stored components.
    pub fn len(self: *const ErasedStore) usize {
        return self.dense_entities.items.len;
    }

    /// **Bytes this store holds**, by capacity rather than length (what the
    /// allocator really handed out): the dense entity and data arrays and the
    /// sparse index's pages.
    pub fn storageBytes(self: *const ErasedStore) usize {
        return self.dense_entities.capacity * @sizeOf(Entity) + self.dense_data.capacity + self.sparse.storageBytes();
    }

    pub fn has(self: *const ErasedStore, entity: Entity) bool {
        return self.sparse.contains(entity);
    }

    /// The entities that have this component, in dense order. Valid until the
    /// next insert or remove.
    pub fn entities(self: *const ErasedStore) []const Entity {
        return self.dense_entities.items;
    }

    /// Bytes of the component stored at dense `index`.
    pub fn dataAt(self: *const ErasedStore, index: usize) [*]const u8 {
        return self.dense_data.items.ptr + index * self.elem_size;
    }

    fn dataAtMut(self: *ErasedStore, index: usize) [*]u8 {
        return self.dense_data.items.ptr + index * self.elem_size;
    }

    /// The component's bytes for `entity`, or null.
    pub fn getPtr(self: *const ErasedStore, entity: Entity) ?[*]const u8 {
        const index = self.sparse.get(entity) orelse return null;
        return self.dataAt(index);
    }

    /// The component's bytes for `entity` (mutable), or null.
    pub fn getPtrMut(self: *ErasedStore, entity: Entity) ?[*]u8 {
        const index = self.sparse.get(entity) orelse return null;
        return self.dataAtMut(index);
    }

    /// `getPtrMut`, noting the row as written at `revision` (the one the call
    /// moves the world to).
    pub inline fn getPtrNoting(self: *ErasedStore, entity: Entity, revision: u64) ?[*]u8 {
        const index = self.sparse.getNoting(entity, revision) orelse return null;
        self.newest = revision;
        return self.dataAtMut(index);
    }

    /// Note `entity`'s row, which is here or was just removed, as written at
    /// `revision`.
    pub fn note(self: *ErasedStore, entity: Entity, revision: u64) void {
        self.sparse.note(entity, revision);
        self.newest = revision;
    }

    /// Note every row there is, was or will be at `revision`.
    pub fn noteAll(self: *ErasedStore, revision: u64) void {
        self.all_noted = revision;
        self.newest = revision;
    }

    /// The entities whose row was added, handed out for writing or removed
    /// after the world stood at `revision`.
    pub fn changesSince(self: *const ErasedStore, revision: u64) Changes {
        if (self.newest <= revision) return .none;
        if (self.all_noted > revision) return .all;
        return .{ .some = .{ .pages = self.sparse.stampPages(), .since = revision } };
    }

    /// Insert or overwrite the component for `entity` with `bytes` (`elem_size` long).
    ///
    /// `bytes` may point into this store's OWN `dense_data`: copying a component
    /// from one entity to another (what `ops.duplicate` does) reads the source
    /// through `getPtr` and writes it back here, and both live in this store.
    /// Adding an element can reallocate `dense_data` and free the page the
    /// source sits on, so the source is remembered as an offset and re-derived
    /// after the store has grown. Without that the copy reads freed memory —
    /// the capacity-dependent crash that filled duplicated entities with `0x55`
    /// (`"UUUU..."` names, `1.466e13` positions) before this existed.
    pub fn insertBytes(self: *ErasedStore, entity: Entity, bytes: []const u8) std.mem.Allocator.Error!void {
        std.debug.assert(bytes.len == self.elem_size);
        const alias = self.offsetInStorage(bytes);
        const destination = try self.ensure(entity, null);
        const source: []const u8 = if (alias) |offset| self.dense_data.items[offset..][0..self.elem_size] else bytes;
        // Overwriting an entity with its own bytes: `@memcpy` may not alias, and
        // there is nothing to do. Any other pair of slots is disjoint, because
        // every element occupies its own `elem_size` bytes.
        if (source.ptr == destination) return;
        @memcpy(destination[0..self.elem_size], source);
    }

    /// Byte offset of `bytes` within `dense_data`, or null when it points
    /// somewhere else entirely. Pointers into different allocations only
    /// compare meaningfully as addresses, which is what this does.
    fn offsetInStorage(self: *const ErasedStore, bytes: []const u8) ?usize {
        const storage = self.dense_data.items;
        if (storage.len == 0) return null;
        const base = @intFromPtr(storage.ptr);
        const at = @intFromPtr(bytes.ptr);
        if (at < base or at + bytes.len > base + storage.len) return null;
        return at - base;
    }

    /// Return the component's bytes for `entity`, adding it first when missing:
    /// a new component is initialised from `init_bytes` (`elem_size` long) or
    /// zero-filled when that is null. Existing components are left untouched.
    pub fn ensure(self: *ErasedStore, entity: Entity, init_bytes: ?[]const u8) std.mem.Allocator.Error![*]u8 {
        if (self.sparse.get(entity)) |index| return self.dataAtMut(index);
        const index = self.dense_entities.items.len;
        // Same aliasing rule as `insertBytes`: `init_bytes` may live in the very
        // array the next line reallocates.
        const alias = if (init_bytes) |bytes| self.offsetInStorage(bytes) else null;
        try self.dense_entities.ensureUnusedCapacity(self.allocator, 1);
        try self.dense_data.ensureUnusedCapacity(self.allocator, self.elem_size);
        try self.sparse.put(self.allocator, entity, index);
        self.dense_entities.appendAssumeCapacity(entity);
        if (init_bytes) |bytes| {
            std.debug.assert(bytes.len == self.elem_size);
            const source: []const u8 = if (alias) |offset| self.dense_data.items[offset..][0..self.elem_size] else bytes;
            self.dense_data.appendSliceAssumeCapacity(source);
        } else {
            self.dense_data.appendNTimesAssumeCapacity(0, self.elem_size);
        }
        return self.dataAtMut(index);
    }

    /// Remove the component for `entity` (no-op when absent). Swap-remove: the
    /// last element moves into the gap.
    pub fn remove(self: *ErasedStore, entity: Entity) void {
        const index = self.sparse.get(entity) orelse return;
        const last = self.dense_entities.items.len - 1;
        if (index != last) {
            const last_entity = self.dense_entities.items[last];
            self.dense_entities.items[index] = last_entity;
            const src = self.dense_data.items[last * self.elem_size .. (last + 1) * self.elem_size];
            const dst = self.dense_data.items[index * self.elem_size .. (index + 1) * self.elem_size];
            @memcpy(dst, src);
            // Its slot exists, so this only overwrites it: no allocation.
            self.sparse.set(last_entity, index);
        }
        self.dense_entities.items.len = last;
        self.dense_data.items.len = last * self.elem_size;
        self.sparse.remove(entity);
    }

    /// Remove every component, keeping the allocations.
    pub fn clear(self: *ErasedStore) void {
        self.sparse.removeAll(self.dense_entities.items);
        self.dense_entities.clearRetainingCapacity();
        self.dense_data.clearRetainingCapacity();
    }

    /// **Replace the whole store** with `entities` and their `data`
    /// (`entities.len * elem_size` bytes, in the same order) — what a state
    /// snapshot puts back (`ecs/world_snapshot.zig`). On failure the store is
    /// left empty rather than half-filled.
    pub fn setAll(self: *ErasedStore, members: []align(1) const Entity, data: []const u8) std.mem.Allocator.Error!void {
        std.debug.assert(data.len == members.len * self.elem_size);
        self.clear();
        errdefer self.clear();
        try self.dense_entities.appendUnalignedSlice(self.allocator, members);
        try self.dense_data.appendSlice(self.allocator, data);
        for (members, 0..) |entity, index| try self.sparse.put(self.allocator, entity, index);
    }

    /// Room for `members`, so that `setAll` of them cannot fail. What the store
    /// holds stays.
    pub fn makeRoom(self: *ErasedStore, members: []align(1) const Entity) std.mem.Allocator.Error!void {
        try self.dense_entities.ensureTotalCapacity(self.allocator, members.len);
        try self.dense_data.ensureTotalCapacity(self.allocator, members.len * self.elem_size);
        for (members) |entity| try self.sparse.reserve(self.allocator, entity);
    }
};

test {
    _ = @import("erased_store_tests.zig");
}
