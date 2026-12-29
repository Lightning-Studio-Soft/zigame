//! **What a stretch of code did to a `World`, and how to take it back**
//! (docs/NETWORKING.md → "Predicted actions").
//!
//! While a journal is attached (`World.journal`), every call that writes the
//! world first notes what was there: a component's bytes the first time it is
//! handed out for writing, a new entity, an entity about to go with all it
//! had, a name, a parent. The World's own write calls are the only door
//! (`World.write_revision` counts on the same thing), so nothing a handler
//! does is missed and the cost is what it touched, never the world's size.
//!
//! Two ways back:
//!
//! - `takeBackNow` right after: the world reads as if the code never ran
//!   (a refused action changes nothing).
//! - `close` when it is over, then `takeBackLater` any number of ticks after:
//!   other things have changed the world since, so a number is put back **by
//!   what the code added to it** (ammunition 10 → 9, then 9 → 8 by a second
//!   shot; the first refused leaves 9) and any other value only while it still
//!   is what the code left. `Change.forward` is the same thing the other way:
//!   the host's older value with the change on top. A journal kept from code
//!   that ran later goes back to what was there before both
//!   (`forgetEarlier`).
//!
//! Both write through the same calls, so what goes back is noted like any
//! other write: whoever keeps something made of the world (a picture of it,
//! `World.changesSince`) hears of it and makes it anew.
//!
//! By then an id may be somebody else's: whatever is kept here is kept as an
//! `EntityRef`, and what is no longer the same one is left alone. While the
//! code itself runs, the world hands out no id it freed (`letGo`): what it
//! makes in place of what it broke is another thing.
//!
//! One journal at a time per world, on the thread that owns the world.
const std = @import("std");
const world_mod = @import("world.zig");
const sparse_set = @import("sparse_set.zig");
const erased_store = @import("erased_store.zig");
const component_meta = @import("component_meta.zig");
const component_registry = @import("component_registry.zig");
const field_access = @import("field_access.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const EntityRef = @import("entity_ref.zig").EntityRef;
const EditJournal = @import("../fur/edit_journal.zig").Journal;
const ErasedStore = erased_store.ErasedStore;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentRegistry = component_registry.ComponentRegistry;

/// A piece of `WorldJournal.bytes`.
const Span = struct { offset: usize, len: usize };

/// One component the code was handed for writing, added or removed.
pub const Touched = struct {
    who: EntityRef,
    type_id: u64,
    alignment: usize,
    /// What it held before (null: the entity had none).
    before: ?Span,
    /// What it held at `close` (null: none, or not closed yet).
    after: ?Span = null,
    /// **Code that ran later set this itself** (`forgetEarlier`): it took the
    /// component away or gave it anew (or gave the entity another name, another
    /// place). What is there now has nothing of this one's in it, and taking
    /// this one back leaves it as it is.
    overtaken: bool = false,
};

/// An entity that went, with everything it had: when it went, and from
/// `close` on what it had before the code ran.
pub const Gone = struct {
    who: EntityRef,
    name: ?world_mod.Name,
    place: Place,
    /// Its children then, in `WorldJournal.ids`.
    children: Span,
    /// Its components then, in `WorldJournal.lost`.
    components: Span,
    /// It never comes back: what made it was taken back itself.
    never: bool = false,
};

const Lost = struct { type_id: u64, alignment: usize, bytes: Span };

/// Under whom an entity stood, and where among its siblings (among an
/// explicit root order).
pub const Place = struct { parent: ?EntityRef, index: usize };

const Step = union(enum) {
    /// Index into `touched`.
    touched: usize,
    created: EntityRef,
    /// Index into `gone`.
    gone: usize,
    renamed: struct { who: EntityRef, name: ?world_mod.Name },
    moved: struct { who: EntityRef, place: Place },
};

/// A name, or a place, the code gave an entity: before it and after it.
/// `overtaken` as in `Touched`.
const Renamed = struct { who: EntityRef, before: ?world_mod.Name, after: ?world_mod.Name, overtaken: bool = false };
const Moved = struct { who: EntityRef, before: Place, after: Place, goes_back: bool = false, overtaken: bool = false };

pub const WorldJournal = struct {
    allocator: Allocator,
    steps: std.ArrayList(Step) = .empty,
    touched: std.ArrayList(Touched) = .empty,
    gone: std.ArrayList(Gone) = .empty,
    lost: std.ArrayList(Lost) = .empty,
    ids: std.ArrayList(EntityRef) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    /// Ids of what the code destroyed that the world has not got back yet: what
    /// the code makes next must not be taken for one it destroyed.
    held: std.ArrayList(Entity) = .empty,
    /// Written by `close`.
    renames: std.ArrayList(Renamed) = .empty,
    moves: std.ArrayList(Moved) = .empty,
    /// Entities made while it was attached, still alive as far as it knows,
    /// each with its birth.
    made: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    seen: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// The changed fur of a mesh, which is in no component.
    fur: EditJournal,
    /// Something could not be written down (out of memory, the world cleared):
    /// nothing is taken back from here on.
    broken: bool = false,

    const Key = struct { entity: Entity, type_id: u64 };

    pub fn init(allocator: Allocator) WorldJournal {
        return .{ .allocator = allocator, .fur = .{ .allocator = allocator } };
    }

    /// From here to `detach`, what is written to `world` is written down.
    pub fn attach(self: *WorldJournal, world: *World) void {
        std.debug.assert(world.journal == null);
        world.journal = self;
        self.fur.attach(world);
    }

    pub fn detach(self: *WorldJournal, world: *World) void {
        world.journal = null;
        self.fur.detach(world);
        if (self.fur.broken) self.broken = true;
    }

    pub fn deinit(self: *WorldJournal) void {
        self.steps.deinit(self.allocator);
        self.touched.deinit(self.allocator);
        self.gone.deinit(self.allocator);
        self.lost.deinit(self.allocator);
        self.ids.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.held.deinit(self.allocator);
        self.renames.deinit(self.allocator);
        self.moves.deinit(self.allocator);
        self.made.deinit(self.allocator);
        self.seen.deinit(self.allocator);
        self.fur.deinit();
        self.* = undefined;
    }

    /// Whether nothing was written while it was attached.
    pub fn isEmpty(self: *const WorldJournal) bool {
        return self.steps.items.len == 0 and self.fur.coats.items.len == 0;
    }

    // ─── What the World says before it writes ───────────────────────────

    fn keep(self: *WorldJournal, data: []const u8) error{OutOfMemory}!Span {
        const span = Span{ .offset = self.bytes.items.len, .len = data.len };
        try self.bytes.appendSlice(self.allocator, data);
        return span;
    }

    /// `entity`'s component in `store` is about to be written, added or
    /// removed.
    pub fn noteComponent(self: *WorldJournal, world: *const World, store: *const ErasedStore, entity: Entity) void {
        if (self.broken or self.made.contains(entity)) return;
        self.noteComponentOf(world, store, entity) catch {
            self.broken = true;
        };
    }

    fn noteComponentOf(self: *WorldJournal, world: *const World, store: *const ErasedStore, entity: Entity) error{OutOfMemory}!void {
        const found = try self.seen.getOrPut(self.allocator, .{ .entity = entity, .type_id = store.type_id });
        if (found.found_existing) return;
        const before: ?Span = if (store.getPtr(entity)) |data| try self.keep(data[0..store.elem_size]) else null;
        try self.steps.append(self.allocator, .{ .touched = self.touched.items.len });
        try self.touched.append(self.allocator, .{ .who = .of(world, entity), .type_id = store.type_id, .alignment = store.alignment, .before = before });
    }

    /// `entity` was just created.
    pub fn noteCreated(self: *WorldJournal, world: *const World, entity: Entity) void {
        if (self.broken) return;
        const who = EntityRef.of(world, entity);
        self.made.put(self.allocator, entity, who.born) catch {
            self.broken = true;
            return;
        };
        self.steps.append(self.allocator, .{ .created = who }) catch {
            self.broken = true;
        };
    }

    /// `entity` is about to be destroyed. True: the world is not to hand its id
    /// out again before it hears of it (`letGo`).
    pub fn noteDestroyed(self: *WorldJournal, world: *const World, entity: Entity) bool {
        if (self.broken) return false;
        self.noteDestroyedOf(world, entity) catch {
            self.broken = true;
            return false;
        };
        return true;
    }

    /// The ids of what the code destroyed are the world's again. Called with the
    /// code over, whatever became of it.
    pub fn letGo(self: *WorldJournal, world: *World) void {
        for (self.held.items) |entity| world.entities.destroy(entity);
        self.held.clearRetainingCapacity();
    }

    fn noteDestroyedOf(self: *WorldJournal, world: *const World, entity: Entity) error{OutOfMemory}!void {
        try self.held.ensureUnusedCapacity(self.allocator, 1);
        if (world.getChildren(entity)) |children| {
            // They lose their parent, and nothing else says so.
            for (children) |child| self.noteParent(world, child);
        }
        if (self.made.remove(entity)) return self.held.appendAssumeCapacity(entity);
        const first_child = self.ids.items.len;
        if (world.getChildren(entity)) |children| {
            for (children) |child| try self.ids.append(self.allocator, .of(world, child));
        }
        const first_lost = self.lost.items.len;
        for (world.allStores()) |store| {
            const data = store.getPtr(entity) orelse continue;
            const span = try self.keep(data[0..store.elem_size]);
            try self.lost.append(self.allocator, .{ .type_id = store.type_id, .alignment = store.alignment, .bytes = span });
        }
        try self.steps.append(self.allocator, .{ .gone = self.gone.items.len });
        try self.gone.append(self.allocator, .{
            .who = .of(world, entity),
            .name = nameOf(world, entity),
            .place = whereIs(world, entity),
            .children = .{ .offset = first_child, .len = self.ids.items.len - first_child },
            .components = .{ .offset = first_lost, .len = self.lost.items.len - first_lost },
        });
        self.held.appendAssumeCapacity(entity);
    }

    /// `entity` is about to be named or lose its name.
    pub fn noteName(self: *WorldJournal, world: *const World, entity: Entity) void {
        if (self.broken or self.made.contains(entity)) return;
        self.steps.append(self.allocator, .{ .renamed = .{ .who = .of(world, entity), .name = nameOf(world, entity) } }) catch {
            self.broken = true;
        };
    }

    /// `entity` is about to move under another parent, or among its siblings.
    pub fn noteParent(self: *WorldJournal, world: *const World, entity: Entity) void {
        if (self.broken or self.made.contains(entity)) return;
        self.steps.append(self.allocator, .{ .moved = .{ .who = .of(world, entity), .place = whereIs(world, entity) } }) catch {
            self.broken = true;
        };
    }

    /// The whole world was replaced: there is nothing to go back to.
    pub fn noteCleared(self: *WorldJournal) void {
        self.broken = true;
        self.fur.broken = true;
        self.held.clearRetainingCapacity();
    }

    // ─── Back at once ───────────────────────────────────────────────────

    /// **The world as it was before the code ran.** Only right after it, with
    /// nothing else having written since; the journal must be detached. False
    /// when something could not be written down (the world is left as it is).
    pub fn takeBackNow(self: *WorldJournal, world: *World) bool {
        std.debug.assert(world.journal == null);
        if (self.broken) return false;
        self.held.clearRetainingCapacity();
        var index = self.steps.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.steps.items[index]) {
                .touched => |at| {
                    const entry = self.touched.items[at];
                    if (!world.isAlive(entry.who.entity)) continue;
                    self.write(world, entry, entry.before);
                },
                // Each id goes back when its turn comes, so that the next ones
                // the world hands out are those it would have.
                .created => |who| if (self.isMade(who)) world.destroyEntity(who.entity) else world.entities.destroy(who.entity),
                .gone => |at| {
                    world.entities.destroy(self.gone.items[at].who.entity);
                    _ = self.revive(world, &self.gone.items[at]);
                },
                .renamed => |was| {
                    if (!world.isAlive(was.who.entity)) continue;
                    putName(world, was.who.entity, was.name);
                },
                .moved => |was| {
                    if (!world.isAlive(was.who.entity)) continue;
                    putPlace(world, was.who.entity, was.place);
                },
            }
        }
        self.fur.takeBackNow(world);
        return true;
    }

    /// Whether the code made this one and left it alive.
    fn isMade(self: *const WorldJournal, who: EntityRef) bool {
        const born = self.made.get(who.entity) orelse return false;
        return born == who.born;
    }

    fn write(self: *const WorldJournal, world: *World, entry: Touched, span: ?Span) void {
        const store = world.getStore(entry.type_id) orelse return;
        const wanted = span orelse {
            const meta = plainMeta(entry.type_id, store.elem_size, entry.alignment);
            world.removeComponentByMeta(entry.who.entity, &meta);
            return;
        };
        const meta = plainMeta(entry.type_id, wanted.len, entry.alignment);
        world.setComponentByMeta(entry.who.entity, &meta, self.slice(wanted)) catch {};
    }

    fn slice(self: *const WorldJournal, span: Span) []const u8 {
        return self.bytes.items[span.offset..][0..span.len];
    }

    /// Bring back an entity that went, whole: its id, name, components, its
    /// place under its parent, and its children that are roots now. It is the
    /// one it was, not a new one on its id: what others keep for it (its body,
    /// a sound, another action's journal) is still its own.
    fn revive(self: *const WorldJournal, world: *World, was: *const Gone) bool {
        const entity = was.who.entity;
        world.createEntityWithId(entity) catch return false;
        world.entity_table.setBirth(entity, was.who.born);
        if (was.name) |name| world.setName(entity, name.slice()) catch {};
        for (self.lost.items[was.components.offset..][0..was.components.len]) |component| {
            const meta = plainMeta(component.type_id, component.bytes.len, component.alignment);
            world.setComponentByMeta(entity, &meta, self.slice(component.bytes)) catch {};
        }
        putPlace(world, entity, was.place);
        for (self.ids.items[was.children.offset..][0..was.children.len]) |one| {
            const child = one.get(world) orelse continue;
            if (world.getParent(child) == null) world.setParent(child, entity) catch {};
        }
        return true;
    }

    // ─── Back later ─────────────────────────────────────────────────────

    /// **The code is over**: write down what every component it touched holds
    /// now, and forget those that read as before. The journal can be kept from
    /// here on; `changes`, `spawned` and `removed` read it.
    pub fn close(self: *WorldJournal, world: *World) void {
        self.letGo(world);
        if (self.broken) return;
        self.closeOthers(world) catch {
            self.broken = true;
            return;
        };
        var kept: usize = 0;
        for (self.touched.items) |entry| {
            var closed = entry;
            if (self.goneOf(entry.who.entity) != null) continue;
            const store = world.getStore(entry.type_id) orelse continue;
            if (store.getPtr(entry.who.entity)) |data| {
                const now = data[0..store.elem_size];
                if (entry.before) |before| {
                    if (std.mem.eql(u8, self.slice(before), now)) continue;
                }
                closed.after = self.keep(now) catch {
                    self.broken = true;
                    return;
                };
            } else if (entry.before == null) continue;
            self.touched.items[kept] = closed;
            kept += 1;
        }
        self.touched.items.len = kept;
        self.fur.close(world);
        if (self.fur.broken) self.broken = true;
    }

    /// What the code destroyed, on `entity`'s id.
    fn goneOf(self: *const WorldJournal, entity: Entity) ?*Gone {
        for (self.gone.items) |*was| {
            if (was.who.entity == entity) return was;
        }
        return null;
    }

    /// `child` stood at `where` before the code ran: of what went, only that
    /// one takes it back under itself.
    fn hang(self: *WorldJournal, child: EntityRef, where: Place) error{OutOfMemory}!void {
        for (self.gone.items) |*was| {
            const under = if (where.parent) |parent| parent.eql(was.who) else false;
            const all = self.ids.items[was.children.offset..][0..was.children.len];
            const at = for (all, 0..) |one, index| {
                if (one.eql(child)) break index;
            } else all.len;
            if (under == (at < all.len)) continue;
            if (!under) {
                std.mem.copyForwards(EntityRef, all[at .. all.len - 1], all[at + 1 ..]);
                was.children.len -= 1;
                continue;
            }
            // One more than there is room for: the list moves to the end.
            try self.ids.ensureUnusedCapacity(self.allocator, all.len + 1);
            const offset = self.ids.items.len;
            const had = self.ids.items[was.children.offset..][0..was.children.len];
            const index = @min(where.index, had.len);
            self.ids.appendSliceAssumeCapacity(had[0..index]);
            self.ids.appendAssumeCapacity(child);
            self.ids.appendSliceAssumeCapacity(had[index..]);
            was.children = .{ .offset = offset, .len = had.len + 1 };
        }
    }

    /// Names, places, and **what went as it was before the code**, not as the
    /// code had left it by then.
    fn closeOthers(self: *WorldJournal, world: *const World) error{OutOfMemory}!void {
        for (self.touched.items) |entry| {
            const was = self.goneOf(entry.who.entity) orelse continue;
            try self.setLost(was, entry.type_id, entry.alignment, entry.before);
        }
        // From the last to the first, so the first has the last word.
        var index = self.steps.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.steps.items[index]) {
                .renamed => |step| {
                    if (self.goneOf(step.who.entity)) |was| {
                        was.name = step.name;
                        continue;
                    }
                    const one = for (self.renames.items) |*other| {
                        if (other.who.eql(step.who)) break other;
                    } else new: {
                        const now = nameOf(world, step.who.entity);
                        try self.renames.append(self.allocator, .{ .who = step.who, .before = now, .after = now });
                        break :new &self.renames.items[self.renames.items.len - 1];
                    };
                    one.before = step.name;
                },
                .moved => |step| {
                    if (self.goneOf(step.who.entity)) |was| {
                        was.place = step.place;
                        continue;
                    }
                    const one = for (self.moves.items) |*other| {
                        if (other.who.eql(step.who)) break other;
                    } else new: {
                        const now = whereIs(world, step.who.entity);
                        try self.moves.append(self.allocator, .{ .who = step.who, .before = now, .after = now });
                        break :new &self.moves.items[self.moves.items.len - 1];
                    };
                    one.before = step.place;
                },
                .touched, .created, .gone => {},
            }
        }
        if (self.gone.items.len > 0) for (self.moves.items) |*one| try self.hang(one.who, one.before);
        // Moved and back, or asked to go where it could not.
        var moved: usize = 0;
        for (self.moves.items) |one| {
            if (sameParent(one.before, one.after) and one.before.index == one.after.index) continue;
            self.moves.items[moved] = one;
            moved += 1;
        }
        self.moves.items.len = moved;
        if (self.gone.items.len == 0) return;
        for (self.steps.items) |*step| {
            if (step.* != .moved) continue;
            const was = self.goneOf(step.moved.who.entity) orelse continue;
            try self.hang(was.who, was.place);
        }
    }

    /// Among what `was` comes back with, this component is `bytes` (null: it
    /// has none).
    fn setLost(self: *WorldJournal, was: *Gone, type_id: u64, alignment: usize, bytes: ?Span) error{OutOfMemory}!void {
        const all = self.lost.items[was.components.offset..][0..was.components.len];
        const at = for (all, 0..) |*component, index| {
            if (component.type_id == type_id) break index;
        } else all.len;
        if (bytes) |found| {
            if (at < all.len) {
                all[at].bytes = found;
                return;
            }
            // One more than there is room for: the list moves to the end.
            try self.lost.ensureUnusedCapacity(self.allocator, was.components.len + 1);
            const offset = self.lost.items.len;
            self.lost.appendSliceAssumeCapacity(self.lost.items[was.components.offset..][0..was.components.len]);
            self.lost.appendAssumeCapacity(.{ .type_id = type_id, .alignment = alignment, .bytes = found });
            was.components = .{ .offset = offset, .len = was.components.len + 1 };
        } else if (at < all.len) {
            std.mem.copyForwards(Lost, all[at .. all.len - 1], all[at + 1 ..]);
            was.components.len -= 1;
        }
    }

    /// One component the code changed, after `close`.
    pub const Change = struct {
        who: EntityRef,
        type_id: u64,
        /// Null: it had none before.
        before: ?[]const u8,
        /// Null: it has none since.
        after: ?[]const u8,

        /// **The change on top of another value** (`bytes`, the component as
        /// the host has it): a number gains what the code added to it, any
        /// other field the code changed takes what it wrote.
        pub fn forward(self: Change, meta: *const ComponentMeta, bytes: [*]u8) void {
            const before = self.before orelse (meta.default_bytes orelse return);
            const after = self.after orelse return;
            shiftComponent(meta, bytes, before, after, .always);
        }
    };

    /// How many components changed (after `close`).
    pub fn changeCount(self: *const WorldJournal) usize {
        return self.touched.items.len;
    }

    pub fn change(self: *const WorldJournal, index: usize) Change {
        const entry = self.touched.items[index];
        return .{
            .who = entry.who,
            .type_id = entry.type_id,
            .before = if (entry.before) |span| self.slice(span) else null,
            .after = if (entry.after) |span| self.slice(span) else null,
        };
    }

    /// The `ordinal`-th entity the code made that was still there at the end,
    /// in the order it made them, or null past the last. It may be gone since.
    pub fn spawned(self: *const WorldJournal, ordinal: usize) ?EntityRef {
        var index: usize = 0;
        for (self.steps.items) |step| {
            const who = switch (step) {
                .created => |made| made,
                else => continue,
            };
            if (!self.isMade(who)) continue;
            if (index == ordinal) return who;
            index += 1;
        }
        return null;
    }

    /// Entities that were there before and that the code destroyed.
    pub fn removed(self: *const WorldJournal) []const Gone {
        return self.gone.items;
    }

    /// Bring back what the code destroyed: each entity whole under its own id.
    /// The caller has made sure no other entity took the id.
    pub fn reviveRemoved(self: *WorldJournal, world: *World) void {
        var index = self.gone.items.len;
        while (index > 0) {
            index -= 1;
            if (self.revive(world, &self.gone.items[index])) self.fur.revive(world, self.gone.items[index].who);
        }
    }

    /// Bring back one entity the code destroyed, whole, under its own id.
    /// False when somebody else has the id.
    pub fn reviveOne(self: *WorldJournal, world: *World, was: *const Gone) bool {
        if (was.never or world.isAlive(was.who.entity)) return false;
        if (!self.revive(world, was)) return false;
        self.fur.revive(world, was.who);
        return true;
    }

    /// **Take the changes back, other things having happened since** (after
    /// `close`). `skip` says which entities somebody else puts right (the
    /// host's snapshots). Entities the code made are the caller's to remove.
    /// What went since, or was destroyed and made anew, is left alone.
    pub fn takeBackLater(self: *WorldJournal, world: *World, registry: *const ComponentRegistry, skip: ?Skip) void {
        if (self.broken) return;
        for (0..self.touched.items.len) |index| self.takeBackChange(world, registry, index, skip, false);
        for (self.renames.items) |*one| {
            if (one.overtaken) continue;
            const entity = one.who.get(world) orelse continue;
            if (sameName(nameOf(world, entity), one.after)) putName(world, entity, one.before);
        }
        // All of them loose first, or one would be in the way of another.
        for (self.moves.items) |*one| {
            one.goes_back = false;
            if (one.overtaken) continue;
            const entity = one.who.get(world) orelse continue;
            const now = whereIs(world, entity);
            // What the code hung it under may have gone since, and left it.
            const left = now.parent == null and one.after.parent != null and !one.after.parent.?.isAlive(world);
            one.goes_back = left or sameParent(now, one.after);
            if (one.goes_back) world.clearParent(entity);
        }
        for (self.moves.items) |*one| {
            if (!one.goes_back) continue;
            const entity = one.who.get(world) orelse continue;
            // Under one that has yet to come back: a root till then (`revive`).
            const there = if (one.before.parent) |parent| parent.isAlive(world) else true;
            putPlace(world, entity, .{ .parent = if (there) one.before.parent else null, .index = one.before.index });
        }
        self.fur.takeBackLater(world);
    }

    /// **The same for the components of one entity alone**, once: the rest of
    /// what the code did stands. What it took off is as it was, whatever has
    /// been put there since (a snapshot brings a bare one).
    pub fn takeBackOf(self: *WorldJournal, world: *World, registry: *const ComponentRegistry, who: EntityRef, skip: ?Skip) void {
        if (self.broken) return;
        for (self.touched.items, 0..) |*entry, index| {
            if (!entry.who.eql(who)) continue;
            self.takeBackChange(world, registry, index, skip, true);
            entry.overtaken = true;
        }
        self.fur.takeBackOf(world, who);
    }

    fn takeBackChange(self: *const WorldJournal, world: *World, registry: *const ComponentRegistry, index: usize, skip: ?Skip, anew: bool) void {
        if (self.touched.items[index].overtaken) return;
        const one = self.change(index);
        const entity = one.who.get(world) orelse return;
        const meta = registry.getMeta(one.type_id) orelse return;
        if (skip) |ask| {
            if (ask.call(ask.ctx, entity, meta)) return;
        }
        const after = one.after orelse {
            // It took the component away: put it back unless somebody has.
            const before = one.before orelse return;
            if (anew or !world.hasComponentByMeta(entity, meta)) world.setComponentByMeta(entity, meta, before) catch {};
            return;
        };
        // It added the component.
        const before = one.before orelse return world.removeComponentByMeta(entity, meta);
        const bytes = world.getComponentByMetaMut(entity, meta) orelse return;
        shiftComponent(meta, bytes, after, before, .if_unchanged);
    }

    /// **Code that ran before this one's is about to be taken back**
    /// (`earlier`, both closed): what this one found and left is written down
    /// anew, without what the earlier one had put there. A lamp the first
    /// switched on and the second off again goes back to off when both are
    /// refused, not to what the first had made of it. And what this one set
    /// itself is no longer the earlier one's: that is told in `earlier`, so the
    /// journals after this one hear of it too. Call it on every later journal,
    /// oldest first, and then `earlier.takeBackLater`.
    pub fn forgetEarlier(self: *WorldJournal, world: *const World, earlier: *WorldJournal, registry: *const ComponentRegistry) void {
        if (self.broken or earlier.broken) return;
        self.forgetEarlierOf(world, earlier, registry) catch {
            self.broken = true;
        };
        self.fur.forgetEarlier(&earlier.fur);
    }

    fn forgetEarlierOf(self: *WorldJournal, world: *const World, earlier: *WorldJournal, registry: *const ComponentRegistry) error{OutOfMemory}!void {
        for (self.gone.items) |*was| {
            if (earlier.isMade(was.who)) was.never = true;
        }
        for (earlier.touched.items, 0..) |*source, index| {
            if (source.overtaken) continue;
            const first = earlier.change(index);
            const meta = registry.getMeta(first.type_id) orelse continue;
            for (self.touched.items, 0..) |entry, at| {
                if (entry.type_id != first.type_id or !entry.who.eql(first.who)) continue;
                source.overtaken = try self.forgetChange(earlier, index, meta, at);
                break;
            }
            const was = self.goneOf(first.who.entity) orelse continue;
            if (!was.who.eql(first.who)) continue;
            const had: ?Span = for (self.lost.items[was.components.offset..][0..was.components.len]) |*component| {
                if (component.type_id == first.type_id) break component.bytes;
            } else null;
            try self.setLost(was, first.type_id, meta.alignment, try self.without(first, meta, had));
        }
        for (earlier.renames.items) |*first| {
            if (first.overtaken) continue;
            for (self.renames.items) |*one| {
                if (!one.who.eql(first.who)) continue;
                if (sameName(one.before, first.after)) one.before = first.before;
                first.overtaken = true;
            }
            const was = self.goneOf(first.who.entity) orelse continue;
            if (was.who.eql(first.who) and sameName(was.name, first.after)) was.name = first.before;
        }
        for (earlier.moves.items) |*first| {
            if (first.overtaken) continue;
            var where = first.before;
            for (self.moves.items) |*one| {
                if (!one.who.eql(first.who)) continue;
                if (sameParent(one.before, first.after)) one.before = first.before;
                where = one.before;
                first.overtaken = true;
                break;
            } else if (first.before.parent) |parent| {
                // By now that stands under it: it ends a root, and this one
                // puts it right.
                if (isUnder(world, parent, first.who)) try self.moves.append(self.allocator, .{ .who = first.who, .before = first.before, .after = .{ .parent = null, .index = 0 } });
            }
            if (self.goneOf(first.who.entity)) |was| {
                if (was.who.eql(first.who)) {
                    // Gone after what it had been hung under, it had no parent.
                    const left = was.place.parent == null and first.after.parent != null and self.isGone(first.after.parent.?);
                    if (left or sameParent(was.place, first.after)) was.place = first.before;
                    where = was.place;
                }
            }
            try self.hang(first.who, where);
        }
        // What it destroyed comes back where it stood.
        for (earlier.gone.items) |*was| try self.hang(was.who, was.place);
    }

    /// What this one found and left of one component (`touched[at]`), had the
    /// earlier one's `index`-th change never been. True: what is there now is
    /// this one's alone.
    fn forgetChange(self: *WorldJournal, earlier: *WorldJournal, index: usize, meta: *const ComponentMeta, at: usize) error{OutOfMemory}!bool {
        const first = earlier.change(index);
        const entry = self.touched.items[at];
        const before = try self.without(first, meta, entry.before);
        if (entry.before == null or entry.after == null) {
            // It gave it anew, or took it away.
            self.touched.items[at].before = before;
            if (before == null and entry.after == null) _ = self.touched.orderedRemove(at);
            return true;
        }
        if (first.before == null) {
            // It changed what the first had given: there is nothing to change.
            _ = self.touched.orderedRemove(at);
            return false;
        }
        if (earlier.touched.items[index].after) |left| {
            shiftComponent(meta, earlier.bytes.items[left.offset..].ptr, self.slice(entry.before.?), self.slice(entry.after.?), .{ .give_up = first.before.? });
        }
        self.touched.items[at].before = before;
        self.touched.items[at].after = try self.without(first, meta, entry.after);
        return false;
    }

    fn isGone(self: *const WorldJournal, who: EntityRef) bool {
        const was = self.goneOf(who.entity) orelse return false;
        return was.who.eql(who);
    }

    /// A component as `value` has it, had the change `first` never been made.
    fn without(self: *WorldJournal, first: Change, meta: *const ComponentMeta, value: ?Span) error{OutOfMemory}!?Span {
        const before = first.before orelse return null;
        const found = value orelse return if (first.after == null) try self.keep(before) else null;
        const after = first.after orelse return found;
        // Its own copy: others may read the one it had.
        const copy = try self.keepAgain(found);
        shiftComponent(meta, self.bytes.items[copy.offset..].ptr, after, before, .if_unchanged);
        return copy;
    }

    fn keepAgain(self: *WorldJournal, span: Span) error{OutOfMemory}!Span {
        try self.bytes.ensureUnusedCapacity(self.allocator, span.len);
        const copy = Span{ .offset = self.bytes.items.len, .len = span.len };
        self.bytes.appendSliceAssumeCapacity(self.slice(span));
        return copy;
    }

    /// Whose fields `takeBackLater` leaves alone.
    pub const Skip = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, entity: Entity, meta: *const ComponentMeta) bool,
    };
};

