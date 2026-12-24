//! **What a take asks of git** (`upgrade_ops.zig`): which of its files a
//! checkpoint can hold, the checkpoint itself, and what a take that was cut
//! short left in the index. Everything goes through the project's own `git`
//! (`history/git.zig`), names its paths one by one, and answers in git's own
//! words why it did not do something.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const engine_store = @import("../package/engine_store.zig");
const files_mod = @import("../project/upgrade_files.zig");
const upgrade = @import("../project/upgrade.zig");
const git = @import("../history/git.zig");
const merge = @import("../history/merge.zig");

const Allocator = std.mem.Allocator;
const Runner = git.Runner;

pub const git_away = "git could not be run (the log says why)";

/// How long another git is waited for that has the index.
pub const Patience = enum {
    /// A look: the editor draws its frames meanwhile.
    none,
    some,

    fn milliseconds(self: Patience) u32 {
        return switch (self) {
            .none => 0,
            .some => if (builtin.is_test) 400 else 3000,
        };
    }
};

/// Paths, or why git does not say.
pub const Named = union(enum) { paths: []const []const u8, refused: []const u8 };

/// Whether the project's root is a repository of its own.
pub fn isRepository(arena: Allocator, runner: *Runner) bool {
    return files_mod.isThere(runner.io, std.fs.path.join(arena, &.{ runner.root, ".git" }) catch return true);
}

/// The commit the project is on, "" when it has none yet.
pub fn headOf(arena: Allocator, runner: *Runner) Allocator.Error!union(enum) { commit: []const u8, refused: []const u8 } {
    if (!isRepository(arena, runner)) return .{ .commit = "" };
    const head = runner.probe(arena, &.{ "rev-parse", "--verify", "-q", "HEAD" }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .refused = git_away };
    return .{ .commit = head orelse "" };
}

/// Whether the repository has the commit `name`.
pub fn knows(arena: Allocator, runner: *Runner, name: []const u8) Allocator.Error!bool {
    if (name.len == 0) return false;
    const whole = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{name});
    return runner.succeeds(arena, &.{ "cat-file", "-e", whole }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else false;
}

/// The last commit after `since`, up to `head`, whose message has the line
/// `subject`; null when there is none.
pub fn commitCalled(arena: Allocator, runner: *Runner, since: []const u8, head: []const u8, subject: []const u8) Allocator.Error!?[]const u8 {
    const range = try std.fmt.allocPrint(arena, "{s}..{s}", .{ since, head });
    const wanted = try std.fmt.allocPrint(arena, "--grep={s}", .{subject});
    const found = runner.run(arena, &.{ "rev-list", "--max-count=1", "--fixed-strings", wanted, range, "--" }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return if (found.ok and found.trimmedOut().len > 0) found.trimmedOut() else null;
}

/// Those of `paths` that are not the same in the commits `before` and `after`.
pub fn changedBetween(arena: Allocator, runner: *Runner, before: []const u8, after: []const u8, paths: []const []const u8) Allocator.Error!Named {
    return named(arena, runner, &.{ "diff-tree", "-r", "--no-renames", "--name-only", "-z", before, after }, paths, 0);
}

/// Those of `paths` whose content no checkpoint has.
pub fn unsavedOf(arena: Allocator, runner: *Runner, paths: []const []const u8) Allocator.Error!Named {
    return named(arena, runner, &.{ "status", "--porcelain", "-z", "--no-renames", "--untracked-files=all" }, paths, "XY ".len);
}

/// The paths a git command that only looks answers for `paths`: a name each,
/// behind `before_each` other bytes.
fn named(arena: Allocator, runner: *Runner, command: []const []const u8, paths: []const []const u8, before_each: usize) Allocator.Error!Named {
    var found: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < paths.len) {
        const some = paths[at..][0..onOneLine(paths[at..])];
        const words = try std.mem.concat(arena, []const u8, &.{ &.{ git.only_look, "--literal-pathspecs" }, command, &.{"--"}, some });
        const result = runner.run(arena, words) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .refused = git_away };
        if (!result.ok) return .{ .refused = try itsWords(arena, result) };
        var entries = std.mem.splitScalar(u8, result.stdout, 0);
        while (entries.next()) |entry| if (entry.len > before_each) try found.append(arena, entry[before_each..]);
        at += some.len;
    }
    return .{ .paths = found.items };
}

