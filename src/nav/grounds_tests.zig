//! Meshes over a level: the same on any number of threads, built where they are
//! needed, and built again only where the level changed.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const jobs = @import("../util/jobs.zig");
const grounds_mod = @import("grounds.zig");
const settings_mod = @import("settings.zig");
const sources_mod = @import("sources.zig");

const Grounds = grounds_mod.Grounds;
const Sources = sources_mod.Sources;
const World = sources_mod.World;
const Entity = sources_mod.Entity;

/// The tests' memory, with the most that was taken of it at one time by
/// whatever threads.
const Meter = struct {
    live: std.atomic.Value(usize) = .init(0),
    most: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, length: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(context));
        const memory = testing.allocator.rawAlloc(length, alignment, address) orelse return null;
        _ = self.most.fetchMax(self.live.fetchAdd(length, .monotonic) + length, .monotonic);
        return memory;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Meter = @ptrCast(@alignCast(context));
        testing.allocator.rawFree(memory, alignment, address);
        _ = self.live.fetchSub(memory.len, .monotonic);
    }
};

const Town = struct {
    world: World,
    sources: Sources,
    grounds: Grounds,
    pool: jobs.Pool,
    now: u64 = 0,
    wall: Entity = undefined,

    /// A square with houses, walls at odd angles and stairs up to a roof.
    fn init(threads: u32) !Town {
        const allocator = testing.allocator;
        var self: Town = .{
            .world = .init(allocator),
            .sources = .init(allocator, allocator),
            .grounds = .init(allocator, allocator),
            .pool = try .init(allocator, testing.io, threads),
        };
        _ = try self.add(.{ 0, -0.5, 0 }, .{ 100, 0.5, 100 }, 0);
        for (0..40) |number| {
            const count: f32 = @floatFromInt(number);
            const place = [3]f32{ @mod(count * 7.3, 40), 1.5, @mod(count * 12.7, 40) };
            _ = try self.add(place, .{ 1 + @mod(count, 3), 1.5, 0.3 + @mod(count, 2) }, count * 0.37);
        }
        for (0..10) |step| {
            const count: f32 = @floatFromInt(step);
            _ = try self.add(.{ 20 + count * 0.4, 0.15 + count * 0.15, 45 }, .{ 0.2, 0.15 + count * 0.15, 1 }, 0);
        }
        _ = try self.add(.{ 27, 2.9, 45 }, .{ 3, 0.1, 3 }, 0);
        self.wall = try self.add(.{ 10, 1, 45 }, .{ 0.2, 1, 4 }, 0);
        return self;
    }

    fn deinit(self: *Town) void {
        self.pool.deinit();
        self.grounds.deinit();
        self.sources.deinit();
        self.world.deinit();
    }

    fn add(self: *Town, position: [3]f32, half: [3]f32, angle: f32) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, .{
            .position = math.vec3(position[0], position[1], position[2]),
            .rotation = math.vec4(0, @sin(angle * 0.5), 0, @cos(angle * 0.5)),
        });
        try self.world.setComponent(entity, components.Collider, .{ .size = math.vec3(half[0], half[1], half[2]) });
        try self.world.setComponent(entity, components.RigidBody, .{ .motion = .static });
        return entity;
    }

    fn tick(self: *Town, most: usize) !usize {
        self.now += 1;
        const reader: sources_mod.Reader = .{};
        try self.sources.update(&self.world, &reader);
        try self.grounds.mark(self.sources.changes.items, self.now);
        self.sources.changes.clearRetainingCapacity();
        return self.grounds.build(&self.sources, &self.pool, self.now, most);
    }
};

test "navmesh grounds: one, three and eight threads build the same bytes" {
    var hashes: [3]u64 = undefined;
    for ([_]u32{ 1, 3, 8 }, &hashes) |threads, *hash| {
        var town = try Town.init(threads);
        defer town.deinit();
        const ground = try town.grounds.groundFor(.{}, 0xffff, .{}, 0);
        try town.grounds.wantRound(ground, .{ 24, 0, 28 }, 24, town.now);
        while (town.grounds.isDue(town.now + 1)) _ = try town.tick(grounds_mod.tiles_a_tick);
        try testing.expect(town.grounds.stats().tiles >= 36);
        try testing.expect(town.grounds.stats().polygons > 200);
        hash.* = town.grounds.digest();
    }
    try testing.expectEqual(hashes[0], hashes[1]);
    try testing.expectEqual(hashes[0], hashes[2]);
}

