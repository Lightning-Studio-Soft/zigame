//! The checkpoint history of one project: what happened, and how to go back to
//! any of it without losing anything (docs/HISTORY.md).
//!
//! Git is the store (VISION: "git is the undo stack"). This module is the
//! plumbing only — no UI, no `ops`, no MCP: every call answers with a structured
//! result a card can render, and every destructive call refuses until the human
//! has chosen what happens to the files it would delete.
//!
//! The model in one paragraph. A **checkpoint** is a commit; its subject prefix
//! says what made it (`agent: ` a turn, `edit: ` a direct edit in the editor,
//! `rollback: ` a rollback, `restore: ` a restore of kept-aside files, `Revert "`
//! an undo). A **rollback** is a NEW commit that restores an older tree, so
//! history stays linear and the later checkpoints are still there, greyed out,
//! behind "Return to latest" — which is found from the `Rollback-Of:` /
//! `Was-Head:` trailers the rollback commit carries. A **version** is an
//! annotated tag `v/<slug>` whose message holds the human name. A **fork** is a
//! branch `fork/<slug>`. Files a rollback or a switch would delete can be kept
//! aside under `.zigame/aside/<id>/` with a manifest, and restored later.
//!
//! Everything here is safe to point at a user's project and impossible to point
//! at anything else: `open` refuses a directory that is not the root of a git
//! repository holding a `project.json`.
const std = @import("std");

const git = @import("git.zig");
const left_out = @import("left_out.zig");
const written_over = @import("written_over.zig");
const slug_mod = @import("slug.zig");
const scene_diff = @import("scene_diff.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");
const whole_file = @import("../util/whole_file.zig");
const project_mod = @import("../project/project.zig");
const cut_off = @import("cut_off.zig");

const log = @import("../util/log.zig").scoped(.history);

pub const slug = slug_mod;
pub const Runner = git.Runner;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const SceneDiff = scene_diff.SceneDiff;
pub const EntityRef = scene_diff.EntityRef;
pub const EntityChange = scene_diff.EntityChange;
pub const FieldChange = scene_diff.FieldChange;

/// Everything this module can refuse to do, named so a card can say why.
pub const Error = error{
    /// The directory has no `project.json`: it is not a zigame project, and
    /// nothing here will touch it (this is what keeps history off the engine's
    /// own repository).
    NotAProject,
    /// There is no git repository in the directory (one above it is not its
    /// own): a project without a history, which can begin one.
    NotARepository,
    /// HEAD is not on a branch. Nothing is safe to do until it is.
    DetachedHead,
    /// A merge, rebase, revert, cherry-pick or bisect is half-finished.
    OperationInProgress,
    /// No such checkpoint, version, fork or aside set.
    NotFound,
    /// The plan deletes files and the caller passed no `deleted` choice. The
    /// confirmation card is the only thing allowed to choose.
    DeletedChoiceRequired,
    /// The plan would lose uncommitted changes and no `dirty` choice was given.
    DirtyChoiceRequired,
    /// A version or fork of that name is already there.
    AlreadyExists,
    /// The name has nothing sluggable in it.
    InvalidName,
    /// HEAD is already the newest checkpoint; there is nothing to return to.
    AlreadyAtLatest,
    /// `makeMainLine` needs the fork checked out (switch to it first, look at
    /// it, then promote it — never a silent file change).
    NotOnFork,
    /// The operation needs a clean tree and takes no choices about it.
    UncommittedChanges,
    /// A `.env` that is in no checkpoint would be written over. It is named in
    /// the log; nothing was changed.
    EnvInTheWay,
    /// A write finished but left the tree dirty. A bug, or an editor writing
    /// underneath us; reported rather than papered over.
    TreeNotClean,
    /// `git` is missing, or a command failed (its stderr is in the log).
    GitFailed,
    /// A file could not be read, written or copied.
    IoFailed,
    OutOfMemory,
};

/// What made a checkpoint. Read from the commit subject; the two ref-derived
/// kinds (`version`, `fork_point`) only apply when the subject says nothing.
pub const Kind = enum {
    /// `agent: <caption>` — one completed agent turn (`ops.Session.checkpoint`).
    agent_turn,
    /// `edit: <caption>` — one direct edit by the human (a gizmo drag, an
    /// inspector change, a drop).
    direct_edit,
    /// `rollback: to <id> - <caption>` — this module's rollback commit.
    rollback,
    /// `restore: <caption>` — kept-aside files brought back.
    restore,
    /// `Revert "<subject>"` — `ops.Session.undoLastCheckpoint`.
    undo,
    /// `merge: <lane>: <caption>` — a lane merged back as one checkpoint
    /// (`merge_lane`); Undo takes it back like any other.
    merge,
    /// `upgrade: <old> → <new>` — an upgrade tried on a copy and taken as one
    /// checkpoint (`upgrade_project`); Undo brings back the files and so the
    /// old `engine`.
    upgrade,
    /// No engine prefix, but a `v/<slug>` tag points here.
    version,
    /// No engine prefix, but a `fork/<slug>` branch tip is here.
    fork_point,
    /// A commit the engine did not make: the first commit, a hand-made one, a
    /// merge. Shown with its subject as written.
    other,
};

/// Subject prefixes. The editor and the ops layer must use exactly these.
pub const prefix = struct {
    /// `ops.Session.checkpoint_prefix` — kept in step by a test that asserts it.
    pub const agent_turn = "agent: ";
    /// Written by the editor for a direct edit (gizmo, inspector, drop).
    pub const direct_edit = "edit: ";
    /// Written by `rollback` / `returnToLatest` / `switchTo`.
    pub const rollback = "rollback: ";
    /// Written by `restoreAside`.
    pub const restore = "restore: ";
    /// Git's own `revert --no-edit` subject, which `undoLastCheckpoint` makes.
    pub const undo = "Revert \"";
    /// What **git 2.36 and later** write instead of a nested `Revert "Revert "`
    /// when a revert reverts a revert: a REDO. Older gits nest the wrappers;
    /// both spellings are read everywhere this module reads a subject.
    pub const redo = "Reapply \"";
    /// Written by `merge_lane` (`merge.zig`): a lane merged back as one commit,
    /// `merge: <lane>: <its last caption>`. A checkpoint like `agent: ` and
    /// `edit: `, so Undo takes a merge back; its `Kind` is `merge` (`mergeOf`
    /// reads the lane back out).
    pub const merge = "merge: ";
    /// Written by `upgrade_project` when the person takes an upgrade:
    /// `upgrade: 1.0.0 → 1.1.0`. A checkpoint like `merge: `.
    pub const upgrade = "upgrade: ";
};

/// What `remove_file` calls the commit that keeps a file as it stands before it
/// goes, around the file's path: `agent: Kept ui/shop.json before removing it`
/// when the agent wrote it last, `edit: …` when somebody else did. It is no entry
/// of the undo stack (`Reading.isKept`), and the prefix decides what Undo does
/// with it (`keptUnder`).
pub const kept_head = "Kept ";
pub const kept_tail = " before removing it";

// ─── The undo/redo stack (docs/HISTORY.md → "Undo and redo") ───────────

/// What a commit does to the project once its `Revert "` / `Reapply "` wrappers
/// are peeled off. Undo and redo are one operation in two directions, so one
/// reading of a subject answers for both — and for the buttons that offer them.
pub const Direction = enum {
    /// A checkpoint (`agent: X`, `edit: X`) or a redo of one: the commit ADDS
    /// the change, so Undo is what applies to it.
    applies,
    /// An undo of a checkpoint, or an undo of a redo: the commit REMOVES the
    /// change, so Redo is what applies to it.
    reverts,
    /// A rollback, a restore, the first commit, a person's own commit — or a
    /// revert of one. Neither Undo nor Redo touches it.
    not_a_checkpoint,
};

/// A commit subject read as an entry in that stack.
pub const Reading = struct {
    direction: Direction,
    /// How many `Revert "` / `Reapply "` wrappers the subject carries. **Zero
    /// means a fresh checkpoint**, which is what ends a redo run: making an edit
    /// after undoing throws the redo stack away, exactly as any editor does.
    wrappers: usize,
    /// The subject with every wrapper removed (`agent: …` / `edit: …`).
    inner: []const u8,

    /// Whether the commit only keeps a file's copy (`kept_head`), whatever wraps
    /// it: Undo and Redo pass over it.
    pub fn isKept(self: Reading) bool {
        if (self.direction == .not_a_checkpoint) return false;
        const caption = captionOf(self.inner);
        if (caption.len <= kept_head.len + kept_tail.len) return false;
        return std.mem.startsWith(u8, caption, kept_head) and std.mem.endsWith(u8, caption, kept_tail);
    }
};

/// Read a commit subject as a stack entry. Each `Revert "` wrapper flips the
/// direction; `Reapply "` is already the flipped one, so it does not flip again.
/// `agent: X` applies, `Revert "agent: X"` reverts, and both
/// `Reapply "agent: X"` and `Revert "Revert "agent: X""` apply again.
pub fn read(subject: []const u8) Reading {
    var inner = subject;
    var applies = true;
    var wrappers: usize = 0;
    while (true) {
        if (std.mem.startsWith(u8, inner, prefix.undo)) {
            inner = inner[prefix.undo.len..];
            applies = !applies;
        } else if (std.mem.startsWith(u8, inner, prefix.redo)) {
            inner = inner[prefix.redo.len..];
        } else break;
        const end = std.mem.lastIndexOfScalar(u8, inner, '"') orelse
            return .{ .direction = .not_a_checkpoint, .wrappers = wrappers, .inner = subject };
        inner = inner[0..end];
        wrappers += 1;
        // A subject cannot honestly carry this many wrappers; something else
        // wrote it, and a stack reading of it would be a guess.
        if (wrappers > 64) return .{ .direction = .not_a_checkpoint, .wrappers = wrappers, .inner = subject };
    }
    // Both engine-written checkpoint prefixes count: a gizmo drag committed as
    // `edit: ` is exactly as undoable as an agent turn.
    // So does a lane merged back (`merge: `): Undo takes the whole merge back.
    // And an upgrade taken (`upgrade: `): Undo brings back the old `engine`.
    const is_checkpoint = std.mem.startsWith(u8, inner, prefix.agent_turn) or
        std.mem.startsWith(u8, inner, prefix.direct_edit) or
        std.mem.startsWith(u8, inner, prefix.merge) or
        std.mem.startsWith(u8, inner, prefix.upgrade);
    if (!is_checkpoint) return .{ .direction = .not_a_checkpoint, .wrappers = wrappers, .inner = inner };
    return .{ .direction = if (applies) .applies else .reverts, .wrappers = wrappers, .inner = inner };
}

/// Where Undo and Redo point, as indices into a run of commit subjects read
/// newest first.
pub const Stack = struct {
    /// The checkpoint Undo reverts, or null when there is nothing left to undo.
    undo: ?usize = null,
    /// The undo commit Redo reverts, or null when there is nothing to put back.
    redo: ?usize = null,
};

/// Both targets over one run of subjects (newest first).
pub fn stackOf(subjects: []const []const u8) Stack {
    return .{ .undo = undoTarget(subjects), .redo = redoTarget(subjects) };
}

/// The newest checkpoint that is not already undone — what Ctrl+Z reverts.
///
/// Walk back from HEAD letting every undo cancel the next checkpoint below it,
/// and take the first checkpoint left standing; that is what makes Ctrl+Z
/// repeatable instead of alternating with Ctrl+Y. The walk **stops at the first
/// commit that is not a stack entry** — a rollback, a restore, the project's
/// first commit — because those replace the tree wholesale and a reverse patch
/// across one would not apply. Roll back instead; it reaches any checkpoint.
///
/// A file's copy kept before its removal is no step of its own: it belongs to the
/// checkpoint that holds the removal (`keptUnder`).
pub fn undoTarget(subjects: []const []const u8) ?usize {
    var undone: usize = 0;
    for (subjects, 0..) |subject, index| {
        const reading = read(subject);
        if (reading.isKept()) continue;
        switch (reading.direction) {
            .reverts => undone += 1,
            .applies => {
                if (undone == 0) return index;
                undone -= 1;
            },
            .not_a_checkpoint => return null,
        }
    }
    return null;
}

/// The most recently undone checkpoint that has not been put back — what
/// Ctrl+Y reapplies. The mirror of `undoTarget`, restricted to the unbroken run
/// of undo/redo commits at HEAD: a fresh checkpoint (no wrappers) ends the run.
pub fn redoTarget(subjects: []const []const u8) ?usize {
    var redone: usize = 0;
    for (subjects, 0..) |subject, index| {
        const reading = read(subject);
        if (reading.wrappers == 0) return null;
        if (reading.isKept()) continue;
        switch (reading.direction) {
            .applies => redone += 1,
            .reverts => {
                if (redone == 0) return index;
                redone -= 1;
            },
            .not_a_checkpoint => return null,
        }
    }
    return null;
}

/// **What Undo takes back together with `subjects[target]`**, newest first: the
/// copies of files the agent had made or changed since the checkpoint before, and
/// then removed. One Undo so gives back the project as it was at that checkpoint.
/// A copy of what somebody else wrote (`edit: Kept …`) is not among them: Undo
/// brings that file back, and it stays. Caller frees.
pub fn keptUnder(allocator: std.mem.Allocator, subjects: []const []const u8, target: usize) error{OutOfMemory}![]usize {
    var found: std.ArrayList(usize) = .empty;
    errdefer found.deinit(allocator);
    // The undo and the redo of a checkpoint are one commit each, copies and all.
    if (read(subjects[target]).wrappers == 0) {
        for (subjects[target + 1 ..], target + 1..) |subject, index| {
            const reading = read(subject);
            if (reading.wrappers > 0) continue;
            // The checkpoint before: the copies under it are its own.
            if (!reading.isKept()) break;
            if (std.mem.startsWith(u8, reading.inner, prefix.agent_turn)) try found.append(allocator, index);
        }
    }
    return found.toOwnedSlice(allocator);
}

/// The copies above `subjects[target]`, newest first, which Undo passed over on
/// its way there. One of them can hold a later version of a file the target
/// wrote, and the target then goes back only together with it. Caller frees.
pub fn keptOver(allocator: std.mem.Allocator, subjects: []const []const u8, target: usize) error{OutOfMemory}![]usize {
    var found: std.ArrayList(usize) = .empty;
    errdefer found.deinit(allocator);
    for (subjects[0..target], 0..) |subject, index| {
        const reading = read(subject);
        if (reading.wrappers == 0 and reading.isKept()) try found.append(allocator, index);
    }
    return found.toOwnedSlice(allocator);
}

/// Commit trailers a rollback commit carries, so "Return to latest" can find
/// the state the first rollback left behind.
pub const trailer = struct {
    /// Full sha of the checkpoint whose tree was restored.
    pub const rollback_of = "Rollback-Of:";
    /// Full sha HEAD was at just before the rollback.
    pub const was_head = "Was-Head:";
};

/// Ref namespaces. A version is a tag, a fork is a branch.
pub const version_ref_prefix = "v/";
pub const fork_ref_prefix = "fork/";

/// Project-relative folder kept-aside files live under (inside the git-ignored
/// `.zigame/`, so they are never committed by the next checkpoint).
pub const aside_root = ".zigame/aside";

/// As much of a list of files kept aside is read: a folder of half a million is one set.
const max_manifest_bytes = 64 << 20;

/// One path in a checkpoint's diff.
pub const FileChange = struct {
    pub const Status = enum { added, modified, deleted, renamed, other };
    status: Status,
    /// Project-relative, forward slashes (git's own spelling).
    path: []const u8,
};

