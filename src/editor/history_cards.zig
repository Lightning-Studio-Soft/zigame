//! The checkpoint history as it appears **in the chat column** (docs/HISTORY.md
//! → "In the editor",
//! the plan).
//!
//! Everything here is **pure**: an `api.HistoryLog`, an `api.RollbackPlan`, an
//! `api.VersionList`, an `api.ForkList` or an `api.Comparison` in, owned strings
//! and plain structs out. No dvui, no `Session`, no git and no allocation while
//! drawing — `chat_pane.zig` rebuilds a `Model` only when
//! `Session.historyRevision()` moves, and borrows it every frame after that,
//! exactly the way it treats a `/test` card (`harness_cards.zig` is the shape
//! this file follows).
//!
//! Three rules the shapes encode:
//!
//! 1. **A destructive history call is never made without a card.** `Confirm` is
//!    the whole confirmation: it carries the five lists a `Plan` has, the two
//!    choices it may demand, and `ready()` — which is false until every demanded
//!    choice has been made. `choices()` is the only way the pane spells an
//!    `api.RollbackChoices`, so "the button was enabled" and "the op has what it
//!    needs" cannot drift apart.
//! 2. **One card shape serves four operations.** A rollback, a "return to
//!    latest", a fork switch and an aside restore all ask the same question —
//!    "these files change, these disappear, you have unsaved work; still?" — so
//!    they are one `Confirm` with an `Action`, not four cards.
//! 3. **A row knows where its thumbnail lives, not what is in it.** `thumb_path`
//!    is derived from the short sha; loading (and the placeholder when there is
//!    nothing to load) belongs to `history_thumbs.zig`, which is the only
//!    impure half of the feature.
const std = @import("std");
const api = @import("../ops/api.zig");
const history = @import("../history/history.zig");
const picture_files = @import("../history/picture_files.zig");
const written_over = @import("../history/written_over.zig");
const list_find = @import("list_find.zig");

const Allocator = std.mem.Allocator;

/// Checkpoints the strip shows beside Undo / Redo. Five chips is what fits
/// beside the two buttons in a 380-logical-pixel chat column.
pub const strip_rows: usize = 5;
/// Checkpoints one `ops.history` call reads for the model. The strip shows a
/// handful; the `/history` sheet scrolls the rest.
pub const list_limit: usize = 50;
/// File paths a row names before the rest become "+N more".
pub const max_files_named: usize = 3;
/// File paths one list of the confirmation card names before the rest become
/// "and N more". Deletions are the reason the card exists, so this is generous.
pub const max_confirm_files: usize = 12;
/// Rows the `/history` sheet draws at once: all it reads. It says so when there are
/// older ones (`Model.older`), for its search does not find those.
pub const max_sheet_rows: usize = list_limit;

/// Where a checkpoint's picture is, its size and how many are kept
/// (`history/picture_files.zig`).
pub const thumb_dir = picture_files.folder;
pub const thumb_width: u32 = picture_files.width;
pub const thumb_height: u32 = picture_files.height;
pub const max_thumbs: usize = picture_files.max_kept;

/// Longest caption a chip or a row shows before it is cut.
pub const max_caption: usize = 72;

// ─── One checkpoint, as a row ───────────────────────────────────────────────

/// What a row IS, as a person reads it.
///
/// Not `api.HistoryKind` alone: **an undo and a redo are the same kind of
/// commit** — a `Revert "â¦"` and a `Reapply "â¦"` are both `.undo` — and only
/// the DIRECTION tells them apart (`history.kindWord` makes the same
/// distinction for `zigame history`). Reading the kind alone put the undo icon
/// and the word "Undo" on every Reapply chip in the strip.
pub const RowKind = enum {
    agent_turn,
    direct_edit,
    rollback,
    restore,
    undo,
    /// An undo that was itself undone: `Reapply "â¦"`, the redo.
    redo,
    /// A lane merged back (`merge: <lane>: …`): one checkpoint, so Undo
    /// takes the whole merge back. `Row.lane` names the lane.
    merge,
    /// An upgrade taken (`upgrade: 1.0.0 → 1.1.0`): one checkpoint, so Undo
    /// brings back the files and the old engine.
    upgrade,
    version,
    fork_point,
    other,
};

/// The kind a row wears, from the commit's kind and which way it moves the
/// project. Pure and tested: the strip's icon, the sheet's icon and the
/// filter's word all read it, so they cannot disagree.
pub fn rowKind(kind: api.HistoryKind, direction: api.HistoryDirection) RowKind {
    if (kind == .undo and direction == .applies) return .redo;
    return switch (kind) {
        .agent_turn => .agent_turn,
        .direct_edit => .direct_edit,
        .rollback => .rollback,
        .restore => .restore,
        .undo => .undo,
        .merge => .merge,
        .upgrade => .upgrade,
        .version => .version,
        .fork_point => .fork_point,
        .other => .other,
    };
}

/// What a kind is called in the editor. The `history` model's own words are
/// enum tags (`agent_turn`); these are what a person reads.
pub fn kindLabel(kind: RowKind) []const u8 {
    return switch (kind) {
        .agent_turn => "Agent turn",
        .direct_edit => "Your edit",
        .rollback => "Rollback",
        .restore => "Restored files",
        .undo => "Undo",
        .redo => "Redo",
        .merge => "Merge",
        .upgrade => "Upgrade",
        .version => "Version",
        .fork_point => "Fork point",
        .other => "Commit",
    };
}

