//! The state digest: what it must notice and what it must ignore.
const std = @import("std");
const digest = @import("digest.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Transform = components.Transform;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var registry = ComponentRegistry.init(allocator);
        try components.registerBuiltins(&registry);
        return .{ .world = World.init(allocator), .registry = registry };
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn digest(self: *const Fixture) u64 {
        return @import("digest.zig").worldDigest(&self.world, &self.registry);
    }
};

test "an empty world digests the same every time and differs from a populated one" {
    var left = try Fixture.init(std.testing.allocator);
    defer left.deinit();
    var right = try Fixture.init(std.testing.allocator);
    defer right.deinit();
    try std.testing.expectEqual(left.digest(), right.digest());

    const entity = try left.world.createNamedEntity("Ball");
    try left.world.setComponent(entity, Transform, .{});
    try std.testing.expect(left.digest() != right.digest());
}

test "the digest is order-independent: the same entities created in the other order agree" {
    var left = try Fixture.init(std.testing.allocator);
    defer left.deinit();
    var right = try Fixture.init(std.testing.allocator);
    defer right.deinit();

    // Same ids, same names, same components — created in opposite order.
    try left.world.createEntityWithId(1);
    left.world.setName(1, "Ball") catch unreachable;
    try left.world.setComponent(1, Transform, .{ .position = .{ 1, 2, 3, 0 } });
    try left.world.createEntityWithId(2);
    left.world.setName(2, "Floor") catch unreachable;
    try left.world.setComponent(2, Transform, .{ .position = .{ 0, -1, 0, 0 } });

    try right.world.createEntityWithId(2);
    right.world.setName(2, "Floor") catch unreachable;
    try right.world.setComponent(2, Transform, .{ .position = .{ 0, -1, 0, 0 } });
    try right.world.createEntityWithId(1);
    right.world.setName(1, "Ball") catch unreachable;
    try right.world.setComponent(1, Transform, .{ .position = .{ 1, 2, 3, 0 } });

    try std.testing.expectEqual(left.digest(), right.digest());
}

test "a moved entity, a renamed entity and a reparented entity all change the digest" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const parent = try fixture.world.createNamedEntity("Pile");
    const entity = try fixture.world.createNamedEntity("Crate");
    try fixture.world.setComponent(entity, Transform, .{});
    const base = fixture.digest();

    fixture.world.getComponentMut(entity, Transform).?.position = .{ 0, 0.001, 0, 0 };
    const moved = fixture.digest();
    try std.testing.expect(moved != base);

    try fixture.world.setName(entity, "Box");
    const renamed = fixture.digest();
    try std.testing.expect(renamed != moved);

    try fixture.world.setParent(entity, parent);
    try std.testing.expect(fixture.digest() != renamed);
}

test "padding between fields never reaches the digest" {
    // Two components built by different code paths (a literal with defaults vs.
    // a field-by-field write) hold the same values but different stack garbage
    // in the padding. A byte-wise hash would call them different.
    var left = try Fixture.init(std.testing.allocator);
    defer left.deinit();
    var right = try Fixture.init(std.testing.allocator);
    defer right.deinit();

    try left.world.createEntityWithId(7);
    try left.world.setComponent(7, Transform, .{ .position = .{ 3, 4, 5, 0 }, .scale = .{ 2, 2, 2, 0 } });

    try right.world.createEntityWithId(7);
    var scratch: Transform = undefined;
    scratch = .{};
    scratch.position = .{ 3, 4, 5, 0 };
    scratch.scale = .{ 2, 2, 2, 0 };
    try right.world.setComponent(7, Transform, scratch);

    try std.testing.expectEqual(left.digest(), right.digest());
}

test "negative zero digests as zero and every NaN digests alike" {
    var left = try Fixture.init(std.testing.allocator);
    defer left.deinit();
    var right = try Fixture.init(std.testing.allocator);
    defer right.deinit();
    try left.world.createEntityWithId(1);
    try left.world.setComponent(1, Transform, .{ .position = .{ 0, 0, 0, 0 } });
    try right.world.createEntityWithId(1);
    try right.world.setComponent(1, Transform, .{ .position = .{ -0.0, -0.0, -0.0, 0 } });
    try std.testing.expectEqual(left.digest(), right.digest());

    const first_nan = std.math.nan(f32);
    const other_nan: f32 = @bitCast(@as(u32, 0x7fc0_1234));
    left.world.getComponentMut(1, Transform).?.position = .{ first_nan, 0, 0, 0 };
    right.world.getComponentMut(1, Transform).?.position = .{ other_nan, 0, 0, 0 };
    try std.testing.expectEqual(left.digest(), right.digest());
}

