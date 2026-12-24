//! **A project runs on the version it names** (docs/PACKAGING.md → "Engines
//! kept side by side"; docs/PROJECT_FORMAT.md → "The engine version").
//!
//! A zigame newer than `project.json` → `engine` starts that version and
//! passes the command on: the same arguments, the same streams, the same exit
//! code. `decide` says what happens and why, and starts nothing;
//! `startEngine` does it.
//!
//! - **Never a loop.** The program started is told so (`launch_env`), and a
//!   zigame told so never starts another. The mark names a process, so it
//!   means only the program it was made for: a command an agent runs later,
//!   in a shell of the editor that was started, still gets its own project's
//!   version.
//! - **Opens here, as before:** the same version, a project a newer zigame
//!   made, a project that names no version, one nobody released, a platform
//!   that release has no program for, and any project in a development build
//!   (`released`). The last three say so.
//! - **Nothing is fetched here.** A version that is not on this machine is
//!   the answer `missing`; every door says how to get it.
const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const process_tree = @import("../agent/process_tree.zig");
const store_mod = @import("engine_store.zig");
const version_mod = @import("../version.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.engine);
const child_run = @import("../util/child_run.zig");

/// Set for a program `startEngine` starts: the id of the process that must
/// not start another.
pub const launch_env = "ZIGAME_ENGINE_LAUNCH";
/// `1`: open every project in the zigame that was started, whatever version
/// it names (the environment's `--this-engine`).
pub const this_engine_env = "ZIGAME_THIS_ENGINE";
/// The flag for one command.
pub const this_engine_flag = "--this-engine";

/// `path` as it is typed in a command that a person is told: in quotes when
/// there is a space in it. In `arena`, or `path` itself.
pub fn typed(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, path, ' ') == null) return path;
    return std.fmt.allocPrint(arena, "\"{s}\"", .{path});
}

/// Whether this program is a release: the release workflow builds with
/// `-Drelease=true`. Any other build is a development build, which opens
/// every project itself, or a change to the engine could not be tried on one.
pub const released: bool = @hasDecl(root, "zigame_released") and root.zigame_released;

/// Why a project opens in the zigame that was started.
pub const Reason = enum {
    /// No `project.json` that names a version.
    no_version,
    /// It names this version.
    same,
    /// A newer zigame made it (`ops/scene_guard.zig` says so).
    newer_project,
    /// The person asked for this one, this time.
    asked,
    /// Another zigame started this one.
    started,
    /// A development build opens every project itself.
    development,
    /// No such version was released, as far as this zigame knows.
    never_released,
    /// That release has no program for this computer.
    no_build,
};

/// A project opening in the running zigame.
pub const Here = struct {
    reason: Reason,
    /// The version the project names; "" for none.
    named: []const u8 = "",
};

/// The project's version is not on this machine.
pub const Missing = struct {
    /// What the project names; another release than `release` where that one
    /// stands in for it.
    named: []const u8,
    release: store_mod.Release,
    /// The newest fix on its line, offered beside it.
    patch: ?store_mod.Release = null,

    pub fn bytes(self: Missing) u64 {
        return self.release.entry.?.size;
    }
};

pub const Decision = union(enum) {
    here: Here,
    start: store_mod.Engine,
    missing: Missing,
    /// It is on this machine, and is not what its release published.
    /// `named` as in `Missing`.
    damaged: struct { named: []const u8, release: store_mod.Release, path: []const u8 },
};

pub const Request = struct {
    /// The project's folder.
    dir: []const u8,
    /// The person asked for the running version, this time.
    this_engine: bool = false,
    /// Another zigame started this one (`startedByZigame`).
    started: bool = false,
    /// Tests: what this program is.
    released: bool = released,
    ours: []const u8 = version_mod.engine,
};

