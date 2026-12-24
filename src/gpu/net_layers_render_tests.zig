//! **Who is told, in the picture** (docs/NETWORKING.md → "Who is told"): a yard
//! with a house, a wall, a guard behind it and a crate a long way off, seen
//! through `ops.screenshot` with the `told` debug-draw layer. What keeps each
//! thing from the player is there in its colour, and with the layer off
//! nothing of it is. Measured on a real device, read back from the PNG.
const std = @import("std");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const headless = @import("headless.zig");
const lag_comp = @import("../net/lag_comp.zig");
const math = @import("../math/vec.zig");
const net_layers = @import("../debug_draw/net_layers.zig");
const ops_mod = @import("../ops/ops.zig");
const png = @import("../image/png.zig");
const shot_log = @import("../net/shot_log.zig");
const blocking_io = @import("../util/blocking_io.zig");
const sync_project = @import("../net/state_sync_test_project.zig");
const Judge = @import("../net/judge.zig").Judge;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const cube = "\"MeshRenderer\":{\"mesh\":\"cube\"}";

/// Pixels of `color` (0…1 channels), near enough.
fn pixelsOf(image: png.Image, color: [4]f32) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index + 3 < image.rgba.len) : (index += 4) {
        var near = true;
        for (0..3) |channel| near = near and @abs(@as(f32, @floatFromInt(image.rgba[index + channel])) - color[channel] * 255) < 12;
        count += @intFromBool(near);
    }
    return count;
}

test "the told layer shows what a player is told of and what keeps the rest" {
    const device = try headless.sharedDevice();
    var made = try sync_project.createWith(.{
        .players = 1,
        .crates = 1,
        .dropper = false,
        .net = "{\"relevance\":25,\"sight\":true}",
        .extra = &.{
            .{ .name = "House", .json = "{\"Transform\":{\"position\":[-12,1.5,-6]},\"Room\":{\"size\":[3,1.5,3]}}" },
            .{ .name = "Chest", .json = "{\"Transform\":{\"position\":[-12,0.5,-6]}," ++ cube ++ ",\"Replicated\":{}}" },
            .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[2,1.5,-6],\"scale\":[8,3,0.4]}," ++ cube ++ ",\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[4,1.5,0.2]}}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[2,0.5,-12]}," ++ cube ++ ",\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[0.5,0.5,0.5]},\"Replicated\":{}}" },
            .{ .name = "Far", .json = "{\"Transform\":{\"position\":[14,0.5,-28]}," ++ cube ++ ",\"Replicated\":{}}" },
            .{ .name = "Plan", .json = "{\"Transform\":{\"position\":[8,0.5,0]}," ++ cube ++ ",\"Team\":{\"team\":\"red\"},\"Replicated\":{\"audience\":\"team\"}}" },
            .{ .name = "Eye", .json = "{\"Transform\":{\"position\":[0,26,14],\"rotation\":[-0.5,0,0,0.866]},\"Camera\":{\"fov\":60,\"priority\":50}}" },
        },
    });
    defer made.deinit();
    const session = try Session.open(allocator, blocking_io.io(), made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, made.root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());
    defer session.setRenderer(null);
    const ops = session.ops();
    // Lines of sight count while the game plays.
    try ops.setPlayState(.playing);
    try ops.step(2);

    const shots = [_]struct { path: []const u8, debug: api.DebugDraw }{
        .{ .path = ".zigame/screenshots/told.png", .debug = .{ .told = true } },
        .{ .path = ".zigame/screenshots/plain.png", .debug = .{} },
    };
    var images: [2]png.Image = undefined;
    for (shots, &images) |shot, *image| {
        try ops.screenshot(.{ .path = shot.path, .width = 960, .height = 540, .debug_draw = shot.debug });
        const bytes = try session.project.readFile(allocator, shot.path, 64 << 20);
        defer allocator.free(bytes);
        image.* = try png.decode(allocator, bytes);
    }
    defer for (&images) |*image| image.deinit(allocator);

    const colors = [_][4]f32{ net_layers.told_color, net_layers.far_color, net_layers.others_color, net_layers.elsewhere_color, net_layers.hidden_color, net_layers.eye_color };
    var with: [colors.len]usize = undefined;
    var without: [colors.len]usize = undefined;
    for (colors, &with, &without) |color, *lit, *plain| {
        lit.* = pixelsOf(images[0], color);
        plain.* = pixelsOf(images[1], color);
    }
    std.debug.print("pixels of told, far, others', elsewhere, hidden, eyes: {any} with the layer, {any} without\n", .{ with, without });
    for (with, without) |lit, plain| try expect(lit > plain + 15);
}

