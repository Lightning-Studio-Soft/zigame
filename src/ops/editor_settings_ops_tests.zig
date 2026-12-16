//! The ops behind `project.json` → `editor`: the gizmo's snapping steps
//! (`get_snap_settings` / `set_snap_settings`). docs/PROJECT_FORMAT.md →
//! "`editor`". Every door — the `/settings` sheet, `zigame snap` and the MCP
//! tools — is one of these two calls, so this is where their rules are pinned.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const editor_settings = @import("../project/editor_settings.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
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

    fn file(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, "project.json", 1 << 20);
    }

    fn snap(self: *Fixture) !editor_settings.Snap {
        const json = try self.ops().getSnapSettings(allocator);
        defer allocator.free(json);
        const parsed = try std.json.parseFromSlice(editor_settings.Snap, allocator, json, .{});
        defer parsed.deinit();
        return parsed.value;
    }
};

test "snap settings read as the defaults in a project that never set them" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try expectEqual(editor_settings.Snap{}, try fixture.snap());
}

test "a partial snap patch lands in project.json, the live manifest and a reopened project" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    // Something the engine does not know about in the same block must survive.
    try fixture.session.project.setManifestKey(allocator, "editor", "{\"future\":{\"keep\":true}}");

    try fixture.ops().setSnapSettings("{\"grid\":0.25,\"angle_degrees\":45}");
    try expectEqual(editor_settings.Snap{ .grid = 0.25, .angle_degrees = 45 }, try fixture.snap());
    // The LIVE manifest, which is what the editor's gizmo reads every frame.
    try expectEqual(@as(f32, 0.25), editor_settings.snapOf(fixture.session.project.manifest().editor).grid);
    const saved = try fixture.file();
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"future\"") != null);
    try expect(std.mem.indexOf(u8, saved, "\"grid\": 0.25") != null);

    // A second patch keeps the first one's other field.
    try fixture.ops().setSnapSettings("{\"scale_step\":0.05}");
    try expectEqual(editor_settings.Snap{ .grid = 0.25, .angle_degrees = 45, .scale_step = 0.05 }, try fixture.snap());

    // Null resets one field to its default.
    try fixture.ops().setSnapSettings("{\"angle_degrees\":null}");
    try expectEqual(editor_settings.Snap{ .grid = 0.25, .angle_degrees = 15, .scale_step = 0.05 }, try fixture.snap());

    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    try expectEqual(@as(f32, 0.05), editor_settings.snapOf(reopened.manifest().editor).scale_step);
}

test "an invalid snap patch changes neither the file nor the live steps" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.ops().setSnapSettings("{\"grid\":2}");
    const before = try fixture.file();
    defer allocator.free(before);
    for ([_][]const u8{
        "{\"grid\":0}",
        "{\"grid\":-0.5}",
        "{\"angle_degrees\":360}",
        "{\"scale_step\":\"tenth\"}",
        "{\"spacing\":1}",
        "[]",
        "{broken",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setSnapSettings(bad));
    const after = try fixture.file();
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expectEqual(@as(f32, 2), (try fixture.snap()).grid);
}

test "a hand-edited bad step never stops the project opening, and reads as its default" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    // What a person could type into project.json by hand.
    try fixture.session.project.setManifestKey(allocator, "editor", "{\"snap\":{\"grid\":\"wide\",\"angle_degrees\":30}}");
    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    try expectEqual(editor_settings.Snap{ .angle_degrees = 30 }, try fixture.snap());
}

test "snapping is an editor preference: it can be changed while the game is playing" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().setSnapSettings("{\"grid\":1}");
    try expectEqual(@as(f32, 1), (try fixture.snap()).grid);
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(f32, 1), (try fixture.snap()).grid);
}

test "snap settings from another thread go through the session mailbox" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        read: ?[]u8 = null,

        fn run(self: *@This(), ops: api.Ops) void {
            defer self.finished.store(true, .release);
            ops.setSnapSettings("{\"scale_step\":0.25}") catch |err| {
                self.failed = err;
                return;
            };
            self.read = ops.getSnapSettings(allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.read) |bytes| allocator.free(bytes);
    try expect(worker.failed == null);
    const parsed = try std.json.parseFromSlice(editor_settings.Snap, allocator, worker.read.?, .{});
    defer parsed.deinit();
    try expectEqual(@as(f32, 0.25), parsed.value.scale_step);
}

// ─── Camera bookmarks (`editor.cameras`) ─────────────────────────────────────

fn bookmarks(fixture: *Fixture, arena: std.mem.Allocator) ![]editor_settings.Bookmark {
    const json = try fixture.ops().listCameraBookmarks(arena);
    return std.json.parseFromSliceLeaky([]editor_settings.Bookmark, arena, json, .{});
}

test "a camera view saved through the op is in project.json, listed, and survives a reopen" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try expectEqual(@as(usize, 0), (try bookmarks(&fixture, arena.allocator())).len);

    try fixture.ops().setCameraBookmark("{\"slot\":2,\"name\":\"Tower\",\"position\":[0,10,20],\"look_at\":[0,0,0]}");
    const listed = try bookmarks(&fixture, arena.allocator());
    try expectEqual(@as(usize, 1), listed.len);
    try expectEqualStrings("Tower", listed[0].name);
    try std.testing.expectApproxEqAbs(@as(f32, -26.565), listed[0].pitch, 1e-2);
    const saved = try fixture.file();
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"cameras\"") != null);

    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    const list = editor_settings.bookmarksOf(reopened.manifest().editor);
    try expectEqualStrings("Tower", list.find("2").?.name);
}