fn nameOf(world: *const World, entity: Entity) ?world_mod.Name {
    return if (world.names.get(entity)) |name| name.* else null;
}

fn sameName(left: ?world_mod.Name, right: ?world_mod.Name) bool {
    const one = left orelse return right == null;
    const other = right orelse return false;
    return std.mem.eql(u8, one.slice(), other.slice());
}

fn putName(world: *World, entity: Entity, name: ?world_mod.Name) void {
    if (name) |found| world.setName(entity, found.slice()) catch {} else world.removeName(entity);
}

fn whereIs(world: *const World, entity: Entity) Place {
    return .{ .parent = if (world.getParent(entity)) |parent| .of(world, parent) else null, .index = placeOf(world, entity) };
}

fn isUnder(world: *const World, who: EntityRef, above: EntityRef) bool {
    var current = who.get(world);
    while (current) |entity| : (current = world.getParent(entity)) {
        if (entity == above.entity) return above.isAlive(world);
    }
    return false;
}

fn sameParent(left: Place, right: Place) bool {
    const one = left.parent orelse return right.parent == null;
    return one.eql(right.parent orelse return false);
}

fn placeOf(world: *const World, entity: Entity) usize {
    if (world.getParent(entity)) |parent| {
        const siblings = world.getChildren(parent) orelse return 0;
        return std.mem.indexOfScalar(Entity, siblings, entity) orelse siblings.len;
    }
    return std.mem.indexOfScalar(Entity, world.rootOrder(), entity) orelse 0;
}

