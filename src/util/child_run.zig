//! **The programs the editor starts for one answer** — is the CLI signed in,
//! Codex's models, a Blender run, a play test's process — so that closing the
//! editor ends every one of them at once instead of waiting for each (a
//! sign-in check may take 20 s, a Blender run minutes) or leaving it running
//! behind.
//!
//! `run` is `std.process.run`, and is exactly that everywhere but in the
//! editor (`open`): a command's child stays in the terminal's process group,
//! where Ctrl+C reaches it. Once `open` was called, a child leads a tree of
//! its own (`agent/process_tree.zig`) and is held in a table until it is
//! reaped; `endAll` kills what the table holds, and nothing starts after it.
//!
//! What the person opened is never in the table: a browser, a game's window,
//! a file manager live on. Git is not either: killed half way it leaves its
//! lock file behind.
const std = @import("std");
const builtin = @import("builtin");
const process_tree = @import("../agent/process_tree.zig");

const Child = std.process.Child;

/// Whether this build can hold a child: never the browser's.
const possible = !builtin.single_threaded and switch (builtin.os.tag) {
    .freestanding, .emscripten, .wasi => false,
    else => true,
};

/// Children held at once; one past them runs unheld.
pub const max_held = 64;

const State = enum {
    /// Not the editor: every child is `std.process.run`'s own.
    off,
    open,
    /// The editor is closing: nothing starts.
    ended,
};

const Held = struct {
    child: Child,
    tree: process_tree.ProcessTree,
};

/// Held for a table lookup or a kill, never across a wait.
var lock: std.atomic.Mutex = .unlocked;
var state: State = .off;
var held: [max_held]?Held = @splat(null);

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

/// The editor opened a project: from here on a child is held.
pub fn open() void {
    setState(.open);
}

/// Back to `std.process.run` (a test's end).
pub fn reset() void {
    setState(.off);
}

/// Whether the editor is closing: `endAll` ended what ran, so the last words
/// of a child are cut short and no answer.
pub fn closing() bool {
    return stateNow() == .ended;
}

fn stateNow() State {
    acquire();
    defer lock.unlock();
    return state;
}

fn setState(to: State) void {
    acquire();
    defer lock.unlock();
    state = to;
}

/// **The editor is closing**: kill every held child with what it started,
/// and start no more. Waits for none: whoever ran it collects it.
pub fn endAll() void {
    if (comptime !possible) return;
    acquire();
    defer lock.unlock();
    state = .ended;
    for (&held) |*slot| if (slot.*) |*one| one.tree.kill(&one.child, true);
}

/// How many children are held now (a test's).
pub fn count() usize {
    acquire();
    defer lock.unlock();
    var found: usize = 0;
    for (held) |slot| found += @intFromBool(slot != null);
    return found;
}

/// A child `spawn` started. `wait` or `kill` ends it, one of them.
pub const Started = struct {
    child: Child,
    tree: process_tree.ProcessTree = .{},
    slot: ?usize = null,
    /// It leads a tree of its own, which `kill` ends with it.
    leads: bool = false,

    /// Reap the child, whose pipes are at their end.
    pub fn wait(self: *Started, io: std.Io) Child.WaitError!Child.Term {
        // Out of the table first: a reaped child's id may be another's.
        self.letGo();
        defer self.release();
        return self.child.wait(io);
    }

    /// End the child, and what it started when it leads a tree of its own.
    /// Nothing after `wait`.
    pub fn kill(self: *Started, io: std.Io) void {
        self.letGo();
        if (comptime possible) if (self.leads) self.tree.kill(&self.child, true);
        self.child.kill(io);
        self.release();
    }

    fn letGo(self: *Started) void {
        const slot = self.slot orelse return;
        self.slot = null;
        acquire();
        defer lock.unlock();
        held[slot] = null;
    }

    fn release(self: *Started) void {
        if (comptime possible) self.tree.release();
    }
};

/// `std.process.spawn`, held while the editor is open; `error.Canceled` once
/// it is closing.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Started {
    if (stateNow() == .off) return .{ .child = try std.process.spawn(io, options) };
    return spawnTree(io, options);
}

/// `spawn`, whose child leads a tree of its own outside the editor too: for one
/// that `kill` has to end whole anywhere (`tied_child.zig`).
pub fn spawnTree(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Started {
    if (comptime !possible) return .{ .child = try std.process.spawn(io, options) };
    if (closing()) return error.Canceled;
    var with_tree = options;
    with_tree.pgid = process_tree.spawn_pgid;
    with_tree.start_suspended = process_tree.start_suspended;
    var started: Started = .{ .child = try std.process.spawn(io, with_tree), .leads = true };
    started.tree = process_tree.ProcessTree.adopt(&started.child, std.fs.path.basename(options.argv[0]));
    acquire();
    defer lock.unlock();
    for (&held, 0..) |*slot, index| if (slot.* == null) {
        slot.* = .{ .child = started.child, .tree = started.tree };
        started.slot = index;
        break;
    };
    // The editor began to close between the two: it goes as the others did.
    if (state == .ended) started.tree.kill(&started.child, true);
    return started;
}

/// `std.process.run`, held while the editor is open: `endAll` ends it early,
/// and it then answers as for any child a signal ended.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    return collect(gpa, io, options, try spawn(io, piped(options)));
}

/// `run` of a program that the closing editor waits for: never held, so only
/// its own limits end it.
pub fn runUnheld(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    return collect(gpa, io, options, .{ .child = try std.process.spawn(io, piped(options)) });
}

fn piped(options: std.process.RunOptions) std.process.SpawnOptions {
    return .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,
        .disable_aslr = options.disable_aslr,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    };
}

/// What `child` prints until it ends, or an error once it is over a limit.
fn collect(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions, child: Started) std.process.RunError!std.process.RunResult {
    var started = child;
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, io, buffer.toStreams(), &.{ started.child.stdout.?, started.child.stderr.? });
    defer reader.deinit();
    // Before the reader goes: on Windows it waits until each read has ended, and
    // those of a program that says nothing end with the program.
    defer started.kill(io);
    const stdout_reader = reader.reader(0);
    const stderr_reader = reader.reader(1);
    while (reader.fill(options.reserve_amount, options.timeout)) |_| {
        if (options.stdout_limit.toInt()) |limit| if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        if (options.stderr_limit.toInt()) |limit| if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |other| return other,
    }
    try reader.checkAnyError();
    const term = try started.wait(io);
    const stdout = try reader.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .stdout = stdout, .stderr = try reader.toOwnedSlice(1), .term = term };
}

test {
    _ = @import("child_run_tests.zig");
}
