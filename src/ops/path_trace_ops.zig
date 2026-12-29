//! `screenshot` with light's paths followed (docs/RENDERING.md → "Path
//! tracing"): the same op, whose one render makes its picture the slow way. In the
//! editor the agent's is made between the frames (`path_trace_background.zig`), from
//! a render that starts it and one that shows it.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const capture_ops = @import("capture_ops.zig");

const log = @import("../util/log.zig").scoped(.ops);

/// What the render of a path-traced picture does: all of it, or one end of a picture
/// whose paths are followed a little at a time (`Renderer.followPaths`).
pub const Part = enum { whole, start, end };

/// The `screenshot` op: `Session.ops()` calls it through the vtable.
pub fn opScreenshot(ctx: *anyopaque, request: api.ScreenshotRequest) api.Error!void {
    const wanted = request.path_traced orelse return capture_ops.opScreenshot(ctx, request);
    const session: *Session = @ptrCast(@alignCast(ctx));
    try check(session, request);
    ask(session, wanted, .whole);
    defer ask(session, null, .whole);
    return capture_ops.opScreenshot(ctx, request);
}

/// Refuse a path-traced `request` that nobody could wait for, or whose picture could
/// not be written at the end.
pub fn check(session: *Session, request: api.ScreenshotRequest) api.Error!void {
    const samples = request.path_traced.?.samples;
    if (samples == 0 or samples > api.PathTraced.most_samples) {
        log.err("screenshot: {d} paths a pixel: use 1 to {d}", .{ samples, api.PathTraced.most_samples });
        return error.InvalidField;
    }
    if (request.view != .none) {
        log.err("screenshot: the view `{t}` shows what the picture costs that the game draws: ask for it without paths", .{request.view});
        return error.InvalidField;
    }
    session.allocator.free(try capture_ops.screenshotPath(session, request));
}

/// Get the picture of `request`, which `check` let through, ready for
/// `Renderer.followPaths`.
pub fn start(session: *Session, request: api.ScreenshotRequest) api.Error!void {
    ask(session, request.path_traced, .start);
    defer ask(session, null, .whole);
    session.allocator.free(try capture_ops.screenshotPixels(session, request));
}

/// Write the picture `start` began, now that all of its paths are followed.
pub fn finish(session: *Session, request: api.ScreenshotRequest) api.Error!void {
    ask(session, request.path_traced, .end);
    defer ask(session, null, .whole);
    return capture_ops.opScreenshot(session, request);
}

/// What the renders from here on make of light's paths.
fn ask(session: *Session, wanted: ?api.PathTraced, part: Part) void {
    session.render_path_traced = wanted;
    session.render_path_part = part;
}

test {
    _ = @import("path_trace_ops_tests.zig");
}
