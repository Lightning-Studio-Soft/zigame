//! MCP handlers for lanes: `lane_new`, `lane_ls`,
//! `lane_stop`. Each is one `ops` call; `rowText` is also what `zigame lanes`
//! prints. Routing a call's `lane` argument is `lane_route.zig`.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeOpsError = tool_args.writeOpsError;
const writeTextResult = tool_args.writeTextResult;
const writeErrorText = tool_args.writeErrorText;

/// `lane_new`: the lane named, or a new one, and its worker.
pub fn laneNew(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.LaneNewRequest = .{
        .name = try args.optionalString("name"),
        .agent_id = (try args.optionalString("agent_id")) orelse "",
        .label = (try args.optionalString("label")) orelse "",
    };
    const answer = ctx.ops.laneNew(ctx.arena, request) catch |err| return writeOpsError(out, err);
    defer answer.deinit();
    if (answer.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "No lane: {s}.", .{answer.refused}));
    const row = answer.lane orelse return writeErrorText(out, "No lane.");
    const text = try std.fmt.allocPrint(ctx.arena, "{s} lane {s}. {s}\nCall any engine tool with \"lane\":\"{s}\" to act on it.", .{
        if (answer.existed) "Kept" else "Made",
        row.name,
        try rowText(ctx.arena, row),
        row.name,
    });
    return writeTextResult(out, text);
}

/// `lane_ls`: one line per lane.
pub fn laneLs(ctx: Context, out: *Stringify) CallError!void {
    const list = ctx.ops.laneLs(ctx.arena) catch |err| return writeOpsError(out, err);
    defer list.deinit();
    if (list.lanes.len == 0) return writeTextResult(out, "No lanes (lane_new makes one).");
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    try text.writer.print("{d} lane(s){s}:\n", .{ list.lanes.len, if (list.served) "" else "; this host runs no workers" });
    for (list.lanes, 0..) |row, index| {
        const line = try rowText(ctx.arena, row);
        if (text.written().len + line.len + 1 > answer_budget.ceiling - 80) {
            try text.writer.print("… and {d} more.", .{list.lanes.len - index});
            break;
        }
        try text.writer.print("{s}\n", .{line});
    }
    return writeTextResult(out, std.mem.trimEnd(u8, text.written(), "\n"));
}

/// `lane_stop`: its worker stopped; the folder stays.
pub fn laneStop(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const answer = ctx.ops.laneStop(ctx.arena, name) catch |err| return writeOpsError(out, err);
    defer answer.deinit();
    if (answer.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "Not stopped: {s}.", .{answer.refused}));
    const row = answer.lane orelse return writeErrorText(out, "Not stopped.");
    return writeTextResult(out, try std.fmt.allocPrint(ctx.arena, "Stopped lane {s}'s worker; its folder stays. {s}", .{ row.name, try rowText(ctx.arena, row) }));
}

/// One lane in a line: name, folder, worker, agent, label, unsaved files.
pub fn rowText(arena: std.mem.Allocator, row: api.LaneRow) std.mem.Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    w.print("{s}: {s} on {s}", .{ row.name, row.folder, row.branch }) catch return error.OutOfMemory;
    if (row.missing) w.writeAll(", folder gone") catch return error.OutOfMemory;
    writeWorker(w, row.worker) catch return error.OutOfMemory;
    if (row.agent_id.len > 0) w.print(", agent {s}", .{row.agent_id}) catch return error.OutOfMemory;
    if (row.label.len > 0) w.print(", \"{s}\"", .{row.label}) catch return error.OutOfMemory;
    if (row.unsaved > 0) w.print(", {d} file(s) not in a checkpoint", .{row.unsaved}) catch return error.OutOfMemory;
    return text.written();
}

fn writeWorker(w: *std.Io.Writer, worker: api.LaneWorkerStatus) std.Io.Writer.Error!void {
    switch (worker.state) {
        .none => return w.writeAll(", no worker"),
        .starting => try w.print(", worker starting (pid {d})", .{worker.pid}),
        .running => try w.print(", worker running (pid {d}{s})", .{ worker.pid, if (worker.trusted) "" else ", untrusted" }),
        .stopped => try w.writeAll(", worker stopped"),
        .crashed => try w.print(", worker crashed{s}{s} (its next call starts it again)", .{ if (worker.ended.len > 0) ": " else "", worker.ended }),
    }
    if (worker.calls > 0) {
        try w.print(", {d} call(s)", .{worker.calls});
        if (worker.last_tool.len > 0) {
            try w.print(", last {s}", .{worker.last_tool});
            if (worker.last_call_age) |age| try w.print(" {d} s ago", .{age});
        }
    }
    if (worker.restarts > 0) try w.print(", started again {d} time(s)", .{worker.restarts});
    if (worker.rss_bytes > 0) try w.print(", {d} MB", .{worker.rss_bytes / (1024 * 1024)});
}