/// One checkpoint as the strip and the `/history` sheet draw it.
pub const Row = struct {
    /// Full sha — what `planRollback`, `saveVersion` and `fork` take.
    id: []const u8,
    /// The seven characters every row shows instead of the sha.
    short: []const u8,
    kind: RowKind,
    /// The subject with its prefix removed, cut to `max_caption`. A merge's
    /// starts with its lane: `fox-pack: make the pack smaller`.
    caption: []const u8,
    /// The lane a `merge: ` checkpoint brought back, or an undo or redo of one
    /// took back or put back (`history.mergeOf`); "" for every other row.
    lane: []const u8 = "",
    /// "3 files" / "1 file" / "" when the commit touched none.
    files_text: []const u8,
    /// "scripts/spin.lua, scenes/main.json +1 more", or "".
    files_detail: []const u8,
    file_count: u32,
    /// This commit is HEAD.
    is_head: bool,
    /// This is the checkpoint the working tree actually holds — the one the
    /// strip marks. Equal to HEAD unless HEAD is a rollback.
    is_current: bool,
    /// Rolled back past: the row is greyed and "Return to latest" is offered.
    newer_than_current: bool,
    /// `v/<slug>` tags on this commit (slugs, no namespace).
    versions: []const []const u8,
    /// `fork/<slug>` branch tips here.
    forks: []const []const u8,
    /// "just now", "4 min ago", "3 h ago", "2 d ago".
    when: []const u8,
    /// `.zigame/thumbs/<short>.png` — project-relative, always spelled, even
    /// when no file is there (the card draws a placeholder then).
    thumb_path: []const u8,
    /// The `Was-Head:` trailer, when this is a rollback commit: where the line
    /// was before it. `Model.returnTarget` reads it.
    was_head: ?[]const u8,
};

/// The whole history as one model. Rows are **newest first**, exactly as
/// `ops.history` answers; `strip_indices` walks the newest few oldest-first,
/// which is the direction a strip reads.
pub const Model = struct {
    rows: []const Row = &.{},
    /// There are checkpoints before the last of `rows`, which nothing here lists.
    older: bool = false,
    /// Indices into `rows`, oldest first: the strip's chips.
    strip_indices: []const usize = &.{},
    head: []const u8 = "",
    /// The checkpoint the tree is in (HEAD, or what a rollback restored).
    effective_head: []const u8 = "",
    branch: []const u8 = "",
    /// Empty in the editor: the strip lists with `.main_line = false`, because
    /// nothing it draws needs the main line and reading it is a `git` process.
    main_line: []const u8 = "",
    /// Some checkpoint is newer than the tree: **Return to latest** applies.
    rolled_back: bool = false,
    /// The caption of the checkpoint the tree is in, for the agent's context
    /// line and the strip's tooltip.
    current_caption: []const u8 = "",
    /// The caption HEAD's rollback commit carries, when HEAD is one.
    head_caption: []const u8 = "",
    /// HEAD's commit subject **as committed**, prefix and all.
    head_subject: []const u8 = "",
    /// **Where Undo and Redo point** — `api.historyStack` over this log's
    /// subjects, newest first, which is the very reading `Ctrl+Z` and `Ctrl+Y`
    /// use, so a disabled button and a refused key can never disagree.
    ///
    /// ⚠ Reading HEAD's subject alone (`Session.commitDirection`) was enough
    /// while undo only touched HEAD and is not any more: after one undo HEAD is
    /// a `Revert "…"`, so the button greyed out while the key went on working
    /// down the run (docs/HISTORY.md → "Undo and redo is a stack").
    stack: api.HistoryStack = .{},

    /// The row Undo would revert, if the log holds it.
    pub fn undoRow(self: *const Model) ?*const Row {
        const index = self.stack.undo orelse return null;
        if (index >= self.rows.len) return null;
        return &self.rows[index];
    }

    /// The row Redo would put back, if the log holds it.
    pub fn redoRow(self: *const Model) ?*const Row {
        const index = self.stack.redo orelse return null;
        if (index >= self.rows.len) return null;
        return &self.rows[index];
    }

    /// The row with this id (full or short), if it is in the list.
    pub fn find(self: *const Model, id: []const u8) ?*const Row {
        if (id.len == 0) return null;
        for (self.rows) |*row| {
            if (std.mem.startsWith(u8, row.id, id)) return row;
        }
        return null;
    }

    /// The checkpoint the tree is in, if it is in the list.
    pub fn currentRow(self: *const Model) ?*const Row {
        for (self.rows) |*row| {
            if (row.is_current) return row;
        }
        return null;
    }

    /// True when the history has nothing to show (a project whose first commit
    /// has not happened, or a `git` that refused).
    pub fn isEmpty(self: *const Model) bool {
        return self.rows.len == 0;
    }

    /// What **Return to latest** would move to: the checkpoint the FIRST
    /// rollback left behind. Null when nothing is newer than the tree, when
    /// HEAD is not a rollback, or when the run carries no `Was-Head:` trailer.
    ///
    /// The walk mirrors `History.returnToLatest` exactly — the run of rollback
    /// commits at HEAD, the OLDEST one's trailer — because the card must plan
    /// against the checkpoint the op will actually pick. Rolling back twice
    /// and then returning lands on the newest checkpoint, not on the first
    /// rollback.
    ///
    /// The `rolled_back` gate is what keeps it honest **after** a return:
    /// `returnToLatest` is itself a rollback commit, so HEAD is still one and
    /// the walk still finds a trailer — but nothing is newer than the tree any
    /// more, and offering to "return" to the rollback the return replaced is a
    /// loop. One predicate decides both the button and its target.
    pub fn returnTarget(self: *const Model) ?[]const u8 {
        if (!self.rolled_back) return null;
        if (self.rows.len == 0 or self.rows[0].kind != .rollback) return null;
        var latest: ?[]const u8 = null;
        var index: usize = 0;
        while (index < self.rows.len and self.rows[index].kind == .rollback) : (index += 1) {
            if (self.rows[index].was_head) |sha| latest = sha;
        }
        return latest;
    }
};

/// The one line the agent's turn context carries about where the project
/// stands: the checkpoint the tree is
/// in and, when the person has rolled back, that they have — so "undo that"
/// and "put it back" mean something without a tool call.
pub fn writeContextLine(writer: *std.Io.Writer, model: *const Model) std.Io.Writer.Error!void {
    const current = model.currentRow() orelse return;
    try writer.print("at checkpoint {s} \"{s}\"", .{ current.short, current.caption });
    if (!model.rolled_back) {
        try writer.writeByte('\n');
        return;
    }
    var newer: usize = 0;
    for (model.rows) |row| {
        if (row.newer_than_current) newer += 1;
    }
    try writer.print(" — rolled back to it; {d} newer checkpoint{s} still in the history\n", .{
        newer,
        if (newer == 1) "" else "s",
    });
}

