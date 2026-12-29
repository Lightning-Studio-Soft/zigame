//! `World.write_revision` and `World.idLimit()`.
//!
//! The revision is only worth having if NOTHING that changes the world can
//! forget to move it, so the rule is a table over the World's whole public
//! API: every method that takes `*World` is either a mutating case below —
//! run on a fresh world and asserted to bump — or named as exempt; every
//! method that takes `*const World` is a read case asserted NOT to bump. A
//! comptime walk over `World`'s declarations fails the build of this file
//! the moment a method is added to neither list, which is how "a new
//! mutating call cannot be forgotten" is enforced rather than hoped for.
//! The same table holds the finer record to the rule: whoever moves the
//! revision also names what it wrote (`changesSince`, `entityChangesSince`;
//! `world_changes_tests.zig` has the detail).
const std = @import("std");
const world_mod = @import("world.zig");
const component_meta = @import("component_meta.zig");
const world_journal = @import("world_journal.zig");
const world_snapshot = @import("world_snapshot.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const allocator = std.testing.allocator;

const Speed = struct { value: f32 = 2.5, boost: bool = false };
const speed_specs = [_]component_meta.FieldDescriptor{
    .{ .name = "value", .field_type = .float },
    .{ .name = "boost", .field_type = .bool },
};
const speed_meta = component_meta.describe(Speed, .{ .name = "Speed" }, &speed_specs);
const Health = struct { current: i32 = 10 };

/// A small world with something of everything: a parent with two children,
/// a loose root, a named entity, a typed and a by-meta component.
const Fixture = struct {
    world: World,
    parent: Entity,
    first: Entity,
    second: Entity,
    loose: Entity,

    fn init() !Fixture {
        var world = World.init(allocator);
        errdefer world.deinit();
        const parent = try world.createNamedEntity("Parent");
        const first = try world.createNamedEntity("First");
        const second = try world.createEntity();
        const loose = try world.createEntity();
        try world.setParent(first, parent);
        try world.setParent(second, parent);
        try world.setComponent(first, Health, .{});
        _ = try world.ensureComponentByMeta(loose, &speed_meta);
        return .{ .world = world, .parent = parent, .first = first, .second = second, .loose = loose };
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
    }
};

const Case = struct {
    name: []const u8,
    run: *const fn (fixture: *Fixture) anyerror!void,
};

/// Every `*World` method, doing something it really does.
const mutating_cases = [_]Case{
    .{ .name = "clear", .run = struct {
        fn run(fixture: *Fixture) !void {
            fixture.world.clear();
        }
    }.run },
    .{ .name = "createEntity", .run = struct {
        fn run(fixture: *Fixture) !void {
            _ = try fixture.world.createEntity();
        }
    }.run },
    .{ .name = "createNamedEntity", .run = struct {
        fn run(fixture: *Fixture) !void {
            _ = try fixture.world.createNamedEntity("Late");
        }
    }.run },
    .{ .name = "createEntityWithId", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.createEntityWithId(40);
        }
    }.run },
    .{ .name = "destroyEntity", .run = struct {
        fn run(fixture: *Fixture) !void {
            fixture.world.destroyEntity(fixture.loose);
        }
    }.run },
    .{ .name = "setName", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.setName(fixture.loose, "Renamed");
        }
    }.run },
    .{ .name = "removeName", .run = struct {
        fn run(fixture: *Fixture) !void {
            fixture.world.removeName(fixture.first);
        }
    }.run },
    .{ .name = "setParent", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.setParent(fixture.loose, fixture.parent);
        }
    }.run },
    .{ .name = "setParentAt", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.setParentAt(fixture.second, fixture.parent, 0);
        }
    }.run },
    .{ .name = "clearParent", .run = struct {
        fn run(fixture: *Fixture) !void {
            fixture.world.clearParent(fixture.first);
        }
    }.run },
    .{ .name = "setChildOrder", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.setChildOrder(fixture.parent, &.{ fixture.second, fixture.first });
        }
    }.run },
    .{ .name = "setRootOrder", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.setRootOrder(&.{ fixture.loose, fixture.parent });
        }
    }.run },
    .{
        .name = "ensureStore",
        .run = struct {
            // A caller holds a mutable store after this (the particle pools
            // build in place through it), so it counts as a write.
            fn run(fixture: *Fixture) !void {
                _ = try fixture.world.ensureStore(component_meta.typeId(Health), @sizeOf(Health), @alignOf(Health));
            }
        }.run,
    },
    .{ .name = "setComponent", .run = struct {
        fn run(fixture: *Fixture) !void {
            try fixture.world.setComponent(fixture.second, Health, .{ .current = 3 });
        }
    }.run },
    .{
        .name = "getComponentMut",
        .run = struct {
            // A mutable pointer is write access: whoever asked for one is about
            // to write through it.
            fn run(fixture: *Fixture) !void {
                fixture.world.getComponentMut(fixture.first, Health).?.current = 4;
            }
        }.run,
    },
    .{ .name = "removeComponent", .run = struct {
        fn run(fixture: *Fixture) !void {
            fixture.world.removeComponent(fixture.first, Health);
        }
    }.run },
    .{ .name = "ensureComponentByMeta", .run = struct {
        fn run(fixture: *Fixture) !void {
            _ = try fixture.world.ensureComponentByMeta(fixture.second, &speed_meta);
        }
    }.run },
    .{ .name = "setComponentByMeta", .run = struct {
        fn run(fixture: *Fixture) !void {
            const value = Speed{ .value = 9 };
            try fixture.world.setComponentByMeta(fixture.loose, &speed_meta, std.mem.asBytes(&value));
        }
    }.run },
    .{ .name = "getComponentByMetaMut", .run = struct {
        fn run(fixture: *Fixture) !void {
            _ = fixture.world.getComponentByMetaMut(fixture.loose, &speed_meta).?;
        }
    }.run },
    .{ .name = "getInStoreMut", .run = struct {
        fn run(fixture: *Fixture) !void {
            const store = fixture.world.getStore(speed_meta.type_id).?;
            _ = fixture.world.getInStoreMut(store, fixture.loose).?;
        }
    }.run },
    .{ .name = "removeComponentByMeta", .run = struct {
        fn run(fixture: *Fixture) !void {
            fixture.world.removeComponentByMeta(fixture.loose, &speed_meta);
        }
    }.run },
};

