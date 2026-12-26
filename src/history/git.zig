//! Running `git` for the history module: one small process runner with the same
//! identity fallback `ops.Session` uses (a fresh machine or a CI runner has no
//! `user.name`, and a checkpoint must never stop to ask "who are you").
//!
//! Deliberately a copy of the six lines in `src/ops/ops.zig` rather than an
//! import: `history` is plumbing under `ops`, not beside it, and the ops layer
//! must be free to change its own git helper without breaking history.
const std = @import("std");
const git_process = @import("../util/git_process.zig");
const child_run = @import("../util/child_run.zig");

const log = @import("../util/log.zig").scoped(.history);

/// Spawn failures only. A non-zero exit is data (`Output.ok`), not an error:
/// half of what we ask git is a probe whose "no" is the answer we want.
pub const Error = error{ GitFailed, OutOfMemory };

/// stdout/stderr of one `git` run. Free with `deinit`.
pub const Output = struct {
    /// The process exited 0.
    ok: bool,
    /// How the process ended. Kept because half of git's refusals say nothing
    /// at all on stderr — the exit code IS the message (see `exitText`).
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Output, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }

    /// stdout without surrounding whitespace (git ends almost everything in \n).
    pub fn trimmedOut(self: Output) []const u8 {
        return trim(self.stdout);
    }

    /// stderr without surrounding whitespace — what to put in a log line.
    pub fn trimmedErr(self: Output) []const u8 {
        return trim(self.stderr);
    }

    /// How the run ended, in words: `exited 1`. The signal payload is
    /// deliberately not printed — `std.posix.SIG` is `void` on Windows and an
    /// enum elsewhere, so there is no portable `{d}` for it.
    pub fn exitText(self: Output, buffer: []u8) []const u8 {
        return switch (self.term) {
            .exited => |code| std.fmt.bufPrint(buffer, "exited {d}", .{code}) catch "exited",
            .signal => "killed by a signal",
            .stopped => "stopped by a signal",
            .unknown => |code| std.fmt.bufPrint(buffer, "ended in an unknown way ({d})", .{code}) catch "ended in an unknown way",
        };
    }
};

/// Longest command echoed in a log line. A `git commit -m <a whole message>`
/// is cut rather than allowed to fill the drawer.
pub const max_command_len = 160;

/// `git a b c` as one string for a log line, cut with `…` past
/// `max_command_len`. The whole command, because "git config" names neither
/// which setting was read nor what for — the failure it produced at editor
/// startup on 2026-09-04 said exactly `git config:` and nothing else.
pub fn commandText(buffer: *[max_command_len]u8, args: []const []const u8) []const u8 {
    // The tail is reserved for the ellipsis, so cutting never has to check
    // whether it fits.
    var writer: std.Io.Writer = .fixed(buffer[0 .. buffer.len - ellipsis.len]);
    for (args, 0..) |arg, index| {
        if (index > 0) writer.writeByte(' ') catch return cutHere(buffer, writer.end);
        writer.writeAll(arg) catch return cutHere(buffer, writer.end);
    }
    return buffer[0..writer.end];
}

/// The `…` a cut command ends in (three bytes in UTF-8).
const ellipsis = "…";

fn cutHere(buffer: *[max_command_len]u8, written: usize) []const u8 {
    @memcpy(buffer[written..][0..ellipsis.len], ellipsis);
    return buffer[0 .. written + ellipsis.len];
}

/// Whether this repository has a commit identity, looked up once per runner —
/// and only when a command that records one runs (`recordsIdentity`).
pub const Identity = enum { unknown, configured, fallback };

/// The identity engine-made commits use when the user configured none — the
/// same pair `Project.create` and `ops.Session` fall back to.
pub const fallback_identity = [_][]const u8{ "-c", "user.name=zigame", "-c", "user.email=zigame@localhost" };

/// The subcommands that write an author, a committer or a tagger — the only
/// ones the identity fallback exists for. **A read never asks for the
/// identity**: looking it up first was one `git config` process in front of
/// every `log`, `rev-parse` and `for-each-ref`, a tenth of the strip's refresh
/// (docs/HISTORY.md). A ref move (`switch`, `branch`)
/// writes a reflog line, which git never refuses over a missing identity.
pub const identity_commands = [_][]const u8{ "commit", "tag", "revert", "merge", "cherry-pick", "am", "rebase", "notes", "stash" };