/// One commit, as the strip and `/history` show it.
pub const Checkpoint = struct {
    /// Full sha.
    id: []const u8,
    kind: Kind,
    /// Which way this commit moves the project (`read`). `kind` says a commit is
    /// a revert-family one; this says whether it is an undo (`reverts`) or a
    /// redo (`applies`), which the two spellings of the subject do not.
    direction: Direction = .not_a_checkpoint,
    /// The subject with its prefix removed — what the card writes on the row.
    caption: []const u8,
    /// The subject as committed.
    subject: []const u8,
    /// Commit time, seconds since the epoch (UTC).
    timestamp: i64,
    files: []const FileChange,
    added: u32,
    modified: u32,
    deleted: u32,
    /// This commit is HEAD.
    is_head: bool,
    /// The history begins with it: no commit is under it, so Undo stops there.
    is_first: bool = false,
    /// This checkpoint is newer than the state the working tree is in — it was
    /// rolled back past. The strip greys these and offers "Return to latest".
    newer_than_current: bool,
    /// `v/<slug>` tags pointing here (slugs, without the namespace).
    versions: []const []const u8,
    /// `fork/<slug>` branch tips here.
    forks: []const []const u8,
    /// `Rollback-Of:` trailer, when this is a rollback commit.
    rollback_of: ?[]const u8,
    /// `Was-Head:` trailer, when this is a rollback commit.
    was_head: ?[]const u8,

    /// The subject as Undo and Redo read it (`stackOf`): the first commit is no step to take back.
    pub fn stackSubject(self: Checkpoint) []const u8 {
        return if (self.is_first) "" else self.subject;
    }

    /// The seven characters everything shows instead of the sha.
    pub fn shortId(self: Checkpoint) []const u8 {
        return self.id[0..@min(7, self.id.len)];
    }
};

/// `list`'s answer. Free with `deinit`.
pub const Log = struct {
    arena: *std.heap.ArenaAllocator,
    /// Newest first.
    checkpoints: []const Checkpoint,
    /// Full sha of HEAD (empty in a repository with no commits).
    head: []const u8,
    /// The checkpoint the working tree actually holds: HEAD, or — when HEAD is
    /// a rollback — the checkpoint that rollback restored.
    effective_head: []const u8,
    /// The branch HEAD is on.
    branch: []const u8,
    /// The repository's main line (`master`, `main`, whatever it uses).
    main_line: []const u8,

    pub fn deinit(self: Log) void {
        destroyArena(self.arena);
    }

    /// Where Undo and Redo point in THIS log -- the same reading `Ctrl+Z` and
    /// `Ctrl+Y` use, so a disabled button and a refused key cannot disagree.
    /// Indices are into `checkpoints`; null means the action is unavailable.
    pub fn stack(self: Log, scratch: std.mem.Allocator) Error!Stack {
        const subjects = scratch.alloc([]const u8, self.checkpoints.len) catch return error.OutOfMemory;
        defer scratch.free(subjects);
        for (self.checkpoints, 0..) |checkpoint, index| subjects[index] = checkpoint.stackSubject();
        return stackOf(subjects);
    }

    /// The checkpoint with this id (or short id), if it is in the list.
    pub fn find(self: Log, id: []const u8) ?Checkpoint {
        for (self.checkpoints) |checkpoint| {
            if (std.mem.startsWith(u8, checkpoint.id, id)) return checkpoint;
        }
        return null;
    }
};

/// What `list` reads.
pub const ListOptions = struct {
    /// Most checkpoints to read. The strip shows a handful; `/history` scrolls.
    limit: usize = 200,
    /// Work out `Log.main_line` — a `git config` process (and a `show-ref` or
    /// two when the answer is not the branch HEAD is on). **The strip passes
    /// false**: it draws the branch and never the main line, and that process
    /// was half of what a refresh cost after the log itself (docs/HISTORY.md). `Log.main_line` is then empty.
    main_line: bool = true,
};

// ─── Choices the confirmation card collects ──────────────────────────────────

/// What happens to files that exist now and not at the target.
pub const DeletedChoice = enum {
    /// Remove them. They stay in git history, so nothing is unrecoverable.
    delete,
    /// Move them to `.zigame/aside/<id>/` first, with a manifest, so
    /// `restoreAside` can put them back.
    keep_aside,
};

/// What happens to uncommitted changes the operation would overwrite.
pub const DirtyChoice = enum {
    /// Commit them first as `edit: …`, so they become a checkpoint of their own.
    save_first,
    /// Throw them away.
    discard,
};

/// The two answers the card collects. Both start null: an operation whose plan
/// needs one and does not have it refuses.
pub const Choices = struct {
    deleted: ?DeletedChoice = null,
    dirty: ?DirtyChoice = null,
};

/// What a rollback or a fork switch would do to the working tree. Pure: nothing
/// on disk changes to compute it. Free with `deinit`.
pub const Plan = struct {
    arena: *std.heap.ArenaAllocator,
    /// Full sha (rollback) or branch tip (switch) being moved to.
    target: []const u8,
    target_caption: []const u8,
    target_kind: Kind,
    target_time: i64,
    /// Full sha of HEAD now.
    current: []const u8,
    current_caption: []const u8,
    /// Files whose contents differ and would be overwritten.
    modified: []const []const u8,
    /// Files that exist now and not at the target: **these get deleted**.
    deleted: []const []const u8,
    /// Files that do not exist now and do at the target: these come back.
    restored: []const []const u8,
    /// Tracked files with uncommitted changes that would be lost.
    dirty: []const []const u8,
    /// Untracked files that stay as they are. Listed for the card to mention.
    untracked: []const []const u8,
    /// How much `dirty` is on the disk: what Discard keeps aside.
    dirty_bytes: u64 = 0,
    /// Files that no checkpoint holds, where one that comes back goes: each is moved
    /// aside first (`written_over.zig`).
    written_over: []const []const u8 = &.{},
    written_over_bytes: u64 = 0,
    /// Those of them that "Save first" takes into its checkpoint instead: no line of
    /// `.gitignore` names them. None when there is nothing to save.
    saved_first: []const []const u8 = &.{},
    saved_first_bytes: u64 = 0,

    pub fn deinit(self: Plan) void {
        destroyArena(self.arena);
    }

    /// Nothing to do: the target tree is the tree we are in.
    pub fn isEmpty(self: Plan) bool {
        return self.modified.len == 0 and self.deleted.len == 0 and self.restored.len == 0;
    }

    /// The card must offer **Delete N files · Keep them aside · Cancel**.
    pub fn needsDeletedChoice(self: Plan) bool {
        return self.deleted.len > 0;
    }

    /// The card must offer **Save first · Discard · Cancel**.
    pub fn needsDirtyChoice(self: Plan) bool {
        return self.dirty.len > 0;
    }
};

/// What a rollback did. Free with `deinit`.
pub const RollbackResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// Full sha of the new rollback commit; empty when the tree already matched
    /// the target and there was nothing to commit.
    commit: []const u8,
    /// The checkpoint that was restored.
    target: []const u8,
    target_caption: []const u8,
    /// Files in the rollback commit.
    files_changed: u32,
    deleted: []const []const u8,
    restored: []const []const u8,
    /// The id of the kept-aside set (`.zigame/aside/<id>/`), when files were
    /// kept: what `restoreAside` takes.
    aside: ?[]const u8,
    /// The `edit: …` commit made for `dirty = .save_first`, when there was one.
    saved_commit: ?[]const u8,
    /// What was in no checkpoint and is kept aside now.
    kept: written_over.Both = .{},

    pub fn deinit(self: RollbackResult) void {
        destroyArena(self.arena);
    }

    /// Whether anything actually moved.
    pub fn changed(self: RollbackResult) bool {
        return self.commit.len > 0;
    }
};

/// A named version: an annotated tag `v/<slug>` whose message is the name.
pub const Version = struct {
    /// Ref component after `v/`.
    slug: []const u8,
    /// The human name, from the tag message.
    name: []const u8,
    /// The checkpoint it names.
    commit: []const u8,
    /// That checkpoint's caption.
    caption: []const u8,
    /// When the tag was made.
    created: i64,
};

/// The versions in a project, newest tag first. Free with `deinit`.
pub const VersionList = struct {
    arena: *std.heap.ArenaAllocator,
    items: []const Version,

    pub fn deinit(self: VersionList) void {
        destroyArena(self.arena);
    }

    /// The version with this slug, if there is one.
    pub fn find(self: VersionList, wanted: []const u8) ?Version {
        for (self.items) |version| {
            if (std.mem.eql(u8, version.slug, wanted)) return version;
        }
        return null;
    }
};

/// A fork: the branch `fork/<slug>`.
pub const Fork = struct {
    /// Ref component after `fork/`.
    slug: []const u8,
    /// The human name (the branch description), or the slug when it has none.
    name: []const u8,
    /// Full branch name (`fork/<slug>`) — what `switchTo` takes.
    branch: []const u8,
    /// The branch tip.
    tip: []const u8,
    tip_caption: []const u8,
    tip_time: i64,
    /// Commits on the fork that the main line does not have.
    ahead: u32,
    /// Commits on the main line the fork does not have.
    behind: u32,
    /// When the fork was made (falls back to the fork point's commit time).
    created: i64,
    /// HEAD is on this fork.
    is_current: bool,
    /// The lane it was kept from, "" for the person's own fork: `lane_rm`
    /// marks the fork it keeps (`branch.<fork>.zigame-lane`), and only such a
    /// fork, while its tip is still the lane's, is held to the kept-copies
    /// limit (`lanes/keep.zig`).
    lane: []const u8 = "",
    /// The remote a kept lane's fork was uploaded to ("" when it was not).
    uploaded: []const u8 = "",
};

/// The forks in a project. Free with `deinit`.
pub const ForkList = struct {
    arena: *std.heap.ArenaAllocator,
    items: []const Fork,
    /// The main line every fork is measured against.
    main_line: []const u8,

    pub fn deinit(self: ForkList) void {
        destroyArena(self.arena);
    }

    /// The fork with this slug, if there is one.
    pub fn find(self: ForkList, wanted: []const u8) ?Fork {
        for (self.items) |fork_entry| {
            if (std.mem.eql(u8, fork_entry.slug, wanted)) return fork_entry;
        }
        return null;
    }
};

/// What `switchTo` did. Free with `deinit`.
pub const SwitchResult = struct {
    arena: *std.heap.ArenaAllocator,
    branch: []const u8,
    tip: []const u8,
    tip_caption: []const u8,
    deleted: []const []const u8,
    restored: []const []const u8,
    /// The id of the kept-aside set, as on `RollbackResult`.
    aside: ?[]const u8,
    saved_commit: ?[]const u8,
    /// As on `RollbackResult`.
    kept: written_over.Both = .{},

    pub fn deinit(self: SwitchResult) void {
        destroyArena(self.arena);
    }
};

/// What `makeMainLine` did. Free with `deinit`.
pub const MakeMainLineResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// The main-line branch, now at the fork's tip.
    main_line: []const u8,
    tip: []const u8,
    /// The fork that was promoted (its branch is gone: it *is* the main line).
    promoted: []const u8,
    /// Where the old main line went — nothing is ever lost.
    kept_as: []const u8,
    kept_tip: []const u8,

    pub fn deinit(self: MakeMainLineResult) void {
        destroyArena(self.arena);
    }
};

/// What "Keep both" keeps. Nothing happens; this is the state, named.
pub const KeepBothResult = struct {
    arena: *std.heap.ArenaAllocator,
    main_line: []const u8,
    main_tip: []const u8,
    fork_branch: []const u8,
    fork_tip: []const u8,

    pub fn deinit(self: KeepBothResult) void {
        destroyArena(self.arena);
    }
};

/// One file kept aside.
pub const AsideFile = struct {
    /// Project-relative path it came from, and goes back to.
    path: []const u8,
    size: u64,
};

/// A set of files kept aside by one rollback or switch.
pub const AsideSet = struct {
    /// Folder name under `.zigame/aside/` — what `restoreAside` takes.
    id: []const u8,
    /// `rollback` or `switch`.
    reason: []const u8,
    /// The checkpoint or branch tip that was moved to.
    target: []const u8,
    /// HEAD when the files were set aside.
    from: []const u8,
    created: i64,
    files: []const AsideFile,
    /// The part of the second behind `created`: which of two came later.
    created_ns: u32 = 0,

    /// What the set takes on the disk.
    pub fn bytes(self: AsideSet) u64 {
        var sum: u64 = 0;
        for (self.files) |file| sum +|= file.size;
        return sum;
    }
};

/// What `deleteAside` took away.
pub const DeletedAside = struct { files: u32, bytes: u64 };

/// Free with `deinit`.
pub const AsideList = struct {
    arena: *std.heap.ArenaAllocator,
    items: []const AsideSet,

    pub fn deinit(self: AsideList) void {
        destroyArena(self.arena);
    }

    /// The set with this id, if it is there.
    pub fn find(self: AsideList, wanted: []const u8) ?AsideSet {
        for (self.items) |set| {
            if (std.mem.eql(u8, set.id, wanted)) return set;
        }
        return null;
    }

    /// What they all take on the disk.
    pub fn bytes(self: AsideList) u64 {
        var sum: u64 = 0;
        for (self.items) |set| sum +|= set.bytes();
        return sum;
    }
};

/// What `restoreAside` did. Free with `deinit`.
pub const RestoreResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// The new `restore: …` commit; empty when git had nothing to commit
    /// (every file was already there, byte for byte).
    commit: []const u8,
    restored: []const []const u8,
    /// Files that already existed and were overwritten by the restore.
    overwritten: []const []const u8,
    /// Those of them that were in no checkpoint as they were.
    kept: written_over.Both = .{},

    pub fn deinit(self: RestoreResult) void {
        destroyArena(self.arena);
    }
};

/// One file's difference between two revisions.
pub const FileDiff = struct {
    pub const Change = enum { added, removed, modified };
    path: []const u8,
    change: Change,
    /// Bytes at `a` (0 when added).
    size_a: u64,
    /// Bytes at `b` (0 when removed).
    size_b: u64,
};

/// `compare`'s answer. Free with `deinit`.
pub const Comparison = struct {
    arena: *std.heap.ArenaAllocator,
    /// Resolved shas of the two sides.
    a: []const u8,
    b: []const u8,
    a_caption: []const u8,
    b_caption: []const u8,
    files: []const FileDiff,
    /// Entity-level diffs of the scene files among `files`.
    scenes: []const SceneDiff,

    pub fn deinit(self: Comparison) void {
        destroyArena(self.arena);
    }
};

/// What `compare` parses as a scene.
pub const CompareOptions = struct {
    /// Registry the scene files are parsed against; null builds one with the
    /// built-in components.
    registry: ?*const ComponentRegistry = null,
    /// Only files under this prefix get an entity-level diff.
    scene_prefix: []const u8 = "scenes/",
    /// **Only what changed**: no file sizes (both 0), no captions (""), and a
    /// side given as a full sha is taken as given rather than resolved. What a
    /// checkpoint card's "what changed" line needs (`change_summary.zig`), in a
    /// third of the `git` processes: the diff plus two `show`s per changed
    /// scene, where a full compare adds two `rev-parse`s, two `ls-tree`s and
    /// two `log`s — and every one costs ~30 ms on Windows before it does
    /// anything (docs/HISTORY.md).
    summary_only: bool = false,
};

