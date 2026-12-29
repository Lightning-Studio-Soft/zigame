//! Changed fur that is taken back (`edit_journal.zig`): what is there afterwards, and what a renderer that hears of changes
//! as `gpu/fur_maps.zig` does has drawn by then.
const std = @import("std");
const edits = @import("edits.zig");
const World = @import("../ecs/world.zig").World;
const WorldJournal = @import("../ecs/world_journal.zig").WorldJournal;
const Registry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Library = @import("../animation/library.zig").Library;
const components = @import("../components/mod.zig");
const surface = @import("surface.zig");
const stroke = @import("stroke.zig");
const steady_memory = @import("../util/steady_memory.zig");
const vec3 = @import("../math/vec.zig").vec3;
const alloc = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const size = 40;
const texels = size * size;
const Pixel = edits.Pixel;
const Pictures = [3][texels]Pixel;
/// A patch belongs to a mesh with its pictures. `other` is the same mesh with another one.
const own = 1;
const other = 2;

fn authored(key: u64) Pictures {
    var pictures: Pictures = undefined;
    for (&pictures, 0..) |*picture, map| for (picture, 0..) |*pixel, at| {
        pixel.* = .{ @truncate(at), @truncate(at / size), @intCast(map * 50 + key), 255 };
    };
    return pictures;
}

const Stage = struct {
    world: World,
    registry: Registry,
    entity: u32,
    /// What the renderer has.
    drawn: Pictures,
    generation: u64 = 0,
    revision: u64 = 0,
    reloads: usize = 0,
    /// What each generation and revision was, for whoever compares those alone (`look`).
    states: std.AutoHashMapUnmanaged([2]u64, u64) = .empty,

    fn init() !Stage {
        var world = World.init(alloc);
        errdefer world.deinit();
        const entity = try world.createNamedEntity("Mat");
        return .{ .world = world, .registry = .init(alloc), .entity = entity, .drawn = authored(own) };
    }

    fn deinit(self: *Stage) void {
        self.states.deinit(alloc);
        self.world.deinit();
        self.registry.deinit();
    }

    fn patchOf(self: *Stage) ?*edits.Patch {
        return self.world.fur_edits.by_entity.getPtr(self.entity);
    }

    fn digest(self: *Stage) u64 {
        return if (self.patchOf()) |patch| patch.digest() else 0;
    }

    /// As a stroke does: only texels that change.
    fn paint(self: *Stage, key: u64, map: usize, from: [2]u32, to: [2]u32, value: u8) !void {
        const store = &self.world.fur_edits;
        var pictures = authored(key);
        if (store.get(self.entity, key)) |patch| patch.apply(.{ &pictures[0], &pictures[1], &pictures[2] });
        var patch: ?*edits.Patch = null;
        for (from[1]..to[1]) |y| for (from[0]..to[0]) |x| {
            const pixel = Pixel{ value, value, value, 255 };
            if (std.meta.eql(pictures[map][y * size + x], pixel)) continue;
            if (patch == null) {
                patch = store.get(self.entity, key) orelse try store.put(self.world.allocator, self.entity, try .init(self.world.allocator, size, size, key));
                store.stamp(patch.?);
            }
            try patch.?.write(self.world.allocator, &pictures[map], map, @intCast(x), @intCast(y), pixel);
        };
    }

    /// Every fifth square, as a saved coat puts them on.
    fn putWhole(self: *Stage, key: u64, value: u8) !void {
        const alloc_of = self.world.allocator;
        var patch = try edits.Patch.init(alloc_of, size, size, key);
        patch.revision = 1;
        for (patch.tiles, 0..) |*slot, at| {
            if (at % 5 != value % 5) continue;
            slot.* = try alloc_of.create(edits.Tile);
            slot.*.?.* = .{ .revision = 1, .pixels = @splat(@splat(value)) };
        }
        _ = try self.world.fur_edits.put(alloc_of, self.entity, patch);
    }

    /// A script has a look (`surface.Cache`): the numbers it finds never stood for other fur.
    fn look(self: *Stage) !void {
        const patch = self.patchOf() orelse return;
        const known = try self.states.getOrPut(alloc, .{ patch.generation, patch.revision });
        if (known.found_existing) try expectEqual(known.value_ptr.*, patch.digest());
        known.value_ptr.* = patch.digest();
    }

    /// One frame of `gpu/fur_maps.zig`, and whether the picture is what the fur is now.
    fn draw(self: *Stage) !void {
        const patch = self.world.fur_edits.get(self.entity, own);
        const generation = if (patch) |now| now.generation else 0;
        if (self.generation != 0 and self.generation != generation) {
            self.drawn = authored(own);
            self.generation = 0;
            self.revision = 0;
            self.reloads += 1;
        }
        var wanted = authored(own);
        if (patch) |now| {
            now.apply(.{ &wanted[0], &wanted[1], &wanted[2] });
            if (self.revision != now.revision) {
                var part = now.*;
                part.tiles = try alloc.dupe(?*edits.Tile, now.tiles);
                defer alloc.free(part.tiles);
                for (part.tiles) |*slot| if (slot.*) |tile| {
                    if (tile.revision <= self.revision) slot.* = null;
                };
                part.apply(.{ &self.drawn[0], &self.drawn[1], &self.drawn[2] });
                self.generation = now.generation;
                self.revision = now.revision;
            }
        }
        for (&wanted, &self.drawn) |*one, *seen| try std.testing.expectEqualSlices(u8, std.mem.asBytes(one), std.mem.asBytes(seen));
    }
};

