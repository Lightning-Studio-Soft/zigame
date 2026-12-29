//! A save whose changed fur can't be read: the rest of it is loaded all the same.
const std = @import("std");
const save = @import("save.zig");
const sample = @import("sample.zig");
const components = @import("../components/mod.zig");
const edits = @import("../fur/edits.zig");
const codec = @import("../fur/codec.zig");
const pack = @import("../fur/pack.zig");
const World = @import("../ecs/world.zig").World;
const Registry = @import("../ecs/component_registry.zig").ComponentRegistry;
const vec3 = @import("../math/vec.zig").vec3;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Yard = struct {
    world: World,
    registry: Registry,

    fn init() !Yard {
        var registry = Registry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        return .{ .world = World.init(allocator), .registry = registry };
    }

    fn deinit(self: *Yard) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn add(self: *Yard, key: []const u8) !u32 {
        const id = try self.world.createNamedEntity(key);
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("sphere");
        try self.world.setComponent(id, components.MeshRenderer, mesh);
        try self.world.setComponent(id, components.Transform, .{});
        try self.world.setComponent(id, components.Fur, .{});
        var mark: components.Persist = .{};
        @memcpy(mark.key[0..key.len], key);
        mark.key_len = @intCast(key.len);
        try self.world.setComponent(id, components.Persist, mark);
        return id;
    }

    fn paint(self: *Yard, id: u32, shade: u8) !void {
        var patch = try edits.Patch.init(allocator, 64, 64, codec.layout(&self.world, id).?);
        errdefer patch.deinit(allocator);
        const tile = try allocator.create(edits.Tile);
        tile.* = .{ .revision = 1, .pixels = @splat(@splat(shade)) };
        patch.tiles[3] = tile;
        _ = try self.world.fur_edits.put(allocator, id, patch);
    }

    fn move(self: *Yard, id: u32, along: f32) void {
        self.world.getComponentMut(id, components.Transform).?.position = vec3(along, 0, 0);
    }

    fn placeOf(self: *Yard, id: u32) f32 {
        return self.world.getComponent(id, components.Transform).?.position[0];
    }
};

/// The saved fur of the `which`-th entity that has any.
fn furIn(text: []u8, which: usize) []u8 {
    var at: usize = 0;
    for (0..which + 1) |_| at = std.mem.indexOfPos(u8, text, at, "\"fur\": \"").? + 8;
    return text[at..std.mem.indexOfScalarPos(u8, text, at, '"').?];
}

test "a save with fur that can't be read loads all the rest, and that mesh has the fur of its files" {
    var yard = try Yard.init();
    defer yard.deinit();
    var ids: [4]u32 = undefined;
    for (&ids, [_][]const u8{ "one", "two", "three", "four" }, 1..) |*id, key, at| {
        id.* = try yard.add(key);
        yard.move(id.*, @floatFromInt(at));
        try yard.paint(id.*, @intCast(at * 10));
    }
    const text = try save.write(allocator, &yard.world, &yard.registry, .{});
    defer allocator.free(text);
    const painted = yard.world.fur_edits.by_entity.getPtr(ids[3]).?.digest();
    // One with other bytes, one that is no base64, one of other pictures.
    const damaged = furIn(text, 0);
    damaged[60] = if (damaged[60] == 'A') 'B' else 'A';
    @memset(furIn(text, 1), '*');
    @memcpy(furIn(text, 2)[0..10], furIn(text, 3)[0..10]);
    const foreign = furIn(text, 2);
    foreign[12] = if (foreign[12] == 'A') 'B' else 'A';

    for (ids, 0..) |id, at| {
        yard.move(id, 50);
        try yard.paint(id, @intCast(200 + at));
    }
    const late = try yard.add("late");
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var lost: sample.Losses = .{ .arena = arena.allocator() };
    const applied = try save.readBy(allocator, &yard.world, &yard.registry, text, .{ .lost = &lost });
    try expectEqual(4, applied.restored);
    try expect(!yard.world.isAlive(late));
    for (ids, 1..) |id, at| try expectEqual(@as(f32, @floatFromInt(at)), yard.placeOf(id));
    for (ids[0..3]) |id| try expectEqual(null, yard.world.fur_edits.by_entity.getPtr(id));
    try expectEqual(painted, yard.world.fur_edits.by_entity.getPtr(ids[3]).?.digest());
    var told: usize = 0;
    for (lost.list.items) |loss| told += if (std.mem.eql(u8, loss.what, sample.changed_fur)) loss.count else 0;
    try expectEqual(3, told);
}

