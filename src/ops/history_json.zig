//! One JSON spelling of every checkpoint-history answer, shared by the three
//! doors: the MCP tools and the `zigame://history` resource (`src/mcp/`), and
//! `--json` on the CLI (`src/cli/commands.zig`). The editor renders the structs
//! themselves and never comes here.
//!
//! Why it is its own file: the tool result and the `--json` output must be the
//! same bytes, or an agent that learned one cannot read the other — and this way
//! the shapes are covered by the fast `zig build test` instead of only by the
//! MCP suite (`zig build test` does not reach `src/mcp/`).
//!
//! Conventions, the same as the rest of the contract: shas are full and a
//! `short` field carries the seven characters the UI shows; times are seconds
//! since the epoch, UTC; a path is project-relative with forward slashes; a
//! field the model does not have is `null`, never omitted.
const std = @import("std");
const api = @import("api.zig");
const written_over = @import("../history/written_over.zig");

const Stringify = std.json.Stringify;

/// `history`: the checkpoint list with head, effective head, branch, main line.
pub fn writeLog(json: *Stringify, log: api.HistoryLog) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("head");
    try json.write(log.head);
    try json.objectField("effective_head");
    try json.write(log.effective_head);
    try json.objectField("branch");
    try json.write(log.branch);
    try json.objectField("main_line");
    try json.write(log.main_line);
    try json.objectField("checkpoints");
    try json.beginArray();
    for (log.checkpoints) |checkpoint| try writeCheckpoint(json, checkpoint);
    try json.endArray();
    try json.endObject();
}

/// The same document with no checkpoints and a `reason`, for a project that has
/// no history to show — not a git repository, a half-finished merge, a host with
/// no engine behind it. **A read-only view must not fail because a project is
/// not under git**: a client that asked "what has happened here" gets the shape
/// it expected and a sentence saying why it is empty. The `history` TOOL still
/// answers with the named refusal, because an agent acting on it needs to know
/// the difference between "nothing happened" and "there is no history".
pub fn writeEmptyLog(json: *Stringify, reason: []const u8) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("head");
    try json.write("");
    try json.objectField("effective_head");
    try json.write("");
    try json.objectField("branch");
    try json.write("");
    try json.objectField("main_line");
    try json.write("");
    try json.objectField("checkpoints");
    try json.beginArray();
    try json.endArray();
    try json.objectField("reason");
    try json.write(reason);
    try json.endObject();
}

/// One row of the checkpoint strip.
pub fn writeCheckpoint(json: *Stringify, checkpoint: api.Checkpoint) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("id");
    try json.write(checkpoint.id);
    try json.objectField("short");
    try json.write(checkpoint.shortId());
    try json.objectField("kind");
    // `redo` for a revert that puts a checkpoint back: same commit kind, other
    // direction (`history.kindWord`).
    try json.write(api.historyKindWord(checkpoint.kind, checkpoint.direction));
    try json.objectField("caption");
    try json.write(checkpoint.caption);
    try json.objectField("subject");
    try json.write(checkpoint.subject);
    try json.objectField("time");
    try json.write(checkpoint.timestamp);
    try json.objectField("added");
    try json.write(checkpoint.added);
    try json.objectField("modified");
    try json.write(checkpoint.modified);
    try json.objectField("deleted");
    try json.write(checkpoint.deleted);
    try json.objectField("files");
    try json.beginArray();
    for (checkpoint.files) |file| {
        try json.beginObject();
        try json.objectField("status");
        try json.write(@tagName(file.status));
        try json.objectField("path");
        try json.write(file.path);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("is_head");
    try json.write(checkpoint.is_head);
    try json.objectField("newer_than_current");
    try json.write(checkpoint.newer_than_current);
    try json.objectField("versions");
    try json.write(checkpoint.versions);
    try json.objectField("forks");
    try json.write(checkpoint.forks);
    try json.objectField("rollback_of");
    try json.write(checkpoint.rollback_of);
    try json.objectField("was_head");
    try json.write(checkpoint.was_head);
    try json.endObject();
}

/// `plan_rollback` / `plan_switch`: what the confirmation card renders. The two
/// `needs_*_choice` predicates are written out rather than left to be re-derived,
/// because they are the whole point of the plan.
pub fn writePlan(json: *Stringify, plan: api.RollbackPlan) Stringify.Error!void {
    return writePlanNaming(json, plan, std.math.maxInt(usize));
}

/// So many files of a long list an agent reads by name.
const most_named = 16;

/// `writePlan` for an agent: a folder that Git leaves alone can hold a hundred thousand files.
pub fn writePlanShort(json: *Stringify, plan: api.RollbackPlan) Stringify.Error!void {
    return writePlanNaming(json, plan, most_named);
}

