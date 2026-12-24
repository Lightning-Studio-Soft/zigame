//! **A history begins** (docs/HISTORY.md → "A project without a history"):
//! what is in the project's folder and is the game becomes the first commit
//! of a repository. Git reads and packs every file for it, minutes for
//! gigabytes, so it touches no Session and runs on any thread
//! (`ops/history_background.zig` has one for it), and another thread may stop
//! it. **Stopped or failed, it leaves the project as it was:**
//!
//! - **Nothing at `.git`:** the repository is made aside, in
//!   `.zigame/beginning/`, and takes its place at `.git` once its commit is
//!   there. One that the computer's end cut off is deleted by the next start.
//! - **A `.git` without a commit** (a `git init` by hand): the commit is made
//!   in that one. Until then only what `git add` had packed or staged stays in
//!   it, as one by hand would leave it.
//!
//! Reading the files can be stopped, and so can the commit, which may wait for a
//! signing program or a hook. What is between them takes a moment and is always
//! finished.
const std = @import("std");
const git = @import("git.zig");
const left_out = @import("left_out.zig");
const child_run = @import("../util/child_run.zig");
const held_file = @import("../util/held_file.zig");
const shared_file = @import("../util/shared_file.zig");
const log = @import("../util/log.zig").scoped(.history);

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Where a repository is made, from the project's folder.
pub const aside_folder = ".zigame/beginning";
/// Held while a history begins, so that two zigames never begin one together.
pub const lock_file = ".zigame/beginning.lock";

/// `Stopped`: another thread ended it (`Request.handle`), or the editor closes.
pub const Error = git.Error || error{Stopped};

pub const Request = struct {
    /// Absolute, the project's folder.
    root: []const u8,
    /// There is a `.git`, and no commit in it.
    has_repository: bool,
    /// What the first commit is called.
    subject: []const u8,
    /// What is not the game, as the text of a `.gitignore`.
    leave_out: []const u8,
    /// The files and folders of it that stay out also when somebody staged one.
    never: []const []const u8,
    /// The same for what stays out by its name, in any folder, as git's pathspecs.
    never_named: []const []const u8 = &.{},
    /// Who may stop it from another thread. Null: nobody.
    handle: ?*child_run.Handle = null,

    fn stopped(self: Request) bool {
        const handle = self.handle orelse return false;
        return handle.isEnded() or child_run.closing();
    }
};

/// No process of the repository's own may live on after a command: on Windows
/// it would hold the folder that is about to be renamed.
const flags = [_][]const u8{ "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-c", "core.fsmonitor=false" };

/// Begin the history of the project in `request.root`, which has none. Blocks
/// until it is there. Why it is not, is in the log (nothing when `Stopped`).
pub fn begin(arena: Allocator, io: std.Io, request: Request) Error!void {
    const lock = try takeLock(arena, io, request.root);
    defer if (lock) |file| file.close(io);
    if (request.has_repository) return inPlace(arena, io, request);
    return aside(arena, io, request);
}

/// Null where files have no locks: it goes on without.
fn takeLock(arena: Allocator, io: std.Io, root: []const u8) Error!?std.Io.File {
    const path = try std.fs.path.join(arena, &.{ root, lock_file });
    if (std.fs.path.dirname(path)) |parent| Dir.cwd().createDirPath(io, parent) catch {};
    return shared_file.create(.cwd(), io, path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => {
            log.err("another zigame is beginning this project's history", .{});
            return error.GitFailed;
        },
        else => null,
    };
}

fn aside(arena: Allocator, io: std.Io, request: Request) Error!void {
    const folder = try std.fs.path.join(arena, &.{ request.root, aside_folder });
    const made = try std.fs.path.join(arena, &.{ folder, ".git" });
    const wanted = try std.fs.path.join(arena, &.{ request.root, ".git" });
    deleteFolder(io, folder) catch |err| return refused("could not delete", folder, err);
    defer deleteFolder(io, folder) catch |err| log.warn("could not delete {s}: {s}", .{ folder, @errorName(err) });
    Dir.cwd().createDirPath(io, folder) catch |err| return refused("could not make", folder, err);
    {
        // Run in there, so that git writes no working tree into its settings.
        var fresh: git.Runner = .{ .io = io, .root = folder };
        _ = try fresh.output(arena, &.{ "init", "-q" });
        // As a new project's (`Project.gitInit`).
        _ = try fresh.output(arena, &.{ "config", "core.autocrlf", "false" });
    }
    try leaveOut(arena, io, request, folder);
    var runner: git.Runner = .{ .io = io, .root = request.root, .repository = aside_folder ++ "/.git", .flags = &flags };
    try addAll(arena, &runner, request);
    try commit(arena, &runner, request);

    if (isThere(io, wanted)) {
        log.err("something else made a .git here meanwhile, and that one stays: {s}", .{wanted});
        return error.GitFailed;
    }
    // A virus scanner reads each new file of it, for seconds when there are many.
    var tries: held_file.Tries = .{};
    tries.left *= 40;
    while (true) return Dir.cwd().rename(made, Dir.cwd(), wanted, io) catch |err| {
        if (request.stopped()) return error.Stopped;
        if (tries.again(io, err)) continue;
        return refused("the history is made but could not be put at", wanted, err);
    };
}

