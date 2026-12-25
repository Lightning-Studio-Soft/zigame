//! Tests for who has a character that falls (`film_falls.zig`). A whole film with one,
//! on a floor, is in `ops/film_fall_tests.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const film_falls = @import("film_falls.zig");
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const World = @import("../ecs/world.zig").World;

const Ragdoll = components.Ragdoll;
const ragdoll_mod = components.ragdoll_mod;
const expectEqual = std.testing.expectEqual;

fn key(at: f64, word: []const u8) file_mod.Key {
    return .{ .at = at, .entity = "Model", .field = "Ragdoll.state", .value = .{ .text = word } };
}

test "since when a film has somebody fall is the key they stopped standing at" {
    const inner = [_]file_mod.Key{ key(1, "animated"), key(2, "limp"), key(3, "limp"), key(4, "getting_up"), key(5, "animated"), key(6, "limp") };
    const outer = [_]file_mod.Key{key(12, "limp")};
    const segments = [_]plan_mod.Segment{
        .{ .on = 0, .until = 10, .keys = &inner },
        .{ .on = 11, .until = 20, .keys = &outer },
    };
    const track: plan_mod.Track = .{ .entity = "Model", .component = "Ragdoll", .field = "state", .segments = &segments };
    const never: ?f64 = null;
    for ([_]f64{ -1, 0, 1.9, 5, 5.9 }) |time| try expectEqual(never, film_falls.since(&track, time));
    for ([_]f64{ 2, 3.5, 4.5 }) |time| try expectEqual(@as(?f64, 2), film_falls.since(&track, time));
    for ([_]f64{ 6, 11.5, 30 }) |time| try expectEqual(@as(?f64, 6), film_falls.since(&track, time));
    // The first key holds before its own moment too, and a word that is none says nothing.
    const alone: plan_mod.Track = .{ .entity = "Model", .component = "Ragdoll", .field = "state", .segments = segments[1..] };
    try expectEqual(@as(?f64, 11), film_falls.since(&alone, 11.5));
    const wrong = [_]file_mod.Key{key(0, "asleep")};
    const mistaken: plan_mod.Track = .{ .entity = "Model", .component = "Ragdoll", .field = "state", .segments = &.{.{ .on = 0, .until = 9, .keys = &wrong }} };
    try expectEqual(never, film_falls.since(&mistaken, 3));
}

test "a film has the character of whom it moves, not one that only rides along" {
    var world: World = .init(std.testing.allocator);
    defer world.deinit();
    const horse = try world.createEntity();
    try world.setComponent(horse, components.CharacterBody, .{});
    const rider = try world.createEntity();
    try world.setParent(rider, horse);
    try world.setComponent(rider, components.CharacterBody, .{});
    const model = try world.createEntity();
    try world.setParent(model, rider);
    try world.setComponent(model, Ragdoll, .{ .state = .limp });

    film_falls.keepUp(&world, horse);
    try expectEqual(ragdoll_mod.Held.free, world.getComponent(model, Ragdoll).?.heldAs());
    try std.testing.expect(!film_falls.isOut(&world, horse) and film_falls.isOut(&world, rider) and film_falls.isOut(&world, model));
    film_falls.keepUp(&world, rider);
    try expectEqual(ragdoll_mod.Held.up, world.getComponent(model, Ragdoll).?.heldAs());
    try expectEqual(ragdoll_mod.State.animated, world.getComponent(model, Ragdoll).?.state);
    // What the film says of it in the same step stays.
    ragdoll_mod.hold(&world, model, .out);
    film_falls.keepUp(&world, rider);
    try expectEqual(ragdoll_mod.Held.out, world.getComponent(model, Ragdoll).?.heldAs());
    try std.testing.expect(film_falls.isOut(&world, rider));
}

test "where another machine decides who falls, a film leaves them lying" {
    var world: World = .init(std.testing.allocator);
    defer world.deinit();
    const model = try world.createEntity();
    try world.setComponent(model, Ragdoll, .{ .state = .limp, .time = 2 });
    try ragdoll_mod.awaitWord(&world, model);
    film_falls.keepUp(&world, model);
    try expectEqual(ragdoll_mod.State.limp, world.getComponent(model, Ragdoll).?.state);
    try expectEqual(@as(f32, 2), world.getComponent(model, Ragdoll).?.time);
}