/// `*World` methods that are not writes to a live world.
const exempt = [_][]const u8{
    // The world is gone afterwards; there is no one left to compare with.
    "deinit",
    // It writes no component and no entity, only the flags of `project/behaviour.zig`, which
    // `ops/procgen_ops.zig` `tellSky` sets without a bump too: whoever keeps something that hangs
    // on one keeps the flag beside it (`gpu/world_kept.zig` `From`).
    "behaveLike",
};

/// Every `*const World` method, asked something.
const read_cases = [_]Case{
    .{ .name = "isAlive", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.isAlive(fixture.first));
        }
    }.run },
    .{ .name = "bornAfter", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(!fixture.world.bornAfter(fixture.first, fixture.world.write_revision));
        }
    }.run },
    .{ .name = "changesSince", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.changesSince(Health, fixture.world.write_revision) == .none);
        }
    }.run },
    .{ .name = "changesOfTypeSince", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.changesOfTypeSince(speed_meta.type_id, fixture.world.write_revision) == .none);
        }
    }.run },
    .{ .name = "entityChangesSince", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.entityChangesSince(fixture.world.write_revision) == .none);
        }
    }.run },
    .{ .name = "entityCount", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(usize, 4), fixture.world.entityCount());
        }
    }.run },
    .{ .name = "idLimit", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(usize, 4), fixture.world.idLimit());
        }
    }.run },
    .{ .name = "entityIterator", .run = struct {
        fn run(fixture: *Fixture) !void {
            var iterator = fixture.world.entityIterator();
            var seen: usize = 0;
            while (iterator.next()) |_| seen += 1;
            try std.testing.expectEqual(@as(usize, 4), seen);
        }
    }.run },
    .{ .name = "getName", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqualStrings("First", fixture.world.getName(fixture.first).?);
        }
    }.run },
    .{ .name = "rootOrder", .run = struct {
        fn run(fixture: *Fixture) !void {
            _ = fixture.world.rootOrder();
        }
    }.run },
    .{ .name = "rootsAscending", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.rootsAscending());
        }
    }.run },
    .{ .name = "appendRoots", .run = struct {
        fn run(fixture: *Fixture) !void {
            var roots: std.ArrayList(Entity) = .empty;
            defer roots.deinit(allocator);
            try fixture.world.appendRoots(allocator, &roots);
            try std.testing.expectEqual(@as(usize, 2), roots.items.len);
        }
    }.run },
    .{ .name = "siblingIndex", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(?usize, 1), fixture.world.siblingIndex(fixture.second));
        }
    }.run },
    .{ .name = "getParent", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(?Entity, fixture.parent), fixture.world.getParent(fixture.first));
        }
    }.run },
    .{ .name = "getChildren", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(usize, 2), fixture.world.getChildren(fixture.parent).?.len);
        }
    }.run },
    .{ .name = "getStore", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.getStore(component_meta.typeId(Health)) != null);
        }
    }.run },
    .{ .name = "allStores", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(usize, 2), fixture.world.allStores().len);
        }
    }.run },
    .{ .name = "storageBytes", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.storageBytes() > 0);
        }
    }.run },
    .{ .name = "getComponent", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(i32, 10), fixture.world.getComponent(fixture.first, Health).?.current);
        }
    }.run },
    .{ .name = "hasComponent", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.hasComponent(fixture.first, Health));
        }
    }.run },
    .{ .name = "componentsWith", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(usize, 1), fixture.world.componentsWith(Health).len);
        }
    }.run },
    .{ .name = "entitiesWith", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expectEqual(@as(usize, 1), fixture.world.entitiesWith(Health).len);
        }
    }.run },
    .{ .name = "getComponentByMeta", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.getComponentByMeta(fixture.loose, &speed_meta) != null);
        }
    }.run },
    .{ .name = "hasComponentByMeta", .run = struct {
        fn run(fixture: *Fixture) !void {
            try std.testing.expect(fixture.world.hasComponentByMeta(fixture.loose, &speed_meta));
        }
    }.run },
    .{ .name = "componentsOf", .run = struct {
        fn run(fixture: *Fixture) !void {
            var iterator = fixture.world.componentsOf(fixture.first);
            try std.testing.expectEqual(@as(?u64, component_meta.typeId(Health)), iterator.next());
        }
    }.run },
};

