//! A world that is put back as it was (`ecs/world_snapshot.zig`), with fur that scripts changed.
const std = @import("std");
const edits = @import("edits.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const worldDigest = @import("../harness/digest.zig").worldDigest;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Yard = struct {
    world: World,
    registry: ComponentRegistry,

    fn init() !Yard {
        var registry = ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        return .{ .world = World.init(allocator), .registry = registry };
    }

    fn deinit(self: *Yard) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn add(self: *Yard, name: []const u8) !u32 {
        const id = try self.world.createNamedEntity(name);
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("sphere");
        try self.world.setComponent(id, components.MeshRenderer, mesh);
        try self.world.setComponent(id, components.Fur, .{});
        try self.paint(id, 0, 9);
        return id;
    }

    /// A stroke on the square `at` of the first picture.
    fn paint(self: *Yard, id: u32, at: u32, shade: u8) !void {
        const store = &self.world.fur_edits;
        const key = edits.source("sphere", self.world.getComponent(id, components.Fur).?);
        const patch = store.get(id, key) orelse try store.put(self.world.allocator, id, try .init(self.world.allocator, 64, 64, key));
        store.stamp(patch);
        var pixels: [64 * 64]edits.Pixel = @splat(@splat(0));
        try patch.write(self.world.allocator, &pixels, 0, at * edits.side, 0, @splat(shade));
    }

    fn patchOf(self: *Yard, id: u32) *edits.Patch {
        return self.world.fur_edits.by_entity.getPtr(id).?;
    }

    fn digest(self: *Yard) u64 {
        return worldDigest(&self.world, &self.registry);
    }
};

test "going back leaves fur that nobody has changed since to whoever drew it, and only the rest is drawn anew" {
    var yard = try Yard.init();
    defer yard.deinit();
    const ids = [_]u32{ try yard.add("Still"), try yard.add("Painted"), try yard.add("Gone") };
    const digest = yard.digest();
    var snapshot = try WorldSnapshot.capture(allocator, &yard.world);
    defer snapshot.deinit(allocator);
    var before: [ids.len]u64 = undefined;
    for (ids, &before) |id, *generation| generation.* = yard.patchOf(id).generation;
    const late = try yard.add("Late");

    // Twice: what was captured is not what is painted afterwards.
    for (0..2) |_| {
        try yard.paint(ids[1], 0, 50);
        try yard.paint(ids[1], 2, 60);
        yard.world.destroyEntity(ids[2]);
        try expect(yard.digest() != digest);
        try snapshot.restore(&yard.world);
        try expectEqual(digest, yard.digest());
        try expectEqual(before[0], yard.patchOf(ids[0]).generation);
        for (ids[1..], before[1..]) |id, *generation| {
            try expect(yard.patchOf(id).generation != generation.*);
            generation.* = yard.patchOf(id).generation;
        }
        try expect(!yard.world.fur_edits.by_entity.contains(late));
    }
}

test "fur changed under another picture than the mesh has now counts the same before and after going back" {
    var yard = try Yard.init();
    defer yard.deinit();
    const id = try yard.add("Mat");
    const name = "assets/other.png";
    const coat = yard.world.getComponentMut(id, components.Fur).?;
    @memcpy(coat.color_map[0..name.len], name);
    coat.color_map_len = name.len;
    const digest = yard.digest();
    var snapshot = try WorldSnapshot.capture(allocator, &yard.world);
    defer snapshot.deinit(allocator);
    try snapshot.restore(&yard.world);
    try expectEqual(digest, yard.digest());
    // As it is under the picture it was changed with, should the mesh get that one back.
    const again = yard.world.getComponentMut(id, components.Fur).?;
    again.color_map_len = 0;
    try expect(yard.world.fur_edits.get(id, edits.source("sphere", again)) != null);
}

test "another world takes the fur of a snapshot as its own" {
    var yard = try Yard.init();
    defer yard.deinit();
    const id = try yard.add("Mat");
    const digest = yard.digest();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var other = World.init(arena.allocator());
    defer other.deinit();
    {
        var snapshot = try WorldSnapshot.capture(allocator, &yard.world);
        defer snapshot.deinit(allocator);
        try snapshot.restore(&other);
    }
    try yard.paint(id, 0, 77);
    try expectEqual(digest, worldDigest(&other, &yard.registry));
}
