//! **A child's stdin, written by a thread of its own**, so the frame never
//! waits on a pipe. A pipe takes only so much before its reader reads: 4,096
//! bytes on Windows (the pinned std's `windowsCreatePipe` quota), 16 to 64
//! KiB on macOS and Linux. Written on the frame's thread, a prompt past that
//! held the editor until the CLI read it — a cold start of npm's `codex.cmd`
//! (cmd.exe, then node, then codex.exe), or an agent busy elsewhere.
//!
//! `write` queues a copy and returns; the thread writes the copies in the
//! order they came, then, once asked (`close`), closes the pipe: what an
//! exec turn waits for to begin. A write that fails (the child is gone)
//! drops the rest, and later `write`s say so. A write that would leave more
//! than `max_queued_bytes` waiting for the child is refused (`error.Full`):
//! the ones before and after it still go, in order. `finish` waits a moment for
//! the thread; one still stuck in a write past that (a child that neither
//! reads nor ends) frees the writer itself when the write ends.
//!
//! Every host that writes a child's stdin goes through it: the agent
//! adapters (`claude.zig`, `codex.zig`, `gemini.zig`), the lane workers
//! (`lanes/workers.zig`) and the chat's console cards
//! (`editor/console_card.zig`).
const std = @import("std");
const builtin = @import("builtin");
const log = @import("../util/log.zig").scoped(.agent);

const Allocator = std.mem.Allocator;

/// **Writes all of `bytes` to a child's stdin**: a child that has closed its
/// end makes it `error.BrokenPipe` on every system. On Windows a synchronous
/// pipe is written here: once the child has closed its end the pipe is
/// closing (STATUS_PIPE_CLOSING), which the pinned std has no error for, so it
/// answers with a stack trace in a Debug build.
pub fn writeAll(file: std.Io.File, io: std.Io, bytes: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        if (!file.flags.nonblocking) return writeAllWindows(file.handle, bytes);
    }
    return file.writeStreamingAll(io, bytes);
}

fn writeAllWindows(handle: std.os.windows.HANDLE, bytes: []const u8) error{ BrokenPipe, Unexpected }!void {
    const windows = std.os.windows;
    var index: usize = 0;
    while (index < bytes.len) {
        const chunk = bytes[index..][0..@min(bytes.len - index, std.math.maxInt(u32))];
        var io_status: windows.IO_STATUS_BLOCK = undefined;
        switch (windows.ntdll.NtWriteFile(handle, null, null, null, &io_status, chunk.ptr, @intCast(chunk.len), null, null)) {
            .SUCCESS => {
                if (io_status.Information == 0) return error.Unexpected;
                index += io_status.Information;
            },
            .PIPE_BROKEN, .PIPE_CLOSING => return error.BrokenPipe,
            // A handle opened for synchronous I/O is done when the call returns.
            .PENDING => unreachable,
            else => |status| {
                log.debug("a child's stdin refused a write: NTSTATUS 0x{x}", .{@backingInt(status)});
                return error.Unexpected;
            },
        }
    }
}

/// How long `finish` waits for the thread. A child that is gone fails every
/// write at once, so only one that is still alive and not reading takes it.
pub const finish_wait_ms: i64 = 500;

/// The most a writer holds for its child before it refuses a write
/// (`StdinWriter.write`): a child that never reads would otherwise grow the
/// queue without end.
pub const max_queued_bytes: usize = 64 * 1024 * 1024;