/// A 40-hex (sha-1) or 64-hex (sha-256) object name, spelled in full.
pub fn isFullSha(rev: []const u8) bool {
    if (rev.len != 40 and rev.len != 64) return false;
    for (rev) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

// ─── Arenas ──────────────────────────────────────────────────────────────────
//
// Every result owns a tree of slices of slices. One arena per result is the
// only shape that stays honest under a partial failure, and it makes `deinit`
// a single call the UI cannot get wrong. The arena is heap-allocated (not
// stored by value) so a result can be moved freely afterwards.

fn newArena(allocator: std.mem.Allocator) Error!*std.heap.ArenaAllocator {
    const arena = allocator.create(std.heap.ArenaAllocator) catch return error.OutOfMemory;
    arena.* = .init(allocator);
    return arena;
}

fn destroyArena(arena: *std.heap.ArenaAllocator) void {
    const child = arena.child_allocator;
    arena.deinit();
    child.destroy(arena);
}

// ─── Where the repository is ─────────────────────────────────────────────────

/// Where one project's repository is: what `History.open` finds with a
/// `rev-parse`. Plain strings — no handle, nothing pinned — so a caller that
/// opens a history per call can keep this between calls and not ask git again
/// (`ops.Session` does; docs/HISTORY.md). Free with
/// `deinit`.
pub const Location = struct {
    /// Absolute, canonical project root. Sentinel-terminated because that is
    /// what `realPathFileAlloc` allocates on Zig master — freeing it as a plain
    /// slice is an allocation-size mismatch the safe allocator panics on.
    root: [:0]u8,
    /// Absolute path of the repository's git dir (`.git`, or a linked
    /// worktree's own folder under the main one).
    git_dir: []u8,

    /// Find the repository of the project in `dir`.
    ///
    /// Refuses anything that is not the root of a git repository holding a
    /// `project.json`. That one rule is what makes every other function in this
    /// file safe to call: a folder inside the engine's own checkout, or a
    /// project nested in a bigger repository, is rejected here rather than
    /// silently rewriting the wrong tree. One `git` process answers both
    /// questions (`rev-parse --show-toplevel --absolute-git-dir`).
    ///
    /// **`error.NotARepository` is a project without a history**, and nothing
    /// worse: there is no `.git` in it, and one can be begun
    /// (`ops/history_ops.zig`'s `opStartHistory`). A `.git` that git cannot
    /// read is `error.GitFailed`, with git's own words in the log: somebody's
    /// history may be in it, so nothing may begin over it.
    pub fn find(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) Error!Location {
        const root = std.Io.Dir.cwd().realPathFileAlloc(io, dir, allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotAProject,
        };
        errdefer allocator.free(root);
        try requireManifest(allocator, io, root);

        var runner: git.Runner = .{ .io = io, .root = root };
        const question = [_][]const u8{ "rev-parse", "--show-toplevel", "--absolute-git-dir" };
        const answer = try runner.run(allocator, &question);
        defer answer.deinit(allocator);
        if (!answer.ok) {
            if (try holdsGit(allocator, io, root)) {
                git.logFailure(&question, answer);
                return error.GitFailed;
            }
            log.info("{s} has no history: it is not a git repository", .{root});
            return error.NotARepository;
        }
        var lines = std.mem.splitScalar(u8, answer.trimmedOut(), '\n');
        const toplevel = git.trim(lines.next() orelse "");
        const git_dir = git.trim(lines.next() orelse "");
        if (toplevel.len == 0 or git_dir.len == 0) {
            log.err("{s}: git did not name the repository's root and git dir", .{root});
            return error.GitFailed;
        }
        if (!pathsEqual(toplevel, root)) {
            log.err("{s} is inside the repository at {s}, not the root of one; history refuses to touch it", .{ root, toplevel });
            return error.GitFailed;
        }
        return .{ .root = root, .git_dir = allocator.dupe(u8, git_dir) catch return error.OutOfMemory };
    }

    /// Still the repository `find` found, as far as the file system can say
    /// without running git: the manifest is there and the git dir still has a
    /// HEAD. A deleted `.git` or a moved project fails this, and the caller
    /// finds again — which is where the refusal is named.
    pub fn stillThere(self: Location, allocator: std.mem.Allocator, io: std.Io) bool {
        return fileExists(allocator, io, self.root, "project.json") and fileExists(allocator, io, self.git_dir, "HEAD");
    }

    pub fn deinit(self: *Location, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        allocator.free(self.git_dir);
        self.* = undefined;
    }
};

/// `project.json` in `root`, or `error.NotAProject` — the half of the rule that
/// keeps history off anything that is not a zigame project.
fn requireManifest(allocator: std.mem.Allocator, io: std.Io, root: []const u8) Error!void {
    if (fileExists(allocator, io, root, "project.json")) return;
    log.err("{s} is not a zigame project (no project.json); history refuses to touch it", .{root});
    return error.NotAProject;
}

/// Whether anything is at `<root>/.git`: a repository's folder, a linked
/// worktree's file, a link that leads nowhere. Only a place that is surely
/// empty answers false, so one that cannot be looked at counts too.
fn holdsGit(allocator: std.mem.Allocator, io: std.Io, root: []const u8) Error!bool {
    const path = std.fs.path.join(allocator, &.{ root, ".git" }) catch return error.OutOfMemory;
    defer allocator.free(path);
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| return err != error.FileNotFound;
    return true;
}

fn fileExists(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ dir, name }) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

// ─── The history of one project ──────────────────────────────────────────────

