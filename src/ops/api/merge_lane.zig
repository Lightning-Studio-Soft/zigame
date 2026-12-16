//! `merge_lane`'s request and answer (docs/HISTORY.md → "Merging"):
//! a lane's work put on the main copy's line as one `merge: ` commit, or the
//! conflicts to choose between when both copies changed the same thing.
const std = @import("std");

/// Which copy a conflict takes.
pub const MergeSide = enum { lane, main };

/// One conflict's choice: its `item`, or anything around it (`path#id` takes
/// every conflict of that entity, `path` every one of that file).
pub const MergeChoice = struct {
    item: []const u8,
    take: MergeSide,
};

pub const MergeLaneRequest = struct {
    /// The lane's name.
    name: []const u8,
    /// Say what the merge would do and write nothing.
    plan: bool = false,
    /// The side for every conflict no `choices` item names.
    take: ?MergeSide = null,
    choices: []const MergeChoice = &.{},
    /// Take only these files from the lane (project-relative).
    files: []const []const u8 = &.{},
    /// Take only these entities: `scenes/main.json#4` (its id in the lane's
    /// file) or `scenes/main.json#Enemy`.
    entities: []const []const u8 = &.{},
};

/// One file the merge changes on the main copy.
pub const MergeChange = struct {
    path: []const u8,
    /// `added`, `modified` or `removed`.
    change: []const u8,
    /// `whole` (taken from the lane), `text` (git's three-way merge) or
    /// `scene` (merged by entity id).
    how: []const u8,
    /// A scene merged by entity: what came from the lane.
    entities_added: u32 = 0,
    entities_removed: u32 = 0,
    entities_changed: u32 = 0,
    /// The same, entity by entity: what the merge sheet lists for the person
    /// to tick (`entities` takes them by `path#id`).
    entities: []const MergeEntity = &.{},
};

/// One entity a scene's merge takes from the lane.
pub const MergeEntity = struct {
    /// Its id in the lane's file.
    id: u32,
    name: []const u8,
    /// `added`, `removed` or `changed`.
    change: []const u8,
};

/// Something both copies changed differently.
pub const MergeConflict = struct {
    /// What a choice names: `path`, `path#id`, `path#id.Component`,
    /// `path#id.Component.field`, `path#id.name`, `path#id.parent`.
    item: []const u8,
    path: []const u8,
    entity: ?u32 = null,
    /// The entity's name.
    name: []const u8 = "",
    component: []const u8 = "",
    field: []const u8 = "",
    /// Each copy's value as the file spells it; null where it is not there.
    base: ?[]const u8 = null,
    lane: ?[]const u8 = null,
    main: ?[]const u8 = null,
    /// What happened, in words.
    what: []const u8,
    /// The side the choices took; null while open.
    chosen: ?MergeSide = null,
};

/// A lane entity given a new id because the main copy had added one with its id.
pub const MergeRenumbered = struct {
    path: []const u8,
    from: u32,
    to: u32,
    name: []const u8,
};

/// `merge_lane`'s answer. Owns an arena.
pub const MergeLaneAnswer = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was done ("" when it was, or when the answer is conflicts).
    refused: []const u8 = "",
    /// The lanes there are, by name (in a refusal that names a lane there is not).
    names: []const []const u8 = &.{},
    lane: []const u8 = "",
    /// Only a plan: nothing was written.
    planned: bool = false,
    /// The merge commit (full sha); "" when none was made.
    commit: []const u8 = "",
    /// Its subject: `merge: <lane>: <its last caption>`.
    subject: []const u8 = "",
    /// The lane's commit that was (or would be) merged.
    lane_tip: []const u8 = "",
    /// The main line had not moved since the lane began.
    main_unmoved: bool = false,
    changes: []const MergeChange = &.{},
    conflicts: []const MergeConflict = &.{},
    renumbered: []const MergeRenumbered = &.{},
    notes: []const []const u8 = &.{},
    /// The main copy's unsaved changes to the lane's paths, made a checkpoint
    /// of their own first (`edit: saved before merging <lane>`); in a plan,
    /// the ones that would be.
    saved_first: []const []const u8 = &.{},
    /// Files in the lane's folder not in its last checkpoint: not merged.
    lane_unsaved: u32 = 0,
    /// Files the lane changed that `files` / `entities` left out.
    left_out: u32 = 0,
    /// The open scene was loaded again from the merged file.
    reloaded: bool = false,

    pub fn deinit(self: MergeLaneAnswer) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }

    /// Conflicts no choice decided: while any is open, nothing is merged.
    pub fn open(self: MergeLaneAnswer) usize {
        var count: usize = 0;
        for (self.conflicts) |conflict| {
            if (conflict.chosen == null) count += 1;
        }
        return count;
    }
};
