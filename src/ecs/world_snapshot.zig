//! **A `World` as bytes, and back** (docs/NETWORKING.md → "Rollback"): every
//! store's raw component bytes with their entities, the entity allocator
//! (its next id and its free list, so an entity made after a restore gets the
//! id it got on the first timeline), the alive table, every name, parent and
//! child list, and the root order. Nothing is interpreted — a hidden store
//! (a particle pool) rides along with the registered ones — which is what
//! makes a capture a few memcpys and a restore the same again.
//!
//! The scene JSON `Play` snapshots (`Session.takeSnapshot`) are for a person
//! and a file; this is for a rollback every frame. `restore` goes through
//! `World.clear` first, which bumps `write_revision`, so a consumer caching on
//! the revision sees the restore as the write it is.
//!
//! **Who is still the same** is kept beside the bytes, as when each entity was
//! born. Whatever follows an entity by its id (a sound, a body, its last place on
//! the screen) goes on with it over a restore. Only an id that another entity had
//! since the capture counts as born at the restore (`World.bornAfter`), or the one
//! that comes back would go on from where the other stood, with its sound. Not all
//! of them: every rollback would start every sound over.
//!
//! **Fur that scripts changed** (`World.fur_edits`) is beside the bytes too: a coat's can be 12 MB, so a capture keeps the
//! same squares, which are copied when somebody paints them.
const std = @import("std");
const world_mod = @import("world.zig");
const sparse_set = @import("sparse_set.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const ErasedStore = @import("erased_store.zig").ErasedStore;
const Name = world_mod.Name;
const Parent = world_mod.Parent;
const Children = world_mod.Children;
const Patch = @import("../fur/edits.zig").Patch;

/// The first four bytes of a capture.
pub const magic: u32 = 0x5357_475A; // "ZGWS"
pub const version: u16 = 1;

pub const RestoreError = error{
    /// Not a capture of this version (a store's size disagrees, a length runs
    /// past the end).
    Malformed,
    /// A store's alignment is more than the world supports.
    AlignmentTooLarge,
    OutOfMemory,
};

pub const WorldSnapshot = struct {
    bytes: []u8,
    /// When each entity was born, by ascending id. Not among `bytes`: it says
    /// something in the world it was taken of alone, and two captures of one state
    /// are the same bytes. A snapshot without it brings everything back as new.
    births: []const u64 = &.{},
    fur: Fur = .{},

    /// The changed fur of each entity that has any. `allocator` is the world's.
    const Fur = struct {
        worn: []Worn = &.{},
        allocator: Allocator = undefined,

        const Worn = struct { entity: Entity, patch: Patch };

        fn of(allocator: Allocator, world: *const World) error{OutOfMemory}!Fur {
            const worn = try allocator.alloc(Worn, world.fur_edits.by_entity.count());
            var done: usize = 0;
            errdefer {
                for (worn[0..done]) |*one| one.patch.deinit(world.allocator);
                allocator.free(worn);
            }
            var all = world.fur_edits.by_entity.iterator();
            while (all.next()) |one| : (done += 1) worn[done] = .{ .entity = one.key_ptr.*, .patch = try one.value_ptr.share(world.allocator) };
            return .{ .worn = worn, .allocator = world.allocator };
        }

        fn deinit(self: *Fur, allocator: Allocator) void {
            for (self.worn) |*one| one.patch.deinit(self.allocator);
            allocator.free(self.worn);
        }

        /// `was` is what the world had until now.
        fn restore(self: *const Fur, world: *World, was: *std.AutoHashMapUnmanaged(Entity, Patch)) error{OutOfMemory}!void {
            const store = &world.fur_edits;
            for (self.worn) |*one| {
                if (was.getPtr(one.entity)) |now| if (now.isLike(&one.patch)) {
                    // Whoever drew it has it still.
                    try store.putBack(world.allocator, one.entity, now.*);
                    _ = was.remove(one.entity);
                    continue;
                };
                const same = std.meta.eql(self.allocator, world.allocator);
                var patch = if (same) try one.patch.share(world.allocator) else try one.patch.copy(world.allocator);
                errdefer patch.deinit(world.allocator);
                _ = try store.put(world.allocator, one.entity, patch);
            }
        }
    };

    /// Capture `world`.
    pub fn capture(allocator: Allocator, world: *const World) error{OutOfMemory}!WorldSnapshot {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var writer = Writer{ .allocator = allocator, .out = &out };
        try writer.int(u32, magic);
        try writer.int(u16, version);
        // The entity allocator.
        try writer.int(u32, world.entities.next);
        // The free list as the flat list of ids it stands for, bottom first.
        try writer.int(u32, @intCast(world.entities.freeCount()));
        var free = world.entities.freeIds();
        while (free.next()) |entity| try writer.int(u32, entity);
        // Who is alive: a byte per id below `idLimit`.
        try writer.int(u32, @intCast(world.idLimit()));
        try writer.int(u32, @intCast(world.entityCount()));
        try world.entity_table.appendAliveBytes(allocator, &out);
        // Names, parents, children: entity + the plain struct's bytes.
        try writer.sparse(Name, &world.names);
        try writer.sparse(Parent, &world.parents);
        try writer.sparse(Children, &world.children);
        try writer.int(u32, @intCast(world.root_order.items.len));
        for (world.root_order.items) |entity| try writer.int(u32, entity);
        // Every store, in creation order.
        const stores = world.allStores();
        try writer.int(u32, @intCast(stores.len));
        for (stores) |store| {
            try writer.int(u64, store.type_id);
            try writer.int(u32, @intCast(store.elem_size));
            try writer.int(u32, @intCast(store.alignment));
            const entities = store.entities();
            try writer.int(u32, @intCast(entities.len));
            for (entities) |entity| try writer.int(u32, entity);
            try writer.bytes(store.dense_data.items[0 .. entities.len * store.elem_size]);
        }
        const births = try allocator.alloc(u64, world.entityCount());
        errdefer allocator.free(births);
        var alive = world.entityIterator();
        for (births) |*born| born.* = world.entity_table.birth(alive.next().?);
        var fur = try Fur.of(allocator, world);
        errdefer fur.deinit(allocator);
        return .{ .bytes = try out.toOwnedSlice(allocator), .births = births, .fur = fur };
    }

    pub fn deinit(self: *WorldSnapshot, allocator: Allocator) void {
        allocator.free(self.bytes);
        allocator.free(self.births);
        self.fur.deinit(allocator);
        self.* = undefined;
    }

    /// Bytes the capture holds.
    pub fn len(self: *const WorldSnapshot) usize {
        return self.bytes.len + std.mem.sliceAsBytes(self.births).len;
    }

    /// Get the memory `restore` will ask for, so that it cannot run out of it
    /// half way. The world stays as it is, also when there is none to be had.
    /// A rollback does without: it goes back over a world that had room for
    /// the same things a few frames ago.
    pub fn makeRoom(self: *const WorldSnapshot, world: *World) RestoreError!void {
        var reader = Reader{ .bytes = self.bytes };
        if (try reader.int(u32) != magic) return error.Malformed;
        if (try reader.int(u16) != version) return error.Malformed;
        _ = try reader.int(u32);
        const free_len = try reader.int(u32);
        var free: sparse_set.EntityAllocator.FreeRoom = .{};
        for (0..free_len) |_| free.push(try reader.int(u32));
        try free.make(&world.entities);
        const alive_len = try reader.int(u32);
        const alive_count = try reader.int(u32);
        try world.entity_table.makeRoom(world.allocator, try reader.take(alive_len), alive_count);
        try reader.roomFor(Name, &world.names);
        try reader.roomFor(Parent, &world.parents);
        try reader.roomFor(Children, &world.children);
        const roots = try reader.int(u32);
        _ = try reader.list(roots, @sizeOf(Entity));
        try world.root_order.ensureTotalCapacity(world.allocator, @max(roots, alive_count));
        for (0..try reader.int(u32)) |_| {
            const store = try reader.store(world);
            try store.target.makeRoom(store.members);
        }
    }

    /// Put the world back exactly as captured. On a malformed capture, or with
    /// no memory for it (`makeRoom`), the world is left cleared, never
    /// half-restored.
    pub fn restore(self: *const WorldSnapshot, world: *World) RestoreError!void {
        self.restoreInner(world) catch |err| {
            world.clear();
            return err;
        };
    }

    fn restoreInner(self: *const WorldSnapshot, world: *World) RestoreError!void {
        var reader = Reader{ .bytes = self.bytes };
        if (try reader.int(u32) != magic) return error.Malformed;
        if (try reader.int(u16) != version) return error.Malformed;
        var fur = world.fur_edits.by_entity;
        world.fur_edits.by_entity = .empty;
        defer {
            var left = fur.valueIterator();
            while (left.next()) |patch| patch.deinit(world.allocator);
            fur.deinit(world.allocator);
        }
        world.clear();
        // The entity allocator.
        world.entities.next = try reader.int(u32);
        const free_len = try reader.int(u32);
        var free = world.entities.freeBuilder();
        var index: u32 = 0;
        while (index < free_len) : (index += 1) try free.push(try reader.int(u32));
        try free.finish();
        // Who is alive.
        const alive_len = try reader.int(u32);
        const alive_count = try reader.int(u32);
        try world.entity_table.restoreAliveBytes(world.allocator, try reader.take(alive_len), alive_count);
        self.noteBirths(world);
        try reader.sparse(Name, &world.names);
        try reader.sparse(Parent, &world.parents);
        try reader.sparse(Children, &world.children);
        const roots = try reader.int(u32);
        try world.root_order.ensureTotalCapacity(world.allocator, @max(roots, alive_count));
        index = 0;
        while (index < roots) : (index += 1) world.root_order.appendAssumeCapacity(try reader.int(u32));
        // The stores.
        const store_count = try reader.int(u32);
        index = 0;
        while (index < store_count) : (index += 1) {
            const store = try reader.store(world);
            try store.target.setAll(store.members, store.data);
        }
        if (reader.pos != self.bytes.len) return error.Malformed;
        try self.fur.restore(world, &fur);
    }

    /// Have whoever is back on an id that was handed out since the capture count
    /// as born now: the table still says when that was.
    fn noteBirths(self: *const WorldSnapshot, world: *World) void {
        var alive = world.entityIterator();
        var place: usize = 0;
        while (alive.next()) |entity| : (place += 1) {
            if (place < self.births.len and self.births[place] == world.entity_table.birth(entity)) continue;
            world.entity_table.setBirth(entity, world.write_revision);
        }
    }
};

const Writer = struct {
    allocator: Allocator,
    out: *std.ArrayList(u8),

    fn int(self: *Writer, comptime T: type, value: T) error{OutOfMemory}!void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try self.out.appendSlice(self.allocator, &buffer);
    }

    fn bytes(self: *Writer, data: []const u8) error{OutOfMemory}!void {
        try self.out.appendSlice(self.allocator, data);
    }

    fn sparse(self: *Writer, comptime T: type, set: *const sparse_set.SparseSet(T)) error{OutOfMemory}!void {
        try self.int(u32, @intCast(set.len()));
        var entries = set.iter();
        while (entries.next()) |entry| {
            try self.int(u32, entry.entity);
            try self.bytes(std.mem.asBytes(entry.component));
        }
    }
};

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn int(self: *Reader, comptime T: type) error{Malformed}!T {
        const size = @sizeOf(T);
        if (self.bytes.len - self.pos < size) return error.Malformed;
        const value = std.mem.readInt(T, self.bytes[self.pos..][0..size], .little);
        self.pos += size;
        return value;
    }

    fn take(self: *Reader, count: usize) error{Malformed}![]const u8 {
        if (self.bytes.len - self.pos < count) return error.Malformed;
        const slice = self.bytes[self.pos .. self.pos + count];
        self.pos += count;
        return slice;
    }

    /// `count` things of `size` bytes.
    fn list(self: *Reader, count: u32, size: usize) error{Malformed}![]const u8 {
        return self.take(std.math.mul(usize, count, size) catch return error.Malformed);
    }

    fn sparse(self: *Reader, comptime T: type, set: *sparse_set.SparseSet(T)) RestoreError!void {
        const count = try self.int(u32);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const entity = try self.int(u32);
            const raw = try self.take(@sizeOf(T));
            var value: T = undefined;
            @memcpy(std.mem.asBytes(&value), raw);
            set.insert(entity, value) catch return error.OutOfMemory;
        }
    }

    /// Step over what `sparse` reads into `set`, making room for it there.
    fn roomFor(self: *Reader, comptime T: type, set: *sparse_set.SparseSet(T)) RestoreError!void {
        const count = try self.int(u32);
        const entry_size = @sizeOf(Entity) + @sizeOf(T);
        const entries = try self.list(count, entry_size);
        try set.dense_entities.ensureTotalCapacity(set.allocator, count);
        try set.dense_data.ensureTotalCapacity(set.allocator, count);
        for (0..count) |index| {
            const entity = std.mem.readInt(u32, entries[index * entry_size ..][0..4], .little);
            try set.sparse.reserve(set.allocator, entity);
        }
    }

    /// The next store of the capture, and the one it goes into.
    fn store(self: *Reader, world: *World) RestoreError!Store {
        const type_id = try self.int(u64);
        const elem_size = try self.int(u32);
        const alignment = try self.int(u32);
        const count = try self.int(u32);
        const target = world.ensureStore(type_id, elem_size, alignment) catch |err| switch (err) {
            error.AlignmentTooLarge => return error.AlignmentTooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        if (target.elem_size != elem_size) return error.Malformed;
        return .{
            .target = target,
            .members = std.mem.bytesAsSlice(Entity, try self.list(count, @sizeOf(Entity))),
            .data = try self.list(count, elem_size),
        };
    }

    const Store = struct {
        target: *ErasedStore,
        /// As they lie in the capture, wherever that is in memory.
        members: []align(1) const Entity,
        data: []const u8,
    };
};

test {
    _ = @import("world_snapshot_tests.zig");
}