fn listed(comptime name: []const u8, comptime cases: []const Case) bool {
    for (cases) |case| {
        if (std.mem.eql(u8, case.name, name)) return true;
    }
    return false;
}

fn listedName(comptime name: []const u8, comptime names: []const []const u8) bool {
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

/// The self parameter's type of a `World` method, or null for a declaration
/// that is not a method (a type, a constant, `init`).
fn selfType(comptime name: []const u8) ?type {
    const value = @field(World, name);
    const info = @typeInfo(@TypeOf(value));
    if (info != .@"fn") return null;
    const params = info.@"fn".param_types;
    if (params.len == 0) return null;
    return params[0];
}

test "every World method is either a write that bumps the revision or a read that does not" {
    comptime {
        @setEvalBranchQuota(20_000);
        // `decl_names` on this master (`decls` is gone; zig-toolchain skill).
        for (@typeInfo(World).@"struct".decl_names) |decl_name| {
            const self_type = selfType(decl_name) orelse continue;
            if (self_type == *World) {
                if (!listed(decl_name, &mutating_cases) and !listedName(decl_name, &exempt)) {
                    @compileError("World." ++ decl_name ++ " takes *World: add it to mutating_cases (it must bump write_revision) or to exempt");
                }
            } else if (self_type == *const World) {
                if (!listed(decl_name, &read_cases)) {
                    @compileError("World." ++ decl_name ++ " takes *const World: add it to read_cases (it must not bump write_revision)");
                }
            }
        }
        // And no case names a method that is gone.
        for (mutating_cases ++ read_cases) |case| {
            if (!@hasDecl(World, case.name)) @compileError("no World." ++ case.name ++ " any more: drop its case");
        }
    }
}

test "every mutating call bumps write_revision" {
    for (mutating_cases) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const before = fixture.world.write_revision;
        case.run(&fixture) catch |err| {
            std.debug.print("World.{s} failed in its revision case: {s}\n", .{ case.name, @errorName(err) });
            return err;
        };
        if (fixture.world.write_revision == before) {
            std.debug.print("World.{s} changed the world and did not bump write_revision\n", .{case.name});
            return error.RevisionNotBumped;
        }
    }
}

