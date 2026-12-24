//! **`zigame upgrade`**: an upgrade tried on a copy, compared, then taken as
//! one checkpoint (docs/PACKAGING.md → "Upgrading a project"). Every step is
//! `ops/upgrade_ops.zig`'s; this waits for the try, prints the report in
//! words, and takes it unless `--try` asked to stop there.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const upgrade_ops = @import("../ops/upgrade_ops.zig");
const upgrade = @import("../project/upgrade.zig");
const shell_word = @import("../util/shell_word.zig");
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
    var steps: Steps = .{ .session = session, .arena = arena, .out = if (invocation.json) null else out };
    var answer = try steps.act(.{ .action = action, .to = invocation.to, .detail = true });
    if (action == .start or action == .again) {
        if (!std.mem.eql(u8, answer.state, "started")) return finish(arena, answer, invocation, out);
        if (!invocation.json) try out.print("zigame upgrade: {s} → {s}, tried on a copy at {s}\n", .{ answer.from, answer.to, answer.copy });
        try wait(io, session, invocation.json, out);
        answer = try steps.act(.{ .action = .report, .detail = true });
        if (action == .start and !invocation.try_only and std.mem.eql(u8, answer.state, "reported")) {
            if (!invocation.json) try writeReport(answer, out);
            const taken = try steps.act(.{ .action = .take });
            if (!invocation.json) {
                try out.print("{s}\n", .{taken.note});
                if (std.mem.eql(u8, taken.state, "taken")) try out.print("Undo it with `zigame undo {f}`.\n", .{shell_word.of(invocation.dir.?)});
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

/// The steps of one command. What one of them put back into the project comes
/// before anything else that is said: at once in words, and as JSON in the
/// last answer, the only one there is.
const Steps = struct {
    session: *Session,
    arena: std.mem.Allocator,
    /// Null for JSON.
    out: ?*Writer,
    put_back: ?[]const u8 = null,

    fn act(self: *Steps, request: api.UpgradeRequest) !upgrade_ops.Answer {
        var answer = try upgrade_ops.act(self.session, self.arena, request);
        if (answer.put_back) |words| {
            self.put_back = words;
            if (self.out) |out| try out.print("{s}\n", .{words});
        }
        answer.put_back = self.put_back;
        return answer;
    }
};

/// Whether the command did what it was asked to do.
fn isDone(state: []const u8, action: api.UpgradeAction) bool {
    if (std.mem.eql(u8, state, "refused") or std.mem.eql(u8, state, "failed")) return false;
    return switch (action) {
        // With no try to go on from, nothing is written and nothing is played.
        .take => std.mem.eql(u8, state, "taken"),
        .again => !std.mem.eql(u8, state, "none"),
        .start, .report, .leave => true,
    };
}

/// Print `answer` (JSON or words) and choose the exit code: 1 for a refusal,
/// a try that failed, and a step that had no try to go on from.
fn finish(arena: std.mem.Allocator, answer: upgrade_ops.Answer, invocation: Invocation, out: *Writer) !u8 {
    const action = invocation.upgrade_action orelse .start;
    const good = isDone(answer.state, action);
    if (invocation.json) {
        try out.print("{s}\n", .{try upgrade_ops.answerJson(arena, answer)});
        return if (good) exit_ok else exit_failure;
    }
    if (answer.report != null) {
        try writeReport(answer, out);
        if (std.mem.eql(u8, answer.state, "reported")) {
            const dir = shell_word.of(invocation.dir.?);
            try out.print("Take it: `zigame upgrade {f} take`. Leave it: `zigame upgrade {f} leave`. Fix the copy, then `zigame upgrade {f} again`.\n", .{ dir, dir, dir });
        }
    } else {
        try out.print("{s}{s}\n", .{ if (good) "" else "zigame: ", answer.note });
        if (answer.copy.len > 0 and !std.mem.eql(u8, answer.state, "left")) try out.print("The copy: {s}\n", .{answer.copy});
        if (std.mem.eql(u8, answer.state, "failed")) try writeNext(answer, invocation, out);
    }
    return if (good) exit_ok else exit_failure;
}

/// What there is to do after a try that stopped. One that stopped before there
/// was a copy to play may have left nothing that `again` could go on from.
fn writeNext(answer: upgrade_ops.Answer, invocation: Invocation, out: *Writer) !void {
    try out.writeAll("The project is as it was. ");
    if (answer.copy.len == 0 and (invocation.upgrade_action orelse .start) == .start) return out.writeAll("Once that is seen to, give the same command again.\n");
    const dir = shell_word.of(invocation.dir.?);
    try out.print("Try again: `zigame upgrade {f} again`. Leave it: `zigame upgrade {f} leave`.\n", .{ dir, dir });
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
