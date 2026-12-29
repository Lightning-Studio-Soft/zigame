//! A driver that compiles a project's file for ever, for the tests of what is drawn over the whole picture
//! (`picture_shader.zig`): screen shaders and water of a project's own.
const std = @import("std");
const pipeline_share = @import("pipeline_share.zig");

/// Keeps such a file's compiler at work until a test lets it go.
pub const Slow = struct {
    const io = std.testing.io;
    var may_end: std.Io.Event = .unset;
    pub var begun: std.atomic.Value(u32) = .init(0);
    pub var on_the_window: std.atomic.Value(bool) = .init(false);
    var window: std.Thread.Id = undefined;

    fn hold(_: []const u8) void {
        if (std.Thread.getCurrentId() == window) {
            // What a frame compiles for itself is none of this, but for such a file's.
            if (pipeline_share.alone) on_the_window.store(true, .monotonic);
            return;
        }
        if (!pipeline_share.alone) return;
        _ = begun.fetchAdd(1, .monotonic);
        may_end.waitUncancelable(io);
    }

    pub fn begin() void {
        may_end = .unset;
        begun.store(0, .monotonic);
        on_the_window.store(false, .monotonic);
        window = std.Thread.getCurrentId();
        pipeline_share.before_compile = &hold;
    }

    /// Whether a thread has begun to compile such a file. It may still have to start, so this waits for it.
    pub fn hasBegun() !bool {
        return for (0..10_000) |_| {
            if (begun.load(.monotonic) > 0) break true;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else false;
    }

    pub fn end() void {
        may_end.set(io);
        pipeline_share.before_compile = null;
    }
};