test "fur an action changed is as before when the action is refused at once, and nobody draws it anew" {
    var stage = try Stage.init();
    defer stage.deinit();
    for (0..2) |round| {
        const before = stage.digest();
        const patch = if (stage.patchOf()) |now| [2]u64{ now.generation, now.revision } else null;
        try stage.draw();
        for (0..5) |what| {
            var journal = WorldJournal.init(alloc);
            defer journal.deinit();
            journal.attach(&stage.world);
            switch (what) {
                0 => {
                    try stage.paint(own, 0, .{ 3, 3 }, .{ 30, 9 }, 7);
                    try stage.paint(own, 2, .{ 20, 20 }, .{ 40, 40 }, 9);
                    try expect(stage.digest() != before);
                },
                1 => try stage.putWhole(own, 60),
                2 => stage.world.fur_edits.remove(stage.world.allocator, stage.entity),
                3 => {
                    try stage.paint(own, 0, .{ 3, 3 }, .{ 30, 9 }, 7);
                    stage.world.destroyEntity(stage.entity);
                },
                else => {
                    try stage.putWhole(other, 60);
                    try stage.paint(own, 1, .{ 0, 0 }, .{ 5, 5 }, 1);
                },
            }
            journal.detach(&stage.world);
            try expect(journal.takeBackNow(&stage.world));
            try expectEqual(before, stage.digest());
            try expectEqual(patch, if (stage.patchOf()) |now| [2]u64{ now.generation, now.revision } else null);
            try stage.draw();
            try expectEqual(0, stage.reloads);
        }
        if (round == 0) try stage.paint(own, 1, .{ 10, 10 }, .{ 35, 20 }, 200);
    }
}

test "fur an action changed goes back when the refusal comes later, and what was painted since stays" {
    var stage = try Stage.init();
    defer stage.deinit();
    var twin = try Stage.init();
    defer twin.deinit();
    for ([_]*Stage{ &stage, &twin }) |one| try one.paint(own, 1, .{ 0, 0 }, .{ 20, 20 }, 200);
    var journal = WorldJournal.init(alloc);
    defer journal.deinit();
    journal.attach(&stage.world);
    try stage.paint(own, 1, .{ 10, 10 }, .{ 30, 30 }, 7);
    try stage.paint(own, 0, .{ 0, 0 }, .{ 4, 4 }, 8);
    journal.detach(&stage.world);
    journal.close(&stage.world);
    try expect(!journal.isEmpty());
    try stage.draw();
    // Since then: over a part of it, beside it in the same square, and elsewhere.
    for ([_]*Stage{ &stage, &twin }) |one| {
        try one.paint(own, 1, .{ 12, 12 }, .{ 15, 15 }, 90);
        try one.paint(own, 0, .{ 6, 6 }, .{ 9, 9 }, 91);
        try one.paint(own, 2, .{ 0, 0 }, .{ 9, 9 }, 92);
    }
    try stage.draw();
    try expect(stage.digest() != twin.digest());
    journal.takeBackLater(&stage.world, &stage.registry, null);
    try expectEqual(twin.digest(), stage.digest());
    try stage.draw();
    try expectEqual(0, stage.reloads);
}

