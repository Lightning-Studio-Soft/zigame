//! `screenshot` with light's paths followed (docs/RENDERING.md → "Path
//! tracing"): the same op, whose one render makes its picture the slow way.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const capture_ops = @import("capture_ops.zig");

const log = @import("../util/log.zig").scoped(.ops);

/// The `screenshot` op: `Session.ops()` calls it through the vtable.
pub fn opScreenshot(ctx: *anyopaque, request: api.ScreenshotRequest) api.Error!void {
    const wanted = request.path_traced orelse return capture_ops.opScreenshot(ctx, request);
    if (wanted.samples == 0 or wanted.samples > api.PathTraced.most_samples) {
        log.err("screenshot: {d} paths a pixel: use 1 to {d}", .{ wanted.samples, api.PathTraced.most_samples });
        return error.InvalidField;
    }
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.render_path_traced = wanted;
    defer session.render_path_traced = null;
    return capture_ops.opScreenshot(ctx, request);
}

test {
    _ = @import("path_trace_ops_tests.zig");
}
