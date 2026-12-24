//! A chat entry that runs one command as a child process and streams its
//! stdout/stderr into a capped ring of lines (Install / Sign in).
//!
//! Heap-allocated (`start`/`destroy`): two reader threads keep this struct's
//! address, the same pattern as `agent/claude.zig`'s `ClaudeHost`. Lines are
//! pushed straight into the ring under a plain mutex — no event queue, no
//! per-frame `poll` — so the chat pane just reads a locked snapshot at draw
//! time (`lockLines`/`Snapshot`). Nothing allocates while idle or while
//! drawing; a line longer than `max_line_len` is cut, and the oldest line is
//! dropped once `max_lines` is exceeded.
//!
//! `stop()` kills the process by its OS handle/PID (`std.process.Child.kill`,
//! which blocks until the OS confirms termination) and joins the reader
//! threads — the same short, deterministic block `ClaudeHost.stop` /
//! `CodexHost.stop` already accept as a teardown cost, not a per-frame one.
//! **The order matters:** `Child.kill` closes stdout and stderr as part of its
//! cleanup, and both reader threads are blocked *inside* those two handles, so
//! `stop` takes the pipe ends out of the `Child` first (see `terminate`), kills,
//! waits for the readers to see EOF, joins them, and closes the pipes last.
//!
//! `sendLine` only queues: a thread of its own writes the child's stdin
//! (`agent/stdin_writer.zig`), so a line to a child that is not reading yet
//! never holds the frame.
const std = @import("std");
const builtin = @import("builtin");
const discover = @import("discover.zig");
const agent_api = @import("api.zig");
const launch = @import("launch.zig");
const ways = @import("ways.zig");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");
const secret_words = @import("../util/secret_words.zig");
const blocking_io = @import("../util/blocking_io.zig");
const StdinWriter = @import("stdin_writer.zig").StdinWriter;
const process_tree = @import("process_tree.zig");
const log = @import("../util/log.zig").scoped(.chat);

const Allocator = std.mem.Allocator;

/// Output lines kept; the oldest is dropped once this is exceeded.
pub const max_lines = 400;
/// Longest line kept. It is also the reader's whole line buffer: output that
/// runs past it is pushed as one line and the rest continues as the next, so a
/// `\r`-only progress bar (npm, curl — output that never sends a `\n` at all)
/// costs a fixed 512 bytes instead of growing the heap for as long as it runs.
pub const max_line_len = 512;

const is_windows = builtin.os.tag == .windows;

/// How long `stop` waits for the reader threads to see EOF after the child was
/// killed, before it closes the pipes under them anyway. The child is dead by
/// then, so this only expires when a **grandchild** inherited the write end
/// (`npm` on Windows is `npm.cmd` → `cmd.exe` → `node.exe`) and the card did
/// not end it (`StartOptions.whole_tree`). On Windows closing the read end
/// then unblocks the reader; elsewhere nothing does, and the readers are left
/// to end alone (`ConsoleProcess.leaveReaders`), with memory that is never
/// freed. A test's memory is taken back when it ends, so there a stop also
/// waits for a reader the machine only runs late.
pub const reader_exit_budget_ms: i64 = if (builtin.is_test) 60_000 else 2_000;

/// Longest link a console card keeps (the first `https://…` its output
/// printed): an OAuth link with a PKCE challenge and a state is ~400
/// characters, and one longer than a line (`max_line_len`) is joined back from
/// the pieces the reader cut it into.
pub const max_link_bytes = 2048;

/// What the child's stdin is.
pub const StdinMode = enum {
    /// Nothing is ever written: the child reads EOF at once.
    ignore,
    /// A pipe the card writes lines into (`ConsoleProcess.sendLine`) — a
    /// sign-in that waits for "Paste code here if prompted >".
    pipe,
};