fn writePlanNaming(json: *Stringify, plan: api.RollbackPlan, most: usize) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("target");
    try json.write(plan.target);
    try json.objectField("target_caption");
    try json.write(plan.target_caption);
    try json.objectField("target_kind");
    try json.write(@tagName(plan.target_kind));
    try json.objectField("target_time");
    try json.write(plan.target_time);
    try json.objectField("current");
    try json.write(plan.current);
    try json.objectField("current_caption");
    try json.write(plan.current_caption);
    try json.objectField("modified");
    try json.write(plan.modified);
    try json.objectField("deleted");
    try json.write(plan.deleted);
    try json.objectField("restored");
    try json.write(plan.restored);
    try json.objectField("dirty");
    try json.write(plan.dirty);
    try json.objectField("dirty_bytes");
    try json.write(plan.dirty_bytes);
    try json.objectField("untracked");
    try json.write(plan.untracked);
    try json.objectField("written_over");
    try json.write(plan.written_over[0..@min(plan.written_over.len, most)]);
    try json.objectField("written_over_count");
    try json.write(plan.written_over.len);
    try json.objectField("written_over_bytes");
    try json.write(plan.written_over_bytes);
    // Of those, what `save_first` takes into its checkpoint instead.
    try json.objectField("saved_first");
    try json.write(plan.saved_first[0..@min(plan.saved_first.len, most)]);
    try json.objectField("saved_first_count");
    try json.write(plan.saved_first.len);
    try json.objectField("empty");
    try json.write(plan.isEmpty());
    try json.objectField("needs_deleted_choice");
    try json.write(plan.needsDeletedChoice());
    try json.objectField("needs_dirty_choice");
    try json.write(plan.needsDirtyChoice());
    try json.endObject();
}

/// `rollback` / `return_to_latest`.
pub fn writeRollbackResult(json: *Stringify, result: api.RollbackResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("commit");
    try json.write(result.commit);
    try json.objectField("changed");
    try json.write(result.changed());
    try json.objectField("target");
    try json.write(result.target);
    try json.objectField("target_caption");
    try json.write(result.target_caption);
    try json.objectField("files_changed");
    try json.write(result.files_changed);
    try json.objectField("deleted");
    try json.write(result.deleted);
    try json.objectField("restored");
    try json.write(result.restored);
    try json.objectField("aside");
    try json.write(result.aside);
    try json.objectField("saved_commit");
    try json.write(result.saved_commit);
    try writeKept(json, result.kept);
    try json.endObject();
}

/// `kept`: the sets of what no checkpoint holds, as `list_aside` has them.
fn writeKept(json: *Stringify, kept: written_over.Both) Stringify.Error!void {
    try json.objectField("kept");
    try json.beginArray();
    for ([_]?written_over.Kept{ kept.over, kept.discarded }, [_][]const u8{ written_over.reason_over, written_over.reason_discarded }) |one, reason| {
        const set = one orelse continue;
        try json.write(.{ .id = set.id, .reason = reason, .files = set.files });
    }
    try json.endArray();
}

/// `switch_to`.
pub fn writeSwitchResult(json: *Stringify, result: api.SwitchResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("branch");
    try json.write(result.branch);
    try json.objectField("tip");
    try json.write(result.tip);
    try json.objectField("tip_caption");
    try json.write(result.tip_caption);
    try json.objectField("deleted");
    try json.write(result.deleted);
    try json.objectField("restored");
    try json.write(result.restored);
    try json.objectField("aside");
    try json.write(result.aside);
    try json.objectField("saved_commit");
    try json.write(result.saved_commit);
    try writeKept(json, result.kept);
    try json.endObject();
}

/// `list_versions`.
pub fn writeVersions(json: *Stringify, versions: api.VersionList) Stringify.Error!void {
    try json.beginArray();
    for (versions.items) |version| {
        try json.beginObject();
        try json.objectField("slug");
        try json.write(version.slug);
        try json.objectField("name");
        try json.write(version.name);
        try json.objectField("commit");
        try json.write(version.commit);
        try json.objectField("caption");
        try json.write(version.caption);
        try json.objectField("created");
        try json.write(version.created);
        try json.endObject();
    }
    try json.endArray();
}

