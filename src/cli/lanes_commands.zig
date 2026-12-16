//! **`zigame lanes <dir> [ls] | new [name] [--agent-id ID] [--label TEXT] |
//! stop <name> | rm <name> [--force] [--discard] | merge <name> [--plan]
//! [--take …] [--files …] [--entities …] | keep [--max-kept N]
//! [--upload | --no-upload]`** — the command-line door to a project's lanes:
//! the same ops `lane_new`, `lane_ls`, `lane_stop` and
//! `merge_lane` are over MCP, and `lane_rm` and `lane_keep`, which only a person runs.
//! Core tier, like `permissions_command.zig`: `cli/commands.zig` opens the
//! session and hands its `api.Ops` here. A terminal runs no workers: it makes,
//! lists and removes lanes; the editor and `zigame mcp` run them.
const std = @import("std");
const api = @import("../ops/api.zig");
const mcp_tools = @import("../mcp/tools.zig");
const lane_tools = @import("../mcp/lane_tools.zig");
const merge_lane_text = @import("../ops/merge_lane_text.zig");
const lane_ops = @import("../ops/lane_ops.zig");

const Writer = std.Io.Writer;

pub const exit_ok: u8 = 0;
/// Refused, or the op failed (the reason is printed).
pub const exit_failure: u8 = 1;

/// What `zigame lanes` was asked.
pub const Action = union(enum) {
    ls,
    new: api.LaneNewRequest,
    stop: []const u8,
    rm: api.LaneRmRequest,
    merge: MergeFlags,
    /// The person's kept-copies settings, read or changed.
    keep: api.LaneKeepRequest,
};

/// Run one action against the open project's session and print what it did
/// (one JSON object with `json`).
pub fn run(arena: std.mem.Allocator, ops: api.Ops, action: Action, json: bool, out: *Writer) !u8 {
    switch (action) {
        .ls => {
            const list = ops.laneLs(arena) catch |err| return failed(out, err);
            defer list.deinit();
            if (json) {
                try std.json.Stringify.value(.{ .lanes = list.lanes, .served = list.served }, .{}, out);
                try out.writeAll("\n");
                return exit_ok;
            }
            if (list.lanes.len == 0) {
                try out.writeAll("No lanes. `zigame lanes <dir> new` makes one; the editor makes one per subagent.\n");
                return exit_ok;
            }
            for (list.lanes) |row| try out.print("{s}\n", .{try lane_tools.rowText(arena, row)});
            return exit_ok;
        },
        .new => |request| return answered(arena, out, json, "made", ops.laneNew(arena, request)),
        .stop => |name| return answered(arena, out, json, "stopped", ops.laneStop(arena, name)),
        .rm => |request| return answered(arena, out, json, "removed", ops.laneRm(arena, request)),
        .merge => |flags| return merged(arena, ops, flags, json, out),
        .keep => |request| {
            const answer = ops.laneKeep(arena, request) catch |err| return failed(out, err);
            defer answer.deinit();
            if (json) {
                try std.json.Stringify.value(.{
                    .refused = answer.refused,
                    .max_kept = answer.max_kept,
                    .upload = answer.upload,
                    .remote = answer.remote,
                    .kept = answer.kept,
                    .file = answer.file,
                }, .{}, out);
                try out.writeAll("\n");
            } else if (answer.refused.len > 0) {
                try out.print("zigame: {s}\n", .{answer.refused});
            } else {
                try out.print("{s}\n", .{try lane_ops.keepText(arena, answer)});
                if (answer.file.len > 0) try out.print("(your setting, for every project: {s})\n", .{answer.file});
            }
            return if (answer.refused.len > 0) exit_failure else exit_ok;
        },
    }
}

fn answered(arena: std.mem.Allocator, out: *Writer, json: bool, done: []const u8, result: api.Error!api.LaneAnswer) !u8 {
    const answer = result catch |err| return failed(out, err);
    defer answer.deinit();
    if (json) {
        // A kept fork's upload and the limit, only when a fork was kept.
        if (answer.kept_as.len > 0) {
            try std.json.Stringify.value(.{
                .refused = answer.refused,
                .lane = answer.lane,
                .existed = answer.existed,
                .kept_as = answer.kept_as,
                .uploaded_to = answer.uploaded_to,
                .upload_failed = answer.upload_failed,
                .max_kept = answer.max_kept,
                .pruned = answer.pruned,
                .held = answer.held,
                .names = answer.names,
            }, .{}, out);
        } else {
            try std.json.Stringify.value(.{
                .refused = answer.refused,
                .lane = answer.lane,
                .existed = answer.existed,
                .kept_as = answer.kept_as,
                .names = answer.names,
            }, .{}, out);
        }
        try out.writeAll("\n");
        return if (answer.refused.len > 0) exit_failure else exit_ok;
    }
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    if (answer.lane) |row| {
        try out.print("{s}: {s}\n", .{ if (answer.existed) "kept" else done, try lane_tools.rowText(arena, row) });
    } else if (std.mem.eql(u8, done, "removed")) {
        try out.print("{s}\n", .{try lane_ops.removedText(arena, answer)});
    } else {
        try out.print("{s}\n", .{done});
    }
    return exit_ok;
}