/// How `ConsoleProcess.startWith` runs its child.
pub const StartOptions = struct {
    stdin: StdinMode = .ignore,
    /// Stopping it ends everything it started too (an installer's own
    /// children). Off for a sign-in, which may have started the person's
    /// browser.
    whole_tree: bool = false,
    /// The longest `stop` waits for its readers.
    reader_exit_ms: i64 = reader_exit_budget_ms,
    /// The child's whole environment, in place of this process's own
    /// (`agent/maker_install.zig` sends an installer's downloads to a folder of its run).
    environ: ?*const std.process.Environ.Map = null,
    /// A maker's sign-in: of the links it prints only one on this maker's own hosts is kept
    /// (`agent/ways.zig`), and its code for a page on another device is.
    maker: ?agent_api.Provider = null,
};

/// Where a console process is in its life.
pub const Status = enum {
    running,
    /// Exited on its own; `exit_code` is set.
    exited,
    /// `stop()` ended it before it exited on its own.
    stopped,
    /// The process could not even be started (bad executable, no reader
    /// thread could be spawned, ...); the one line explains why.
    failed_to_start,
};

/// A point-in-time read of a process's state, cheap to copy and draw from.
pub const StatusInfo = struct {
    status: Status,
    exit_code: ?i32,
    /// Milliseconds since `start()`; frozen once the process is no longer running.
    elapsed_ms: i64,
};

const Line = struct {
    len: u16 = 0,
    text: [max_line_len]u8 = undefined,

    fn slice(self: *const Line) []const u8 {
        return self.text[0..self.len];
    }
};

/// The child's stdout/stderr read ends while they are owned by this struct
/// rather than by the `std.process.Child` (see `ConsoleProcess.terminate`).
const Pipes = struct {
    stdout: ?std.Io.File = null,
    stderr: ?std.Io.File = null,
};