test "the shots layer shows whom a blow met where its player saw them, whom a wall saved and who was elsewhere" {
    const device = try headless.sharedDevice();
    const body = cube ++ ",\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[0.4,0.9,0.4]},\"Health\":{},\"Replicated\":{}";
    var made = try sync_project.createWith(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .net = "{\"fair_hits\":true}",
        .extra = &.{
            .{ .name = "Gunner", .json = "{\"Transform\":{\"position\":[0,0.9,6],\"scale\":[0.8,1.8,0.8]},\"PlayerSlot\":{\"slot\":2}," ++ body ++ "}" },
            .{ .name = "Runner", .json = "{\"Transform\":{\"position\":[-7,0.9,-3],\"scale\":[0.8,1.8,0.8]},\"PlayerSlot\":{\"slot\":3}," ++ body ++ "}" },
            .{ .name = "Hider", .json = "{\"Transform\":{\"position\":[0,0.9,-5],\"scale\":[0.8,1.8,0.8]},\"PlayerSlot\":{\"slot\":4}," ++ body ++ "}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[10,0.9,-3],\"scale\":[0.8,1.8,0.8]}," ++ body ++ "}" },
            .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[4,1.5,-2],\"scale\":[5,3,0.4]}," ++ cube ++ ",\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[2.5,1.5,0.2]}}" },
            .{ .name = "Eye", .json = "{\"Transform\":{\"position\":[1,16,15],\"rotation\":[-0.42,0,0,0.9075]},\"Camera\":{\"fov\":60,\"priority\":50}}" },
        },
    });
    defer made.deinit();
    const session = try Session.open(allocator, blocking_io.io(), made.root);
    defer session.deinit();
    try session.loadDefaultScene();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, made.root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());
    defer session.setRenderer(null);
    const ops = session.ops();
    try ops.setPlayState(.playing);

    // What a host writes down, tick by tick; the gunner sees half a second back.
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    history.fair = .{ .cover_ticks = 12, .snapshot_interval = 2 };
    history.setLags(&.{ 0, 120 });
    const runs = [_]struct { name: []const u8, to: f32 }{ .{ .name = "Runner", .to = -3 }, .{ .name = "Hider", .to = 4 }, .{ .name = "Guard", .to = 14 } };
    for (0..60) |tick| {
        if (tick == 40) {
            for (runs) |run| session.world.getComponentMut(session.findEntityByName(run.name).?, components.Transform).?.position[0] = run.to;
        }
        try ops.step(1);
        try history.record(&session.world, null, tick);
        session.actions.shots.now = tick;
    }
    history.log = &session.actions.shots;
    var asked = (try Judge.open(&history, &session.world, session.physics, 2)).?;
    const from = math.vec3(0, 0.9, 5);
    // At two of them where the gunner has them, at the third where it is.
    const aims = [_]math.Vec{ math.vec3(-7, 0.9, -3), math.vec3(0, 0.9, -5), math.vec3(14, 0.9, -3) };
    for (aims) |aim| _ = asked.cast(from, aim - from, 30, 0, .{});
    try std.testing.expectEqual(shot_log.Tally{ .looked_back = 1, .covered = 1, .elsewhere = 1 }, session.actions.shots.tally);

    var images: [2]png.Image = undefined;
    for ([_]api.DebugDraw{ .{ .shots = true }, .{} }, &images) |debug, *image| {
        const path = ".zigame/screenshots/shots.png";
        try ops.screenshot(.{ .path = path, .width = 960, .height = 540, .debug_draw = debug });
        const bytes = try session.project.readFile(allocator, path, 64 << 20);
        defer allocator.free(bytes);
        image.* = try png.decode(allocator, bytes);
    }
    defer for (&images) |*image| image.deinit(allocator);
    const colors = [_][4]f32{ net_layers.hit_color, net_layers.covered_color, net_layers.elsewhere_shot_color, net_layers.stood_color };
    var with: [colors.len]usize = undefined;
    var without: [colors.len]usize = undefined;
    for (colors, &with, &without) |color, *lit, *plain| {
        lit.* = pixelsOf(images[0], color);
        plain.* = pixelsOf(images[1], color);
    }
    std.debug.print("pixels of a hit, a spared one, one that was elsewhere, where they stood: {any} with the layer, {any} without\n", .{ with, without });
    for (with, without) |lit, plain| try expect(lit > plain + 15);
}
