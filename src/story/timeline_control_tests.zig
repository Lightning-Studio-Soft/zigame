//! The words a game uses about time lines: names and files, playing on or from
//! the start, and what stopping and skipping leave.
const std = @import("std");
const control = @import("timeline_control.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

const Timeline = components.Timeline;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a bare name is a file under timelines, and a path is itself" {
    var buffer: [components.timeline_mod.path_capacity]u8 = undefined;
    try expectEqualStrings("timelines/intro.timeline.json", control.pathOf(&buffer, "intro").?);
    try expectEqualStrings("packages/kit/timelines/a.timeline.json", control.pathOf(&buffer, "packages/kit/timelines/a.timeline.json").?);
    try expectEqual(null, control.pathOf(&buffer, ""));
    try expectEqual(null, control.pathOf(&buffer, &@as([120]u8, @splat('x'))));
}

test "a time line is found by its entity's name or by its file, and made when there is none" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const film = try world.createNamedEntity("Opening");
    var line: Timeline = .{};
    line.setFile("timelines/intro.timeline.json");
    try world.setComponent(film, Timeline, line);
    try expectEqual(film, control.find(&world, "Opening").?);
    try expectEqual(film, control.find(&world, "intro").?);
    try expectEqual(film, try control.findOrMake(&world, "timelines/intro.timeline.json"));
    try expectEqual(null, control.find(&world, "ending"));
    const ending = try control.findOrMake(&world, "ending");
    try expectEqualStrings("ending", world.getName(ending).?);
    try expectEqualStrings("timelines/ending.timeline.json", world.getComponent(ending, Timeline).?.getFile());
    try std.testing.expectError(error.NameTooLong, control.findOrMake(&world, &@as([125]u8, @splat('y'))));
}

test "play starts one that is off, goes on with one that is paused, and leaves one that plays alone" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const film = try control.findOrMake(&world, "intro");
    const line = world.getComponentMut(film, Timeline).?;
    control.play(&world, film, .{ .speed = 2, .loop = true });
    try expectEqual(components.timeline_mod.State.playing, line.state);
    try expectEqual(@as(f32, 2), line.speed);
    try expect(line.loop and line.time == 0);

    line.time = 3;
    control.pause(&world, film);
    try expectEqual(components.timeline_mod.State.paused, line.state);
    control.play(&world, film, .{});
    try expectEqual(@as(f64, 3), line.time);
    control.play(&world, film, .{});
    try expectEqual(@as(f64, 3), line.time);
    control.play(&world, film, .{ .from = 1 });
    try expectEqual(@as(f64, 1), line.time);

    control.stop(&world, film);
    control.goOn(&world, film);
    try expectEqual(components.timeline_mod.State.stopped, line.state);
    control.skip(&world, film);
    try expect(!line.skipping);
    control.play(&world, film, .{});
    try expectEqual(@as(f64, 0), line.time);
    control.pause(&world, film);
    control.skip(&world, film);
    try expect(line.skipping and line.state == .playing);
}