/// Writes a journal does not take back: the whole world replaced, the scene
/// loader's order of the roots, and a hidden store handed out to build in.
const not_journaled = [_][]const u8{ "clear", "setRootOrder", "ensureStore" };

test "every mutating call is taken back by a journal" {
    cases: for (mutating_cases) |case| {
        for (not_journaled) |name| {
            if (std.mem.eql(u8, name, case.name)) continue :cases;
        }
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var before = try world_snapshot.WorldSnapshot.capture(allocator, &fixture.world);
        defer before.deinit(allocator);
        var journal = world_journal.WorldJournal.init(allocator);
        defer journal.deinit();
        fixture.world.journal = &journal;
        try case.run(&fixture);
        fixture.world.journal = null;
        if (journal.isEmpty()) {
            std.debug.print("World.{s} wrote the world and no journal heard of it\n", .{case.name});
            return error.NotJournaled;
        }
        try std.testing.expect(journal.takeBackNow(&fixture.world));
        var after = try world_snapshot.WorldSnapshot.capture(allocator, &fixture.world);
        defer after.deinit(allocator);
        expectSameWorld(&before, &after, &fixture.world) catch |err| {
            std.debug.print("World.{s} was not taken back whole\n", .{case.name});
            return err;
        };
    }
}

test "what a journal takes back is named to whoever looked in between" {
    var seen: usize = 0;
    cases: for (mutating_cases) |case| {
        for (not_journaled) |name| {
            if (std.mem.eql(u8, name, case.name)) continue :cases;
        }
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var journal = world_journal.WorldJournal.init(allocator);
        defer journal.deinit();
        fixture.world.journal = &journal;
        try case.run(&fixture);
        fixture.world.journal = null;
        // A frame is drawn of what the code made of the world.
        const looked = fixture.world.write_revision;
        var played = try world_snapshot.WorldSnapshot.capture(allocator, &fixture.world);
        defer played.deinit(allocator);
        var drawn = World.init(allocator);
        defer drawn.deinit();
        try played.restore(&drawn);
        try std.testing.expect(journal.takeBackNow(&fixture.world));
        const differs = differsAndNamed(&drawn, &fixture.world, looked) catch |err| {
            std.debug.print("World.{s} was taken back and nobody was told of it\n", .{case.name});
            return err;
        };
        seen += @intFromBool(differs);
    }
    // A few only move a sibling or hand out a pointer. The others show.
    try std.testing.expect(seen > mutating_cases.len / 2);
}

