//! **A child process tied to this one**: it ends when this one ends, closed,
//! crashed or killed, and what it started ends with it. For a program whose
//! work is nobody's once zigame is gone: an older zigame that plays a
//! recording, or an upgrade's trial (`ops/upgrade_ops_play.zig`).
//!
//! - **Windows**: the child is in a job object (`agent/process_tree.zig`)
//!   that ends what is in it when this process's handle is closed, which the
//!   system does when the process ends.
//! - **Linux and macOS** share no such thing. The child starts as `/bin/sh`,
//!   which leaves a reader on a pipe that only this process can write to, and
//!   then becomes the program. The system closes the pipe when this process
//!   ends, and the reader kills the group they are all in. `wait` closes the
//!   pipe too, so the reader never stays behind.
//!
//! It is one of `child_run.zig`'s, so the editor's closing ends it with the
//! others, before this process is gone.
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");

const is_windows = builtin.os.tag == .windows;

/// `$@` is the program and its arguments. The pipe is the shell's input; the
/// program's own is empty.
const starter =
    \\exec 3<&0 </dev/null
    \\{ read -r _ <&3; kill -9 -$$; } >/dev/null 2>&1 &
    \\exec "$@" 3<&-
;

pub const Error = std.process.SpawnError || std.Io.Dir.AccessError || std.mem.Allocator.Error;

/// Start `options.argv`, whose program is an absolute path, with nothing to
/// read and no window. `arena` holds the shell's words until it has started.
/// `error.Canceled` once the editor is closing.
pub fn spawn(arena: std.mem.Allocator, io: std.Io, options: std.process.SpawnOptions) Error!child_run.Started {
    var tied = options;
    tied.create_no_window = true;
    if (is_windows) {
        tied.stdin = .ignore;
    } else {
        // The shell starts whether there is a program or not.
        try std.Io.Dir.cwd().access(io, options.argv[0], .{ .execute = true });
        tied.stdin = .pipe;
        tied.argv = try std.mem.concat(arena, []const u8, &.{ &.{ "/bin/sh", "-c", starter, "sh" }, options.argv });
    }
    return child_run.spawnTree(io, tied);
}

test {
    _ = @import("tied_child_tests.zig");
}