test "fur of a thing an action broke comes back with it" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.paint(own, 1, .{ 0, 0 }, .{ 20, 20 }, 200);
    const before = stage.digest();
    var journal = WorldJournal.init(alloc);
    defer journal.deinit();
    journal.attach(&stage.world);
    try stage.paint(own, 1, .{ 10, 10 }, .{ 30, 30 }, 7);
    stage.world.destroyEntity(stage.entity);
    journal.detach(&stage.world);
    journal.close(&stage.world);
    try expectEqual(0, stage.digest());
    journal.takeBackLater(&stage.world, &stage.registry, null);
    try expect(journal.reviveOne(&stage.world, &journal.removed()[0]));
    try expectEqual(before, stage.digest());
}

test "fur that an action took off is back after refusals of what was painted since, whichever comes first" {
    for ([_][2]usize{ .{ 0, 2 }, .{ 2, 0 } }) |order| {
        var stage = try Stage.init();
        defer stage.deinit();
        try stage.paint(own, 1, .{ 0, 0 }, .{ 20, 20 }, 200);
        const before = stage.digest();
        var journals: [3]WorldJournal = undefined;
        for (&journals) |*journal| journal.* = .init(alloc);
        defer for (&journals) |*journal| journal.deinit();
        for (&journals, 0..) |*journal, turn| {
            journal.attach(&stage.world);
            if (turn == 0) stage.world.fur_edits.remove(stage.world.allocator, stage.entity) else try stage.paint(own, 1, .{ 24, 0 }, .{ 30, 6 }, @intCast(turn));
            journal.detach(&stage.world);
            journal.close(&stage.world);
            // The second is refused before the third begins: what it leaves is fur with nothing changed.
            if (turn != 1) continue;
            journal.takeBackLater(&stage.world, &stage.registry, null);
            try expectEqual(0, stage.digest());
        }
        for (order, 0..) |turn, done| {
            if (turn == 0 and done == 0) journals[2].forgetEarlier(&stage.world, &journals[0], &stage.registry);
            journals[turn].takeBackLater(&stage.world, &stage.registry, null);
        }
        try expectEqual(before, stage.digest());
        try stage.draw();
    }
}

test "several actions on the same fur, refused in any order and between one another, leave it as it was before the first" {
    var random = std.Random.DefaultPrng.init(3);
    const values = random.random();
    for (0..600) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var stage = try Stage.init();
        defer stage.deinit();
        if (round % 3 != 0) try stage.paint(own, 0, .{ 5, 5 }, .{ 25, 25 }, 100);
        if (round % 3 == 2) try stage.putWhole(own, 101);
        const before = stage.digest();
        try stage.draw();
        var journals: [4]WorldJournal = undefined;
        for (&journals) |*journal| journal.* = .init(alloc);
        defer for (&journals) |*journal| journal.deinit();
        var refused: [4]bool = @splat(false);
        for (&journals, 0..) |*journal, turn| {
            const found = stage.digest();
            journal.attach(&stage.world);
            for (0..1 + values.uintLessThan(usize, 2)) |step| {
                const value: u8 = @intCast(1 + turn * 10 + step);
                switch (values.uintLessThan(u8, 6)) {
                    0 => stage.world.fur_edits.remove(stage.world.allocator, stage.entity),
                    1 => try stage.putWhole(own, value + 100),
                    else => {
                        const x = values.uintLessThan(u32, size - 8);
                        const y = values.uintLessThan(u32, size - 8);
                        try stage.paint(own, values.uintLessThan(usize, 3), .{ x, y }, .{ x + 8, y + 8 }, value);
                    },
                }
                try stage.look();
            }
            journal.detach(&stage.world);
            if (values.uintLessThan(u8, 4) == 0) {
                // At once.
                try expect(journal.takeBackNow(&stage.world));
                try expectEqual(found, stage.digest());
                refused[turn] = true;
            } else journal.close(&stage.world);
            try stage.look();
            try stage.draw();
            if (values.boolean()) try refuse(&stage, &journals, &refused, values.uintAtMost(usize, turn), turn + 1);
        }
        var order = [_]usize{ 0, 1, 2, 3 };
        values.shuffle(usize, &order);
        for (order) |turn| try refuse(&stage, &journals, &refused, turn, journals.len);
        try expectEqual(before, stage.digest());
    }
}

