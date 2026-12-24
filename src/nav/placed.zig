//! Links that entities put in the level: every `NavLink`, and a way through
//! every `Door` that opens for whoever walks up to it (docs/NAVIGATION.md →
//! "Links").
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const link_mod = @import("link.zig");
const shapes_mod = @import("shapes.zig");
const grounds_mod = @import("grounds.zig");
const settings_mod = @import("settings.zig");
const Lay = @import("lay.zig").Lay;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Link = link_mod.Link;
const Grounds = grounds_mod.Grounds;

/// Ticks a link stands still before the ways are told that it moved: one on a
/// moving platform would have them all looked for again every tick.
const settle_ticks = 12;
/// Metres walked that opening a door is worth.
const door_cost: f32 = 1;
/// A door thicker than this is a wall that moves.
const thickest_door: f32 = 0.6;

const Key = packed struct(u64) {
    entity: Entity,
    door: bool,
    rest: u31 = 0,
};

/// A link as the level has it now, before it is fitted to a body.
const Wanted = struct {
    link: Link,
    /// For a door: which way through it, and half its thickness and width.
    through: [3]f32 = .{ 0, 0, 0 },
    thick: f32 = 0,
    wide: f32 = 0,

    fn hash(self: *const Wanted) u64 {
        var hasher = std.hash.Wyhash.init(5);
        for ([_][3]f32{ self.link.from, self.link.to, self.through }) |point| for (point) |lane| {
            // To the centimetre: what trembles does not move.
            hasher.update(std.mem.asBytes(&@as(i32, @intFromFloat(@round(@min(@max(lane, -1e7), 1e7) * 100)))));
        };
        hasher.update(std.mem.asBytes(&[_]f32{ self.thick, self.wide, self.link.cost }));
        hasher.update(&.{ @backingInt(self.link.kind), @intFromBool(self.link.both) });
        hasher.update(std.mem.asBytes(&self.link.owner));
        return hasher.final();
    }

    /// The link for a body of one size, or null when it does not fit.
    fn fitted(self: *const Wanted, settings: *const settings_mod.Settings) ?Link {
        if (self.link.kind != .door or self.wide == 0) return self.link;
        if (self.wide < settings.size.radius) return null;
        const off = self.thick + settings.size.radius + settings.cell * 1.5;
        var link = self.link;
        for (&link.from, &link.to, self.through) |*from, *to, lane| {
            from.* -= lane * off;
            to.* += lane * off;
        }
        return link;
    }
};

/// What the way through a door has to know of it.
const Leaf = struct {
    /// Where it stands when it is shut, once that is known.
    shut: ?math.Vec,
    /// It opens for whoever walks up to it, or stands open.
    lets_in: bool,

    fn of(world: *const World, entity: Entity) ?Leaf {
        const door = world.getComponent(entity, components.Door) orelse return null;
        return .{
            .shut = if (door.origin_set) door.origin else null,
            // One with a name waits for its switch.
            .lets_in = door.link_len == 0 and opensFor(world, entity, false),
        };
    }
};

const Row = struct {
    wanted: Wanted,
    /// Of what is in the meshes, and of what was seen last and since when.
    placed: u64 = 0,
    seen: u64 = 0,
    since: u64 = 0,
    seen_at: u64 = 0,
    /// Its number in each mesh, and which mesh that was.
    numbers: [grounds_mod.max_grounds]?u16 = @splat(null),
    serials: [grounds_mod.max_grounds]u32 = @splat(0),
};