/// Git plumbing over one project directory. Opening one is a `git` process
/// (`Location.find`), or none from a `Location` a caller kept (`openAt`).
pub const History = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Absolute, canonical project root. Sentinel-terminated because that is
    /// what `realPathFileAlloc` allocates on Zig master — freeing it as a plain
    /// slice is an allocation-size mismatch the safe allocator panics on.
    root: [:0]u8,
    /// Absolute path of the repository's `.git` directory.
    git_dir: []u8,
    runner: git.Runner,
    /// The sets that this operation makes, until git is through (`cut_off.zig`).
    unfinished: cut_off.Unfinished = .{},

    /// Open the history of the project in `dir` (`Location.find`'s refusals).
    pub fn open(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) Error!History {
        var location = try Location.find(allocator, io, dir);
        defer location.deinit(allocator);
        return openAt(allocator, io, location);
    }

    /// Open the history at a `Location` found earlier, without running git.
    /// The manifest is checked again (a file access); whether the location is
    /// still the repository is the caller's `Location.stillThere`. The strings
    /// are copied: the history owns its own and `location` stays the caller's.
    pub fn openAt(allocator: std.mem.Allocator, io: std.Io, location: Location) Error!History {
        try requireManifest(allocator, io, location.root);
        const root = allocator.dupeSentinel(u8, location.root, 0) catch return error.OutOfMemory;
        errdefer allocator.free(root);
        const git_dir = allocator.dupe(u8, location.git_dir) catch return error.OutOfMemory;
        return .{ .allocator = allocator, .io = io, .root = root, .git_dir = git_dir, .runner = .{ .io = io, .root = root } };
    }

    /// `open` with the engine's shared blocking `Io` — what a CLI or an ops
    /// call wants; the editor passes its own `Io` to `open`.
    pub fn openHere(allocator: std.mem.Allocator, dir: []const u8) Error!History {
        return open(allocator, blocking_io.io(), dir);
    }

    pub fn deinit(self: *History) void {
        // Not `end`: what nobody settled is unfinished.
        if (self.unfinished.lock) |file| file.close(self.io);
        self.allocator.free(self.root);
        self.allocator.free(self.git_dir);
        self.* = undefined;
    }

    /// Refuse a directory that is not a zigame project repository, without
    /// keeping anything open. The guard an `ops`/CLI entry point calls first.
    pub fn assertProjectRepo(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) Error!void {
        var opened = try open(allocator, io, dir);
        opened.deinit();
    }

    /// Files git writes while an operation is half-finished. Any of them means
    /// the repository is mid-something and history keeps its hands off.
    const in_progress_markers = [_][]const u8{
        "MERGE_HEAD",   "REVERT_HEAD",  "CHERRY_PICK_HEAD",
        "rebase-merge", "rebase-apply", "BISECT_LOG",
    };

    /// Every public operation starts here: on a branch, nothing in progress.
    ///
    /// Read from the git dir, not asked of git: HEAD's own file says which
    /// branch it is on and the markers are files, so a healthy repository costs
    /// no process at all (docs/HISTORY.md). It is
    /// read fresh on every call — there is nothing to go stale.
    pub fn checkHealth(self: *History) Error!void {
        const branch = try self.branchName(self.allocator);
        self.allocator.free(branch);
        for (in_progress_markers) |marker| {
            if (self.gitPathExists(marker)) {
                log.err("a git operation is in progress ({s}); finish or abort it first", .{marker});
                return error.OperationInProgress;
            }
        }
    }

    fn gitPathExists(self: *History, name: []const u8) bool {
        const path = std.fs.path.join(self.allocator, &.{ self.git_dir, name }) catch return false;
        defer self.allocator.free(path);
        std.Io.Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    // ─── Small git questions ─────────────────────────────────────────────

    /// The branch HEAD is on, or `error.DetachedHead`. Caller frees.
    ///
    /// HEAD's file answers it (`ref: refs/heads/<name>`) with no process; only
    /// a HEAD that does not say that — a sha (detached, or an old symlinked
    /// HEAD), a reftable placeholder, a file we cannot read — is asked of git
    /// with `symbolic-ref`, whose "no" is the detached case.
    pub fn branchName(self: *History, allocator: std.mem.Allocator) Error![]u8 {
        return (try self.currentBranch(allocator)) orelse {
            log.err("HEAD is not on a branch (detached); history does nothing until it is", .{});
            return error.DetachedHead;
        };
    }

    /// `branchName` without the refusal: null when HEAD is detached. Caller frees.
    fn currentBranch(self: *History, allocator: std.mem.Allocator) Error!?[]u8 {
        var buffer: [head_file_max]u8 = undefined;
        if (self.headFileBranch(&buffer)) |name| return allocator.dupe(u8, name) catch error.OutOfMemory;
        return self.runner.probe(allocator, &.{ "symbolic-ref", "--quiet", "--short", "HEAD" });
    }

    /// Longest HEAD file read directly. A symbolic ref is `ref: ` and a ref
    /// name; anything that fills this is not one, and git is asked instead.
    const head_file_max = 512;

    /// The branch named by `<git dir>/HEAD`, or null when the file does not
    /// plainly name one (`branchName` then asks git). Borrowed from `buffer`.
    fn headFileBranch(self: *History, buffer: *[head_file_max]u8) ?[]const u8 {
        const path = std.fs.path.join(self.allocator, &.{ self.git_dir, "HEAD" }) catch return null;
        defer self.allocator.free(path);
        const text = std.Io.Dir.cwd().readFile(self.io, path, buffer) catch return null;
        if (text.len == buffer.len) return null;
        return branchFromHeadFile(text);
    }

    /// **Whether nothing was committed on this branch yet**: what `git init`
    /// leaves behind. A branch whose file is there and does not lead to a
    /// commit, or that has a log of commits and no file, is a damaged one.
    pub fn isUnborn(self: *History, allocator: std.mem.Allocator) Error!bool {
        const branch = (try self.currentBranch(allocator)) orelse return false;
        defer allocator.free(branch);
        inline for (.{ "refs/heads/{s}", "logs/refs/heads/{s}" }) |place| {
            const path = std.fmt.allocPrint(allocator, place, .{branch}) catch return error.OutOfMemory;
            defer allocator.free(path);
            if (self.gitPathExists(path)) return false;
        }
        return !try self.runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" });
    }

    /// Full sha of HEAD, or null in a repository with no commits. Caller frees.
    pub fn headSha(self: *History, allocator: std.mem.Allocator) Error!?[]u8 {
        return self.runner.probe(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" });
    }

    /// Full sha of any revision the user names (a short id, a tag, a branch).
    /// `error.NotFound` when git does not know it. Caller frees.
    pub fn resolveCommit(self: *History, allocator: std.mem.Allocator, rev: []const u8) Error![]u8 {
        const spec = std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{rev}) catch return error.OutOfMemory;
        defer allocator.free(spec);
        return (try self.runner.probe(allocator, &.{ "rev-parse", "--verify", "--quiet", spec })) orelse {
            log.err("no checkpoint {s}", .{rev});
            return error.NotFound;
        };
    }

    /// A revision's commit subject. Caller frees.
    fn subjectOf(self: *History, allocator: std.mem.Allocator, rev: []const u8) Error![]u8 {
        return self.runner.output(allocator, &.{ "log", "-1", "--format=%s", rev });
    }

    /// A revision's commit time (seconds since the epoch).
    fn timeOf(self: *History, allocator: std.mem.Allocator, rev: []const u8) Error!i64 {
        const text = try self.runner.output(allocator, &.{ "log", "-1", "--format=%ct", rev });
        defer allocator.free(text);
        return std.fmt.parseInt(i64, text, 10) catch 0;
    }

    /// Seconds since the epoch. `std.time.timestamp` is gone on Zig master;
    /// the wall clock comes from the `Io` (the same source `ops` uses for
    /// screenshot names).
    fn nowSeconds(self: *History) i64 {
        const millis = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        return @divFloor(millis, 1000);
    }

    /// `set` as one that is made now.
    pub fn madeNow(self: *History, set: AsideSet) AsideSet {
        const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        var made = set;
        made.created = @intCast(@divFloor(now, std.time.ns_per_s));
        made.created_ns = @intCast(@mod(now, std.time.ns_per_s));
        return made;
    }

    fn refExists(self: *History, ref: []const u8) Error!bool {
        return self.runner.succeeds(self.allocator, &.{ "show-ref", "--verify", "--quiet", ref });
    }

    /// Whether the tree has no uncommitted change to a tracked file.
    fn isClean(self: *History, allocator: std.mem.Allocator) Error!bool {
        const status = try self.runner.output(allocator, &.{ "status", "--porcelain", "--untracked-files=no" });
        defer allocator.free(status);
        return status.len == 0;
    }

    /// The check that follows every write: what we did is all that happened.
    fn assertClean(self: *History, allocator: std.mem.Allocator) Error!void {
        if (try self.isClean(allocator)) return;
        const status = try self.runner.output(allocator, &.{ "status", "--porcelain", "--untracked-files=no" });
        defer allocator.free(status);
        log.err("the working tree is not clean after the operation: {s}", .{status});
        return error.TreeNotClean;
    }

    // ─── 1. Listing ──────────────────────────────────────────────────────

    /// Every checkpoint, newest first, with what it touched and where the
    /// working tree sits in the line.
    ///
    /// One `git log` reads all of it: the sha, the time, the subject, the refs
    /// pointing at each commit and the message body (for a rollback's trailers),
    /// followed by that commit's `--name-status`. A commit whose subject has no
    /// engine prefix is `other`, never a parse failure.
    pub fn list(self: *History, allocator: std.mem.Allocator, options: ListOptions) Error!Log {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();

        const branch = try self.branchName(scratch);
        const main_line: []const u8 = if (options.main_line) try self.mainLineBranch(scratch) else "";

        // **The log is the only process a list needs.** HEAD is its first
        // record — a walk from one tip always shows the tip first — so there is
        // no `rev-parse HEAD` in front of it any more; only a log that fails
        // asks whether that is because nothing has been committed yet.
        var limit_buffer: [24]u8 = undefined;
        const limit = std.fmt.bufPrint(&limit_buffer, "-n{d}", .{options.limit}) catch "-n200";
        const log_args = [_][]const u8{ "log", "--root", "--name-status", "--no-color", limit, log_format, "HEAD" };
        const result = try self.runner.run(scratch, &log_args);
        if (!result.ok) {
            if (try self.isUnborn(scratch)) {
                // A repository whose first commit has not happened yet.
                return .{
                    .arena = arena,
                    .checkpoints = &.{},
                    .head = "",
                    .effective_head = "",
                    .branch = branch,
                    .main_line = main_line,
                };
            }
            git.logFailure(&log_args, result);
            return error.GitFailed;
        }

        var list_builder: std.ArrayList(Checkpoint) = .empty;
        errdefer list_builder.deinit(scratch);
        var records = std.mem.splitScalar(u8, result.stdout, record_separator);
        _ = records.next(); // Everything before the first record marker.
        while (records.next()) |record| {
            if (record.len == 0) continue;
            var checkpoint = try parseRecord(scratch, record);
            checkpoint.is_head = list_builder.items.len == 0;
            try list_builder.append(scratch, checkpoint);
        }
        const checkpoints = try list_builder.toOwnedSlice(scratch);
        const head: []const u8 = if (checkpoints.len > 0) checkpoints[0].id else "";

        // Where the working tree really is. HEAD being a rollback means the
        // tree holds an older checkpoint's content, and everything between the
        // two is "undone": still in history, greyed in the strip.
        var effective_head: []const u8 = head;
        var rollback_run: usize = 0;
        while (rollback_run < checkpoints.len and checkpoints[rollback_run].kind == .rollback) : (rollback_run += 1) {
            if (rollback_run == 0) {
                if (checkpoints[0].rollback_of) |target| effective_head = target;
            }
        }
        var effective_index: usize = checkpoints.len;
        for (checkpoints, 0..) |checkpoint, index| {
            if (std.mem.eql(u8, checkpoint.id, effective_head)) {
                effective_index = index;
                break;
            }
        }
        for (checkpoints, 0..) |*checkpoint, index| {
            checkpoint.newer_than_current = index >= rollback_run and index < effective_index;
        }

        return .{
            .arena = arena,
            .checkpoints = checkpoints,
            .head = head,
            .effective_head = effective_head,
            .branch = branch,
            .main_line = main_line,
        };
    }

    /// The repository's main-line branch, in the order that answers right for
    /// every repository we can meet: an explicit `zigame.mainline` setting, the
    /// branch we are on when it is not a fork, then `main`, `master`, and
    /// whatever `init.defaultBranch` says. Caller frees.
    pub fn mainLineBranch(self: *History, allocator: std.mem.Allocator) Error![]u8 {
        // `configValue`, not `output`: a project that never set this exits 1
        // with nothing on stderr, and unset is an answer (git.zig).
        if (try self.runner.configValue(allocator, "zigame.mainline")) |configured| {
            if (try self.branchExists(configured)) return configured;
            allocator.free(configured);
        }
        if (try self.currentBranch(allocator)) |current| {
            if (!std.mem.startsWith(u8, current, fork_ref_prefix)) return current;
            allocator.free(current);
        }
        for ([_][]const u8{ "main", "master" }) |candidate| {
            if (try self.branchExists(candidate)) return allocator.dupe(u8, candidate) catch error.OutOfMemory;
        }
        if (try self.runner.configValue(allocator, "init.defaultBranch")) |fallback| {
            if (try self.branchExists(fallback)) return fallback;
            allocator.free(fallback);
        }
        log.err("no main-line branch found (looked for main, master and init.defaultBranch)", .{});
        return error.NotFound;
    }

    fn branchExists(self: *History, name: []const u8) Error!bool {
        const ref = std.fmt.allocPrint(self.allocator, "refs/heads/{s}", .{name}) catch return error.OutOfMemory;
        defer self.allocator.free(ref);
        return self.refExists(ref);
    }

    // ─── 2. Rollback ─────────────────────────────────────────────────────

    /// What a rollback to `id` would do. Reads only: nothing on disk moves.
    pub fn planRollback(self: *History, allocator: std.mem.Allocator, id: []const u8) Error!Plan {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        const target = try self.resolveCommit(scratch, id);
        const current = (try self.headSha(scratch)) orelse return error.NotFound;
        var plan = try self.buildPlan(arena, target, current);
        const unseen = try self.unseenBy(scratch, plan.modified, plan.restored, plan.deleted);
        plan.written_over = try std.mem.concat(scratch, []const u8, &.{ plan.written_over, unseen });
        plan.written_over_bytes +|= self.bytesOf(scratch, unseen);
        return plan;
    }

    /// The plan between two resolved commits, taking ownership of `arena`.
    fn buildPlan(self: *History, arena: *std.heap.ArenaAllocator, target: []const u8, current: []const u8) Error!Plan {
        const scratch = arena.allocator();
        const parts = try self.planParts(scratch, current, target);
        const saved_first = if (parts.dirty.len > 0) try written_over.notIgnored(scratch, &self.runner, parts.written_over.files) else &.{};
        const target_subject = try self.subjectOf(scratch, target);
        const current_subject = try self.subjectOf(scratch, current);
        return .{
            .arena = arena,
            .target = target,
            .target_caption = captionOf(target_subject),
            .target_kind = classify(target_subject, &.{}, &.{}),
            .target_time = try self.timeOf(scratch, target),
            .current = current,
            .current_caption = captionOf(current_subject),
            .modified = parts.modified,
            .deleted = parts.deleted,
            .restored = parts.restored,
            .dirty = parts.dirty,
            .untracked = parts.untracked,
            .dirty_bytes = self.bytesOf(scratch, parts.dirty),
            .written_over = parts.written_over.files,
            .written_over_bytes = parts.written_over.bytes,
            .saved_first = saved_first,
            .saved_first_bytes = self.bytesOf(scratch, saved_first),
        };
    }

    fn bytesOf(self: *History, scratch: std.mem.Allocator, paths: []const []const u8) u64 {
        var bytes: u64 = 0;
        for (paths) |path| {
            const absolute = self.projectPath(scratch, path) catch continue;
            const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind == .file) bytes +|= stat.size;
        }
        return bytes;
    }

    /// The five path lists, without the captions. Shared by `planRollback`,
    /// `rollback`, `planSwitch` and `switchTo` so a card and the operation it
    /// confirms can never disagree about what is about to happen.
    const PlanParts = struct {
        modified: []const []const u8,
        deleted: []const []const u8,
        restored: []const []const u8,
        dirty: []const []const u8,
        untracked: []const []const u8,
        /// A `.env` that `to` holds and `from` does not, while the project has
        /// one of its own there: none of the lists above names it.
        only_here: []const []const u8,
        /// A `.env` on the disk that somebody took out of the next checkpoint
        /// since the last one (`git rm --cached`), or put in by hand where `to`
        /// holds another: `dirty.discard` would write the history's over it.
        let_go: []const []const u8,
        /// What is on the disk alone where `restored` goes (`written_over.zig`).
        written_over: written_over.InTheWay,
    };

    fn planParts(self: *History, allocator: std.mem.Allocator, from: []const u8, to: []const u8) Error!PlanParts {
        var modified: std.ArrayList([]const u8) = .empty;
        var deleted: std.ArrayList([]const u8) = .empty;
        var restored: std.ArrayList([]const u8) = .empty;
        var dirty: std.ArrayList([]const u8) = .empty;
        var untracked: std.ArrayList([]const u8) = .empty;
        var let_go: std.ArrayList([]const u8) = .empty;

        // `--no-renames`: a rename is a delete and an add here. Detected as one,
        // it parsed as "modified" under its NEW name and the old name was never
        // deleted — a rollback over a rename kept both files. `-z`: the names as
        // they are, where git would put one with a quote in it in quotes.
        const diff = try self.runner.list(allocator, &.{ "diff", "--name-status", "--no-renames", "-z", from, to });
        defer allocator.free(diff);
        var words = std.mem.tokenizeScalar(u8, diff, 0);
        while (words.next()) |code| {
            const path = try allocator.dupe(u8, words.next() orelse break);
            // The diff runs from where we are to where we are going, so `D`
            // reads "gone at the target": these are the files a rollback
            // deletes, and the only reason the confirmation card exists.
            switch (code[0]) {
                'D' => try deleted.append(allocator, path),
                'A' => try restored.append(allocator, path),
                else => try modified.append(allocator, path),
            }
        }

        const only_here = try left_out.onlyHere(allocator, self.runner.io, self.runner.root, restored.items);
        const status = try self.runner.list(allocator, &.{ "status", "--porcelain", "-z" });
        defer allocator.free(status);
        var records = std.mem.splitScalar(u8, status, 0);
        while (records.next()) |record| {
            if (record.len < 4) continue;
            const path = try allocator.dupe(u8, record[3..]);
            if (std.mem.startsWith(u8, record, "??")) {
                try untracked.append(allocator, path);
            } else {
                try dirty.append(allocator, path);
                const is_new = record[0] == 'A' or record[0] == 'R';
                const at_risk = record[0] == 'D' or (is_new and left_out.isOneOf(restored.items, path));
                if (at_risk and left_out.envIn(path) != null and self.isOnDisk(allocator, path)) try let_go.append(allocator, path);
                if (std.mem.indexOfScalar(u8, record[0..2], 'R') != null or std.mem.indexOfScalar(u8, record[0..2], 'C') != null) {
                    // The name before it comes next. Under that it is let go of as well, and there may be a new one.
                    const old = try allocator.dupe(u8, records.next() orelse break);
                    if (left_out.envIn(old) != null and self.isOnDisk(allocator, old)) try let_go.append(allocator, old);
                }
            }
        }

        const others = try left_out.others(allocator, only_here, restored.items);
        const in_the_way = try written_over.inTheWay(allocator, &self.runner, others, &.{to});
        // They are new too, and not among those that stay as they are. Git says
        // `notes/` for a folder with nothing but new files in it.
        var staying: std.ArrayList([]const u8) = .empty;
        for (untracked.items) |path| {
            const is_folder = std.mem.endsWith(u8, path, "/");
            for (in_the_way.files) |file| {
                if (if (is_folder) std.mem.startsWith(u8, file, path) else std.mem.eql(u8, path, file)) break;
            } else try staying.append(allocator, path);
        }
        return .{
            .modified = try modified.toOwnedSlice(allocator),
            .deleted = try deleted.toOwnedSlice(allocator),
            .restored = others,
            .written_over = in_the_way,
            .dirty = try dirty.toOwnedSlice(allocator),
            .untracked = try staying.toOwnedSlice(allocator),
            .only_here = only_here,
            .let_go = try let_go.toOwnedSlice(allocator),
        };
    }

    fn isOnDisk(self: *History, allocator: std.mem.Allocator, path: []const u8) bool {
        const absolute = std.fs.path.join(allocator, &.{ self.runner.root, path }) catch return true;
        // A folder too: git deletes one with all that is in it to write a file there.
        _ = std.Io.Dir.cwd().statFile(self.runner.io, absolute, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    /// Roll the project back to checkpoint `id`.
    ///
    /// A rollback is a NEW commit that restores the old tree, never a rewrite:
    /// the checkpoints in between stay in history (greyed in the strip) and
    /// `returnToLatest` undoes it. The commit carries `Rollback-Of:` and
    /// `Was-Head:` trailers so that return trip can be found later.
    ///
    /// Refuses with `error.DeletedChoiceRequired` / `error.DirtyChoiceRequired`
    /// when the plan touches files the caller has not decided about — the
    /// confirmation card is the only thing allowed to choose ("Confirm before anything is deleted"). Call `planRollback` first: this
    /// recomputes the same plan, so a tree that changed under the card is
    /// refused again rather than acted on.
    pub fn rollback(self: *History, allocator: std.mem.Allocator, id: []const u8, choices: Choices) Error!RollbackResult {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();

        const target = try self.resolveCommit(scratch, id);
        const was_head = (try self.headSha(scratch)) orelse return error.NotFound;
        var parts = try self.planParts(scratch, was_head, target);
        try requireChoices(parts, choices);

        // "Save first": the uncommitted work becomes a checkpoint of its own
        // before anything is overwritten, so it is in history like everything
        // else. It changes what the rollback then has to do, so the plan is
        // recomputed and the choices re-checked against it.
        var saved_commit: ?[]const u8 = null;
        var current: []const u8 = was_head;
        if (parts.dirty.len > 0 and choices.dirty == .save_first) {
            const subject = std.fmt.allocPrint(scratch, "{s}saved before rolling back to {s}", .{ prefix.direct_edit, shortOf(target) }) catch return error.OutOfMemory;
            try self.stageAll(scratch);
            saved_commit = try self.commitIndex(scratch, subject, null);
            if (saved_commit) |sha| {
                current = sha;
                parts = try self.planParts(scratch, current, target);
                try requireChoices(parts, choices);
            }
        }

        // "Discard" also empties the index: a file staged but never committed
        // would otherwise ride along into the rollback commit. Unstaged, it is
        // untracked, and stays unless the target has one there.
        const discards = parts.dirty.len > 0 and choices.dirty == .discard;
        if (discards and !try self.runner.succeeds(scratch, &.{ "reset", "-q" })) return error.GitFailed;
        defer self.unfinished.end(self, scratch);
        var kept: written_over.Both = .{};
        var aside: ?written_over.Kept = null;
        // From where git may have written to where there is a commit.
        var writes = false;
        var done = false;
        errdefer if (!done) {
            if (writes) self.takeBack(scratch, current, parts) catch |err| log.err("the rollback stopped halfway ({s}): the last checkpoint has every file as it was", .{@errorName(err)});
            kept.putBack(self, scratch);
            if (aside) |set| written_over.putBackSet(self, scratch, set);
        };
        // The changes in them, if there are any, go along.
        if (choices.deleted == .keep_aside) aside = try written_over.keep(self, scratch, parts.deleted, "rollback", target, current);
        // It goes back once the project is where it was: `Was-Head` says that too.
        const unseen = try self.unseenBy(scratch, parts.modified, parts.restored, parts.deleted);
        kept = try self.keepOwn(scratch, parts.restored, unseen, if (discards) .all else .none, target, was_head);
        writes = true;
        // Git stops at a folder in the place of a file that goes, an empty one too.
        for (parts.deleted) |path| try written_over.removeEmpty(scratch, self.io, try self.projectPath(scratch, path));
        if (parts.deleted.len > 0) try self.removePaths(scratch, parts.deleted);

        // Everything the target had, exactly as it had it. `checkout <rev> -- .`
        // writes the index too, so the commit below needs no `add`, and an
        // untracked file the user made stays untracked, where the target has none.
        // A `.env` git would write over: it is left out by name.
        if (!try self.runner.succeeds(scratch, try left_out.allBut(scratch, &.{ "checkout", target }, parts.only_here))) return error.GitFailed;
        for (parts.only_here) |file| log.info("{s} stays as it is on the disk: no checkpoint at hand holds it", .{file});

        const target_subject = try self.subjectOf(scratch, target);
        const caption = captionOf(target_subject);
        const subject = std.fmt.allocPrint(scratch, "{s}to {s} - {s}", .{ prefix.rollback, shortOf(target), caption }) catch return error.OutOfMemory;
        const body = std.fmt.allocPrint(scratch, "{s} {s}\n{s} {s}", .{ trailer.rollback_of, target, trailer.was_head, was_head }) catch return error.OutOfMemory;
        const commit = (try self.commitIndex(scratch, subject, body)) orelse "";
        done = true;
        try self.assertClean(scratch);
        kept.settle(self, scratch);

        const files_changed = if (commit.len > 0) try self.filesInHead(scratch) else 0;
        log.info("rollback to {s} ({s}): {d} files, {d} deleted, {d} restored{s}", .{
            shortOf(target),
            caption,
            files_changed,
            parts.deleted.len,
            parts.restored.len,
            if (aside != null) " (kept aside)" else "",
        });
        return .{
            .arena = arena,
            .commit = commit,
            .target = target,
            .target_caption = caption,
            .files_changed = files_changed,
            .deleted = parts.deleted,
            .restored = parts.restored,
            .aside = if (aside) |set| set.id else null,
            .saved_commit = saved_commit,
            .kept = kept,
        };
    }

    /// The files of the checkpoint `at` again, after a rollback that git gave up once it
    /// had written: a hook refuses the commit, say.
    fn takeBack(self: *History, scratch: std.mem.Allocator, at: []const u8, parts: PlanParts) Error!void {
        if (!try self.runner.succeeds(scratch, try left_out.allBut(scratch, &.{ "checkout", at }, parts.only_here))) return error.GitFailed;
        // What only the older one has, where git got as far as to take it in.
        var start: usize = 0;
        const batch_size = 48;
        while (start < parts.restored.len) : (start += batch_size) {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(scratch, &.{ "rm", "-q", "-f", "--ignore-unmatch", "--" });
            for (parts.restored[start..@min(start + batch_size, parts.restored.len)]) |path| try argv.append(scratch, try std.mem.concat(scratch, u8, &.{ ":(top,literal)", path }));
            if (!try self.runner.succeeds(scratch, argv.items)) return error.GitFailed;
        }
    }

    /// Changes that git does not look at, where a rollback writes.
    fn unseenBy(self: *History, scratch: std.mem.Allocator, modified: []const []const u8, restored: []const []const u8, deleted: []const []const u8) Error![]const []const u8 {
        return written_over.unseen(scratch, &self.runner, "", .checkout, try std.mem.concat(scratch, []const u8, &.{ modified, restored, deleted }));
    }

    const Discards = enum { none, all, of_written };

    /// Move aside what this writes over and nobody else has: what stands where one of
    /// `written` goes, which comes back by itself at the checkpoint `from`, and the files
    /// changed since HEAD whose changes are thrown away (once the index is empty). `unseen`
    /// are changes that git does not know of (`written_over.unseen`).
    fn keepOwn(self: *History, scratch: std.mem.Allocator, written: []const []const u8, unseen: []const []const u8, discards: Discards, target: []const u8, from: []const u8) Error!written_over.Both {
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.appendSlice(scratch, written);
        var changed: std.ArrayList([]const u8) = .empty;
        if (discards != .none) {
            const names = try self.runner.list(scratch, &.{ "diff", "--name-only", "--no-renames", "-z", "HEAD" });
            var each = std.mem.tokenizeScalar(u8, names, 0);
            while (each.next()) |name| {
                if (discards == .of_written) {
                    for (written) |path| {
                        if (std.mem.eql(u8, path, name)) break;
                    } else continue;
                }
                try paths.append(scratch, name);
                if (self.isFile(scratch, name)) try changed.append(scratch, name);
            }
        }
        var kept: written_over.Both = .{};
        errdefer kept.putBack(self, scratch);
        const in_the_way = try written_over.inTheWay(scratch, &self.runner, paths.items, &.{ target, "HEAD" });
        kept.over = try written_over.keep(self, scratch, try std.mem.concat(scratch, []const u8, &.{ in_the_way.files, unseen }), written_over.reason_over, target, from);
        kept.discarded = try written_over.keep(self, scratch, changed.items, written_over.reason_discarded, target, from);
        return kept;
    }

    fn isFile(self: *History, scratch: std.mem.Allocator, path: []const u8) bool {
        const absolute = self.projectPath(scratch, path) catch return false;
        const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{ .follow_symlinks = false }) catch return false;
        return stat.kind == .file or stat.kind == .sym_link;
    }

    /// Undo the rollbacks: go back to the checkpoint that was HEAD before the
    /// **first** of the current run of rollback commits, read from its
    /// `Was-Head:` trailer. `error.AlreadyAtLatest` when HEAD is not a rollback.
    pub fn returnToLatest(self: *History, allocator: std.mem.Allocator, choices: Choices) Error!RollbackResult {
        try self.checkHealth();
        const history_log = try self.list(allocator, .{ .main_line = false });
        defer history_log.deinit();
        if (history_log.checkpoints.len == 0 or history_log.checkpoints[0].kind != .rollback) {
            log.err("return to latest: HEAD is not a rollback; there is nothing newer to return to", .{});
            return error.AlreadyAtLatest;
        }
        var index: usize = 0;
        var latest: ?[]const u8 = null;
        while (index < history_log.checkpoints.len and history_log.checkpoints[index].kind == .rollback) : (index += 1) {
            // The oldest rollback in the run knows where the line really was.
            if (history_log.checkpoints[index].was_head) |sha| latest = sha;
        }
        const target = latest orelse {
            log.err("return to latest: the rollback commit has no {s} trailer", .{trailer.was_head});
            return error.NotFound;
        };
        const owned = allocator.dupe(u8, target) catch return error.OutOfMemory;
        defer allocator.free(owned);
        return self.rollback(allocator, owned, choices);
    }

    /// Refuse an operation the caller has not confirmed. The plan is logged so
    /// a CLI user sees exactly what the card would have shown.
    fn requireChoices(parts: PlanParts, choices: Choices) Error!void {
        if (parts.deleted.len > 0 and choices.deleted == null) {
            log.err("{d} file(s) would be deleted ({s}{s}); choose delete or keep-aside first", .{
                parts.deleted.len,
                parts.deleted[0],
                if (parts.deleted.len > 1) ", ..." else "",
            });
            return error.DeletedChoiceRequired;
        }
        if (parts.let_go.len > 0 and choices.dirty == .discard) {
            log.err("{s} is on the disk and in no checkpoint as it is now, and discarding the uncommitted changes would write the last checkpoint's over it: save them first, which leaves it alone, or move it out of the project", .{parts.let_go[0]});
            return error.EnvInTheWay;
        }
        if (parts.dirty.len > 0 and choices.dirty == null) {
            log.err("{d} uncommitted change(s) would be lost ({s}{s}); choose save-first or discard", .{
                parts.dirty.len,
                parts.dirty[0],
                if (parts.dirty.len > 1) ", ..." else "",
            });
            return error.DirtyChoiceRequired;
        }
    }

    // ─── Writing: the four things an operation does to the tree ──────────

    /// Stage every change there is, but for what no checkpoint holds.
    fn stageAll(self: *History, scratch: std.mem.Allocator) Error!void {
        left_out.ensure(scratch, self.runner.io, self.runner.root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The work is saved all the same.
            error.GitFailed, error.IoFailed => log.warn(left_out.not_told, .{@errorName(err)}),
        };
        if (!try self.runner.succeeds(scratch, &.{ "add", "-A" })) return error.GitFailed;
    }

    /// Commit whatever is staged. Null when git had nothing to commit — the
    /// same "empty sha" the ops layer's checkpoint reports. Caller frees.
    fn commitIndex(self: *History, allocator: std.mem.Allocator, subject: []const u8, body: ?[]const u8) Error!?[]u8 {
        const result = if (body) |text|
            try self.runner.run(allocator, &.{ "commit", "-q", "-m", subject, "-m", text })
        else
            try self.runner.run(allocator, &.{ "commit", "-q", "-m", subject });
        defer result.deinit(allocator);
        if (!result.ok) {
            if (std.mem.indexOf(u8, result.stdout, "nothing to commit") != null or
                std.mem.indexOf(u8, result.stderr, "nothing to commit") != null)
            {
                return null;
            }
            log.err("git commit: {s}", .{result.trimmedErr()});
            return error.GitFailed;
        }
        return (try self.headSha(allocator)) orelse error.GitFailed;
    }

    /// How many files the commit at HEAD touches.
    fn filesInHead(self: *History, allocator: std.mem.Allocator) Error!u32 {
        const names = try self.runner.output(allocator, &.{ "diff-tree", "--no-commit-id", "--name-only", "-r", "--root", "HEAD" });
        defer allocator.free(names);
        var count: u32 = 0;
        var lines = std.mem.splitScalar(u8, names, '\n');
        while (lines.next()) |line| {
            if (git.trim(line).len > 0) count += 1;
        }
        return count;
    }

    /// `git rm` the paths, in batches so a big rollback cannot overflow the
    /// command line on any platform.
    fn removePaths(self: *History, allocator: std.mem.Allocator, paths: []const []const u8) Error!void {
        const batch_size = 48;
        var start: usize = 0;
        while (start < paths.len) : (start += batch_size) {
            const end = @min(start + batch_size, paths.len);
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(allocator);
            try argv.appendSlice(allocator, &.{ "rm", "-q", "-f", "--" });
            try argv.appendSlice(allocator, paths[start..end]);
            if (!try self.runner.succeeds(allocator, argv.items)) return error.GitFailed;
        }
    }

    /// The folder of a new set: `<base>`, or `<base>-2`, `-3`… when one of that name is
    /// already there. It is made here, so no two windows ever share one. Caller frees.
    pub fn newAsideId(self: *History, allocator: std.mem.Allocator, base: []const u8) Error![]const u8 {
        var attempt: u32 = 1;
        while (attempt < 10_000) : (attempt += 1) {
            const candidate = if (attempt == 1)
                try std.fmt.allocPrint(allocator, "{s}", .{base})
            else
                try std.fmt.allocPrint(allocator, "{s}-{d}", .{ base, attempt });
            const relative = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ aside_root, candidate });
            defer allocator.free(relative);
            const absolute = try self.projectPath(allocator, relative);
            defer allocator.free(absolute);
            if (std.Io.Dir.cwd().createDir(self.io, absolute, .default_dir)) |_| return candidate else |err| if (err != error.PathAlreadyExists) {
                log.err("{s} can't be made ({s})", .{ relative, @errorName(err) });
                allocator.free(candidate);
                return error.IoFailed;
            }
            allocator.free(candidate);
        }
        log.err("{d} sets are kept aside from {s}: delete some first (/history, or zigame aside)", .{ attempt - 1, base });
        return error.IoFailed;
    }

    /// **Delete the set `id` for good**: nothing else has what is in it. Never by itself
    /// or by its age; somebody asks for one set by its name.
    pub fn deleteAside(self: *History, allocator: std.mem.Allocator, id: []const u8) Error!DeletedAside {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // `../..` with a `manifest.json` at the root would name the whole project.
        if (!isAsideId(id)) {
            log.err("delete: {s} is not a set under {s}", .{ id, aside_root });
            return error.NotFound;
        }
        const folder = try std.fmt.allocPrint(arena, "{s}/{s}", .{ aside_root, id });
        // A project can come with links of its own, and what one leads to is not in the set.
        for ([_][]const u8{ std.fs.path.dirname(aside_root).?, aside_root, folder }) |part| {
            const stat = std.Io.Dir.cwd().statFile(self.io, try self.projectPath(arena, part), .{ .follow_symlinks = false }) catch {
                log.err("delete: nothing is kept aside as {s}", .{id});
                return error.NotFound;
            };
            if (stat.kind != .directory) {
                log.err("delete: {s} is not a folder of the project; nothing deleted", .{part});
                return error.IoFailed;
            }
        }
        const set = self.readAsideManifest(arena, id) catch |err| {
            log.err("delete: {s} has no list of its files that can be read", .{folder});
            return err;
        };
        if (cut_off.isInUse(self, arena, id)) return inUse("delete", id);
        // The list goes last: a set that could not be deleted whole is still in the list of them.
        for ([_][]const u8{ try std.mem.concat(arena, u8, &.{ folder, "/files" }), folder }) |part| {
            std.Io.Dir.cwd().deleteTree(self.io, try self.projectPath(arena, part)) catch |err| {
                log.err("delete: not all of {s} could be deleted ({s}): is a file of it open in another program?", .{ folder, @errorName(err) });
                return error.IoFailed;
            };
        }
        log.info("deleted {d} file(s) that were kept aside as {s}", .{ set.files.len, id });
        return .{ .files = @intCast(set.files.len), .bytes = set.bytes() };
    }

    fn inUse(what: []const u8, id: []const u8) Error {
        log.err("{s}: another zigame is moving files into {s} just now; do this again in a moment", .{ what, id });
        return error.IoFailed;
    }

    /// Whether the file `path` of the set `id` may go where it came from. A set is plain
    /// files that anybody can have made, a stranger's project too: nothing of it goes into
    /// git's own folder, whose hooks run, and nothing out of or into the project by a link.
    pub fn mayGoBack(self: *History, allocator: std.mem.Allocator, id: []const u8, path: []const u8) Error!bool {
        if (!isSafeRelativePath(path)) return false;
        var parts = std.mem.tokenizeAny(u8, path, "/\\");
        const first = while (parts.next()) |part| {
            if (!std.mem.eql(u8, part, ".")) break part;
        } else return false;
        if (std.ascii.eqlIgnoreCase(first, ".git") or std.ascii.startsWithIgnoreCase(first, "git~")) return false;
        const relative = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ aside_root, id });
        defer allocator.free(relative);
        const set = try self.projectPath(allocator, relative);
        defer allocator.free(set);
        for ([_][]const u8{ set, self.root }, [_][]const u8{ "files", "" }) |folder, below| {
            const file = try std.fs.path.join(allocator, &.{ folder, below, path });
            defer allocator.free(file);
            if (project_mod.linkOnTheWay(self.io, folder, std.fs.path.dirname(file) orelse return false)) return false;
        }
        return true;
    }

    /// Whether there is a set `id`.
    pub fn hasAside(self: *History, arena: std.mem.Allocator, id: []const u8) bool {
        const list_path = std.fmt.allocPrint(arena, "{s}/{s}/manifest.json", .{ aside_root, id }) catch return true;
        std.Io.Dir.cwd().access(self.io, self.projectPath(arena, list_path) catch return true, .{}) catch return false;
        return true;
    }

    /// Take the set `id` away. Only when all of it is somewhere else.
    pub fn forgetAside(self: *History, allocator: std.mem.Allocator, id: []const u8) void {
        const relative = std.fmt.allocPrint(allocator, "{s}/{s}", .{ aside_root, id }) catch return;
        defer allocator.free(relative);
        const absolute = self.projectPath(allocator, relative) catch return;
        defer allocator.free(absolute);
        std.Io.Dir.cwd().deleteTree(self.io, absolute) catch |err| log.warn("{s} could not be removed ({s})", .{ relative, @errorName(err) });
    }

    /// The set `id` holds `files` alone from now on.
    pub fn keepOnly(self: *History, arena: std.mem.Allocator, id: []const u8, files: []const []const u8) Error!void {
        var set = try self.readAsideManifest(arena, id);
        var stay: std.StringHashMapUnmanaged(void) = .empty;
        for (files) |path| try stay.put(arena, path, {});
        var rest: std.ArrayList(AsideFile) = .empty;
        for (set.files) |file| if (stay.contains(file.path)) try rest.append(arena, file);
        set.files = rest.items;
        try self.writeAsideManifest(arena, set);
    }

    /// What is kept aside may be somebody's key, and a project's own `.gitignore` need
    /// not name `.zigame/`: whoever commits by hand takes none of it in.
    pub fn keepOutOfGit(self: *History, allocator: std.mem.Allocator) Error!void {
        const path = try self.projectPath(allocator, aside_root ++ "/.gitignore");
        defer allocator.free(path);
        std.Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(path).?) catch return error.IoFailed;
        if (std.Io.Dir.cwd().access(self.io, path, .{})) |_| return else |_| {}
        whole_file.replace(self.io, path, "*\n", .{}) catch return error.IoFailed;
    }

    pub fn writeAsideManifest(self: *History, allocator: std.mem.Allocator, set: AsideSet) Error!void {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
        writeManifest(&json, set) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;

        const relative = try std.fmt.allocPrint(allocator, "{s}/{s}/manifest.json", .{ aside_root, set.id });
        defer allocator.free(relative);
        const absolute = try self.projectPath(allocator, relative);
        defer allocator.free(absolute);
        if (std.fs.path.dirname(absolute)) |parent| {
            std.Io.Dir.cwd().createDirPath(self.io, parent) catch return error.IoFailed;
        }
        // Whole or not at all: a set is found by it, and one of a set is there already when a part goes back.
        whole_file.replace(self.io, absolute, out.written(), .{ .flushed = true }) catch return error.IoFailed;
    }

    /// An absolute path for a project-relative one. Caller frees.
    pub fn projectPath(self: *History, allocator: std.mem.Allocator, relative: []const u8) Error![]u8 {
        return std.fs.path.join(allocator, &.{ self.root, relative }) catch error.OutOfMemory;
    }

    // ─── 4. Named versions ───────────────────────────────────────────────

    /// Name a checkpoint: an annotated tag `v/<slug>` whose message is the name
    /// as typed ("before the boss fight"). `id` defaults to HEAD. Returns the
    /// slug, which is what `deleteVersion` and `fork` take. Caller frees.
    pub fn saveVersion(self: *History, allocator: std.mem.Allocator, name: []const u8, id: ?[]const u8) Error![]u8 {
        try self.checkHealth();
        const version_slug = try slug_mod.make(allocator, name);
        errdefer allocator.free(version_slug);
        const ref = try std.fmt.allocPrint(allocator, "{s}{s}", .{ version_ref_prefix, version_slug });
        defer allocator.free(ref);
        const full_ref = try std.fmt.allocPrint(allocator, "refs/tags/{s}", .{ref});
        defer allocator.free(full_ref);
        if (try self.refExists(full_ref)) {
            log.err("a version named {s} is already there", .{ref});
            return error.AlreadyExists;
        }
        const target = try self.resolveCommit(allocator, id orelse "HEAD");
        defer allocator.free(target);
        if (!try self.runner.succeeds(allocator, &.{ "tag", "-a", ref, "-m", name, target })) return error.GitFailed;
        log.info("version {s} = {s} ({s})", .{ ref, shortOf(target), name });
        return version_slug;
    }

    /// Every named version, newest tag first. Free with `deinit`.
    pub fn listVersions(self: *History, allocator: std.mem.Allocator) Error!VersionList {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        // `*` dereferences the annotated tag, so one call gives both the tag's
        // own message (the human name) and the commit's subject.
        const raw = try self.runner.output(scratch, &.{
            "for-each-ref",
            "--sort=-creatordate",
            "--format=%(refname:short)%1f%(*objectname)%1f%(contents:subject)%1f%(*contents:subject)%1f%(creatordate:unix)",
            "refs/tags/" ++ version_ref_prefix,
        });
        var items: std.ArrayList(Version) = .empty;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            var fields = std.mem.splitScalar(u8, line, unit_separator);
            const ref = fields.next() orelse continue;
            const commit = fields.next() orelse continue;
            const name = fields.next() orelse "";
            const subject = fields.next() orelse "";
            const created = fields.next() orelse "0";
            if (commit.len == 0) continue; // A lightweight tag someone made by hand.
            try items.append(scratch, .{
                .slug = ref[@min(ref.len, version_ref_prefix.len)..],
                .name = if (name.len > 0) name else ref,
                .commit = commit,
                .caption = captionOf(subject),
                .created = std.fmt.parseInt(i64, created, 10) catch 0,
            });
        }
        return .{ .arena = arena, .items = try items.toOwnedSlice(scratch) };
    }

    /// Forget a version (the checkpoint it named is untouched). Takes the slug,
    /// the full ref or the human name.
    pub fn deleteVersion(self: *History, allocator: std.mem.Allocator, name: []const u8) Error!void {
        try self.checkHealth();
        const version_slug = try namedSlug(allocator, name, version_ref_prefix);
        defer allocator.free(version_slug);
        const ref = try std.fmt.allocPrint(allocator, "{s}{s}", .{ version_ref_prefix, version_slug });
        defer allocator.free(ref);
        const full_ref = try std.fmt.allocPrint(allocator, "refs/tags/{s}", .{ref});
        defer allocator.free(full_ref);
        if (!try self.refExists(full_ref)) {
            log.err("no version named {s}", .{ref});
            return error.NotFound;
        }
        if (!try self.runner.succeeds(allocator, &.{ "tag", "-d", ref })) return error.GitFailed;
        log.info("version {s} deleted", .{ref});
    }

    // ─── 5. Forks ────────────────────────────────────────────────────────

    /// Branch `fork/<slug>` at a checkpoint (HEAD by default) without switching
    /// to it. The human name is kept as the branch description. Returns the
    /// slug; caller frees.
    pub fn fork(self: *History, allocator: std.mem.Allocator, name: []const u8, from_id: ?[]const u8) Error![]u8 {
        try self.checkHealth();
        const fork_slug = try slug_mod.make(allocator, name);
        errdefer allocator.free(fork_slug);
        const branch = try std.fmt.allocPrint(allocator, "{s}{s}", .{ fork_ref_prefix, fork_slug });
        defer allocator.free(branch);
        if (try self.branchExists(branch)) {
            log.err("a fork named {s} is already there", .{branch});
            return error.AlreadyExists;
        }
        const from = try self.resolveCommit(allocator, from_id orelse "HEAD");
        defer allocator.free(from);
        if (!try self.runner.succeeds(allocator, &.{ "branch", branch, from })) return error.GitFailed;

        // The name as typed and the moment of the fork, kept where git keeps
        // per-branch settings. Neither is load-bearing: `listForks` falls back
        // to the slug and to the fork point's own time.
        const description_key = try std.fmt.allocPrint(allocator, "branch.{s}.description", .{branch});
        defer allocator.free(description_key);
        // `listForks` reads the descriptions back one line each: a control
        // character (a newline above all) would forge another fork's name.
        const description = try allocator.dupe(u8, name);
        defer allocator.free(description);
        for (description) |*byte| {
            if (byte.* < 0x20 or byte.* == 0x7f) byte.* = ' ';
        }
        _ = try self.runner.succeeds(allocator, &.{ "config", description_key, description });
        const created_key = try std.fmt.allocPrint(allocator, "branch.{s}.zigame-created", .{branch});
        defer allocator.free(created_key);
        const now = try std.fmt.allocPrint(allocator, "{d}", .{self.nowSeconds()});
        defer allocator.free(now);
        _ = try self.runner.succeeds(allocator, &.{ "config", created_key, now });

        log.info("fork {s} at {s} ({s})", .{ branch, shortOf(from), name });
        return fork_slug;
    }

    /// Every fork with its tip, its distance from the main line and when it was
    /// made. Free with `deinit`.
    pub fn listForks(self: *History, allocator: std.mem.Allocator) Error!ForkList {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        const main_line = try self.mainLineBranch(scratch);
        const current = try self.branchName(scratch);
        // `git config --get-regexp` **exits 1 when nothing matches**, and a
        // project that has never been forked has no `branch.*` settings at all —
        // so reading it strictly turned "somebody opened the Forks tab for the
        // first time" into `GitFailed`. No settings is an answer, exactly as it
        // is in `mainLineBranch`: `configMatching` reads an empty string.
        const settings = try self.runner.configMatching(scratch, "^branch\\.");

        const raw = try self.runner.output(scratch, &.{
            "for-each-ref",
            "--sort=-committerdate",
            "--format=%(refname:short)%1f%(objectname)%1f%(contents:subject)%1f%(committerdate:unix)",
            "refs/heads/" ++ fork_ref_prefix,
        });
        var items: std.ArrayList(Fork) = .empty;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            var fields = std.mem.splitScalar(u8, line, unit_separator);
            const branch = fields.next() orelse continue;
            const tip = fields.next() orelse continue;
            const subject = fields.next() orelse "";
            const tip_time = fields.next() orelse "0";
            const fork_slug = branch[@min(branch.len, fork_ref_prefix.len)..];

            const counts = try self.aheadBehind(scratch, main_line, branch);
            const created = try self.forkCreated(scratch, settings, branch, main_line);
            // A lane's kept fork (`lanes/keep.zig`) while its tip is the lane's.
            const lane_tip = configValue(settings, branch, "zigame-lane-tip") orelse "";
            const lane: []const u8 = if (std.mem.eql(u8, lane_tip, tip)) configValue(settings, branch, "zigame-lane") orelse "" else "";
            try items.append(scratch, .{
                .slug = fork_slug,
                .name = configValue(settings, branch, "description") orelse fork_slug,
                .branch = branch,
                .tip = tip,
                .tip_caption = captionOf(subject),
                .tip_time = std.fmt.parseInt(i64, tip_time, 10) catch 0,
                .ahead = counts.ahead,
                .behind = counts.behind,
                .created = created,
                .is_current = std.mem.eql(u8, branch, current),
                .lane = lane,
                .uploaded = if (lane.len > 0) configValue(settings, branch, "zigame-uploaded") orelse "" else "",
            });
        }
        return .{ .arena = arena, .items = try items.toOwnedSlice(scratch), .main_line = main_line };
    }

    const AheadBehind = struct { ahead: u32, behind: u32 };

    /// `main...fork` counts: left is what the main line has and the fork does
    /// not (behind), right is the fork's own commits (ahead).
    fn aheadBehind(self: *History, allocator: std.mem.Allocator, main_line: []const u8, branch: []const u8) Error!AheadBehind {
        const spec = try std.fmt.allocPrint(allocator, "{s}...{s}", .{ main_line, branch });
        defer allocator.free(spec);
        const raw = (try self.runner.probe(allocator, &.{ "rev-list", "--left-right", "--count", spec })) orelse return .{ .ahead = 0, .behind = 0 };
        defer allocator.free(raw);
        var fields = std.mem.tokenizeAny(u8, raw, " \t");
        const behind = std.fmt.parseInt(u32, fields.next() orelse "0", 10) catch 0;
        const ahead = std.fmt.parseInt(u32, fields.next() orelse "0", 10) catch 0;
        return .{ .ahead = ahead, .behind = behind };
    }

    /// When the fork was made: what `fork` recorded, or the time of the commit
    /// the fork left the main line at.
    fn forkCreated(self: *History, allocator: std.mem.Allocator, settings: []const u8, branch: []const u8, main_line: []const u8) Error!i64 {
        if (configValue(settings, branch, "zigame-created")) |text| {
            if (std.fmt.parseInt(i64, text, 10) catch null) |value| return value;
        }
        const base = (try self.runner.probe(allocator, &.{ "merge-base", main_line, branch })) orelse return 0;
        defer allocator.free(base);
        return self.timeOf(allocator, base);
    }

    /// What switching to a fork — or back to the main line — would do: the
    /// same shape as a rollback plan, so one confirmation card renders both.
    pub fn planSwitch(self: *History, allocator: std.mem.Allocator, name: []const u8) Error!Plan {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        const branch = try self.switchBranch(scratch, name);
        const tip = try self.resolveCommit(scratch, branch);
        const current = (try self.headSha(scratch)) orelse return error.NotFound;
        return self.buildPlan(arena, tip, current);
    }

    /// Git would write the fork's own over it, and a fork without the file it
    /// holds would have a change that nobody made.
    fn requireNoEnvInTheWay(parts: PlanParts, branch: []const u8) error{EnvInTheWay}!void {
        if (parts.only_here.len == 0) return;
        log.err("{s} is in no checkpoint, and {s} holds one of that name: move it out of the project before you switch there", .{ parts.only_here[0], branch });
        return error.EnvInTheWay;
    }

    /// Check out a fork, or the main line again (`switchBranch`). Same
    /// refusal rules as `rollback`: files that would be deleted and
    /// uncommitted work both need a choice. Switching makes no commit — both
    /// branches stay exactly as they were.
    pub fn switchTo(self: *History, allocator: std.mem.Allocator, name: []const u8, choices: Choices) Error!SwitchResult {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();

        const branch = try self.switchBranch(scratch, name);
        const tip = try self.resolveCommit(scratch, branch);
        const current = (try self.headSha(scratch)) orelse return error.NotFound;
        var parts = try self.planParts(scratch, current, tip);
        try requireNoEnvInTheWay(parts, branch);
        try requireChoices(parts, choices);

        var saved_commit: ?[]const u8 = null;
        if (parts.dirty.len > 0) switch (choices.dirty.?) {
            .save_first => {
                const subject = try std.fmt.allocPrint(scratch, "{s}saved before switching to {s}", .{ prefix.direct_edit, branch });
                try self.stageAll(scratch);
                saved_commit = try self.commitIndex(scratch, subject, null);
                if (saved_commit) |sha| {
                    parts = try self.planParts(scratch, sha, tip);
                    // One that somebody let go of by hand is in no checkpoint from this one on.
                    try requireNoEnvInTheWay(parts, branch);
                    try requireChoices(parts, choices);
                }
            },
            // Empty the index; once the changes are aside, every tracked file goes
            // back to the way HEAD has it. Untracked files are not ours to throw away,
            // and git carries them across the switch.
            .discard => if (!try self.runner.succeeds(scratch, &.{ "reset", "-q" })) return error.GitFailed,
        };
        const discards = parts.dirty.len > 0 and choices.dirty == .discard;
        const unseen = if (discards) try written_over.unseen(scratch, &self.runner, "", .checkout, &.{}) else &.{};
        defer self.unfinished.end(self, scratch);
        var kept = try self.keepOwn(scratch, parts.restored, unseen, if (discards) .all else .none, tip, saved_commit orelse current);
        var aside: ?written_over.Kept = null;
        var done = false;
        errdefer if (!done) {
            kept.putBack(self, scratch);
            if (aside) |set| written_over.putBackSet(self, scratch, set);
        };
        if (discards and !try self.runner.succeeds(scratch, &.{ "checkout", "-q", "HEAD", "--", "." })) return error.GitFailed;
        if (choices.deleted == .keep_aside) aside = try written_over.keep(self, scratch, parts.deleted, "switch", tip, current);

        if (!try self.runner.succeeds(scratch, &.{ "switch", "-q", branch })) return error.GitFailed;
        done = true;
        try self.assertClean(scratch);
        kept.settle(self, scratch);

        const subject = try self.subjectOf(scratch, tip);
        log.info("switched to {s} ({s}): {d} deleted, {d} restored", .{
            branch,
            captionOf(subject),
            parts.deleted.len,
            parts.restored.len,
        });
        return .{
            .arena = arena,
            .branch = branch,
            .tip = tip,
            .tip_caption = captionOf(subject),
            .deleted = parts.deleted,
            .restored = parts.restored,
            .aside = if (aside) |set| set.id else null,
            .saved_commit = saved_commit,
            .kept = kept,
        };
    }

    /// Promote the fork that is currently checked out to be the main line.
    ///
    /// Nothing is lost and no file changes: the old main line is kept as a new
    /// fork named after its own tip, the main-line branch is moved to this
    /// fork's tip, and the fork's branch (which is now the main line) is
    /// removed. The fork has to be checked out first (`error.NotOnFork`), so
    /// promoting never rewrites the working tree behind the user's back.
    pub fn makeMainLine(self: *History, allocator: std.mem.Allocator, name: []const u8) Error!MakeMainLineResult {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();

        const branch = try self.forkBranch(scratch, name);
        const current = try self.branchName(scratch);
        if (!std.mem.eql(u8, current, branch)) {
            log.err("make main line: switch to {s} first (HEAD is on {s})", .{ branch, current });
            return error.NotOnFork;
        }
        if (!try self.isClean(scratch)) {
            log.err("make main line: commit or discard the uncommitted changes first", .{});
            return error.UncommittedChanges;
        }
        const main_line = try self.mainLineBranch(scratch);
        const tip = try self.resolveCommit(scratch, branch);
        const old_tip = try self.resolveCommit(scratch, main_line);

        // The old main line becomes a fork named after its own tip, so it is
        // one click away in the picker instead of a sha in a reflog.
        const old_subject = try self.subjectOf(scratch, old_tip);
        const kept_as = try self.keptForkBranch(scratch, old_subject, old_tip);
        if (!std.mem.eql(u8, old_tip, tip)) {
            if (!try self.runner.succeeds(scratch, &.{ "branch", kept_as, old_tip })) return error.GitFailed;
            const description_key = try std.fmt.allocPrint(scratch, "branch.{s}.description", .{kept_as});
            const description = try std.fmt.allocPrint(scratch, "previous main line: {s}", .{captionOf(old_subject)});
            _ = try self.runner.succeeds(scratch, &.{ "config", description_key, description });
        }

        if (!try self.runner.succeeds(scratch, &.{ "branch", "-f", main_line, tip })) return error.GitFailed;
        if (!try self.runner.succeeds(scratch, &.{ "switch", "-q", main_line })) return error.GitFailed;
        // Safe: the main line points at this exact commit now, so `-d` cannot
        // orphan anything.
        if (!try self.runner.succeeds(scratch, &.{ "branch", "-d", branch })) return error.GitFailed;
        try self.assertClean(scratch);

        log.info("{s} is the main line now (was {s}, kept as {s})", .{ branch, shortOf(old_tip), kept_as });
        return .{
            .arena = arena,
            .main_line = main_line,
            .tip = tip,
            .promoted = branch,
            .kept_as = kept_as,
            .kept_tip = old_tip,
        };
    }

    /// "Keep both": the answer to a fork you like as much as the main line.
    /// Deliberately does nothing — it is here so the UI has one place to read
    /// what "both" currently means, and so nobody writes a merge dialog.
    pub fn keepBoth(self: *History, allocator: std.mem.Allocator, name: []const u8) Error!KeepBothResult {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        const branch = try self.forkBranch(scratch, name);
        const main_line = try self.mainLineBranch(scratch);
        return .{
            .arena = arena,
            .main_line = main_line,
            .main_tip = try self.resolveCommit(scratch, main_line),
            .fork_branch = branch,
            .fork_tip = try self.resolveCommit(scratch, branch),
        };
    }

    /// **Where a switch goes**: a fork (`fork/<slug>`, named as `forkBranch`
    /// takes it) or — named by its own branch name (`master`, `main`, …) — the
    /// main line, so a person who switched to a fork can come back ("Keep
    /// both: … you can switch between them any time"). A fork wins a name
    /// both could mean: the main line is only ever its branch name. Found by
    /// the Phase 16 gate, whose "switch between the two" had no way back.
    fn switchBranch(self: *History, allocator: std.mem.Allocator, name: []const u8) Error![]u8 {
        const fork_slug = try namedSlug(allocator, name, fork_ref_prefix);
        defer allocator.free(fork_slug);
        const branch = try std.fmt.allocPrint(allocator, "{s}{s}", .{ fork_ref_prefix, fork_slug });
        if (try self.branchExists(branch)) return branch;
        allocator.free(branch);
        const main_line = try self.mainLineBranch(allocator);
        if (std.mem.eql(u8, main_line, name) and try self.branchExists(main_line)) return main_line;
        allocator.free(main_line);
        log.err("no fork named {s}{s}, and \"{s}\" is not the main line", .{ fork_ref_prefix, fork_slug, name });
        return error.NotFound;
    }

    /// `fork/<slug>` for a slug, a full branch name or a human name; fails when
    /// there is no such fork. Allocated from `allocator`.
    fn forkBranch(self: *History, allocator: std.mem.Allocator, name: []const u8) Error![]u8 {
        const fork_slug = try namedSlug(allocator, name, fork_ref_prefix);
        defer allocator.free(fork_slug);
        const branch = try std.fmt.allocPrint(allocator, "{s}{s}", .{ fork_ref_prefix, fork_slug });
        errdefer allocator.free(branch);
        if (!try self.branchExists(branch)) {
            log.err("no fork named {s}", .{branch});
            return error.NotFound;
        }
        return branch;
    }

    /// A free `fork/<slug>` for the old main line, named after its tip's
    /// caption and disambiguated with the sha when that name is taken.
    fn keptForkBranch(self: *History, allocator: std.mem.Allocator, subject: []const u8, tip: []const u8) Error![]u8 {
        const base = slug_mod.make(allocator, captionOf(subject)) catch try allocator.dupe(u8, "main-line");
        defer allocator.free(base);
        const first = try std.fmt.allocPrint(allocator, "{s}{s}", .{ fork_ref_prefix, base });
        if (!try self.branchExists(first)) return first;
        allocator.free(first);
        return std.fmt.allocPrint(allocator, "{s}{s}-{s}", .{ fork_ref_prefix, base, shortOf(tip) });
    }

    // ─── 7. Files kept aside ─────────────────────────────────────────────

    /// Every set of files a rollback or a switch kept aside, newest first.
    pub fn listAside(self: *History, allocator: std.mem.Allocator) Error!AsideList {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        var items: std.ArrayList(AsideSet) = .empty;

        const root = try self.projectPath(scratch, aside_root);
        var dir = std.Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true }) catch {
            // No folder means nothing was ever kept aside.
            return .{ .arena = arena, .items = &.{} };
        };
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const set = self.readAsideManifest(scratch, entry.name) catch |err| {
                log.warn("aside: {s} has no readable manifest ({s})", .{ entry.name, @errorName(err) });
                continue;
            };
            try items.append(scratch, set);
        }
        const sets = try items.toOwnedSlice(scratch);
        std.mem.sort(AsideSet, sets, {}, newestAsideFirst);
        return .{ .arena = arena, .items = sets };
    }

    /// The manifest of one aside set, with every string owned by `allocator`.
    pub fn readAsideManifest(self: *History, allocator: std.mem.Allocator, id: []const u8) Error!AsideSet {
        const relative = try std.fmt.allocPrint(allocator, "{s}/{s}/manifest.json", .{ aside_root, id });
        defer allocator.free(relative);
        const absolute = try self.projectPath(allocator, relative);
        defer allocator.free(absolute);
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, absolute, allocator, .limited(max_manifest_bytes)) catch return error.NotFound;
        defer allocator.free(text);
        // `alloc_always`: the parsed strings must outlive `text` (master's
        // default aliases the input buffer).
        const parsed = std.json.parseFromSlice(AsideSet, allocator, text, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch return error.NotFound;
        defer parsed.deinit();
        var files = try allocator.alloc(AsideFile, parsed.value.files.len);
        for (parsed.value.files, 0..) |file, index| {
            files[index] = .{ .path = try allocator.dupe(u8, file.path), .size = file.size };
        }
        return .{
            .id = try allocator.dupe(u8, id),
            .reason = try allocator.dupe(u8, parsed.value.reason),
            .target = try allocator.dupe(u8, parsed.value.target),
            .from = try allocator.dupe(u8, parsed.value.from),
            .created = parsed.value.created,
            .created_ns = parsed.value.created_ns,
            .files = files,
        };
    }

    /// Put a kept-aside set back where it came from, as a new `restore: …`
    /// commit; what was in no checkpoint (`written_over.zig`) goes into none, and
    /// `commit` is "". The set is removed afterwards.
    pub fn restoreAside(self: *History, allocator: std.mem.Allocator, id: []const u8) Error!RestoreResult {
        try self.checkHealth();
        // One folder under `.zigame/aside/`: the id chooses the folder
        // `deleteTree` removes below, and `../..` with a `manifest.json` at the
        // root removed the whole project, `.git` included.
        if (!isAsideId(id)) {
            log.err("restore: {s} is not a set under {s}", .{ id, aside_root });
            return error.NotFound;
        }
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();

        const set = try self.readAsideManifest(scratch, id);
        for (set.files) |file| {
            // The manifest is a plain file a person can edit; a path that
            // climbs out of the project would write anywhere on the disk.
            if (!try self.mayGoBack(scratch, id, file.path)) {
                log.err("restore: {s} does not stay inside the project, or is git's own; nothing restored", .{file.path});
                return error.IoFailed;
            }
        }
        if (cut_off.isInUse(self, scratch, id)) return inUse("restore", id);
        var restored: std.ArrayList([]const u8) = .empty;
        var overwritten: std.ArrayList([]const u8) = .empty;
        // What is in the set: one that was interrupted names files that are back already.
        var leaving: std.ArrayList([]const u8) = .empty;
        for (set.files) |file| {
            try restored.append(scratch, file.path);
            const is_there = if (std.Io.Dir.cwd().access(self.io, try self.projectPath(scratch, file.path), .{})) |_| true else |_| false;
            if (written_over.holds(self, scratch, set.id, file.path)) {
                try leaving.append(scratch, file.path);
                if (is_there) try overwritten.append(scratch, file.path);
            } else if (!is_there) {
                log.err("restore: {s} is no more in {s}/{s}; nothing restored", .{ file.path, aside_root, set.id });
                return error.IoFailed;
            }
        }
        const only_here = try left_out.onlyHere(scratch, self.runner.io, self.runner.root, restored.items);
        if (only_here.len > 0) {
            log.err("{s} is in no checkpoint, and one of that name was kept aside: move it out of the project before you restore that", .{only_here[0]});
            return error.EnvInTheWay;
        }
        const current = (try self.headSha(scratch)) orelse return error.NotFound;
        const unseen = try written_over.unseen(scratch, &self.runner, "", .named, leaving.items);
        defer self.unfinished.end(self, scratch);
        var kept = try self.keepOwn(scratch, leaving.items, unseen, .of_written, current, current);
        var left: usize = 0;
        // Before what somebody had there goes back.
        errdefer {
            var stuck: std.ArrayList([]const u8) = .empty;
            self.unrestore(scratch, set.id, leaving.items[0..left], &stuck) catch |err| log.err("restore: not all is as it was before ({s})", .{@errorName(err)});
            kept.putBackBut(self, scratch, stuck.items);
        }
        for (leaving.items) |file| {
            written_over.bringBack(self, scratch, set.id, file) catch |err| {
                log.err("restore: {s} could not be written ({s})", .{ file, @errorName(err) });
                return error.IoFailed;
            };
            left += 1;
        }

        const paths = try restored.toOwnedSlice(scratch);
        var commit: []const u8 = "";
        // `.gitignore` may name a file that no checkpoint held, a key say.
        if (!std.mem.eql(u8, set.reason, written_over.reason_over)) {
            if (paths.len > 0) try self.addPaths(scratch, paths);
            const subject = try std.fmt.allocPrint(scratch, "{s}{d} file(s) kept aside from {s}", .{ prefix.restore, paths.len, set.id });
            commit = (try self.commitIndex(scratch, subject, null)) orelse "";
            left = 0; // They are in a checkpoint now.
            try self.assertClean(scratch);
        }
        // Nothing but its list is left.
        self.forgetAside(scratch, set.id);
        kept.settle(self, scratch);

        log.info("restored {d} file(s) from {s}", .{ paths.len, set.id });
        return .{
            .arena = arena,
            .commit = commit,
            .restored = paths,
            .overwritten = try overwritten.toOwnedSlice(scratch),
            .kept = kept,
        };
    }

    /// A restore that stopped: `files` go into the set `id` again, and where a
    /// checkpoint's own stood it stands again. One that could not go is all there is of
    /// that file: it is in `stuck`, and nothing goes over it.
    fn unrestore(self: *History, scratch: std.mem.Allocator, id: []const u8, files: []const []const u8, stuck: *std.ArrayList([]const u8)) Error!void {
        try stuck.ensureUnusedCapacity(scratch, files.len);
        for (files) |file| written_over.takeAgain(self, scratch, id, file) catch |err| {
            log.err("restore: {s} is where it was, and no more in {s}/{s} ({s})", .{ file, aside_root, id, @errorName(err) });
            stuck.appendAssumeCapacity(file);
        };
        const batch_size = 48;
        var start: usize = 0;
        while (start < files.len) : (start += batch_size) {
            var places: std.ArrayList([]const u8) = .empty;
            for (files[start..@min(start + batch_size, files.len)]) |file| try places.append(scratch, try std.mem.concat(scratch, u8, &.{ ":(top,literal)", file }));
            // What was staged for the commit.
            _ = try self.runner.probe(scratch, try std.mem.concat(scratch, []const u8, &.{ &.{ "reset", "-q", "--" }, places.items }));
            const gone = try self.runner.list(scratch, try std.mem.concat(scratch, []const u8, &.{ &.{ "ls-files", "-z", "--deleted", "--" }, places.items }));
            places.clearRetainingCapacity();
            var names = std.mem.tokenizeScalar(u8, gone, 0);
            while (names.next()) |name| try places.append(scratch, try std.mem.concat(scratch, u8, &.{ ":(top,literal)", name }));
            if (places.items.len == 0) continue;
            if (!try self.runner.succeeds(scratch, try std.mem.concat(scratch, []const u8, &.{ &.{ "checkout", "-q", "--" }, places.items }))) return error.GitFailed;
        }
    }

    /// `git add` the paths, in batches (see `removePaths`). They were in the
    /// history, so a `.env` among them goes in again: without `-f` git takes none
    /// of the batch.
    fn addPaths(self: *History, allocator: std.mem.Allocator, paths: []const []const u8) Error!void {
        const batch_size = 48;
        var start: usize = 0;
        while (start < paths.len) : (start += batch_size) {
            const end = @min(start + batch_size, paths.len);
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(allocator);
            try argv.appendSlice(allocator, &.{ "add", "-f", "--" });
            try argv.appendSlice(allocator, paths[start..end]);
            if (!try self.runner.succeeds(allocator, argv.items)) return error.GitFailed;
        }
    }

    // ─── 6. Compare ──────────────────────────────────────────────────────

    /// What differs between two revisions: every file with its sizes, plus an
    /// entity-level diff of the scene files among them (added and removed
    /// entities, and per-entity changed component fields).
    pub fn compare(
        self: *History,
        allocator: std.mem.Allocator,
        rev_a: []const u8,
        rev_b: []const u8,
        options: CompareOptions,
    ) Error!Comparison {
        try self.checkHealth();
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();

        const brief = options.summary_only;
        const a = if (brief and isFullSha(rev_a)) try scratch.dupe(u8, rev_a) else try self.resolveCommit(scratch, rev_a);
        const b = if (brief and isFullSha(rev_b)) try scratch.dupe(u8, rev_b) else try self.resolveCommit(scratch, rev_b);
        var sizes_a = if (brief) std.StringHashMap(u64).init(scratch) else try self.treeSizes(scratch, a);
        var sizes_b = if (brief) std.StringHashMap(u64).init(scratch) else try self.treeSizes(scratch, b);

        const raw = try self.runner.output(scratch, &.{ "diff", "--name-status", a, b });
        var files: std.ArrayList(FileDiff) = .empty;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            const line = git.trim(raw_line);
            if (line.len == 0) continue;
            const change = parseNameStatusLine(line) orelse continue;
            const path = try scratch.dupe(u8, change.path);
            try files.append(scratch, .{
                .path = path,
                .change = switch (change.status) {
                    .added => .added,
                    .deleted => .removed,
                    else => .modified,
                },
                .size_a = sizes_a.get(path) orelse 0,
                .size_b = sizes_b.get(path) orelse 0,
            });
        }
        const file_diffs = try files.toOwnedSlice(scratch);

        // Scenes get the treatment that makes a compare readable.
        var registry_storage: ComponentRegistry = .init(scratch);
        defer registry_storage.deinit();
        const registry = options.registry orelse blk: {
            components.registerBuiltins(&registry_storage) catch return error.OutOfMemory;
            break :blk &registry_storage;
        };
        var scenes: std.ArrayList(SceneDiff) = .empty;
        for (file_diffs) |file| {
            if (!std.mem.startsWith(u8, file.path, options.scene_prefix)) continue;
            if (!std.mem.endsWith(u8, file.path, ".json")) continue;
            const text_a = if (file.change == .added) null else try self.showFile(scratch, a, file.path);
            const text_b = if (file.change == .removed) null else try self.showFile(scratch, b, file.path);
            try scenes.append(scratch, try scene_diff.diffScenes(scratch, registry, file.path, text_a, text_b));
        }

        return .{
            .arena = arena,
            .a = a,
            .b = b,
            .a_caption = if (brief) "" else captionOf(try self.subjectOf(scratch, a)),
            .b_caption = if (brief) "" else captionOf(try self.subjectOf(scratch, b)),
            .files = file_diffs,
            .scenes = try scenes.toOwnedSlice(scratch),
        };
    }

    /// Every path in a revision's tree with its size in bytes.
    fn treeSizes(self: *History, allocator: std.mem.Allocator, rev: []const u8) Error!std.StringHashMap(u64) {
        var sizes: std.StringHashMap(u64) = .init(allocator);
        const raw = try self.runner.output(allocator, &.{ "ls-tree", "-r", "-l", rev });
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            // "<mode> <type> <sha> <size>\t<path>"; the size column is padded.
            var columns = std.mem.tokenizeAny(u8, line[0..tab], " ");
            _ = columns.next() orelse continue;
            _ = columns.next() orelse continue;
            _ = columns.next() orelse continue;
            const size_text = columns.next() orelse continue;
            const size = std.fmt.parseInt(u64, size_text, 10) catch continue;
            try sizes.put(try allocator.dupe(u8, line[tab + 1 ..]), size);
        }
        return sizes;
    }

    /// One project file's contents at a revision (`HEAD`, a sha), or null when
    /// the revision does not have it. Read-only: `ops.restartFromCheckpoint`
    /// plays the open scene as the last checkpoint committed it through this.
    /// The caller frees.
    pub fn fileAt(self: *History, allocator: std.mem.Allocator, rev: []const u8, path: []const u8) Error!?[]const u8 {
        return self.showFile(allocator, rev, path);
    }

    /// One file's contents at a revision, or null when it is not there.
    fn showFile(self: *History, allocator: std.mem.Allocator, rev: []const u8, path: []const u8) Error!?[]const u8 {
        const spec = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ rev, path });
        defer allocator.free(spec);
        return self.runner.probe(allocator, &.{ "show", spec });
    }
};

