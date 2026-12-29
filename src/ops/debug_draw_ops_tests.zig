//! `get_debug_draw` / `set_debug_draw` and the screenshot's `debug_draw`:
//! which layers are on is
//! session state, the screenshot draws them unless it names its own, and no
//! other render ever does. So is the view of what a picture costs, which only
//! a screenshot that names one has.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const DebugDraw = api.DebugDraw;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }
};

/// A screenshot backend that renders nothing and remembers which debug-draw
/// layers and which view the session asked each render for — what the real
/// backends read.
const LayerRecorder = struct {
    seen: std.ArrayList(DebugDraw) = .empty,
    views: std.ArrayList(api.DebugView) = .empty,
    /// Whether each has the light that a window shows, which lacks some here (`Session.window_light`).
    takes: std.ArrayList(bool) = .empty,
    /// The next render fails.
    fails: bool = false,

    fn deinit(self: *LayerRecorder) void {
        self.seen.deinit(allocator);
        self.views.deinit(allocator);
        self.takes.deinit(allocator);
    }

    fn note(self: *LayerRecorder, session: *Session) !void {
        try self.seen.append(allocator, session.render_debug_draw);
        try self.views.append(allocator, session.render_view);
        try self.takes.append(allocator, session.window_light.takes);
        session.window_light.lacks = session.window_light.takes;
        if (session.render_view_seen) |out| out.* = .{ .view = session.render_view, .empty = self.views.items.len };
        if (self.fails) return error.RenderFailed;
    }

    fn renderer(self: *LayerRecorder) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderSession = renderSession, .renderPose = renderPose };

    fn blank(gpa: std.mem.Allocator, width: u32, height: u32) ![]u8 {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return pixels;
    }

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const @import("../ecs/world.zig").World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = ctx;
        _ = world;
        _ = camera;
        _ = time;
        return blank(gpa, width, height);
    }

    fn renderSession(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, camera: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        _ = camera;
        const self: *LayerRecorder = @ptrCast(@alignCast(ctx));
        try self.note(session);
        return blank(gpa, width, height);
    }

    fn renderPose(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        _ = pose;
        const self: *LayerRecorder = @ptrCast(@alignCast(ctx));
        try self.note(session);
        return blank(gpa, width, height);
    }
};

test "debug draw starts off, and set turns layers on and off over what is on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(!(try fixture.ops().getDebugDraw()).any());

    const colliders = try fixture.ops().setDebugDraw(.{ .show = .{ .colliders = true } });
    try expect(colliders.eql(.{ .colliders = true }));
    // Showing one more keeps the first: the agent turning contacts on does not
    // switch off what the person had on.
    const both = try fixture.ops().setDebugDraw(.{ .show = .{ .contacts = true } });
    try expect(both.eql(.{ .colliders = true, .contacts = true }));
    const hidden = try fixture.ops().setDebugDraw(.{ .hide = .{ .colliders = true } });
    try expect(hidden.eql(.{ .contacts = true }));
    // `only` replaces the whole set, and then show / hide apply.
    const replaced = try fixture.ops().setDebugDraw(.{ .only = .{ .triggers = true, .frustum = true }, .hide = .{ .frustum = true } });
    try expect(replaced.eql(.{ .triggers = true }));
    try expect((try fixture.ops().setDebugDraw(.{ .only = DebugDraw.all })).eql(DebugDraw.all));
    try expect(!(try fixture.ops().setDebugDraw(.{ .only = .{} })).any());
}

test "debug draw is the view's, not the game's: no file changes, and Stop and a scene load keep it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const manifest_before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest_before);
    const scene_before = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(scene_before);

    _ = try fixture.ops().setDebugDraw(.{ .show = .{ .colliders = true, .contacts = true } });
    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(Session.fixed_dt);
    try expect(fixture.session.debug_draw.colliders);
    try fixture.ops().setPlayState(.stopped);
    try fixture.ops().loadScene("scenes/main.json");
    try expect((try fixture.ops().getDebugDraw()).eql(.{ .colliders = true, .contacts = true }));

    const manifest_after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest_after);
    const scene_after = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(scene_after);
    try std.testing.expectEqualStrings(manifest_before, manifest_after);
    try std.testing.expectEqualStrings(scene_before, scene_after);
}

