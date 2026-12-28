//! A picture on every checkpoint, against real `git` in a throwaway project
//! and a renderer that draws a flat shade: who gets one, how many renders that
//! costs, what it is taken from, and what an agent may name instead. The
//! pictures themselves are looked at in `editor/checkpoint_pictures_ui_tests.zig`.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const checkpoint_pictures = @import("checkpoint_pictures.zig");
const files = @import("../history/picture_files.zig");
const git_process = @import("../util/git_process.zig");
const png = @import("../image/png.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Answers a flat picture, and remembers what it was asked for.
const Shade = struct {
    renders: u32 = 0,
    shade: u8 = 0x40,
    camera: ?api.CameraChoice = null,
    pose: ?api.CameraPose = null,
    is_making: bool = false,

    const vtable: ops_mod.Renderer.VTable = .{ .render = render, .renderPose = renderPose, .isMaking = isMaking };

    fn isMaking(ctx: *anyopaque, _: *const World) bool {
        const self: *Shade = @ptrCast(@alignCast(ctx));
        return self.is_making;
    }

    fn fill(self: *Shade, into: std.mem.Allocator, width: u32, height: u32) ![]u8 {
        self.renders += 1;
        const pixels = try into.alloc(u8, @as(usize, width) * height * 4);
        for (pixels, 0..) |*byte, index| byte.* = if (index % 4 == 3) 255 else self.shade;
        return pixels;
    }

    fn render(ctx: *anyopaque, into: std.mem.Allocator, _: *const World, camera: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        const self: *Shade = @ptrCast(@alignCast(ctx));
        self.camera = camera;
        self.pose = null;
        return self.fill(into, width, height);
    }

    fn renderPose(ctx: *anyopaque, into: std.mem.Allocator, _: *Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        const self: *Shade = @ptrCast(@alignCast(ctx));
        self.camera = null;
        self.pose = pose;
        return self.fill(into, width, height);
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    shade: *Shade,

    fn init(with_renderer: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        try test_project.createWithGit(root, "empty", "proj");
        // Nothing watches the folder: a test says itself when the refs have
        // moved, and a watcher would sometimes have said it before.
        const session = try Session.openWith(allocator, std.testing.io, root, .{ .watch = false });
        errdefer session.deinit();
        try session.loadDefaultScene();
        const shade = try allocator.create(Shade);
        shade.* = .{};
        if (with_renderer) session.setRenderer(.{ .ctx = @ptrCast(shade), .vtable = &Shade.vtable });
        // The frames before any work, as an editor has: the first look at the scene.
        _ = session.pump();
        return .{ .tmp = tmp, .root = root, .session = session, .shade = shade };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.destroy(self.shade);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, relative: []const u8, data: []const u8) !void {
        const absolute = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(absolute);
        if (std.fs.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = data });
    }

    /// The picture of `sha` as it is on disk (caller frees), or null.
    fn picture(self: *Fixture, sha: []const u8) ?[]u8 {
        var buffer: [64]u8 = undefined;
        const absolute = std.fs.path.join(allocator, &.{ self.root, files.path(&buffer, sha) }) catch return null;
        defer allocator.free(absolute);
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, allocator, .limited(1 << 20)) catch null;
    }

    /// The shade the picture of `sha` was drawn in, or null when it has none.
    fn shadeOf(self: *Fixture, sha: []const u8) !?u8 {
        const bytes = self.picture(sha) orelse return null;
        defer allocator.free(bytes);
        var image = try png.decode(allocator, bytes);
        defer image.deinit(allocator);
        try expectEqual(files.width, image.width);
        try expectEqual(files.height, image.height);
        return image.rgba[(files.height / 2 * files.width + files.width / 2) * 4];
    }

    fn spawn(self: *Fixture, name: []const u8, at: [3]f32) !void {
        var buffer: [256]u8 = undefined;
        const components = try std.fmt.bufPrint(&buffer, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"MeshRenderer\":{{\"mesh\":\"cube\"}}}}", .{ at[0], at[1], at[2] });
        _ = try self.session.ops().spawn(.{ .name = name, .components_json = components });
    }

    /// One checkpoint's sha; the caller frees it.
    fn checkpoint(self: *Fixture, summary: []const u8) ![]const u8 {
        return (try self.session.ops().checkpoint(allocator, .{ .summary = summary })).commit;
    }
};

