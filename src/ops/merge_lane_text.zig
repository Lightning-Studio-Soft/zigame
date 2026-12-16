//! `merge_lane`'s answer in words: what the MCP tool answers and what
//! `zigame lanes <dir> merge` prints, one text with the door's own way of
//! asking again (`take` / `choices` for the agent, `--take` for the person).
const std = @import("std");
const api = @import("api.zig");

/// Who reads the answer: how a choice is spelled.
pub const Door = enum { mcp, cli };

/// Lines of conflicts, changes or notes shown before "… and N more".
pub const max_lines: usize = 40;

/// The answer, in `arena`.
pub fn answerText(arena: std.mem.Allocator, answer: *const api.MergeLaneAnswer, door: Door) std.mem.Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    write(&text.writer, answer, door) catch return error.OutOfMemory;
    return std.mem.trimEnd(u8, text.written(), "\n");
}

fn write(w: *std.Io.Writer, answer: *const api.MergeLaneAnswer, door: Door) std.Io.Writer.Error!void {
    if (answer.refused.len > 0) return w.print("Not merged: {s}.", .{answer.refused});

    const open = answer.open();
    if (open > 0) {
        try w.print("Not merged: {d} conflict(s) between lane {s} and the main copy; nothing was written.\n", .{ open, answer.lane });
        switch (door) {
            .mcp => try w.writeAll("Call merge_lane again with take \"lane\" or \"main\" for every conflict, or choices {\"<item>\": \"lane\"|\"main\"} per item (an item, its entity path#id, or its file).\n"),
            .cli => try w.writeAll("Run it again with --take lane|main for every conflict, or --take <item>=lane|main per item (an item, its entity path#id, or its file).\n"),
        }
        try writeConflicts(w, answer, true);
        try writeNotes(w, answer);
        return;
    }

    if (answer.changes.len == 0) {
        try w.print("Nothing to merge from lane {s}", .{answer.lane});
        if (answer.left_out > 0) try w.print(" in the parts asked for ({d} changed file(s) left out)", .{answer.left_out});
        if (answer.conflicts.len > 0) {
            // Every change the lane made was a conflict decided for main.
            try w.print(": its {d} conflict(s) were decided for the main copy, which already has them:\n", .{answer.conflicts.len});
            try writeConflicts(w, answer, false);
        } else {
            try w.writeAll(".\n");
        }
        try writeNotes(w, answer);
        return;
    }

    if (answer.planned) {
        try w.print("Plan for lane {s} (nothing written): \"{s}\", {d} file(s){s}.\n", .{ answer.lane, answer.subject, answer.changes.len, if (answer.main_unmoved) "; the main line has not moved since the lane began, so the main copy becomes the lane's" else "" });
    } else {
        try w.print("Merged lane {s}: \"{s}\" ({s}), {d} file(s).\n", .{ answer.lane, answer.subject, answer.commit[0..@min(answer.commit.len, 7)], answer.changes.len });
    }
    for (answer.changes, 0..) |change, index| {
        if (index == max_lines) {
            try w.print("  … and {d} more file(s).\n", .{answer.changes.len - index});
            break;
        }
        try w.print("  {s} {s}", .{ change.change, change.path });
        if (std.mem.eql(u8, change.how, "scene")) {
            try w.print(" (merged by entity: {d} added, {d} removed, {d} changed)", .{ change.entities_added, change.entities_removed, change.entities_changed });
        } else if (std.mem.eql(u8, change.how, "text")) {
            try w.writeAll(" (both copies' lines merged)");
        }
        try w.writeAll("\n");
    }
    for (answer.renumbered) |one| try w.print("  Renumbered: {s}#{d} \"{s}\" is #{d} now (the main copy had added a #{d}).\n", .{ one.path, one.from, one.name, one.to, one.from });
    if (answer.conflicts.len > 0) {
        try w.print("  {d} conflict(s), each decided:\n", .{answer.conflicts.len});
        try writeConflicts(w, answer, false);
    }
    if (answer.saved_first.len > 0) {
        try w.print("  {s} {d} file(s) with unsaved changes as \"edit: saved before merging {s}\" first: ", .{ if (answer.planned) "Would save" else "Saved", answer.saved_first.len, answer.lane });
        for (answer.saved_first, 0..) |path, index| try w.print("{s}{s}", .{ if (index > 0) ", " else "", path });
        try w.writeAll(".\n");
    }
    if (answer.left_out > 0) try w.print("  Took only part of the lane: {d} of its changed file(s) left out.\n", .{answer.left_out});
    if (answer.lane_unsaved > 0) try w.print("  The lane's folder has {d} file(s) not in a checkpoint; only its checkpoints are merged.\n", .{answer.lane_unsaved});
    try writeNotes(w, answer);
    if (!answer.planned) try w.writeAll("Undo takes the merge back. The lane stays until it is removed.\n");
}

fn writeConflicts(w: *std.Io.Writer, answer: *const api.MergeLaneAnswer, only_open: bool) std.Io.Writer.Error!void {
    var shown: usize = 0;
    for (answer.conflicts) |conflict| {
        if (only_open and conflict.chosen != null) continue;
        if (shown == max_lines) {
            try w.print("  … and {d} more conflict(s).\n", .{answer.conflicts.len - shown});
            return;
        }
        shown += 1;
        try w.print("  {s}", .{conflict.item});
        if (conflict.name.len > 0) try w.print(" ({s})", .{conflict.name});
        try w.print(": {s}.", .{conflict.what});
        if (conflict.base) |value| try w.print(" base {s},", .{value});
        try w.print(" lane {s}, main {s}", .{ conflict.lane orelse "(not there)", conflict.main orelse "(not there)" });
        if (conflict.chosen) |side| try w.print(" -> {s}", .{@tagName(side)});
        try w.writeAll("\n");
    }
}

fn writeNotes(w: *std.Io.Writer, answer: *const api.MergeLaneAnswer) std.Io.Writer.Error!void {
    for (answer.notes, 0..) |note, index| {
        if (index == max_lines) {
            try w.print("  … and {d} more note(s).\n", .{answer.notes.len - index});
            return;
        }
        try w.print("  Note: {s}.\n", .{note});
    }
}
