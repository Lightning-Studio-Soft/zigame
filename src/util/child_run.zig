//! **The programs the editor starts for one answer** — is the CLI signed in,
//! Codex's models, a Blender run, a play test's process — so that closing the
//! editor ends every one of them at once instead of waiting for each (a
//! sign-in check may take 20 s, a Blender run minutes) or leaving it running
//! behind.
//!
//! `run` answers as `std.process.run` does, with a time limit for the whole run,
//! and starts the child as that does everywhere but in the editor (`open`): a
//! command's child stays in the terminal's process group, where Ctrl+C reaches
//! it. Once `open` was called, a child leads a tree of its own
//! (`agent/process_tree.zig`) and is held in a table until it is reaped;
//! `endAll` kills what the table holds, and nothing starts after it.
//!
//! What the person opened is never in the table: a browser, a game's window,
//! a file manager live on. Git is not either (`runUnheld`): killed half way it
//! leaves its lock file behind.
//!
//! **Every program zigame starts is started here**, one at a time (`start`):
//! two started at the same moment would hold each other's output open. **Nobody
//! calls `std.process.run` itself**: on Windows it waits for ever for a program
//! that says more than its limit, or that hangs past its time (`collect` says
//! why). **Nor `std.process.spawn`**, which leaves files open when the program
//! does not start. `child_run_tests.zig` reads `src/` for both.
const std = @import("std");
const builtin = @import("builtin");
const process_tree = @import("../agent/process_tree.zig");

const Child = std.process.Child;

/// Whether this build can hold a child: never the browser's.
const possible = !builtin.single_threaded and switch (builtin.os.tag) {
    .freestanding, .emscripten, .wasi => false,
    else => true,
};

