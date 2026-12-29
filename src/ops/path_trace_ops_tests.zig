//! The screenshot that follows light's paths (`ops/path_trace_ops.zig`): the one
//! render it asks for knows, nothing after it does, and a number of paths nobody
//! could wait for is refused.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

/// A screenshot backend that draws nothing and remembers what each render was asked.
const Recorder = struct {
    seen: [8]?u32 = @splat(null),
    count: usize = 0,

    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderSession = renderSession };

    fn renderer(self: *Recorder) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.NotSupported;
    }

    fn renderSession(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, _: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.seen[self.count] = if (session.render_path_traced) |wanted| wanted.samples else null;
        self.count += 1;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return pixels;
    }
};

test "path_trace_ops: a screenshot follows paths when it asks, and only that one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var recorder: Recorder = .{};
    session.setRenderer(recorder.renderer());
    defer session.setRenderer(null);

    const ops = session.ops();
    const path = ".zigame/screenshots/paths.png";
    try ops.screenshot(.{ .path = path, .width = 8, .height = 8, .path_traced = .{ .samples = 40 } });
    try ops.screenshot(.{ .path = path, .width = 8, .height = 8 });
    try expectEqual(@as(usize, 2), recorder.count);
    try expectEqual(@as(?u32, 40), recorder.seen[0]);
    try expectEqual(@as(?u32, null), recorder.seen[1]);
    for ([_]u32{ 0, api.PathTraced.most_samples + 1 }) |samples| {
        try std.testing.expectError(error.InvalidField, ops.screenshot(.{ .path = path, .width = 8, .height = 8, .path_traced = .{ .samples = samples } }));
    }
    // What a picture costs that nobody draws in a frame.
    try std.testing.expectError(error.InvalidField, ops.screenshot(.{ .path = path, .width = 8, .height = 8, .view = .overdraw, .path_traced = .{ .samples = 40 } }));
    try expectEqual(@as(usize, 2), recorder.count);
}
