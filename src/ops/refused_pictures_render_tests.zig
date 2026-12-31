//! **A picture the graphics card refuses, through the ops** (docs/RENDERING.md → "GPU
//! errors"): refused once nobody notices, refused again it is an error that says what to
//! do, and neither moves the game on. A checkpoint is made either way. On a real device,
//! so it is named in `src/engine.zig`'s test block.
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const Session = @import("ops.zig").Session;
const picture_files = @import("../history/picture_files.zig");
const gpu_errors = @import("../gpu/gpu_errors.zig");
const headless = @import("../gpu/headless.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const png = @import("../image/png.zig");
const harness = @import("../harness/harness.zig");
const test_project = @import("../project/test_project.zig");
const log = @import("../util/log.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const all = std.math.maxInt(u32);

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    renderer: headless.SessionRenderer,

    /// A project with a cube that turns, in the history. It never moves: the session
    /// has the renderer's address.
    fn open(self: *Fixture) !void {
        const device = headless.sharedDevice() catch return error.SkipZigTest;
        gpu_errors.resetForTest();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        defer allocator.free(root);
        try test_project.createWithGit(root, "empty", "proj");
        self.session = try Session.openWith(allocator, std.testing.io, root, .{ .watch = false });
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        _ = try self.session.ops().spawn(.{ .name = "Turning", .components_json = "{\"Transform\":{\"position\":[0,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Spinner\":{\"degrees_per_second\":90}}" });
        try self.session.ops().saveScene("scenes/main.json");
        self.renderer = try headless.SessionRenderer.initOn(allocator, device, self.session.project.root);
        self.session.setRenderer(self.renderer.renderer());
        _ = self.session.pump();
    }

    fn close(self: *Fixture) void {
        gpu_errors.resetForTest();
        self.session.setRenderer(null);
        self.renderer.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// The same picture in both files.
    fn expectSame(self: *Fixture, left: []const u8, right: []const u8) !void {
        const files = [_]?[]u8{ self.file(left), self.file(right) };
        defer for (files) |file_of| if (file_of) |bytes| allocator.free(bytes);
        try expectSamePicture(files[0] orelse return error.NoPicture, files[1] orelse return error.NoPicture);
    }

    /// A project's file, or null when there is none. Caller frees.
    fn file(self: *Fixture, path: []const u8) ?[]u8 {
        return self.session.project.readFile(allocator, path, 1 << 24) catch null;
    }
};

fn expectSamePicture(left: []const u8, right: []const u8) !void {
    var one = try png.decode(allocator, left);
    defer one.deinit(allocator);
    var other = try png.decode(allocator, right);
    defer other.deinit(allocator);
    try reference_picture.expectSame(one.rgba, other.rgba);
}

test "a refused screenshot is taken again, or is an error that says what to do" {
    var fixture: Fixture = undefined;
    try fixture.open();
    defer fixture.close();
    const session = fixture.session;
    const digest = session.stateDigest();
    try session.ops().screenshot(.{ .path = "good.png", .width = 160, .height = 90 });

    gpu_errors.refuseForTest(0, 1);
    try session.ops().screenshot(.{ .path = "again.png", .width = 160, .height = 90 });
    try expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
    try fixture.expectSame("good.png", "again.png");

    gpu_errors.refuseForTest(0, all);
    try expectError(error.CardRefused, session.ops().screenshot(.{ .path = "none.png", .width = 160, .height = 90 }));
    var buffer: [512]u8 = undefined;
    try expect(std.mem.indexOf(u8, log.last.take(&buffer), picture_errors.refused) != null);
    try expectError(error.CardRefused, session.ops().capture(allocator, .{ .out = "none.png", .width = 160, .height = 90 }));
    try expectError(error.CardRefused, session.ops().probePixels(.{ .render_width = 160, .render_height = 90 }));
    try expect(fixture.file("none.png") == null);
    try expectEqual(digest, session.stateDigest());
}

test "a refused picture of a sequence is taken again: none is missing, and the game went on as recorded" {
    var fixture: Fixture = undefined;
    try fixture.open();
    defer fixture.close();
    const session = fixture.session;
    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = 1.0 / 60.0 });
    defer recording.deinit();
    try session.ops().setPlayState(.playing);
    for (0..8) |frame| {
        try recording.addDigest(@intCast(frame), session.stateDigest());
        try session.ops().step(1);
    }
    try session.ops().setPlayState(.stopped);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/turn.replay", text);
    const asked: api.CaptureRequest = .{ .out = "good", .replay = "replays/turn.replay", .width = 64, .height = 36, .fps = 60, .video = false };

    gpu_errors.refuseForTest(0, 0);
    const good = try session.ops().capture(allocator, asked);
    defer Session.freeCaptureResult(allocator, good);
    const half = gpu_errors.submitsForTest() / 2;

    var other = asked;
    other.out = "again";
    gpu_errors.refuseForTest(half, 1);
    const again = try session.ops().capture(allocator, other);
    defer Session.freeCaptureResult(allocator, again);
    try expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
    try expectEqual(good.frames, again.frames);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    try std.testing.expectEqualSlices(u64, good.digests, again.digests);
    for (1..good.frames + 1) |number| {
        var names: [2][32]u8 = undefined;
        try fixture.expectSame(
            try std.fmt.bufPrint(&names[0], "good/frame_{d:0>5}.png", .{number}),
            try std.fmt.bufPrint(&names[1], "again/frame_{d:0>5}.png", .{number}),
        );
    }

    other.out = "none";
    gpu_errors.refuseForTest(half, all);
    try expectError(error.CardRefused, session.ops().capture(allocator, other));
}

test "a checkpoint's refused picture is taken again, and refused twice the checkpoint is made without one" {
    var fixture: Fixture = undefined;
    try fixture.open();
    defer fixture.close();
    const session = fixture.session;
    var first: ?[]u8 = null;
    defer if (first) |bytes| allocator.free(bytes);
    for ([_]u32{ 0, 1, all }) |refused| {
        // Each crate stands in the one before: nobody sees that there are more.
        _ = try session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
        const made = try session.ops().checkpoint(allocator, .{ .summary = "a crate" });
        defer allocator.free(made.commit);
        gpu_errors.refuseForTest(0, refused);
        _ = session.pump();
        gpu_errors.refuseForTest(0, 0);
        var buffer: [64]u8 = undefined;
        const picture = fixture.file(picture_files.path(&buffer, made.commit));
        try expectEqual(refused != all, picture != null);
        if (picture) |bytes| if (first) |before| {
            defer allocator.free(bytes);
            try expectSamePicture(before, bytes);
        } else {
            first = bytes;
        };
        var history = try session.ops().history(allocator, .{ .limit = 1 });
        defer history.deinit();
        try std.testing.expectEqualStrings(made.commit, history.checkpoints[0].id);
    }
}