test "coats that use up the room for all of them cost the fur that has none left, and not the rest of the save" {
    var yard = try Yard.init();
    defer yard.deinit();
    var ids: [4]u32 = undefined;
    for (&ids, [_][]const u8{ "one", "two", "three", "four" }, 1..) |*id, key, at| {
        id.* = try yard.add(key);
        yard.move(id.*, @floatFromInt(at));
        try yard.paint(id.*, @intCast(at * 10));
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var text: []u8 = try save.write(gpa, &yard.world, &yard.registry, .{});
    const painted = yard.world.fur_edits.by_entity.getPtr(ids[3]).?.digest();
    // Two that promise the largest pictures there are, changed all over: together more than there is room for. What they
    // hold is nothing that unpacks.
    var data: [40_000]u8 = @splat(0xff);
    data[0..4].* = pack.magic.*;
    for ([_]usize{ 4, 6 }) |at| std.mem.writeInt(u16, data[at..][0..2], 4096, .little);
    std.mem.writeInt(u64, data[8..16], codec.layout(&yard.world, ids[0]).?, .little);
    std.mem.writeInt(u32, data[16..20], 3 * 256 * 256, .little);
    const large = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    _ = std.base64.standard.Encoder.encode(large, &data);
    for (0..2) |which| {
        const own = furIn(text, which);
        const from = @intFromPtr(own.ptr) - @intFromPtr(text.ptr);
        text = try std.mem.concat(gpa, u8, &.{ text[0..from], large, text[from + own.len ..] });
    }
    for (ids) |id| yard.move(id, 50);
    var lost: sample.Losses = .{ .arena = gpa };
    const applied = try save.readBy(allocator, &yard.world, &yard.registry, text, .{ .lost = &lost });
    try expectEqual(4, applied.restored);
    for (ids, 1..) |id, at| try expectEqual(@as(f32, @floatFromInt(at)), yard.placeOf(id));
    for (ids[0..2]) |id| try expectEqual(null, yard.world.fur_edits.by_entity.getPtr(id));
    // The next ones are small enough for what is left.
    try expect(yard.world.fur_edits.by_entity.getPtr(ids[2]) != null);
    try expectEqual(painted, yard.world.fur_edits.by_entity.getPtr(ids[3]).?.digest());
    try expectEqual(2, lost.list.items.len);
    for (lost.list.items, [_][]const u8{ "Malformed", "TooManyCoats" }) |loss, why| {
        try std.testing.expectEqualStrings(sample.changed_fur, loss.what);
        try std.testing.expectEqualStrings(why, loss.why);
    }
}

test "a save says nothing of fur whose mesh has none any more, and one that says it still loads" {
    var yard = try Yard.init();
    defer yard.deinit();
    const id = try yard.add("one");
    try yard.paint(id, 7);
    const text = try save.write(allocator, &yard.world, &yard.registry, .{});
    defer allocator.free(text);
    // The row has no such component any more.
    const at = std.mem.indexOf(u8, text, "\"Fur\"").?;
    text[at + 1] = 'X';
    yard.move(id, 9);
    yard.world.removeComponent(id, components.Fur);
    _ = try save.read(allocator, &yard.world, &yard.registry, text);
    try expectEqual(0, yard.placeOf(id));
    try expectEqual(null, yard.world.fur_edits.by_entity.getPtr(id));
}
