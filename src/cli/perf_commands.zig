//! `zigame perf`: why a game is slow (`runPerf`, the `perfReport` op,
//! docs/TESTING.md → "Why is it slow?"), with `--memory` what holds its memory
//! (the `memoryReport` op, "What holds the memory?"), and with `ls` or `set`
//! the budgets it is held to (`settings_commands.runPerfSettings`).
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const settings_commands = @import("settings_commands.zig");
const headless = @import("../gpu/headless.zig");
const frame_report = @import("../harness/frame_report.zig");
const memory_report = @import("../harness/memory_report.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;

/// `zigame perf <dir>`: play the game headless, go back to its slowest second,
/// and say what is behind it, the answer first. A slow game is no failure of
/// the command: `zigame check` is what fails on a budget.
pub fn runPerf(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    if (invocation.perf_action != null) return settings_commands.runPerfSettings(init, invocation, out);
    const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return commands.exit_failure;
    defer session.deinit();
    // The picture is half of the answer, and no GPU is no reason to keep the
    // other half back.
    var renderer: ?headless.SessionRenderer = headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| none: {
        std.log.scoped(.perf).warn("no GPU here ({s}): the report has the CPU's side only", .{@errorName(err)});
        break :none null;
    };
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| {
        live.world.warmUp();
        session.setRenderer(live.renderer());
    }
    const arena = init.arena.allocator();
    if (invocation.memory) return runMemory(session.ops(), arena, invocation, out);
    const replaying = invocation.replay != null;
    // Far enough to have the frame asked for, when nobody says how far.
    const reach: u32 = @intCast(@min(if (invocation.frame) |number| number +| 1 else 0, api.max_bench_frames));
    const answer = session.ops().perfReport(arena, .{
        .frames = invocation.frames orelse if (replaying) 0 else @max(api.default_perf_frames, reach),
        .replay = invocation.replay orelse "",
        .frame = invocation.frame,
        .scene = invocation.scene orelse "",
        .width = invocation.render_width orelse 0,
        .height = invocation.render_height orelse 0,
        .allow_outside_project = true,
    }) catch |err| return command_session.describeOpsError(err, out);
    if (!invocation.json) {
        try frame_report.writeText(out, &answer.report);
        return commands.exit_ok;
    }
    var json: std.json.Stringify = .{ .writer = out };
    try json.beginObject();
    try frame_report.writeJson(&json, arena, &answer.report, .{ .tables = true });
    try json.endObject();
    try out.writeByte('\n');
    return commands.exit_ok;
}

/// `zigame perf <dir> --memory`: what the game keeps, and what grew at every look.
fn runMemory(ops: api.Ops, arena: std.mem.Allocator, invocation: Invocation, out: *Writer) !u8 {
    const answer = ops.memoryReport(arena, .{
        .frames = invocation.frames orelse if (invocation.replay != null) 0 else api.default_memory_frames,
        .replay = invocation.replay orelse "",
        .scene = invocation.scene orelse "",
        .width = invocation.render_width orelse 0,
        .height = invocation.render_height orelse 0,
        .allow_outside_project = true,
    }) catch |err| return command_session.describeOpsError(err, out);
    if (!invocation.json) {
        try memory_report.writeText(out, &answer.report);
        return commands.exit_ok;
    }
    var json: std.json.Stringify = .{ .writer = out };
    try json.beginObject();
    try memory_report.writeJson(&json, arena, &answer.report, .{});
    try json.endObject();
    try out.writeByte('\n');
    return commands.exit_ok;
}