/// A child's stdin and the thread that writes it. Heap-allocated: the thread
/// keeps its address. `finish` frees it, or leaves that to the thread.
pub const StdinWriter = struct {
    allocator: Allocator,
    /// Its own `Io`: the thread may outlive the host that started it, and that
    /// host's `Io`.
    threaded: std.Io.Threaded,
    io: std.Io,
    /// The child's stdin, owned: only the thread writes and closes it.
    file: std.Io.File,
    /// What a log line calls the child ("codex", "a lane's worker"): a literal,
    /// since the thread may outlive the host that started it.
    label: []const u8,
    mutex: std.Io.Mutex = .init,
    /// Broadcast on a write, on `close`, once the queue is all taken
    /// (`waitTaken`) and when the thread ends (`waitEnded`).
    changed: std.Io.Condition = .init,
    /// Owned copies, in the order `write` took them.
    queue: std.ArrayList([]u8) = .empty,
    /// Bytes queued or being written (`pendingBytes`).
    pending: usize = 0,
    /// The most `pending` may reach (`max_queued_bytes`).
    limit: usize,
    /// No more writes: the pipe closes once the queue is written.
    closing: bool = false,
    /// A write failed: the child no longer reads.
    broken: bool = false,
    /// The thread closed the pipe and returns.
    thread_done: bool = false,
    /// `finish` stopped waiting: the thread frees the writer when it ends.
    left_alone: bool = false,
    thread: std.Thread = undefined,

    pub const Error = error{
        OutOfMemory,
        /// `close` was called, or a write failed: the child no longer reads.
        Closed,
        /// The write would leave more than the limit waiting for the child.
        Full,
    };

    /// Takes `file` (a child's stdin, which the caller no longer closes) and
    /// starts the thread, holding at most `max_queued_bytes` for the child.
    /// On an error the file is left to the caller.
    pub fn start(allocator: Allocator, file: std.Io.File, label: []const u8) error{ OutOfMemory, SystemResources }!*StdinWriter {
        return startLimited(allocator, file, label, max_queued_bytes);
    }

    /// `start`, holding at most `limit` bytes for the child.
    pub fn startLimited(allocator: Allocator, file: std.Io.File, label: []const u8, limit: usize) error{ OutOfMemory, SystemResources }!*StdinWriter {
        const self = try allocator.create(StdinWriter);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .threaded = .init_single_threaded, .io = undefined, .file = file, .label = label, .limit = limit };
        self.io = self.threaded.io();
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return error.SystemResources;
        return self;
    }

    /// Queues a copy of `bytes` for the child; never waits on the pipe. A
    /// write that would leave more than the limit waiting is refused, and the
    /// log says so.
    pub fn write(self: *StdinWriter, bytes: []const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing or self.broken) return error.Closed;
        // `pending` never passes `limit`, so this cannot wrap.
        if (bytes.len > self.limit - self.pending) {
            log.warn("{s} has {d} bytes of its stdin unread: a write of {d} more is refused (the limit is {d})", .{ self.label, self.pending, bytes.len, self.limit });
            return error.Full;
        }
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.queue.append(self.allocator, copy);
        self.pending += copy.len;
        self.changed.broadcast(self.io);
    }

    /// Closes the child's stdin once everything queued is written. Never
    /// waits.
    pub fn close(self: *StdinWriter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closing = true;
        self.changed.broadcast(self.io);
    }

    /// Whether `close` was called.
    pub fn isClosing(self: *StdinWriter) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.closing;
    }

    /// Bytes queued and not yet taken by the child.
    pub fn pendingBytes(self: *StdinWriter) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending;
    }

    /// Waits until the thread has taken every queued write: written, or
    /// dropped once one failed (`write` then says `error.Closed`).
    pub fn waitTaken(self: *StdinWriter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.pending > 0) self.changed.waitUncancelable(self.io, &self.mutex);
    }

    /// Waits until the thread has closed the pipe and ended, which it does
    /// once `close` was called and the queue is taken; `finish` then only
    /// joins it.
    pub fn waitEnded(self: *StdinWriter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.thread_done) self.changed.waitUncancelable(self.io, &self.mutex);
    }

    /// Closes the pipe once the queue is written and frees the writer,
    /// waiting at most `finish_wait_ms` for the thread (`finishWithin`).
    /// Call it once the child is gone or killed.
    pub fn finish(self: *StdinWriter) void {
        self.finishWithin(finish_wait_ms);
    }

    /// `finish`, waiting at most `limit_ms`: past that the thread, still in
    /// a write, frees the writer when the write ends (the child reads or
    /// ends). The writer is not used after this either way.
    pub fn finishWithin(self: *StdinWriter, limit_ms: i64) void {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } }).toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.changed.broadcast(self.io);
        while (!self.thread_done) self.changed.waitTimeout(self.io, &self.mutex, deadline) catch break;
        const done = self.thread_done;
        if (!done) self.left_alone = true;
        // Copied under the lock: once it is let go, the thread may free `self`.
        const thread = self.thread;
        const label = self.label;
        self.mutex.unlock(self.io);
        if (done) {
            thread.join();
            self.destroy();
        } else {
            log.warn("{s} does not read its stdin; its writer is left to end alone", .{label});
            thread.detach();
        }
    }

    fn destroy(self: *StdinWriter) void {
        for (self.queue.items) |copy| self.allocator.free(copy);
        self.queue.deinit(self.allocator);
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    fn run(self: *StdinWriter) void {
        var batch: std.ArrayList([]u8) = .empty;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.closing) self.changed.waitUncancelable(self.io, &self.mutex);
            if (self.queue.items.len == 0) {
                self.mutex.unlock(self.io);
                break;
            }
            // The whole queue at once, in order: `write` appends to a fresh one.
            std.mem.swap(std.ArrayList([]u8), &batch, &self.queue);
            var failed = self.broken;
            self.mutex.unlock(self.io);

            for (batch.items) |copy| {
                if (!failed) writeAll(self.file, self.io, copy) catch |err| {
                    log.debug("{s} took no more input: {s}", .{ self.label, @errorName(err) });
                    failed = true;
                };
                self.mutex.lockUncancelable(self.io);
                self.pending -= copy.len;
                if (failed) self.broken = true;
                if (self.pending == 0) self.changed.broadcast(self.io);
                self.mutex.unlock(self.io);
                self.allocator.free(copy);
            }
            batch.clearRetainingCapacity();
        }
        batch.deinit(self.allocator);
        self.file.close(self.io);

        self.mutex.lockUncancelable(self.io);
        self.thread_done = true;
        const left_alone = self.left_alone;
        self.changed.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (left_alone) self.destroy();
    }
};

test {
    _ = @import("stdin_writer_tests.zig");
}