/// `list_forks`. The main line every fork is measured against comes with them:
/// `ahead` and `behind` mean nothing without it.
pub fn writeForks(json: *Stringify, forks: api.ForkList) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("main_line");
    try json.write(forks.main_line);
    try json.objectField("forks");
    try json.beginArray();
    for (forks.items) |entry| {
        try json.beginObject();
        try json.objectField("slug");
        try json.write(entry.slug);
        try json.objectField("name");
        try json.write(entry.name);
        try json.objectField("branch");
        try json.write(entry.branch);
        try json.objectField("tip");
        try json.write(entry.tip);
        try json.objectField("tip_caption");
        try json.write(entry.tip_caption);
        try json.objectField("tip_time");
        try json.write(entry.tip_time);
        try json.objectField("ahead");
        try json.write(entry.ahead);
        try json.objectField("behind");
        try json.write(entry.behind);
        try json.objectField("created");
        try json.write(entry.created);
        try json.objectField("is_current");
        try json.write(entry.is_current);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// `make_main_line`.
pub fn writeMakeMainLine(json: *Stringify, result: api.MakeMainLineResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("main_line");
    try json.write(result.main_line);
    try json.objectField("tip");
    try json.write(result.tip);
    try json.objectField("promoted");
    try json.write(result.promoted);
    try json.objectField("kept_as");
    try json.write(result.kept_as);
    try json.objectField("kept_tip");
    try json.write(result.kept_tip);
    try json.endObject();
}

/// `keep_both`: the state, named. Nothing happened.
pub fn writeKeepBoth(json: *Stringify, result: api.KeepBothResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("main_line");
    try json.write(result.main_line);
    try json.objectField("main_tip");
    try json.write(result.main_tip);
    try json.objectField("fork_branch");
    try json.write(result.fork_branch);
    try json.objectField("fork_tip");
    try json.write(result.fork_tip);
    try json.endObject();
}

/// `compare`: files, then the entity-level diff of every scene among them.
pub fn writeComparison(json: *Stringify, comparison: api.Comparison) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("a");
    try json.write(comparison.a);
    try json.objectField("b");
    try json.write(comparison.b);
    try json.objectField("a_caption");
    try json.write(comparison.a_caption);
    try json.objectField("b_caption");
    try json.write(comparison.b_caption);
    try json.objectField("files");
    try json.beginArray();
    for (comparison.files) |file| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("change");
        try json.write(@tagName(file.change));
        try json.objectField("size_a");
        try json.write(file.size_a);
        try json.objectField("size_b");
        try json.write(file.size_b);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("scenes");
    try json.beginArray();
    for (comparison.scenes) |scene| try writeSceneDiff(json, scene);
    try json.endArray();
    try json.endObject();
}

/// One scene file's entity-level diff. `note` is non-empty when a side did not
/// parse — the file-level diff still stands, and saying so is better than
/// pretending nothing changed.
pub fn writeSceneDiff(json: *Stringify, scene: api.SceneDiff) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("path");
    try json.write(scene.path);
    try json.objectField("note");
    try json.write(scene.note);
    try json.objectField("added");
    try json.beginArray();
    for (scene.added) |entity| try writeEntityRef(json, entity);
    try json.endArray();
    try json.objectField("removed");
    try json.beginArray();
    for (scene.removed) |entity| try writeEntityRef(json, entity);
    try json.endArray();
    try json.objectField("changed");
    try json.beginArray();
    for (scene.changed) |change| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(change.id);
        try json.objectField("name");
        try json.write(change.name);
        try json.objectField("fields");
        try json.beginArray();
        for (change.fields) |field| {
            try json.beginObject();
            try json.objectField("component");
            try json.write(field.component);
            try json.objectField("field");
            try json.write(field.field);
            // `old` / `new` are already the value as the scene file spells it —
            // `[0,2.6,6.5]`, `{"path":"scripts/spin.lua"}` — so they go through
            // verbatim. `write` would quote them into a string of JSON.
            try json.objectField("old");
            try writeRawOrNull(json, field.old);
            try json.objectField("new");
            try writeRawOrNull(json, field.new);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn writeRawOrNull(json: *Stringify, encoded: ?[]const u8) Stringify.Error!void {
    if (encoded) |text| try json.print("{s}", .{text}) else try json.write(null);
}

fn writeEntityRef(json: *Stringify, entity: api.SceneEntityRef) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("id");
    try json.write(entity.id);
    try json.objectField("name");
    try json.write(entity.name);
    try json.endObject();
}

/// `list_aside`.
pub fn writeAsideList(json: *Stringify, sets: api.AsideList) Stringify.Error!void {
    return writeAsideNaming(json, sets, std.math.maxInt(usize));
}

/// `writeAsideList` for an agent.
pub fn writeAsideListShort(json: *Stringify, sets: api.AsideList) Stringify.Error!void {
    return writeAsideNaming(json, sets, most_named);
}

fn writeAsideNaming(json: *Stringify, sets: api.AsideList, most: usize) Stringify.Error!void {
    try json.beginArray();
    var left = most *| 2;
    for (sets.items) |set| {
        const named = set.files[0..@min(set.files.len, most, left)];
        left -= named.len;
        try json.beginObject();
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
        try json.objectField("bytes");
        try json.write(set.bytes());
        try json.objectField("file_count");
        try json.write(set.files.len);
        try json.objectField("files");
        try json.beginArray();
        for (named) |file| {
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
    try json.endArray();
}

/// `restore_aside`.
pub fn writeRestoreResult(json: *Stringify, result: api.RestoreResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("commit");
    try json.write(result.commit);
    try json.objectField("restored");
    try json.write(result.restored);
    try json.objectField("overwritten");
    try json.write(result.overwritten);
    try writeKept(json, result.kept);
    try json.endObject();
}

test {
    _ = @import("history_json_tests.zig");
}