/// **A run another thread may end** (`runHeld`): whoever asked for it keeps
/// the handle, and `end` kills the child with what it started, or keeps it
/// from starting at all. In the editor or out of it.
pub const Handle = struct {
    guard: std.atomic.Mutex = .unlocked,
    ended: bool = false,
    child: ?Child = null,
    tree: process_tree.ProcessTree = .{},

    fn acquireHandle(self: *Handle) void {
        while (!self.guard.tryLock()) std.atomic.spinLoopHint();
    }

    /// Any thread, any time, once or more. It does not wait for the run, which
    /// then answers as for any child a signal ended, or with `error.Canceled`; on
    /// a Mac the kill itself takes a few milliseconds (`process_tree.killRest`).
    pub fn end(self: *Handle) void {
        if (comptime !possible) return;
        self.acquireHandle();
        defer self.guard.unlock();
        self.ended = true;
        if (self.child) |*child| self.tree.kill(child, true);
    }

    pub fn isEnded(self: *Handle) bool {
        self.acquireHandle();
        defer self.guard.unlock();
        return self.ended;
    }

    /// The child runs; ended already, it goes at once.
    fn hold(self: *Handle, started: *const Started) void {
        if (comptime !possible) return;
        self.acquireHandle();
        defer self.guard.unlock();
        self.child = started.child;
        self.tree = started.tree;
        if (self.ended) self.tree.kill(&self.child.?, true);
    }

    /// The child is about to be reaped: its id may be another's from then on.
    fn drop(self: *Handle) void {
        self.acquireHandle();
        defer self.guard.unlock();
        self.child = null;
        self.tree = .{};
    }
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

/// Held for a table lookup or a kill, never until a child has ended. A kill takes
/// a few milliseconds on a Mac (`process_tree.killRest`), and whoever wants the
/// lock spins as long.
var lock: std.atomic.Mutex = .unlocked;
var state: State = .off;
var held: [max_held]?Held = @splat(null);

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

/// The editor's first screen or a project opens: from here on a child is held.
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
/// and start no more. Collects none: whoever ran it does.
pub fn endAll() void {
    if (comptime !possible) return;
    acquire();
    defer lock.unlock();
    state = .ended;
    for (&held) |*slot| if (slot.*) |*one| one.tree.killOnce(&one.child, true);
    for (&held) |*slot| if (slot.*) |*one| process_tree.killRest(&one.child);
}

/// How many children are held now (a test's).
pub fn count() usize {
    acquire();
    defer lock.unlock();
    var found: usize = 0;
    for (held) |slot| found += @intFromBool(slot != null);
    return found;
}

/// Held while a program is being started (`start`).
var starting: std.Io.Mutex = .init;

/// **`std.process.spawn`, one start at a time** in this process, whichever
/// thread asks. While a program is being started its ends of the pipes may be
/// inherited, and Windows gives a new process whatever may be: one started at
/// that moment held them too, so the first one's output had no end until the
/// second was gone. (On a Mac the same moment is there, only shorter. Zig's
/// master has a lock for this; with such a Zig this one can go.)
///
/// **It keeps nothing open when the program does not start.** Outside Windows the
/// standard library learns only after the fork that there is no such program, and
/// leaves its ends of the pipes open for as long as this one runs: three for every
/// try to start an agent that is not installed. So the pipes are made here, where
/// an error closes them. A program that is not where its path says is told before
/// the fork, which would leave an ended process behind as well. One that is there
/// and cannot be run (a script without its interpreter) still leaves that.
pub fn start(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Child {
    if (comptime !possible) return std.process.spawn(io, options);
    starting.lockUncancelable(io);
    defer starting.unlock(io);
    return if (comptime builtin.os.tag == .windows) std.process.spawn(io, options) else startPiped(io, options);
}

fn startPiped(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Child {
    const program = options.argv[0];
    if (std.fs.path.isAbsolute(program)) std.Io.Dir.accessAbsolute(io, program, .{}) catch |err| switch (err) {
        error.FileNotFound, error.Canceled => |told| return told,
        else => {},
    };
    var given = options;
    var pipes: [3]?Pipe = @splat(null);
    defer for (pipes) |made| if (made) |pipe| pipe.childs.close(io);
    errdefer for (pipes) |made| if (made) |pipe| pipe.ours.close(io);
    pipes[0] = try Pipe.inPlaceOf(&given.stdin, .child_reads);
    pipes[1] = try Pipe.inPlaceOf(&given.stdout, .child_writes);
    pipes[2] = try Pipe.inPlaceOf(&given.stderr, .child_writes);
    var child = try std.process.spawn(io, given);
    if (pipes[0]) |pipe| child.stdin = pipe.ours;
    if (pipes[1]) |pipe| child.stdout = pipe.ours;
    if (pipes[2]) |pipe| child.stderr = pipe.ours;
    return child;
}

const Pipe = struct {
    ours: std.Io.File,
    childs: std.Io.File,

    /// The pipe that `stream` asks for, whose child's end it is given instead;
    /// null when it asks for none.
    fn inPlaceOf(stream: *std.process.SpawnOptions.StdIo, use: enum { child_reads, child_writes }) std.process.SpawnError!?Pipe {
        if (stream.* != .pipe) return null;
        // Closed in every program this one starts, but for the copy that becomes
        // the stream.
        const ends = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        const read_end: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
        const write_end: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
        const pipe: Pipe = switch (use) {
            .child_reads => .{ .ours = write_end, .childs = read_end },
            .child_writes => .{ .ours = read_end, .childs = write_end },
        };
        stream.* = .{ .file = pipe.childs };
        return pipe;
    }
};

/// A child `spawn` started. `wait` or `kill` ends it, one of them.
pub const Started = struct {
    child: Child,
    tree: process_tree.ProcessTree = .{},
    slot: ?usize = null,
    /// It leads a tree of its own, which `kill` ends with it.
    leads: bool = false,
    /// Who may end it from another thread (`runHeld`).
    handle: ?*Handle = null,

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
        if (self.handle) |handle| handle.drop();
        self.handle = null;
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

/// `start`, the child held while the editor is open; `error.Canceled` once it
/// is closing.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Started {
    if (stateNow() == .off) return .{ .child = try start(io, options) };
    return spawnTree(io, options);
}

/// `spawn`, whose child leads a tree of its own outside the editor too: for one
/// that `kill` has to end whole anywhere (`tied_child.zig`).
pub fn spawnTree(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Started {
    return spawnHeld(io, options, null);
}

/// `spawnTree`, with a `handle` to end the child by from another thread.
fn spawnHeld(io: std.Io, options: std.process.SpawnOptions, handle: ?*Handle) std.process.SpawnError!Started {
    if (comptime !possible) return .{ .child = try start(io, options) };
    if (closing()) return error.Canceled;
    if (handle) |held_by| if (held_by.isEnded()) return error.Canceled;
    var with_tree = options;
    with_tree.pgid = process_tree.spawn_pgid;
    with_tree.start_suspended = process_tree.start_suspended;
    var started: Started = .{ .child = try start(io, with_tree), .leads = true };
    const label = std.fs.path.basename(options.argv[0]);
    // Whoever may end it waits for its pipes, and one that left the tree would hold them.
    started.tree = if (handle == null) process_tree.ProcessTree.adopt(&started.child, label) else process_tree.ProcessTree.adoptWhole(&started.child, label);
    if (handle) |held_by| {
        started.handle = held_by;
        held_by.hold(&started);
    }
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
/// and it then answers as for any child a signal ended. Its time limit is for
/// the whole run: the standard library's starts anew at every read, so a
/// program that prints now and then never reaches that one.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    return runHeld(gpa, io, options, null);
}

/// `run`, which another thread may end by `handle` (null: `run`).
pub fn runHeld(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions, handle: ?*Handle) std.process.RunError!std.process.RunResult {
    return collect(gpa, io, options, if (handle == null) try spawn(io, piped(options)) else try spawnHeld(io, piped(options), handle));
}

/// `run` of a program that the closing editor waits for (git, a compiler, a
/// signing tool): never held, so only its own limits end it.
pub fn runUnheld(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    return collect(gpa, io, options, .{ .child = try start(io, piped(options)) });
}

/// `runUnheld` with a time limit, of a program that waits for others it started, as
/// a git that signs does: nobody waits for those once the time is up. On Windows
/// they end with it, or they would keep its output open and this run waiting;
/// elsewhere they are left, for one may be asking for a password in the terminal.
pub fn runUnheldTimed(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    if (comptime !possible or builtin.os.tag != .windows) return runUnheld(gpa, io, options);
    var with_tree = piped(options);
    with_tree.pgid = process_tree.spawn_pgid;
    with_tree.start_suspended = process_tree.start_suspended;
    var started: Started = .{ .child = try start(io, with_tree), .leads = true };
    started.tree = process_tree.ProcessTree.adoptWhole(&started.child, std.fs.path.basename(options.argv[0]));
    return collect(gpa, io, options, started);
}

/// `runHeld` of what may be a script that starts the program, as a Blender
/// behind a `.cmd` is: past a limit the program ends with the script. Outside
/// the editor that is so on Windows only: elsewhere a child in a tree of its
/// own hears no Ctrl+C from the terminal.
pub fn runScript(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions, handle: ?*Handle) std.process.RunError!std.process.RunResult {
    if (comptime builtin.os.tag != .windows) return runHeld(gpa, io, options, handle);
    return collect(gpa, io, options, try spawnHeld(io, piped(options), handle));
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
    const time_up = options.timeout.toDeadline(io);
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, io, buffer.toStreams(), &.{ started.child.stdout.?, started.child.stderr.? });
    defer reader.deinit();
    // Before the reader goes: on Windows it waits until each read has ended, and
    // those of a program that says nothing end with the program.
    defer started.kill(io);
    const stdout_reader = reader.reader(0);
    const stderr_reader = reader.reader(1);
    while (reader.fill(options.reserve_amount, time_up)) |_| {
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
