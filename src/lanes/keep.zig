//! **Kept copies**.
//! Taking a lane away keeps its branch as `fork/<name>`
//! (`lane.remove`); this file marks such a fork as the lane's, holds the
//! number of them to the person's limit, oldest first, and uploads one to the
//! project's git remote when the person turned that on.
//!
//! **How a lane's fork is told from the person's own.** In the fork's own git
//! settings, beside the name and the time `History.fork` keeps there
//! (`branch.fork/<slug>.description`, `.zigame-created`):
//! `branch.fork/<slug>.zigame-lane` is the lane it was kept from and
//! `.zigame-lane-tip` its tip at that moment. Git moves that section with a
//! rename and deletes it with the branch, so the mark cannot outlive or
//! wander from its fork, and a fork the person made (`fork`, `make main
//! line`'s kept line, plain `git branch`) never has it. A kept fork the
//! person has since built on (its tip moved), or has checked out anywhere, is
//! theirs now: it is neither counted nor deleted. A trailer would need a new
//! commit on the lane's work; a ref of our own would not be the `fork/` the
//! history panel lists; a record file would go stale under plain git.
//!
//! **The settings** are the person's, for every project (`Settings`, kept in
//! `lanes.json` beside `signing.json` and `tripo.json`), so the editor's
//! Settings → Lanes, `zigame lanes <dir> settings` and every `lane_rm` read
//! the same file. None is read or written in a test build unless the host
//! names one (`lane_ops.Host.settings_file`).
//!
//! **Nothing goes to the network by default** (AGENTS.md rule 6): `upload`
//! is off until the person turns it on. A push runs the person's own git, with
//! their remote and credentials, through `util/git_process.zig`, and never
//! stops to ask for a password (`RunOptions.prompt`): a failed one keeps the
//! branch and says why.
const std = @import("std");
const builtin = @import("builtin");
const git_mod = @import("../history/git.zig");
const git_process = @import("../util/git_process.zig");
const whole_file = @import("../util/whole_file.zig");
const signing = @import("../package/signing.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.lanes);

/// How many lanes' forks a project keeps when the person never chose: a full
/// round of subagents (Claude Code runs at most 20 at once) stays, and the
/// history panel's Forks list stays short enough to read. A fork is a branch:
/// the lane's folder is already gone, and its commits share the project's
/// object store.
pub const default_max_kept: u32 = 20;
/// The largest limit a person can set.
pub const max_max_kept: u32 = 1000;
/// The person's settings file, beside `signing.json`.
pub const file_name = "lanes.json";
/// Largest `lanes.json` read.
pub const max_file_bytes: usize = 16 * 1024;

/// The fork's git settings this file keeps (under `branch.<fork>.`).
pub const key_lane = "zigame-lane";
pub const key_tip = "zigame-lane-tip";
/// Shared with `History.fork`: when the fork was made (here: kept).
pub const key_created = "zigame-created";
/// The remote a kept fork was uploaded to.
pub const key_uploaded = "zigame-uploaded";

/// The person's choices about kept copies.
pub const Settings = struct {
    /// Lanes' forks kept per project; the oldest past it are deleted when the
    /// next one is kept. 0 keeps none.
    max_kept: u32 = default_max_kept,
    /// Push each kept fork to the project's git remote. Off by default.
    upload: bool = false,
};

pub const Error = error{ GitFailed, OutOfMemory };

/// Where the person's `lanes.json` is: beside `signing.json`. Null in a test
/// build (a test names its own) or when the machine has no config folder.
/// Caller frees.
pub fn defaultPath(allocator: Allocator) ?[]u8 {
    if (builtin.is_test) return null;
    var environ = signing.readEnviron(allocator) catch return null;
    defer environ.deinit();
    const beside = signing.configPathFrom(allocator, &environ) orelse return null;
    defer allocator.free(beside);
    const dir = std.fs.path.dirname(beside) orelse return null;
    return std.fs.path.join(allocator, &.{ dir, file_name }) catch null;
}

/// The settings in `path`; the defaults when there is none, or it is missing
/// or unreadable.
pub fn load(arena: Allocator, io: std.Io, path: ?[]const u8) Settings {
    return (loadToChange(arena, io, path orelse return .{}) catch null) orelse .{};
}

/// `load`, for whoever writes the file after it: null when there is none, and
/// one that cannot be read is an error, never the defaults written over it.
pub fn loadToChange(arena: Allocator, io: std.Io, path: []const u8) !?Settings {
    return parse(arena, try whole_file.read(arena, io, path, max_file_bytes) orelse return null);
}

/// Settings from `bytes`, read as a stranger's: unknown keys and wrong types
/// are ignored, the limit is clamped into `0..max_max_kept`.
pub fn parse(arena: Allocator, bytes: []const u8) Settings {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return .{};
    if (value != .object) return .{};
    var settings: Settings = .{};
    if (value.object.get("max_kept")) |field| if (field == .integer) {
        settings.max_kept = @intCast(std.math.clamp(field.integer, 0, max_max_kept));
    };
    if (value.object.get("upload")) |field| if (field == .bool) {
        settings.upload = field.bool;
    };
    return settings;
}

/// Write `settings` to `path` (its folder made when missing).
pub fn save(arena: Allocator, io: std.Io, path: []const u8, settings: Settings) !void {
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .version = @as(u32, 1),
        .max_kept = @min(settings.max_kept, max_max_kept),
        .upload = settings.upload,
    }, .{ .whitespace = .indent_2 });
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try whole_file.replace(io, path, json, .{ .in_place = true });
}