/// The game's camera of these tests: at the origin's front, looking down -Z.
fn placeCamera(session: *Session) !void {
    const world = &session.world;
    if (@import("../components/camera.zig").activeEntity(world)) |entity| try session.ops().destroy(entity);
    _ = try session.ops().spawn(.{ .name = "Eye", .components_json = "{\"Transform\":{\"position\":[0,0,10]},\"Camera\":{}}" });
}

test "every checkpoint gets a picture, and the ones made in one frame share a render" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    var shas: [3][]const u8 = undefined;
    for (&shas, 0..) |*sha, index| {
        try fixture.spawn("Crate", .{ @floatFromInt(index), 0, 0 });
        sha.* = try fixture.checkpoint("a crate");
    }
    defer for (shas) |sha| allocator.free(sha);
    // The op itself renders nothing: git is all it costs.
    try expectEqual(@as(u32, 0), fixture.shade.renders);
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 1), fixture.shade.renders);
    for (shas) |sha| try expectEqual(@as(?u8, 0x40), try fixture.shadeOf(sha));
    // Nothing waits any more: the next frames are free.
    _ = fixture.session.pump();
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 1), fixture.shade.renders);
}

test "a picture waits for a shader that is being made, and no frame waits for the picture" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    fixture.shade.is_making = true;
    try fixture.spawn("Crate", .{ 0, 0, 0 });
    const sha = try fixture.checkpoint("a crate");
    defer allocator.free(sha);
    for (0..3) |_| _ = fixture.session.pump();
    try expectEqual(@as(u32, 0), fixture.shade.renders);
    fixture.shade.is_making = false;
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 1), fixture.shade.renders);
    try expectEqual(@as(?u8, 0x40), try fixture.shadeOf(sha));
}

test "a commit another process made gets one too, once the session hears of it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("notes.md", "by hand\n");
    try commitByHand(fixture.root);
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 0), fixture.shade.renders);
    // What the watcher does when the refs move (`onFileChanged`).
    fixture.session.history_changed +%= 1;
    _ = fixture.session.pump();
    const log = try fixture.session.ops().history(allocator, .{ .limit = 1 });
    defer log.deinit();
    try expectEqual(@as(?u8, 0x40), try fixture.shadeOf(log.checkpoints[0].id));
    // Told again about a HEAD that has one: nothing to do.
    fixture.session.history_changed +%= 1;
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 1), fixture.shade.renders);
}

fn commitByHand(root: []const u8) !void {
    for ([_][]const []const u8{
        &.{ "git", "add", "-A" },
        &.{ "git", "-c", "user.name=someone", "-c", "user.email=someone@localhost", "commit", "-q", "-m", "by hand" },
    }) |argv| {
        const result = try git_process.run(allocator, std.testing.io, root, argv);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try expect(result.term.success());
    }
}