test "the hex form is 16 lower-case characters" {
    var buffer: [16]u8 = undefined;
    const text = digest.format(&buffer, 0x0123_4567_89ab_cdef);
    try std.testing.expectEqualStrings("0123456789abcdef", text);
    try std.testing.expectEqualStrings("0000000000000000", digest.format(&buffer, 0));
}

test "the vec4 lane a vec3 field does not use is ignored" {
    var left = try Fixture.init(std.testing.allocator);
    defer left.deinit();
    var right = try Fixture.init(std.testing.allocator);
    defer right.deinit();
    try left.world.createEntityWithId(1);
    try left.world.setComponent(1, Transform, .{ .position = .{ 1, 2, 3, 0 } });
    try right.world.createEntityWithId(1);
    try right.world.setComponent(1, Transform, .{ .position = .{ 1, 2, 3, 999 } });
    try std.testing.expectEqual(left.digest(), right.digest());
}

test "a world with row tables digests to the same number on every target, wasm32 included" {
    // The number is pinned: it was taken on x86_64 and the web build's
    // `web-test` runs this same file as wasm32-wasi, where `usize` is 4 bytes.
    // A row count hashed as a `usize` gave the browser a different digest for
    // an identical world at frame 0 (docs/WEB.md -> "The digest across targets").
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    try fixture.world.createEntityWithId(3);
    fixture.world.setName(3, "Game") catch unreachable;
    var variables = components.Variables{};
    variables.declare("coins").?.number = 2;
    variables.declare("total").?.number = 3;
    try fixture.world.setComponent(3, components.Variables, variables);
    try fixture.world.setComponent(3, Transform, .{ .position = .{ 1, 2, 3, 0 } });
    try std.testing.expectEqual(@as(u64, 0x04ebd7ff884cea8c), fixture.digest());
}

/// A crowd scene's world: the `Crowd` settings on an entity, as a scene file
/// holds them (the units themselves are the side table's, not the world's).
fn crowdWorld(fixture: *Fixture, followers: u32) !void {
    try fixture.world.createEntityWithId(5);
    fixture.world.setName(5, "Swarm") catch unreachable;
    try fixture.world.setComponent(5, Transform, .{ .position = .{ -3, 0, 2, 0 } });
    var crowd = components.Crowd{ .capacity = 4096, .spawn_at_start = 500, .speed = 4, .seed = 9 };
    crowd.setTargetTag("base");
    setFollowers(&crowd, followers);
    try fixture.world.setComponent(5, components.Crowd, crowd);
}

fn setFollowers(crowd: *components.Crowd, followers: u32) void {
    if (@hasField(components.Crowd, "followers")) crowd.followers = followers;
}

test "a crowd scene digests as it did before the draw-only Crowd fields existed" {
    // Pinned on master 333f04d, before `followers` and the other presentation
    // fields were appended (re-pinned at the merge: 272887b's 0x02f58489c2ef040e
    // predates the swarmfall stream's attack fields, which ARE state): a
    // draw-only field never reaches the digest, so every replay recorded on a
    // crowd scene still matches.
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    try crowdWorld(&fixture, 0);
    try std.testing.expectEqual(@as(u64, 0x88d53c6982395749), fixture.digest());
}

test "a draw-only field is not state: followers leave the digest alone, the crowd's speed does not" {
    var alone = try Fixture.init(std.testing.allocator);
    defer alone.deinit();
    try crowdWorld(&alone, 0);
    var followed = try Fixture.init(std.testing.allocator);
    defer followed.deinit();
    try crowdWorld(&followed, 3);
    try std.testing.expectEqual(alone.digest(), followed.digest());
    // A field the simulation reads is state.
    followed.world.getComponentMut(5, components.Crowd).?.speed = 5;
    try std.testing.expect(alone.digest() != followed.digest());
}

