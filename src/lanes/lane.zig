//! **A lane is a copy of the project**:
//! a linked git worktree inside the project, at `.claude/worktrees/<name>` (where
//! Claude Code keeps its own), on the branch `lane/<name>`, made from the last
//! checkpoint (`HEAD`; unsaved edits are not in it). `git worktree list` is the
//! register: there is no second one. The lane's own `.zigame/lane.json` (never
//! committed: `.zigame/` is git-ignored in every project) says which agent it
//! belongs to and what it is for.
//!
//! A lane is never part of the game. `.claude/worktrees/` is git-ignored through
//! the repository's own `info/exclude` (no tracked file changes, so the main
//! copy's next checkpoint carries nothing of it), and every walker of the
//! project folder skips it: packaging skips `.claude` whole, the watcher, the
//! asset scan, `check` and the trust scan walk only folders they name
//! (`lane_tests.zig` holds each).
//!
//! Every git call goes through `history/git.zig`'s `Runner`, so through
//! `util/git_process.zig` (src/CLAUDE.md): the project's own repository, the
//! `git` on `PATH`.
const std = @import("std");
const git_mod = @import("../history/git.zig");
const slug = @import("../history/slug.zig");
const project_mod = @import("../project/project.zig");
const keep = @import("keep.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.lanes);

/// Where the copies live, project-relative (forward slashes).
pub const folder = ".claude/worktrees";
/// The branch of a lane: `lane/<name>`.
pub const branch_prefix = "lane/";
/// What `remove` keeps a lane's branch as unless it is discarded: a fork the
/// history already knows (docs/HISTORY.md → "Fork").
pub const kept_prefix = "fork/";
/// The lane's record, lane-relative. `.zigame/` is ignored by every project's
/// `.gitignore`, so it is never committed.
pub const record_path = ".zigame/lane.json";
/// The line `ensureExcluded` keeps in the repository's `info/exclude`: the net
/// under `ignore_line`, which a rollback, an Undo or a switch to an older fork
/// can take out of `.gitignore` while lanes exist (`ensureIgnored`).
pub const exclude_line = "/.claude/worktrees/";
/// The line `ensureIgnored` keeps in the project's `.gitignore`,
/// so every clone and every tool sees it.
pub const ignore_line = "/.claude/worktrees/";
/// What `ensureIgnored` writes above it.
pub const ignore_comment = "# zigame lanes: copies of the project for parallel agents, never part of the game";
/// The engine's commit of that line: an `edit:` checkpoint holding `.gitignore`
/// alone, as other engine-made file changes are (`publish`'s `dist/` line).
pub const ignore_commit_subject = "edit: Kept lane copies out of the game (.gitignore)";
/// The project's ignore file, project-relative.
pub const ignore_file = ".gitignore";
/// Largest `lane.json` read: the file is in a folder an agent writes.
pub const max_record_bytes: usize = 16 * 1024;
/// Longest agent id or label kept.
pub const max_text_len: usize = 200;
/// How many `-2`, `-3`… a taken name is tried with.
pub const max_suffix: u32 = 99;

/// What a lane says about itself (`.zigame/lane.json`).
pub const Record = struct {
    /// The subagent the lane belongs to (Claude Code's `agent_id`; L0: a lane
    /// is keyed by it). Empty for a lane the person or the main agent made.
    agent_id: []const u8 = "",
    /// What it is for, in words (the subagent's task, or what the person typed).
    label: []const u8 = "",
    /// The commit it was made from.
    base: []const u8 = "",
    /// Unix seconds when it was made.
    created_at: i64 = 0,
    /// Its colour, one of `colour_count` (the editor's `lane_colour.palette`),
    /// given in the order lanes are made (`pickColour`) and kept for its life;
    /// null in a record from before colours were kept (`colourOf`).
    colour: ?u8 = null,
};

/// How many colours lanes take turns in.
pub const colour_count: u8 = 8;

/// The colour lane `one` wears: its record's, else its name's (`nameColour`).
pub fn colourOf(one: Lane) u8 {
    if (one.record.colour) |colour| if (colour < colour_count) return colour;
    return nameColour(one.name);
}

/// A name's colour (FNV-1a), for a lane whose record keeps none: one made
/// before colours were kept, or whose record is not readable.
pub fn nameColour(name: []const u8) u8 {
    return @intCast(std.hash.Fnv1a_32.hash(name) % colour_count);
}

/// **The colour a new lane takes**, so lanes are coloured in the order they
/// are made: the first no lane in `lanes` wears; with all of them worn, the
/// first that fewest lanes wear. Two lanes differ while there are eight or
/// fewer.
pub fn pickColour(lanes: []const Lane) u8 {
    var worn: [colour_count]u32 = @splat(0);
    for (lanes) |one| worn[colourOf(one)] += 1;
    return leastWorn(worn);
}

/// The first colour fewest lanes wear, by how many wear each.
pub fn leastWorn(worn: [colour_count]u32) u8 {
    var best: u8 = 0;
    for (worn, 0..) |count, index| {
        if (count < worn[best]) best = @intCast(index);
    }
    return best;
}

/// One lane, as the register and its record say.
pub const Lane = struct {
    /// `<name>`: the folder's name and the branch's last part.
    name: []const u8,
    /// The folder, absolute, as git reports it.
    path: []const u8,
    /// `lane/<name>`.
    branch: []const u8,
    /// The commit its folder has checked out.
    head: []const u8 = "",
    record: Record = .{},
    /// The folder is gone (git calls it prunable).
    missing: bool = false,
};

pub const Error = error{
    /// The project has no commit yet: a lane is made from the last checkpoint.
    NoCheckpoint,
    /// The name has no letter or digit.
    InvalidName,
    /// No free name after `max_suffix` tries.
    NameTaken,
    /// No lane by that name.
    NotFound,
    /// The lane's folder has changes not in a checkpoint (`remove` without `force`).
    Unsaved,
    GitFailed,
    IoFailed,
    OutOfMemory,
};

pub const MakeOptions = struct {
    /// The lane's name as asked; slugged. Null derives one (`baseName`).
    name: ?[]const u8 = null,
    agent_id: []const u8 = "",
    label: []const u8 = "",
    /// Unix seconds for the record.
    now: i64 = 0,
};

/// The longest name taken from a task (`taskName`): a few words, which fit a
/// view's label and Play's list.
pub const task_name_max_len: usize = 24;

/// The name a new lane starts from: the name asked for, else its task's
/// (`taskName`: a subagent's lane is named from what the main agent asked it
/// to do), else `agent-<id>` for a subagent's lane whose task gives no name,
/// else `lane`. Slugged (`history/slug.zig`), so it is a legal folder and ref
/// component everywhere. A subagent's lane is found again by its agent id
/// (`findAgent`), never by this name. Caller frees.
pub fn baseName(allocator: Allocator, options: MakeOptions) Error![]u8 {
    if (options.name) |asked| return slug.make(allocator, asked) catch |err| switch (err) {
        error.InvalidName => error.InvalidName,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (options.label.len > 0) {
        if (taskName(allocator, options.label)) |made| return made else |err| switch (err) {
            error.InvalidName => {},
            error.OutOfMemory => return error.OutOfMemory,
        }
    }
    if (options.agent_id.len > 0) {
        const text = try std.fmt.allocPrint(allocator, "agent-{s}", .{options.agent_id});
        defer allocator.free(text);
        return slug.make(allocator, text) catch |err| switch (err) {
            error.InvalidName => error.InvalidName,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
    return allocator.dupe(u8, "lane");
}

/// **A lane's name from its task**: `"Fox pack: variant A (smaller)"` →
/// `fox-pack-variant-a`. The slug of the words, cut on a word at
/// `task_name_max_len` (a single longer word is cut where it reaches it).
/// Caller frees.
pub fn taskName(allocator: Allocator, task: []const u8) error{ InvalidName, OutOfMemory }![]u8 {
    const whole = slug.make(allocator, task) catch |err| return switch (err) {
        error.InvalidName => error.InvalidName,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (whole.len <= task_name_max_len) return whole;
    defer allocator.free(whole);
    const cut = if (std.mem.lastIndexOfScalar(u8, whole[0 .. task_name_max_len + 1], '-')) |dash| dash else task_name_max_len;
    return allocator.dupe(u8, std.mem.trimEnd(u8, whole[0..cut], "-"));
}

/// **Why no lane can be made here now** (null: one can): a project with no
/// checkpoint has nothing to copy. The `PreToolUse` hook refuses a lane
/// subagent with these words before Claude Code asks for its copy. A git that
/// does not run says nothing here: making the copy finds out and says why.
pub fn whyNoLane(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?[]const u8 {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const head = runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (head == null or head.?.len == 0) return no_checkpoint_sentence;
    return null;
}

/// What a project with no commit yet is told.
pub const no_checkpoint_sentence = "the project has no checkpoint yet, and a lane is made from the last one";

/// `.claude/worktrees/<name>`, project-relative. Caller frees.
pub fn relativeFolder(allocator: Allocator, name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, name });
}

/// Make a lane: the folder, its branch from `HEAD`, its record. The name is
/// `baseName`'s, with `-2`, `-3`… when a folder or a branch already has it.
/// Everything allocated lives in `arena`.
pub fn make(arena: Allocator, io: std.Io, root: []const u8, options: MakeOptions) Error!Lane {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const head = (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" })) orelse return error.NoCheckpoint;
    if (head.len == 0) return error.NoCheckpoint;
    try ensureExcluded(arena, io, root);

    const base = try baseName(arena, options);
    var suffix: u32 = 1;
    const name = while (suffix <= max_suffix) : (suffix += 1) {
        const candidate = if (suffix == 1) base else try std.fmt.allocPrint(arena, "{s}-{d}", .{ base[0..@min(base.len, slug.max_len - 4)], suffix });
        if (try nameFree(arena, io, root, &runner, candidate)) break candidate;
    } else return error.NameTaken;
    // The lanes there are, for its colour (none read: the first colour).
    const others = list(arena, io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &[_]Lane{},
    };

    const relative = try relativeFolder(arena, name);
    const branch = try std.fmt.allocPrint(arena, "{s}{s}", .{ branch_prefix, name });
    const added = try runner.run(arena, &.{ "worktree", "add", "-q", "-b", branch, relative, head });
    if (!added.ok) {
        git_mod.logFailure(&.{ "worktree", "add" }, added);
        return error.GitFailed;
    }
    const path = try std.fs.path.join(arena, &.{ root, relative });
    const record: Record = .{
        .agent_id = clip(options.agent_id),
        .label = clip(options.label),
        .base = head,
        .created_at = options.now,
        .colour = pickColour(others),
    };
    writeRecord(arena, io, path, record) catch |err| {
        log.warn("{s}/{s} not written ({s})", .{ relative, record_path, @errorName(err) });
        return error.IoFailed;
    };
    return .{ .name = name, .path = path, .branch = branch, .head = head, .record = record };
}

/// Whether neither a folder nor a branch has `name` yet.
fn nameFree(arena: Allocator, io: std.Io, root: []const u8, runner: *git_mod.Runner, name: []const u8) Error!bool {
    const relative = try relativeFolder(arena, name);
    var dir = std.Io.Dir.openDirAbsolute(io, root, .{}) catch return error.IoFailed;
    defer dir.close(io);
    if (dir.access(io, relative, .{})) |_| return false else |_| {}
    const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}{s}", .{ branch_prefix, name });
    return (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", ref })) == null;
}

/// Every lane: `git worktree list --porcelain`, the entries on a `lane/*`
/// branch inside `.claude/worktrees/`, each with its record. Lives in `arena`.
pub fn list(arena: Allocator, io: std.Io, root: []const u8) Error![]Lane {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const text = runner.output(arena, &.{ "worktree", "list", "--porcelain" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => return error.GitFailed,
    };
    var lanes: std.ArrayList(Lane) = .empty;
    var entries = std.mem.splitSequence(u8, text, "\n\n");
    while (entries.next()) |entry| {
        if (try parseEntry(arena, entry)) |found| {
            var lane = found;
            lane.record = readRecord(arena, io, lane.path);
            if (!lane.missing) {
                std.Io.Dir.accessAbsolute(io, lane.path, .{}) catch {
                    lane.missing = true;
                };
            }
            try lanes.append(arena, lane);
        }
    }
    return lanes.toOwnedSlice(arena);
}

/// One `git worktree list --porcelain` entry as a lane, or null when it is not
/// one (the main worktree, another branch, a folder elsewhere).
pub fn parseEntry(arena: Allocator, entry: []const u8) Allocator.Error!?Lane {
    var path: ?[]const u8 = null;
    var head: []const u8 = "";
    var branch_ref: ?[]const u8 = null;
    var missing = false;
    var lines = std.mem.splitScalar(u8, entry, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "worktree ")) path = line["worktree ".len..];
        if (std.mem.startsWith(u8, line, "HEAD ")) head = line["HEAD ".len..];
        if (std.mem.startsWith(u8, line, "branch ")) branch_ref = line["branch ".len..];
        if (std.mem.startsWith(u8, line, "prunable")) missing = true;
    }
    const where = path orelse return null;
    const ref = branch_ref orelse return null;
    const heads = "refs/heads/";
    if (!std.mem.startsWith(u8, ref, heads ++ branch_prefix)) return null;
    const name = ref[heads.len + branch_prefix.len ..];
    if (!slug.isSlug(name)) return null;
    if (!inLaneFolder(where, name)) return null;
    return .{
        .name = try arena.dupe(u8, name),
        .path = try arena.dupe(u8, where),
        .branch = try arena.dupe(u8, ref[heads.len..]),
        .head = try arena.dupe(u8, head),
        .missing = missing,
    };
}

/// Whether `path` ends in `.claude/worktrees/<name>`, either separator.
pub fn inLaneFolder(path: []const u8, name: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    var parts = std.mem.splitBackwardsAny(u8, trimmed, "/\\");
    const last = parts.next() orelse return false;
    const middle = parts.next() orelse return false;
    const first = parts.next() orelse return false;
    return std.mem.eql(u8, last, name) and std.mem.eql(u8, middle, "worktrees") and std.mem.eql(u8, first, ".claude");
}

/// The lane called `name`, or null. Lives in `arena`.
pub fn find(arena: Allocator, io: std.Io, root: []const u8, name: []const u8) Error!?Lane {
    for (try list(arena, io, root)) |lane| {
        if (std.mem.eql(u8, lane.name, name)) return lane;
    }
    return null;
}

/// The lane whose record names subagent `agent_id`, or null: its name comes
/// from its task (`baseName`), so the record is the key. Lives in `arena`.
pub fn findAgent(arena: Allocator, io: std.Io, root: []const u8, agent_id: []const u8) Error!?Lane {
    if (agent_id.len == 0) return null;
    for (try list(arena, io, root)) |lane| {
        if (std.mem.eql(u8, lane.record.agent_id, agent_id)) return lane;
    }
    return null;
}

/// How many files in a lane's folder differ from its last checkpoint
/// (`git status --porcelain`, ignored files left out).
pub fn unsavedCount(arena: Allocator, io: std.Io, lane_path: []const u8) Error!usize {
    var runner: git_mod.Runner = .{ .io = io, .root = lane_path };
    const text = runner.output(arena, &.{ git_mod.only_look, "status", "--porcelain" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => return error.GitFailed,
    };
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |_| count += 1;
    return count;
}

pub const RemoveOptions = struct {
    /// Delete the branch too; otherwise it is kept as `fork/<name>`.
    discard: bool = false,
    /// Remove a folder that has unsaved changes.
    force: bool = false,
    /// Unix seconds: when the fork was kept (`keep.mark`).
    now: i64 = 0,
};

pub const Removed = struct {
    /// The branch the work is kept on (`fork/<name>`), or null when discarded.
    kept_as: ?[]const u8 = null,
    /// Its tip ("" when discarded).
    tip: []const u8 = "",
};

/// Take a lane's folder away, keeping its branch as a fork unless `discard`.
/// A folder with unsaved changes is refused (`Unsaved`) unless `force`.
pub fn remove(arena: Allocator, io: std.Io, root: []const u8, name: []const u8, options: RemoveOptions) Error!Removed {
    const lane = (try find(arena, io, root, name)) orelse return error.NotFound;
    if (!lane.missing and !options.force) {
        if (try unsavedCount(arena, io, lane.path) > 0) return error.Unsaved;
    }
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    if (lane.missing) {
        _ = try runner.succeeds(arena, &.{ "worktree", "prune" });
    } else {
        const relative = try relativeFolder(arena, name);
        const removed = try runner.run(arena, &.{ "worktree", "remove", "--force", relative });
        if (!removed.ok) {
            git_mod.logFailure(&.{ "worktree", "remove" }, removed);
            return error.GitFailed;
        }
    }
    if (options.discard) {
        if (!try runner.succeeds(arena, &.{ "branch", "-D", lane.branch })) return error.GitFailed;
        return .{};
    }
    var suffix: u32 = 1;
    while (suffix <= max_suffix) : (suffix += 1) {
        const kept = if (suffix == 1)
            try std.fmt.allocPrint(arena, "{s}{s}", .{ kept_prefix, name })
        else
            try std.fmt.allocPrint(arena, "{s}{s}-{d}", .{ kept_prefix, name[0..@min(name.len, slug.max_len - 4)], suffix });
        const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{kept});
        if ((try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", ref })) != null) continue;
        if (!try runner.succeeds(arena, &.{ "branch", "-m", lane.branch, kept })) return error.GitFailed;
        // Marked as this lane's, so the limit can tell it from the person's
        // own forks (`keep.zig`). Unmarked, it is simply never deleted.
        const tip = (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", ref })) orelse lane.head;
        keep.mark(arena, io, root, .{ .branch = kept, .lane = name, .label = lane.record.label, .tip = tip, .now = options.now }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GitFailed => log.warn("{s}: not marked as lane {s}'s; the limit will never delete it", .{ kept, name }),
        };
        return .{ .kept_as = kept, .tip = tip };
    }
    return error.NameTaken;
}

/// Keep `exclude_line` in the repository's `info/exclude` (asked of git, so a
/// project that is itself a linked worktree writes the common one). Adds the
/// line once; never touches a tracked file.
pub fn ensureExcluded(arena: Allocator, io: std.Io, root: []const u8) Error!void {
    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const given = runner.output(arena, &.{ "rev-parse", "--git-path", "info/exclude" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => return error.GitFailed,
    };
    const path = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(arena, &.{ root, given });
    const cwd = std.Io.Dir.cwd();
    const old = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    if (hasLine(old, exclude_line)) return;
    const separator: []const u8 = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
    const text = try std.fmt.allocPrint(arena, "{s}{s}# zigame lanes: copies of the project, never part of it\n{s}\n", .{ old, separator, exclude_line });
    if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(io, parent) catch return error.IoFailed;
    cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch return error.IoFailed;
}

/// Told before and after `ensureIgnored` writes `.gitignore`, so the main
/// copy's file watcher takes the write as the engine's own, never as the
/// person's edit (the shape of `Project.WriteHook`).
pub const WriteHook = struct {
    ctx: *anyopaque,
    before: *const fn (ctx: *anyopaque, rel: []const u8) void,
    after: *const fn (ctx: *anyopaque, rel: []const u8) void,
};

/// What `ensureIgnored` did.
pub const Ignored = enum {
    /// `.gitignore` already keeps the lanes out: nothing written, no git run.
    already,
    /// The line was added and committed alone (`ignore_commit_subject`).
    committed,
    /// `.gitignore` has the person's own unsaved edits: left to them, and the
    /// line waits for a lane made when it is clean; `exclude_line` keeps the
    /// lanes out meanwhile.
    waits,
    /// No checkpoint yet, or `.gitignore` is a link: nothing written.
    skipped,
};

/// **Keep `ignore_line` in the project's `.gitignore`, committed.** When the
/// file lacks it and holds nothing unsaved, the line is added once after
/// whatever it held (the file is made when missing) and committed ALONE —
/// `git commit -- .gitignore`, so the person's other unsaved work stays
/// theirs and stays unsaved — as one `edit:` checkpoint. The tree is then as
/// clean as it was: no "Your changes" commit before the next turn holds it.
/// A file that ignores `.claude/` or `.claude/worktrees/` already is left
/// alone without running git. A failed commit puts the file back.
pub fn ensureIgnored(arena: Allocator, io: std.Io, root: []const u8, hook: ?WriteHook) Error!Ignored {
    const path = try std.fs.path.join(arena, &.{ root, ignore_file });
    if (!project_mod.writableUnder(io, root, path)) return .skipped;
    const cwd = std.Io.Dir.cwd();
    var existed = true;
    const old = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => blk: {
            existed = false;
            break :blk "";
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    if (ignoresLanes(old)) return .already;

    var runner: git_mod.Runner = .{ .io = io, .root = root };
    const head = (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" })) orelse return .skipped;
    if (head.len == 0) return .skipped;
    const status = runner.output(arena, &.{ "status", "--porcelain", "--untracked-files=all", "--", ignore_file }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => return error.GitFailed,
    };
    if (status.len > 0) return .waits;

    const separator: []const u8 = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
    const text = try std.fmt.allocPrint(arena, "{s}{s}{s}\n{s}\n", .{ old, separator, ignore_comment, ignore_line });
    {
        if (hook) |told| told.before(told.ctx, ignore_file);
        defer if (hook) |told| told.after(told.ctx, ignore_file);
        cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch return error.IoFailed;
    }
    const added = try runner.succeeds(arena, &.{ "add", "--", ignore_file });
    const committed = if (added) try runner.run(arena, &.{ "commit", "-q", "-m", ignore_commit_subject, "--", ignore_file }) else null;
    if (committed) |result| if (result.ok) return .committed;
    if (committed) |result| git_mod.logFailure(&.{ "commit", "--", ignore_file }, result);
    // Put the file back as it was, so nothing shows as the person's change.
    _ = runner.succeeds(arena, &.{ "reset", "-q", "--", ignore_file }) catch false;
    if (hook) |told| told.before(told.ctx, ignore_file);
    defer if (hook) |told| told.after(told.ctx, ignore_file);
    if (existed) {
        cwd.writeFile(io, .{ .sub_path = path, .data = old }) catch {};
    } else {
        cwd.deleteFile(io, path) catch {};
    }
    return error.GitFailed;
}

/// The `.gitignore` lines that keep the lanes out.
const ignoring_lines = [_][]const u8{
    "/.claude/worktrees/", ".claude/worktrees/", "/.claude/worktrees", ".claude/worktrees",
    "/.claude/",           ".claude/",           "/.claude",           ".claude",
};

/// Whether a `.gitignore`'s text already keeps `.claude/worktrees/` out.
pub fn ignoresLanes(text: []const u8) bool {
    for (ignoring_lines) |line| {
        if (hasLine(text, line)) return true;
    }
    return false;
}

/// Whether `text` has `line` as one of its lines (spaces and `\r` around it ignored).
pub fn hasLine(text: []const u8, line: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), line)) return true;
    }
    return false;
}

/// Whether a project-relative path is inside the lanes' folder — for a walker
/// that is handed paths rather than folders to skip.
pub fn isLanePath(relative: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, relative, "/\\");
    const first = parts.next() orelse return false;
    if (!std.mem.eql(u8, first, ".claude")) return false;
    const second = parts.next() orelse return false;
    return std.mem.eql(u8, second, "worktrees");
}

fn clip(text: []const u8) []const u8 {
    return text[0..@min(text.len, max_text_len)];
}

/// Write `record` as `<lane>/.zigame/lane.json`.
pub fn writeRecord(arena: Allocator, io: std.Io, lane_path: []const u8, record: Record) !void {
    const dir_path = try std.fs.path.join(arena, &.{ lane_path, ".zigame" });
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    const file_path = try std.fs.path.join(arena, &.{ lane_path, record_path });
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .version = @as(u32, 1),
        .agent_id = record.agent_id,
        .label = record.label,
        .base = record.base,
        .created_at = record.created_at,
        .colour = record.colour,
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = json });
}

/// `<lane>/.zigame/lane.json`, or an empty record when it is missing or not
/// readable — a folder an agent writes is never trusted to be well formed.
pub fn readRecord(arena: Allocator, io: std.Io, lane_path: []const u8) Record {
    const file_path = std.fs.path.join(arena, &.{ lane_path, record_path }) catch return .{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(max_record_bytes)) catch return .{};
    return parseRecord(arena, bytes);
}

/// A record from `bytes`; unknown keys and wrong types are ignored.
pub fn parseRecord(arena: Allocator, bytes: []const u8) Record {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return .{};
    if (value != .object) return .{};
    var record: Record = .{};
    if (value.object.get("agent_id")) |field| if (field == .string) {
        record.agent_id = clip(field.string);
    };
    if (value.object.get("label")) |field| if (field == .string) {
        record.label = clip(field.string);
    };
    if (value.object.get("base")) |field| if (field == .string) {
        record.base = clip(field.string);
    };
    if (value.object.get("created_at")) |field| if (field == .integer) {
        record.created_at = field.integer;
    };
    if (value.object.get("colour")) |field| if (field == .integer and field.integer >= 0 and field.integer < colour_count) {
        record.colour = @intCast(field.integer);
    };
    return record;
}

test {
    _ = @import("lane_tests.zig");
    _ = @import("keep.zig");
}
