//! The MCP tools for checkpoints, the play-mode edit log and the checkpoint history (the tools a
//! person's action does not need): the handlers `tools.call` dispatches to (`callTool`'s switch),
//! each one op through `ctx.ops` and its answer as the tool result's text. Split out of
//! `tools.zig`, which re-exports the public writers other doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");
const history_json = @import("../ops/history_json.zig");
const bundle = @import("../package/bundle.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextBlock = tool_args.writeTextBlock;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeSentence = tool_args.writeSentence;
const describeHistoryError = tools.describeHistoryError;
const describeOpsError = tools.describeOpsError;

/// The `checkpoint` tool.
pub fn checkpoint(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const summary = try args.requiredString("summary");
    const picture = (try args.optionalString("picture")) orelse "";
    const result = ctx.ops.checkpoint(ctx.arena, .{ .summary = summary, .picture = picture }) catch |err| return writeOpsError(out, err);
    try writeCheckpoint(ctx, out, result, picture);
}

/// The checkpoint that was made, or that there was nothing to make. `picture`
/// is what the caller named for it, or "".
fn writeCheckpoint(ctx: Context, out: *Stringify, result: api.CheckpointResult, picture: []const u8) CallError!void {
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("commit");
    try json.write(result.commit);
    try json.objectField("files_changed");
    try json.write(result.files_changed);
    // Said only to a caller that named one: an agent that did not has nothing to learn.
    if (picture.len > 0) {
        try json.objectField("picture");
        const why = result.picture.sentence();
        try json.write(if (why.len > 0) why else "used");
    }
    if (result.kept_out.any()) {
        try json.objectField("kept_out");
        try json.write(try std.fmt.allocPrint(ctx.arena, "{f}", .{result.kept_out}));
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// What the person tuned while the scene was playing, as JSON:
/// `{"playing":false,"overflowed":false,"changes":[{"entity":3,"name":"Ball",
/// "component":"RigidBody","kind":"set","fields":{"restitution":0.8}}]}` — a
/// removal carries `"fields":null`. `fields` is the very partial update
/// `set_component` takes, so an agent can read it as it would its own call.
pub fn listPlayChanges(ctx: Context, out: *Stringify) CallError!void {
    const list = ctx.ops.listPlayChanges(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("playing");
    try json.write(list.playing);
    try json.objectField("overflowed");
    try json.write(list.overflowed);
    try json.objectField("changes");
    try json.beginArray();
    for (list.changes) |change| {
        try json.beginObject();
        try json.objectField("entity");
        try json.write(change.entity);
        try json.objectField("name");
        try json.write(change.name);
        try json.objectField("component");
        try json.write(change.component);
        try json.objectField("kind");
        try json.write(@tagName(change.kind));
        try json.objectField("fields");
        // The engine's own serializer wrote it, so it is one JSON object;
        // re-parsing it just to write it back would only lose number spellings.
        if (change.kind == .set and change.fields_json.len > 0) {
            try json.print("{s}", .{change.fields_json});
        } else {
            try json.write(null);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The Keep button, as a tool. `PlayInProgress` is spelled out for THIS call:
/// the generic sentence is about settings, and the model's next move here is
/// "stop, then keep", not "stop, then apply the settings".
pub fn keepPlayChanges(ctx: Context, out: *Stringify) CallError!void {
    const kept = ctx.ops.keepPlayChanges(ctx.arena) catch |err| switch (err) {
        error.PlayInProgress => {
            try out.beginObject();
            try out.objectField("content");
            try out.beginArray();
            try writeTextBlock(out, "PlayInProgress: the scene is still playing. Stop it first -- Stop restores the world -- then keep_play_changes puts the tuned values back.");
            try out.endArray();
            try out.objectField("isError");
            try out.write(true);
            try out.endObject();
            return;
        },
        else => return writeOpsError(out, err),
    };
    if (kept.kept == 0 and kept.skipped == 0) {
        return writeTextResult(out, "Nothing to keep: no play-mode changes are waiting.");
    }
    if (kept.kept == 0) {
        return writeSentence(ctx, out, "Kept nothing: none of the {d} play-mode change{s} could be re-applied (the entity or the component is gone).", .{
            kept.skipped,
            if (kept.skipped == 1) "" else "s",
        });
    }
    const skipped_note = if (kept.skipped == 0)
        ""
    else
        try std.fmt.allocPrint(ctx.arena, " {d} could not be re-applied (the entity or the component is gone).", .{kept.skipped});
    if (kept.checkpoint_error) |failure| {
        return writeSentence(ctx, out, "{s} to the scene, but the checkpoint failed: {s}.{s}", .{
            kept.summary,
            describeOpsError(failure),
            skipped_note,
        });
    }
    try writeSentence(ctx, out, "{s}: checkpoint {s} ({d} file{s}). Undo reverts it.{s}", .{
        kept.summary,
        kept.commit[0..@min(kept.commit.len, 7)],
        kept.files_changed,
        if (kept.files_changed == 1) "" else "s",
        skipped_note,
    });
}

// ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────────────
//
// `rollback`, `switch_to`, `return_to_latest`, `make_main_line`,
// `delete_version` and `restore_aside` are the person's answer
// answer to what the agent did, so they have no tool at all (`api.tools` has a
// test that asserts their absence). What is here either only reads, or adds
// something that takes nothing away — a tag, a branch nobody is on; and
// `delete_aside` deletes a set the person has no more use for, and asks them.
//
// Every answer is the JSON of `ops/history_json.zig`, in the shape that
// `zigame history --json` prints, so an agent that learned one door can
// read the other. A long list of files is cut there, and its count is not.

/// A refused or failed history call: an `isError` result carrying the named
/// refusal, not a protocol error, so the model can read it and stop.
fn writeHistoryError(out: *Stringify, err: api.HistoryError) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, describeHistoryError(err));
    try out.endArray();
    try out.objectField("isError");
    try out.write(true);
    try out.endObject();
}

/// Render one history result with its writer from `history_json.zig`.
fn writeHistoryJson(ctx: Context, out: *Stringify, comptime write: anytype, value: anytype) CallError!void {
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try write(&json, value);
    try writeTextResult(out, document.written());
}

/// The `history` tool.
pub fn history(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.HistoryOptions = .{};
    const explicit_limit = args.get("limit") != null;
    const limit = try args.optionalU32("limit", @intCast(defaults.limit));
    const log = ctx.ops.history(ctx.arena, .{ .limit = limit }) catch |err| return writeHistoryError(out, err);
    defer log.deinit();
    if (explicit_limit) return writeHistoryJson(ctx, out, history_json.writeLog, log);

    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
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
    var shown: usize = 0;
    for (log.checkpoints) |entry| {
        if (shown > 0 and document.written().len >= answer_budget.rows_chars) break;
        var compact = entry;
        if (compact.files.len > 16) compact.files = compact.files[0..16];
        try history_json.writeCheckpoint(&json, compact);
        shown += 1;
    }
    try json.endArray();
    if (shown < log.checkpoints.len) {
        try json.objectField("total");
        try json.write(log.checkpoints.len);
        try json.objectField("more");
        try json.write(log.checkpoints.len - shown);
        try json.objectField("next");
        try json.write("pass limit (e.g. limit: 50) to read older checkpoints");
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `start_history` tool.
pub fn startHistory(ctx: Context, out: *Stringify) CallError!void {
    const first = ctx.ops.startHistory(ctx.arena) catch |err| return writeHistoryError(out, err);
    try writeCheckpoint(ctx, out, first, "");
}

/// The `plan_rollback` tool.
pub fn planRollback(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const id = try args.requiredString("id");
    const plan = ctx.ops.planRollback(ctx.arena, id) catch |err| return writeHistoryError(out, err);
    defer plan.deinit();
    try writeHistoryJson(ctx, out, history_json.writePlanShort, plan);
}

/// The `save_version` tool.
pub fn saveVersion(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const at = try args.optionalString("at");
    const named = ctx.ops.saveVersion(ctx.arena, .{ .name = name, .at = at }) catch |err| return writeHistoryError(out, err);
    try writeSentence(ctx, out, "Saved version \"{s}\" as v/{s}. Nothing moved; it is a name for a checkpoint.", .{ name, named });
}

/// The `list_versions` tool.
pub fn listVersions(ctx: Context, out: *Stringify) CallError!void {
    const versions = ctx.ops.listVersions(ctx.arena) catch |err| return writeHistoryError(out, err);
    defer versions.deinit();
    try writeHistoryJson(ctx, out, history_json.writeVersions, versions);
}

/// The `fork` tool.
pub fn fork(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const from = try args.optionalString("from");
    const branched = ctx.ops.fork(ctx.arena, .{ .name = name, .from = from }) catch |err| return writeHistoryError(out, err);
    try writeSentence(ctx, out, "Made fork/{s} for \"{s}\". You are NOT on it: the main line is untouched, and switching to it is the person's decision.", .{ branched, name });
}

/// The `list_forks` tool.
pub fn listForks(ctx: Context, out: *Stringify) CallError!void {
    const forks = ctx.ops.listForks(ctx.arena) catch |err| return writeHistoryError(out, err);
    defer forks.deinit();
    try writeHistoryJson(ctx, out, history_json.writeForks, forks);
}

/// The `plan_switch` tool.
pub fn planSwitch(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const wanted = try args.requiredString("fork");
    const plan = ctx.ops.planSwitch(ctx.arena, wanted) catch |err| return writeHistoryError(out, err);
    defer plan.deinit();
    try writeHistoryJson(ctx, out, history_json.writePlanShort, plan);
}

/// The `compare` tool.
pub fn compare(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const a = try args.requiredString("a");
    const b = try args.requiredString("b");
    const comparison = ctx.ops.compare(ctx.arena, .{ .a = a, .b = b }) catch |err| return writeHistoryError(out, err);
    defer comparison.deinit();
    try writeHistoryJson(ctx, out, history_json.writeComparison, comparison);
}

/// The `list_aside` tool.
pub fn listAside(ctx: Context, out: *Stringify) CallError!void {
    const sets = ctx.ops.listAside(ctx.arena) catch |err| return writeHistoryError(out, err);
    defer sets.deinit();
    try writeHistoryJson(ctx, out, history_json.writeAsideListShort, sets);
}

/// The `delete_aside` tool: the one of these that takes something away, so it asks by the
/// ordinary permission (`agent/api.zig` approves no writer by itself but the listed ones).
pub fn deleteAside(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const id = try args.requiredString("id");
    const deleted = ctx.ops.deleteAside(ctx.arena, id) catch |err| return writeHistoryError(out, err);
    var size: [32]u8 = undefined;
    try writeSentence(ctx, out, "Deleted {d} file{s}, {s}, that {s} kept aside as {s}. Nothing brings the set back.", .{
        deleted.files,
        if (deleted.files == 1) "" else "s",
        bundle.humanSize(&size, deleted.bytes),
        if (deleted.files == 1) "was" else "were",
        id,
    });
}

/// The `edit_trail` tool (docs/HISTORY.md → "The edit trail"): what the person
/// changed in this copy after `since`, held to the lean answer's rows. Reading
/// it counts as being told (`tools.withTrailNote`).
pub fn editTrail(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const since = (try args.optionalU64("since")) orelse 0;
    const json = ctx.ops.editTrail(ctx.arena, .{ .since = since, .max_chars = answer_budget.rows_chars }) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}