pub const Placing = struct {
    allocator: Allocator,
    rows: std.AutoArrayHashMapUnmanaged(Key, Row) = .empty,
    /// Doors the host of a match moves. A client has no `Door` on them, and its
    /// own player still has to know that they are not walls. The host hands out
    /// their ids: one that was out of sight for a while is the same door again.
    far: std.AutoArrayHashMapUnmanaged(Entity, Leaf) = .empty,
    /// The last update ran out of memory: some links are not in the meshes yet.
    behind: bool = false,

    pub fn init(allocator: Allocator) Placing {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Placing) void {
        self.rows.deinit(self.allocator);
        self.far.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget the links; the meshes they were in are gone.
    pub fn reset(self: *Placing) void {
        self.rows.clearRetainingCapacity();
        self.behind = false;
    }

    /// Remember every door as it is now: a client of a match is about to give
    /// up what the host drives.
    pub fn remember(self: *Placing, world: *const World) Allocator.Error!void {
        self.far.clearRetainingCapacity();
        for (world.entitiesWith(components.Door)) |entity| try self.rememberOne(world, entity);
    }

    /// The same for one that came later, a door or not: the id it has may have
    /// been a door's.
    pub fn rememberOne(self: *Placing, world: *const World, entity: Entity) Allocator.Error!void {
        var leaf = Leaf.of(world, entity) orelse {
            _ = self.far.swapRemove(entity);
            return;
        };
        if (leaf.shut == null) leaf.shut = hierarchy.localTransform(world, entity).position;
        try self.far.put(self.allocator, entity, leaf);
    }

    /// Whether the host of the match moves this door.
    pub fn isFar(self: *const Placing, entity: Entity) bool {
        return self.far.contains(entity);
    }

    /// Bring the meshes' links up to date with the level.
    pub fn update(self: *Placing, world: *const World, lay: *const Lay, grounds: *Grounds, now: u64) Allocator.Error!void {
        const links = world.entitiesWith(components.NavLink);
        const doors = world.entitiesWith(components.Door);
        if (links.len == 0 and doors.len == 0 and self.rows.count() == 0 and self.far.count() == 0) return;
        self.behind = true;
        for (links) |entity| {
            const wanted = linkOf(world, entity, lay) orelse continue;
            try self.note(.{ .entity = entity, .door = false }, &wanted, now);
        }
        for (doors) |entity| {
            const leaf = Leaf.of(world, entity) orelse continue;
            const wanted = doorOf(world, entity, &leaf, lay) orelse continue;
            try self.note(.{ .entity = entity, .door = true }, &wanted, now);
        }
        for (self.far.keys(), self.far.values()) |entity, *leaf| {
            if (!world.isAlive(entity) or world.getComponent(entity, components.Door) != null) continue;
            const wanted = doorOf(world, entity, leaf, lay) orelse continue;
            try self.note(.{ .entity = entity, .door = true }, &wanted, now);
        }
        var at: usize = 0;
        while (at < self.rows.count()) {
            const row = &self.rows.values()[at];
            if (row.seen_at != now) {
                takeOut(row, grounds);
                self.rows.swapRemoveAt(at);
                continue;
            }
            at += 1;
            if (row.placed != row.seen and (row.placed == 0 or now - row.since >= settle_ticks)) {
                takeOut(row, grounds);
                row.placed = row.seen;
            }
            if (row.placed != row.seen) continue;
            for (grounds.list.items, 0..) |ground, number| {
                if (row.numbers[number] != null and row.serials[number] == ground.serial) continue;
                row.numbers[number] = null;
                const link = row.wanted.fitted(&ground.mesh.settings) orelse continue;
                row.numbers[number] = try ground.mesh.placeLink(link);
                row.serials[number] = ground.serial;
            }
        }
        // No tile may be built this tick, and the ways through them change now.
        for (grounds.list.items) |ground| try ground.mesh.settle();
        self.behind = false;
    }

    fn note(self: *Placing, key: Key, wanted: *const Wanted, now: u64) Allocator.Error!void {
        const found = try self.rows.getOrPut(self.allocator, key);
        const row = found.value_ptr;
        if (!found.found_existing) row.* = .{ .wanted = wanted.* };
        const hash = wanted.hash() | 1;
        row.wanted = wanted.*;
        row.seen_at = now;
        if (row.seen == hash) return;
        row.seen = hash;
        row.since = now;
    }

    fn takeOut(row: *Row, grounds: *Grounds) void {
        for (grounds.list.items, 0..) |ground, at| {
            if (row.numbers[at]) |index| if (row.serials[at] == ground.serial) ground.mesh.unplaceLink(index);
            row.numbers[at] = null;
        }
    }
};

/// The link of a `NavLink`, in the level.
fn linkOf(world: *const World, entity: Entity, lay: *const Lay) ?Wanted {
    const own = world.getComponent(entity, components.NavLink) orelse return null;
    if (!own.enabled) return null;
    const pose = hierarchy.worldTransform(world, entity);
    const place = shapes_mod.Placement.of(
        .{ pose.position[0], pose.position[1], pose.position[2] },
        .{ pose.rotation[0], pose.rotation[1], pose.rotation[2], pose.rotation[3] },
        .{ 1, 1, 1 },
    );
    const from = lay.on(place.apply(.{ own.start[0], own.start[1], own.start[2] }));
    const to = lay.on(place.apply(.{ own.end[0], own.end[1], own.end[2] }));
    if (!isPlace(from) or !isPlace(to)) return null;
    const door = own.kind == .door;
    const owner = if (door and own.door != world_mod.null_entity) own.door else entity;
    if (door and !opensFor(world, owner, true)) return null;
    return .{ .link = .{
        .from = from,
        .to = to,
        .kind = own.kind,
        .both = own.both_ways,
        .cost = @max(own.cost, 0),
        .owner = owner,
    } };
}

/// The way through a door that is a box standing upright: across the thinner
/// of its two sides, where it stands when it is shut.
fn doorOf(world: *const World, entity: Entity, leaf: *const Leaf, lay: *const Lay) ?Wanted {
    const collider = world.getComponent(entity, components.Collider) orelse return null;
    if (collider.shape != .box or !leaf.lets_in) return null;
    var pose = hierarchy.worldTransform(world, entity);
    if (leaf.shut) |place| {
        var shut = hierarchy.localTransform(world, entity);
        shut.position = place;
        pose = hierarchy.decompose(math.mul(shut.toMat4(), hierarchy.parentMatrix(world, world.getParent(entity))));
    }
    const axes = shapes_mod.rotationAxes(.{ pose.rotation[0], pose.rotation[1], pose.rotation[2], pose.rotation[3] });
    if (axes[1][1] < 0.9) return null;
    const scale: [3]f32 = if (collider.scaled) .{ @abs(pose.scale[0]), @abs(pose.scale[1]), @abs(pose.scale[2]) } else .{ 1, 1, 1 };
    var half = [3]f32{ collider.size[0] * scale[0], collider.size[1] * scale[1], collider.size[2] * scale[2] };
    // In a side view nobody goes round it, however deep it is made.
    if (lay.flat) half[2] = 100;
    const thin: usize = if (half[0] < half[2]) 0 else 2;
    const wide = half[2 - thin];
    if (half[thin] * 2 > thickest_door or wide <= half[thin]) return null;
    var under = [3]f32{ pose.position[0], pose.position[1], pose.position[2] };
    const offset = [3]f32{ collider.offset[0], collider.offset[1] - half[1], collider.offset[2] };
    for (axes, offset) |axis, off| for (&under, axis) |*lane, part| {
        lane.* += part * off;
    };
    const foot = lay.on(under);
    if (!isPlace(foot)) return null;
    return .{
        .link = .{ .from = foot, .to = foot, .kind = .door, .both = true, .cost = door_cost, .owner = entity },
        .through = axes[thin],
        .thick = half[thin],
        .wide = wide,
    };
}

/// True when a door is there and lets somebody through. A door that is switched
/// off stays as it is.
fn opensFor(world: *const World, entity: Entity, placed: bool) bool {
    const door = world.getComponent(entity, components.Door) orelse return placed;
    return door.enabled or door.open;
}

fn isPlace(point: [3]f32) bool {
    for (point) |lane| if (!(@abs(lane) <= settings_mod.max_coordinate)) return false;
    return true;
}

test {
    _ = @import("placed_tests.zig");
}