/// Under its parent, among its siblings; a root only takes a place when the
/// world keeps an explicit root order.
fn putPlace(world: *World, entity: Entity, where: Place) void {
    if (where.parent) |one| {
        const parent = one.get(world) orelse return;
        world.setParentAt(entity, parent, where.index) catch {};
        return;
    }
    if (world.rootOrder().len > 0) {
        world.setParentAt(entity, null, where.index) catch {};
    } else world.clearParent(entity);
}

/// Just enough of a meta for the World's by-meta calls: the journal knows a
/// component by its type id, size and alignment.
fn plainMeta(type_id: u64, size: usize, alignment: usize) ComponentMeta {
    return .{ .type_id = type_id, .name = "", .category = "", .icon = "", .description = "", .size = size, .alignment = alignment, .fields = &.{} };
}

// ─── A change moved onto another value ──────────────────────────────────

/// When a field that is no number takes the other value.
pub const Force = union(enum) {
    /// Always (the host's value, with the change on top).
    always,
    /// Only while it still is what the change left (taking a change back).
    if_unchanged,
    /// It takes what these bytes have instead, and a number stays as it is: of
    /// an earlier change, only the numbers outlive what a later one set.
    give_up: []const u8,
};

/// **Move `bytes` by the way from `from` to `to`**, field by field as the
/// registry describes the component: a number (or a vector's lane) by the
/// difference, a rotation by the turn between the two, a row table row by row,
/// anything else to `to` (`force`). What no descriptor names (a component's
/// runtime fields) moves in whole words, and beside a described field in the
/// halves and single bytes that are nobody's. A word in which only switches
/// moved (bytes of 0 and 1) moves switch by switch: `Breakable.broken` goes back
/// although the `reported` beside it has been turned on since.
pub fn shiftComponent(meta: *const ComponentMeta, bytes: [*]u8, from: []const u8, to: []const u8, force: Force) void {
    // What nobody describes first: a described field is written after.
    shiftHidden(meta, bytes, from, to, force, 0, meta.size, 4);
    for (meta.fields) |*descriptor| shiftField(descriptor, bytes, from.ptr, to.ptr, force);
    for (meta.rows) |*rows| {
        const from_count = field_access.rowCount(from.ptr, rows);
        const to_count = field_access.rowCount(to.ptr, rows);
        var count = field_access.rowCount(bytes, rows);
        const highest = @max(from_count, to_count);
        // Rows the change adds: there first, at the row's defaults.
        while (force != .give_up and count < to_count and count >= from_count) : (count += 1) {
            field_access.clearRow(bytes, rows, count);
            field_access.setRowCount(bytes, rows, count + 1);
        }
        for (0..highest) |row| {
            if (row >= count) break;
            const target = field_access.rowPtrMut(bytes, rows, row);
            const row_from = if (row < from_count) field_access.rowPtr(from.ptr, rows, row) else rows.default_row.ptr;
            const row_to = if (row < to_count) field_access.rowPtr(to.ptr, rows, row) else rows.default_row.ptr;
            const row_force: Force = switch (force) {
                .give_up => |other| .{ .give_up = if (row < field_access.rowCount(other.ptr, rows)) field_access.rowPtr(other.ptr, rows, row)[0..rows.stride] else rows.default_row },
                .always, .if_unchanged => force,
            };
            for (rows.fields) |*descriptor| shiftField(descriptor, target, row_from, row_to, row_force);
        }
        // Rows the change takes away: only the last ones, and only once they
        // hold nothing any more.
        while (force != .give_up and count > to_count and count <= from_count and count > 0) {
            const last = field_access.rowPtr(bytes, rows, count - 1);
            if (!rowAtDefault(rows, last)) break;
            count -= 1;
            field_access.setRowCount(bytes, rows, count);
        }
    }
}

