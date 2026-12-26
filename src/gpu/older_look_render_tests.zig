//! A project without a `rendering.resolution` block goes on being drawn as zigame
//! 1.0 drew it, on a device (docs/RENDERING.md → "Render scale"): its motion blur
//! and its TAA follow the camera and whole meshes and nothing else, and a second
//! screenshot shows what a first one would. Its shadows and its glass stay 1.0's
//! too, until it turns their rows on (docs/PROJECT_FORMAT.md → "Behaviour").
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const scenes = @import("motion_scenes.zig");
const Yard = @import("yard_scene.zig").Yard;
const picture_error = @import("picture_error.zig");
const render_test_support = @import("render_test_support.zig");
const behaviour_ops = @import("../ops/behaviour_ops.zig");
const Session = @import("../ops/ops.zig").Session;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const width: u32 = 384;
const height: u32 = 216;

/// One frame the way the editor's preview draws it, seen from `by` metres aside.
fn windowFrame(renderer: *world_renderer.WorldRenderer, yard: *const Yard, target: *world_renderer.ColorTarget, by: f32) !void {
    const loading = renderer.assets.resolveEverything();
    defer renderer.assets.restoreLoading(loading);
    try renderer.renderWithSettings(&yard.world, aside(by).camera(), target, yard.seconds(), .{});
}

fn aside(by: f32) world_renderer.EntityCamera {
    return .lookingAt(math.vec3(-0.6 + by, 1.35, 5.4), math.vec3(0.05 + by * 0.8, 1.0, 0));
}

test "an older project's second screenshot is the picture it would be alone" {
    // Blur was measured from the screenshot before, however long ago that was and
    // wherever the camera stood then: the second one came out streaked.
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .alive = false, .post = .{ .motion_blur = 0.5 } });
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    renderer.film = false;
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    for ([_]f32{ 0, 1.5, 0.4 }) |stands_at| {
        // The game goes on in the window, and the camera comes to rest.
        for (0..4) |_| {
            yard.step();
            try windowFrame(&renderer, &yard, &target, stands_at);
        }
        const asked = try yard.drawFrom(aside(stands_at), &renderer, device, width, height, .{});
        defer allocator.free(asked);
        var other = yard.renderer(device);
        defer other.deinit();
        const alone = try yard.drawFrom(aside(stands_at), &other, device, width, height, .{});
        defer allocator.free(alone);
        const off = picture_error.rms(alone, asked);
        errdefer std.debug.print("\n[older project] a screenshot from {d} m aside is {d:.2} of 255 off the same one alone\n", .{ stands_at, off });
        try reference_picture.expectExact(device.repeats, alone, asked);
    }
}

test "an older project's motion blur follows whole meshes and the camera, as it did" {
    const device = try headless.sharedDevice();
    var changed: usize = 0;
    for (scenes.Mover.all) |mover| {
        var pictures: [2][]u8 = undefined;
        for (&pictures, [_]f32{ 0, 1 }) |*picture, shutter| {
            var scene = try scenes.Scene.init(mover, .{ .motion_blur = shutter });
            defer scene.deinit();
            scene.settings = .{};
            var renderer = scene.renderer(device);
            defer renderer.deinit();
            allocator.free(try scene.draw(&renderer, device, scene.camera()));
            try scene.step();
            picture.* = try scene.draw(&renderer, device, scene.camera());
            // Nothing newer was made for it.
            try std.testing.expect(renderer.velocity == null);
        }
        defer for (pictures) |picture| allocator.free(picture);
        const blurred = picture_error.rms(pictures[0], pictures[1]);
        const follows = mover == .body or mover == .outline;
        if ((blurred > 1) == follows) continue;
        changed += 1;
        std.debug.print("\n[older project, {t}] blur changes the picture by {d:.2} of 255\n", .{ mover, blurred });
    }
    try std.testing.expectEqual(@as(usize, 0), changed);
}

