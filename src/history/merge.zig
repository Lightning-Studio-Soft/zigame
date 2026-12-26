//! **Merging a lane back** (docs/HISTORY.md → "Merging"):
//! what `merge_lane` does to the project's git, as a plan and then its
//! application. A lane is a branch, `lane/<name>`, made from a checkpoint of
//! the main line; merging it puts what it changed since then on the main
//! copy's line as ONE commit, `merge: <lane>: <its last caption>`, with
//! `Lane:` and `Lane-Tip:` trailers. History stays linear (the commit has one
//! parent), so Undo takes it back as it takes back any checkpoint.
//!
//! **Against the merge base** (`git merge-base HEAD lane/<name>`), path by path:
//!
//! - a path only the lane changed is taken whole from the lane (added,
//!   changed or removed) — when the main line has not moved since the lane
//!   began, that is every path, and the main copy's tree becomes the lane's;
//! - a path only the main copy changed stays as it is;
//! - a path both changed the same way is left alone;
//! - a scene (`scenes/*.json`) both changed is merged by entity id
//!   (`scene_merge.zig`); a scene it cannot merge that way is merged as text;
//! - another text file both changed goes through `git merge-file`; where both
//!   changed the same lines it is a conflict, and a choice keeps that side's
//!   lines there (`--theirs`, `--ours`) and both sides' everywhere else;
//! - a binary file both changed, and a file one side removed while the other
//!   changed it, are conflicts taken whole.
//!
//! **Never markers in a file**: a conflict nobody chose stops the merge, and
//! `plan` lists every one. **Parts**: `Options.files` and `Options.entities`
//! take only those from the lane. Every git call goes through `git.Runner`
//! (`util/git_process.zig`); the only files written outside the project's
//! tracked ones are `git merge-file`'s three inputs, in `.zigame/merge/` (never
//! committed), removed again before `plan` returns.
const std = @import("std");

