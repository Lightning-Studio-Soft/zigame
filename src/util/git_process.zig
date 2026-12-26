//! Git belongs to the opened project, never to a repository above it — and the
//! `git` that runs is the one on `PATH`, never a `git.exe` / `git.cmd` sitting
//! in the project (the 2026-09-26 pass: Windows looks for a
//! bare program name in the child's working directory first).
const std = @import("std");
const builtin = @import("builtin");
const child_run = @import("child_run.zig");
const program_path = @import("program_path.zig");

/// Every `git` process `run` has started in this process, ever. The seam the
/// history cost tests count with (docs/HISTORY.md):
/// read it before and after the call being measured. A `git` process costs
/// ~30 ms on Windows before it does anything, so this number IS the latency.
var spawned: std.atomic.Value(usize) = .init(0);

/// How many `git` processes `run` has started so far (monotonic).
pub fn spawnCount() usize {
    return spawned.load(.monotonic);
}

/// The absolute path of `git` on `PATH`, found once per process (the PATH of a
/// running process does not change under it). Owned by the page allocator for
/// the life of the process.
var git_path: ?[]u8 = null;
var git_path_mutex: std.Io.Mutex = .init;

/// The `git` this process runs: an absolute path from `PATH`, or
/// `error.FileNotFound` when there is none — the same error a spawn of a
/// missing program gives, so every caller's "git is not installed" path holds.
pub fn gitExecutable(io: std.Io) error{ FileNotFound, OutOfMemory }![]const u8 {
    git_path_mutex.lockUncancelable(io);
    defer git_path_mutex.unlock(io);
    if (git_path) |known| return known;
    const found = try locate(std.heap.page_allocator, io, .{}) orelse return error.FileNotFound;
    git_path = found;
    return found;
}

/// Look for it anew at the next call: somebody brought another one meanwhile. The old path
/// stays readable, for a git that is running.
pub fn forget(io: std.Io) void {
    git_path_mutex.lockUncancelable(io);
    defer git_path_mutex.unlock(io);
    git_path = null;
}

/// Where `locate` looks: at this computer as the process sees it, or, once a `path` is
/// named, only in what is named here. So a test that names its own folders never finds the
/// Git of the computer it runs on.
pub const Where = struct {
    /// `PATH`.
    path: ?[]const u8 = null,
    /// `ProgramFiles` and `LOCALAPPDATA` (Windows).
    program_files: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
    /// Where a test keeps a Mac's folders.
    root: []const u8 = "",

    /// Windows' `ProgramFiles` and `LOCALAPPDATA` to look in; `environ` is the process's.
    pub fn installFolders(self: Where, environ: *const std.process.Environ.Map) [2]?[]const u8 {
        if (self.path != null) return .{ self.program_files, self.local_app_data };
        return .{ self.program_files orelse environ.get("ProgramFiles"), self.local_app_data orelse environ.get("LOCALAPPDATA") };
    }
};

/// **The Git that can be used here**, owned by the caller: the one on `PATH`, or on
/// Windows the one in its installer's folder (an editor that was open while Git was
/// installed keeps the `PATH` it was started with), or the one zigame loaded itself. Null without one, and for a Mac's
/// stand-in: running that opens a window of Apple's that nobody asked for.
pub fn locate(allocator: std.mem.Allocator, io: std.Io, where: Where) error{OutOfMemory}!?[]u8 {
    const on_path = if (where.path) |path| try program_path.findIn(allocator, io, "git", path, null) else try program_path.find(allocator, io, "git");
    if (on_path) |path| {
        if (builtin.os.tag != .macos or try worksOnMac(allocator, io, path, where.root)) return path;
        allocator.free(path);
        return null;
    }
    if (builtin.os.tag != .windows) return null;
    var environ = program_path.readEnviron(allocator) catch return error.OutOfMemory;
    defer environ.deinit();
    const programs, const local = where.installFolders(&environ);
    // The person's own Git before the one zigame loaded (`agent/setup_git.zig`).
    for ([_]?[]const u8{ programs, local, local }, [_][]const u8{ "Git\\cmd\\git.exe", "Programs\\Git\\cmd\\git.exe", "zigame\\tools\\git\\cmd\\git.exe" }) |folder, below| {
        const path = try std.fs.path.join(allocator, &.{ folder orelse continue, below });
        if (isFile(io, path)) return path;
        allocator.free(path);
    }
    return null;
}

/// Where a Mac has the git that its /usr/bin/git only stands in for: with Apple's
/// developer tools, wherever those are.
const mac_git = [_][]const u8{
    "/Library/Developer/CommandLineTools/usr/bin/git",
    "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    "/var/db/xcode_select_link/usr/bin/git",
};

/// Whether the git at `path` is one. Every Mac has a /usr/bin/git: without the
/// developer tools it only opens a window that asks to install them, so it is never
/// started to find out. `root` is where a test keeps the Mac's folders.
pub fn worksOnMac(allocator: std.mem.Allocator, io: std.Io, path: []const u8, root: []const u8) error{OutOfMemory}!bool {
    if (!std.mem.startsWith(u8, path, root) or !std.mem.eql(u8, path[root.len..], "/usr/bin/git")) return true;
    for (mac_git) |place| {
        const real = try std.mem.concat(allocator, u8, &.{ root, place });
        defer allocator.free(real);
        if (isFile(io, real)) return true;
    }
    return false;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind != .directory;
}