test "a picture that shows nothing new writes the last one's bytes again" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("notes.md", "one\n");
    const first = try fixture.checkpoint("a note");
    defer allocator.free(first);
    _ = fixture.session.pump();
    const encoded = fixture.session.pictures.last_file.ptr;
    try fixture.write("notes.md", "two\n");
    const second = try fixture.checkpoint("another note");
    defer allocator.free(second);
    _ = fixture.session.pump();
    try expect(encoded == fixture.session.pictures.last_file.ptr);
    const before = fixture.picture(first).?;
    defer allocator.free(before);
    const after = fixture.picture(second).?;
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "the game's camera takes it, unless the small edit is out of its sight" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const session = fixture.session;
    try placeCamera(session);
    try fixture.spawn("Seen", .{ 1, 0, 0 });
    allocator.free(try fixture.checkpoint("in front of the camera"));
    _ = session.pump();
    try expectEqual(@as(?api.CameraChoice, .game), fixture.shade.camera);

    // Behind the camera, far away: framed on it.
    try fixture.spawn("Beacon", .{ 240, 3, 180 });
    allocator.free(try fixture.checkpoint("a beacon far off"));
    _ = session.pump();
    const pose = fixture.shade.pose orelse return error.NotFramed;
    const toward = [3]f32{ 240 - pose.position[0], 3 - pose.position[1], 180 - pose.position[2] };
    const distance = @sqrt(toward[0] * toward[0] + toward[1] * toward[1] + toward[2] * toward[2]);
    try expect(distance > 1 and distance < 10);
    const along = (toward[0] * pose.forward[0] + toward[1] * pose.forward[1] + toward[2] * pose.forward[2]) / distance;
    try std.testing.expectApproxEqAbs(@as(f32, 1), along, 1e-3);
    // The camera looks down a little, and its up is square to that.
    try expect(pose.forward[1] < 0);
    const lean = pose.up[0] * pose.forward[0] + pose.up[1] * pose.forward[1] + pose.up[2] * pose.forward[2];
    try std.testing.expectApproxEqAbs(@as(f32, 0), lean, 1e-5);

    // An edit nobody can see (a note) is not about the beacon any more.
    try fixture.write("notes.md", "one\n");
    allocator.free(try fixture.checkpoint("a note"));
    _ = session.pump();
    try expectEqual(@as(?api.CameraChoice, .game), fixture.shade.camera);

    // Many things at once are a new scene, not a small edit.
    for (0..20) |index| try fixture.spawn("Pillar", .{ 300 + @as(f32, @floatFromInt(index)), 0, 300 });
    allocator.free(try fixture.checkpoint("a colonnade"));
    _ = session.pump();
    try expectEqual(@as(?api.CameraChoice, .game), fixture.shade.camera);
}

test "a scene with no camera is shown whole" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const session = fixture.session;
    try placeCamera(session);
    if (@import("../components/camera.zig").activeEntity(&session.world)) |entity| try session.ops().destroy(entity);
    for (0..14) |index| try fixture.spawn("Pillar", .{ 100 + @as(f32, @floatFromInt(index)) * 2, 0, 0 });
    allocator.free(try fixture.checkpoint("no camera yet"));
    _ = session.pump();
    try expect(fixture.shade.pose != null);
}

test "while the game plays, the picture is the camera on screen" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    try fixture.write("notes.md", "one\n");
    allocator.free(try fixture.checkpoint("while playing"));
    _ = session.pump();
    try expectEqual(@as(?api.CameraChoice, .game), fixture.shade.camera);
    // The person watches the running game from the editor's camera.
    session.host_camera = .editor;
    try fixture.write("notes.md", "two\n");
    allocator.free(try fixture.checkpoint("watched from the side"));
    _ = session.pump();
    try expectEqual(@as(?api.CameraChoice, .editor), fixture.shade.camera);
    try session.ops().setPlayState(.stopped);
}

/// A PNG of one shade, 16:9, for a screenshot already taken.
fn screenshot(fixture: *Fixture, path: []const u8, shade: u8) !void {
    const pixels = try allocator.alloc(u8, 640 * 360 * 4);
    defer allocator.free(pixels);
    for (pixels, 0..) |*byte, index| byte.* = if (index % 4 == 3) 255 else shade;
    const encoded = try png.encodeRgbaOptions(allocator, 640, 360, pixels, .{ .compression = .fastest });
    defer allocator.free(encoded);
    try fixture.write(path, encoded);
}

test "the agent's own screenshot is the picture, with or without a GPU" {
    for ([_]bool{ true, false }) |with_renderer| {
        var fixture = try Fixture.init(with_renderer);
        defer fixture.deinit();
        try screenshot(&fixture, ".zigame/screenshots/door.png", 0x90);
        try fixture.spawn("Door", .{ 0, 0, 0 });
        const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "a door", .picture = ".zigame/screenshots/door.png" });
        defer allocator.free(made.commit);
        try expectEqual(api.CheckpointPicture.used, made.picture);
        _ = fixture.session.pump();
        try expectEqual(@as(?u8, 0x90), try fixture.shadeOf(made.commit));
        try expectEqual(@as(u32, 0), fixture.shade.renders);

        // Its tools checkpointed everything already: the picture is for the last one.
        try screenshot(&fixture, ".zigame/screenshots/open.png", 0xb0);
        const again = try fixture.session.ops().checkpoint(allocator, .{ .summary = "the door opens", .picture = ".zigame/screenshots/open.png" });
        defer allocator.free(again.commit);
        try expectEqual(@as(usize, 0), again.commit.len);
        try expectEqual(api.CheckpointPicture.used, again.picture);
        try expectEqual(@as(?u8, 0xb0), try fixture.shadeOf(made.commit));
    }
}