/// What opening `request.dir` should do. Reads `project.json` and the stores;
/// writes nothing and starts nothing.
pub fn decide(arena: Allocator, store: *const store_mod.Store, request: Request) Allocator.Error!Decision {
    const named = try store_mod.engineNamed(arena, store.io, request.dir) orelse return .{ .here = .{ .reason = .no_version } };
    const here: Here = .{ .reason = .same, .named = named };
    const theirs = std.SemanticVersion.parse(named) catch return .{ .here = .{ .reason = .no_version, .named = named } };
    const ours = std.SemanticVersion.parse(request.ours) catch return .{ .here = here };
    switch (theirs.order(ours)) {
        .eq => return .{ .here = here },
        .gt => return .{ .here = .{ .reason = .newer_project, .named = named } },
        .lt => {},
    }
    if (request.started) return .{ .here = .{ .reason = .started, .named = named } };
    if (request.this_engine) return .{ .here = .{ .reason = .asked, .named = named } };
    if (!request.released) return .{ .here = .{ .reason = .development, .named = named } };
    // The one that stands in for it is the one running.
    if (try store.release(arena, named)) |runs_on| if (std.mem.eql(u8, runs_on.version, request.ours)) return .{ .here = here };
    return switch (try store.locate(arena, try absolute(arena, store.io, request.dir), named)) {
        .ready => |engine| .{ .start = engine },
        .missing => |release| .{ .missing = .{ .named = named, .release = release, .patch = try store.patchFor(arena, release.version) } },
        .damaged => |found| .{ .damaged = .{ .named = named, .release = found.release, .path = found.path } },
        .no_build => .{ .here = .{ .reason = .no_build, .named = named } },
        .unknown => .{ .here = .{ .reason = .never_released, .named = named } },
    };
}

/// `dir` as the program started from another place still finds it.
fn absolute(arena: Allocator, io: std.Io, dir: []const u8) Allocator.Error!?[]const u8 {
    const path = std.Io.Dir.cwd().realPathFileAlloc(io, dir, arena) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    return path;
}

/// What a person reads when an older project opens here anyway, in `buffer`;
/// null when there is nothing to say.
pub fn note(here: Here, ours: []const u8, buffer: []u8) ?[]const u8 {
    return switch (here.reason) {
        .development => std.fmt.bufPrint(buffer, "this project runs on zigame {s}; a development build of {s} opens it itself", .{ here.named, ours }) catch null,
        .never_released => std.fmt.bufPrint(buffer, "this project names zigame {s}, which zigame {s} knows no release of, so {s} opens it", .{ here.named, ours, ours }) catch null,
        .no_build => std.fmt.bufPrint(buffer, "this project runs on zigame {s}, which has no program for this computer, so {s} opens it", .{ here.named, ours }) catch null,
        .no_version, .same, .newer_project, .asked, .started => null,
    };
}

// ─── Starting it ─────────────────────────────────────────────────────────────

/// Why a project that names `named` runs on `runs_on`; null when they are the
/// same version.
pub fn standInNote(arena: Allocator, named: []const u8, runs_on: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, named, runs_on)) return null;
    return try std.fmt.allocPrint(arena, "This project names zigame {s}, whose program for this system does not start on every computer. {s} is the same version, built for all of them.", .{ named, runs_on });
}

/// Whether another zigame started this process to open a project: the mark
/// names this process (it was replaced) or its parent (it was spawned).
pub fn startedByZigame(environ: *const std.process.Environ.Map) bool {
    const text = environ.get(launch_env) orelse return false;
    const marked = std.fmt.parseInt(u64, text, 10) catch return false;
    if (marked == 0) return false;
    return marked == ownId() or marked == (parentId() orelse 0);
}

pub fn ownId() u64 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

pub fn parentId() ?u64 {
    switch (builtin.os.tag) {
        .windows => {
            const windows = std.os.windows;
            var info: windows.PROCESS.BASIC_INFORMATION = undefined;
            const status = windows.ntdll.NtQueryInformationProcess(windows.GetCurrentProcess(), .BasicInformation, &info, @sizeOf(@TypeOf(info)), null);
            return if (status == .SUCCESS) info.InheritedFromUniqueProcessId else null;
        },
        .linux => return @intCast(std.os.linux.getppid()),
        else => return std.math.cast(u64, std.c.getppid()),
    }
}