// ─── Parsing ─────────────────────────────────────────────────────────────────
//
// One `git log` answers everything `list` needs. The format is built from
// control characters git will never emit inside a field, so a commit message
// with newlines, tabs or a stray `|` in it cannot break the parse.

/// Ends a record; the `--name-status` lines of that commit follow it.
const record_separator = '\x1e';
/// Between the fields of one record.
const unit_separator = '\x1f';

/// sha, commit time, subject, ref names, parents, full message.
const log_format = "--format=%x1e%H%x1f%ct%x1f%s%x1f%D%x1f%P%x1f%B%x1f";

/// One `git log` record: the header fields, then that commit's name-status.
fn parseRecord(allocator: std.mem.Allocator, record: []const u8) Error!Checkpoint {
    var fields = std.mem.splitScalar(u8, record, unit_separator);
    const id = git.trim(fields.next() orelse "");
    const time_text = fields.next() orelse "0";
    const subject = fields.next() orelse "";
    const refs = fields.next() orelse "";
    const parents = fields.next() orelse "";
    const body = fields.next() orelse "";
    const name_status = fields.next() orelse "";

    const decorations = try parseRefs(allocator, refs);
    var files: std.ArrayList(FileChange) = .empty;
    var added: u32 = 0;
    var modified: u32 = 0;
    var deleted: u32 = 0;
    var lines = std.mem.splitScalar(u8, name_status, '\n');
    while (lines.next()) |raw_line| {
        const line = git.trim(raw_line);
        if (line.len == 0) continue;
        const change = parseNameStatusLine(line) orelse continue;
        switch (change.status) {
            .added => added += 1,
            .deleted => deleted += 1,
            else => modified += 1,
        }
        try files.append(allocator, .{ .status = change.status, .path = try allocator.dupe(u8, change.path) });
    }

    return .{
        .id = try allocator.dupe(u8, id),
        .kind = classify(subject, decorations.versions, decorations.forks),
        .direction = read(subject).direction,
        .caption = try allocator.dupe(u8, captionOf(subject)),
        .subject = try allocator.dupe(u8, subject),
        .timestamp = std.fmt.parseInt(i64, git.trim(time_text), 10) catch 0,
        .files = try files.toOwnedSlice(allocator),
        .added = added,
        .modified = modified,
        .deleted = deleted,
        // `list` marks the first record: it is HEAD.
        .is_head = false,
        .is_first = git.trim(parents).len == 0,
        .newer_than_current = false,
        .versions = decorations.versions,
        .forks = decorations.forks,
        .rollback_of = try dupeOptional(allocator, trailerValue(body, trailer.rollback_of)),
        .was_head = try dupeOptional(allocator, trailerValue(body, trailer.was_head)),
    };
}