/// Whether `git <args>` records who did it (`identity_commands`).
pub fn recordsIdentity(args: []const []const u8) bool {
    if (args.len == 0) return false;
    for (identity_commands) |name| {
        if (std.mem.eql(u8, args[0], name)) return true;
    }
    return false;
}

/// Flags every invocation carries. `core.quotePath=false` keeps non-ASCII paths
/// literal in `status`, `diff --name-status` and `ls-tree`; with the default git
/// would hand us `"sc\303\250ne.json"` and every path comparison would miss.
pub const base_flags = [_][]const u8{ "-c", "core.quotePath=false" };

/// Put before `status` where nothing may be written: an ordinary `git status`
/// stores the file times it read back in the index.
pub const only_look = "--no-optional-locks";

/// `git` in one project root.
pub const Runner = struct {
    io: std.Io,
    /// Absolute project root; every command runs with this as its cwd.
    root: []const u8,
    identity: Identity = .unknown,
    /// Where the repository is, from `root` (`git_process.RunOptions`).
    repository: []const u8 = ".git",
    /// More flags for every command, after `base_flags`.
    flags: []const []const u8 = &.{},
    /// Who may end the command that runs (`git_process.RunOptions`); it then
    /// fails, and nothing is logged of it.
    handle: ?*child_run.Handle = null,

    /// Run `git <args>` in the root, with the fallback identity when the
    /// repository has none and the command records one. The caller reads
    /// `Output.ok`.
    pub fn run(self: *Runner, allocator: std.mem.Allocator, args: []const []const u8) Error!Output {
        const signs = recordsIdentity(args);
        if (signs and self.identity == .unknown) self.identity = self.detectIdentity(allocator);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "git");
        try argv.appendSlice(allocator, &base_flags);
        try argv.appendSlice(allocator, self.flags);
        if (signs and self.identity == .fallback) try argv.appendSlice(allocator, &fallback_identity);
        try argv.appendSlice(allocator, args);
        return self.spawn(allocator, argv.items);
    }

    /// `run`, but a non-zero exit is `error.GitFailed` with the failure logged
    /// and the answer is stdout, trimmed and owned by the caller.
    ///
    /// **Only for commands whose failure is a fault.** A command that answers
    /// "no" by exiting non-zero (`config --get`, `rev-parse --verify --quiet`,
    /// `symbolic-ref --quiet`) belongs in `probe` — routed here it both raises
    /// a fault out of a normal answer and logs a line with nothing in it.
    pub fn output(self: *Runner, allocator: std.mem.Allocator, args: []const []const u8) Error![]u8 {
        const result = try self.run(allocator, args);
        defer result.deinit(allocator);
        if (!result.ok) {
            logFailure(args, result);
            return error.GitFailed;
        }
        return allocator.dupe(u8, result.trimmedOut());
    }

    /// `output` to the last byte: for a list with `-z`, whose first record can begin
    /// with a space.
    pub fn list(self: *Runner, allocator: std.mem.Allocator, args: []const []const u8) Error![]u8 {
        const result = try self.run(allocator, args);
        if (!result.ok) {
            defer result.deinit(allocator);
            logFailure(args, result);
            return error.GitFailed;
        }
        allocator.free(result.stderr);
        return result.stdout;
    }

    /// `output` that answers null instead of failing: for probes whose "no" is
    /// an answer (does this ref exist, is HEAD on a branch, is this setting
    /// there). Logs nothing — a "no" is not a fault.
    pub fn probe(self: *Runner, allocator: std.mem.Allocator, args: []const []const u8) Error!?[]u8 {
        const result = try self.run(allocator, args);
        defer result.deinit(allocator);
        if (!result.ok) return null;
        return try allocator.dupe(u8, result.trimmedOut());
    }

    /// One `git config --get <key>`: **null means unset**, and unset is an
    /// answer, not a failure. `git config` exits 1 with an EMPTY stderr when a
    /// key is missing, so a strict read turns "this project has never set
    /// `zigame.mainline`" into `error(history): git config:` — a red status
    /// light with no message (seen at editor startup, 2026-09-04). Every
    /// config READ goes through this or `configMatching`; a config WRITE is a
    /// `succeeds` call, where a failure really is one.
    pub fn configValue(self: *Runner, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        const value = (try self.probe(allocator, &.{ "config", "--get", key })) orelse return null;
        // `--get` on a key set to the empty string exits 0 with nothing: same
        // answer as unset, one shape for the caller.
        if (value.len == 0) {
            allocator.free(value);
            return null;
        }
        return value;
    }

    /// `git config --get-regexp <pattern>`, whose "nothing matches" is exit 1
    /// with no message: an empty string, never a failure. Caller frees.
    pub fn configMatching(self: *Runner, allocator: std.mem.Allocator, pattern: []const u8) Error![]u8 {
        return (try self.probe(allocator, &.{ "config", "--get-regexp", pattern })) orelse
            allocator.dupe(u8, "") catch error.OutOfMemory;
    }

    /// Whether `git <args>` exits 0, discarding its output.
    pub fn succeeds(self: *Runner, allocator: std.mem.Allocator, args: []const []const u8) Error!bool {
        const result = try self.run(allocator, args);
        defer result.deinit(allocator);
        return result.ok;
    }

    fn spawn(self: *Runner, allocator: std.mem.Allocator, argv: []const []const u8) Error!Output {
        const options: git_process.RunOptions = .{ .repository = self.repository, .handle = self.handle };
        const result = git_process.runWith(allocator, self.io, self.root, argv, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Ended before it started.
            error.Canceled => return error.GitFailed,
            // No git on PATH, no permission, a killed process: one message, one
            // error. Everything above treats it as "git could not answer".
            else => {
                var command_buffer: [max_command_len]u8 = undefined;
                if (git_process.gitExecutable(self.io)) |_|
                    log.err("could not run {s}: {s}", .{ commandText(&command_buffer, argv), @errorName(err) })
                else |_|
                    log.err("Git is not on this computer, or not on PATH. Undo and the history need it, a free program (git-scm.com)", .{});
                return error.GitFailed;
            },
        };
        return .{
            .ok = result.term.success(),
            .term = result.term,
            .stdout = result.stdout,
            .stderr = result.stderr,
        };
    }

    /// `git config user.email` answers non-empty when any level configured one.
    /// Spawned directly rather than through `run`, which would ask for the
    /// identity it is establishing; **exit 1 here means unset**, which is why
    /// it reads `ok` instead of failing (`configValue`'s rule, one layer down).
    fn detectIdentity(self: *Runner, allocator: std.mem.Allocator) Identity {
        const result = self.spawn(allocator, &.{ "git", "config", "user.email" }) catch return .fallback;
        defer result.deinit(allocator);
        if (result.ok and result.trimmedOut().len > 0) return .configured;
        log.info("git has no user identity here; history commits as zigame <zigame@localhost>", .{});
        return .fallback;
    }
};

/// What a failed `git` run says in the log: **the command, then how it ended,
/// then whatever git printed** — and never nothing. `log.err("git {s}: {s}",
/// args[0], stderr)` gave `git config:` for a command that exits 1 in silence,
/// which named neither the setting nor the reason and lit the editor's status
/// light red with no way to find out why.
pub fn logFailure(args: []const []const u8, result: Output) void {
    var command_buffer: [max_command_len]u8 = undefined;
    const command = commandText(&command_buffer, args);
    var exit_buffer: [48]u8 = undefined;
    const exit = result.exitText(&exit_buffer);
    const message = result.trimmedErr();
    if (message.len > 0) {
        log.err("git {s} {s}: {s}", .{ command, exit, message });
    } else {
        log.err("git {s} {s} without a message", .{ command, exit });
    }
}

/// Trim the whitespace git leaves around single-value output.
pub fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

test {
    // The runner is reached through `history.zig`'s private `git` binding, and
    // an import is not a reference: without this line its tests never run.
    _ = @import("git_tests.zig");
}