test "navmesh grounds: only what is asked for is built, a few tiles a tick" {
    var town = try Town.init(1);
    defer town.deinit();
    const ground = try town.grounds.groundFor(.{}, 0xffff, .{}, 0);
    try testing.expectEqual(@as(usize, 0), try town.tick(4));
    try town.grounds.wantRound(ground, .{ 4, 0, 4 }, 10, town.now);
    try testing.expectEqual(@as(usize, 4), try town.tick(4));
    // Asking twice is asking once.
    try town.grounds.wantRound(ground, .{ 4, 0, 4 }, 10, town.now);
    var built: usize = 4;
    while (true) {
        const more = try town.tick(4);
        if (more == 0) break;
        built += more;
    }
    try testing.expectEqual(town.grounds.stats().tiles, built);
    try testing.expectEqual(@as(usize, 0), town.grounds.stats().waiting);
}

test "navmesh grounds: a tile that comes out as it was is left in, and so is every way over it" {
    var town = try Town.init(1);
    defer town.deinit();
    const number = try town.grounds.groundFor(.{}, 0xffff, .{}, 0);
    try town.grounds.wantRound(number, .{ 24, 0, 28 }, 24, town.now);
    while (town.grounds.isDue(town.now + 1)) _ = try town.tick(8);
    const mesh = &town.grounds.at(number).mesh;
    const spot = mesh.nearest(.{ 10, 0, 40 }, .{ 1, 1, 1 }).?;
    const revision = mesh.revision;
    const digest = town.grounds.digest();
    const built = town.grounds.built;
    // Something high over the ground, which changes nothing on it.
    const everywhere: sources_mod.Change = .{ .bounds = .{ .min = .{ -100, 50, -100 }, .max = .{ 100, 51, 100 } }, .layer = 0 };
    try town.grounds.mark(&.{everywhere}, town.now);
    for (0..60) |_| _ = try town.tick(8);
    try testing.expect(town.grounds.built - built >= 36);
    try testing.expectEqual(revision, mesh.revision);
    try testing.expect(mesh.polygonOf(spot.ref) != null);
    try testing.expectEqual(digest, town.grounds.digest());
}

test "navmesh grounds: a wall that goes is built again only where it stood" {
    var town = try Town.init(1);
    defer town.deinit();
    const number = try town.grounds.groundFor(.{}, 0xffff, .{}, 0);
    try town.grounds.wantRound(number, .{ 24, 0, 28 }, 24, town.now);
    while (town.grounds.isDue(town.now + 1)) _ = try town.tick(8);
    const mesh = &town.grounds.at(number).mesh;
    const through = [3]f32{ 10, 0, 45 };
    try testing.expectEqual(@as(?@import("mesh.zig").Spot, null), mesh.nearest(through, .{ 0.05, 0.5, 0.05 }));
    const before = town.grounds.built;

    town.world.getComponentMut(town.wall, components.Collider).?.enabled = false;
    // The tick it is seen, and then a moment of quiet before the build.
    try testing.expectEqual(@as(usize, 0), try town.tick(8));
    var ticks: usize = 1;
    while (town.grounds.built == before) : (ticks += 1) _ = try town.tick(8);
    try testing.expectEqual(@as(usize, 7), ticks);
    for (0..20) |_| _ = try town.tick(8);
    // The wall is 0.4 m by 8 m: it touches the border of a few tiles at most.
    try testing.expect(town.grounds.built - before <= 4);
    try testing.expect(mesh.nearest(through, .{ 0.05, 0.5, 0.05 }) != null);
}

test "navmesh grounds: a wall in pieces waits for the last of them, but not for ever" {
    var town = try Town.init(1);
    defer town.deinit();
    const number = try town.grounds.groundFor(.{}, 0xffff, .{}, 0);
    try town.grounds.wantRound(number, .{ 10, 0, 45 }, 1, town.now);
    while (town.grounds.isDue(town.now + 1)) _ = try town.tick(8);
    const before = town.grounds.built;
    var first: ?usize = null;
    for (0..60) |tick| {
        // Something else lands here every third tick.
        if (tick % 3 == 0) _ = try town.add(.{ 9 + @as(f32, @floatFromInt(tick)) * 0.03, 0.2, 44 }, .{ 0.1, 0.2, 0.1 }, 0);
        _ = try town.tick(8);
        if (first == null and town.grounds.built > before) first = tick;
    }
    try testing.expectEqual(@as(?usize, 45), first);
}