const git = @import("git.zig");
const history = @import("history.zig");
const left_out = @import("left_out.zig");
const written_over = @import("written_over.zig");
const manifest_sign = @import("../package/manifest_sign.zig");
const scene_merge = @import("scene_merge.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const log = @import("../util/log.zig").scoped(.history);

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;

pub const Side = scene_merge.Side;
pub const Choice = scene_merge.Choice;
pub const Choices = scene_merge.Choices;
pub const Conflict = scene_merge.Conflict;

/// The commit's subject starts with this (`history.prefix.merge`).
pub const subject_prefix = history.prefix.merge;

/// The trailers a merge commit carries.
pub const trailer = struct {
    /// The lane's name.
    pub const lane = "Lane";
    /// The lane's commit that was merged.
    pub const lane_tip = "Lane-Tip";
};

/// Where `git merge-file`'s inputs are written, project-relative (`.zigame/`
/// is git-ignored in every project).
pub const scratch_folder = ".zigame/merge";

/// Every path handed to git is literal: a lane file named `*.json` is that
/// file, not a pattern.
pub const literal_magic = ":(literal)";

/// Paths per git command line.
const chunk_len: usize = 100;

/// Git reads the first 8000 bytes to decide a file is binary; so does this.
pub const binary_probe_len: usize = 8000;

pub const Error = error{
    /// The project has no commit yet.
    NoCheckpoint,
    /// No branch `lane/<name>`.
    NoLane,
    /// The lane and the main line share no checkpoint.
    Unrelated,
    /// `apply` on a plan with a conflict nobody chose.
    OpenConflicts,
    GitFailed,
    IoFailed,
    OutOfMemory,
};

pub const Options = struct {
    /// The lane's name (the commit's subject and `Lane:`).
    lane: []const u8,
    /// Its branch, `lane/<name>`.
    branch: []const u8,
    choices: Choices = .{},
    /// Take only these files from the lane (project-relative paths).
    files: []const []const u8 = &.{},
    /// Take only these entities from the lane: `path#id` (its id in the
    /// lane's file) or `path#Name`.
    entities: []const []const u8 = &.{},
    /// A live registry (the session's: it knows the game's own components and
    /// the fields scripts declare); null builds one with the built-ins.
    registry: ?*const ComponentRegistry = null,
    scene_prefix: []const u8 = "scenes/",
};

/// How a file's new contents are made.
pub const How = enum {
    /// Taken whole from the lane.
    whole,
    /// `git merge-file`'s three-way merge.
    text,
    /// Merged by entity id (`scene_merge`).
    scene,
};

/// What a merge does to one file.
pub const ChangeKind = enum { added, modified, removed };

/// One file the merge changes in the main copy.
pub const FileChange = struct {
    path: []const u8,
    change: ChangeKind,
    how: How,
    /// The merged contents (`text`, `scene`); null when taken whole or removed.
    bytes: ?[]const u8 = null,
    /// A scene merged by entity: what the lane brought.
    entities_added: u32 = 0,
    entities_removed: u32 = 0,
    entities_changed: u32 = 0,
    /// The same, entity by entity (`scene_merge.EntityChange`).
    entities: []const scene_merge.EntityChange = &.{},
};

/// A lane entity renumbered in one scene.
pub const Renumbered = struct {
    path: []const u8,
    from: Entity,
    to: Entity,
    name: []const u8,
};

/// What a merge would do. Owns an arena; `deinit` frees everything.
pub const Plan = struct {
    arena: *std.heap.ArenaAllocator,
    lane: []const u8,
    branch: []const u8,
    /// Full shas: the merge base, the lane's tip, the main copy's HEAD.
    base: []const u8 = "",
    tip: []const u8 = "",
    head: []const u8 = "",
    /// The lane tip's caption (its subject without the prefix).
    caption: []const u8 = "",
    /// The main line has not moved since the lane began: its tree becomes the lane's.
    main_unmoved: bool = false,
    changes: []const FileChange = &.{},
    conflicts: []const Conflict = &.{},
    renumbered: []const Renumbered = &.{},
    notes: []const []const u8 = &.{},
    /// Files the lane changed that `files` / `entities` left out.
    left_out: u32 = 0,
    /// Every path the lane changed that the merge looked at: where the main
    /// copy must have nothing unsaved (`unsaved`).
    considered: []const []const u8 = &.{},
    /// The parts asked for (`files`, then `entities`); empty when the whole lane is taken.
    took: []const []const u8 = &.{},

    pub fn deinit(self: Plan) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }

    /// Conflicts no choice decided: while any is open, `apply` refuses.
    pub fn open(self: Plan) usize {
        var count: usize = 0;
        for (self.conflicts) |conflict| {
            if (conflict.chosen == null) count += 1;
        }
        return count;
    }

    /// Every path the merge writes, in the order of `changes`.
    pub fn paths(self: Plan, allocator: Allocator) error{OutOfMemory}![]const []const u8 {
        const list = try allocator.alloc([]const u8, self.changes.len);
        for (self.changes, list) |change, *slot| slot.* = change.path;
        return list;
    }

    /// The commit's subject: `merge: <lane>: <caption>`.
    pub fn subject(self: Plan, allocator: Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{s}: {s}", .{ subject_prefix, self.lane, self.caption });
    }
};

/// One side of a path in `git diff --raw`.
const RawChange = struct {
    path: []const u8,
    status: u8,
    old_mode: []const u8,
    new_mode: []const u8,
    old_blob: []const u8,
    new_blob: []const u8,

    fn removes(self: RawChange) bool {
        return self.status == 'D';
    }
};