pub const Start = struct {
    allocator: Allocator,
    io: std.Io,
    /// The engine `locate` just checked.
    program: []const u8,
    /// This process's whole command line; its first item is replaced.
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    /// Windows: the program gets no console of its own, as this one let go of
    /// the one Windows made for it (`cli/console_release.zig`).
    hide_console: bool = false,
    how: How = if (builtin.os.tag == .windows) .wait else .replace,

    pub const How = enum {
        /// This process becomes the engine: signals, the terminal and the
        /// exit code need no passing on.
        replace,
        /// This process waits, and ends with the engine's exit code. The
        /// engine ends with it (`spawnTied`).
        wait,
    };
};

pub const StartError = error{ OutOfMemory, NotStarted };

/// **Start the engine with this command line.** Returns its exit code, or
/// never returns (`.replace`).
pub fn startEngine(start: Start) StartError!u8 {
    std.debug.assert(std.fs.path.isAbsolute(start.program));
    const argv = try start.allocator.alloc([]const u8, @max(start.argv.len, 1));
    defer start.allocator.free(argv);
    argv[0] = start.program;
    if (start.argv.len > 1) @memcpy(argv[1..], start.argv[1..]);
    var environ = try start.environ.clone(start.allocator);
    defer environ.deinit();
    var id_buffer: [20]u8 = undefined;
    try environ.put(launch_env, std.fmt.bufPrint(&id_buffer, "{d}", .{ownId()}) catch unreachable);
    switch (start.how) {
        .replace => {
            // A test never becomes another program.
            if (builtin.is_test) return error.NotStarted;
            const err = std.process.replace(start.io, .{ .argv = argv, .environ_map = &environ });
            log.warn("{s} could not be started: {s}", .{ start.program, @errorName(err) });
            return error.NotStarted;
        },
        .wait => {
            if (builtin.os.tag == .windows) _ = windows_console.SetConsoleCtrlHandler(windows_console.leaveToEngine, 1);
            var tied = spawnTied(start.io, .{
                .argv = argv,
                .environ_map = &environ,
                .create_no_window = start.hide_console,
            }) catch |err| {
                log.warn("{s} could not be started: {s}", .{ start.program, @errorName(err) });
                return error.NotStarted;
            };
            defer tied.tree.release();
            const term = tied.child.wait(start.io) catch |err| {
                log.warn("{s}: {s}", .{ start.program, @errorName(err) });
                return error.NotStarted;
            };
            return switch (term) {
                .exited => |code| code,
                // A shell's spelling of a program a signal ended.
                .signal, .stopped => |signal| @truncate(128 +| @backingInt(signal)),
                .unknown => 1,
            };
        },
    }
}

/// The engine this process waits for, on Windows in a job object of its own.
pub const Tied = struct {
    child: std.process.Child,
    tree: process_tree.ProcessTree,
};

/// Start an engine that ends when this process does, killed or crashed: where
/// this process becomes the engine there is only the one to end. What the
/// engine starts itself, such as a browser or an updater, lives on after both,
/// as it does there. One that cannot be tied runs all the same.
pub fn spawnTied(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!Tied {
    var suspended = options;
    suspended.start_suspended = process_tree.start_suspended;
    const child = try child_run.start(io, suspended);
    return .{ .child = child, .tree = .adoptAlone(&child, "the older zigame") };
}

/// Ctrl+C reaches every program of a console. The engine decides what it
/// means; a zigame that waits for it stays, or the shell's prompt would come
/// back over a command that still runs. Windows alone: elsewhere this process
/// became the engine.
const windows_console = struct {
    const ctrl_c: u32 = 0;
    const ctrl_break: u32 = 1;

    fn leaveToEngine(event: u32) callconv(.winapi) i32 {
        return @intFromBool(event == ctrl_c or event == ctrl_break);
    }

    extern "kernel32" fn SetConsoleCtrlHandler(routine: *const fn (event: u32) callconv(.winapi) i32, add: i32) callconv(.winapi) i32;
};

test {
    _ = @import("engine_store_start_tests.zig");
}
