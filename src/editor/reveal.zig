//! **Show a file in the person's file manager**: Explorer and Finder with the
//! file selected, and on Linux its folder (`xdg-open` cannot select).
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("../util/child_run.zig");
const blocking_io = @import("../util/blocking_io.zig");
const program_path = @import("../util/program_path.zig");
const log = @import("../util/log.zig").scoped(.preview);

/// **Where a reveal goes in a test**: the file manager belongs to the person
/// whose desktop the test runs on, so a test hands `show` one of these and
/// reads the path back.
pub const Recorder = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    pub fn path(self: *const Recorder) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn keep(self: *Recorder, shown: []const u8) void {
        self.len = @min(shown.len, self.buffer.len);
        @memcpy(self.buffer[0..self.len], shown[0..self.len]);
    }
};

/// Open the file manager on `path` (absolute). A test build without a
/// `recorder` does nothing.
pub fn show(path: []const u8, recorder: ?*Recorder) void {
    if (recorder) |kept| return kept.keep(path);
    if (builtin.is_test) return;
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{ "explorer.exe", "/select,", path },
        .macos => &.{ "open", "-R", path },
        else => &.{ "xdg-open", std.fs.path.dirname(path) orelse "." },
    };
    // The file manager from PATH, never from the working directory (which may
    // be the project: util/program_path.zig).
    const program = (program_path.find(std.heap.page_allocator, blocking_io.io(), argv[0]) catch null) orelse {
        log.warn("reveal {s}: {s} is not on PATH", .{ path, argv[0] });
        return;
    };
    defer std.heap.page_allocator.free(program);
    var resolved_buffer: [3][]const u8 = undefined;
    const resolved = resolved_buffer[0..argv.len];
    @memcpy(resolved, argv);
    resolved[0] = program;
    const finished = child_run.runUnheld(std.heap.page_allocator, blocking_io.io(), .{ .argv = resolved }) catch |err| {
        log.warn("reveal {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    std.heap.page_allocator.free(finished.stdout);
    std.heap.page_allocator.free(finished.stderr);
}