/// **Git's index as the last checkpoint has `paths`**; why not, when another git
/// keeps it. Nothing is asked of it where nothing of them is in it.
pub fn unstage(arena: Allocator, runner: *Runner, paths: []const []const u8, patience: Patience) Allocator.Error!?[]const u8 {
    if (paths.len == 0 or !isRepository(arena, runner)) return null;
    const staged = switch (try named(arena, runner, &.{ "diff", "--cached", "--no-ext-diff", "--no-renames", "--name-only", "-z" }, paths, 0)) {
        .paths => |some| some,
        .refused => |why| return why,
    };
    var at: usize = 0;
    while (at < staged.len) {
        const some = staged[at..][0..onOneLine(staged[at..])];
        const words = try std.mem.concat(arena, []const u8, &.{ &.{ "--literal-pathspecs", "reset", "-q", "--" }, some });
        if (try refusedBy(arena, runner, words, patience)) |why| return why;
        at += some.len;
    }
    return null;
}

/// What a checkpoint can hold of `changes`, and the paths it cannot: a file git
/// ignores is in none, so Undo could not bring it back. It stays as it is, and
/// zigame reads it as it is.
pub fn checkpointable(arena: Allocator, runner: *Runner, changes: []const upgrade.Change) api.Error!struct { []const upgrade.Change, []const []const u8 } {
    // As git takes them here and says them again: a name that begins with a
    // colon would be more than a name to it.
    const paths = try arena.alloc([]const u8, changes.len);
    for (changes, paths) |change, *path| path.* = try std.mem.concat(arena, u8, &.{ "./", change.path });
    var kept: std.ArrayList(upgrade.Change) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < paths.len) {
        const some = paths[at..][0..onOneLine(paths[at..])];
        const words = try std.mem.concat(arena, []const u8, &.{ &.{ "check-ignore", "--" }, some });
        const asked = runner.run(arena, words) catch return error.GitFailed;
        // It exits 1 when git ignores none of them.
        if (!asked.ok and !(asked.term == .exited and asked.term.exited == 1)) return error.GitFailed;
        for (some, changes[at..][0..some.len]) |path, change| {
            const is_ignored = if (some.len == 1) asked.ok else hasLine(asked.stdout, path);
            if (is_ignored) try ignored.append(arena, change.path) else try kept.append(arena, change);
        }
        at += some.len;
    }
    return .{ kept.items, ignored.items };
}

/// How many of `paths` go on one command line, one at least: Windows refuses a
/// line past 32,767 characters. One whose name git answers in quotes goes
/// alone, and then the exit code is the answer.
fn onOneLine(paths: []const []const u8) usize {
    var length: usize = 0;
    for (paths, 0..) |path, count| {
        const quoted = for (path) |byte| {
            if (byte == '"' or byte == '\\' or std.ascii.isControl(byte)) break true;
        } else false;
        length += path.len + "\"\" ".len;
        if (count > 0 and (quoted or length > 24_000)) return count;
        if (quoted) return 1;
    }
    return paths.len;
}

fn hasLine(text: []const u8, wanted: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, wanted)) return true;
    return false;
}

/// Why git did not do `words`, on one line and in its own; null when it did.
/// While another git has a lock it needs, it is asked again.
pub fn refusedBy(arena: Allocator, runner: *Runner, words: []const []const u8, patience: Patience) Allocator.Error!?[]const u8 {
    const pause = 50;
    var left = patience.milliseconds();
    while (true) : (left -= pause) {
        const result = runner.run(arena, words) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else git_away;
        if (result.ok) return null;
        // "Unable to create '…/.git/index.lock': File exists.", in any language.
        const locked = std.mem.indexOf(u8, result.stderr, ".lock") != null;
        if (!locked or left < pause) return try itsWords(arena, result);
        std.Io.sleep(runner.io, .fromMilliseconds(pause), .awake) catch {};
    }
}

