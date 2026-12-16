//! **Fetching a package** — one git revision of one repository, checked out
//! into a scratch folder the caller then copies from (docs/PROJECT_FORMAT.md →
//! "Packages"). No store, no index, no account: a URL and a
//! revision are the whole address.
//!
//! Every git process goes through `util/git_process.zig`, rooted at the
//! scratch folder, so git never discovers the project's repository (or one
//! above it) while it works:
//!
//! ```
//! git init -q                                            the scratch repository
//! git fetch -q --no-tags -- <url> <rev|HEAD>             one revision
//! git fetch -q --no-tags -- <url> +refs/heads/*… +refs/tags/*…   only when that failed (a short sha)
//! git rev-parse --verify -q <FETCH_HEAD|rev>^{commit}   the commit id that is recorded
//! git checkout -q --detach --force <commit>              the files
//! ```
//!
//! What a stranger's repository cannot do to the machine it is fetched onto:
//! a URL or a revision that starts with `-` is refused (git would read it as an
//! option), the `ext::` transport (which runs a command) is switched off for
//! the fetch, and the checkout writes symlinks as plain files
//! (`core.symlinks=false`) and never converts line endings
//! (`core.autocrlf=false`), so what lands is exactly the commit's bytes.
const std = @import("std");
const git_process = @import("../util/git_process.zig");
const entries = @import("entries.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.packages);

/// What a fetch produced.
pub const Fetched = struct {
    /// The full commit id the files came from.
    commit: [40]u8,
};

/// Why a fetch failed.
pub const Error = error{
    /// The URL or the revision is not something this engine will hand git.
    InvalidReference,
    /// git is missing, the URL could not be fetched, or the revision does not
    /// exist there. `Failure.message` has git's own words.
    FetchFailed,
    /// The scratch folder could not be made.
    IoFailed,
    OutOfMemory,
};

/// Why a fetch failed, in git's words (the last line it printed), for the doors.
pub const Failure = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    /// The words, or "" when none were kept.
    pub fn message(self: *const Failure) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Keep the line that says what went wrong: git's first `fatal:` or
    /// `error:` line (without the prefix), else the last non-empty line —
    /// git follows the reason with advice ("Please make sure you have the
    /// correct access rights…") that says nothing about this repository.
    fn set(self: *Failure, text: []const u8) void {
        var chosen: []const u8 = "";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            inline for (.{ "fatal: ", "error: " }) |prefix| {
                if (std.mem.startsWith(u8, line, prefix)) {
                    self.copy(line[prefix.len..]);
                    return;
                }
            }
            chosen = line;
        }
        self.copy(chosen);
    }

    fn copy(self: *Failure, line: []const u8) void {
        self.len = @min(line.len, self.buffer.len);
        @memcpy(self.buffer[0..self.len], line[0..self.len]);
    }
};

/// Fetch `url` at `rev` (null: the repository's default branch, its `HEAD`)
/// into `scratch_dir`, which must not exist yet and is left behind for the
/// caller to copy from and delete. `url` is passed to git as it is: a local
/// path must be absolute, since git runs in the scratch folder.
pub fn fetch(allocator: Allocator, io: std.Io, scratch_dir: []const u8, url: []const u8, rev: ?[]const u8, failure: *Failure) Error!Fetched {
    if (!entries.validUrl(url)) return error.InvalidReference;
    if (rev) |text| if (!entries.validRev(text)) return error.InvalidReference;
    std.Io.Dir.cwd().createDirPath(io, scratch_dir) catch return error.IoFailed;

    try run(allocator, io, scratch_dir, &.{ "git", "init", "-q" }, failure);
    const wanted = rev orelse "HEAD";
    const direct = run(allocator, io, scratch_dir, &.{ "git", "-c", "protocol.ext.allow=never", "fetch", "-q", "--no-tags", "--", url, wanted }, failure);
    var resolve_target: []const u8 = "FETCH_HEAD^{commit}";
    var target_buffer: [entries.max_rev_len + 16]u8 = undefined;
    direct catch |err| switch (err) {
        error.FetchFailed => {
            // A short commit id or an unadvertised one: fetch every branch and
            // tag, then let rev-parse find it. No `rev` means the default
            // branch itself could not be read, and nothing else will help.
            const text = rev orelse return error.FetchFailed;
            try run(allocator, io, scratch_dir, &.{
                "git",                                  "-c",                       "protocol.ext.allow=never", "fetch", "-q", "--no-tags", "--", url,
                "+refs/heads/*:refs/remotes/package/*", "+refs/tags/*:refs/tags/*",
            }, failure);
            resolve_target = std.fmt.bufPrint(&target_buffer, "{s}^{{commit}}", .{text}) catch return error.InvalidReference;
        },
        else => |other| return other,
    };

    const parsed = output(allocator, io, scratch_dir, &.{ "git", "rev-parse", "--verify", "-q", resolve_target }, failure) catch |err| switch (err) {
        error.FetchFailed => {
            var words: [entries.max_rev_len + 64]u8 = undefined;
            failure.set(std.fmt.bufPrint(&words, "no branch, tag or commit called \"{s}\" in that repository", .{rev orelse "HEAD"}) catch "no such revision in that repository");
            return error.FetchFailed;
        },
        else => |other| return other,
    };
    defer allocator.free(parsed);
    const commit_text = std.mem.trim(u8, parsed, " \t\r\n");
    if (!entries.isCommitId(commit_text)) {
        failure.set("the revision is not a commit");
        return error.FetchFailed;
    }
    var fetched: Fetched = .{ .commit = undefined };
    @memcpy(&fetched.commit, commit_text);

    try run(allocator, io, scratch_dir, &.{
        "git",      "-c", "core.autocrlf=false", "-c",      "core.symlinks=false", "-c", "advice.detachedHead=false",
        "checkout", "-q", "--detach",            "--force", commit_text,
    }, failure);
    return fetched;
}

fn run(allocator: Allocator, io: std.Io, root: []const u8, argv: []const []const u8, failure: *Failure) Error!void {
    const text = try output(allocator, io, root, argv, failure);
    allocator.free(text);
}

/// `argv` at `root`; its stdout (caller frees), or `FetchFailed` with the
/// failure's words.
fn output(allocator: Allocator, io: std.Io, root: []const u8, argv: []const []const u8, failure: *Failure) Error![]u8 {
    const result = git_process.run(allocator, io, root, argv) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            failure.set("git could not be started (is it installed and on PATH?)");
            log.warn("package fetch: git {s}: {s}", .{ argv[1], @errorName(err) });
            return error.FetchFailed;
        },
    };
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        allocator.free(result.stdout);
        failure.set(if (result.stderr.len > 0) result.stderr else "git failed");
        log.warn("package fetch: git {s}: {s}", .{ subcommand(argv), failure.message() });
        return error.FetchFailed;
    }
    return result.stdout;
}

/// The git subcommand of an argv (after any `-c key=value` pairs), for the log.
fn subcommand(argv: []const []const u8) []const u8 {
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        if (std.mem.eql(u8, argv[index], "-c")) {
            index += 1;
            continue;
        }
        return argv[index];
    }
    return "?";
}

test {
    _ = @import("fetch_tests.zig");
}
