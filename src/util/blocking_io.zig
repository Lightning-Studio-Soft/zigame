//! One blocking `std.Io` for the synchronous file work of the core layer (scene
//! save/load, schema export, the project loader). Nothing here needs the async
//! machinery: every call is a plain read or write that returns when the OS does.
//!
//! The instance is single-threaded (no worker pool). Callers are the World's
//! owner thread by design (ops run between frames, docs/ARCHITECTURE.md), so
//! sharing one instance is safe; do not issue concurrent calls from workers.
const std = @import("std");
const builtin = @import("builtin");

/// `init_single_threaded` carries `Allocator.failing`, but on Windows the
/// process-spawn path (`std.process.run`, used for git) allocates its argument
/// and cwd conversions from that allocator, so give it a real, thread-safe one.
var threaded: std.Io.Threaded = blk: {
    var instance: std.Io.Threaded = .init_single_threaded;
    instance.allocator = std.heap.page_allocator;
    break :blk instance;
};

/// Give a `std.Io.Threaded` this process made for itself the environment
/// `start.zig` handed the process, before anything spawns through it.
///
/// `.init_single_threaded` (and `Threaded.init` without `.environ`) carries an
/// EMPTY environment, and a child spawned through that `Io` without its own
/// `environ_map` is given exactly that: no `PATH`, no `HOME`, no
/// `WAYLAND_DISPLAY`. On POSIX that broke `program_path.childEnviron`'s
/// contract ("the child inherits the environment as it is"): a `/bin/sh`
/// stand-in could not find `dirname` on NixOS, whose shell has no fallback
/// `PATH`, `xdg-open` could not open anything, and an agent CLI would start
/// logged out. Every private `Threaded` that spawns calls this
/// (`blocking_io_tests.zig` scans for one that does not). Windows keeps its
/// own route — a child there takes `childEnviron`'s map, read from the PEB —
/// so this is a no-op there.
pub fn inheritProcessEnviron(instance: *std.Io.Threaded) void {
    if (builtin.os.tag == .windows) return;
    // Filled by `start.zig` before `main` (or the test runner) runs; the block
    // is the process's own `envp`, alive for the life of the process, and
    // `Threaded.deinit` never frees it.
    const process_io = std.Options.debug_threaded_io orelse return;
    const process_environ = process_io.environ.process_environ;
    instance.environ = .{ .process_environ = process_environ };
    instance.environ_initialized = process_environ.block.isEmpty();
}

/// The shared instance takes the environment on the first `io()`: it is
/// initialised at comptime, before there is one.
var environ_state: std.atomic.Value(u8) = .init(environ_unset);
const environ_unset: u8 = 0;
const environ_claimed: u8 = 1;
const environ_done: u8 = 2;

fn inheritOnce() void {
    if (environ_state.cmpxchgStrong(environ_unset, environ_claimed, .acquire, .acquire) == null) {
        inheritProcessEnviron(&threaded);
        environ_state.store(environ_done, .release);
        return;
    }
    // Another thread is copying it: a handful of instructions.
    while (environ_state.load(.acquire) != environ_done) std.atomic.spinLoopHint();
}

/// The shared blocking `Io`.
pub fn io() std.Io {
    if (environ_state.load(.acquire) != environ_done) inheritOnce();
    return threaded.io();
}
