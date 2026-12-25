//! **An agent CLI's whole process tree**, so that a kill reaches what it
//! started too, and a kill never holds the frame.
//!
//! npm's `claude.cmd`, `codex.cmd` and `gemini.cmd` are cmd.exe running node
//! (running codex.exe), and the pipes stay open as long as any of them
//! runs. `std.process.Child.kill` ends only the first, then waits for the
//! readers' pipes to close: the editor froze until the rest ended by
//! themselves. So a host spawns with `spawn_pgid` and `start_suspended`,
//! `adopt`s the child, kills with `ProcessTree.kill` (waiting for nothing),
//! and leaves a child whose pipes stay open to a thread of its own
//! (`Orphan`).
//!
//! On POSIX the child leads a process group of its own; on Windows it starts
//! suspended, goes into a job object, then runs. While the child runs, the
//! job ends what is in it when it is closed, which the system does when the
//! editor ends, however it ends. The host's own close once the child is done
//! (`release`) ends nothing: what the child left running keeps running, as
//! on POSIX.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("../util/log.zig").scoped(.agent);
const open_files = @import("open_files.zig");
const StdinWriter = @import("stdin_writer.zig").StdinWriter;

const is_windows = builtin.os.tag == .windows;

/// `SpawnOptions.pgid` for a child whose tree a kill should reach: a
/// process group of its own on POSIX.
pub const spawn_pgid: ?std.posix.pid_t = if (is_windows) null else 0;

/// `SpawnOptions.start_suspended`: on Windows the child joins its job before
/// it runs (`ProcessTree.adopt`), so nothing it starts escapes the job.
pub const start_suspended = is_windows;

/// How long a host waits for the pipes to close after a kill before it
/// leaves the child to a thread of its own (`Orphan`).
pub const kill_drain_ms: i64 = 300;

/// **What everything the editor stops as it closes gets, together** (docs/
/// EDITOR.md -> "Closing the editor"): all of it is asked at once, then
/// waited for until the same two moments, so ten programs take no longer
/// than one. The window is gone by then: the grace is for a CLI to write
/// what it keeps, not something a person waits through.
pub const Grace = struct {
    /// When a program that still runs is asked again, by a signal
    /// (`ProcessTree.ask`).
    ask: std.Io.Timeout,
    /// When what still runs is killed.
    kill: std.Io.Timeout,

    pub const ask_ms: i64 = 500;
    pub const kill_ms: i64 = 1500;

    pub fn start(io: std.Io) Grace {
        return startWith(io, ask_ms, kill_ms);
    }

    pub fn startWith(io: std.Io, ask_after_ms: i64, kill_after_ms: i64) Grace {
        return .{ .ask = after(io, ask_after_ms), .kill = after(io, kill_after_ms) };
    }

    fn after(io: std.Io, ms: i64) std.Io.Timeout {
        return (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
    }
};

/// A child's tree: on Windows its job object.
pub const ProcessTree = struct {
    job: if (is_windows) ?std.os.windows.HANDLE else void = if (is_windows) null else {},

    /// Right after a spawn with `spawn_pgid` and `start_suspended`: on
    /// Windows, the job object, and the process let run. `label` names the
    /// child in the log ("codex").
    pub fn adopt(child: *const std.process.Child, label: []const u8) ProcessTree {
        // A process that asks to leave the job may: the job is for the kill,
        // and an agent may run tools that ask. What is in it when the job is
        // closed ends with it: the editor's end, by a crash too.
        return adoptWith(child, label, job_object.limit_breakaway_ok, "a kill ends only its first process");
    }

    /// `adopt` for a child whose pipes are waited for after the kill: on
    /// Windows nothing it starts may leave the job. The shell that comes with
    /// Git for Windows leaves every job it may leave, so a filter that a killed
    /// git had started would run on and keep git's pipes open.
    pub fn adoptWhole(child: *const std.process.Child, label: []const u8) ProcessTree {
        return adoptWith(child, label, 0, "a kill ends only its first process");
    }

    /// `adopt` for the child alone: what it starts is never in the job, and
    /// lives on after both. For a program that stands in the place of this one
    /// (`package/engine_store_start.zig`).
    pub fn adoptAlone(child: *const std.process.Child, label: []const u8) ProcessTree {
        return adoptWith(child, label, job_object.limit_silent_breakaway_ok, "it goes on when this zigame is killed");
    }

    fn adoptWith(child: *const std.process.Child, label: []const u8, breakaway: u32, without: []const u8) ProcessTree {
        if (!is_windows) return .{};
        defer _ = std.os.windows.ntdll.NtResumeThread(child.thread_handle, null);
        const process = child.id orelse return .{};
        const job = job_object.CreateJobObjectW(null, null) orelse {
            log.warn("no job object for {s}: {s}", .{ label, without });
            return .{};
        };
        if (!job_object.setLimits(job, breakaway | job_object.limit_kill_on_job_close))
            log.warn("{s}'s job object took no limits: the editor's end leaves it running", .{label});
        if (job_object.AssignProcessToJobObject(job, process) == 0) {
            std.os.windows.CloseHandle(job);
            log.warn("{s} is not in its job object: {s}", .{ label, without });
            return .{};
        }
        return .{ .job = job };
    }

    /// Kills every process of the tree — or, `whole` false, only the first
    /// — and waits for none: the pipes closing says they are gone. (On macOS
    /// it takes the few milliseconds of `killRest`.)
    pub fn kill(self: *const ProcessTree, child: *const std.process.Child, whole: bool) void {
        self.killOnce(child, whole);
        if (whole) killRest(child);
    }

    /// `kill` for many trees at once: each is struck, then each gets its `killRest`.
    pub fn killOnce(self: *const ProcessTree, child: *const std.process.Child, whole: bool) void {
        const id = child.id orelse return;
        if (is_windows) {
            if (whole) if (self.job) |job| {
                if (job_object.TerminateJobObject(job, 1) != 0) return;
            };
            _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1));
        } else {
            if (whole) std.posix.kill(-id, .KILL) catch |err| log.debug("a process group was gone: {s}", .{@errorName(err)});
            std.posix.kill(id, .KILL) catch |err| log.debug("a process was gone: {s}", .{@errorName(err)});
        }
    }

    /// Asks the child, and only it, to end (SIGTERM), so that it ends what it
    /// started itself: an agent CLI's shells lead sessions of their own, which
    /// a kill of its group does not reach. Windows has no such signal, and its
    /// job object holds them all.
    pub fn ask(self: *const ProcessTree, child: *const std.process.Child) void {
        _ = self;
        if (is_windows) return;
        const id = child.id orelse return;
        std.posix.kill(id, .TERM) catch |err| log.debug("a process was gone: {s}", .{@errorName(err)});
    }

    /// Whether a process of the tree has the file at `path`, a real path, open.
    pub fn hasOpen(self: *const ProcessTree, io: std.Io, child: *const std.process.Child, path: []const u8) bool {
        const id = child.id orelse return false;
        if (is_windows) return open_files.inJob(self.job orelse return false, path);
        return open_files.inGroup(io, id, path);
    }

    /// Closes the job object (Windows) once the child is reaped, or given up
    /// on. It ends nothing: a kill has already ended the tree, or what the
    /// child left running keeps running, as on POSIX.
    pub fn release(self: *ProcessTree) void {
        if (is_windows) if (self.job) |job| {
            _ = job_object.setLimits(job, job_object.limit_breakaway_ok);
            std.os.windows.CloseHandle(job);
        };
        self.* = .{};
    }
};