/// Whether `now` differs from `drawn`, in an entity or in one of its rows. All
/// that does must be named as written after `looked`.
fn differsAndNamed(drawn: *const World, now: *const World, looked: u64) error{ChangeNotNamed}!bool {
    var differs = false;
    for (0..@max(drawn.idLimit(), now.idLimit())) |id| {
        const entity: Entity = @intCast(id);
        const stands = drawn.isAlive(entity) == now.isAlive(entity) and
            drawn.getParent(entity) == now.getParent(entity) and
            std.mem.eql(u8, drawn.getName(entity) orelse "", now.getName(entity) orelse "");
        if (!stands) {
            differs = true;
            if (!isNamed(now.entityChangesSince(looked), entity)) return error.ChangeNotNamed;
        }
        for (now.allStores()) |store| {
            const before = rowOf(drawn.getStore(store.type_id), entity);
            const after = rowOf(store, entity);
            if (before == null and after == null) continue;
            if (before != null and after != null and std.mem.eql(u8, before.?, after.?)) continue;
            differs = true;
            if (!isNamed(now.changesOfTypeSince(store.type_id, looked), entity)) return error.ChangeNotNamed;
        }
    }
    return differs;
}

fn rowOf(store: ?*world_mod.ErasedStore, entity: Entity) ?[]const u8 {
    const found = store orelse return null;
    const bytes = found.getPtr(entity) orelse return null;
    return bytes[0..found.elem_size];
}

fn isNamed(changes: world_mod.Changes, entity: Entity) bool {
    var asked = changes;
    switch (asked) {
        .none => return false,
        .all => return true,
        .some => |*some| while (some.next()) |one| {
            if (one == entity) return true;
        },
    }
    return false;
}

/// The two captures hold the same entities, names, family and components
/// (stores in any order inside, a new store left empty).
fn expectSameWorld(before: *const world_snapshot.WorldSnapshot, after: *const world_snapshot.WorldSnapshot, world: *World) !void {
    var one = try reading(before, world);
    defer one.deinit(allocator);
    var two = try reading(after, world);
    defer two.deinit(allocator);
    try std.testing.expectEqualStrings(one.items, two.items);
}

/// The world a capture holds, in words.
fn reading(capture: *const world_snapshot.WorldSnapshot, world: *World) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try capture.restore(world);
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        try out.print(allocator, "{d} \"{s}\" under {?d} at {?d}:", .{ entity, world.getName(entity) orelse "", world.getParent(entity), world.siblingIndex(entity) });
        var types = world.componentsOf(entity);
        while (types.next()) |type_id| {
            const store = world.getStore(type_id).?;
            try out.print(allocator, " {x}={x}", .{ type_id, store.getPtr(entity).?[0..store.elem_size] });
        }
        try out.append(allocator, '\n');
    }
    return out;
}

test "every mutating call names what it wrote" {
    for (mutating_cases) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const before = fixture.world.write_revision;
        try case.run(&fixture);
        var named = fixture.world.entityChangesSince(before) != .none;
        for (fixture.world.allStores()) |store| {
            if (fixture.world.changesOfTypeSince(store.type_id, before) != .none) named = true;
        }
        if (!named) {
            std.debug.print("World.{s} changed the world and named nothing\n", .{case.name});
            return error.ChangeNotNamed;
        }
    }
}

test "no read bumps write_revision" {
    for (read_cases) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const before = fixture.world.write_revision;
        case.run(&fixture) catch |err| {
            std.debug.print("World.{s} failed in its read case: {s}\n", .{ case.name, @errorName(err) });
            return err;
        };
        if (fixture.world.write_revision != before) {
            std.debug.print("World.{s} is a read and moved write_revision\n", .{case.name});
            return error.ReadBumpedRevision;
        }
    }
}

test "a call that changes nothing leaves the revision alone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const before = world.write_revision;
    // Each of these is a no-op on this fixture: dead entity, no parent, no
    // component, no such store.
    world.destroyEntity(99);
    world.clearParent(fixture.loose);
    world.removeComponent(fixture.second, Health);
    world.removeComponentByMeta(fixture.first, &speed_meta);
    try std.testing.expect(world.getComponentMut(fixture.second, Health) == null);
    try std.testing.expect(world.getComponentByMetaMut(fixture.first, &speed_meta) == null);
    world.removeName(fixture.second);
    try std.testing.expectEqual(before, world.write_revision);
    try std.testing.expect(world.entityChangesSince(before) == .none);
    try std.testing.expect(world.changesSince(Health, before) == .none);
}