// ─── marking a kept fork ────────────────────────────────────────────────

/// What `mark` writes about a lane's fork.
pub const Mark = struct {
    /// `fork/<slug>`.
    branch: []const u8,
    /// The lane's name.
    lane: []const u8,
    /// What the lane was for (its label); the fork's name in the history
    /// panel, else `lane <name>`.
    label: []const u8 = "",
    /// Its tip now.
    tip: []const u8,
    /// Unix seconds: when it was kept (the history panel's "when", and the
    /// limit's order).
    now: i64,
};

/// Mark `branch` as a lane's kept fork (`key_lane`, `key_tip`), with a name and
/// a time the history panel reads as any fork's.
pub fn mark(arena: Allocator, io: std.Io, root: []const u8, what: Mark) Error!void {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const name = if (what.label.len > 0) what.label else try std.fmt.allocPrint(arena, "lane {s}", .{what.lane});
    const now = try std.fmt.allocPrint(arena, "{d}", .{what.now});
    const pairs = [_][2][]const u8{
        .{ "description", name },
        .{ key_created, now },
        .{ key_lane, what.lane },
        .{ key_tip, what.tip },
    };
    for (pairs) |pair| {
        const key = try std.fmt.allocPrint(arena, "branch.{s}.{s}", .{ what.branch, pair[0] });
        if (!try runner.succeeds(arena, &.{ "config", key, pair[1] })) return error.GitFailed;
    }
}

/// One lane's fork that is still the lane's.
pub const Kept = struct {
    /// `fork/<slug>`.
    branch: []const u8,
    /// The lane it was kept from.
    lane: []const u8,
    /// Unix seconds when it was kept (0: not recorded; oldest then).
    kept_at: i64 = 0,
    /// The remote it was uploaded to ("" when it was not).
    uploaded: []const u8 = "",
};