fn dupeOptional(allocator: std.mem.Allocator, text: ?[]const u8) Error!?[]const u8 {
    const value = text orelse return null;
    return allocator.dupe(u8, value) catch error.OutOfMemory;
}

/// What made this commit. The subject decides; a commit with no engine prefix
/// falls back to what points at it, and then to `other` — a hand-made commit is
/// never a parse failure.
pub fn classify(subject: []const u8, versions: []const []const u8, forks: []const []const u8) Kind {
    if (std.mem.startsWith(u8, subject, prefix.agent_turn)) return .agent_turn;
    if (std.mem.startsWith(u8, subject, prefix.direct_edit)) return .direct_edit;
    if (std.mem.startsWith(u8, subject, prefix.rollback)) return .rollback;
    if (std.mem.startsWith(u8, subject, prefix.restore)) return .restore;
    if (std.mem.startsWith(u8, subject, prefix.merge)) return .merge;
    if (std.mem.startsWith(u8, subject, prefix.upgrade)) return .upgrade;
    // An undo and a redo are the same KIND of commit -- a revert -- in opposite
    // directions; `Checkpoint.direction` is what tells them apart.
    if (std.mem.startsWith(u8, subject, prefix.undo) or std.mem.startsWith(u8, subject, prefix.redo)) return .undo;
    if (versions.len > 0) return .version;
    if (forks.len > 0) return .fork_point;
    return .other;
}

