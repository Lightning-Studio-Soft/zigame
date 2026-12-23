//! A view asked for as a screenshot (docs/RENDERING.md → "Views of what a
//! picture costs"), through the session as the tools and the command line ask:
//! the picture and its count agree, and nothing of it is in the next one.
const std = @import("std");
const dense_models = @import("../harness/dense_models.zig");
const png = @import("../image/png.zig");
const views = @import("../debug_draw/views.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;

const testing = std.testing;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const View = views.View;

const width = 160;
const height = 90;
const path = ".zigame/screenshots/view.png";

/// The game's picture, or a view's with what it says in `seen`.
fn shoot(scene: *Scene, view: View, seen: ?*views.Seen) !png.Image {
    try scene.session.ops().screenshot(.{ .path = path, .width = width, .height = height, .view = view, .seen = seen });
    const bytes = try scene.session.project.readFile(allocator, path, 1 << 24);
    defer allocator.free(bytes);
    return png.decode(allocator, bytes);
}

/// The step of `view` that has this colour, or a darker one of it (half as
/// bright at the least): how a surface that turns away is drawn.
fn stepOf(view: View, color: *const [3]u8) ?usize {
    for (view.steps(), 0..) |*step, index| {
        const brightest = std.mem.findMax(u8, &step.color);
        const light = @as(f32, @floatFromInt(color[brightest])) / @as(f32, @floatFromInt(step.color[brightest]));
        if (light < 0.49 or light > 1.01) continue;
        for (color, step.color) |found, full| {
            if (@abs(@as(f32, @floatFromInt(found)) - light * @as(f32, @floatFromInt(full))) > 1.5) break;
        } else return index;
    }
    return null;
}

fn statue() ![]u8 {
    for (dense_models.models) |entry| if (entry.family == .statue) return dense_models.glb(allocator, entry, 16);
    return error.NoStatue;
}

test "frame view reading: a screenshot of a view is that view and nothing over it, and the next one is the game's again" {
    var scene = try Scene.init();
    defer scene.deinit();
    const model = try statue();
    defer allocator.free(model);
    try scene.write("assets/statue.glb", model);
    _ = try scene.spawn("Statue", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/statue.glb\"}}");
    _ = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[9,1,9]},\"MeshRenderer\":{\"mesh\":\"plane\"}}");
    _ = try scene.spawn("Score", "{\"Label\":{\"text\":\"1,200\"}}");
    var before = try shoot(&scene, .none, null);
    defer before.deinit(allocator);
    const whole = scene.renderer.world.frameStats().triangles;

    for (View.all) |view| {
        errdefer std.debug.print("the {s} view\n", .{@tagName(view)});
        var seen: views.Seen = .{};
        var picture = try shoot(&scene, view, &seen);
        defer picture.deinit(allocator);
        try expectEqual(view, seen.view);
        try expectEqual(@as(u64, width * height), seen.drawn() + seen.empty);
        try expect(seen.drawn() > 0 and seen.empty > 0);

        // Every pixel has one of the view's colours, so the score is not over
        // it, and as many have each as it says.
        var counted: views.Seen = .{ .view = view };
        var at: usize = 0;
        while (at < picture.rgba.len) : (at += 4) {
            const color = picture.rgba[at..][0..3];
            if (std.mem.eql(u8, color, &views.empty_color)) {
                counted.empty += 1;
                continue;
            }
            counted.pixels[
                stepOf(view, color) orelse {
                    std.debug.print("{any} is none of its colours\n", .{color});
                    return error.AnotherColor;
                }
            ] += 1;
        }
        try expectEqual(seen.empty, counted.empty);
        try testing.expectEqualSlices(u64, &seen.pixels, &counted.pixels);

        var after = try shoot(&scene, .none, null);
        defer after.deinit(allocator);
        try testing.expectEqualSlices(u8, before.rgba, after.rgba);
        try expectEqual(whole, scene.renderer.world.frameStats().triangles);
        try expect(!scene.renderer.world.detail.on);
    }
}

