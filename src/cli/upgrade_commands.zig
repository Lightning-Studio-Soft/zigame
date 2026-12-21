//! **`zigame upgrade`**: an upgrade tried on a copy, compared, then taken as
//! one checkpoint (docs/PACKAGING.md → "Upgrading a project"). Every step is
//! `ops/upgrade_ops.zig`'s; this waits for the try, prints the report in
//! words, and takes it unless `--try` asked to stop there.
const std = @import("std");
const args_mod = @import("args.zig");
const ops_mod = @import("../ops/ops.zig");
const upgrade_ops = @import("../ops/upgrade_ops.zig");
const upgrade = @import("../project/upgrade.zig");
const command_session = @import("command_session.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const Session = ops_mod.Session;
const exit_ok: u8 = 0;
const exit_failure: u8 = 1;

/// How many differences the words show; `--json` has them all.
pub const words_limit = 20;

/// `zigame upgrade <dir> [again|report|take|leave] [--to <version>] [--try]`.
pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return runWith(init.arena.allocator(), init.io, session, invocation, out);
}

/// `run` on a Session already open: what a test calls.
pub fn runWith(arena: std.mem.Allocator, io: std.Io, session: *Session, invocation: Invocation, out: *Writer) !u8 {
    const action = invocation.upgrade_action orelse .start;
    var answer = try upgrade_ops.act(session, arena, .{ .action = action, .to = invocation.to, .detail = true });
    if (action == .start or action == .again) {
        if (!std.mem.eql(u8, answer.state, "started")) return finish(arena, answer, invocation, out);
        if (!invocation.json) try out.print("zigame upgrade: {s} → {s}, tried on a copy at {s}\n", .{ answer.from, answer.to, answer.copy });
        try wait(io, session, invocation.json, out);
        answer = try upgrade_ops.act(session, arena, .{ .action = .report, .detail = true });
        if (action == .start and !invocation.try_only and std.mem.eql(u8, answer.state, "reported")) {
            if (!invocation.json) try writeReport(answer, out);
            const taken = try upgrade_ops.act(session, arena, .{ .action = .take });
            if (!invocation.json) {
                try out.print("{s}\n", .{taken.note});
                if (std.mem.eql(u8, taken.state, "taken")) try out.print("Undo it with `zigame undo {s}`.\n", .{invocation.dir.?});
                try out.flush();
                return if (std.mem.eql(u8, taken.state, "taken")) exit_ok else exit_failure;
            }
            var both = taken;
            both.report = answer.report;
            both.differences = answer.differences;
            return finish(arena, both, invocation, out);
        }
    }
    return finish(arena, answer, invocation, out);
}

/// Print `answer` (JSON or words) and choose the exit code: 1 for a refusal
/// or a try that failed.
fn finish(arena: std.mem.Allocator, answer: upgrade_ops.Answer, invocation: Invocation, out: *Writer) !u8 {
    const good = !std.mem.eql(u8, answer.state, "refused") and !std.mem.eql(u8, answer.state, "failed");
    if (invocation.json) {
        try out.print("{s}\n", .{try upgrade_ops.answerJson(arena, answer)});
        return if (good) exit_ok else exit_failure;
    }
    if (answer.report != null) {
        try writeReport(answer, out);
        if (std.mem.eql(u8, answer.state, "reported")) {
            const dir = invocation.dir.?;
            try out.print("Take it: `zigame upgrade {s} take`. Leave it: `zigame upgrade {s} leave`. Fix the copy, then `zigame upgrade {s} again`.\n", .{ dir, dir, dir });
        }
    } else {
        try out.print("{s}{s}\n", .{ if (good) "" else "zigame: ", answer.note });
        if (answer.copy.len > 0 and !std.mem.eql(u8, answer.state, "left")) try out.print("The copy: {s}\n", .{answer.copy});
    }
    return if (good) exit_ok else exit_failure;
}

fn writeReport(answer: upgrade_ops.Answer, out: *Writer) !void {
    try upgrade.writeWords(out, answer.report.?, words_limit);
    try out.print("The copy: {s}\n", .{answer.copy});
}

/// Wait for the try, saying each phase as it starts.
fn wait(io: std.Io, session: *Session, quiet: bool, out: *Writer) !void {
    var said: ?upgrade_ops.Phase = null;
    while (upgrade_ops.progress(session)) |phase| {
        if (!quiet and said != phase) {
            try out.print("  {s}…\n", .{phase.words()});
            try out.flush();
            said = phase;
        }
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
}

test {
    _ = @import("upgrade_commands_tests.zig");
}
