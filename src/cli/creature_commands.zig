//! The text and exit status for zigame check-creature.
const std = @import("std");
const commands = @import("commands.zig");
const session_mod = @import("command_session.zig");
const Invocation = @import("args.zig").Invocation;

pub fn run(init: std.process.Init, invocation: Invocation, out: *std.Io.Writer) !u8 {
    const dir = invocation.dir.?;
    const session = (if (invocation.entity != null) try session_mod.openScene(init, dir, out) else try session_mod.openSession(init, dir, out)) orelse return commands.exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const result = session.ops().checkCreature(arena, .{
        .entity = invocation.entity,
        .model = if (invocation.entity == null) invocation.rest()[0] else null,
        .out = invocation.out orelse ".zigame/creature",
    }) catch |err| return session_mod.describeOpsError(err, out);
    defer result.deinit();
    const report = result.report;
    if (invocation.json) {
        try out.print("{s}\n", .{try std.json.Stringify.valueAlloc(arena, report, .{ .emit_null_optional_fields = false })});
    } else {
        for (report.findings) |row| {
            try out.print("{s} {s} - {s}, {d:.4} {s} (limit {d:.4}). {s}\n", .{ @tagName(row.state), row.part, row.what, row.value, row.unit, row.limit, row.hint });
            for (row.where) |place| {
                try out.print("  {s} ({d:.3} {d:.3} {d:.3}), {d:.4}", .{ place.bone, place.at[0], place.at[1], place.at[2], place.amount });
                if (place.peak) |peak| try out.print(" ({d:.4})", .{peak});
                try out.writeByte('\n');
            }
        }
        for (report.excused) |region| try out.print("Excused by {s} - {d:.3} mm of valleys, {d:.3} cm2 bald, {d:.3} cm2 abrupt.\n", .{ region.name, region.valley_mm, region.bald_cm2, region.jump_cm2 });
        for (report.skipped) |reason| try out.print("Skipped - {s}\n", .{reason});
        try out.print("{s}, fur {s}. {d} failed, {d} warnings.\n{s}\n{s}\n", .{ report.part, report.fur, report.failed, report.warnings, report.marks, report.json });
        try out.writeAll("Ask fresh eyes to judge charm, likeness and motion against the drawing (--questions).\n");
        if (invocation.questions) for (report.questions, 1..) |question, index| try out.print("{d}. {s}\n", .{ index, question });
    }
    return if (report.failed > 0) commands.exit_failure else commands.exit_ok;
}