/// Build the model from a `history` answer. Every string is copied into
/// `arena`, so the caller may free the `HistoryLog` immediately.
/// `now_seconds` is the wall clock the relative times are measured against.
pub fn build(arena: Allocator, log: api.HistoryLog, now_seconds: i64) Allocator.Error!Model {
    const rows = try arena.alloc(Row, log.checkpoints.len);
    var rolled_back = false;
    var current_caption: []const u8 = "";
    var head_caption: []const u8 = "";
    var head_subject: []const u8 = "";
    for (log.checkpoints, rows) |checkpoint, *row| {
        const short = try arena.dupe(u8, checkpoint.shortId());
        const is_current = log.effective_head.len > 0 and std.mem.eql(u8, checkpoint.id, log.effective_head);
        if (checkpoint.newer_than_current) rolled_back = true;
        row.* = .{
            .id = try arena.dupe(u8, checkpoint.id),
            .short = short,
            .kind = rowKind(checkpoint.kind, checkpoint.direction),
            .caption = try arena.dupe(u8, clip(checkpoint.caption, max_caption)),
            .lane = if (history.mergeOf(checkpoint.subject)) |merged| try arena.dupe(u8, merged.lane) else "",
            .files_text = try filesText(arena, checkpoint),
            .files_detail = try filesDetail(arena, checkpoint),
            .file_count = @intCast(checkpoint.files.len),
            .is_head = checkpoint.is_head,
            .is_current = is_current,
            .newer_than_current = checkpoint.newer_than_current,
            .versions = try dupeList(arena, checkpoint.versions),
            .forks = try dupeList(arena, checkpoint.forks),
            .when = try relativeText(arena, now_seconds, checkpoint.timestamp),
            .thumb_path = try std.fmt.allocPrint(arena, thumb_dir ++ "/{s}.png", .{short}),
            .was_head = if (checkpoint.was_head) |sha| try arena.dupe(u8, sha) else null,
        };
        if (is_current) current_caption = row.caption;
        if (checkpoint.is_head) {
            head_caption = row.caption;
            head_subject = try arena.dupe(u8, checkpoint.subject);
        }
    }

    // The stack, over the subjects git actually wrote, newest first.
    const subjects = try arena.alloc([]const u8, log.checkpoints.len);
    for (log.checkpoints, subjects) |checkpoint, *subject| subject.* = checkpoint.stackSubject();

    const shown = @min(rows.len, strip_rows);
    const strip = try arena.alloc(usize, shown);
    // `rows` is newest first; a strip reads left to right in time, so the
    // newest `shown` are walked backwards into it.
    for (strip, 0..) |*slot, offset| slot.* = shown - 1 - offset;

    return .{
        .rows = rows,
        .strip_indices = strip,
        .head = try arena.dupe(u8, log.head),
        .effective_head = try arena.dupe(u8, log.effective_head),
        .branch = try arena.dupe(u8, log.branch),
        .main_line = try arena.dupe(u8, log.main_line),
        .rolled_back = rolled_back,
        .current_caption = current_caption,
        .head_caption = head_caption,
        .head_subject = head_subject,
        .stack = api.historyStack(subjects),
    };
}

/// What Undo takes back, as its tooltip names it: `the merge of fox-pack` for
/// a merge (one checkpoint, however many files the lane brought), the
/// caption in quotes for any other. Written into `buffer`.
pub fn undoWhat(row: *const Row, buffer: []u8) []const u8 {
    if (row.kind == .merge and row.lane.len > 0) return std.fmt.bufPrint(buffer, "the merge of {s}", .{row.lane}) catch "the merge";
    return std.fmt.bufPrint(buffer, "\"{s}\"", .{row.caption}) catch row.caption;
}

/// The rows that have every word of `query` in their caption, short id, kind,
/// lane, file paths, version or fork names, newest first, into `out`: a history
/// keeps its order whatever is searched for. Returns how many were written; an
/// empty query matches everything.
pub fn filter(model: *const Model, query: []const u8, out: []usize) usize {
    var count: usize = 0;
    for (model.rows, 0..) |row, index| {
        if (count == out.len) break;
        if (!rowMatches(row, query)) continue;
        out[count] = index;
        count += 1;
    }
    return count;
}

fn rowMatches(row: Row, query: []const u8) bool {
    return list_find.foundIn(query, &.{ &.{ row.caption, row.short, kindLabel(row.kind), row.lane, row.files_detail }, row.versions, row.forks });
}

fn filesText(arena: Allocator, checkpoint: api.Checkpoint) Allocator.Error![]const u8 {
    if (checkpoint.files.len == 0) return "";
    return std.fmt.allocPrint(arena, "{d} file{s}", .{
        checkpoint.files.len,
        if (checkpoint.files.len == 1) "" else "s",
    });
}