/// Work out the merge of `options.branch` into the main copy at `root`,
/// changing nothing (its scratch files are removed before it returns).
pub fn plan(allocator: Allocator, io: std.Io, root: []const u8, options: Options) Error!Plan {
    const arena_state = try allocator.create(std.heap.ArenaAllocator);
    arena_state.* = .init(allocator);
    var result: Plan = .{ .arena = arena_state, .lane = undefined, .branch = undefined };
    errdefer result.deinit();
    const arena = arena_state.allocator();
    result.lane = try arena.dupe(u8, options.lane);
    result.branch = try arena.dupe(u8, options.branch);

    var runner: git.Runner = .{ .io = io, .root = root };
    const head = (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" })) orelse return error.NoCheckpoint;
    const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}^{{commit}}", .{options.branch});
    const tip = (try runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", ref })) orelse return error.NoLane;
    const base = (try runner.probe(arena, &.{ "merge-base", head, tip })) orelse return error.Unrelated;
    result.head = head;
    result.tip = tip;
    result.base = base;
    result.main_unmoved = std.mem.eql(u8, base, head);
    result.caption = history.captionOf(try runner.output(arena, &.{ "log", "-1", "--format=%s", tip }));

    var notes: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, tip, base)) {
        try notes.append(arena, "the lane has no checkpoint since it began: there is nothing to merge");
        result.notes = notes.items;
        return result;
    }

    const lane_changes = try rawDiff(arena, &runner, base, tip);
    var main_changes: std.StringHashMapUnmanaged(RawChange) = .empty;
    if (!result.main_unmoved) {
        for (try rawDiff(arena, &runner, base, head)) |change| try main_changes.put(arena, change.path, change);
    }

    // The parts asked for: whole files, and entities grouped by scene.
    const parts = options.files.len > 0 or options.entities.len > 0;
    if (parts) {
        var took: std.ArrayList([]const u8) = .empty;
        for (options.files) |path| try took.append(arena, try arena.dupe(u8, path));
        for (options.entities) |spec| try took.append(arena, try arena.dupe(u8, spec));
        result.took = took.items;
    }
    var wanted_files: std.StringHashMapUnmanaged(void) = .empty;
    for (options.files) |path| try wanted_files.put(arena, trimSlash(path), {});
    var wanted_entities: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    for (options.entities) |spec| {
        const hash = std.mem.lastIndexOfScalar(u8, spec, '#') orelse {
            try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: an entity is named as <scene>#<id or name>", .{spec}));
            continue;
        };
        const entry = try wanted_entities.getOrPut(arena, trimSlash(spec[0..hash]));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, spec[hash + 1 ..]);
    }
    if (parts) {
        var asked = wanted_files.keyIterator();
        while (asked.next()) |path| {
            if (findChange(lane_changes, path.*) == null) try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: the lane did not change it", .{path.*}));
        }
        for (wanted_entities.keys()) |path| {
            if (findChange(lane_changes, path) == null) try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: the lane did not change it", .{path}));
        }
    }

    var registry_storage: ComponentRegistry = .init(arena);
    defer registry_storage.deinit();
    const registry = options.registry orelse blk: {
        components.registerBuiltins(&registry_storage) catch return error.OutOfMemory;
        break :blk &registry_storage;
    };

    var scratch: Scratch = .{ .io = io, .root = root, .arena = arena };
    defer scratch.remove();

    var changes: std.ArrayList(FileChange) = .empty;
    var conflicts: std.ArrayList(Conflict) = .empty;
    var renumbered: std.ArrayList(Renumbered) = .empty;
    var considered: std.ArrayList([]const u8) = .empty;
    // A `.env` that the main copy has for itself: git would write the lane's
    // over it. One that both lost since is no matter.
    var written: std.ArrayList([]const u8) = .empty;
    for (lane_changes) |change| if (!change.removes()) try written.append(arena, change.path);
    const only_here = try left_out.onlyHere(arena, io, root, written.items);
    for (only_here) |path| try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: stays as it is in the main copy, where it is in no checkpoint", .{path}));
    for (lane_changes) |lane_change| {
        const path = lane_change.path;
        if (left_out.isOneOf(only_here, path)) continue;
        const whole_file = !parts or wanted_files.contains(path);
        const only_entities = if (whole_file) null else wanted_entities.get(path);
        if (!whole_file and only_entities == null) {
            result.left_out += 1;
            continue;
        }
        try considered.append(arena, path);
        const is_scene = std.mem.startsWith(u8, path, options.scene_prefix) and std.mem.endsWith(u8, path, ".json");
        const main_change = main_changes.get(path);

        // The entities asked for, as ids in the lane's file.
        var only: ?[]const Entity = null;
        if (only_entities) |specs| {
            if (!is_scene or lane_change.removes()) {
                try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: entities are taken from a scene the lane kept; take the whole file instead", .{path}));
                continue;
            }
            only = try resolveEntities(arena, &runner, tip, path, specs.items, &notes);
        }

        if (main_change == null and only == null) {
            try changes.append(arena, .{ .path = path, .change = changeOf(lane_change), .how = .whole });
            continue;
        }
        if (main_change) |main| {
            if (lane_change.removes() and main.removes()) continue;
            if (!lane_change.removes() and !main.removes() and std.mem.eql(u8, lane_change.new_blob, main.new_blob) and std.mem.eql(u8, lane_change.new_mode, main.new_mode)) continue;
            if (lane_change.removes() or main.removes()) {
                const what = if (lane_change.removes()) "removed in the lane, changed in the main copy" else "changed in the lane, removed in the main copy";
                const chosen = options.choices.of(path);
                try conflicts.append(arena, .{
                    .item = path,
                    .path = path,
                    .lane = if (lane_change.removes()) null else "changed",
                    .main = if (main.removes()) null else "changed",
                    .base = "there",
                    .what = what,
                    .chosen = chosen,
                });
                if (chosen == .lane) try changes.append(arena, .{ .path = path, .change = if (lane_change.removes()) .removed else .modified, .how = .whole });
                continue;
            }
        }
        if (lane_change.removes()) {
            // Only entities of a scene the lane removed: refused above.
            continue;
        }

        // Both have contents (or only some entities are taken): merge them.
        const base_bytes: ?[]const u8 = if (lane_change.status == 'A' and (main_change == null or main_change.?.status == 'A')) null else try blob(arena, &runner, lane_change.old_blob);
        const lane_bytes = try blob(arena, &runner, lane_change.new_blob);
        const main_bytes = if (main_change) |main| try blob(arena, &runner, main.new_blob) else base_bytes orelse "";
        const change_kind: ChangeKind = if (main_change == null and lane_change.status == 'A') .added else .modified;

        if (is_scene) {
            const merged = try scene_merge.merge(arena, registry, base_bytes, lane_bytes, main_bytes, .{ .path = path, .choices = options.choices, .only = only });
            if (merged.fallback == null) {
                try conflicts.appendSlice(arena, merged.conflicts);
                for (merged.renumbered) |one| try renumbered.append(arena, .{ .path = path, .from = one.from, .to = one.to, .name = one.name });
                try notes.appendSlice(arena, merged.notes);
                if (merged.text) |text| {
                    if (!std.mem.eql(u8, text, main_bytes)) try changes.append(arena, .{
                        .path = path,
                        .change = change_kind,
                        .how = .scene,
                        .bytes = text,
                        .entities_added = merged.added,
                        .entities_removed = merged.removed,
                        .entities_changed = merged.changed,
                        .entities = merged.entities,
                    });
                }
                continue;
            }
            if (only != null) {
                try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: entities cannot be taken from it ({s}); take the whole file instead", .{ path, merged.fallback.? }));
                continue;
            }
            try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: merged as text ({s})", .{ path, merged.fallback.? }));
        }

        if (isBinary(base_bytes) or isBinary(lane_bytes) or isBinary(main_bytes) or isLink(lane_change.new_mode) or (if (main_change) |main| isLink(main.new_mode) else false)) {
            const chosen = options.choices.of(path);
            try conflicts.append(arena, .{
                .item = path,
                .path = path,
                .base = if (base_bytes) |bytes| try sizeText(arena, bytes.len) else null,
                .lane = try sizeText(arena, lane_bytes.len),
                .main = try sizeText(arena, main_bytes.len),
                .what = "both changed it, and it is not text: one side is taken whole",
                .chosen = chosen,
            });
            if (chosen == .lane) try changes.append(arena, .{ .path = path, .change = change_kind, .how = .whole });
            continue;
        }

        const clean = try scratch.mergeFile(&runner, base_bytes orelse "", lane_bytes, main_bytes, null);
        if (clean.conflicts == 0) {
            if (!std.mem.eql(u8, clean.bytes, main_bytes)) try changes.append(arena, .{ .path = path, .change = change_kind, .how = .text, .bytes = clean.bytes });
            continue;
        }
        const chosen = options.choices.of(path);
        try conflicts.append(arena, .{
            .item = path,
            .path = path,
            .lane = try placesText(arena, clean.conflicts),
            .main = try placesText(arena, clean.conflicts),
            .what = "both changed the same lines; a choice keeps that side's lines there and both sides' changes everywhere else",
            .chosen = chosen,
        });
        if (chosen) |side| {
            const resolved = try scratch.mergeFile(&runner, base_bytes orelse "", lane_bytes, main_bytes, side);
            if (!std.mem.eql(u8, resolved.bytes, main_bytes)) try changes.append(arena, .{ .path = path, .change = change_kind, .how = .text, .bytes = resolved.bytes });
        }
    }

    result.changes = changes.items;
    result.considered = considered.items;
    result.conflicts = conflicts.items;
    result.renumbered = renumbered.items;
    result.notes = notes.items;
    return result;
}

