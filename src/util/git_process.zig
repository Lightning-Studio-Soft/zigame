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
    const found = (try program_path.find(std.heap.page_allocator, io, "git")) orelse return error.FileNotFound;
    git_path = found;
    return found;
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
    try scoped.appendSlice(allocator, &.{ git_dir, "--work-tree=." });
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
    };
    if (options.handle) |handle| return child_run.runHeld(allocator, io, run_options, handle);
    return child_run.runUnheld(allocator, io, run_options);
}
