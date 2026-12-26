//! Screens must reach the preview and the agent's screenshots, not only the game window.
const std = @import("std");
const ops = @import("../ops/ops.zig");
const headless = @import("../gpu/headless.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const first_use = @import("../gpu/first_use_render_tests.zig");
const pipeline_share = @import("../gpu/pipeline_share.zig");
const project_runtime = @import("project_runtime.zig");
const PreviewScene = @import("preview_scene.zig").PreviewScene;
const allocator = std.testing.allocator;

const red_screen =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"title","dim":0}}},
    \\{"id":1,"name":"Backdrop","parent":0,"components":{"Panel":{"color":"#ff0000","border_color":"none","radius":0,"padding":0,"safe_area":false,"anchor":"center","pivot":"center","size":[100,100],"width_mode":"percent","height_mode":"percent"}}}
    \\]}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "top_down_2d", "Screen preview", .{ .git = false });
        defer project.deinit();
        try project.writeFile("ui/title.json", red_screen);
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }
};

fn expectRed(pixels: []const u8) !void {
    const middle = (pixels.len / 8) * 4;
    try std.testing.expect(pixels[middle] > 245);
    try std.testing.expect(pixels[middle + 1] < 5);
    try std.testing.expect(pixels[middle + 2] < 5);
}

test "project rendering settings change preview and screenshot pixels while camera overrides keep priority" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const components = @import("../components/mod.zig");
    const cameras = fixture.session.world.entitiesWith(components.CameraComponent);
    try std.testing.expectEqual(@as(usize, 1), cameras.len);
    const camera = cameras[0];
    fixture.session.world.removeComponent(camera, components.PostProcess);
    var preview = PreviewScene.init(allocator, device.device, device.queue, device.instance, fixture.session);
    defer preview.deinit();
    preview.active_camera = .game;
    try preview.recreateTarget(320, 180);
    try preview.render();
    const original = try headless.readback(allocator, device.instance, device.device, device.queue, &preview.target.?);
    defer allocator.free(original);
    try fixture.session.ops().setRenderingSettings("{\"post_process\":{\"exposure\":2}}");
    try preview.render();
    const brighter = try headless.readback(allocator, device.instance, device.device, device.queue, &preview.target.?);
    defer allocator.free(brighter);
    try std.testing.expect(meanBrightness(brighter) > meanBrightness(original) + 3);

    var screenshot = try headless.SessionRenderer.initOn(allocator, device, fixture.session.project.root);
    defer screenshot.deinit();
    for ([_]ops.Renderer{ preview.sessionRenderer(), screenshot.renderer() }) |renderer| {
        try fixture.session.ops().setRenderingSettings("{\"post_process\":null}");
        const baseline = try renderer.renderSession(allocator, fixture.session, .game, 320, 180);
        defer allocator.free(baseline);
        try fixture.session.ops().setRenderingSettings("{\"post_process\":{\"exposure\":2}}");
        const changed = try renderer.renderSession(allocator, fixture.session, .game, 320, 180);
        defer allocator.free(changed);
        try std.testing.expect(meanBrightness(changed) > meanBrightness(baseline) + 3);
        try fixture.session.world.setComponent(camera, components.PostProcess, .{ .enabled = false, .exposure = 4 });
        const disabled = try renderer.renderSession(allocator, fixture.session, .game, 320, 180);
        defer allocator.free(disabled);
        try reference_picture.expectSame(baseline, disabled);
        try fixture.session.world.setComponent(camera, components.PostProcess, .{ .exposure = -2 });
        const override = try renderer.renderSession(allocator, fixture.session, .game, 320, 180);
        defer allocator.free(override);
        try std.testing.expect(meanBrightness(override) < meanBrightness(baseline) - 3);
        fixture.session.world.removeComponent(camera, components.PostProcess);
    }

    // A preview renderer may be asked to screenshot another session. Its
    // own session's saved settings must neither leak into that shot nor be replaced.
    var other = try Fixture.init();
    defer other.deinit();
    try other.session.ops().setRenderingSettings("{\"post_process\":{\"exposure\":-2}}");
    const other_shot = try preview.sessionRenderer().renderSession(allocator, other.session, .game, 320, 180);
    defer allocator.free(other_shot);
    try std.testing.expect(meanBrightness(other_shot) < meanBrightness(original) - 3);
    try preview.render();
    const own_again = try headless.readback(allocator, device.instance, device.device, device.queue, &preview.target.?);
    defer allocator.free(own_again);
    try reference_picture.expectSame(brighter, own_again);
}

fn meanBrightness(pixels: []const u8) f64 {
    var sum: f64 = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        for (0..3) |channel| sum += @floatFromInt(pixels[index + channel]);
    }
    return sum / @as(f64, @floatFromInt(pixels.len / 4 * 3));
}