/// What `apply` did.
pub const Applied = struct {
    /// The merge commit (full sha); "" when there was nothing to commit.
    commit: []const u8 = "",
    files: u32 = 0,
    /// What the main copy had in no checkpoint (`.gitignore` names it) where the lane
    /// has a file, and where it is kept, in a sentence; "" for nothing. It is back
    /// by itself when the merge is undone.
    kept: []const u8 = "",
};

/// Put a plan on the main copy: write its files, stage them, and commit ONLY
/// them (other files the main copy has not checkpointed stay as they are).
/// The caller checked that none of the plan's paths has unsaved changes and
/// that no conflict is open. Strings live in `allocator`.
pub fn apply(allocator: Allocator, io: std.Io, root: []const u8, merge_plan: *const Plan) Error!Applied {
    if (merge_plan.open() > 0) return error.OpenConflicts;
    if (merge_plan.changes.len == 0) return .{};
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const update_key: manifest_sign.HeldSecret = try .hold(arena, io, root);
    defer update_key.putBack();
    var runner: git.Runner = .{ .io = io, .root = root };

    var taken: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var written: std.ArrayList([]const u8) = .empty;
    var arriving: std.ArrayList([]const u8) = .empty;
    var changing: std.ArrayList([]const u8) = .empty;
    for (merge_plan.changes) |change| {
        if (!safePath(change.path)) return error.IoFailed;
        try changing.append(arena, change.path);
        if (change.change != .removed) try arriving.append(arena, change.path);
    }
    var kept: written_over.Both = .{};
    const in_the_way = (written_over.inTheWay(arena, &runner, arriving.items, &.{merge_plan.tip}) catch |err| return narrowed(err)).files;
    const unseen = written_over.unseen(arena, &runner, "", .named, changing.items) catch |err| return narrowed(err);
    const own = try std.mem.concat(arena, []const u8, &.{ in_the_way, unseen });
    var main_copy: ?history.History = if (own.len > 0) history.History.open(arena, io, root) catch |err| return narrowed(err) else null;
    defer if (main_copy) |*at| at.unfinished.end(at, arena);
    if (main_copy) |*at| kept.over = written_over.keep(at, arena, own, written_over.reason_over, merge_plan.tip, merge_plan.head) catch |err| return narrowed(err);
    errdefer if (main_copy) |*at| kept.putBack(at, arena);
    for (merge_plan.changes) |change| {
        if (change.change == .removed) {
            try removed.append(arena, change.path);
        } else if (change.bytes) |bytes| {
            const absolute = try std.fs.path.join(arena, &.{ root, change.path });
            if (std.fs.path.dirname(absolute)) |parent| std.Io.Dir.cwd().createDirPath(io, parent) catch return error.IoFailed;
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = absolute, .data = bytes }) catch return error.IoFailed;
            try written.append(arena, change.path);
        } else {
            try taken.append(arena, change.path);
        }
    }
    try inChunks(arena, &runner, &.{ "checkout", merge_plan.tip, "--" }, taken.items);
    try inChunks(arena, &runner, &.{ "rm", "-q", "--ignore-unmatch", "--" }, removed.items);
    try inChunks(arena, &runner, &.{ "add", "--" }, written.items);

    // Commit only the merge's paths: whatever else the main copy has
    // unsaved stays unsaved. The paths go through a file, so a lane of a
    // thousand assets is not a command line Windows refuses.
    var scratch: Scratch = .{ .io = io, .root = root, .arena = arena };
    defer scratch.remove();
    var list: std.Io.Writer.Allocating = .init(arena);
    for (merge_plan.changes) |change| list.writer.print("{s}{s}\x00", .{ literal_magic, change.path }) catch return error.OutOfMemory;
    const list_path = try scratch.write("paths", list.written());

    const subject = try merge_plan.subject(arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "commit", "-q", "--no-verify", "-m", subject });
    if (merge_plan.took.len > 0) {
        const took = try std.mem.join(arena, ", ", merge_plan.took);
        try argv.appendSlice(arena, &.{ "-m", try std.fmt.allocPrint(arena, "Took only part of the lane: {s}.", .{took}) });
    }
    const trailers = try std.fmt.allocPrint(arena, "{s}: {s}\n{s}: {s}", .{ trailer.lane, merge_plan.lane, trailer.lane_tip, merge_plan.tip });
    try argv.appendSlice(arena, &.{ "-m", trailers, "--pathspec-from-file", list_path, "--pathspec-file-nul" });
    const committed = try runner.run(arena, argv.items);
    if (!committed.ok) {
        git.logFailure(&.{"commit"}, committed);
        return error.GitFailed;
    }
    const head = try runner.output(allocator, &.{ "rev-parse", "HEAD" });
    if (main_copy) |*at| kept.settle(at, arena);
    return .{
        .commit = head,
        .files = @intCast(merge_plan.changes.len),
        .kept = if (kept.over) |one| try std.fmt.allocPrint(allocator, "{f}: kept aside as {s}", .{ kept, one.id }) else "",
    };
}