fn itsWords(arena: Allocator, result: git.Output) Allocator.Error![]const u8 {
    var exit_buffer: [48]u8 = undefined;
    const said = if (result.trimmedErr().len > 0) result.trimmedErr() else if (result.trimmedOut().len > 0) result.trimmedOut() else result.exitText(&exit_buffer);
    const line = try arena.dupe(u8, said[0..@min(said.len, 400)]);
    for (line) |*byte| if (std.ascii.isControl(byte.*)) {
        byte.* = ' ';
    };
    return std.mem.trimEnd(u8, line, ". ");
}

/// The project's unsaved changes to `paths` made a checkpoint of their own
/// first, so the upgrade's holds only the upgrade and Undo of it leaves them.
/// Why not, when git does not.
pub fn saveFirst(arena: Allocator, runner: *Runner, folder: []const u8, paths: []const []const u8, subject: []const u8) Allocator.Error!?[]const u8 {
    // Only those: git adds no path that is not there yet.
    const unsaved = switch (try unsavedOf(arena, runner, paths)) {
        .paths => |some| some,
        .refused => |why| return why,
    };
    if (unsaved.len == 0) return null;
    var why: files_mod.Trouble = .{};
    const list = pathsFile(arena, runner.io, folder, "paths-unsaved", unsaved, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else try why.words(arena);
    if (try refusedBy(arena, runner, &.{ "add", "-A", "--pathspec-from-file", list, "--pathspec-file-nul" }, .some)) |said| return said;
    return refusedBy(arena, runner, &.{ "commit", "-q", "--no-verify", "-m", subject, "--pathspec-from-file", list, "--pathspec-file-nul" }, .some);
}

/// **The upgrade's checkpoint, ready to be made**: what git is given for it is
/// written before the first file goes into the project, so that nothing but git
/// can stop it afterwards.
pub const Commit = struct {
    /// Files of the try's folder that name the paths; null for none.
    written: ?[]const u8,
    removed: ?[]const u8,
    every: []const u8,

    pub fn of(arena: Allocator, io: std.Io, folder: []const u8, changes: []const upgrade.Change, trouble: *files_mod.Trouble) files_mod.Error!Commit {
        var written: std.ArrayList([]const u8) = .empty;
        var removed: std.ArrayList([]const u8) = .empty;
        var every: std.ArrayList([]const u8) = .empty;
        for (changes) |change| {
            try (if (change.how == .removed) &removed else &written).append(arena, change.path);
            try every.append(arena, change.path);
        }
        return .{
            .written = if (written.items.len == 0) null else try pathsFile(arena, io, folder, "paths-written", written.items, trouble),
            .removed = if (removed.items.len == 0) null else try pathsFile(arena, io, folder, "paths-removed", removed.items, trouble),
            .every = try pathsFile(arena, io, folder, "paths", every.items, trouble),
        };
    }

    /// Stage them and commit only them, whatever else the project has unsaved.
    /// Why git did not, in its words.
    pub fn make(self: Commit, arena: Allocator, runner: *Runner, subject: []const u8, body: []const u8) Allocator.Error!?[]const u8 {
        if (self.written) |list| {
            if (try refusedBy(arena, runner, &.{ "add", "--pathspec-from-file", list, "--pathspec-file-nul" }, .some)) |why| return why;
        }
        if (self.removed) |list| {
            if (try refusedBy(arena, runner, &.{ "rm", "-q", "--cached", "--ignore-unmatch", "--pathspec-from-file", list, "--pathspec-file-nul" }, .some)) |why| return why;
        }
        return refusedBy(arena, runner, &.{ "commit", "-q", "--no-verify", "-m", subject, "-m", body, "--pathspec-from-file", self.every, "--pathspec-file-nul" }, .some);
    }
};

/// `paths` in the file `name` of the try's folder, as `--pathspec-from-file`
/// reads them, so a thousand of them are no command line Windows refuses.
fn pathsFile(arena: Allocator, io: std.Io, folder: []const u8, name: []const u8, paths: []const []const u8, trouble: *files_mod.Trouble) files_mod.Error![]const u8 {
    var list: std.Io.Writer.Allocating = .init(arena);
    for (paths) |path| list.writer.print("{s}{s}\x00", .{ merge.literal_magic, path }) catch return error.OutOfMemory;
    const path = try std.fs.path.join(arena, &.{ folder, name });
    engine_store.writeWhole(arena, io, path, list.written()) catch |err| return (files_mod.Watch{ .trouble = trouble }).failed(path, .written, err);
    return path;
}
