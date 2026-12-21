//! The state graph's PNG door on a headless GPU: the demo drawn whole with
//! the layout's numbers, at twice the pixels at scale 2, and a real session's
//! character mid cross-fade through `animation_graph`, as the agent calls it.
const std = @import("std");
const png_mod = @import("state_graph_png.zig");
const demo = @import("state_graph_demo.zig");
const live_mod = @import("state_graph_live.zig");
const png = @import("../image/png.zig");
const ops_mod = @import("../ops/ops.zig");
const states_tests = @import("../animation/states_tests.zig");
const fixture_mod = @import("../ops/animation_states_ops_tests.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// How many different colours a picture has (an empty one has one or two).
fn colours(pixels: []const u8) !usize {
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(allocator);
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        try seen.put(allocator, std.mem.readInt(u32, pixels[index..][0..4], .little), {});
    }
    return seen.count();
}

test "state_graph: the demo's picture is drawn whole, with the layout's numbers, and twice the pixels at scale 2" {
    const shown = try demo.Shown.create(allocator);
    defer shown.destroy(allocator);
    const picture: live_mod.Picture = .{ .machine = &shown.machine, .title = demo.title, .path = demo.path, .live = &shown.live };

    const one = try png_mod.draw(allocator, &picture, 1);
    defer allocator.free(one.pixels);
    try expectEqual(@as(u32, 8), one.states);
    try expectEqual(@as(u32, 12), one.transitions);
    try expectEqual(@as(u32, 0), one.overlaps);
    try expectEqual(@as(u32, 0), one.unshown);
    try expect(one.width >= 640 and one.height >= 300);
    try expectEqual(@as(usize, one.width) * one.height * 4, one.pixels.len);
    // Boxes, arrows, type and the accent: far more than a blank panel.
    try expect(try colours(one.pixels) > 200);

    const two = try png_mod.draw(allocator, &picture, 2);
    defer allocator.free(two.pixels);
    try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(one.width * 2)), @as(f32, @floatFromInt(two.width)), 4);
    try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(one.height * 2)), @as(f32, @floatFromInt(two.height)), 4);
}

test "state_graph: animation_graph draws a playing character mid cross-fade to a PNG under .zigame/graphs" {
    var fixture = try fixture_mod.Fixture.init(fixture_mod.walk_then_attack);
    defer fixture.deinit();
    const session = fixture.session;
    png_mod.install(session);
    try session.ops().setPlayState(.playing);
    for (0..4) |_| _ = session.advance(1.0 / 60.0);

    const result = try session.ops().animationGraph(allocator, .{ .entity = fixture.hero });
    defer Session.freeAnimationGraph(allocator, result);
    try expectEqualStrings(".zigame/graphs/Hero.png", result.path);
    try expectEqual(@as(u32, 6), result.states);
    try expectEqual(@as(u32, 8), result.transitions);
    try expectEqual(@as(u32, 0), result.overlaps);
    // The inspector's words: the base layer crossing from Idle into Walk.
    try expect(std.mem.startsWith(u8, result.where, "Idle → Walk "));

    const absolute = try session.project.resolve(allocator, result.path);
    defer allocator.free(absolute);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, allocator, .limited(64 << 20));
    defer allocator.free(bytes);
    var decoded = try png.decode(allocator, bytes);
    defer decoded.deinit(allocator);
    try expectEqual(result.width, decoded.width);
    try expectEqual(result.height, decoded.height);

    // A file alone is drawn as it starts.
    const still = try session.ops().animationGraph(allocator, .{ .file = states_tests.hero_path, .out = ".zigame/graphs/still.png" });
    defer Session.freeAnimationGraph(allocator, still);
    try expectEqualStrings("starts in Idle · Arms: starts in Rest", still.where);
}