/// The subject without its prefix — the row's caption. An undo shows what it
/// undid (`Revert "agent: add a script"` reads "add a script").
pub fn captionOf(subject: []const u8) []const u8 {
    inline for (.{ prefix.agent_turn, prefix.direct_edit, prefix.rollback, prefix.restore, prefix.merge, prefix.upgrade }) |known| {
        if (std.mem.startsWith(u8, subject, known)) return subject[known.len..];
    }
    inline for (.{ prefix.undo, prefix.redo }) |wrapper| {
        if (std.mem.startsWith(u8, subject, wrapper)) {
            const inner = subject[wrapper.len..];
            const end = std.mem.lastIndexOfScalar(u8, inner, '"') orelse inner.len;
            return captionOf(inner[0..end]);
        }
    }
    return subject;
}

/// A `merge: ` subject's two parts: the lane it brought back and that lane's
/// last caption.
pub const MergeOf = struct {
    lane: []const u8,
    caption: []const u8,
};

/// The lane a subject merged back, under any `Revert "` / `Reapply "`
/// wrappers (an undo of a merge names the lane it took back); null for any
/// other subject. Lane names are slugs, so the first `: ` ends the name.
pub fn mergeOf(subject: []const u8) ?MergeOf {
    const inner = read(subject).inner;
    if (!std.mem.startsWith(u8, inner, prefix.merge)) return null;
    const rest = inner[prefix.merge.len..];
    const end = std.mem.indexOf(u8, rest, ": ") orelse return .{ .lane = rest, .caption = "" };
    return .{ .lane = rest[0..end], .caption = rest[end + 2 ..] };
}