fn failed(out: *Writer, err: api.Error) !u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
    return exit_failure;
}

/// `zigame lanes <dir> merge <name>`'s flags, as typed.
pub const MergeFlags = struct {
    name: []const u8,
    plan: bool = false,
    /// `lane|main` for every conflict, or `<item>=lane|main` per item,
    /// comma-separated.
    take: ?[]const u8 = null,
    /// Comma-separated paths.
    files: ?[]const u8 = null,
    /// Comma-separated `scene#id` / `scene#Name`.
    entities: ?[]const u8 = null,
};

/// The op's request from the typed flags; null (with the reason printed) when
/// a `--take` part is neither a side nor `<item>=<side>`.
pub fn mergeRequest(arena: std.mem.Allocator, flags: MergeFlags, out: *Writer) !?api.MergeLaneRequest {
    var request: api.MergeLaneRequest = .{ .name = flags.name, .plan = flags.plan };
    var choices: std.ArrayList(api.MergeChoice) = .empty;
    if (flags.take) |take| {
        var parts = std.mem.tokenizeScalar(u8, take, ',');
        while (parts.next()) |raw| {
            const part = std.mem.trim(u8, raw, " ");
            if (std.meta.stringToEnum(api.MergeSide, part)) |side| {
                request.take = side;
                continue;
            }
            const eq = std.mem.lastIndexOfScalar(u8, part, '=') orelse {
                try out.print("zigame: --take wants lane, main, or <item>=lane|main (not \"{s}\")\n", .{part});
                return null;
            };
            const side = std.meta.stringToEnum(api.MergeSide, part[eq + 1 ..]) orelse {
                try out.print("zigame: --take {s}: the side is lane or main\n", .{part});
                return null;
            };
            try choices.append(arena, .{ .item = part[0..eq], .take = side });
        }
    }
    request.choices = choices.items;
    request.files = try commaList(arena, flags.files);
    request.entities = try commaList(arena, flags.entities);
    return request;
}

fn commaList(arena: std.mem.Allocator, text: ?[]const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, text orelse return &.{}, ',');
    while (parts.next()) |part| try list.append(arena, std.mem.trim(u8, part, " "));
    return list.items;
}

/// `merge`: the merge made, the plan, or the conflicts to choose. Exit 1 when
/// nothing was merged because of a refusal or an open conflict.
fn merged(arena: std.mem.Allocator, ops: api.Ops, flags: MergeFlags, json: bool, out: *Writer) !u8 {
    const request = (try mergeRequest(arena, flags, out)) orelse return exit_failure;
    const answer = ops.mergeLane(arena, request) catch |err| return failed(out, err);
    defer answer.deinit();
    const ok = answer.refused.len == 0 and answer.open() == 0;
    if (json) {
        try std.json.Stringify.value(.{
            .refused = answer.refused,
            .names = answer.names,
            .lane = answer.lane,
            .planned = answer.planned,
            .commit = answer.commit,
            .subject = answer.subject,
            .lane_tip = answer.lane_tip,
            .main_unmoved = answer.main_unmoved,
            .changes = answer.changes,
            .conflicts = answer.conflicts,
            .renumbered = answer.renumbered,
            .notes = answer.notes,
            .saved_first = answer.saved_first,
            .lane_unsaved = answer.lane_unsaved,
            .left_out = answer.left_out,
        }, .{}, out);
        try out.writeAll("\n");
        return if (ok) exit_ok else exit_failure;
    }
    const text = try merge_lane_text.answerText(arena, &answer, .cli);
    if (answer.refused.len > 0) {
        try out.print("zigame: {s}\n", .{text});
    } else {
        try out.print("{s}\n", .{text});
    }
    return if (ok) exit_ok else exit_failure;
}

test {
    _ = @import("lanes_commands_tests.zig");
}