test "a screenshot draws the person's layers unless it names its own, and no other render draws any" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: LayerRecorder = .{};
    defer recorder.deinit();
    fixture.session.setRenderer(recorder.renderer());
    defer fixture.session.setRenderer(null);
    const path = ".zigame/screenshots/debug.png";

    // Nothing on, nothing asked: nothing drawn (every host as it was).
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8 });
    // The person turned colliders on: a plain screenshot sees what they see.
    _ = try fixture.ops().setDebugDraw(.{ .show = .{ .colliders = true } });
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8 });
    // The request names its own set: that one, whatever the person has on…
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8, .debug_draw = .{ .contacts = true, .triggers = true } });
    // …including none at all.
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8, .debug_draw = .{} });
    // A saved camera view is a screenshot too.
    try fixture.ops().setCameraBookmark("{\"slot\":1,\"name\":\"Up\",\"position\":[0,10,0],\"pitch\":-90}");
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8, .bookmark = "1", .debug_draw = .{ .frustum = true } });

    try expectEqual(@as(usize, 5), recorder.seen.items.len);
    try expect(!recorder.seen.items[0].any());
    try expect(recorder.seen.items[1].eql(.{ .colliders = true }));
    try expect(recorder.seen.items[2].eql(.{ .contacts = true, .triggers = true }));
    try expect(!recorder.seen.items[3].any());
    try expect(recorder.seen.items[4].eql(.{ .frustum = true }));

    // The render is over: nothing is left asking for lines, and a probe — which
    // renders the same way — measures the game's picture and never the lines.
    try expect(!fixture.session.render_debug_draw.any());
    _ = try fixture.ops().probePixels(.{ .render_width = 8, .render_height = 8 });
    try expectEqual(@as(usize, 6), recorder.seen.items.len);
    try expect(!recorder.seen.items[5].any());
    // The person's own set is untouched by any of it.
    try expect((try fixture.ops().getDebugDraw()).eql(.{ .colliders = true }));
}

test "a view of what the picture costs is the editor's: asking changes nothing, Stop and a scene load keep it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    try expectEqual(api.DebugView.none, try ops.debugView(null));
    try expectEqual(api.DebugView.lights, try ops.debugView(.lights));
    try expectEqual(api.DebugView.lights, try ops.debugView(null));
    try ops.setPlayState(.playing);
    fixture.session.tick(Session.fixed_dt);
    try ops.setPlayState(.stopped);
    try ops.loadScene("scenes/main.json");
    try expectEqual(api.DebugView.lights, try ops.debugView(null));
    // The layers are another thing.
    try expect(!(try ops.getDebugDraw()).any());
    try expectEqual(api.DebugView.none, try ops.debugView(.none));
}

test "a screenshot is of the game unless it names a view, and what it asked for is over with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: LayerRecorder = .{};
    defer recorder.deinit();
    const session = fixture.session;
    session.setRenderer(recorder.renderer());
    defer session.setRenderer(null);
    const path = ".zigame/screenshots/view.png";

    // The agent looks at the game while somebody has a view on.
    _ = try fixture.ops().debugView(.overdraw);
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8 });
    var seen: api.DebugViewSeen = .{};
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8, .view = .shadows, .seen = &seen });
    try expectEqual(api.DebugView.shadows, seen.view);
    try expectEqual(@as(u64, 2), seen.empty);
    try expect(session.render_view_seen == null);
    // Also of a saved camera view, and with nobody to tell what it says.
    try fixture.ops().setCameraBookmark("{\"slot\":1,\"name\":\"Up\",\"position\":[0,10,0],\"pitch\":-90}");
    try fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8, .bookmark = "1", .view = .detail });
    // A render that fails leaves nothing behind for the next either.
    recorder.fails = true;
    try std.testing.expectError(error.RenderFailed, fixture.ops().screenshot(.{ .path = path, .width = 8, .height = 8, .view = .hidden, .seen = &seen }));
    recorder.fails = false;
    try expectEqual(api.DebugView.none, session.render_view);
    try expect(session.render_view_seen == null);
    _ = try fixture.ops().probePixels(.{ .render_width = 8, .render_height = 8 });
    try std.testing.expectEqualSlices(api.DebugView, &.{ .none, .shadows, .detail, .hidden, .none }, recorder.views.items);
    try expectEqual(api.DebugView.overdraw, try fixture.ops().debugView(null));
}