/// The host says no to `journals[turn]`, with `count` of them run by now.
fn refuse(stage: *Stage, journals: *[4]WorldJournal, refused: *[4]bool, turn: usize, count: usize) !void {
    if (refused[turn]) return;
    for (turn + 1..count) |later| if (!refused[later]) journals[later].forgetEarlier(&stage.world, &journals[turn], &stage.registry);
    journals[turn].takeBackLater(&stage.world, &stage.registry, null);
    refused[turn] = true;
    try stage.look();
    try stage.draw();
}

test "a script sees the fur as it is after one cut was refused at once and an earlier one later" {
    var world = World.init(alloc);
    defer world.deinit();
    var registry = Registry.init(alloc);
    defer registry.deinit();
    var library = Library.init(alloc);
    defer library.deinit();
    const mat = try world.createNamedEntity("Mat");
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try world.setComponent(mat, components.MeshRenderer, mesh);
    try world.setComponent(mat, components.Transform, .{});
    try world.setComponent(mat, components.Fur, .{ .length = 0.08 });
    // The script's own copy of the pictures, which it keeps from call to call.
    var cache: surface.Cache = .{};
    defer cache.deinit(alloc);

    var journals: [2]WorldJournal = undefined;
    for (&journals) |*journal| journal.* = .init(alloc);
    defer for (&journals) |*journal| journal.deinit();
    for ([_]?*WorldJournal{ null, &journals[0], &journals[1] }, [_]f32{ 0.05, 0.02, 0.005 }) |journal, guard| {
        if (journal) |one| one.attach(&world);
        const live = try cache.get(alloc, &world, &library, mat, 0);
        const hit = live.raycast(surface.Ray.init(vec3(0, 0, 2), vec3(0, 0, -4)), 3) orelse return error.NoHit;
        try expect((try stroke.apply(&world, mat, live, hit, .{ .tool = .cut, .radius = 0.12, .guard = guard })).changed > 0);
        if (journal) |one| one.detach(&world);
        if (journal == &journals[0]) journals[0].close(&world);
    }
    try expect(journals[1].takeBackNow(&world));
    journals[0].takeBackLater(&world, &registry, null);

    const seen = try cache.get(alloc, &world, &library, mat, 0);
    var fresh: surface.Cache = .{};
    defer fresh.deinit(alloc);
    const right = try fresh.get(alloc, &world, &library, mat, 0);
    for (right.maps.pixels, seen.maps.pixels) |is, found| try std.testing.expectEqualSlices(edits.Pixel, is, found);
}

test "when memory runs out nothing is taken back, and nothing is lost" {
    try std.testing.checkAllAllocationFailures(steady_memory.allocator, struct {
        fn run(short: std.mem.Allocator) !void {
            var stage = try Stage.init();
            defer stage.deinit();
            try stage.paint(own, 0, .{ 5, 5 }, .{ 25, 25 }, 100);
            var journal = WorldJournal.init(short);
            defer journal.deinit();
            journal.attach(&stage.world);
            try stage.paint(own, 1, .{ 5, 5 }, .{ 25, 25 }, 3);
            const left = stage.digest();
            journal.detach(&stage.world);
            journal.close(&stage.world);
            journal.takeBackLater(&stage.world, &stage.registry, null);
            try stage.draw();
            if (!journal.broken) return;
            try expectEqual(left, stage.digest());
            return error.OutOfMemory;
        }
    }.run, .{});
}
