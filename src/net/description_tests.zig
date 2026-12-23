//! Tests for `description.zig`: what the host writes of a thing is what a
//! client reads, the parts under it included; and bytes no host wrote.
const std = @import("std");
const components = @import("../components/mod.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const description = @import("description.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const roster = @import("roster.zig");
const test_project = @import("test_project.zig");

const Description = description.Description;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Scene = struct {
    made: test_project.Created,
    session: *Session,

    fn start() !Scene {
        var made = try test_project.create();
        errdefer made.deinit();
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .made = made, .session = session };
    }

    fn deinit(self: *Scene) void {
        self.session.deinit();
        self.made.deinit();
    }

    fn add(self: *Scene, name: []const u8, above: ?u32) !u32 {
        const entity = try self.session.world.createNamedEntity(name);
        try self.session.world.setComponent(entity, components.Transform, .{});
        if (above) |parent| try self.session.world.setParent(entity, parent);
        return entity;
    }
};

test "a thing is read as it was written, with the parts under it and without what is told of by itself" {
    var scene = try Scene.start();
    defer scene.deinit();
    const world = &scene.session.world;
    const base = try scene.add("Base", null);
    const cart = try scene.add("Cart", base);
    try world.setComponent(cart, components.Replicated, .{ .relevance = 30 });
    try world.setComponent(cart, components.Door, .{ .origin = .{ 4, 5, 6, 0 }, .origin_set = true });
    const lamp = try scene.add("Lamp", cart);
    try world.setComponent(lamp, components.LightComponent, .{ .intensity = 3 });
    const glow = try scene.add("Glow", lamp);
    const wheel = try scene.add("Wheel", cart);
    // Told of by itself, with what is under it; and what every machine makes.
    const rider = try scene.add("Rider", cart);
    try world.setComponent(rider, components.Replicated, .{});
    _ = try scene.add("Hat", rider);
    const spark = try scene.add("Spark", lamp);
    try world.setComponent(spark, cue_ops.Effect, .{ .number = 1 });

    var written = try description.write(allocator, scene.session, .{ .slot = 3, .number = 77, .ordinal = 2 }, cart);
    defer written.deinit(allocator);
    try expect(!written.left_out);
    var read = Description.read(written.bytes).?;
    try expectEqual(cart, read.host_id);
    try expectEqual(@as(?u32, base), read.parent);
    try expectEqualStrings("Cart", read.name);
    try expectEqual(@as(u8, 3), read.extra.made.?.slot);
    try expectEqual(@as(u32, 77), read.extra.made.?.number);
    try expectEqual(@as(u8, 2), read.extra.made.?.ordinal);
    try std.testing.expectEqualSlices(f32, &.{ 4, 5, 6 }, &read.extra.shut_at.?);
    try expect(std.mem.indexOf(u8, read.json, "\"relevance\":30") != null);
    // Nothing that stands at its default is told.
    try expect(std.mem.indexOf(u8, read.json, "precision") == null);

    const expected = [_]struct { u32, usize, []const u8 }{ .{ lamp, 0, "Lamp" }, .{ glow, 1, "Glow" }, .{ wheel, 0, "Wheel" } };
    try expectEqual(expected.len, written.parts.len);
    for (expected, written.parts) |one, part| {
        const found = read.nextPart().?;
        try expectEqual(one[0], found.host_id);
        try expectEqual(one[0], part.entity);
        try expectEqual(world.entity_table.birth(one[0]), part.born);
        try expectEqual(one[1], found.under);
        try expectEqualStrings(one[2], found.name);
    }
    try expect(read.nextPart() == null);

    var plain = try description.write(allocator, scene.session, null, rider);
    defer plain.deinit(allocator);
    const other = Description.read(plain.bytes).?;
    try expect(other.extra.made == null and other.extra.shut_at == null);
}

test "too many parts, or too much to say of them, and the thing still comes" {
    var scene = try Scene.start();
    defer scene.deinit();
    const world = &scene.session.world;
    const wall = try scene.add("Wall", null);
    try world.setComponent(wall, components.Replicated, .{});
    // A thing holds only so many, so they hang under each other.
    var above = wall;
    var count: usize = 0;
    while (count < description.max_parts + 20) : (count += 1) {
        const brick = try scene.add("Brick", above);
        if (count % 8 == 7) above = brick;
    }
    var many = try description.write(allocator, scene.session, null, wall);
    defer many.deinit(allocator);
    try expect(many.left_out);
    try expectEqual(description.max_parts, many.parts.len);
    var read = Description.read(many.bytes).?;
    var parts: usize = 0;
    while (read.nextPart()) |_| parts += 1;
    try expectEqual(description.max_parts, parts);

    // Rows of words until there is no room for more of them.
    var heavy = components.Variables{};
    for (&heavy.vars) |*row| {
        row.kind = .text;
        row.setName("a name of twenty bytes");
        row.setText("a line as long as a line of a variable may be..");
        const purpose = "and what it is for";
        @memcpy(row.description[0..purpose.len], purpose);
        row.description_len = purpose.len;
    }
    heavy.var_count = @intCast(heavy.vars.len);
    for (many.parts) |part| try world.setComponent(part.entity, components.Variables, heavy);
    var full = try description.write(allocator, scene.session, null, wall);
    defer full.deinit(allocator);
    try expect(full.left_out and full.parts.len > 2 and full.parts.len < description.max_parts);
    try expect(full.bytes.len <= roster.max_description);
}

test "bytes no host wrote are no description, or an odd one, and nothing worse" {
    var scene = try Scene.start();
    defer scene.deinit();
    const cart = try scene.add("Cart", null);
    try scene.session.world.setComponent(cart, components.Replicated, .{});
    _ = try scene.add("Lamp", cart);
    var written = try description.write(allocator, scene.session, .{ .slot = 1, .number = 5, .ordinal = 0 }, cart);
    defer written.deinit(allocator);
    // Cut anywhere, it ends before the cut.
    for (0..written.bytes.len) |len| {
        var read = Description.read(written.bytes[0..len]) orelse continue;
        while (read.nextPart()) |_| {}
        try expect(read.rest.at <= len);
    }
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    const bytes = try allocator.dupe(u8, written.bytes);
    defer allocator.free(bytes);
    for (0..4000) |_| {
        @memcpy(bytes, written.bytes);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
        var read = Description.read(bytes) orelse continue;
        var parts: usize = 0;
        while (read.nextPart()) |part| {
            try expect(part.under <= parts);
            parts += 1;
        }
        try expect(parts <= description.max_parts and read.rest.at <= bytes.len);
    }
    // A door shut at no place, a player there is none of.
    try expect(Description.read(&.{ 1, 0, 0, 0x80, 0, 0, 0xC0, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0 }) == null);
    try expect(Description.read(&.{ 1, 0, 0, 99, 0, 0, 0, 0, 0, 0 }) == null);
}