/// The pieces of `unit` bytes from `start` to `stop` that no descriptor has a
/// byte in; one that has goes in smaller pieces.
fn shiftHidden(meta: *const ComponentMeta, bytes: [*]u8, from: []const u8, to: []const u8, force: Force, start: usize, stop: usize, unit: usize) void {
    var piece = start;
    while (piece < stop) : (piece += unit) {
        const end = @min(piece + unit, stop);
        if (std.mem.eql(u8, from[piece..end], to[piece..end])) continue;
        if (describes(meta, piece, end) or (unit > 1 and onlySwitches(from[piece..end], to[piece..end], bytes[piece..end]))) {
            if (unit > 1) shiftHidden(meta, bytes, from, to, force, piece, end, unit / 2);
            continue;
        }
        if (force == .if_unchanged and !std.mem.eql(u8, bytes[piece..end], from[piece..end])) continue;
        const wanted = if (force == .give_up) force.give_up else to;
        @memcpy(bytes[piece..end], wanted[piece..end]);
    }
}

/// Whether all that differs between `from` and `to` are bytes of 0 and 1, now too.
fn onlySwitches(from: []const u8, to: []const u8, now: []const u8) bool {
    for (from, to, now) |was, is, there| {
        if (was != is and (was > 1 or is > 1 or there > 1)) return false;
    }
    return true;
}