/// The word a person reads for this row. `Kind` alone cannot say it: an undo
/// and a redo are the SAME kind of commit (a revert) and only `direction` tells
/// them apart, so the two doors that print a kind (`zigame history`, the
/// history JSON) go through this rather than `@tagName`.
pub fn kindWord(kind: Kind, commit_direction: Direction) []const u8 {
    if (kind == .undo and commit_direction == .applies) return "redo";
    return @tagName(kind);
}

/// The seven characters a card shows instead of a sha.
pub fn shortOf(sha: []const u8) []const u8 {
    return sha[0..@min(7, sha.len)];
}

/// `%D`: `HEAD -> master, tag: v/before-boss, fork/try-it`.
const Decorations = struct {
    versions: []const []const u8,
    forks: []const []const u8,
};

fn parseRefs(allocator: std.mem.Allocator, refs: []const u8) Error!Decorations {
    var versions: std.ArrayList([]const u8) = .empty;
    var forks: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, refs, ',');
    while (entries.next()) |raw_entry| {
        var entry = git.trim(raw_entry);
        if (entry.len == 0) continue;
        // "HEAD -> master" names the branch HEAD is on.
        if (std.mem.indexOf(u8, entry, "-> ")) |arrow| entry = git.trim(entry[arrow + 3 ..]);
        if (std.mem.startsWith(u8, entry, "tag: ")) {
            const tag = git.trim(entry[5..]);
            if (std.mem.startsWith(u8, tag, version_ref_prefix)) {
                try versions.append(allocator, try allocator.dupe(u8, tag[version_ref_prefix.len..]));
            }
            continue;
        }
        if (std.mem.startsWith(u8, entry, fork_ref_prefix)) {
            try forks.append(allocator, try allocator.dupe(u8, entry[fork_ref_prefix.len..]));
        }
    }
    return .{
        .versions = try versions.toOwnedSlice(allocator),
        .forks = try forks.toOwnedSlice(allocator),
    };
}

/// The branch a HEAD file names — `ref: refs/heads/<name>` — or null when it
/// plainly names none: a sha (a detached HEAD, or an old symlinked one read
/// through the link), a ref outside `refs/heads/`, the `.invalid` placeholder a
/// reftable repository keeps in that file, or anything else. Null is "ask
/// git", never "detached": `History.branchName` does the asking.
pub fn branchFromHeadFile(text: []const u8) ?[]const u8 {
    const line = git.trim(text);
    const marker = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, line, marker)) return null;
    const name = line[marker.len..];
    if (name.len == 0 or std.mem.eql(u8, name, ".invalid")) return null;
    if (std.mem.indexOfAny(u8, name, " \t\r\n") != null) return null;
    return name;
}

/// The value of a `Key: value` trailer line in a commit body.
pub fn trailerValue(body: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = git.trim(raw_line);
        if (!std.mem.startsWith(u8, line, key)) continue;
        const value = git.trim(line[key.len..]);
        if (value.len > 0) return value;
    }
    return null;
}

/// Whether `id` names one folder directly under `aside_root`: not empty, not
/// `.` or `..`, and no separator, drive, stream or control character.
pub fn isAsideId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
        switch (byte) {
            '/', '\\', ':' => return false,
            else => {},
        }
    }
    return true;
}

/// `M\tpath`, `A\tpath`, `D\tpath`, `R100\told\tnew`. The new path is the one
/// that matters to us: it is what is on disk after the change.
fn parseNameStatusLine(line: []const u8) ?FileChange {
    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return null;
    const code = line[0..tab];
    var path = line[tab + 1 ..];
    if (std.mem.indexOfScalar(u8, path, '\t')) |second| path = path[second + 1 ..];
    if (path.len == 0 or code.len == 0) return null;
    const status: FileChange.Status = switch (code[0]) {
        'A', 'C' => .added,
        'D' => .deleted,
        'M', 'T' => .modified,
        'R' => .renamed,
        else => .other,
    };
    return .{ .status = status, .path = path };
}

/// A slug from a slug, a full ref (`fork/try-it`) or a human name.
fn namedSlug(allocator: std.mem.Allocator, name: []const u8, ref_prefix: []const u8) Error![]u8 {
    const bare = if (std.mem.startsWith(u8, name, ref_prefix)) name[ref_prefix.len..] else name;
    if (slug_mod.isSlug(bare)) return allocator.dupe(u8, bare) catch error.OutOfMemory;
    return slug_mod.make(allocator, bare);
}

/// One value out of `git config --get-regexp ^branch\.`, whose lines read
/// `branch.<name>.<key> <value>`.
fn configValue(settings: []const u8, branch: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, settings, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \r\n");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const full_key = line[0..space];
        if (!std.mem.startsWith(u8, full_key, "branch.")) continue;
        const rest = full_key["branch.".len..];
        if (!std.mem.startsWith(u8, rest, branch)) continue;
        const tail = rest[branch.len..];
        if (tail.len < 2 or tail[0] != '.') continue;
        if (!std.ascii.eqlIgnoreCase(tail[1..], key)) continue;
        const value = line[space + 1 ..];
        if (value.len > 0) return value;
    }
    return null;
}

pub fn newestAsideFirst(_: void, left: AsideSet, right: AsideSet) bool {
    if (left.created != right.created) return left.created > right.created;
    if (left.created_ns != right.created_ns) return left.created_ns > right.created_ns;
    // Of two with one time the order is the same each time: `ffa9c72-3`, `ffa9c72-2`, `ffa9c72`.
    if (left.id.len != right.id.len) return left.id.len > right.id.len;
    return std.mem.order(u8, left.id, right.id) == .gt;
}

/// The aside manifest: what was kept, where it came from and why.
fn writeManifest(json: *std.json.Stringify, set: AsideSet) !void {
    try json.beginObject();
    try json.objectField("zigame_aside");
    try json.write(@as(i64, 1));
    try json.objectField("id");
    try json.write(set.id);
    try json.objectField("reason");
    try json.write(set.reason);
    try json.objectField("target");
    try json.write(set.target);
    try json.objectField("from");
    try json.write(set.from);
    try json.objectField("created");
    try json.write(set.created);
    try json.objectField("created_ns");
    try json.write(set.created_ns);
    try json.objectField("files");
    try json.beginArray();
    for (set.files) |file| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("size");
        try json.write(file.size);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// Whether a path from a manifest stays inside the project: no absolute path,
/// no drive-relative path, no `..` component. The same rule `Project.resolve`
/// enforces, kept local so this module depends on nothing but git and std.
pub fn isSafeRelativePath(relative: []const u8) bool {
    if (relative.len == 0) return false;
    if (std.fs.path.isAbsolute(relative)) return false;
    if (relative.len >= 2 and relative[1] == ':') return false;
    var parts = std.mem.tokenizeAny(u8, relative, "/" ++ [_]u8{std.fs.path.sep});
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Are these two paths the same place? Git answers `rev-parse --show-toplevel`
/// with forward slashes whatever the platform, and Windows paths differ in case
/// without differing at all — a naive compare would refuse every project on
/// Windows, which is exactly the safety check we cannot afford to get wrong.
fn pathsEqual(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    const windows = @import("builtin").os.tag == .windows;
    for (left, right) |left_byte, right_byte| {
        const one = if (left_byte == '\\') '/' else if (windows) std.ascii.toLower(left_byte) else left_byte;
        const two = if (right_byte == '\\') '/' else if (windows) std.ascii.toLower(right_byte) else right_byte;
        if (one != two) return false;
    }
    return true;
}

test {
    _ = @import("history_tests.zig");
    // Reached only through `const scene_diff = @import(...)`, which does not
    // pull its test block in (AGENTS.md -> conventions): name it here.
    _ = @import("scene_diff.zig");
    // "What changed" in words, over a compare's answer (the editor's cards).
    _ = @import("change_summary.zig");
}
