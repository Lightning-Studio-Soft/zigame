//! `capture` without a GPU (docs/RENDERING.md → "Capture"): what the op
//! refuses and how — no renderer, a bad size, a bad rate, a path that leaves
//! the project, a still that is not a `.png` — and that a result frees clean.
//! The renders themselves are `gpu/capture_render_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const capture_ops = @import("capture_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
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
};

test "a session with no renderer answers NotSupported" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectError(error.NotSupported, fixture.session.ops().capture(allocator, .{ .out = "shot.png" }));
}

/// A renderer that never draws: enough to reach the argument checks.
const RefusingRenderer = struct {
    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const @import("../ecs/world.zig").World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.Refused;
    }
    const vtable = ops_mod.Renderer.VTable{ .render = render };
    var ctx: u8 = 0;
    fn renderer() ops_mod.Renderer {
        return .{ .ctx = @ptrCast(&ctx), .vtable = &vtable };
    }
};

test "a bad size, a bad rate, an escaping path and a still that is not a PNG are each InvalidField" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.session.setRenderer(RefusingRenderer.renderer());
    const ops = fixture.session.ops();
    try expectError(error.InvalidField, ops.capture(allocator, .{ .out = "shot.png", .width = 0 }));
    try expectError(error.InvalidField, ops.capture(allocator, .{ .out = "shot.png", .height = 9000 }));
    try expectError(error.InvalidField, ops.capture(allocator, .{ .out = "shot.png", .fps = 0 }));
    try expectError(error.InvalidField, ops.capture(allocator, .{ .out = "../shot.png" }));
    try expectError(error.InvalidField, ops.capture(allocator, .{ .out = "shot.jpg" }));
    try expectError(error.InvalidField, ops.capture(allocator, .{ .out = "" }));
    // A replay that is not there is NotFound, and the folder need not exist yet.
    try expectError(error.NotFound, ops.capture(allocator, .{ .out = "captures/x", .replay = "replays/none.replay" }));
    // A renderer that refuses to draw is a render failure, not a crash.
    try expectError(error.RenderFailed, ops.capture(allocator, .{ .out = "shot.png", .width = 8, .height = 8 }));
}

test "freeResult frees every slice a result owns" {
    const result = api.CaptureResult{
        .path = try allocator.dupe(u8, "x.png"),
        .frames = 1,
        .digests = try allocator.dupe(u64, &.{ 1, 2, 3 }),
        .diverged_frame = null,
        .expected_digest = null,
        .video = .not_asked,
        .video_path = try allocator.dupe(u8, ""),
    };
    capture_ops.freeResult(allocator, result);
    Session.freeCaptureResult(allocator, .{
        .path = try allocator.dupe(u8, "y"),
        .frames = 0,
        .digests = &.{},
        .diverged_frame = null,
        .expected_digest = null,
        .video = .no_ffmpeg,
        .video_path = try allocator.dupe(u8, ""),
    });
}
