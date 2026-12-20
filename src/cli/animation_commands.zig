//! `zigame animation <dir> states <entity> [--frames N] [--json]`: where a
//! character's animation state machine is (the `animation_states` op,
//! docs/RENDERING.md → "Animation" → "State machines"). A fresh process
//! opens the scene stopped, so `--frames N` plays it N frames first (from a
//! snapshot, as `step` does) and lists the transitions those frames took.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const mcp_tools = @import("../mcp/tools.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;

/// Report one character's machine, after `--frames` frames of play.
pub fn runAnimation(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const entity = (try command_session.parseEntity(invocation.rest()[0], out)) orelse return exit_usage;
    const session = (try command_session.openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    switch (invocation.animation_action.?) {
        .states => {
            const frames = invocation.frames orelse 0;
            if (frames > 0) session.ops().step(frames) catch |err| return command_session.describeOpsError(err, out);
            const report = session.ops().animationStates(arena, .{
                .entity = entity,
                .frames = @max(frames, 1),
            }) catch |err| return command_session.describeOpsError(err, out);
            if (invocation.json) {
                var document: std.Io.Writer.Allocating = .init(arena);
                var json: std.json.Stringify = .{ .writer = &document.writer };
                try mcp_tools.writeAnimationStates(&json, report);
                try out.print("{s}\n", .{document.written()});
                return exit_ok;
            }
            try writeText(report, frames, out);
        },
    }
    return exit_ok;
}

/// The report as lines a person reads.
fn writeText(report: api.AnimationStatesReport, frames: u32, out: *Writer) !void {
    try out.print("{d} \"{s}\": {s}", .{ report.entity, report.name, report.machine });
    if (!report.loaded) try out.writeAll(" (cannot be read: `zigame check` says why)");
    try out.print(", frame {d}\n", .{report.frame});
    for (report.rows) |row| {
        const layer = if (row.layer.len == 0) "Animator" else row.layer;
        if (!row.started) {
            try out.print("  {s}: starts in {s} ({s})\n", .{ layer, row.state, row.clip });
            continue;
        }
        try out.print("  {s}: {s} ({s}) {d:.2} s", .{ layer, row.state, row.clip, row.time });
        if (row.from.len != 0) try out.print(", leaving {s} ({d:.0}%)", .{ row.from, row.fade * 100 });
        try out.writeAll("\n");
    }
    for (report.parameters) |parameter| {
        try out.print("  {s} ({s}) = {d}{s}\n", .{ parameter.name, parameter.kind, parameter.value, if (parameter.set) "" else " (default)" });
    }
    if (frames > 0) try out.print("transitions in {d} frame(s): {d}\n", .{ frames, report.taken.len + report.older });
    for (report.taken) |taken| {
        const layer = if (taken.layer.len == 0) "Animator" else taken.layer;
        try out.print("  {d} frame(s) ago, {s}: {s} -> {s} when {s}\n", .{ taken.frames_ago, layer, taken.from, taken.to, if (taken.when.len == 0) "(always)" else taken.when });
    }
}
