//! **What a stretch of code did to changed fur, and how to take it back**: for `World.fur_edits` what
//! `ecs/world_journal.zig` is for components, and part of it (docs/NETWORKING.md → "Predicted actions").
//!
//! Before the code first reads, paints, puts on or takes off an entity's changes, they are kept as they are. That is a list
//! of squares and no copy: a square both have is copied when it is painted (`Patch.own`), so an action costs what it
//! painted, and not a coat of 12 MB. When the code is over, what it left is kept the same way.
//!
//! Back **at once** is what was kept. Back **later**, texel by texel: one that still is as the code left it goes back, one
//! that has been painted again stays.
const std = @import("std");
const edits = @import("edits.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const World = @import("../ecs/world.zig").World;
const Allocator = std.mem.Allocator;
const Patch = edits.Patch;
const Tile = edits.Tile;

/// One entity's changes before the code and after it.
const Coat = struct {
    who: EntityRef,
    /// It had a patch before, if only one that changes nothing: a refusal leaves such a one.
    there: bool,
    /// Where it had none: a plain one of the size of what the code put on. Null till then.
    before: ?Patch,
    /// Written by `close`. Null: it has none.
    after: ?Patch = null,
    /// It took them off, and code that ran later began anew: what is there now has nothing to do with it.
    overtaken: bool = false,

    fn deinit(self: *Coat, allocator: Allocator, patches: Allocator) void {
        if (self.before) |*patch| patch.deinit(patches);
        if (self.after) |*patch| patch.deinit(patches);
        allocator.destroy(self);
    }

    fn isSame(self: *const Coat) bool {
        const before = if (self.before) |*patch| patch else return true;
        const after = if (self.after) |*patch| patch else return before.isPlain();
        return before.isLike(after);
    }
};

pub const Journal = struct {
    allocator: Allocator,
    /// Whose the patches are. Set by `attach`.
    patches: Allocator = undefined,
    world: ?*const World = null,
    /// Each in a place of its own: a patch points to its `before` (`Patch.before`).
    coats: std.ArrayList(*Coat) = .empty,
    /// Something could not be kept: nothing is taken back.
    broken: bool = false,

    pub fn deinit(self: *Journal) void {
        for (self.coats.items) |coat| coat.deinit(self.allocator, self.patches);
        self.coats.deinit(self.allocator);
    }

    /// From here to `detach`, what happens to the fur of `world` is written down.
    pub fn attach(self: *Journal, world: *World) void {
        self.world = world;
        self.patches = world.allocator;
        world.fur_edits.journal = self;
    }

    pub fn detach(self: *Journal, world: *World) void {
        world.fur_edits.journal = null;
        self.world = null;
        for (self.coats.items) |coat| if (world.fur_edits.by_entity.getPtr(coat.who.entity)) |patch| {
            patch.before = null;
        };
    }

    // ─── What the store says ────────────────────────────────────────────

    /// The changes of `entity` are about to be read, painted, put on or taken off.
    pub fn note(self: *Journal, store: *const edits.Store, entity: u32) void {
        if (self.broken) return;
        for (self.coats.items) |coat| if (coat.who.entity == entity) return;
        self.keep(store, entity) catch {
            self.broken = true;
        };
    }

    fn keep(self: *Journal, store: *const edits.Store, entity: u32) error{OutOfMemory}!void {
        const now = store.by_entity.getPtr(entity);
        try self.coats.ensureUnusedCapacity(self.allocator, 1);
        const coat = try self.allocator.create(Coat);
        errdefer self.allocator.destroy(coat);
        coat.* = .{ .who = .of(self.world.?, entity), .there = now != null, .before = if (now) |patch| try patch.share(self.patches) else null };
        self.coats.appendAssumeCapacity(coat);
        if (now) |patch| patch.before = &coat.before.?;
    }

    /// `entity` wears `patch` now.
    pub fn follow(self: *Journal, entity: u32, patch: *Patch) void {
        if (self.broken) return;
        const coat = for (self.coats.items) |coat| {
            if (coat.who.entity == entity) break coat;
        } else return;
        if (coat.before == null) coat.before = Patch.init(self.patches, patch.width, patch.height, patch.key) catch {
            self.broken = true;
            return;
        };
        patch.before = if (coat.before.?.fits(patch)) &coat.before.? else null;
    }

    // ─── Back at once ───────────────────────────────────────────────────

    /// **The fur as it was**, right after the code, once the entities it destroyed are back.
    pub fn takeBackNow(self: *Journal, world: *World) void {
        const store = &world.fur_edits;
        for (self.coats.items) |coat| {
            const entity = coat.who.get(world) orelse continue;
            if (!coat.there) {
                store.remove(self.patches, entity);
                continue;
            }
            const before = if (coat.before) |*patch| patch else continue;
            // The file's pixels that `Patch.write` left there.
            for (before.tiles, 0..) |slot, idx| if (slot) |tile| {
                if (tile.authored and tile.revision == 0) before.set(self.patches, idx, null);
            };
            store.putBack(self.patches, entity, before.*) catch continue;
            coat.before = null;
        }
    }

    // ─── Back later ─────────────────────────────────────────────────────

    /// **The code is over**: keep how it left what it changed, and forget what is as before.
    pub fn close(self: *Journal, world: *const World) void {
        var kept: usize = 0;
        for (self.coats.items) |coat| {
            if (!self.broken) self.closeOne(world, coat);
            if (self.broken or coat.isSame()) {
                coat.deinit(self.allocator, self.patches);
                continue;
            }
            self.coats.items[kept] = coat;
            kept += 1;
        }
        self.coats.items.len = kept;
    }

    fn closeOne(self: *Journal, world: *const World, coat: *Coat) void {
        const entity = coat.who.get(world) orelse return;
        const now = world.fur_edits.by_entity.getPtr(entity) orelse return;
        coat.after = now.share(self.patches) catch {
            self.broken = true;
            return;
        };
    }

    /// **Take the changes back, other things having happened since.**
    pub fn takeBackLater(self: *Journal, world: *World) void {
        if (self.broken) return;
        for (self.coats.items) |coat| {
            const entity = coat.who.get(world) orelse continue;
            if (!coat.overtaken) self.takeBack(&world.fur_edits, entity, coat) catch {};
        }
    }

    /// The same for one entity alone, once. What the code took off is on again, whatever is there now.
    pub fn takeBackOf(self: *Journal, world: *World, who: EntityRef) void {
        if (self.broken) return;
        const entity = who.get(world) orelse return;
        for (self.coats.items, 0..) |coat, index| {
            if (!coat.who.eql(who)) continue;
            if (coat.after == null) world.fur_edits.remove(self.patches, entity);
            self.takeBack(&world.fur_edits, entity, coat) catch {};
            coat.deinit(self.allocator, self.patches);
            _ = self.coats.orderedRemove(index);
            return;
        }
    }

    fn takeBack(self: *Journal, store: *edits.Store, entity: u32, coat: *const Coat) error{OutOfMemory}!void {
        const before = if (coat.before) |*patch| patch else return;
        const now = store.by_entity.getPtr(entity);
        const after = if (coat.after) |*patch| patch else {
            // It took them off: on again, unless there are others by now.
            if (now == null or now.?.isPlain()) try self.putOn(store, entity, before);
            return;
        };
        const patch = now orelse return;
        if (!before.fits(after) or !patch.fits(after)) {
            // Of other pictures than before: as a whole, or not at all.
            if (patch.fits(after) and patch.isLike(after)) try self.putOn(store, entity, before);
            return;
        }
        var stamped = false;
        var bare = false;
        for (before.tiles, after.tiles, 0..) |was, left, idx| {
            if (was == left) continue;
            const undone = try undo(self.patches, patch, idx, was, left);
            if (undone == .stays) continue;
            if (!stamped) store.stamp(patch);
            stamped = true;
            if (undone == .back) patch.tiles[idx].?.revision = patch.revision else bare = true;
        }
        if (!bare) return;
        // Nobody kept what the file has there.
        if (patch.isPlain()) store.remove(self.patches, entity) else store.renew(patch);
    }

    fn putOn(self: *Journal, store: *edits.Store, entity: u32, before: *const Patch) error{OutOfMemory}!void {
        if (before.isPlain()) return store.remove(self.patches, entity);
        var patch = try before.share(self.patches);
        errdefer patch.deinit(self.patches);
        _ = try store.put(self.patches, entity, patch);
    }

    /// An entity the code destroyed is back: so is its fur.
    pub fn revive(self: *Journal, world: *World, who: EntityRef) void {
        if (self.broken) return;
        const entity = who.get(world) orelse return;
        for (self.coats.items) |coat| {
            if (coat.who.eql(who) and coat.after == null) self.takeBack(&world.fur_edits, entity, coat) catch {};
        }
    }

    /// **Code that ran before this one's is about to be taken back** (`earlier`, both closed): this one goes back to what was
    /// there before both. What this one took off or gave anew is no longer the earlier one's: that is told in `earlier`,
    /// so call it on every later journal, oldest first.
    pub fn forgetEarlier(self: *Journal, earlier: *Journal) void {
        if (self.broken or earlier.broken) return;
        for (earlier.coats.items) |first| for (self.coats.items) |coat| {
            if (first.overtaken or !coat.who.eql(first.who)) continue;
            self.forget(coat, first) catch {
                self.broken = true;
                return;
            };
        };
    }

    fn forget(self: *Journal, coat: *Coat, first: *Coat) error{OutOfMemory}!void {
        const found = if (coat.before) |*patch| patch else return;
        const was = if (first.before) |*patch| patch else return;
        const left = if (first.after) |*patch| patch else {
            first.overtaken = true;
            // The first took them off, and this one began anew, unless it found others.
            if (!found.isPlain()) return;
            if (was.fits(found)) {
                for (was.tiles, 0..) |slot, idx| if (edits.isChange(slot)) found.set(self.patches, idx, try slot.?.copy(self.patches));
            } else {
                const whole = try was.share(self.patches);
                found.deinit(self.patches);
                found.* = whole;
            }
            coat.there = first.there;
            return;
        };
        if (!was.fits(left) or !found.fits(left)) {
            if (!found.fits(left) or !found.isLike(left)) return;
            const whole = try was.share(self.patches);
            found.deinit(self.patches);
            found.* = whole;
            coat.there = first.there;
            return;
        }
        const own = if (coat.after) |*patch| (if (patch.fits(left)) patch else null) else null;
        for (was.tiles, left.tiles, 0..) |before, after, idx| {
            if (before == after) continue;
            // It took them all off, or gave them anew, or did so with this square.
            const replaced = !coat.there or own == null or edits.isChange(found.tiles[idx]) != edits.isChange(own.?.tiles[idx]);
            _ = try undo(self.patches, found, idx, before, after);
            // What is there now loses it too, and is still what this one left.
            if (own) |patch| _ = try undo(self.patches, patch, idx, before, after);
            if (!replaced) continue;
            if (after) |tile| tile.owners += 1;
            was.set(self.patches, idx, after);
        }
        if (!first.there and found.isPlain()) coat.there = false;
    }
};

/// What became of a square. `bare`: it is as its file, whose pixels nobody has.
const Undone = enum { stays, back, bare };

/// One square of `patch` without what made `was` into `left`.
fn undo(alloc: Allocator, patch: *Patch, idx: usize, was: ?*const Tile, left: ?*const Tile) error{OutOfMemory}!Undone {
    const now = patch.tiles[idx];
    if (edits.sameSquare(now, left)) {
        const back = was orelse {
            if (now == null) return .stays;
            patch.set(alloc, idx, null);
            return .bare;
        };
        patch.set(alloc, idx, try back.copy(alloc));
        return .back;
    }
    // Painted since: only those of its texels that weren't.
    const back = was orelse return .stays;
    if (!edits.isChange(now) or !edits.isChange(left)) return .stays;
    var pixels = now.?.pixels;
    var any = false;
    for (&pixels, back.pixels, left.?.pixels) |*pixel, before, after| {
        const same: u32 = @bitCast(after);
        if (@as(u32, @bitCast(before)) == same or @as(u32, @bitCast(pixel.*)) != same) continue;
        pixel.* = before;
        any = true;
    }
    if (!any) return .stays;
    const tile = try patch.own(alloc, idx);
    tile.pixels = pixels;
    tile.authored = back.authored and std.mem.eql(u8, std.mem.asBytes(&pixels), std.mem.asBytes(&back.pixels));
    return .back;
}

test {
    _ = @import("edit_journal_tests.zig");
}