fn inPlace(arena: Allocator, io: std.Io, request: Request) Error!void {
    var runner: git.Runner = .{ .io = io, .root = request.root, .flags = &flags };
    // The one that had the lock before may just have begun it.
    if (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) != null) {
        log.err("the history of this project began just now, somewhere else", .{});
        return error.GitFailed;
    }
    try leaveOut(arena, io, request, request.root);
    const given = try runner.output(arena, &.{ "rev-parse", "--git-path", "index.lock" });
    const index_lock = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(arena, &.{ request.root, given });
    const another_works = isThere(io, index_lock);
    takeIn(arena, &runner, request) catch |err| {
        // A git that is killed leaves it behind, and no other could work then.
        if (err == error.Stopped and !another_works) deleteOne(io, index_lock);
        return err;
    };
}

fn takeIn(arena: Allocator, runner: *git.Runner, request: Request) Error!void {
    try addAll(arena, runner, request);
    // `leave_out` says nothing of a file that somebody staged by hand. It stays on the disk.
    const unstage = [_][]const u8{ "rm", "-r", "-q", "-f", "--cached", "--ignore-unmatch", "--" };
    for ([_][]const []const u8{ request.never, request.never_named }) |places| {
        if (places.len > 0) _ = try runner.output(arena, try std.mem.concat(arena, []const u8, &.{ &unstage, places }));
    }
    try commit(arena, runner, request);
}

/// Into the own list of the repository in `folder`.
fn leaveOut(arena: Allocator, io: std.Io, request: Request, folder: []const u8) Error!void {
    left_out.ensureAll(arena, io, request.root, folder, request.leave_out) catch |err| return switch (err) {
        error.IoFailed => refused("could not write what it leaves out into the .git of", folder, err),
        else => |told| told,
    };
}

/// The long part. Somebody goes on working meanwhile, and one file that is
/// deleted after git has listed it ends the whole of it: git is asked again.
fn addAll(arena: Allocator, runner: *git.Runner, request: Request) Error!void {
    const args = [_][]const u8{ "add", "-A" };
    var tries_left: u8 = 3;
    while (true) {
        const added = try stoppable(arena, runner, request, &args);
        if (added.ok) return;
        tries_left -= 1;
        if (tries_left == 0) {
            git.logFailure(&args, added);
            return error.GitFailed;
        }
        log.info("git is asked again to take the files in: {s}", .{added.trimmedErr()});
    }
}

fn commit(arena: Allocator, runner: *git.Runner, request: Request) Error!void {
    const args = [_][]const u8{ "commit", "-q", "-m", request.subject };
    const made = try stoppable(arena, runner, request, &args);
    if (made.ok) return;
    git.logFailure(&args, made);
    return error.GitFailed;
}

/// Git at what may take long, which `request.handle` ends.
fn stoppable(arena: Allocator, runner: *git.Runner, request: Request, args: []const []const u8) Error!git.Output {
    runner.handle = request.handle;
    defer runner.handle = null;
    const result = runner.run(arena, args) catch |err| return if (request.stopped()) error.Stopped else err;
    return if (!result.ok and request.stopped()) error.Stopped else result;
}

fn refused(what: []const u8, path: []const u8, err: anyerror) Error {
    log.err("the history did not begin: {s} {s} ({s})", .{ what, path, @errorName(err) });
    return error.GitFailed;
}

fn isThere(io: std.Io, path: []const u8) bool {
    _ = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// On Windows a program that was just ended lets go of its files a moment later.
fn deleteFolder(io: std.Io, path: []const u8) Dir.DeleteTreeError!void {
    var tries: held_file.Tries = .{};
    tries.left *= 4;
    while (true) return Dir.cwd().deleteTree(io, path) catch |err| {
        if (tries.again(io, err)) continue;
        return err;
    };
}

fn deleteOne(io: std.Io, path: []const u8) void {
    var tries: held_file.Tries = .{};
    tries.left *= 4;
    while (true) return Dir.cwd().deleteFile(io, path) catch |err| {
        if (err == error.FileNotFound) return;
        if (tries.again(io, err)) continue;
        return log.warn("could not delete {s}: {s}", .{ path, @errorName(err) });
    };
}

test {
    _ = @import("beginning_tests.zig");
}