pub const ConsoleProcess = struct {
    allocator: Allocator,
    /// Own blocking `Io`: the reader threads and the caller thread (`stop`)
    /// touch it concurrently, so it must not be the process-wide
    /// single-caller-thread one in `util/blocking_io.zig`.
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    lines: [max_lines]Line = undefined,
    /// Ring buffer bookkeeping (the same shape as `ops/log_buffer.zig`).
    head: usize = 0,
    count: usize = 0,
    dropped: u64 = 0,
    status: Status = .running,
    exit_code: ?i32 = null,
    child: ?std.process.Child = null,
    /// What `child` started, when it leads a tree (`StartOptions.whole_tree`).
    tree: ?process_tree.ProcessTree = null,
    /// Its readers never saw the end of the pipes: they still use this
    /// struct, so it is never freed (`leaveReaders`).
    left_alone: bool = false,
    /// `StartOptions.reader_exit_ms`.
    reader_exit_ms: i64 = reader_exit_budget_ms,
    /// The pipe read ends, moved out of `child` by `terminate` so that
    /// `Child.kill`'s cleanup cannot close them while a reader thread is
    /// blocked inside one; `closePipes` releases them after the join.
    pipes: Pipes = .{},
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    start_ms: i64 = 0,
    /// Set once the process is no longer running, so `elapsedMs` freezes.
    end_ms: ?i64 = null,
    /// Owned copy shown as the card's header.
    command: []u8,
    /// The child's stdin is a pipe the card writes to (`sendLine`).
    accepts_input: bool = false,
    /// That pipe, written by a thread of its own (`agent/stdin_writer.zig`).
    stdin_writer: ?*StdinWriter = null,
    /// **The first link the output printed** (`https://…` up to whitespace),
    /// under `mutex`: what the sign-in card shows whole, with Open and Copy
    /// link, however narrow the card is.
    link_buffer: [max_link_bytes]u8 = undefined,
    link_len: usize = 0,
    /// The link ran to the end of a line the reader CUT (`max_line_len`): the
    /// next piece continues it.
    link_continues: bool = false,
    /// The link is whole: later output is not looked at.
    link_done: bool = false,
    /// `StartOptions.maker`, and the code it printed.
    maker: ?agent_api.Provider = null,
    code_buffer: [ways.max_code_len]u8 = undefined,
    code_len: usize = 0,

    /// Spawn `argv` in `cwd` with nothing on its stdin (`startWith`).
    pub fn start(allocator: Allocator, argv: []const []const u8, cwd: []const u8, display: []const u8) Allocator.Error!*ConsoleProcess {
        return startWith(allocator, argv, cwd, display, .{});
    }

    /// Spawn `argv` in `cwd`. `display` is copied for the card's header (the
    /// caller's buffer need not outlive this call). Never fails except
    /// `OutOfMemory`: a spawn error still returns a live pointer with
    /// `.status = .failed_to_start` and the error as its one line, so the
    /// caller always has a card to draw rather than a special case to handle.
    pub fn startWith(allocator: Allocator, argv: []const []const u8, cwd: []const u8, display: []const u8, options: StartOptions) Allocator.Error!*ConsoleProcess {
        const self = try allocator.create(ConsoleProcess);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threaded = .init_single_threaded,
            .io = undefined,
            .command = try allocator.dupe(u8, display),
            .reader_exit_ms = options.reader_exit_ms,
            .maker = options.maker,
        };
        self.threaded.allocator = allocator;
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.io = self.threaded.io();
        self.start_ms = nowMs(self.io);

        // The program comes from PATH, never from `cwd` (the project), and a
        // `cmd.exe` child is told not to search `cwd` either
        // (`util/program_path.zig`).
        if (argv.len == 0) {
            self.failStart("could not start: nothing to run", .{});
            return self;
        }
        const program = (try program_path.find(allocator, self.io, argv[0])) orelse {
            self.failStart("could not start: {s} is not on PATH", .{argv[0]});
            return self;
        };
        defer allocator.free(program);
        const resolved = try allocator.dupe([]const u8, argv);
        defer allocator.free(resolved);
        resolved[0] = program;
        var environ: ?std.process.Environ.Map = if (options.environ == null) try program_path.childEnviron(allocator) else null;
        defer if (environ) |*map| map.deinit();

        var child = child_run.start(self.io, .{
            .argv = resolved,
            .cwd = .{ .path = cwd },
            .environ_map = options.environ orelse if (environ) |*map| map else null,
            .stdin = if (options.stdin == .pipe) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
            .pgid = if (options.whole_tree) process_tree.spawn_pgid else null,
            .start_suspended = options.whole_tree and process_tree.start_suspended,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.failStart("could not start: {s}", .{@errorName(err)});
            return self;
        };
        if (options.whole_tree) self.tree = process_tree.ProcessTree.adopt(&child, "a console card's command");
        if (options.stdin == .pipe) if (child.stdin) |stdin| {
            self.stdin_writer = StdinWriter.start(allocator, stdin, "a console card's command") catch {
                // No reader thread exists yet, so `kill` closing the pipes is safe.
                child.kill(self.io);
                self.failStart("could not start a writer thread", .{});
                return self;
            };
            child.stdin = null;
        };
        self.accepts_input = self.stdin_writer != null;

        self.stdout_thread = std.Thread.spawn(.{}, readerThread, .{ self, child.stdout.?, StreamKind.stdout }) catch {
            // No reader thread exists yet, so `kill` closing both pipes is safe.
            child.kill(self.io);
            self.finishWriter();
            self.failStart("could not start a reader thread", .{});
            return self;
        };
        self.stderr_thread = std.Thread.spawn(.{}, readerThread, .{ self, child.stderr.?, StreamKind.stderr }) catch {
            // The stdout reader IS running and is blocked in `child.stdout`:
            // same order as `stop` — take the pipes out, kill, let the reader
            // reach EOF, join, close.
            self.mutex.lockUncancelable(self.io);
            self.stderr_eof = true; // nobody will ever report it
            self.mutex.unlock(self.io);
            self.terminate(&child);
            if (self.awaitReaderEof()) self.joinReaders() else self.leaveReaders();
            self.closePipes();
            self.finishWriter();
            self.failStart("could not start a reader thread", .{});
            return self;
        };
        self.child = child;
        return self;
    }

    fn failStart(self: *ConsoleProcess, comptime fmt: []const u8, args: anytype) void {
        var buffer: [160]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, fmt, args) catch "could not start the process";
        self.status = .failed_to_start;
        self.end_ms = nowMs(self.io);
        _ = self.pushLine(message, 0, false);
    }

    /// Stop the process (if running) and free everything, including the
    /// reader threads. Safe to call on a process that already exited.
    pub fn destroy(self: *ConsoleProcess) void {
        self.stop();
        if (self.left_alone) return;
        self.threaded.deinit();
        self.allocator.free(self.command);
        self.allocator.destroy(self);
    }

    /// Kill the process (by its OS handle/PID) if it is still running, then
    /// wait for both reader threads to finish. A no-op once already stopped
    /// or exited, except that it still joins the reader threads the first
    /// time it is called after a natural exit (`destroy` always calls this).
    pub fn stop(self: *ConsoleProcess) void {
        // A process that already finished on its own but was never polled
        // (the card was never drawn again after it exited) still needs its
        // handles closed; this reaps it as `.exited` rather than falling
        // through to a `kill()` on a handle that may already be gone.
        self.maybeReap();
        self.mutex.lockUncancelable(self.io);
        const was_running = self.status == .running;
        if (was_running) self.status = .stopped;
        self.mutex.unlock(self.io);
        if (was_running) {
            if (self.child) |*child| self.terminate(child);
            if (!self.awaitReaderEof()) self.leaveReaders();
        }
        self.joinReaders();
        self.closePipes();
        self.finishWriter();
        if (was_running) {
            self.mutex.lockUncancelable(self.io);
            self.end_ms = nowMs(self.io);
            self.mutex.unlock(self.io);
        }
    }

    /// Kill the child **without** closing the pipes its readers are inside.
    ///
    /// `std.process.Child.kill` terminates the process, waits for the OS to
    /// confirm it, and then closes every handle the `Child` owns — stdout and
    /// stderr included. Both reader threads are blocked reading exactly those
    /// two handles, so calling it while they run closes a handle out from
    /// under a blocked read (and on Windows frees the handle *value* for the
    /// next `CreateFile` to be given, which is how a reader ends up reading
    /// somebody else's file). Moving the two read ends into `self.pipes` first
    /// leaves them open: killing the process closes the WRITE ends, which the
    /// child owned, so the readers see EOF and finish on their own.
    fn terminate(self: *ConsoleProcess, child: *std.process.Child) void {
        self.pipes = .{ .stdout = child.stdout, .stderr = child.stderr };
        child.stdout = null;
        child.stderr = null;
        if (self.tree) |*tree| tree.kill(child, true);
        child.kill(self.io);
        if (self.tree) |*tree| tree.release();
    }

    /// **The readers did not see the end of the pipes**: something the
    /// command started holds them. Closing a pipe ends a read on Windows and
    /// nowhere else, where joining would wait for that program to end; there
    /// the threads are left alone, with the pipes and this struct.
    fn leaveReaders(self: *ConsoleProcess) void {
        if (is_windows) return self.closePipes();
        self.left_alone = true;
        if (self.stdout_thread) |thread| thread.detach();
        if (self.stderr_thread) |thread| thread.detach();
        self.stdout_thread = null;
        self.stderr_thread = null;
        self.pipes = .{};
    }

    /// Wait (bounded by `reader_exit_ms`) for both readers to report EOF, so
    /// `joinReaders` cannot block behind a read that will never end; false
    /// when they did not.
    fn awaitReaderEof(self: *ConsoleProcess) bool {
        const deadline = nowMs(self.io) + self.reader_exit_ms;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const done = self.stdout_eof and self.stderr_eof;
            self.mutex.unlock(self.io);
            if (done) return true;
            if (nowMs(self.io) >= deadline) {
                log.warn("a console reader did not end within {d} ms of the kill: something the command started holds its pipe", .{self.reader_exit_ms});
                return false;
            }
            std.Io.sleep(self.io, .fromMilliseconds(2), .awake) catch return false;
        }
    }

    /// The child is gone or killed: the stdin writer's thread ends
    /// (`StdinWriter.finish`, which waits a moment at most).
    fn finishWriter(self: *ConsoleProcess) void {
        if (self.stdin_writer) |writer| writer.finish();
        self.stdin_writer = null;
    }

    /// Release the read ends `terminate` took over. Safe to call twice, and a
    /// no-op when the child was reaped normally (`child.wait` closed them).
    fn closePipes(self: *ConsoleProcess) void {
        if (self.pipes.stdout) |file| file.close(self.io);
        if (self.pipes.stderr) |file| file.close(self.io);
        self.pipes = .{};
    }

    fn joinReaders(self: *ConsoleProcess) void {
        if (self.stdout_thread) |thread| {
            thread.join();
            self.stdout_thread = null;
        }
        if (self.stderr_thread) |thread| {
            thread.join();
            self.stderr_thread = null;
        }
    }

    pub fn isRunning(self: *ConsoleProcess) bool {
        self.maybeReap();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.status == .running;
    }

    /// A snapshot cheap enough to call every frame while drawing.
    pub fn snapshotStatus(self: *ConsoleProcess) StatusInfo {
        self.maybeReap();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const end = self.end_ms orelse nowMs(self.io);
        return .{ .status = self.status, .exit_code = self.exit_code, .elapsed_ms = end - self.start_ms };
    }

    /// Whether the command, or something it started, has the file at `path`, a real path,
    /// open now. Needs `StartOptions.whole_tree`.
    pub fn hasOpen(self: *ConsoleProcess, path: []const u8) bool {
        const child = if (self.child) |*one| one else return false;
        const tree = if (self.tree) |*one| one else return false;
        return tree.hasOpen(self.io, child, path);
    }

    /// The number the system knows the command by, while it runs.
    pub fn pid(self: *const ConsoleProcess) ?u32 {
        return process_tree.pidOf(if (self.child) |*child| child else return null);
    }

    /// The command shown in the card's header.
    pub fn commandText(self: *const ConsoleProcess) []const u8 {
        return self.command;
    }

    /// Whether the child reads a pipe the card can write to (`sendLine`).
    pub fn acceptsInput(self: *const ConsoleProcess) bool {
        return self.accepts_input;
    }

    /// Why `sendLine` wrote nothing.
    pub const SendError = error{
        /// The child reads no pipe (`StdinMode.ignore`).
        NoInput,
        /// It is not running any more.
        NotRunning,
        /// The child no longer reads, or more than the writer holds already
        /// waits for it.
        WriteFailed,
    };

    /// **Queue `text` and a newline for the child's stdin** — a pasted sign-in
    /// code. Never waits on the pipe: the writer's thread writes it
    /// (`agent/stdin_writer.zig`). The owning thread only (it reaps first,
    /// like every entry point).
    pub fn sendLine(self: *ConsoleProcess, text: []const u8) SendError!void {
        if (!self.accepts_input) return error.NoInput;
        if (!self.isRunning()) return error.NotRunning;
        const writer = self.stdin_writer orelse return error.NotRunning;
        // One write, so the line goes whole or not at all.
        const line = std.mem.concat(self.allocator, u8, &.{ text, "\n" }) catch return error.WriteFailed;
        defer self.allocator.free(line);
        writer.write(line) catch |err| {
            log.warn("the console's command took no input: {s}", .{@errorName(err)});
            return error.WriteFailed;
        };
    }

    /// `sendLine`, and nothing after it: the child reads to the end of its input (an
    /// API key).
    pub fn sendLast(self: *ConsoleProcess, text: []const u8) SendError!void {
        try self.sendLine(text);
        self.accepts_input = false;
        if (self.stdin_writer) |writer| writer.close();
    }

    /// The first link the output printed, copied into `out` ("" until one
    /// has; cut to `out`'s length).
    pub fn linkText(self: *ConsoleProcess, out: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const length = @min(self.link_len, out.len);
        @memcpy(out[0..length], self.link_buffer[0..length]);
        return out[0..length];
    }

    /// Keep the first link in the output. `cut` says the reader cut this line
    /// at `max_line_len` (the rest arrives as the next piece). Under `mutex`.
    fn noteLink(self: *ConsoleProcess, text: []const u8, cut: bool) void {
        if (self.link_done) return;
        var piece: []const u8 = undefined;
        if (self.link_continues) {
            var end: usize = 0;
            while (end < text.len and !isLinkEnd(text[end])) end += 1;
            piece = text[0..end];
            // The link ends inside this piece unless it fills a cut line too.
            self.link_continues = cut and end == text.len;
        } else {
            const from = std.mem.indexOf(u8, text, "https://") orelse return;
            var end = from;
            while (end < text.len and !isLinkEnd(text[end])) end += 1;
            piece = text[from..end];
            self.link_continues = cut and end == text.len;
        }
        const room = self.link_buffer.len - self.link_len;
        const count = @min(piece.len, room);
        @memcpy(self.link_buffer[self.link_len..][0..count], piece[0..count]);
        self.link_len += count;
        if (self.link_continues) return;
        self.link_done = if (self.maker) |provider| ways.isMakersLink(provider, self.link_buffer[0..self.link_len]) else true;
        if (!self.link_done) self.link_len = 0;
    }

    /// The code a maker's page on another device asks for, copied into `out` ("" until it
    /// was printed).
    pub fn codeText(self: *ConsoleProcess, out: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const length = @min(self.code_len, out.len);
        @memcpy(out[0..length], self.code_buffer[0..length]);
        return out[0..length];
    }

    /// Under `mutex`.
    fn noteCode(self: *ConsoleProcess, text: []const u8) void {
        if (self.maker == null or self.code_len > 0) return;
        const code = ways.deviceCode(text) orelse return;
        @memcpy(self.code_buffer[0..code.len], code);
        self.code_len = code.len;
    }

    /// Read access to the output lines, oldest first. Holds the lock: read
    /// what you need, then `unlock()`. No allocation.
    pub const Snapshot = struct {
        process: *ConsoleProcess,

        /// Number of lines currently kept (at most `max_lines`).
        pub fn len(self: Snapshot) usize {
            return self.process.count;
        }

        /// Line `index`, where 0 is the oldest kept line.
        pub fn get(self: Snapshot, index: usize) []const u8 {
            return self.process.lines[(self.process.head + index) % max_lines].slice();
        }

        /// Lines dropped because more than `max_lines` arrived.
        pub fn droppedCount(self: Snapshot) u64 {
            return self.process.dropped;
        }

        /// Release the lock.
        pub fn unlock(self: Snapshot) void {
            self.process.mutex.unlock(self.process.io);
        }
    };

    /// Lock the output lines for reading.
    pub fn lockLines(self: *ConsoleProcess) Snapshot {
        self.mutex.lockUncancelable(self.io);
        return .{ .process = self };
    }

    /// One copied line, as an offset into the caller's byte buffer.
    pub const LineSpan = struct { start: u32, len: u32 };

    /// What `copyLines` wrote.
    pub const LineCopy = struct {
        /// Oldest first, and only as many as `bytes`/`spans` had room for.
        spans: []const LineSpan,
        /// Lines the ring still holds that did not fit (the oldest ones).
        skipped: usize,
        /// Lines dropped because more than `max_lines` arrived.
        dropped: u64,
    };

    /// Copy the newest lines that fit into the caller's buffers, **holding the
    /// lock only for the copy**.
    ///
    /// `lockLines` is the cheaper API but it hands out a live view: the caller
    /// holds the mutex for as long as it reads, and the chat pane read it while
    /// building widgets — a whole card's layout with both reader threads
    /// blocked behind it, and the unlock written after the loop rather than
    /// `defer`red, so an early return would have left it locked for good.
    pub fn copyLines(self: *ConsoleProcess, bytes: []u8, spans: []LineSpan) LineCopy {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Newest first, until one of the two buffers runs out.
        var kept: usize = 0;
        var total: usize = 0;
        while (kept < self.count and kept < spans.len) {
            const line = &self.lines[(self.head + self.count - 1 - kept) % max_lines];
            if (total + line.len > bytes.len) break;
            total += line.len;
            kept += 1;
        }
        const first = self.count - kept;
        var at: usize = 0;
        for (0..kept) |index| {
            const line = &self.lines[(self.head + first + index) % max_lines];
            @memcpy(bytes[at..][0..line.len], line.slice());
            spans[index] = .{ .start = @intCast(at), .len = line.len };
            at += line.len;
        }
        return .{ .spans = spans[0..kept], .skipped = first, .dropped = self.dropped };
    }

    /// `missing`: how much of a secret word the line before broke off in stands at the start
    /// of this one, and the same for the next when this one is `cut` (`secret_words.hideCut`).
    fn pushLine(self: *ConsoleProcess, text: []const u8, missing: usize, cut: bool) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = (self.head + self.count) % max_lines;
        if (self.count == max_lines) {
            self.head = (self.head + 1) % max_lines;
            self.dropped += 1;
        } else {
            self.count += 1;
        }
        const line = &self.lines[slot];
        const len = @min(text.len, max_line_len);
        @memcpy(line.text[0..len], text[0..len]);
        line.len = @intCast(len);
        const rest = secret_words.hideRest(line.text[0..len], missing);
        if (cut and rest == 0) return secret_words.hideCut(line.text[0..len]);
        secret_words.hide(line.text[0..len]);
        return rest;
    }

    // ─── Reader threads ─────────────────────────────────────────────────

    const StreamKind = enum { stdout, stderr };

    fn readerThread(self: *ConsoleProcess, file: std.Io.File, kind: StreamKind) void {
        var buffer: [4096]u8 = undefined;
        var reader = file.readerStreaming(self.io, &buffer);
        // One fixed line buffer, exactly as long as a kept line: this thread
        // allocates nothing at all. It used to stream into an `Allocating`
        // writer with no limit, so a child that printed forever without a
        // newline grew the heap for as long as it ran.
        var line_bytes: [max_line_len]u8 = undefined;
        var missing: usize = 0;
        while (true) {
            var line: std.Io.Writer = .fixed(&line_bytes);
            var cut = false;
            const streamed = reader.interface.streamDelimiterLimit(&line, '\n', .limited(max_line_len)) catch |err| switch (err) {
                // Longer than a kept line: push what fits and let the rest
                // continue as the next line, rather than buffering it.
                error.StreamTooLong => blk: {
                    cut = true;
                    break :blk max_line_len;
                },
                error.ReadFailed => {
                    log.debug("console {t} read ended: {s}", .{ kind, @errorName(reader.err orelse error.Unknown) });
                    break;
                },
                // Unreachable in practice: the limit is the buffer's length.
                error.WriteFailed => break,
            };
            const at_delimiter = !cut and reader.interface.bufferedLen() > 0;
            if (at_delimiter) reader.interface.toss(1);
            if (!cut and !at_delimiter and streamed == 0) break;
            const text = std.mem.trimEnd(u8, line.buffered(), "\r");
            missing = self.pushLine(text, missing, cut);
            self.mutex.lockUncancelable(self.io);
            self.noteLink(text, cut);
            self.noteCode(text);
            self.mutex.unlock(self.io);
        }
        self.mutex.lockUncancelable(self.io);
        switch (kind) {
            .stdout => self.stdout_eof = true,
            .stderr => self.stderr_eof = true,
        }
        self.mutex.unlock(self.io);
        // Reaping happens on the OWNING thread (`isRunning`/`snapshotStatus`/
        // `stop`), never here — see `maybeReap`'s doc comment for why.
    }

    /// Reap the child if both pipes are closed and it has not been reaped
    /// yet. Callable only from the thread that owns this process (the frame
    /// loop, or a test's single thread): `child.wait`/`child.kill` are NOT
    /// safe to call from a different OS thread than the one `start()` ran on
    /// — an earlier version called this straight from a reader thread and
    /// Windows raised `error.Unexpected NTSTATUS=0xc0000008 (INVALID_HANDLE)`
    /// inside `std.Io.Threaded`'s child-wait implementation the first time
    /// two output streams closed (verified 2026-09-03). The reader threads
    /// only flip `stdout_eof`/`stderr_eof`; every owning-thread entry point
    /// (`isRunning`, `snapshotStatus`, `stop`) calls this first so the reap
    /// happens lazily, on the right thread, wherever the pane next asks.
    fn maybeReap(self: *ConsoleProcess) void {
        self.mutex.lockUncancelable(self.io);
        const ready = self.status == .running and self.stdout_eof and self.stderr_eof;
        self.mutex.unlock(self.io);
        if (!ready) return;

        var code: i32 = -1;
        var got_code = false;
        if (self.child) |*child| {
            if (child.id != null) {
                const term = child.wait(self.io) catch |err| blk: {
                    log.warn("waiting for the console process failed: {s}", .{@errorName(err)});
                    break :blk std.process.Child.Term{ .unknown = 0 };
                };
                code = switch (term) {
                    .exited => |exit| @intCast(exit),
                    else => -1,
                };
                got_code = true;
                if (self.tree) |*tree| tree.release();
            }
        }
        // Nobody reads its stdin any more: the writer closes it (never waits).
        if (self.stdin_writer) |writer| writer.close();
        self.mutex.lockUncancelable(self.io);
        if (self.status == .running) self.status = .exited;
        if (got_code) self.exit_code = code;
        self.end_ms = nowMs(self.io);
        self.mutex.unlock(self.io);
    }
};

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// Where a link printed in plain text stops: whitespace or a closing quote.
fn isLinkEnd(byte: u8) bool {
    return std.ascii.isWhitespace(byte) or byte == '"' or byte == '\'';
}

