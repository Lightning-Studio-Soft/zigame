//! The MCP tools `make_body` and `get_body` (docs/PHYSICS.md → "A body from a
//! skeleton"): the physics body of a skinned model, fitted and saved beside it
//! or read back, in the same lines `zigame body` prints: a part a line, then
//! what is wrong. And `ragdoll_stats`, who can fall and how each one lies.
//! `callTool`'s switch in `tools.zig` dispatches here.
const std = @import("std");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");
const api = @import("../ops/api.zig");
const body_ops = @import("../ops/body_ops.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeOpsError = tool_args.writeOpsError;

/// The `make_body` tool.
pub fn makeBody(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var report = ctx.ops.makeBody(ctx.arena, .{
        .model = try args.requiredString("model"),
        .mass = try args.optionalF32("mass", 0),
        .replace = (try args.optionalBool("replace")) orelse false,
    }) catch |err| return writeOpsError(out, err);
    defer report.deinit();
    return answer(ctx, out, &report);
}

/// The `get_body` tool.
pub fn getBody(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var report = ctx.ops.getBody(ctx.arena, .{ .model = try args.requiredString("model") }) catch |err| return writeOpsError(out, err);
    defer report.deinit();
    return answer(ctx, out, &report);
}

fn answer(ctx: Context, out: *Stringify, report: *const api.BodyReport) CallError!void {
    if (!report.ok) return tool_args.writeErrorText(out, report.refused);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    body_ops.writeText(&text.writer, report) catch return error.OutOfMemory;
    if (report.written) text.writer.print("Look at it over the model: render_asset {{\"file\":\"{s}\",\"body\":true}}. To correct it, edit {s}.\n", .{ report.model, report.file }) catch return error.OutOfMemory;
    return tool_args.writeTextResult(out, text.written());
}

/// The `ragdoll_stats` tool: who can fall and how each one lies. A lean answer
/// (`answer_budget`): the rows stop at the budget and `next` says how to read
/// the rest.
pub fn ragdollStats(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const filter = (try args.optionalString("filter")) orelse "";
    const detail = (try args.optionalBool("detail")) orelse false;
    var result = ctx.ops.ragdollStats(ctx.arena) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeRagdollStats(&json, &result, .{ .filter = filter, .budget = if (detail) null else &document });
    return tool_args.writeTextResult(out, document.written());
}

/// Which rows `writeRagdollStats` writes.
pub const RagdollStatsView = struct {
    /// Part of its or its carrier's name, any case; "" is all of them.
    filter: []const u8 = "",
    /// The document being written, to stop at the budget; null: every row.
    budget: ?*std.Io.Writer.Allocating = null,
};

/// The `ragdoll_stats` document.
pub fn writeRagdollStats(json: *Stringify, result: *const api.RagdollStats, view: RagdollStatsView) Stringify.Error!void {
    var matched: usize = 0;
    for (result.ragdolls) |*row| matched += @intFromBool(ragdollMatches(row, view.filter));
    try json.beginObject();
    try json.objectField("playing");
    try json.write(result.playing);
    try json.objectField("total");
    try json.write(result.ragdolls.len);
    if (view.filter.len > 0) {
        try json.objectField("matched");
        try json.write(matched);
    }
    try json.objectField("parts_in_simulation");
    try json.write(result.bodies);
    try json.objectField("parts_moving");
    try json.write(result.awake);
    try json.objectField("ragdolls");
    try json.beginArray();
    var shown: usize = 0;
    for (result.ragdolls) |*row| {
        if (!ragdollMatches(row, view.filter)) continue;
        if (view.budget) |document| if (document.written().len >= answer_budget.rows_chars) break;
        try writeRagdoll(json, row);
        shown += 1;
    }
    try json.endArray();
    if (matched > shown) {
        try json.objectField("more");
        try json.write(matched - shown);
        try json.objectField("next");
        try json.print("\"{d} of {d} shown: filter (part of a character's or its carrier's name) narrows; detail: true answers every row\"", .{ shown, matched });
    }
    try json.endObject();
}

fn ragdollMatches(row: *const api.RagdollStat, filter: []const u8) bool {
    return answer_budget.matches(row.name, filter) or answer_budget.matches(row.carrier_name, filter);
}

fn writeRagdoll(json: *Stringify, row: *const api.RagdollStat) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("entity");
    try json.write(row.entity);
    try json.objectField("name");
    try json.write(row.name);
    if (row.carrier != row.entity) {
        try json.objectField("carrier");
        try json.write(row.carrier);
        try json.objectField("carrier_name");
        try json.write(row.carrier_name);
    }
    try json.objectField("state");
    try json.write(row.state);
    if (row.position) |at| {
        try json.objectField("seconds");
        try json.print("{d:.2}", .{row.time});
        try json.objectField("settled");
        try json.write(row.settled);
        try json.objectField("side");
        try json.write(row.side);
        if (row.no_room) {
            try json.objectField("no_room_to_get_up");
            try json.write(true);
        }
        try json.objectField("pelvis");
        try json.print("[{d:.3},{d:.3},{d:.3}]", .{ at[0], at[1], at[2] });
    }
    try json.objectField("model");
    try json.write(row.model);
    if (row.problem.len > 0) {
        try json.objectField("problem");
        try json.write(row.problem);
        return json.endObject();
    }
    try json.objectField("body");
    try json.write(if (row.body.len > 0) row.body else "fitted");
    try json.objectField("parts");
    try json.write(row.parts);
    try json.objectField("mass_kg");
    try json.print("{d:.1}", .{row.mass});
    try json.objectField("gets_up_by");
    try json.write(if (row.clips.len > 0) row.clips else "no clip");
    try json.endObject();
}