test "an older project's TAA looks for nothing without a surface" {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(.body, .{ .taa = true });
    defer scene.deinit();
    scene.settings = .{};
    const sprite = try scene.world.createNamedEntity("Sprite");
    try scene.world.setComponent(sprite, Transform, .{ .position = math.vec3(0, 0, 1) });
    try scene.world.setComponent(sprite, components.Sprite, .{});
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    for (0..3) |_| {
        allocator.free(try scene.draw(&renderer, device, scene.camera()));
        try scene.step();
    }
    try std.testing.expect(renderer.layer_change == null);
    try std.testing.expect(renderer.velocity == null);
}

/// Sunlight on a 5 cm wall, a lamp far behind it and a window pane, as a project of 1.0 has them in its files. `{s}` is how wide the sun is.
const old_scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","components":{"Transform":{"position":[2.6,2.4,4.2],"rotation":[-0.1883,0.2517,0.05,0.948]},"Camera":{"active":true,"far":100,"fov":50,"near":0.1}}},
    \\{"id":1,"name":"Ground","components":{"Transform":{"position":[0,-0.5,0],"scale":[30,1,30]},"MeshRenderer":{"mesh":"cube"},"Material":{"base_color":[0.7,0.7,0.7,1],"roughness":0.9}}},
    \\{"id":2,"name":"Wall","components":{"Transform":{"position":[-0.6,0.75,0],"scale":[0.05,1.5,2.4]},"MeshRenderer":{"mesh":"cube"},"Material":{"base_color":[0.7,0.4,0.3,1],"roughness":0.9}}},
    \\{"id":3,"name":"Pane","components":{"Transform":{"position":[1.8,0.5,-0.4],"scale":[0.02,1,1.6]},"MeshRenderer":{"mesh":"cube"},"Material":{"base_color":[1,1,1,1],"roughness":0.05,"transmission":1}}},
    \\{"id":4,"name":"Sun","components":{"Transform":{"position":[0,10,0],"rotation":[-0.1711,-0.6861,-0.1711,0.6861]},"Light":{"kind":"directional","intensity":2,"shadow_cascades":1,"shadow_distance":40,"shadow_softness":{s}}}},
    \\{"id":5,"name":"Lamp","components":{"Transform":{"position":[-9,2,0.4]},"Light":{"kind":"point","color":[1,0.7,0.3,1],"intensity":60,"range":25}}},
    \\{"id":6,"name":"Sky","components":{"Environment":{"sky":"gradient","shadow_quality":"medium"}}}
    \\]}
;

test "a project from 1.0 is drawn as 1.0 drew it, and its shadows and glass anew as soon as it asks for them" {
    // The recorded pictures are 1.0's own: made of these files by a zigame from before both rows.
    const device = try headless.sharedDevice();
    for ([_][]const u8{ "0", "1.5" }, [_][]const u8{ "from_1_0_shadows", "from_1_0_soft_shadows" }) |softness, name| {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var files = std.testing.tmpDir(.{});
        defer files.cleanup();
        try files.dir.createDirPath(std.testing.io, "scenes");
        try files.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = "{\n  \"name\": \"Old\",\n  \"engine\": \"1.0.0\",\n  \"default_scene\": \"scenes/main.json\"\n}\n" });
        try files.dir.writeFile(std.testing.io, .{ .sub_path = "scenes/main.json", .data = try std.mem.replaceOwned(u8, arena.allocator(), old_scene, "{s}", softness) });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try files.dir.realPath(std.testing.io, &buffer)];
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        var preview = try headless.SessionRenderer.initOn(allocator, device, root);
        defer preview.deinit();
        var pictures: [3][]u8 = undefined;
        for (&pictures, [_]?[]const u8{ null, "shadows_meet_casters", "glass_lets_light_in" }) |*picture, row| {
            if (row) |on| _ = try behaviour_ops.act(session, arena.allocator(), .{ .turn = on });
            const drawn = try preview.renderer().renderSession(allocator, session, .game, 320, 180);
            defer allocator.free(drawn);
            picture.* = try arena.allocator().dupe(u8, drawn);
        }
        try reference_picture.expect(.render, name, .{ .pixels = pictures[0], .width = 320, .height = 180 });
        for (pictures[0..2], pictures[1..]) |before, after| try std.testing.expect(render_test_support.differingBytes(before, after) > 1000);
    }
}
