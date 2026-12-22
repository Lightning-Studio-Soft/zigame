//! **The PermissionRequest hook's trust lookup** (`codex_hook`): Codex runs a
//! session hook only once it is trusted, and the hash it trusts is its own, so
//! the Codex host asks `codex app-server` (JSON-RPC on stdio; no model call, no
//! network) for the hook's key and hash through `hooks/list`, and turns the
//! answer into the `-c hooks.state=…` override that trusts exactly that hook.
//!
//! Blocking, and bounded: it runs on the host's own thread (started by
//! `CodexHost.spawn`, joined by the first `send`), with a reader thread for the
//! app-server's stdout and a deadline. ⚠ The rules of `editor/console_card.zig`
//! apply: the process is spawned, waited for and killed by the SAME thread
//! (this one), and the read end is moved out of the `Child` before a kill, so
//! the kill never closes a handle a blocked read is inside; the pipe is closed
//! under the reader only when a grandchild kept its write end open past a
//! bounded wait. ⚠ stdin stays open until the answer arrives: closed early,
//! the app-server answers `initialize` and exits without `hooks/list`
//! (captured on 0.155).
const std = @import("std");
const program_path = @import("../util/program_path.zig");
const codex_hook = @import("codex_hook.zig");
const stdin_writer = @import("stdin_writer.zig");

const Allocator = std.mem.Allocator;
const child_run = @import("../util/child_run.zig");
const log = @import("../util/log.zig").scoped(.agent);

/// How long the lookup may take before the session goes on without the hook
/// (the app-server answered in ~0.2 s on a test machine).
pub const default_timeout_ms: i64 = 15_000;
/// How long the reader may take to see EOF once the process should be gone.
const reader_exit_budget_ms: i64 = 2_000;

/// What the lookup found.
pub const Result = union(enum) {
    /// The `-c hooks.state={ "<key>" = { trusted_hash = "<hash>" } }`
    /// override (owned by the allocator given to `lookup`).
    trust_arg: []u8,
    /// Why there is no hook for this session, in words for the log.
    problem: []const u8,
};

/// Runs `argv` (`<codex> app-server -c <codex_hook.config_arg>`) in `cwd`,
/// asks it `hooks/list` for `cwd` and returns the trust override for our hook.
/// Never fails: every failure is a `.problem`.
pub fn lookup(allocator: Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8, timeout_ms: i64) Result {
    // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
    // working directory first unless told not to (util/program_path.zig).
    var child_environ = program_path.childEnviron(allocator) catch null;
    defer if (child_environ) |*map| map.deinit();
    var started = child_run.spawn(io, .{
        .argv = argv,
        .environ_map = if (child_environ) |*map| map else null,
        .cwd = .{ .path = cwd },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch |err| {
        log.info("codex app-server did not start for the hook's trust lookup: {s}", .{@errorName(err)});
        return .{ .problem = "codex app-server did not start" };
    };
    const child = &started.child;
    // The read end is ours from here on, so that a kill cannot close it under
    // the reader (see the file comment).
    const stdout = child.stdout.?;
    child.stdout = null;
    var state: ReaderState = .{ .allocator = allocator, .io = io };
    const reader = std.Thread.spawn(.{}, readAnswer, .{ &state, stdout }) catch {
        started.kill(io);
        stdout.close(io);
        return .{ .problem = "the trust lookup's reader thread did not start" };
    };

    if (child.stdin) |stdin| {
        const request = codex_hook.listRequest(allocator, cwd) catch null;
        if (request) |bytes| {
            defer allocator.free(bytes);
            // A process that already exited makes this a broken pipe; the
            // reader tells what it said anyway.
            stdin_writer.writeAll(stdin, io, bytes) catch {};
        }
    }

    const answered = state.waitFor(.answer_or_eof, timeout_ms);
    // Done asking: closing stdin is what lets the app-server exit.
    if (child.stdin) |stdin| {
        stdin.close(io);
        child.stdin = null;
    }
    if (state.waitFor(.eof, reader_exit_budget_ms)) {
        if (started.wait(io)) |_| {} else |err| log.debug("waiting for codex app-server failed: {s}", .{@errorName(err)});
    } else {
        started.kill(io);
        if (!state.waitFor(.eof, reader_exit_budget_ms)) {
            log.warn("the trust lookup's reader did not end within {d} ms of the kill; closing its pipe under it", .{reader_exit_budget_ms});
        }
    }
    stdout.close(io);
    reader.join();

    const answer = state.answer orelse return .{ .problem = if (answered) "codex app-server ended without answering hooks/list" else "codex app-server did not answer hooks/list in time" };
    switch (answer) {
        .found => |trust| {
            defer trust.deinit(allocator);
            const arg = codex_hook.trustArg(allocator, trust) catch return .{ .problem = "out of memory" };
            return .{ .trust_arg = arg };
        },
        .no_hook => return .{ .problem = "hooks/list did not list the editor's PermissionRequest hook" },
        .other_line => unreachable,
    }
}

/// What the reader thread and the lookup share.
const ReaderState = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// The `hooks/list` answer (never `.other_line`), once read.
    answer: ?codex_hook.ListAnswer = null,
    eof: bool = false,

    const Wait = enum { answer_or_eof, eof };

    /// Waits until `what` holds or `timeout_ms` passes; true when it holds.
    fn waitFor(self: *ReaderState, what: Wait, timeout_ms: i64) bool {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }).toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.holds(what)) {
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch return self.holds(what);
        }
        return true;
    }

    fn holds(self: *const ReaderState, what: Wait) bool {
        return switch (what) {
            .answer_or_eof => self.answer != null or self.eof,
            .eof => self.eof,
        };
    }
};

/// The reader thread: every stdout line through `codex_hook.parseTrust`
/// until the answer, then on to EOF (a drained pipe never blocks the child).
fn readAnswer(state: *ReaderState, file: std.Io.File) void {
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.readerStreaming(state.io, &buffer);
    var line: std.Io.Writer.Allocating = .init(state.allocator);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        const streamed = reader.interface.streamDelimiterEnding(&line.writer, '\n') catch break;
        const at_delimiter = reader.interface.bufferedLen() > 0;
        if (at_delimiter) reader.interface.toss(1);
        if (!at_delimiter and streamed == 0) break;
        state.mutex.lockUncancelable(state.io);
        const have_answer = state.answer != null;
        state.mutex.unlock(state.io);
        if (have_answer) continue;
        const answer = codex_hook.parseTrust(state.allocator, line.written()) catch continue;
        if (answer == .other_line) continue;
        state.mutex.lockUncancelable(state.io);
        state.answer = answer;
        state.changed.broadcast(state.io);
        state.mutex.unlock(state.io);
    }
    state.mutex.lockUncancelable(state.io);
    state.eof = true;
    state.changed.broadcast(state.io);
    state.mutex.unlock(state.io);
}

test {
    _ = @import("codex_trust_tests.zig");
}