test "a picture has only the light that the window shows for whoever wants to hear of it, and waits for all of it otherwise" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: LayerRecorder = .{};
    defer recorder.deinit();
    const session = fixture.session;
    session.setRenderer(recorder.renderer());
    defer session.setRenderer(null);
    const shot: api.ScreenshotRequest = .{ .path = ".zigame/screenshots/light.png", .width = 8, .height = 8 };
    var lacks: [4]bool = @splat(false);
    var asks = shot;
    asks.lacks_light = &lacks[0];
    try fixture.ops().screenshot(asks);
    // A golden picture, a film and the command line take no less than all.
    try fixture.ops().screenshot(shot);
    _ = try fixture.ops().probePixels(.{ .render_width = 8, .render_height = 8, .lacks_light = &lacks[1] });
    _ = try fixture.ops().probePixels(.{ .render_width = 8, .render_height = 8 });
    const captured = try fixture.ops().capture(allocator, .{ .out = ".zigame/captures/light.png", .width = 8, .height = 8, .video = false, .lacks_light = &lacks[2] });
    defer {
        allocator.free(captured.path);
        allocator.free(captured.video_path);
    }
    // Also where the picture fails.
    recorder.fails = true;
    asks.lacks_light = &lacks[3];
    try std.testing.expectError(error.RenderFailed, fixture.ops().screenshot(asks));
    recorder.fails = false;
    try fixture.ops().screenshot(shot);
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, false, true, true, false }, recorder.takes.items);
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, &lacks);
    try expect(!session.window_light.takes and !session.window_light.lacks);
}

test "debug draw crosses threads through the session mailbox" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        set: ?DebugDraw = null,
        read: ?DebugDraw = null,
        view: ?api.DebugView = null,
        seen: api.DebugViewSeen = .{},
        failed: ?api.Error = null,

        fn run(self: *@This(), ops: api.Ops) void {
            defer self.finished.store(true, .release);
            self.set = ops.setDebugDraw(.{ .show = .{ .waypoints = true, .lights = true } }) catch |err| {
                self.failed = err;
                return;
            };
            self.read = ops.getDebugDraw() catch |err| {
                self.failed = err;
                return;
            };
            self.look(ops) catch |err| {
                self.failed = err;
            };
        }

        fn look(self: *@This(), ops: api.Ops) api.Error!void {
            _ = try ops.debugView(.textures);
            self.view = try ops.debugView(null);
            try ops.screenshot(.{ .path = ".zigame/screenshots/view.png", .width = 8, .height = 8, .view = .hidden, .seen = &self.seen });
        }
    };
    var recorder: LayerRecorder = .{};
    defer recorder.deinit();
    fixture.session.setRenderer(recorder.renderer());
    defer fixture.session.setRenderer(null);
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(worker.failed == null);
    try expect(worker.set.?.eql(.{ .waypoints = true, .lights = true }));
    try expect(worker.read.?.eql(.{ .waypoints = true, .lights = true }));
    try expectEqual(api.DebugView.textures, worker.view.?);
    try expectEqual(api.DebugView.hidden, worker.seen.view);
    // It landed on a person's session, which is what the preview reads.
    try expect(fixture.session.debug_draw.waypoints);
    try expectEqual(api.DebugView.textures, fixture.session.debug_view);
}

test "the screenshot and set_debug_draw descriptions name every layer and every view the agent can ask for" {
    // The agent learns the layer names from these two descriptions alone; a
    // layer added to `Toggles` without its name here is one it never asks for.
    const Toggles = @import("../debug_draw/toggles.zig").Toggles;
    for ([_][]const u8{ "screenshot", "set_debug_draw" }) |tool_name| {
        const description = for (api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, tool_name)) break if (std.mem.eql(u8, tool_name, "screenshot")) tool.input_schema else tool.description;
        } else return error.ToolMissing;
        inline for (@typeInfo(Toggles).@"struct".field_names) |layer| {
            if (std.mem.indexOf(u8, description, layer) == null) {
                std.debug.print("{s}'s description does not name the {s} layer\n", .{ tool_name, layer });
                return error.LayerNotNamed;
            }
        }
        for (std.enums.values(api.DebugView)) |view| {
            if (std.mem.indexOf(u8, description, @tagName(view)) == null) {
                std.debug.print("{s}'s description does not name the {t} view\n", .{ tool_name, view });
                return error.ViewNotNamed;
            }
        }
    }
}