/// **Ends what one kill of a whole tree misses on macOS**: a program that the group is
/// starting at that very moment. It is in no list yet, and would run on alone. (Linux lets no
/// start through a kill of the group, and a job object misses nobody.) So the group is killed
/// again until nobody in it lives: a few milliseconds, about a tenth of a second at most where
/// one cannot end. Only before `child` is reaped: until then its number is nobody else's.
pub fn killRest(child: *const std.process.Child) void {
    if (comptime builtin.os.tag != .macos) return;
    const id = child.id orelse return;
    for (0..100) |_| {
        // Refused is what macOS says once all of them are dead and only wait to be reaped.
        std.posix.kill(-id, .KILL) catch return;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
    }
}

/// The number the system knows `child` by, which it may write into a name of its own
/// (`$$`, `$PID`); null once it is gone.
pub fn pidOf(child: *const std.process.Child) ?u32 {
    const id = child.id orelse return null;
    return if (is_windows) job_object.GetProcessId(id) else @intCast(id);
}

/// The Win32 job-object calls `ProcessTree` needs, which std does not declare.
const job_object = struct {
    const HANDLE = std.os.windows.HANDLE;
    /// `JOBOBJECT_BASIC_LIMIT_INFORMATION`.
    const BasicLimits = extern struct {
        per_process_user_time_limit: i64,
        per_job_user_time_limit: i64,
        limit_flags: u32,
        minimum_working_set_size: usize,
        maximum_working_set_size: usize,
        active_process_limit: u32,
        affinity: usize,
        priority_class: u32,
        scheduling_class: u32,
    };
    /// `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`: both limits below are extended
    /// ones, which `JobObjectBasicLimitInformation` refuses.
    const ExtendedLimits = extern struct {
        basic: BasicLimits,
        io_counters: [6]u64,
        process_memory_limit: usize,
        job_memory_limit: usize,
        peak_process_memory_used: usize,
        peak_job_memory_used: usize,
    };
    /// `JobObjectExtendedLimitInformation`.
    const extended_limit_information: c_int = 9;
    /// `JOB_OBJECT_LIMIT_BREAKAWAY_OK`.
    const limit_breakaway_ok: u32 = 0x800;
    /// `JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK`.
    const limit_silent_breakaway_ok: u32 = 0x1000;
    /// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`.
    const limit_kill_on_job_close: u32 = 0x2000;

    /// Sets the job's limits to `flags` alone; false when Windows refused.
    fn setLimits(job: HANDLE, flags: u32) bool {
        if (@sizeOf(usize) == 8) comptime std.debug.assert(@sizeOf(ExtendedLimits) == 144);
        var limits = std.mem.zeroes(ExtendedLimits);
        limits.basic.limit_flags = flags;
        return SetInformationJobObject(job, extended_limit_information, &limits, @sizeOf(ExtendedLimits)) != 0;
    }

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *const anyopaque, length: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcessId(process: HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn TerminateJobObject(job: HANDLE, exit_code: c_uint) callconv(.winapi) c_int;
};

/// **A killed child its host gave up on**: its process, its reader and
/// stdin-writer threads and its tree, until what holds its pipes ends. The
/// readers keep the host's address, so `Host` counts what holds it: it has
/// `allocator`, `io`, `holds: std.atomic.Value(u32)` (1 for the host itself)
/// and `letGo()`, which frees it at zero. The host drops the readers' late
/// lines itself (a generation of its readers).
pub fn Orphan(comptime Host: type) type {
    return struct {
        const Self = @This();

        host: *Host,
        /// Names the child in the log ("claude").
        label: []const u8,
        child: std.process.Child,
        stdout_thread: ?std.Thread,
        stderr_thread: ?std.Thread,
        stdin_writer: ?*StdinWriter,
        tree: ProcessTree,

        /// Leaves the child to a thread of its own, which holds the host
        /// until it ends. Never waits.
        pub fn handOff(self: Self) void {
            log.warn("a killed {s}'s pipes stay open (something it started holds them); a thread of its own waits for them", .{self.label});
            const owned = self.host.allocator.create(Self) catch return self.abandon();
            owned.* = self;
            _ = self.host.holds.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{}, reap, .{owned}) catch {
                _ = self.host.holds.fetchSub(1, .acq_rel);
                self.host.allocator.destroy(owned);
                return self.abandon();
            };
            thread.detach();
        }

        /// Its own thread: joins the readers (they end when the pipes close)
        /// and the stdin writer, then closes the pipes and reaps the process.
        /// The last thing it does is let go of the host.
        fn reap(self: *Self) void {
            const host = self.host;
            if (self.stdout_thread) |thread| thread.join();
            if (self.stderr_thread) |thread| thread.join();
            if (self.stdin_writer) |writer| writer.finish();
            if (self.child.stdin) |stdin| {
                stdin.close(host.io);
                self.child.stdin = null;
            }
            if (self.child.id != null) _ = self.child.wait(host.io) catch |err| log.debug("waiting for a {s} given up on failed: {s}", .{ self.label, @errorName(err) });
            self.tree.release();
            host.allocator.destroy(self);
            host.letGo();
        }

        /// No thread for it: its readers run on and the host is never freed;
        /// its job is closed, which ends what is left in it.
        fn abandon(self: Self) void {
            if (self.stdout_thread) |thread| thread.detach();
            if (self.stderr_thread) |thread| thread.detach();
            if (self.stdin_writer) |writer| writer.finishWithin(0);
            var tree = self.tree;
            tree.release();
            _ = self.host.holds.fetchAdd(1, .acq_rel);
        }
    };
}

/// **A host's end in a test waits for the children it gave up on**, a minute at most: the
/// test's allocator is gone when the test is, and the thread that waits for such a child
/// frees what came from it. A stand-in slow to end crashed the run so, on a busy Windows
/// machine. The editor never waits here.
pub fn awaitInTest(io: std.Io, holds: *const std.atomic.Value(u32)) void {
    if (builtin.is_test) _ = awaitOrphans(io, holds, 60_000);
}

/// Whether every child `holds` counts has ended, waiting at most `limit_ms`
/// (a test's, before the host is destroyed, so its allocator sees nothing
/// left).
pub fn awaitOrphans(io: std.Io, holds: *const std.atomic.Value(u32), limit_ms: i64) bool {
    const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    while (holds.load(.acquire) > 1) {
        if (std.Io.Timestamp.now(io, .awake).toMilliseconds() - started >= limit_ms) return false;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return false;
    }
    return true;
}

test {
    _ = @import("process_tree_tests.zig");
}