test "two worlds never share a revision, so a cache keyed on one cannot mistake the other" {
    // A consumer caching derived work (the world-matrix pass) keys it on the
    // revision alone. Two worlds at the same address in turn — a stack World
    // in a test, a Session reopened — must not collide however many writes
    // each has seen.
    var first = World.init(allocator);
    const first_start = first.write_revision;
    _ = try first.createEntity();
    const first_after = first.write_revision;
    first.deinit();

    var second = World.init(allocator);
    defer second.deinit();
    try std.testing.expect(second.write_revision != first_start);
    try std.testing.expect(second.write_revision != first_after);
    _ = try second.createEntity();
    try std.testing.expect(second.write_revision != first_after);
}

test "bornAfter tells a reborn id, handed out again since a revision, from the entity that had it then" {
    var world = World.init(allocator);
    defer world.deinit();
    const kept = try world.createEntity();
    const doomed = try world.createEntity();
    const synced = world.write_revision;
    try std.testing.expect(!world.bornAfter(kept, synced));
    try std.testing.expect(!world.bornAfter(doomed, synced));

    // The free list hands the destroyed id straight back: a new entity.
    world.destroyEntity(doomed);
    const reborn = try world.createEntity();
    try std.testing.expectEqual(doomed, reborn);
    try std.testing.expect(world.bornAfter(reborn, synced));
    try std.testing.expect(!world.bornAfter(kept, synced));
    try std.testing.expect(!world.bornAfter(reborn, world.write_revision));

    // A loader's explicit id is born when it is made, and an id never made never is.
    try world.createEntityWithId(40);
    try std.testing.expect(world.bornAfter(40, synced));
    try std.testing.expect(!world.bornAfter(41, synced));
}

test "idLimit is one past the highest alive id, without a scan" {
    var world = World.init(allocator);
    defer world.deinit();
    try std.testing.expectEqual(@as(usize, 0), world.idLimit());

    var entities: [8]Entity = undefined;
    for (&entities) |*entity| entity.* = try world.createEntity();
    try std.testing.expectEqual(@as(usize, 8), world.idLimit());

    // A hole in the middle keeps the bound; losing the top shrinks it to the
    // next alive id down, past every dead one in between.
    world.destroyEntity(entities[3]);
    try std.testing.expectEqual(@as(usize, 8), world.idLimit());
    world.destroyEntity(entities[6]);
    world.destroyEntity(entities[7]);
    try std.testing.expectEqual(@as(usize, 6), world.idLimit());
    world.destroyEntity(entities[5]);
    world.destroyEntity(entities[4]);
    try std.testing.expectEqual(@as(usize, 3), world.idLimit());

    // A scene loader's explicit id past the top raises it.
    try world.createEntityWithId(20);
    try std.testing.expectEqual(@as(usize, 21), world.idLimit());
    world.destroyEntity(20);
    try std.testing.expectEqual(@as(usize, 3), world.idLimit());

    world.clear();
    try std.testing.expectEqual(@as(usize, 0), world.idLimit());
}

test "idLimit agrees with a liveness scan through a long random churn" {
    var world = World.init(allocator);
    defer world.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var live: std.ArrayList(Entity) = .empty;
    defer live.deinit(allocator);
    for (0..4000) |_| {
        if (live.items.len == 0 or random.uintLessThan(u32, 3) != 0) {
            try live.append(allocator, try world.createEntity());
        } else {
            const at = random.uintLessThan(usize, live.items.len);
            world.destroyEntity(live.swapRemove(at));
        }
        var scanned: usize = 0;
        var iterator = world.entityIterator();
        while (iterator.next()) |entity| scanned = @max(scanned, @as(usize, entity) + 1);
        try std.testing.expectEqual(scanned, world.idLimit());
    }
}