/// What went wrong with a file of the main copy's own.
fn narrowed(err: history.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.GitFailed => error.GitFailed,
        else => error.IoFailed,
    };
}

/// The paths the merge looks at (`Plan.considered`) that have changes in the
/// main copy no checkpoint holds (changed, removed, or there and untracked):
/// a merge over them would take them into its commit, or lose them. Lives
/// in `arena`.
pub fn unsaved(arena: Allocator, io: std.Io, root: []const u8, merge_plan: *const Plan) Error![]const []const u8 {
    var runner: git.Runner = .{ .io = io, .root = root };
    var found: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < merge_plan.considered.len) {
        const end = @min(merge_plan.considered.len, at + chunk_len);
        var argv: std.ArrayList([]const u8) = .empty;
        // `git.only_look`: a plan is answered from this, and writes nothing.
        try argv.appendSlice(arena, &.{ git.only_look, "status", "--porcelain", "-z", "--untracked-files=all", "--" });
        try appendLiteral(arena, &argv, merge_plan.considered[at..end]);
        const status = try runner.run(arena, argv.items);
        if (!status.ok) {
            git.logFailure(&.{"status"}, status);
            return error.GitFailed;
        }
        var records = std.mem.splitScalar(u8, status.stdout, 0);
        while (records.next()) |record| {
            if (record.len < 4) continue;
            try found.append(arena, record[3..]);
            // A rename's record is followed by its old path.
            if (record[0] == 'R' or record[0] == 'C') _ = records.next();
        }
        at = end;
    }
    return found.items;
}