// ─── One-shot background questions ──────────────────────────────────────────

/// One blocking question, asked on its own thread.
///
/// Whether a provider is signed in (`discover.checkSignedIn`) is a child process with a
/// **20-second** timeout, which could freeze the window mid-frame. The rule is the same
/// one `ConsoleProcess` follows: the frame loop starts the work and polls for it
/// (`poll`, once per frame in `ChatPane.pumpAgent`); the draw path never spawns a
/// process.
///
/// Same shape as `ConsoleProcess`: heap-allocated (`start`/`destroy`, the
/// thread keeps this address), its own `std.Io.Threaded` because the process-
/// wide blocking `Io` is single-caller-thread, and `destroy` joins.
pub const Probe = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    provider: agent_api.Provider,
    /// Owned copy (the caller's discovery list can be rebuilt while this runs).
    executable: []u8 = &.{},
    /// Whose account is asked about, held while this runs.
    set_up: ?*launch.SetUp = null,
    answer: ?discover.SignInStatus = null,

    /// Ask whether `provider`'s `executable` is signed in for the account of `set_up`
    /// (null: the agent as it is found), on a new thread.
    /// `OutOfMemory` or a thread that cannot be
    /// spawned is reported as `error.SpawnFailed`, so a caller can say so
    /// rather than silently never getting an answer.
    pub fn start(allocator: Allocator, provider: agent_api.Provider, executable: []const u8, set_up: ?*launch.SetUp) error{ OutOfMemory, SpawnFailed }!*Probe {
        const self = try allocator.create(Probe);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threaded = .init_single_threaded,
            .io = undefined,
            .provider = provider,
            .set_up = set_up,
        };
        self.threaded.allocator = allocator;
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.io = self.threaded.io();
        self.executable = try allocator.dupe(u8, executable);
        errdefer allocator.free(self.executable);
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return error.SpawnFailed;
        if (set_up) |one| _ = one.retain();
        return self;
    }

    /// The answer, or null while the probe is still running. Cheap enough to
    /// call every frame.
    pub fn poll(self: *Probe) ?discover.SignInStatus {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.answer;
    }

    /// Join the thread and free everything. Called on an unanswered probe (a
    /// pane closing mid-question) this waits for it, at most one
    /// `checkSignedIn` timeout; an editor that closes has ended the CLI it asks
    /// by then (`util/child_run.zig`), so the answer is there at once.
    pub fn destroy(self: *Probe) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.threaded.deinit();
        if (self.executable.len > 0) self.allocator.free(self.executable);
        if (self.set_up) |one| one.release();
        self.allocator.destroy(self);
    }

    fn run(self: *Probe) void {
        const answer = discover.checkSignedIn(self.allocator, self.io, self.executable, self.provider, self.set_up);
        self.mutex.lockUncancelable(self.io);
        self.answer = answer;
        self.mutex.unlock(self.io);
    }
};

test {
    _ = @import("console_process_tests.zig");
}