test "preview screenshot backend honors the requested session and world" {
    const device = try headless.sharedDevice();
    var first = try Fixture.init();
    defer first.deinit();
    var second = try Fixture.init();
    defer second.deinit();
    try first.session.ops().showScreen(.{ .name = "title" });
    try second.session.ops().loadScene("ui/title.json");
    try second.session.ops().setComponent(.{ .entity = 1, .component = "Panel", .fields_json = "{\"color\":\"#00ff00\"}" });
    var preview = PreviewScene.init(allocator, device.device, device.queue, device.instance, first.session);
    defer preview.deinit();
    const other = try preview.sessionRenderer().renderSession(allocator, second.session, .game, 320, 180);
    defer allocator.free(other);
    const middle = (other.len / 8) * 4;
    try std.testing.expect(other[middle + 1] > 245);
    try std.testing.expect(other[middle] < 5);
}

/// A camera before a crate, which may lie under snow, and one nobody sees yet.
fn crateScene(snow: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{ "zigame_scene": 1, "entities": [
        \\  {{ "id": 0, "name": "Camera", "parent": null, "components": {{
        \\    "Transform": {{ "position": [0, 0, 4] }}, "Camera": {{ "active": true }} }} }},
        \\  {{ "id": 1, "name": "Crate", "parent": null, "components": {{
        \\    "Transform": {{ "position": [-0.7, 0, 0] }}, {s}
        \\    "MeshRenderer": {{ "mesh": "cube", "material": "#888888" }} }} }},
        \\  {{ "id": 2, "name": "Hidden", "parent": null, "components": {{
        \\    "Transform": {{ "position": [0.7, 0, 0] }}, {s}
        \\    "Material": {{ "tiling": "scattered" }},
        \\    "MeshRenderer": {{ "mesh": "cube", "material": "#888888", "visible": false }} }} }} ] }}
    , .{ snow, snow });
}

test "the preview's first scene is made whole before it is seen; one opened later holds a frame up only where the driver is slow" {
    for ([_]bool{ false, true }) |slow| for ([_]bool{ true, false }) |first| try openSnowy(slow, first);
}

/// Open the snowy crate, `first` of all or after a bare one. `slow` is a card
/// whose driver takes seconds for one pipeline, as Direct3D 12's does
/// (docs/RENDERING.md → "Spikes"): there a frame waits for what it draws with,
/// and for nothing else.
fn openSnowy(slow: bool, first: bool) !void {
    const components = @import("../components/mod.zig");
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const bare = try crateScene("");
    defer allocator.free(bare);
    const snowy = try crateScene("\"SurfaceWear\": { \"snow\": 0.5 },");
    defer allocator.free(snowy);
    try fixture.session.project.writeFile("scenes/bare.json", bare);
    try fixture.session.project.writeFile("scenes/snowy.json", snowy);

    var preview = PreviewScene.init(allocator, device.device, device.queue, device.instance, fixture.session);
    defer preview.deinit();
    preview.active_camera = .game;
    try preview.recreateTarget(320, 180);
    const pipeline = &preview.renderer.pipeline;
    if (slow) pipeline.sparing = true;
    // As the editor has it once a project is open.
    preview.renderer.setAssetLoading(project_runtime.preview_asset_loading);
    preview.renderer.warmUp();
    const builder = &pipeline.builder;
    if (!first) {
        try fixture.session.ops().loadScene("scenes/bare.json");
        preview.warm(true);
        try preview.render();
        try std.testing.expectEqual(0, builder.lacked);
        try first_use.hold(builder);
    }
    try fixture.session.ops().loadScene("scenes/snowy.json");
    if (first) preview.warm(true);
    const asked = pipeline_share.asked;
    const waited_for = builder.waited_for;
    try preview.render();
    if (!first) {
        // What the crate in sight is drawn through, or nothing on the frame's own
        // thread. For what the hidden one needs no card has it wait.
        const in_sight = @intFromBool(pipeline.sparing);
        try std.testing.expectEqual(asked + in_sight, pipeline_share.asked);
        try std.testing.expectEqual(waited_for + in_sight, builder.waited_for);
    }
    // Only the later one is bare at first, and not where the frame waited.
    try std.testing.expectEqual(!first and !pipeline.sparing, builder.lacked > 0);
    builder.finish();
    // What it hides was made with the rest.
    const world = &fixture.session.world;
    for (world.entitiesWith(components.MeshRenderer)) |entity| world.getComponentMut(entity, components.MeshRenderer).?.visible = true;
    const lacked = builder.lacked;
    try preview.render();
    try std.testing.expectEqual(lacked, builder.lacked);
    const shown = try headless.readback(allocator, device.instance, device.device, device.queue, &preview.target.?);
    defer allocator.free(shown);
    const still = try preview.sessionRenderer().renderSession(allocator, fixture.session, .game, 320, 180);
    defer allocator.free(still);
    try reference_picture.expectSame(still, shown);
}