/// The forks kept from lanes that are still the lanes', oldest first (by the
/// time they were kept, then by name). A fork whose tip moved since it was
/// kept, or that is checked out in any worktree, is the person's and left
/// out; so is a mark whose branch is gone. Lives in `arena`.
pub fn listKept(arena: Allocator, io: std.Io, root: []const u8) Error![]Kept {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const settings = try runner.configMatching(arena, "^branch\\.fork/");
    var kept: std.ArrayList(Kept) = .empty;
    // Every fork's tip, read in one `git` the first time a mark needs one.
    var tips: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, settings, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key = line[0..space];
        const suffix = "." ++ key_lane;
        if (!std.mem.endsWith(u8, key, suffix)) continue;
        const branch = key["branch.".len .. key.len - suffix.len];
        if (!std.mem.startsWith(u8, branch, "fork/")) continue;
        const lane_name = line[space + 1 ..];
        const marked_tip = valueOf(settings, branch, key_tip) orelse continue;
        if (tips == null) tips = try runner.output(arena, &.{ "for-each-ref", "--format=%(objectname) %(refname)", "refs/heads/fork/" });
        const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
        const tip = tipOf(tips.?, ref) orelse continue;
        if (!std.mem.eql(u8, tip, marked_tip)) continue;
        try kept.append(arena, .{
            .branch = try arena.dupe(u8, branch),
            .lane = try arena.dupe(u8, lane_name),
            .kept_at = if (valueOf(settings, branch, key_created)) |text| std.fmt.parseInt(i64, text, 10) catch 0 else 0,
            .uploaded = try arena.dupe(u8, valueOf(settings, branch, key_uploaded) orelse ""),
        });
    }
    if (kept.items.len == 0) return &.{};
    // Checked out anywhere: the person is on it.
    const worktrees = runner.output(arena, &.{ "worktree", "list", "--porcelain" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => "",
    };
    var index: usize = 0;
    while (index < kept.items.len) {
        const branch_line = try std.fmt.allocPrint(arena, "branch refs/heads/{s}", .{kept.items[index].branch});
        if (hasLine(worktrees, branch_line)) {
            _ = kept.orderedRemove(index);
        } else index += 1;
    }
    std.mem.sort(Kept, kept.items, {}, olderFirst);
    return kept.toOwnedSlice(arena);
}

/// The sha `ref` points at in `for-each-ref --format='%(objectname) %(refname)'`
/// output; null when the ref is not there.
fn tipOf(listing: []const u8, ref: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (std.mem.eql(u8, line[space + 1 ..], ref)) return line[0..space];
    }
    return null;
}

fn olderFirst(_: void, left: Kept, right: Kept) bool {
    if (left.kept_at != right.kept_at) return left.kept_at < right.kept_at;
    return std.mem.order(u8, left.branch, right.branch) == .lt;
}

/// `branch.<branch>.<key>`'s value in `git config --get-regexp` output.
fn valueOf(settings: []const u8, branch: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, settings, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const full = line[0..space];
        if (!std.mem.startsWith(u8, full, "branch.")) continue;
        const rest = full["branch.".len..];
        if (rest.len != branch.len + 1 + key.len) continue;
        if (!std.mem.startsWith(u8, rest, branch) or rest[branch.len] != '.') continue;
        if (!std.ascii.eqlIgnoreCase(rest[branch.len + 1 ..], key)) continue;
        return line[space + 1 ..];
    }
    return null;
}

fn hasLine(text: []const u8, wanted: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, raw, "\r"), wanted)) return true;
    }
    return false;
}

// ─── uploading ──────────────────────────────────────────────────────────

/// The remote a kept fork goes to: the main line's own (`branch.<main>.remote`
/// for the branch the main copy is on), else `origin`, else the first one git
/// lists. Null when the project has none. Lives in `arena`.
pub fn remoteFor(arena: Allocator, io: std.Io, root: []const u8) Error!?[]const u8 {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const listed = runner.output(arena, &.{"remote"}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => return null,
    };
    if (listed.len == 0) return null;
    if (try runner.probe(arena, &.{ "symbolic-ref", "--quiet", "--short", "HEAD" })) |branch| {
        const key = try std.fmt.allocPrint(arena, "branch.{s}.remote", .{branch});
        if (try runner.configValue(arena, key)) |remote| {
            if (hasLine(listed, remote)) return remote;
        }
    }
    if (hasLine(listed, "origin")) return "origin";
    var names = std.mem.tokenizeAny(u8, listed, "\r\n");
    return names.next();
}

/// What `upload` did.
pub const Upload = struct {
    /// The remote it went to ("" when it did not).
    remote: []const u8 = "",
    /// Why it did not, in words ("" when it did).
    why: []const u8 = "",
};

