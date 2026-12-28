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

fn reveal(path: []const u8) bool {
    if (builtin.is_test) return false;
    const program = switch (builtin.os.tag) {
        .windows => "explorer.exe",
        .macos => "open",
        else => "xdg-open",
    };
    const allocator = std.heap.page_allocator;
    const io = @import("../util/blocking_io.zig").io();
    const resolved = (@import("../util/program_path.zig").find(allocator, io, program) catch null) orelse return false;
    defer allocator.free(resolved);
    const result = @import("../util/child_run.zig").runUnheld(allocator, io, .{ .argv = &.{ resolved, path } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    // Explorer can return 1 when it hands the folder to a running instance.
    return result.term == .exited and (result.term.exited == 0 or (builtin.os.tag == .windows and result.term.exited == 1));
}
