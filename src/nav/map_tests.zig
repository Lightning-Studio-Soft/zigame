//! A map shows the ground, the gap in it, the way over and who stands where.
const std = @import("std");
const testing = std.testing;
const map = @import("map.zig");
const picture_mod = @import("picture.zig");
const questions = @import("questions.zig");
const system = @import("system.zig");
const Stage = @import("test_stage.zig").Stage;

const reader: system.Reader = .{};

/// The colour of a place on a picture, a metre a hundred parts from it.
fn seen(picture: *const picture_mod.Picture, x: f32, z: f32) picture_mod.Color {
    const column: usize = @intFromFloat((x - picture.low[0]) * picture.scale);
    const row: usize = @intFromFloat((z - picture.low[1]) * picture.scale);
    return picture.pixels[row * picture.width + column];
}

test "navmesh map: ground, a gap, the jump over it, a way and who is where" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // Two roofs with a street between them, and a storey over the second.
    _ = try stage.box(.{ -8, -1, -4 }, .{ -1, 0, 4 });
    _ = try stage.box(.{ 1, -1, -4 }, .{ 8, 0, 4 });
    _ = try stage.box(.{ 4, 3, -4 }, .{ 8, 3.2, 4 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var ask: questions.Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
    const who: questions.Who = .{ .jump_far = 3 };
    const view = try ask.viewFor(&who);
    _ = try ask.cover(&view, .{ -10, -6 }, .{ 10, 6 });

    var links = view.mesh.links();
    var jumps: usize = 0;
    while (links.next()) |link| jumps += @intFromBool(link.kind == .jump and @abs(link.gap - 2) < 0.3);
    try testing.expect(jumps > 0);

    const sheet: map.Sheet = .{
        .low = .{ -10, -6 },
        .high = .{ 10, 6 },
        .side = 400,
        .stretches = &.{.{ .from = .{ -7, 0, 2 }, .to = .{ -2, 0, 2 } }},
        .marks = &.{ .{ .place = .{ -6, 0, 0 } }, .{ .place = .{ -4, 0, -2 }, .kind = .hindered }, .{ .place = .{ 6, 3.2, 0 }, .kind = .goal } },
    };
    var picture = try map.draw(testing.allocator, view.mesh, &sheet);
    defer picture.deinit();
    try testing.expectEqual(400, picture.width);
    try testing.expectEqual(240, picture.height);
    // Nothing in the street, ground on both sides, the storey lighter than the floor.
    try testing.expectEqual(picture_mod.background, seen(&picture, 0, 3.8));
    const floor = seen(&picture, 2.3, 3.2);
    const storey = seen(&picture, 5.3, 3.2);
    try testing.expect(floor[1] > picture_mod.background[1] + 20);
    try testing.expect(storey[1] > floor[1] + 40);
    // The way is yellow, who gets on is green and who does not is red.
    try testing.expect(seen(&picture, -3.3, 2)[0] > 200 and seen(&picture, -3.3, 2)[2] < 160);
    try testing.expect(seen(&picture, -6.2, 0.2)[1] > 180 and seen(&picture, -6.2, 0.2)[0] < 130);
    try testing.expect(seen(&picture, -4.2, -1.8)[0] > 200 and seen(&picture, -4.2, -1.8)[1] < 120);
    try testing.expect(seen(&picture, 6, 0)[0] > 200);

    // The ground floor alone: what is above it is gone, and so is the goal up there.
    var lower = sheet;
    lower.to = 2;
    var under = try map.draw(testing.allocator, view.mesh, &lower);
    defer under.deinit();
    try testing.expect(seen(&under, 6, 0)[0] < 130);
    try testing.expect(seen(&under, 5.3, 3.2)[1] < storey[1]);

    const file = try picture.encode();
    defer testing.allocator.free(file);
    try testing.expectEqualStrings("\x89PNG", file[0..4]);
}

test "navmesh map: from the side people stand on the ground, and as tall as they are" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const side: system.Reader = .{ .lay = .{ .flat = true } };
    _ = try stage.box(.{ -8, -1, 0 }, .{ 8, 0, 1 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var ask: questions.Questions = try .ofOnlooker(&own, &stage.fixture.world, &side, &stage.pool);
    const view = try ask.viewFor(&.{});
    _ = try ask.cover(&view, .{ -8, -1 }, .{ 8, 4 });
    const sheet: map.Sheet = .{
        .low = .{ -8, -1 },
        .high = .{ 8, 4 },
        .from_the_side = true,
        .side = 320,
        .marks = &.{ .{ .place = side.lay.on(.{ 2, 0, 0 }) }, .{ .place = side.lay.on(.{ -2, 0, 0 }), .height = 3, .kind = .hindered } },
    };
    var picture = try map.draw(testing.allocator, view.mesh, &sheet);
    defer picture.deinit();
    // The ground is a line, with nothing under it.
    try testing.expect(seen(&picture, 5, 0.02)[1] > picture_mod.background[1] + 60);
    try testing.expectEqual(picture_mod.background, seen(&picture, 2, 0.4));
    try testing.expect(seen(&picture, 2.2, -0.9)[1] > 180 and seen(&picture, 2.2, -1.5)[1] > 180);
    try testing.expectEqual(picture_mod.background, seen(&picture, 2, -2.1));
    try testing.expect(seen(&picture, -2, -2.7)[0] > 200);
}