/// The most a `git` call may print. A scene may be 64 MiB
/// (`serialization.max_scene_bytes`) and `ls-tree -r -l` of a big project runs
/// to megabytes; the old 1 MiB cap turned both into `GitFailed`.
/// Memory is taken only as the output arrives.
pub const max_output_bytes: usize = 256 << 20;

/// A TEST's `git` reads none of the person's own settings: their global config
/// (`init.defaultBranch`, signing, hooks) would otherwise decide what a test
/// repository looks like — an `init.defaultBranch = main` turned the history
/// tests' `master` into `main` once POSIX children inherited `HOME`
/// (`blocking_io.inheritProcessEnviron`). The identity is then the code's own
/// fallback, as on a fresh machine (`history/git.zig`). Set here, per spawn,
/// and not on the build's Run step: `Run.setEnvironmentVariable` freezes the
/// WHOLE environment at configure time, and a cached configuration then runs
/// the tests with another shell's `LD_LIBRARY_PATH` (docs/TESTING.md). The
/// SYSTEM config goes too: Xcode's git ships one that sets
/// `init.defaultBranch = main` (`/Applications/Xcode.app/…/git-core/gitconfig`),
/// which failed the same three tests on the Mac (2026-11-11). POSIX only:
/// Windows' test git already runs without `HOME`, unmeasured otherwise.
const isolate_global_config = builtin.is_test and builtin.os.tag != .windows;

/// The process environment with no global and no system config for git.
fn isolatedEnviron(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var environ = try program_path.readEnviron(allocator);
    errdefer environ.deinit();
    try environ.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try environ.put("GIT_CONFIG_NOSYSTEM", "1");
    return environ;
}

/// Run an argv beginning with `git` at a project root. Explicit paths disable
/// Git's ancestor search and override inherited GIT_DIR / GIT_WORK_TREE.
/// `init` still creates a new local repository; a missing repository otherwise
/// exits nonzero. Git itself resolves linked-worktree `.git` files. `argv[0]`
/// is replaced by `gitExecutable`: only the `git` on `PATH` ever runs.
pub fn run(allocator: std.mem.Allocator, io: std.Io, root: []const u8, argv: []const []const u8) !std.process.RunResult {
    return runWith(allocator, io, root, argv, .{});
}

/// What `runWith` changes about the child.
pub const RunOptions = struct {
    /// False: git never stops to ask on a terminal for a user name or a
    /// password (`GIT_TERMINAL_PROMPT=0`, and Git Credential Manager's
    /// `GCM_INTERACTIVE=never`): a push the editor makes for the person (a
    /// kept lane's upload, `lanes/keep.zig`) fails and says why instead of
    /// waiting on a prompt nobody sees. Their credential helper and keys
    /// still answer.
    prompt: bool = true,
    /// Where the repository is, from `root`: another place than the project's
    /// own only while one is made (`history/beginning.zig`).
    repository: []const u8 = ".git",
    /// Who may end git from another thread. It leaves its lock file behind
    /// then, so only for whoever clears that away. Null: nobody.
    handle: ?*child_run.Handle = null,
    /// So long git may take, `error.Timeout` past it (without a `handle`): only for
    /// what holds no lock file while it waits.
    timeout: std.Io.Timeout = .none,
};

/// The longest command line Windows takes. A test's git takes no longer one on
/// any system, so a list of paths that grows with the project is caught where
/// it is written: it goes through a file (`--pathspec-from-file`).
const max_command_line = 32_767;

/// `run`, with `options`.
pub fn runWith(allocator: std.mem.Allocator, io: std.Io, root: []const u8, argv: []const []const u8, options: RunOptions) !std.process.RunResult {
    var scoped: std.ArrayList([]const u8) = .empty;
    defer scoped.deinit(allocator);
    try scoped.append(allocator, try gitExecutable(io));
    const git_dir = try std.fmt.allocPrint(allocator, "--git-dir={s}", .{options.repository});
    defer allocator.free(git_dir);
    // Who signs commits may have git say so wherever it shows one, on the lines before what was asked for.
    try scoped.appendSlice(allocator, &.{ "-c", "log.showSignature=false", git_dir, "--work-tree=." });
    try scoped.appendSlice(allocator, argv[1..]);
    if (builtin.is_test) {
        var length: usize = 0;
        for (scoped.items) |word| length += word.len + 1;
        if (length > max_command_line) return error.CommandLineTooLong;
    }
    var environ: ?std.process.Environ.Map = if (isolate_global_config)
        try isolatedEnviron(allocator)
    else if (!options.prompt)
        try program_path.readEnviron(allocator)
    else
        null;
    defer if (environ) |*map| map.deinit();
    if (!options.prompt) {
        try environ.?.put("GIT_TERMINAL_PROMPT", "0");
        try environ.?.put("GCM_INTERACTIVE", "never");
    }
    _ = spawned.fetchAdd(1, .monotonic);
    const run_options: std.process.RunOptions = .{
        .argv = scoped.items,
        .cwd = .{ .path = root },
        .environ_map = if (environ) |*map| map else null,
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(1 << 20),
        .timeout = options.timeout,
    };
    if (options.handle) |handle| return child_run.runHeld(allocator, io, run_options, handle);
    if (options.timeout != .none) return child_run.runUnheldTimed(allocator, io, run_options);
    return child_run.runUnheld(allocator, io, run_options);
}