/// Make the main copy's unsaved changes to `paths` a checkpoint of their own,
/// `edit: saved before merging <lane>`, so the merge goes on top of them and
/// Undo of the merge leaves them as they were (as switching saves first:
/// `history.DirtyChoice.save_first`). The new commit's sha, in `arena`.
pub fn saveFirst(arena: Allocator, io: std.Io, root: []const u8, lane: []const u8, paths: []const []const u8) Error![]const u8 {
    var runner: git.Runner = .{ .io = io, .root = root };
    try inChunks(arena, &runner, &.{ "add", "-A", "--" }, paths);
    var argv: std.ArrayList([]const u8) = .empty;
    const subject = try std.fmt.allocPrint(arena, "{s}saved before merging {s}", .{ history.prefix.direct_edit, lane });
    try argv.appendSlice(arena, &.{ "commit", "-q", "--no-verify", "-m", subject, "--" });
    try appendLiteral(arena, &argv, paths);
    const committed = try runner.run(arena, argv.items);
    if (!committed.ok) {
        git.logFailure(&.{"commit"}, committed);
        return error.GitFailed;
    }
    return runner.output(arena, &.{ "rev-parse", "HEAD" });
}

// ─── Helpers ─────────────────────────────────────────────────────────────

/// `git diff --raw` between two commits, one record per path (no renames: a
/// rename is a removal and an addition, each merged on its own).
fn rawDiff(arena: Allocator, runner: *git.Runner, from: []const u8, to: []const u8) Error![]const RawChange {
    const out = try runner.run(arena, &.{ "diff", "--raw", "-z", "--no-renames", "--no-abbrev", from, to });
    if (!out.ok) {
        git.logFailure(&.{ "diff", "--raw" }, out);
        return error.GitFailed;
    }
    var list: std.ArrayList(RawChange) = .empty;
    var fields = std.mem.splitScalar(u8, out.stdout, 0);
    while (fields.next()) |header| {
        if (header.len == 0) continue;
        const path = fields.next() orelse break;
        // ":<old mode> <new mode> <old sha> <new sha> <status>"
        var columns = std.mem.tokenizeScalar(u8, std.mem.trimStart(u8, header, ":"), ' ');
        const old_mode = columns.next() orelse continue;
        const new_mode = columns.next() orelse continue;
        const old_blob = columns.next() orelse continue;
        const new_blob = columns.next() orelse continue;
        const status = columns.next() orelse continue;
        if (status.len == 0) continue;
        try list.append(arena, .{
            .path = path,
            .status = status[0],
            .old_mode = old_mode,
            .new_mode = new_mode,
            .old_blob = old_blob,
            .new_blob = new_blob,
        });
    }
    return list.items;
}