test "a picture that can't be used is said, and the checkpoint gets the engine's own" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("shots/broken.png", "not a picture");
    const cases = [_]struct { named: []const u8, answer: api.CheckpointPicture }{
        .{ .named = "shots/nowhere.png", .answer = .missing },
        .{ .named = "../../outside.png", .answer = .missing },
        .{ .named = "shots/broken.png", .answer = .unreadable },
        .{ .named = "Tower", .answer = .unknown_view },
    };
    for (cases, 0..) |case, index| {
        try fixture.spawn("Crate", .{ @floatFromInt(index), 0, 0 });
        const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "a crate", .picture = case.named });
        defer allocator.free(made.commit);
        try expectEqual(case.answer, made.picture);
        try expect(made.commit.len > 0 and made.picture.sentence().len > 0);
        _ = fixture.session.pump();
        try expectEqual(@as(?u8, 0x40), try fixture.shadeOf(made.commit));
    }
}

test "a camera by name: the game's, the editor's, or a saved view" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const session = fixture.session;
    for ([_]struct { named: []const u8, camera: api.CameraChoice }{ .{ .named = "editor", .camera = .editor }, .{ .named = "Game", .camera = .game } }) |case| {
        try fixture.spawn("Crate", .{ 0, 0, 0 });
        const made = try session.ops().checkpoint(allocator, .{ .summary = "a crate", .picture = case.named });
        defer allocator.free(made.commit);
        try expectEqual(api.CheckpointPicture.used, made.picture);
        _ = session.pump();
        try expectEqual(@as(?api.CameraChoice, case.camera), fixture.shade.camera);
    }
    var without = try Fixture.init(false);
    defer without.deinit();
    try without.spawn("Crate", .{ 0, 0, 0 });
    const made = try without.session.ops().checkpoint(allocator, .{ .summary = "a crate", .picture = "game" });
    defer allocator.free(made.commit);
    try expectEqual(api.CheckpointPicture.no_renderer, made.picture);
    _ = without.session.pump();
    try expectEqual(@as(?u8, null), try without.shadeOf(made.commit));
}

test "the oldest pictures go past the cap, a named version's never does" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.spawn("Crate", .{ 0, 0, 0 });
    const kept = try fixture.checkpoint("the one worth keeping");
    defer allocator.free(kept);
    _ = session.pump();
    allocator.free(try session.ops().saveVersion(allocator, .{ .name = "First playable" }));
    // A year of checkpoints after it.
    for (0..files.max_kept + 5) |index| {
        var name_buffer: [64]u8 = undefined;
        try fixture.write(try std.fmt.bufPrint(&name_buffer, files.folder ++ "/{d:0>7}.png", .{index}), "a picture");
    }
    checkpoint_pictures.prune(session);
    try expect((try fixture.shadeOf(kept)) != null);
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, fixture.root, .{});
    defer dir.close(std.testing.io);
    var folder = try dir.openDir(std.testing.io, files.folder, .{ .iterate = true });
    defer folder.close(std.testing.io);
    var remaining: usize = 0;
    var walker = folder.iterate();
    while (try walker.next(std.testing.io)) |_| remaining += 1;
    try expectEqual(files.max_kept, remaining);
}

test "a session that takes no pictures leaves none" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    fixture.session.pictures.enabled = false;
    try fixture.spawn("Crate", .{ 0, 0, 0 });
    const sha = try fixture.checkpoint("in a lane");
    defer allocator.free(sha);
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 0), fixture.shade.renders);
    try expectEqual(@as(?u8, null), try fixture.shadeOf(sha));
}