test "shown screens and authored UI scenes are painted in the preview and its screenshots" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var preview = PreviewScene.init(allocator, device.device, device.queue, device.instance, fixture.session);
    defer preview.deinit();
    try preview.recreateTarget(320, 180);
    for ([_]bool{ false, true }) |editing| {
        if (editing) {
            try fixture.session.ops().loadScene("ui/title.json");
        } else {
            try fixture.session.ops().showScreen(.{ .name = "title" });
        }
        try preview.render();
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &preview.target.?);
        defer allocator.free(pixels);
        try expectRed(pixels);
        const shot = try preview.sessionRenderer().renderSession(allocator, fixture.session, .game, 640, 360);
        defer allocator.free(shot);
        try expectRed(shot);
        try std.testing.expectEqual(@as(u32, 320), fixture.session.ui_width);
        try std.testing.expectEqual(@as(u32, 180), fixture.session.ui_height);
    }
}

test "the headless screenshot and pixel probe include shown screens" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, fixture.session.project.root);
    defer renderer.deinit();
    fixture.session.setRenderer(renderer.renderer());
    try fixture.session.ops().showScreen(.{ .name = "title" });
    const measured = try fixture.session.ops().probePixels(.{ .x = 100, .y = 100, .width = 20, .height = 20 });
    try std.testing.expect(measured.red_mean > 0.96);
    try std.testing.expect(measured.green_mean < 0.02);
    try std.testing.expect(measured.blue_mean < 0.02);
}

test "opaque menus cover the game's Labels in preview and screenshots" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const label = try fixture.session.ops().spawn(.{ .name = "World HUD", .components_json =
        \\{"Label":{"text":"Behind the menu","anchor":"center","size":64,"color":[1,1,1,1]}}
    });
    try fixture.session.ops().showScreen(.{ .name = "title" });
    var preview = PreviewScene.init(allocator, device.device, device.queue, device.instance, fixture.session);
    defer preview.deinit();
    var headless_renderer = try headless.SessionRenderer.initOn(allocator, device, fixture.session.project.root);
    defer headless_renderer.deinit();
    for ([_]ops.Renderer{ preview.sessionRenderer(), headless_renderer.renderer() }) |renderer| {
        fixture.session.world.getComponentMut(label, @import("../components/mod.zig").Label).?.visible = true;
        const with_label = try renderer.renderSession(allocator, fixture.session, .game, 640, 360);
        defer allocator.free(with_label);
        fixture.session.world.getComponentMut(label, @import("../components/mod.zig").Label).?.visible = false;
        const without_label = try renderer.renderSession(allocator, fixture.session, .game, 640, 360);
        defer allocator.free(without_label);
        try reference_picture.expectSame(without_label, with_label);
    }
}

test "screen text paints wrapping, bold, outline and shadow instead of discarding those fields" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.ops().loadScene("ui/title.json");
    const text_entity = try fixture.session.ops().spawn(.{ .name = "Caption", .parent = 1, .components_json =
        \\{"Text":{"text":"Alpha beta gamma delta","anchor":"top_left","pivot":"top_left","offset":[40,40],"size":[180,180],"width_mode":"pixels","height_mode":"pixels","text_size":36,"color":"#ffffff","wrap":false}}
    });
    var preview = PreviewScene.init(allocator, device.device, device.queue, device.instance, fixture.session);
    defer preview.deinit();
    try std.testing.expect(preview.overlay != null);
    const plain = try preview.sessionRenderer().renderSession(allocator, fixture.session, .game, 640, 1080);
    defer allocator.free(plain);
    try fixture.session.ops().setComponent(.{ .entity = text_entity, .component = "Text", .fields_json = "{\"wrap\":true}" });
    const wrapped = try preview.sessionRenderer().renderSession(allocator, fixture.session, .game, 640, 1080);
    defer allocator.free(wrapped);
    if (std.mem.eql(u8, plain, wrapped)) {
        var bright: usize = 0;
        var p: usize = 0;
        while (p < plain.len) : (p += 4) {
            if (plain[p] > 200 and plain[p + 1] > 200 and plain[p + 2] > 200) bright += 1;
        }
        std.debug.print("text unchanged: {d} white pixels, entity {d}\n", .{ bright, text_entity });
    }
    try std.testing.expect(!std.mem.eql(u8, plain, wrapped));
    try fixture.session.ops().setComponent(.{ .entity = text_entity, .component = "Text", .fields_json = "{\"weight\":\"bold\"}" });
    const bold = try preview.sessionRenderer().renderSession(allocator, fixture.session, .game, 640, 1080);
    defer allocator.free(bold);
    try std.testing.expect(!std.mem.eql(u8, wrapped, bold));
    try fixture.session.ops().setComponent(.{ .entity = text_entity, .component = "Text", .fields_json = "{\"outline\":4,\"outline_color\":\"#0000ff\",\"shadow\":5}" });
    const styled = try preview.sessionRenderer().renderSession(allocator, fixture.session, .game, 640, 1080);
    defer allocator.free(styled);
    var blue: usize = 0;
    var index: usize = 0;
    while (index < styled.len) : (index += 4) {
        if (styled[index + 2] > 200 and styled[index] < 30 and styled[index + 1] < 30) blue += 1;
    }
    try std.testing.expect(blue > 100);
}