fn findChange(changes: []const RawChange, path: []const u8) ?RawChange {
    for (changes) |change| {
        if (std.mem.eql(u8, change.path, path)) return change;
    }
    return null;
}

fn changeOf(change: RawChange) ChangeKind {
    return switch (change.status) {
        'A' => .added,
        'D' => .removed,
        else => .modified,
    };
}

fn blob(arena: Allocator, runner: *git.Runner, sha: []const u8) Error![]const u8 {
    const out = try runner.run(arena, &.{ "cat-file", "blob", sha });
    if (!out.ok) {
        git.logFailure(&.{ "cat-file", "blob" }, out);
        return error.GitFailed;
    }
    return out.stdout;
}

fn isBinary(bytes: ?[]const u8) bool {
    const data = bytes orelse return false;
    return std.mem.indexOfScalar(u8, data[0..@min(data.len, binary_probe_len)], 0) != null;
}

/// A symbolic link or a submodule: never merged as text.
fn isLink(mode: []const u8) bool {
    return std.mem.eql(u8, mode, "120000") or std.mem.eql(u8, mode, "160000");
}

fn sizeText(arena: Allocator, bytes: usize) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{d} bytes", .{bytes});
}

/// A path as git spells it: no leading `./`.
fn trimSlash(path: []const u8) []const u8 {
    var rest = path;
    while (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
    return rest;
}

/// A path git handed us, checked anyway before a file is written there.
fn safePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// `git <prefix> <paths…>`, a hundred paths at a time.
fn inChunks(arena: Allocator, runner: *git.Runner, prefix: []const []const u8, paths: []const []const u8) Error!void {
    var at: usize = 0;
    while (at < paths.len) {
        const end = @min(paths.len, at + chunk_len);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, prefix);
        try appendLiteral(arena, &argv, paths[at..end]);
        const out = try runner.run(arena, argv.items);
        if (!out.ok) {
            git.logFailure(prefix, out);
            return error.GitFailed;
        }
        at = end;
    }
}

/// Append `paths` as literal pathspecs.
fn appendLiteral(arena: Allocator, argv: *std.ArrayList([]const u8), paths: []const []const u8) error{OutOfMemory}!void {
    for (paths) |path| try argv.append(arena, try std.mem.concat(arena, u8, &.{ literal_magic, path }));
}