fn filesDetail(arena: Allocator, checkpoint: api.Checkpoint) Allocator.Error![]const u8 {
    if (checkpoint.files.len == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    const named = @min(checkpoint.files.len, max_files_named);
    for (checkpoint.files[0..named], 0..) |change, index| {
        if (index > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
        out.writer.writeAll(change.path) catch return error.OutOfMemory;
    }
    if (checkpoint.files.len > named) {
        out.writer.print(" +{d} more", .{checkpoint.files.len - named}) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn dupeList(arena: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.alloc([]const u8, items.len);
    for (items, copy) |item, *slot| slot.* = try arena.dupe(u8, item);
    return copy;
}

fn relativeText(arena: Allocator, now_seconds: i64, timestamp: i64) Allocator.Error![]const u8 {
    var buffer: [24]u8 = undefined;
    return arena.dupe(u8, writeRelativeTime(&buffer, now_seconds, timestamp));
}

/// "just now" / "4 min ago" / "3 h ago" / "2 d ago" / "in a moment" for a
/// clock that ran backwards. Never allocates; never fails.
pub fn writeRelativeTime(buffer: []u8, now_seconds: i64, timestamp: i64) []const u8 {
    const delta = now_seconds - timestamp;
    if (delta < 0) return "just now";
    // ⚠ `{d}` on a SIGNED integer prints a leading `+` on this Zig master, so
    // every number below is widened to `u64` before it reaches a format site.
    const seconds: u64 = @intCast(delta);
    if (seconds < 60) return "just now";
    if (seconds < 3600) return std.fmt.bufPrint(buffer, "{d} min ago", .{seconds / 60}) catch "recently";
    if (seconds < 86_400) return std.fmt.bufPrint(buffer, "{d} h ago", .{seconds / 3600}) catch "today";
    if (seconds < 86_400 * 30) return std.fmt.bufPrint(buffer, "{d} d ago", .{seconds / 86_400}) catch "a while ago";
    return std.fmt.bufPrint(buffer, "{d} w ago", .{seconds / (86_400 * 7)}) catch "a while ago";
}

/// `.zigame/thumbs/<short>.png` into `buffer`; a full sha and its short form
/// name the same file.
pub const thumbPath = picture_files.path;
/// How many of the oldest thumbnails to remove when `count` are on disk.
pub const pruneCount = picture_files.extra;

// ─── The confirmation card ──────────────────────────────────────────────────

/// What a confirmation card is about. The first four rewrite the working tree, are
/// the person's own action, and none of them is an MCP tool
/// (docs/HISTORY.md → "Which capabilities may be agent tools").
pub const Action = enum {
    /// `ops.rollback` — restore an older checkpoint's tree as a new commit.
    rollback,
    /// `ops.returnToLatest` — roll forward to what the first rollback left.
    return_to_latest,
    /// `ops.switchTo` — check a fork out.
    switch_fork,
    /// `ops.restoreAside` — put a kept-aside set back.
    restore_aside,
    /// `ops.deleteAside` — delete a kept-aside set for good.
    delete_aside,
};

/// The card `planRollback` / `planSwitch` produce, and the two answers it
/// collects. Nothing here touches the project: it is what the person reads
/// before anything happens.
pub const Confirm = struct {
    pub const Totals = struct { modified: usize = 0, deleted: usize = 0, restored: usize = 0, dirty: usize = 0, written_over: usize = 0, saved_first: usize = 0 };

    action: Action,
    /// What the operation takes: a full sha, a fork branch or an aside set id.
    target: []const u8,
    /// The seven-character form, for the headline and the log.
    target_short: []const u8,
    target_caption: []const u8,
    /// The caption of where the tree is now.
    current_caption: []const u8,
    /// "Roll back to \"add an enemy sphere\"".
    headline: []const u8,
    /// "3 files change · 1 comes back" — never mentions deletions, which get
    /// their own named list and their own choice.
    counts_text: []const u8,
    modified: []const []const u8,
    /// **These get deleted** unless they are kept aside. Always named.
    deleted: []const []const u8,
    restored: []const []const u8,
    /// Tracked files with uncommitted changes the operation would overwrite.
    dirty: []const []const u8,
    /// How much of them Discard keeps aside: "1.2 kB".
    dirty_size: []const u8 = "",
    /// Files that no checkpoint holds, where one that comes back goes: kept aside.
    written_over: []const []const u8 = &.{},
    written_over_size: []const u8 = "",
    /// Those of them that "Save first" takes into its checkpoint instead, and the others.
    saved_first: []const []const u8 = &.{},
    saved_first_size: []const u8 = "",
    others_over: []const []const u8 = &.{},
    others_over_size: []const u8 = "",
    /// How many each list has: they name `max_confirm_files` at most.
    totals: Totals = .{},
    /// Untracked files that stay as they are. A count, not a list.
    untracked: u32,
    /// The plan demanded **Delete N files · Keep them aside · Cancel**.
    needs_deleted: bool,
    /// The plan demanded **Save first · Discard · Cancel**.
    needs_dirty: bool,
    /// What the person picked, null until they do.
    deleted_choice: ?api.DeletedChoice = null,
    dirty_choice: ?api.DirtyChoice = null,
    /// The card has been answered (confirmed or cancelled); it draws inert.
    answered: bool = false,
    /// The last attempt was refused because the game is playing: the card
    /// shows the reason and a Stop button (`api.HistoryError.PlayInProgress`).
    playing: bool = false,
    /// A refusal to show under the buttons ("" when there is none).
    problem: []const u8 = "",

    /// True when every choice the plan demanded has been made, so the action
    /// button may be pressed. **The single source of "is this allowed yet".**
    pub fn ready(self: *const Confirm) bool {
        if (self.needs_deleted and self.deleted_choice == null) return false;
        if (self.needs_dirty and self.dirty_choice == null) return false;
        return true;
    }

    /// The answers, in the shape `rollback` / `switchTo` take. Choices the
    /// plan did not demand stay null, so a tree that changed under the card is
    /// still refused by the op rather than acted on with a stale answer.
    pub fn choices(self: *const Confirm) api.RollbackChoices {
        return .{ .deleted = self.deleted_choice, .dirty = self.dirty_choice };
    }

    /// The word on the confirming button.
    pub fn actionLabel(self: *const Confirm) []const u8 {
        return switch (self.action) {
            .rollback => "Roll back",
            .return_to_latest => "Return to latest",
            .switch_fork => "Switch",
            .restore_aside => "Restore",
            .delete_aside => "Delete",
        };
    }

    /// Files of one list, how many there are of them all, and how much they take.
    pub const Listed = struct { names: []const []const u8 = &.{}, count: usize = 0, size: []const u8 = "" };

    /// What is kept aside with the choice that was made.
    pub fn keptAside(self: *const Confirm) Listed {
        if (self.goIn().count == 0) return .{ .names = self.written_over, .count = self.totals.written_over, .size = self.written_over_size };
        return .{ .names = self.others_over, .count = self.totals.written_over - self.totals.saved_first, .size = self.others_over_size };
    }

    /// The new files that go into the checkpoint of "Save first" with the edits.
    pub fn goIn(self: *const Confirm) Listed {
        if (self.dirty_choice != .save_first) return .{};
        return .{ .names = self.saved_first, .count = self.totals.saved_first, .size = self.saved_first_size };
    }

    /// Nothing would change: the tree already is the target's.
    pub fn isNoop(self: *const Confirm) bool {
        return self.modified.len == 0 and self.deleted.len == 0 and self.restored.len == 0;
    }
};

/// Build the card from a plan. `target` is what the op takes — the checkpoint
/// id for a rollback, the fork name for a switch. Strings are copied into
/// `arena`.
pub fn buildConfirm(arena: Allocator, plan: api.RollbackPlan, action: Action, target: []const u8) Allocator.Error!Confirm {
    const short = shortOf(plan.target);
    const caption = clip(plan.target_caption, max_caption);
    return .{
        .action = action,
        .target = try arena.dupe(u8, if (target.len > 0) target else plan.target),
        .target_short = try arena.dupe(u8, short),
        .target_caption = try arena.dupe(u8, caption),
        .current_caption = try arena.dupe(u8, clip(plan.current_caption, max_caption)),
        .headline = try headlineText(arena, action, short, caption, target),
        .counts_text = try countsText(arena, plan),
        .modified = try dupeList(arena, cut(plan.modified)),
        .deleted = try dupeList(arena, cut(plan.deleted)),
        .restored = try dupeList(arena, cut(plan.restored)),
        .dirty = try dupeList(arena, cut(plan.dirty)),
        .dirty_size = try sizeOf(arena, plan.dirty_bytes),
        .written_over = try dupeList(arena, cut(plan.written_over)),
        .written_over_size = try sizeOf(arena, plan.written_over_bytes),
        .saved_first = try dupeList(arena, cut(plan.saved_first)),
        .saved_first_size = try sizeOf(arena, plan.saved_first_bytes),
        .others_over = try dupeList(arena, try others(arena, plan.written_over, plan.saved_first)),
        .others_over_size = try sizeOf(arena, plan.written_over_bytes -| plan.saved_first_bytes),
        .totals = .{ .modified = plan.modified.len, .deleted = plan.deleted.len, .restored = plan.restored.len, .dirty = plan.dirty.len, .written_over = plan.written_over.len, .saved_first = plan.saved_first.len },
        .untracked = @intCast(plan.untracked.len),
        .needs_deleted = plan.needsDeletedChoice(),
        .needs_dirty = plan.needsDirtyChoice(),
    };
}

/// The first of `files` that are not in `some`, a part of them in the same order.
fn others(arena: Allocator, files: []const []const u8, some: []const []const u8) Allocator.Error![]const []const u8 {
    var rest: std.ArrayList([]const u8) = .empty;
    var next: usize = 0;
    for (files) |file| {
        if (rest.items.len == max_confirm_files) break;
        if (next < some.len and std.mem.eql(u8, some[next], file)) next += 1 else try rest.append(arena, file);
    }
    return rest.items;
}

fn sizeOf(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    var buffer: [32]u8 = undefined;
    return arena.dupe(u8, writeSize(&buffer, bytes));
}

/// The same card for a kept-aside set, which has no `Plan`: restoring only
/// ever puts files back, so it asks nothing and shows what would return.
/// Deleting one shows what would go.
pub fn buildAsideConfirm(arena: Allocator, set: api.AsideSet, action: Action) Allocator.Error!Confirm {
    const paths = try arena.alloc([]const u8, @min(set.files.len, max_confirm_files));
    for (set.files[0..paths.len], paths) |file, *slot| slot.* = try arena.dupe(u8, file.path);
    if (action == .delete_aside) {
        var size: [32]u8 = undefined;
        const in_none = std.mem.eql(u8, set.reason, written_over.reason_over) or std.mem.eql(u8, set.reason, written_over.reason_discarded);
        return .{
            .action = .delete_aside,
            .target = try arena.dupe(u8, set.id),
            .target_short = try arena.dupe(u8, set.id),
            .target_caption = try arena.dupe(u8, set.reason),
            .current_caption = "",
            .headline = try std.fmt.allocPrint(arena, "Delete {s} kept aside as {s}", .{ writeSize(&size, set.bytes()), set.id }),
            .counts_text = if (in_none) "In no checkpoint as they are here: this can't be undone" else "This can't be undone. No checkpoint changes.",
            .modified = &.{},
            .deleted = paths,
            .restored = &.{},
            .dirty = &.{},
            .totals = .{ .deleted = set.files.len },
            .untracked = 0,
            .needs_deleted = false,
            .needs_dirty = false,
        };
    }
    return .{
        .action = .restore_aside,
        .target = try arena.dupe(u8, set.id),
        .target_short = try arena.dupe(u8, set.id),
        .target_caption = try arena.dupe(u8, set.reason),
        .current_caption = "",
        .headline = try std.fmt.allocPrint(arena, "Restore {d} file{s} kept aside from {s}", .{
            set.files.len,
            if (set.files.len == 1) "" else "s",
            set.id,
        }),
        .counts_text = try std.fmt.allocPrint(arena, "{d} file{s} come{s} back", .{
            set.files.len,
            if (set.files.len == 1) "" else "s",
            if (set.files.len == 1) "s" else "",
        }),
        .modified = &.{},
        .deleted = &.{},
        .restored = paths,
        .totals = .{ .restored = set.files.len },
        .dirty = &.{},
        .untracked = 0,
        .needs_deleted = false,
        .needs_dirty = false,
    };
}

/// **What was kept aside, at the end of the line that says it is done**, or "":
/// **the editor's own door** — /history lists the set with Restore — never
/// the command line (the clean-account live gate, `48-rolled-back.png`,
/// sent a non-developer to `zigame aside restore`; that form is in
/// docs/HISTORY.md for the person who wants it).
pub const AsideNote = struct {
    /// The files that it deleted are, as the person chose.
    deleted: bool = false,
    /// What nobody chose to lose: `UndoResult.aside.note`, `RollbackResult.kept`.
    note: []const u8 = "",

    pub fn format(self: AsideNote, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.note.len > 0) try writer.print(" · {s}", .{self.note});
        if (self.deleted or self.note.len > 0) try writer.writeAll(" · files kept aside: open /history and press Restore on the kept-aside row to put them back");
    }
};

fn cut(list: []const []const u8) []const []const u8 {
    return list[0..@min(list.len, max_confirm_files)];
}

fn shortOf(sha: []const u8) []const u8 {
    return sha[0..@min(7, sha.len)];
}

fn headlineText(arena: Allocator, action: Action, short: []const u8, caption: []const u8, target: []const u8) Allocator.Error![]const u8 {
    return switch (action) {
        .rollback => std.fmt.allocPrint(arena, "Roll back to {s} \"{s}\"", .{ short, caption }),
        .return_to_latest => std.fmt.allocPrint(arena, "Return to the latest checkpoint, {s} \"{s}\"", .{ short, caption }),
        .switch_fork => std.fmt.allocPrint(arena, "Switch to the fork \"{s}\"", .{if (target.len > 0) target else caption}),
        .restore_aside => std.fmt.allocPrint(arena, "Restore the files kept aside as {s}", .{target}),
        .delete_aside => std.fmt.allocPrint(arena, "Delete the files kept aside as {s}", .{target}),
    };
}

fn countsText(arena: Allocator, plan: api.RollbackPlan) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    writeCounts(&out.writer, plan) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// "3 files change · 1 comes back · 2 new files (kept)". Deletions and unsaved
/// edits are deliberately absent: each has its own named list and its own
/// question, and folding them into a count line is how a person clicks past
/// them.
pub fn writeCounts(writer: *std.Io.Writer, plan: api.RollbackPlan) std.Io.Writer.Error!void {
    var any = false;
    if (plan.modified.len > 0) {
        try writer.print("{d} file{s} change", .{ plan.modified.len, if (plan.modified.len == 1) "" else "s" });
        any = true;
    }
    if (plan.restored.len > 0) {
        if (any) try writer.writeAll(" · ");
        try writer.print("{d} come{s} back", .{ plan.restored.len, if (plan.restored.len == 1) "s" else "" });
        any = true;
    }
    if (plan.untracked.len > 0) {
        if (any) try writer.writeAll(" · ");
        try writer.print("{d} new file{s} (kept)", .{ plan.untracked.len, if (plan.untracked.len == 1) "" else "s" });
        any = true;
    }
    if (!any) try writer.writeAll("nothing would change");
}

// ─── Versions and forks ─────────────────────────────────────────────────────

/// One named version in the picker.
pub const VersionRow = struct {
    slug: []const u8,
    /// The human name as it was typed.
    name: []const u8,
    /// Full sha of the checkpoint it names.
    commit: []const u8,
    commit_short: []const u8,
    /// That checkpoint's caption.
    caption: []const u8,
    when: []const u8,
};

/// One fork in the picker.
pub const ForkRow = struct {
    slug: []const u8,
    name: []const u8,
    /// `fork/<slug>` — what `switchTo` and `makeMainLine` take.
    branch: []const u8,
    tip: []const u8,
    tip_short: []const u8,
    tip_caption: []const u8,
    ahead: u32,
    behind: u32,
    /// "3 ahead · 1 behind", "up to date", "3 ahead".
    ahead_behind: []const u8,
    is_current: bool,
    when: []const u8,
    /// The lane it was kept from ("" for the person's own fork): such a
    /// fork is held to the kept-copies limit (`lanes/keep.zig`).
    lane: []const u8 = "",
    /// The remote it was uploaded to ("" when it was not).
    uploaded: []const u8 = "",
};

/// Build the version rows (newest tag first, as `listVersions` answers).
pub fn buildVersions(arena: Allocator, list: api.VersionList, now_seconds: i64) Allocator.Error![]const VersionRow {
    const rows = try arena.alloc(VersionRow, list.items.len);
    for (list.items, rows) |version, *row| {
        row.* = .{
            .slug = try arena.dupe(u8, version.slug),
            .name = try arena.dupe(u8, version.name),
            .commit = try arena.dupe(u8, version.commit),
            .commit_short = try arena.dupe(u8, shortOf(version.commit)),
            .caption = try arena.dupe(u8, clip(version.caption, max_caption)),
            .when = try relativeText(arena, now_seconds, version.created),
        };
    }
    return rows;
}

/// Build the fork rows, with the ahead/behind line already written.
pub fn buildForks(arena: Allocator, list: api.ForkList, now_seconds: i64) Allocator.Error![]const ForkRow {
    const rows = try arena.alloc(ForkRow, list.items.len);
    for (list.items, rows) |entry, *row| {
        row.* = .{
            .slug = try arena.dupe(u8, entry.slug),
            .name = try arena.dupe(u8, entry.name),
            .branch = try arena.dupe(u8, entry.branch),
            .tip = try arena.dupe(u8, entry.tip),
            .tip_short = try arena.dupe(u8, shortOf(entry.tip)),
            .tip_caption = try arena.dupe(u8, clip(entry.tip_caption, max_caption)),
            .ahead = entry.ahead,
            .behind = entry.behind,
            .ahead_behind = try aheadBehindText(arena, entry.ahead, entry.behind),
            .is_current = entry.is_current,
            .when = try relativeText(arena, now_seconds, entry.created),
            .lane = try arena.dupe(u8, entry.lane),
            .uploaded = try arena.dupe(u8, entry.uploaded),
        };
    }
    return rows;
}

fn aheadBehindText(arena: Allocator, ahead: u32, behind: u32) Allocator.Error![]const u8 {
    if (ahead == 0 and behind == 0) return arena.dupe(u8, "up to date");
    if (behind == 0) return std.fmt.allocPrint(arena, "{d} ahead", .{ahead});
    if (ahead == 0) return std.fmt.allocPrint(arena, "{d} behind", .{behind});
    return std.fmt.allocPrint(arena, "{d} ahead · {d} behind", .{ ahead, behind });
}

/// One set of files a rollback or a switch kept instead of deleting.
pub const AsideRow = struct {
    /// The folder name under `.zigame/aside/` — what `restoreAside` takes.
    id: []const u8,
    /// `rollback`, `switch`, `written over` or `discarded`.
    reason: []const u8,
    /// "2 files kept from a rollback".
    summary: []const u8,
    /// What it takes on the disk: "1.4 GB".
    size: []const u8 = "",
    /// "scripts/spin.lua, assets/enemy.png".
    files: []const u8,
    /// Every file of the set, for the search: `files` names the first of them.
    paths: []const []const u8 = &.{},
    when: []const u8,
};

/// Whether every word of `query` is in a kept-aside set's row or in the path of any
/// file it holds.
pub fn asideMatches(row: AsideRow, query: []const u8) bool {
    return list_find.foundIn(query, &.{ &.{ row.summary, row.id }, row.paths });
}

/// Build the kept-aside rows, newest set first.
pub fn buildAside(arena: Allocator, list: api.AsideList, now_seconds: i64) Allocator.Error![]const AsideRow {
    const rows = try arena.alloc(AsideRow, list.items.len);
    for (list.items, rows) |set, *row| {
        var names: std.Io.Writer.Allocating = .init(arena);
        errdefer names.deinit();
        const named = @min(set.files.len, max_files_named);
        for (set.files[0..named], 0..) |file, index| {
            if (index > 0) names.writer.writeAll(", ") catch return error.OutOfMemory;
            names.writer.writeAll(file.path) catch return error.OutOfMemory;
        }
        if (set.files.len > named) {
            names.writer.print(" +{d} more", .{set.files.len - named}) catch return error.OutOfMemory;
        }
        const paths = try arena.alloc([]const u8, set.files.len);
        for (set.files, paths) |file, *path| path.* = try arena.dupe(u8, file.path);
        row.* = .{
            .id = try arena.dupe(u8, set.id),
            .paths = paths,
            .reason = try arena.dupe(u8, set.reason),
            .summary = try asideSummary(arena, set),
            .size = try sizeOf(arena, set.bytes()),
            .files = try names.toOwnedSlice(),
            .when = try relativeText(arena, now_seconds, set.created),
        };
    }
    return rows;
}

/// "3 sets kept aside: 1.4 GB. They stay until you restore or delete them.", or "" for
/// one, whose row says what it takes.
pub fn asideTotal(arena: Allocator, list: api.AsideList) Allocator.Error![]const u8 {
    if (list.items.len < 2) return "";
    var size: [32]u8 = undefined;
    return std.fmt.allocPrint(arena, "{d} sets kept aside: {s}. They stay until you restore or delete them.", .{ list.items.len, writeSize(&size, list.bytes()) });
}

/// "2 files kept from a rollback", "1 file that was in no checkpoint".
fn asideSummary(arena: Allocator, set: api.AsideSet) Allocator.Error![]const u8 {
    const one = set.files.len == 1;
    const files = if (one) "file" else "files";
    if (std.mem.eql(u8, set.reason, written_over.reason_over)) return std.fmt.allocPrint(arena, "{d} {s} that {s} in no checkpoint", .{ set.files.len, files, if (one) "was" else "were" });
    if (std.mem.eql(u8, set.reason, written_over.reason_discarded)) return std.fmt.allocPrint(arena, "{d} {s} with changes you discarded", .{ set.files.len, files });
    return std.fmt.allocPrint(arena, "{d} {s} kept from a {s}", .{ set.files.len, files, set.reason });
}

/// The name **Save version** starts with: the checkpoint's own caption, cut to
/// something a tag message wants. Pressing Enter straight away is a complete
/// action; typing over it is the slow path.
pub fn defaultVersionName(buffer: []u8, caption: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, caption, " \t\r\n");
    if (trimmed.len == 0) return "";
    const wanted = clip(trimmed, @min(buffer.len - 1, 48));
    @memcpy(buffer[0..wanted.len], wanted);
    buffer[wanted.len] = 0;
    return buffer[0..wanted.len];
}

// ─── Compare ────────────────────────────────────────────────────────────────

/// One file's difference, with both sizes already written.
pub const FileRow = struct {
    path: []const u8,
    change: api.FileDiff.Change,
    /// "1.2 kB → 1.4 kB", "→ 840 B", "312 B →".
    sizes: []const u8,
};

/// One entity field that differs, with the values as the scene file spells
/// them.
pub const FieldRow = struct {
    /// "Enemy · Transform.position" — the entity and where in it.
    where: []const u8,
    /// "[0, 2.6, 6.5] → [0, 4, 9]".
    change: []const u8,
};

/// One scene file's entity-level difference.
pub const SceneRows = struct {
    path: []const u8,
    /// "+1 entity, -0, 2 changed".
    headline: []const u8,
    /// "Enemy · 4" per entity, added then removed.
    added: []const []const u8,
    removed: []const []const u8,
    fields: []const FieldRow,
    /// Why there is no entity diff (a side that did not parse), or "".
    note: []const u8,
};

/// `compare`'s answer as one card.
pub const ComparisonCard = struct {
    a_short: []const u8,
    b_short: []const u8,
    a_caption: []const u8,
    b_caption: []const u8,
    /// "ffa9c72 \"add a crate\" → d0228f2 \"add an enemy\"".
    headline: []const u8,
    /// "2 files changed · 1 added".
    summary: []const u8,
    files: []const FileRow,
    scenes: []const SceneRows,
    /// Nothing differs at all.
    identical: bool,
};

/// Rows a compare card shows per list before the rest are dropped: a diff a
/// person cannot read is not evidence, and the CLI prints the whole thing.
pub const max_compare_rows: usize = 24;

/// Build the compare card. Strings are copied into `arena`.
pub fn buildComparison(arena: Allocator, comparison: api.Comparison) Allocator.Error!ComparisonCard {
    const file_count = @min(comparison.files.len, max_compare_rows);
    const files = try arena.alloc(FileRow, file_count);
    for (comparison.files[0..file_count], files) |diff, *row| {
        row.* = .{
            .path = try arena.dupe(u8, diff.path),
            .change = diff.change,
            .sizes = try sizesText(arena, diff),
        };
    }

    const scenes = try arena.alloc(SceneRows, comparison.scenes.len);
    for (comparison.scenes, scenes) |scene, *row| row.* = try buildScene(arena, scene);

    var added: usize = 0;
    var removed: usize = 0;
    var modified: usize = 0;
    for (comparison.files) |diff| switch (diff.change) {
        .added => added += 1,
        .removed => removed += 1,
        .modified => modified += 1,
    };

    return .{
        .a_short = try arena.dupe(u8, shortOf(comparison.a)),
        .b_short = try arena.dupe(u8, shortOf(comparison.b)),
        .a_caption = try arena.dupe(u8, clip(comparison.a_caption, max_caption)),
        .b_caption = try arena.dupe(u8, clip(comparison.b_caption, max_caption)),
        .headline = try std.fmt.allocPrint(arena, "{s} \"{s}\"  →  {s} \"{s}\"", .{
            shortOf(comparison.a),
            clip(comparison.a_caption, 40),
            shortOf(comparison.b),
            clip(comparison.b_caption, 40),
        }),
        .summary = try summaryText(arena, added, removed, modified),
        .files = files,
        .scenes = scenes,
        .identical = comparison.files.len == 0,
    };
}

fn summaryText(arena: Allocator, added: usize, removed: usize, modified: usize) Allocator.Error![]const u8 {
    if (added == 0 and removed == 0 and modified == 0) return arena.dupe(u8, "no file differs");
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    var any = false;
    if (modified > 0) {
        out.writer.print("{d} changed", .{modified}) catch return error.OutOfMemory;
        any = true;
    }
    if (added > 0) {
        if (any) out.writer.writeAll(" · ") catch return error.OutOfMemory;
        out.writer.print("{d} added", .{added}) catch return error.OutOfMemory;
        any = true;
    }
    if (removed > 0) {
        if (any) out.writer.writeAll(" · ") catch return error.OutOfMemory;
        out.writer.print("{d} removed", .{removed}) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn buildScene(arena: Allocator, scene: api.SceneDiff) Allocator.Error!SceneRows {
    var field_count: usize = 0;
    for (scene.changed) |entity| field_count += entity.fields.len;
    field_count = @min(field_count, max_compare_rows);

    const fields = try arena.alloc(FieldRow, field_count);
    var written: usize = 0;
    outer: for (scene.changed) |entity| {
        for (entity.fields) |field| {
            if (written == fields.len) break :outer;
            fields[written] = .{
                .where = try whereText(arena, entity, field),
                .change = try std.fmt.allocPrint(arena, "{s} → {s}", .{
                    field.old orelse "-",
                    field.new orelse "-",
                }),
            };
            written += 1;
        }
    }

    return .{
        .path = try arena.dupe(u8, scene.path),
        .headline = try std.fmt.allocPrint(arena, "+{d} entit{s}, -{d}, {d} changed", .{
            scene.added.len,
            if (scene.added.len == 1) "y" else "ies",
            scene.removed.len,
            scene.changed.len,
        }),
        .added = try entityList(arena, scene.added),
        .removed = try entityList(arena, scene.removed),
        .fields = fields,
        .note = if (scene.note) |text| try arena.dupe(u8, text) else "",
    };
}

fn whereText(arena: Allocator, entity: api.SceneEntityChange, field: api.SceneFieldChange) Allocator.Error![]const u8 {
    const name = if (entity.name.len > 0) entity.name else "entity";
    if (field.field.len == 0) return std.fmt.allocPrint(arena, "{s} · {s}", .{ name, field.component });
    // The entity's own name, parent or order (`component` is ""): no dot.
    if (field.component.len == 0) return std.fmt.allocPrint(arena, "{s} · {s}", .{ name, field.field });
    return std.fmt.allocPrint(arena, "{s} · {s}.{s}", .{ name, field.component, field.field });
}

fn entityList(arena: Allocator, refs: []const api.SceneEntityRef) Allocator.Error![]const []const u8 {
    const count = @min(refs.len, max_compare_rows);
    const out = try arena.alloc([]const u8, count);
    for (refs[0..count], out) |ref, *slot| {
        slot.* = try std.fmt.allocPrint(arena, "{s} · {d}", .{
            if (ref.name.len > 0) ref.name else "entity",
            ref.id,
        });
    }
    return out;
}

fn sizesText(arena: Allocator, diff: api.FileDiff) Allocator.Error![]const u8 {
    var left: [16]u8 = undefined;
    var right: [16]u8 = undefined;
    return switch (diff.change) {
        .added => std.fmt.allocPrint(arena, "→ {s}", .{writeSize(&right, diff.size_b)}),
        .removed => std.fmt.allocPrint(arena, "{s} →", .{writeSize(&left, diff.size_a)}),
        .modified => std.fmt.allocPrint(arena, "{s} → {s}", .{
            writeSize(&left, diff.size_a),
            writeSize(&right, diff.size_b),
        }),
    };
}

/// "312 B" / "1.2 kB" / "3.4 MB" / "5.6 GB". Bytes are unsigned, which matters: `{d}` on a
/// signed integer prints a leading `+` on this Zig master.
pub fn writeSize(buffer: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buffer, "{d} B", .{bytes}) catch "?";
    const kilobytes = @as(f64, @floatFromInt(bytes)) / 1024.0;
    if (kilobytes < 1024) return std.fmt.bufPrint(buffer, "{d:.1} kB", .{kilobytes}) catch "?";
    const megabytes = kilobytes / 1024.0;
    if (megabytes < 1024) return std.fmt.bufPrint(buffer, "{d:.1} MB", .{megabytes}) catch "?";
    return std.fmt.bufPrint(buffer, "{d:.1} GB", .{megabytes / 1024.0}) catch "?";
}

/// What is open around the `/history` sheet when Esc arrives.
pub const SheetState = struct {
    /// The composer's `@`/`/` completion popup is up.
    popup_open: bool = false,
    /// The `/history` sheet is up.
    sheet_open: bool = false,
    /// The inline "Save version" field is open on one of its rows.
    field_open: bool = false,
};

/// Who Esc belongs to. **One owner per key, innermost first**: the inline name
/// field closes before the sheet does, so one press never takes two things
/// away. The completion popup outranks both — it is the smaller, more
/// immediate thing Esc is for, and it defends itself where it is drawn (later
/// in the frame than the pane-level handler, which is why the rule has to name
/// it rather than race it).
///
/// Pure, so "who closes first" is one table with tests rather than a chain of
/// `if`s inside a draw call.
pub const EscapeOwner = enum { nobody, popup, name_field, sheet };

pub fn escapeOwner(state: SheetState) EscapeOwner {
    if (state.popup_open) return .popup;
    if (!state.sheet_open) return .nobody;
    if (state.field_open) return .name_field;
    return .sheet;
}

/// `text` cut to `max` bytes at a code-point boundary.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut_at = max;
    while (cut_at > 0 and (text[cut_at] & 0xC0) == 0x80) cut_at -= 1;
    return text[0..cut_at];
}

test {
    _ = @import("history_cards_tests.zig");
    // The same models against real `git` in a throwaway project: the card and
    // the op have to agree about what a rollback would do, and only a real
    // repository can say so.
    _ = @import("history_flow_tests.zig");
}
