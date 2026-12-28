//! The OS Pictures folder may be redirected or have a localized name.
const std = @import("std");
const sdl3 = @import("sdl3");
const builtin = @import("builtin");

/// Tests can supply their own recorder. They never get the real services.
pub const desktop: ?@import("../ops/photo_ops.zig").Desktop = if (builtin.is_test) null else .{ .pictures = pictures, .reveal = reveal };

fn pictures() ?[]const u8 {
    if (builtin.is_test) return null;
    const path = sdl3.filesystem.getUserFolder(.pictures) catch return null;
    return if (std.fs.path.isAbsolute(path)) path else null;
}

// Runs on the folder worker. A launcher can stay alive for the whole
// visit, so drain no pipes and reap it here, even on Linux.
fn reveal(io: std.Io, path: []const u8) bool {
    if (builtin.is_test) return false;
    const program = switch (builtin.os.tag) {
        .windows => "explorer.exe",
        .macos => "open",
        else => "xdg-open",
    };
    return revealWith(io, program, path);
}

/// Run the system launcher, or a stand-in that a test names.
pub fn revealWith(io: std.Io, program: []const u8, path: []const u8) bool {
    const allocator = std.heap.page_allocator;
    const resolved = (@import("../util/program_path.zig").find(allocator, io, program) catch null) orelse return false;
    defer allocator.free(resolved);
    var child = @import("../util/child_run.zig").start(io, .{
        .argv = &.{ resolved, path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return false;
    const term = child.wait(io) catch return false;
    // Explorer can return 1 when it hands the folder to a running instance.
    return term == .exited and (term.exited == 0 or (builtin.os.tag == .windows and term.exited == 1));
}