test "a rename keeps the pose, and a taken name or a bad field changes nothing" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try fixture.ops().setCameraBookmark("{\"slot\":1,\"position\":[4,3,5],\"yaw\":40,\"pitch\":-20}");
    try fixture.ops().setCameraBookmark("{\"slot\":3,\"name\":\"Porch\",\"position\":[1,1.7,6]}");
    try fixture.ops().setCameraBookmark("{\"slot\":1,\"name\":\"Overview\"}");
    const listed = try bookmarks(&fixture, arena.allocator());
    try expectEqualStrings("Overview", listed[0].name);
    try expectEqual(@as(f32, 40), listed[0].yaw);
    try expectEqual([3]f32{ 4, 3, 5 }, listed[0].position);

    const before = try fixture.file();
    defer allocator.free(before);
    for ([_][]const u8{
        "{\"slot\":1,\"name\":\"porch\"}",
        "{\"slot\":4}",
        "{\"slot\":1,\"pitch\":-100}",
        "{\"slot\":1,\"name\":\"editor\"}",
        "{\"slot\":11,\"position\":[0,0,0]}",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setCameraBookmark(bad));
    const after = try fixture.file();
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

test "a view is removed by slot or by name, and the last one takes the key with it" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try fixture.ops().setSnapSettings("{\"grid\":2}");
    try fixture.ops().setCameraBookmark("{\"slot\":1,\"name\":\"Overview\",\"position\":[4,3,5]}");
    try fixture.ops().setCameraBookmark("{\"slot\":2,\"name\":\"Tower\",\"position\":[0,10,20]}");
    try fixture.ops().deleteCameraBookmark("tower");
    try expectEqual(@as(usize, 1), (try bookmarks(&fixture, arena.allocator())).len);
    try expectError(error.NotFound, fixture.ops().deleteCameraBookmark("Tower"));
    try fixture.ops().deleteCameraBookmark("1");
    try expectEqual(@as(usize, 0), (try bookmarks(&fixture, arena.allocator())).len);
    const saved = try fixture.file();
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"cameras\"") == null);
    // The snapping steps beside them were never touched.
    try expectEqual(@as(f32, 2), (try fixture.snap()).grid);
}

test "camera views can be saved while the game is playing, and through the mailbox" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        read: ?[]u8 = null,

        fn run(self: *@This(), ops: api.Ops) void {
            defer self.finished.store(true, .release);
            ops.setCameraBookmark("{\"slot\":5,\"name\":\"From afar\",\"position\":[0,30,30],\"look_at\":[0,0,0]}") catch |err| {
                self.failed = err;
                return;
            };
            self.read = ops.listCameraBookmarks(allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.read) |bytes| allocator.free(bytes);
    try expect(worker.failed == null);
    try expect(std.mem.indexOf(u8, worker.read.?, "From afar") != null);
}

/// A screenshot backend that renders nothing and remembers the pose it was
/// asked for — enough to prove `screenshot` resolves a bookmark without a GPU.
const PoseRecorder = struct {
    pose: ?api.CameraPose = null,
    plain_renders: usize = 0,
    poses: bool = true,

    fn renderer(self: *PoseRecorder) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = if (self.poses) &with_poses else &without_poses };
    }

    const with_poses = ops_mod.Renderer.VTable{ .render = render, .renderPose = renderPose };
    const without_poses = ops_mod.Renderer.VTable{ .render = render };

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const @import("../ecs/world.zig").World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = world;
        _ = camera;
        _ = time;
        const self: *PoseRecorder = @ptrCast(@alignCast(ctx));
        self.plain_renders += 1;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return pixels;
    }

    fn renderPose(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        _ = session;
        const self: *PoseRecorder = @ptrCast(@alignCast(ctx));
        self.pose = pose;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return pixels;
    }
};

test "a screenshot from a bookmark renders the saved pose; a missing one is NotFound" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    var recorder: PoseRecorder = .{};
    fixture.session.setRenderer(recorder.renderer());
    try fixture.ops().setCameraBookmark("{\"slot\":4,\"name\":\"Map\",\"position\":[1,40,2],\"pitch\":-90,\"projection\":\"orthographic\",\"ortho_size\":12}");

    try fixture.ops().screenshot(.{ .path = ".zigame/screenshots/map.png", .width = 8, .height = 8, .bookmark = "map" });
    const pose = recorder.pose orelse return error.PoseNotRendered;
    try expectEqual([3]f32{ 1, 40, 2 }, pose.position);
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.forward[1], 1e-6);
    // Straight down with a real "up": -Z at yaw 0, never NaN.
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.up[2], 1e-6);
    try expect(pose.orthographic);
    try expectEqual(@as(f32, 12), pose.ortho_size);
    try expectEqual(@as(usize, 0), recorder.plain_renders);

    // By slot too.
    recorder.pose = null;
    try fixture.ops().screenshot(.{ .path = ".zigame/screenshots/map4.png", .width = 8, .height = 8, .bookmark = "4" });
    try expect(recorder.pose != null);

    try expectError(error.NotFound, fixture.ops().screenshot(.{ .path = ".zigame/screenshots/nope.png", .width = 8, .height = 8, .bookmark = "Tower" }));
    // Without a bookmark nothing changes: the plain camera path.
    try fixture.ops().screenshot(.{ .path = ".zigame/screenshots/plain.png", .width = 8, .height = 8 });
    try expectEqual(@as(usize, 1), recorder.plain_renders);

    // A backend with no door for a pose says so rather than drawing the wrong view.
    var plain: PoseRecorder = .{ .poses = false };
    fixture.session.setRenderer(plain.renderer());
    try expectError(error.NotSupported, fixture.ops().screenshot(.{ .path = ".zigame/screenshots/unsupported.png", .width = 8, .height = 8, .bookmark = "Map" }));
}