test "a field or table newer than a release leaves the digest alone while it is unused, so an old replay verifies" {
    const component_meta = @import("../ecs/component_meta.zig");
    const Old = struct { speed: f32 = 2 };
    const Row = struct { weight: f32 = 1 };
    const New = struct {
        speed: f32 = 2,
        boost: f32 = 3,
        rows: [4]Row = @splat(.{}),
        row_count: u8 = 0,
    };
    const old_meta = component_meta.describe(Old, .{ .name = "Mover" }, &.{.{ .name = "speed", .field_type = .float }});
    const new_meta = component_meta.describeWithRows(New, .{ .name = "Mover" }, &.{
        .{ .name = "speed", .field_type = .float },
        .{ .name = "boost", .field_type = .float, .omit_default = true, .since = "1.1.0" },
    }, &.{.{
        .name = "rows",
        .count_field = "row_count",
        .fields = &.{.{ .name = "weight", .field_type = .float }},
        .omit_default = true,
        .since = "1.1.0",
    }});
    const old: Old = .{ .speed = 5 };
    var new: New = .{ .speed = 5 };
    const before = digest.componentDigest(&old_meta, std.mem.asBytes(&old));
    try std.testing.expectEqual(before, digest.componentDigest(&new_meta, std.mem.asBytes(&new)));
    // Used, it is state like any other.
    new.boost = 4;
    const boosted = digest.componentDigest(&new_meta, std.mem.asBytes(&new));
    try std.testing.expect(boosted != before);
    new.boost = 3;
    new.row_count = 1;
    try std.testing.expect(digest.componentDigest(&new_meta, std.mem.asBytes(&new)) != before);
}

test "a draw-only field of a row is no state either: the wind that sways what grows leaves the digest alone, what of it is solid does not" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    try fixture.world.createEntityWithId(3);
    try fixture.world.setName(3, "Hills");
    var grown: components.TerrainScatter = .{};
    _ = grown.add(.{ .density = 0.5, .seed = 7 });
    try fixture.world.setComponent(3, components.TerrainScatter, grown);
    // Pinned as it was while the wind was still counted: at its default it was
    // left out by `.since`. The browser build runs this test too.
    const pinned: u64 = 0x0a0ce79f28915154;
    try std.testing.expectEqual(pinned, fixture.digest());
    const drawn = digest.entityLook(&fixture.world, &fixture.registry, 3);

    const rule = &fixture.world.getComponentMut(3, components.TerrainScatter).?.rules[0];
    rule.weather_wind = 0.25;
    try std.testing.expectEqual(pinned, fixture.digest());
    // The picture's own hash tells it.
    try std.testing.expect(digest.entityLook(&fixture.world, &fixture.registry, 3) != drawn);
    // A field of the same row that stops a body is state.
    rule.solid = .trunk;
    try std.testing.expect(fixture.digest() != pinned);
}

test "a table of draw-only fields alone is no state, its rows uncounted; one state field makes its rows count" {
    const component_meta = @import("../ecs/component_meta.zig");
    const Row = struct { shine: f32 = 1, weight: f32 = 1 };
    const Holder = struct {
        rows: [4]Row = @splat(.{}),
        row_count: u8 = 0,
    };
    const shine: component_meta.FieldDescriptor = .{ .name = "shine", .field_type = .float, .presentation = true };
    const drawn = component_meta.describeWithRows(Holder, .{ .name = "Holder" }, &.{}, &.{.{
        .name = "rows",
        .count_field = "row_count",
        .fields = &.{shine},
    }});
    const mixed = component_meta.describeWithRows(Holder, .{ .name = "Holder" }, &.{}, &.{.{
        .name = "rows",
        .count_field = "row_count",
        .fields = &.{ shine, .{ .name = "weight", .field_type = .float } },
    }});
    const none: Holder = .{};
    const one: Holder = .{ .row_count = 1 };
    try std.testing.expectEqual(digest.componentDigest(&drawn, std.mem.asBytes(&none)), digest.componentDigest(&drawn, std.mem.asBytes(&one)));
    try std.testing.expect(digest.componentDigest(&mixed, std.mem.asBytes(&none)) != digest.componentDigest(&mixed, std.mem.asBytes(&one)));
}
