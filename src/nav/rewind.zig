//! **Going back a few ticks** (docs/NAVIGATION.md → "Over a network"): a rollback
//! match that guessed another player's input wrong puts the game back and runs
//! those ticks again, and every way, every turn at a door and the ground under
//! them has to be what it was then.
//!
//! What changes from tick to tick stands in one block of memory
//! (`util/state_block.zig`), as the physics world does, and a save is a copy of
//! it. So whatever is added to an agent later goes back with the rest, with no
//! word about it here. What is made once and never changed after stands beside
//! the block, and a save only holds on to it: the tiles, the triangles of
//! files, the chunks of a voxel world. They are most of the bytes.
//!
//! What the threads of the pool work in, and the clock, belong to no tick.
const std = @import("std");
const builtin = @import("builtin");
const state_block = @import("../util/state_block.zig");
const world_mod = @import("../ecs/world.zig");
const mesh_mod = @import("mesh.zig");
const sources_mod = @import("sources.zig");
const voxel_ground = @import("voxel_ground.zig");
const system = @import("system.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const StateBlock = state_block.StateBlock;
const Navigation = system.Navigation;
const World = world_mod.World;

/// The most that can change from tick to tick in a match that can go back.
pub const capacity = state_block.default_capacity;

/// Where a navigation stands that can go back.
pub const Standing = struct {
    block: *StateBlock,
    lock: std.atomic.Mutex = .unlocked,

    pub fn create(outside: Allocator, bytes: usize) Allocator.Error!*Standing {
        const self = try outside.create(Standing);
        errdefer outside.destroy(self);
        self.* = .{ .block = try .create(outside, bytes) };
        return self;
    }

    pub fn destroy(self: *Standing, outside: Allocator) void {
        self.block.destroy();
        outside.destroy(self);
    }

    /// Nothing is in it any more.
    pub fn empty(self: *Standing) void {
        const left = self.block.liveCount();
        if (builtin.is_test and left != 0) std.debug.panic("navigation: {d} allocation(s) still held in the memory it goes back in", .{left});
        self.block.empty();
    }

    /// The block, for the threads of the pool too: they lengthen the ways.
    pub fn allocator(self: *Standing) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(context: *anyopaque) *Standing {
        const self: *Standing = @ptrCast(@alignCast(context));
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        return self;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self = take(context);
        defer self.lock.unlock();
        return self.block.allocator().rawAlloc(len, alignment, return_address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) bool {
        const self = take(context);
        defer self.lock.unlock();
        return self.block.allocator().rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self = take(context);
        defer self.lock.unlock();
        return self.block.allocator().rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const self = take(context);
        defer self.lock.unlock();
        self.block.allocator().rawFree(memory, alignment, return_address);
    }
};

/// What a save holds on to and does not copy.
const Kept = union(enum) {
    tile: *mesh_mod.KeptTile,
    model: *sources_mod.Model,
    voxels: struct {
        ground: *voxel_ground.VoxelGround,
        entity: world_mod.Entity,
        /// How many edits it had taken in.
        edits: usize,
    },

    fn hold(self: *const Kept) void {
        switch (self.*) {
            .tile => |tile| tile.holders += 1,
            .model => |model| model.holders += 1,
            .voxels => |*voxels| voxels.ground.holders += 1,
        }
    }

    fn letGo(self: *const Kept, outside: Allocator) void {
        switch (self.*) {
            .tile => |tile| tile.letGo(outside),
            .model => |model| model.letGo(outside),
            .voxels => |*voxels| voxels.ground.letGo(),
        }
    }
};

/// The navigation between two ticks.
pub const Moment = struct {
    memory: state_block.Save,
    /// It points into that memory.
    navigation: Navigation,
    kept: []Kept,

    /// Bytes it copied.
    pub fn bytes(self: *const Moment) usize {
        return self.memory.len + std.mem.sliceAsBytes(self.kept).len + @sizeOf(Moment);
    }
};

/// Remember it as it is, between two ticks, `noteBirths` said before. Null
/// while nothing has navigated since the match began. `forget` it at last.
pub fn save(navigation: *const Navigation) Allocator.Error!?Moment {
    const standing = navigation.standing orelse return null;
    const outside = navigation.grounds.outside;
    const kept = try everythingKept(navigation, outside);
    errdefer outside.free(kept);
    const memory = try standing.block.save();
    for (kept) |*thing| thing.hold();
    return .{ .memory = memory, .navigation = navigation.*, .kept = kept };
}

fn everythingKept(navigation: *const Navigation, outside: Allocator) Allocator.Error![]Kept {
    const sources = &navigation.sources;
    var count = sources.models.count() + sources.diggable.items.len;
    for (navigation.grounds.list.items) |ground| count += ground.mesh.places.count();
    const kept = try outside.alloc(Kept, count);
    var at: usize = 0;
    for (navigation.grounds.list.items) |ground| {
        for (ground.mesh.places.values()) |slot| {
            kept[at] = .{ .tile = ground.mesh.slots.items[slot].kept };
            at += 1;
        }
    }
    for (sources.models.values()) |used| {
        kept[at] = .{ .model = used.model };
        at += 1;
    }
    for (sources.diggable.items) |index| {
        const source = &sources.list.items[index];
        const ground = source.voxels.?;
        kept[at] = .{ .voxels = .{ .ground = ground, .entity = source.key.entity, .edits = ground.edits.items.len } };
        at += 1;
    }
    std.debug.assert(at == count);
    return kept;
}

/// **As it was at `moment`**, to the bit. `world` and the voxels that `reader`
/// reads have gone back already. Before `moment` nothing had navigated when it
/// is null, or another match was played.
pub fn goBack(navigation: *Navigation, moment: ?*const Moment, world: *const World, reader: *const sources_mod.Reader) void {
    const time = navigation.time;
    navigation.reset();
    navigation.time = time;
    const saved = moment orelse return;
    const standing = navigation.standing orelse return;
    if (saved.navigation.standing != standing) return;
    standing.block.restore(&saved.memory);
    // Those belong to no tick, and have grown since.
    const arenas = navigation.grounds.arenas;
    const searchers = navigation.agents.searchers;
    navigation.* = saved.navigation;
    navigation.grounds.arenas = arenas;
    navigation.agents.searchers = searchers;
    navigation.time = time;
    // Whoever is on the id of another since then counts as born today.
    navigation.agents.looked_at = world.write_revision;
    for (saved.kept) |*thing| {
        thing.hold();
        if (thing.* == .voxels) thing.voxels.ground.goBack(sources_mod.voxelsOf(reader, thing.voxels.entity), thing.voxels.edits);
    }
}

/// Nobody goes back to `moment` any more.
pub fn forget(navigation: *Navigation, moment: Moment) void {
    const outside = navigation.grounds.outside;
    for (moment.kept) |*thing| thing.letGo(outside);
    outside.free(moment.kept);
    if (navigation.standing) |standing| standing.block.drop(moment.memory) else outside.free(moment.memory.buffer);
}

test {
    _ = @import("rewind_tests.zig");
}