fn rowAtDefault(rows: *const component_meta.RowsDescriptor, row: [*]const u8) bool {
    for (rows.fields) |*descriptor| {
        if (!field_access.atDefault(descriptor, row, rows.default_row.ptr)) return false;
    }
    return true;
}

fn describes(meta: *const ComponentMeta, start: usize, end: usize) bool {
    for (meta.fields) |*descriptor| {
        if (descriptor.offset < end and descriptor.offset + descriptor.size > start) return true;
        if (descriptor.len_offset) |len_offset| {
            if (len_offset >= start and len_offset < end) return true;
        }
    }
    for (meta.rows) |*rows| {
        if (rows.offset < end and rows.offset + rows.stride * rows.capacity > start) return true;
        if (rows.count_offset >= start and rows.count_offset < end) return true;
    }
    return false;
}

fn shiftField(descriptor: *const FieldDescriptor, bytes: [*]u8, from: [*]const u8, to: [*]const u8, force: Force) void {
    if (field_access.atDefault(descriptor, from, to)) return;
    const wanted = if (force == .give_up) force.give_up.ptr else to;
    switch (descriptor.field_type) {
        .float, .int, .vec2, .vec3, .vec4, .color => if (force == .give_up) return,
        .bool, .string, .enum_field, .entity => {},
    }
    switch (descriptor.field_type) {
        .float => {
            const moved = field_access.readFloat(bytes, descriptor) + (field_access.readFloat(to, descriptor) - field_access.readFloat(from, descriptor));
            field_access.writeFloat(bytes, descriptor, if (std.math.isFinite(moved)) moved else field_access.readFloat(to, descriptor));
        },
        .int => {
            const step = field_access.readInt(to, descriptor) -% field_access.readInt(from, descriptor);
            field_access.writeInt(bytes, descriptor, field_access.readInt(bytes, descriptor) +% step) catch {
                field_access.writeInt(bytes, descriptor, field_access.readInt(to, descriptor)) catch {};
            };
        },
        .vec2, .vec3, .vec4, .color => {
            var lanes = field_access.readLanes(bytes, descriptor);
            const start = field_access.readLanes(from, descriptor);
            const end = field_access.readLanes(to, descriptor);
            if (descriptor.quaternion) {
                lanes = turned(lanes, start, end);
            } else for (0..descriptor.field_type.lanes()) |lane| {
                const moved = lanes[lane] + (end[lane] - start[lane]);
                lanes[lane] = if (std.math.isFinite(moved)) moved else end[lane];
            }
            field_access.writeLanes(bytes, descriptor, lanes);
        },
        .bool => {
            if (force == .if_unchanged and field_access.readBool(bytes, descriptor) != field_access.readBool(from, descriptor)) return;
            field_access.writeBool(bytes, descriptor, field_access.readBool(wanted, descriptor));
        },
        .string => {
            if (force == .if_unchanged and !std.mem.eql(u8, field_access.readString(bytes, descriptor), field_access.readString(from, descriptor))) return;
            field_access.writeString(bytes, descriptor, field_access.readString(wanted, descriptor)) catch {};
        },
        .enum_field => {
            if (force == .if_unchanged and field_access.readEnumIndex(bytes, descriptor) != field_access.readEnumIndex(from, descriptor)) return;
            field_access.writeEnumIndex(bytes, descriptor, field_access.readEnumIndex(wanted, descriptor) orelse return) catch {};
        },
        .entity => {
            if (force == .if_unchanged and field_access.readEntity(bytes, descriptor) != field_access.readEntity(from, descriptor)) return;
            field_access.writeEntity(bytes, descriptor, field_access.readEntity(wanted, descriptor));
        },
    }
}

/// `rotation` turned by what turns `from` into `to`.
fn turned(rotation: [4]f32, from: [4]f32, to: [4]f32) [4]f32 {
    const turn = times(to, .{ -from[0], -from[1], -from[2], from[3] });
    var out = times(turn, rotation);
    var squared: f32 = 0;
    for (out) |lane| squared += lane * lane;
    if (!(squared > 1e-12) or !std.math.isFinite(squared)) return to;
    const inverse = 1 / @sqrt(squared);
    for (&out) |*lane| lane.* *= inverse;
    return out;
}

fn times(left: [4]f32, right: [4]f32) [4]f32 {
    return .{
        left[3] * right[0] + left[0] * right[3] + left[1] * right[2] - left[2] * right[1],
        left[3] * right[1] - left[0] * right[2] + left[1] * right[3] + left[2] * right[0],
        left[3] * right[2] + left[0] * right[1] - left[1] * right[0] + left[2] * right[3],
        left[3] * right[3] - left[0] * right[0] - left[1] * right[1] - left[2] * right[2],
    };
}

test {
    _ = @import("world_journal_tests.zig");
}
