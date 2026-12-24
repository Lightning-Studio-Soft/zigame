//! **What a client puts away** (docs/NETWORKING.md → "Predicted actions").
//!
//! The authority rule takes the host's half off every entity that is not the
//! client's own: its behaviours, its health, what drives its body
//! (`state_sync.isKept`). An action's handler is written once and runs on both
//! sides, so on a client those components have to be there while it runs: a
//! door to open, a chest to empty, a target to hurt.
//!
//! The shelf keeps them, whole, as they were when they were taken off. `wake`
//! puts them all back into the world and `sleep` takes them off again, with
//! whatever the handler wrote into them: between the two nothing ticks, so the
//! client simulates nothing it should not.
//!
//! **A component the snapshots name** ("Health.current") is in the world too:
//! the sent fields as the host has them, the others as the scene has them, and
//! no reactions (`startOf`) — what follows from a death is the host's to do. A
//! handler finds it whole, and afterwards the world has what it had, the sent
//! fields as the handler left them.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const component_registry = @import("../ecs/component_registry.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const replication = @import("replication.zig");
const field_access = @import("../ecs/field_access.zig");
const reactions = @import("../components/reactions.zig");
const sync = @import("state_sync.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const ComponentMeta = component_meta.ComponentMeta;
const ComponentRegistry = component_registry.ComponentRegistry;
const Entity = sparse_set.Entity;
const Layout = replication.Layout;

/// A component's bytes, where they can be read as the component.
const Bytes = []align(16) u8;

/// One component put away.
const Part = struct {
    meta: *const ComponentMeta,
    bytes: Bytes,
    /// It stays in the world, whole (`Except`): these bytes are old.
    out: bool = false,
    /// While awake: what the world had of it, when the snapshots name it.
    shown: ?Bytes = null,
    /// While awake: not put into the world. The host took it off, or somebody
    /// here has given the entity one.
    left: bool = false,
};

/// What is kept of one entity, which is the one born then: its id may be
/// somebody else's by the time it is looked for.
const Kept = struct {
    born: u64,
    parts: std.ArrayList(Part) = .empty,

    fn partOf(self: *Kept, meta: *const ComponentMeta) ?*Part {
        for (self.parts.items) |*part| {
            if (part.meta.type_id == meta.type_id) return part;
        }
        return null;
    }
};

pub const Shelf = struct {
    allocator: Allocator,
    entities: std.AutoArrayHashMapUnmanaged(Entity, Kept) = .empty,
    awake: bool = false,
    /// What `startOf` answers with.
    start: std.ArrayListAligned(u8, .@"16") = .empty,

    pub fn init(allocator: Allocator) Shelf {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Shelf) void {
        for (self.entities.values()) |*kept| self.free(kept);
        self.entities.deinit(self.allocator);
        self.start.deinit(self.allocator);
    }

    fn free(self: *Shelf, kept: *Kept) void {
        for (kept.parts.items) |*part| self.freePart(part);
        kept.parts.deinit(self.allocator);
    }

    fn freePart(self: *Shelf, part: *Part) void {
        self.allocator.free(part.bytes);
        if (part.shown) |shown| self.allocator.free(shown);
    }

    /// **Take the host's half off `entity`** and keep it. What is kept already
    /// and has not been out stays, here and there: the world has of it what the
    /// snapshots say (`startOf`).
    pub fn put(self: *Shelf, world: *World, registry: *const ComponentRegistry, entity: Entity) void {
        const who = EntityRef.of(world, entity);
        if (self.entities.getPtr(entity)) |kept| {
            if (kept.born != who.born) self.forget(entity);
        }
        for (registry.allMetas()) |*meta| {
            if (sync.isKept(meta.name, meta.category)) continue;
            if (self.hasWhole(entity, meta)) continue;
            const live = world.getComponentByMeta(entity, meta) orelse continue;
            // Out of memory it is only gone, as it was before there was a shelf.
            self.store(who, meta, live[0..meta.size]) catch {};
            world.removeComponentByMeta(entity, meta);
        }
    }

    fn hasWhole(self: *Shelf, entity: Entity, meta: *const ComponentMeta) bool {
        const kept = self.entities.getPtr(entity) orelse return false;
        const part = kept.partOf(meta) orelse return false;
        return !part.out;
    }

    /// The same for one component, when `entity` has it.
    pub fn putOne(self: *Shelf, world: *World, entity: Entity, meta: *const ComponentMeta) void {
        const live = world.getComponentByMeta(entity, meta) orelse return;
        const who = EntityRef.of(world, entity);
        if (self.entities.getPtr(entity)) |kept| {
            if (kept.born != who.born) self.forget(entity);
        }
        self.store(who, meta, live[0..meta.size]) catch {};
        world.removeComponentByMeta(entity, meta);
    }

    fn store(self: *Shelf, who: EntityRef, meta: *const ComponentMeta, bytes: []const u8) error{OutOfMemory}!void {
        const place = try self.entities.getOrPut(self.allocator, who.entity);
        if (!place.found_existing) place.value_ptr.* = .{ .born = who.born };
        if (place.value_ptr.partOf(meta)) |part| {
            part.out = false;
            return @memcpy(part.bytes, bytes);
        }
        const copy = try self.copyOf(bytes);
        errdefer self.allocator.free(copy);
        try place.value_ptr.parts.append(self.allocator, .{ .meta = meta, .bytes = copy });
    }

    fn copyOf(self: *Shelf, bytes: []const u8) error{OutOfMemory}!Bytes {
        const copy = try self.allocator.alignedAlloc(u8, .@"16", bytes.len);
        @memcpy(copy, bytes);
        return copy;
    }

    /// One component of `entity` as it is kept, to read or to put right; null
    /// for none.
    pub fn get(self: *Shelf, world: *const World, entity: Entity, meta: *const ComponentMeta) ?Bytes {
        const kept = self.entities.getPtr(entity) orelse return null;
        if (kept.born != EntityRef.of(world, entity).born) return null;
        const part = kept.partOf(meta) orelse return null;
        return part.bytes;
    }

    /// **What a component the snapshots name begins as** in a client's world
    /// (`replication.ApplyOptions.Start`): the scene's own, so a health bar
    /// has its full length although only what is left is sent. Its reactions
    /// are the host's to run, so it has none here.
    pub fn startOf(ctx: *anyopaque, entity: Entity, meta: *const ComponentMeta) ?[]const u8 {
        const self: *Shelf = @ptrCast(@alignCast(ctx));
        const kept = self.entities.getPtr(entity) orelse return null;
        const part = kept.partOf(meta) orelse return null;
        self.start.clearRetainingCapacity();
        self.start.appendSlice(self.allocator, part.bytes) catch return null;
        for (meta.rows) |*rows| {
            if (std.mem.eql(u8, rows.name, reactions.table_name)) field_access.setRowCount(self.start.items.ptr, rows, 0);
        }
        return self.start.items;
    }

    /// What is gone without a word: with the scene it came in, or by a script.
    /// Whoever has its id by now has nothing here.
    pub fn forgetDead(self: *Shelf, world: *const World) void {
        var index: usize = 0;
        while (index < self.entities.count()) {
            const who = EntityRef{ .entity = self.entities.keys()[index], .born = self.entities.values()[index].born };
            if (who.isAlive(world)) index += 1 else self.forget(who.entity);
        }
    }

    /// `entity` is gone, or somebody else's now.
    pub fn forget(self: *Shelf, entity: Entity) void {
        var removed = self.entities.fetchSwapRemove(entity) orelse return;
        self.free(&removed.value);
    }

    /// **The host's word on what is kept**: the sent fields of `entity`'s
    /// components, from the world onto the shelf.
    pub fn refresh(self: *Shelf, world: *const World, entity: Entity, layout: *const Layout) void {
        const kept = self.entities.getPtr(entity) orelse return;
        for (kept.parts.items) |*part| {
            if (part.out) continue;
            const live = world.getComponentByMeta(entity, part.meta) orelse continue;
            replication.copySent(layout, part.meta, live, part.bytes.ptr);
        }
    }

    /// **Everything back where a handler finds it.** `layouts` says what the
    /// snapshots send of an entity.
    pub fn wake(self: *Shelf, world: *World, layouts: Layouts) void {
        if (self.awake) return;
        self.awake = true;
        self.forgetDead(world);
        for (self.entities.keys(), self.entities.values()) |entity, *kept| {
            for (kept.parts.items) |*part| {
                if (part.out) continue;
                self.wakePart(world, entity, part, layouts.call(layouts.ctx, entity));
            }
        }
    }

    fn wakePart(self: *Shelf, world: *World, entity: Entity, part: *Part, layout: ?*const Layout) void {
        const sent = if (layout) |found| found.sends(part.meta) else false;
        part.left = true;
        if (world.getComponentByMetaMut(entity, part.meta)) |live| {
            if (!sent) return;
            part.shown = self.copyOf(live[0..part.meta.size]) catch return;
            replication.copySent(layout.?, part.meta, live, part.bytes.ptr);
            @memcpy(live[0..part.meta.size], part.bytes);
        } else {
            if (sent) return;
            world.setComponentByMeta(entity, part.meta, part.bytes) catch return;
        }
        part.left = false;
    }

    /// The handler is over: off again, as it left them. `except` names the
    /// components that stay in the world for now (null: none).
    pub fn sleep(self: *Shelf, world: *World, layouts: Layouts, except: ?Except) void {
        if (!self.awake) return;
        self.awake = false;
        for (self.entities.keys(), self.entities.values()) |entity, *kept| {
            var index: usize = 0;
            while (index < kept.parts.items.len) {
                const part = &kept.parts.items[index];
                const stays = sleepPart(world, entity, part, layouts, except);
                if (part.shown) |shown| self.allocator.free(shown);
                part.shown = null;
                if (stays) {
                    index += 1;
                    continue;
                }
                self.freePart(part);
                _ = kept.parts.orderedRemove(index);
            }
        }
    }

    /// False when the handler took it off its entity for good.
    fn sleepPart(world: *World, entity: Entity, part: *Part, layouts: Layouts, except: ?Except) bool {
        if (part.left or !world.isAlive(entity)) return true;
        const live = world.getComponentByMetaMut(entity, part.meta) orelse return false;
        @memcpy(part.bytes, live[0..part.meta.size]);
        part.out = if (except) |ask| ask.call(ask.ctx, entity, part.meta) else false;
        if (part.out) return true;
        const shown = part.shown orelse {
            world.removeComponentByMeta(entity, part.meta);
            return true;
        };
        if (layouts.call(layouts.ctx, entity)) |sent| replication.copySent(sent, part.meta, live, shown.ptr);
        @memcpy(live[0..part.meta.size], shown);
        return true;
    }

    /// What the snapshots send of an entity, null for nothing.
    pub const Layouts = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, entity: Entity) ?*const Layout,
    };

    /// Which components stay in the world past `sleep`.
    pub const Except = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, entity: Entity, meta: *const ComponentMeta) bool,
    };
};

test {
    _ = @import("shelf_tests.zig");
}