/// The sentence for a project with no remote.
pub const no_remote_sentence = "the project has no git remote to upload to";

/// Push `branch` to the project's remote under the same name, with the
/// person's own git and credentials and no prompt, and remember where it went
/// (`key_uploaded`). A failure is an answer, never an error: the branch stays.
pub fn upload(arena: Allocator, io: std.Io, root: []const u8, branch: []const u8) Error!Upload {
    const remote = (try remoteFor(arena, io, root)) orelse return .{ .why = no_remote_sentence };
    const refspec = try std.fmt.allocPrint(arena, "refs/heads/{s}:refs/heads/{s}", .{ branch, branch });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "git");
    try argv.appendSlice(arena, &git_mod.base_flags);
    try argv.appendSlice(arena, &.{ "push", "--quiet", remote, refspec });
    const result = git_process.runWith(arena, io, root, argv.items, .{ .prompt = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .why = try std.fmt.allocPrint(arena, "git could not be run ({s})", .{@errorName(err)}) },
    };
    if (!result.term.success()) {
        const why = reasonLine(result.stderr);
        log.warn("upload of {s} to {s} failed: {s}", .{ branch, remote, why });
        return .{ .why = try std.fmt.allocPrint(arena, "git push to {s} failed: {s}", .{ remote, if (why.len > 0) why else "no reason given" }) };
    }
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const key = try std.fmt.allocPrint(arena, "branch.{s}.{s}", .{ branch, key_uploaded });
    _ = try runner.succeeds(arena, &.{ "config", key, remote });
    return .{ .remote = remote };
}

/// Git's reason in one line, at most 200 bytes: its first `fatal:` or
/// `error:` line without the prefix (the later lines are advice), else its
/// last line with something in it.
fn reasonLine(text: []const u8) []const u8 {
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        for ([_][]const u8{ "fatal:", "error:" }) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) {
                const reason = std.mem.trim(u8, line[prefix.len..], " ");
                return reason[0..@min(reason.len, 200)];
            }
        }
        last = line;
    }
    return last[0..@min(last.len, 200)];
}

// ─── the limit ──────────────────────────────────────────────────────────

/// What `prune` did.
pub const Pruned = struct {
    /// The forks deleted, oldest first.
    deleted: []const []const u8 = &.{},
    /// Forks past the limit kept because their upload failed, each with why.
    held: []const []const u8 = &.{},
};

/// **Hold the lanes' kept forks to `settings.max_kept`**: past it, the oldest
/// are deleted (`listKept`'s order). With `upload` on, one never uploaded is
/// pushed first, and kept, saying why, when that fails. The person's own
/// forks are never looked at.
pub fn prune(arena: Allocator, io: std.Io, root: []const u8, settings: Settings) Error!Pruned {
    const kept = try listKept(arena, io, root);
    if (kept.len <= settings.max_kept) return .{};
    const over = kept.len - settings.max_kept;
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    var deleted: std.ArrayList([]const u8) = .empty;
    var held: std.ArrayList([]const u8) = .empty;
    for (kept[0..over]) |fork| {
        if (settings.upload and fork.uploaded.len == 0) {
            const sent = try upload(arena, io, root, fork.branch);
            if (sent.remote.len == 0) {
                try held.append(arena, try std.fmt.allocPrint(arena, "{s} kept: {s}", .{ fork.branch, sent.why }));
                continue;
            }
        }
        if (!try runner.succeeds(arena, &.{ "branch", "-D", fork.branch })) {
            try held.append(arena, try std.fmt.allocPrint(arena, "{s} kept: git could not delete it", .{fork.branch}));
            continue;
        }
        log.info("kept copy {s} deleted: past the limit of {d}", .{ fork.branch, settings.max_kept });
        try deleted.append(arena, fork.branch);
    }
    return .{ .deleted = try deleted.toOwnedSlice(arena), .held = try held.toOwnedSlice(arena) };
}

test {
    _ = @import("keep_tests.zig");
}