test "navmesh grounds: a body of a new size gets a mesh of its own, until there are eight in use" {
    var town = try Town.init(1);
    defer town.deinit();
    const small = try town.grounds.groundFor(.{ .radius = 0.3 }, 0xffff, .{}, 0);
    const same = try town.grounds.groundFor(.{ .radius = 0.302 }, 0xffff, .{}, 0);
    const ghost = try town.grounds.groundFor(.{ .radius = 0.3 }, 0b1, .{}, 0);
    try testing.expectEqual(small, same);
    try testing.expect(small != ghost);
    for (0..6) |number| _ = try town.grounds.groundFor(.{ .radius = 0.5 + @as(f32, @floatFromInt(number)) * 0.1 }, 0xffff, .{}, 0);
    try testing.expectEqual(@as(usize, 8), town.grounds.list.items.len);
    // A ninth walks where a body a little bigger fits.
    const ninth = try town.grounds.groundFor(.{ .radius = 0.66 }, 0xffff, .{}, 0);
    try testing.expectApproxEqAbs(@as(f32, 0.7), town.grounds.at(ninth).size.radius, 1e-5);
    // The ghosts were seen last a tick longer ago than a mesh is kept, all others since.
    const later = 2 * grounds_mod.keep_ticks;
    for (town.grounds.list.items) |ground| ground.used_at = later - grounds_mod.keep_ticks + 1;
    town.grounds.at(ghost).used_at -= 1;
    const own = try town.grounds.groundFor(.{ .radius = 0.66 }, 0xffff, .{}, later);
    try testing.expectEqual(ghost, own);
    try testing.expectApproxEqAbs(@as(f32, 0.66), town.grounds.at(own).size.radius, 1e-5);
    // And no more than that one goes.
    const tenth = try town.grounds.groundFor(.{ .radius = 0.3 }, 0b1, .{}, later);
    try testing.expect(town.grounds.at(tenth).mask != 0b1);
    try testing.expectEqual(@as(usize, 8), town.grounds.list.items.len);
}

/// The ground of `tiles` tiles of a tower, built in one tick on `threads`
/// threads, and the most memory that took at one time.
fn towerOf(tiles: u8, threads: u32) !struct { ground: u64, memory: usize } {
    var meter: Meter = .{};
    var town = try Town.init(threads);
    defer town.deinit();
    town.grounds.deinit();
    town.grounds = .init(testing.allocator, meter.allocator());
    // One tile of it is as much as a tile may be.
    town.grounds.most_pieces = 84_000;
    for (0..13) |floor| _ = try town.add(.{ 0, 6 + @as(f32, @floatFromInt(floor)) * 3, 0 }, .{ 100, 0.1, 100 }, 0);
    const number = try town.grounds.groundFor(.{}, 0xffff, .{}, 0);
    for (0..tiles) |tile| try town.grounds.want(number, -3 - @as(i32, @intCast(tile % 4)), -3 - @as(i32, @intCast(tile / 4)), town.now);
    try testing.expectEqual(@as(usize, tiles), try town.tick(tiles));
    const stats = town.grounds.stats();
    try testing.expect(!town.grounds.warned_overfull and stats.polygons >= 7 * @as(usize, tiles));
    return .{ .ground = town.grounds.digest(), .memory = meter.most.load(.monotonic) };
}

test "navmesh grounds: the tiles in work share the pieces of two, and none has more than one may have" {
    const most = settings_mod.most_pieces;
    for (1..jobs.max_threads + 1) |count| {
        const side_by_side: u32 = @intCast(count);
        const share = Grounds.shareOf(most, side_by_side);
        try testing.expect(share <= most and share * side_by_side <= 2 * most);
        try testing.expect(share == most or (share + 1) * side_by_side > 2 * most);
    }
    try testing.expectEqual(most, Grounds.shareOf(most, 1));
    try testing.expectEqual(most, Grounds.shareOf(most, 2));
    try testing.expectEqual(most / 4, Grounds.shareOf(most, 8));
}

test "navmesh grounds: eight tiles with many floors take little more memory than two, on any number of threads" {
    const one = try towerOf(1, 1);
    var ground: ?u64 = null;
    for ([_]u32{ 1, 2, 3, 8 }) |threads| {
        const eight = try towerOf(8, threads);
        errdefer std.debug.print("{d} threads: {d} KiB, one tile {d} KiB\n", .{ threads, eight.memory >> 10, one.memory >> 10 });
        // Beside the two in work the other six keep a little for the next, and
        // the tiles that are done take less than one of those.
        try testing.expect(eight.memory < 2 * one.memory + 7 * grounds_mod.keep_bytes);
        try testing.expectEqual(ground orelse eight.ground, eight.ground);
        ground = eight.ground;
    }
}
