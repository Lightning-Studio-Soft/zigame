//! **A moment of a time line, drawn** (docs/STORY.md → "Seeing one"): the picture a
//! strip has of it is the one a jump to it gives. On a real device, so it is named in
//! `src/engine.zig`'s test block.
const std = @import("std");
const png = @import("../image/png.zig");
const headless = @import("../gpu/headless.zig");
const Stage = @import("story_ops_tests.zig").Stage;
const strips = @import("timeline_strip_ops_tests.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a moment is the same picture played to and jumped to" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var stage = try Stage.build(strips.opening, false);
    defer stage.deinit();
    const session = stage.session;
    try strips.drawn(&stage);
    var renderer = try headless.SessionRenderer.initOn(allocator, device, session.project.root);
    defer renderer.deinit();
    session.renderer = renderer.renderer();
    // Played to it, in a session of its own.
    const answer = try session.ops().timelineStrip(allocator, .{ .name = "intro", .at = &.{1.5}, .width = 320, .height = 180, .out = "out/played.png" });
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    const file = try session.project.readFile(allocator, "out/played.png", 1 << 22);
    defer allocator.free(file);
    var played = try png.decode(allocator, file);
    defer played.deinit(allocator);
    // Jumped to it, in this one.
    session.ui_width = 320;
    session.ui_height = 180;
    try stage.play();
    try stage.step(1);
    const jumped_to = try session.ops().playTimeline(allocator, .{ .name = "intro", .action = .seek, .at = 1.5 - 1.0 / 60.0 });
    defer jumped_to.deinit();
    try stage.step(1);
    session.resolveBindings();
    const jumped = try session.renderer.?.renderSession(allocator, session, .game, 320, 180);
    defer allocator.free(jumped);
    // The sheet has a gutter round its one picture, and a label over its corner.
    var other: usize = 0;
    for (40..180) |row| {
        const there = ((row + 4) * played.width + 4) * 4;
        const here = row * 320 * 4;
        for (played.rgba[there..][0 .. 320 * 4], jumped[here..][0 .. 320 * 4]) |left, right| other += @intFromBool(left != right);
    }
    try expectEqual(@as(usize, 0), other);
}
