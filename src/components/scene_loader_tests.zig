//! Tests for `SceneLoader`: the fade is real time, the volume filters, and the
//! request only ever leaves the tick once.
const std = @import("std");
const scene_loader_mod = @import("scene_loader.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const SceneLoader = scene_loader_mod.SceneLoader;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn exit(fixture: *support.Fixture, scene: []const u8, fade: f32) !support.Entity {
    const entity = try fixture.spawnAt("Exit", math.vec3(0, 0, 0));
    var loader = SceneLoader{ .fade = fade, .size = math.vec3(1, 1, 1) };
    @memcpy(loader.scene[0..scene.len], scene);
    loader.scene_len = @intCast(scene.len);
    try fixture.world.setComponent(entity, SceneLoader, loader);
    return entity;
}

test "walking in starts the fade, and the scene is asked for only at the end" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const door = try exit(&fixture, "scenes/win.json", 0.5);
    const player = try fixture.spawnTagged("Player", "player", math.vec3(-5, 0, 0));

    fixture.runSeconds(0.6);
    try expectEqualStrings("", fixture.requestedScene());
    try expect(!fixture.world.getComponent(door, SceneLoader).?.fading);

    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(0, 0, 0);
    fixture.runSeconds(0.2);
    try expect(fixture.world.getComponent(door, SceneLoader).?.fading);
    try expect(fixture.recorder.sawTopic("scene_loading"));
    try expectEqualStrings("", fixture.requestedScene());
    // Something for the screen to darken by.
    try expect(scene_loader_mod.fadeProgress(&fixture.world) > 0.2);

    fixture.runSeconds(0.4);
    try expectEqualStrings("scenes/win.json", fixture.requestedScene());
    // From the swap on the fade is the session's (it fades back IN), so the
    // loader lets go of it: nothing is left holding the picture dark.
    try expectEqual(@as(f32, 0), scene_loader_mod.fadeProgress(&fixture.world));
    try expectEqual(@as(f32, 0.5), fixture.scene_request.fade_in);
}

test "a fade of zero asks for the scene on the frame it is set off" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    _ = try exit(&fixture, "scenes/next.json", 0);
    _ = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));

    fixture.run(1);
    try expectEqualStrings("scenes/next.json", fixture.requestedScene());
}

test "load_now opens it with no volume at all, and clears itself" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const door = try exit(&fixture, "scenes/title.json", 0.2);
    fixture.world.getComponentMut(door, SceneLoader).?.on_enter = false;

    fixture.runSeconds(0.5);
    try expectEqualStrings("", fixture.requestedScene());

    fixture.world.getComponentMut(door, SceneLoader).?.load_now = true;
    fixture.run(1);
    try expect(!fixture.world.getComponent(door, SceneLoader).?.load_now);
    fixture.runSeconds(0.3);
    try expectEqualStrings("scenes/title.json", fixture.requestedScene());
}

test "a disabled loader, an empty scene and the wrong tag all do nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const off = try exit(&fixture, "scenes/no.json", 0);
    fixture.world.getComponentMut(off, SceneLoader).?.enabled = false;
    const nameless = try fixture.spawnAt("Nameless", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nameless, SceneLoader, .{ .fade = 0, .size = math.vec3(1, 1, 1) });
    _ = try fixture.spawnTagged("Enemy", "enemy", math.vec3(0, 0, 0));

    fixture.runSeconds(0.5);
    try expectEqualStrings("", fixture.requestedScene());
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 11), scene_loader_mod.fields.len);
    for (scene_loader_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(scene_loader_mod.meta.field("progress") == null);
    try expect(scene_loader_mod.meta.field("fading") == null);
}

// ─── D19: modes and the fade handed to the session ─────────────────────────

test "the fade out is stepped by the frame, never the clock: 30 frames of a 0.5 s fade is 1" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const door = try exit(&fixture, "scenes/level2.json", 0.5);
    fixture.world.getComponentMut(door, SceneLoader).?.on_enter = false;
    fixture.world.getComponentMut(door, SceneLoader).?.load_now = true;
    fixture.run(1); // the frame it is set off: progress 0
    var seen: [4]f32 = undefined;
    for (&seen, 0..) |*slot, index| {
        fixture.run(if (index == 0) 7 else 8);
        slot.* = scene_loader_mod.fadeProgress(&fixture.world);
    }
    // 7, 15, 23 and 31 frames of 1/60 s into a 0.5 s fade.
    try std.testing.expectApproxEqAbs(@as(f32, 7.0 / 30.0), seen[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 15.0 / 30.0), seen[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 23.0 / 30.0), seen[2], 1e-4);
    // …and the frame that reached 1 asked for the scene and let go.
    try expectEqual(@as(f32, 0), seen[3]);
    try expectEqualStrings("scenes/level2.json", fixture.requestedScene());
}

test "an additive door asks once, with its mode, fade in and colour, and disarms itself" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const door = try exit(&fixture, "scenes/level2.json", 0);
    {
        const loader = fixture.world.getComponentMut(door, SceneLoader).?;
        loader.mode = .additive;
        loader.fade_in = 0.75;
        loader.fade_color = .{ 1, 1, 1, 1 };
    }
    _ = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));
    fixture.run(1);
    const request = fixture.scene_request;
    try expectEqualStrings("scenes/level2.json", request.getPath());
    try expectEqual(@import("reactions.zig").SceneMode.additive, request.mode);
    try expectEqual(door, request.source);
    try expectEqual(@as(f32, 0.75), request.fade_in);
    try expectEqual(@as(f32, 1), request.fade_color[0]);
    // Still standing in the box: it does not fire again.
    fixture.scene_len = 0;
    fixture.run(10);
    try expectEqualStrings("", fixture.requestedScene());
    try expect(!fixture.world.getComponent(door, SceneLoader).?.enabled);
}

test "a swap door names itself as the scene to leave" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const door = try exit(&fixture, "scenes/level2.json", 0);
    fixture.world.getComponentMut(door, SceneLoader).?.mode = .swap;
    _ = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));
    fixture.run(1);
    try expectEqual(@import("reactions.zig").SceneMode.swap, fixture.scene_request.mode);
    try expectEqual(door, fixture.scene_request.source);
}