test "frame view reading: a crowd's shadows are counted in the first picture asked for" {
    var scene = try Scene.init();
    defer scene.deinit();
    _ = try scene.spawn("Swarm", "{\"Transform\":{},\"Crowd\":{\"capacity\":64,\"spawn_at_start\":16,\"spawn_radius\":2,\"region_size\":32,\"cell_size\":2}}");
    try scene.session.ops().setPlayState(.playing);
    try scene.session.ops().step(2);
    var first: views.Seen = .{};
    var picture = try shoot(&scene, .shadows, &first);
    picture.deinit(allocator);
    try expect(first.sum > 0);
    var second: views.Seen = .{};
    picture = try shoot(&scene, .shadows, &second);
    picture.deinit(allocator);
    try expectEqual(first, second);
}

test "frame view reading: shadows of what stands still cost nothing in a picture asked for, however many lamps there are" {
    for ([_][]const u8{ "{}", "{\"shadow_lights\":40}" }) |weather| {
        var scene = try Scene.init();
        defer scene.deinit();
        _ = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[9,1,9]},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
        _ = try scene.spawn("Lamp", "{\"Transform\":{\"position\":[0,3,0]},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
        _ = try scene.spawn("Torch", "{\"Transform\":{\"position\":[1,3,0]},\"Light\":{\"kind\":\"spot\",\"cast_shadows\":true}}");
        try scene.session.ops().setComponent(.{ .entity = try scene.weather(), .component = "Environment", .fields_json = weather });
        for (0..2) |_| {
            // The game's own picture between two of them.
            var picture = try shoot(&scene, .none, null);
            picture.deinit(allocator);
            var seen: views.Seen = .{};
            picture = try shoot(&scene, .shadows, &seen);
            picture.deinit(allocator);
            try expect(seen.shadows_kept);
            try expectEqual(@as(f64, 0), seen.sum);
        }
    }
}

test "frame view reading: a picture that is drawn live keeps its own detail levels, in the middle of a change too" {
    var scene = try Scene.init();
    defer scene.deinit();
    const model = try statue();
    defer allocator.free(model);
    try scene.write("assets/statue.glb", model);
    const entity = try scene.spawn("Statue", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/statue.glb\"}}");
    const renderer = &scene.renderer.world;
    renderer.setAssetUse(.live);
    var target: world_renderer.ColorTarget = try .create(scene.device.device, width, height);
    defer target.deinit();
    const camera = world_renderer.gameCamera(&scene.session.world).camera();
    for (0..3) |_| try renderer.render(&scene.session.world, camera, &target, 0);
    // It steps back, and is between two levels.
    try scene.session.ops().setComponent(.{ .entity = entity, .component = "Transform", .fields_json = "{\"position\":[0,0,-14]}" });
    for (0..3) |_| try renderer.render(&scene.session.world, camera, &target, 0);
    const choices = &renderer.detail.choices;
    renderer.forgetKept();
    var kept = try choices.states.clone(allocator);
    defer kept.deinit(allocator);
    try expect(kept.count() > 0);
    const frame = choices.frame;
    const loads = renderer.assets.loads;

    for ([_]View{ .detail, .shadows, .overdraw }) |view| {
        errdefer std.debug.print("after the {s} view\n", .{@tagName(view)});
        var seen: views.Seen = .{};
        var picture = try shoot(&scene, view, &seen);
        picture.deinit(allocator);
        // A kept draw's level is in its own row until it is asked back.
        renderer.forgetKept();
        try expect(renderer.detail.on);
        try expectEqual(loads, renderer.assets.loads);
        try expectEqual(frame, choices.frame);
        try expectEqual(kept.count(), choices.states.count());
        var states = kept.iterator();
        while (states.next()) |state| try expectEqual(state.value_ptr.*, choices.states.get(state.key_ptr.*).?);
    }
}