/// The entities `specs` name (`<id>` or `<Name>`), as ids in the lane's file.
fn resolveEntities(arena: Allocator, runner: *git.Runner, tip: []const u8, path: []const u8, specs: []const []const u8, notes: *std.ArrayList([]const u8)) Error![]const Entity {
    var ids: std.ArrayList(Entity) = .empty;
    var text: ?[]const u8 = null;
    for (specs) |spec| {
        if (std.fmt.parseInt(Entity, spec, 10)) |id| {
            try ids.append(arena, id);
            continue;
        } else |_| {}
        if (text == null) {
            const at = try std.fmt.allocPrint(arena, "{s}:{s}", .{ tip, path });
            text = (try runner.probe(arena, &.{ "show", at })) orelse "";
        }
        const named = try scene_merge.idsNamed(arena, text.?, spec);
        switch (named.len) {
            0 => try notes.append(arena, try std.fmt.allocPrint(arena, "{s}#{s}: no entity by that name in the lane's file", .{ path, spec })),
            1 => try ids.append(arena, named[0]),
            else => try notes.append(arena, try std.fmt.allocPrint(arena, "{s}#{s}: {d} entities have that name in the lane's file; name it by id", .{ path, spec, named.len })),
        }
    }
    return ids.items;
}

/// The merge's own files — `git merge-file`'s three inputs, the commit's path
/// list — in `.zigame/merge/`, removed with the folder when the work is done.
const Scratch = struct {
    io: std.Io,
    root: []const u8,
    arena: Allocator,
    folder: ?[]const u8 = null,

    const Merged = struct { bytes: []const u8, conflicts: u32 };

    /// Write `name` in the folder; its absolute path.
    fn write(self: *Scratch, name: []const u8, bytes: []const u8) Error![]const u8 {
        const folder = self.folder orelse blk: {
            const made = try self.empty();
            self.folder = made;
            break :blk made;
        };
        const path = try std.fs.path.join(self.arena, &.{ folder, name });
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = bytes }) catch return error.IoFailed;
        return path;
    }

    /// The folder, made new. **A project can come with links of its own**, and
    /// a plan runs without asking anyone (`permissions.isDryRun`): a link where
    /// the folder goes is refused, and whatever a project left inside goes
    /// first, so no write and no removal lands outside the project.
    fn empty(self: *Scratch) Error![]const u8 {
        const cwd = std.Io.Dir.cwd();
        const made = try std.fs.path.join(self.arena, &.{ self.root, scratch_folder });
        for ([_][]const u8{ std.fs.path.dirname(made).?, made }) |path| {
            const stat = cwd.statFile(self.io, path, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .sym_link) continue;
            log.warn("{s} is a link, so the merge's own files cannot go there; delete it and merge again", .{path});
            return error.IoFailed;
        }
        cwd.deleteTree(self.io, made) catch return error.IoFailed;
        cwd.createDirPath(self.io, made) catch return error.IoFailed;
        return made;
    }

    /// `git merge-file -p`: both sides' changes against the base, and the
    /// places they changed the same lines. `side` keeps that side's lines there.
    fn mergeFile(self: *Scratch, runner: *git.Runner, base: []const u8, lane: []const u8, main: []const u8, side: ?Side) Error!Merged {
        const main_path = try self.write("main", main);
        const base_path = try self.write("base", base);
        const lane_path = try self.write("lane", lane);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{ "merge-file", "-p" });
        if (side) |chosen| try argv.append(self.arena, if (chosen == .lane) "--theirs" else "--ours");
        try argv.appendSlice(self.arena, &.{ "-L", "main", "-L", "base", "-L", "lane", main_path, base_path, lane_path });
        const out = try runner.run(self.arena, argv.items);
        const code: u8 = switch (out.term) {
            .exited => |code| code,
            else => return error.GitFailed,
        };
        // The number of conflicts (at most 127), or a negative number on error.
        if (code >= 128) {
            git.logFailure(&.{"merge-file"}, out);
            return error.GitFailed;
        }
        return .{ .bytes = out.stdout, .conflicts = code };
    }

    fn remove(self: *Scratch) void {
        const folder = self.folder orelse return;
        std.Io.Dir.cwd().deleteTree(self.io, folder) catch {};
    }
};

test {
    _ = @import("merge_tests.zig");
}

/// "its lines in 1 place" / "its lines in 3 places": a text file's side of a
/// conflict, said the way the merge sheet shows it.
fn placesText(arena: std.mem.Allocator, places: usize) ![]const u8 {
    return std.fmt.allocPrint(arena, "its lines in {d} place{s}", .{ places, if (places == 1) "" else "s" });
}
