//! `zigame body <dir> make|show assets/x.glb` (docs/PHYSICS.md → "A body from
//! a skeleton"): the physics body of a skinned model, fitted and saved beside
//! it or read back, the `make_body` and `get_body` ops. Prints each part with
//! its size, weight and joint, then what is wrong with the file. Exit 1 when
//! there is nothing to fit or to show, or a row that does nothing.
//! `zigame asset <dir> render assets/x.glb --body` draws it over the model.
//! And `zigame ragdolls <dir>`, who can fall with one (`runRagdolls`).
const std = @import("std");
const args_mod = @import("args.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const body_ops = @import("../ops/body_ops.zig");
const ragdoll_ops = @import("../ops/ragdoll_ops.zig");
const body_tools = @import("../mcp/body_tools.zig");
const standalone = @import("../runtime/standalone.zig");
const shell_word = @import("../util/shell_word.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;

/// The command.
pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return commands.exit_failure;
    defer session.deinit();
    const model = invocation.rest()[0];
    const answer = switch (invocation.body_action.?) {
        .make => session.ops().makeBody(init.gpa, .{ .model = model, .mass = invocation.mass orelse 0, .replace = invocation.force }),
        .show => session.ops().getBody(init.gpa, .{ .model = model }),
    };
    var report = answer catch |err| return command_session.describeOpsError(err, out);
    defer report.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try body_ops.writeJson(&json, &report);
        try out.writeByte('\n');
    } else if (!report.ok) {
        try out.print("zigame: {s}\n", .{report.refused});
    } else {
        try body_ops.writeText(out, &report);
        if (report.written) try out.print("saved; see it over the model with: zigame asset {f} render {f} --body\n", .{ shell_word.of(invocation.dir.?), shell_word.of(report.model) });
    }
    if (!report.ok) return commands.exit_failure;
    for (report.problems) |problem| if (problem.is_error) return commands.exit_failure;
    return commands.exit_ok;
}

/// `zigame ragdolls <dir> [--seconds N] [--json]` — every character of the
/// start scene that can fall: what carries it, its body, how it gets up, and
/// how it lies (`ragdoll_stats`). With --seconds the scene plays that long
/// headless first.
pub fn runRagdolls(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openScene(init, invocation.dir.?, out)) orelse return commands.exit_failure;
    defer session.deinit();
    if (invocation.seconds) |seconds| {
        try session.ops().setPlayState(.playing);
        _ = try standalone.runSession(session, .{
            .allocator = init.gpa,
            .io = init.io,
            .project_dir = session.project.root,
            .headless = true,
            .seconds = seconds,
        });
    }
    var result = session.ops().ragdollStats(init.gpa) catch |err| return command_session.describeOpsError(err, out);
    defer result.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try body_tools.writeRagdollStats(&json, &result, .{});
        try out.writeByte('\n');
    } else try ragdoll_ops.writeText(out, &result);
    for (result.ragdolls) |*row| if (row.problem.len > 0) return commands.exit_failure;
    return commands.exit_ok;
}
