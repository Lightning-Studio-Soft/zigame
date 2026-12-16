//! **The editor's driver**:
//! a second MCP server, opt-in with `zigame editor
//! <dir> --driver <file>`, through which a person's own tools — a terminal's
//! `zigame drive`, a coordinating agent — drive the chat the way a person
//! does: read it, type and send, answer a question card, approve or deny a
//! tool, stop a turn, take a picture of the window.
//!
//! - **Its own server**: `Server.startTools` on 127.0.0.1 and its own port,
//!   with only the tools in `mcp/driver_tools.zig`. The project's server — the
//!   one the in-editor agent is pointed at — never lists them, and the agent's
//!   files never name this one, so the agent cannot answer its own card or
//!   approve its own tool.
//! - **A bearer token**: 32 random bytes, hex, fresh per start, compared in
//!   constant time; without it every request is a 401.
//! - **A file**: `{port, token, pid}` written to `<file>`, created 0600 (the
//!   person's alone), never inside the project (the agent reads the project),
//!   never over a file that is not a driver file, and removed when the
//!   editor closes. No per-user default path: nothing listens unless asked.
//! - **The frame thread acts**: the listener only queues a call and waits;
//!   `pump` runs it between frames through the click's own function
//!   (`driver_chat.zig`). A call that sees no frame for `wait_ms` is withdrawn
//!   and answered with how long the editor has drawn nothing.
//! - Never in a packaged game: only the editor's `ProjectRuntime` starts one.
const std = @import("std");
const builtin = @import("builtin");
const server_mod = @import("../mcp/server.zig");
const tools = @import("../mcp/tools.zig");
const driver_tools = @import("../mcp/driver_tools.zig");
const driver_chat = @import("driver_chat.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const Mailbox = @import("../ops/mailbox.zig").Mailbox;
const tour_mod = @import("tour.zig");
const Stringify = std.json.Stringify;
const Dir = std.Io.Dir;
const log = std.log.scoped(.driver);

/// The token's random bytes; it is written as twice as many hex digits.
pub const token_bytes = 32;
pub const Token = [token_bytes * 2]u8;

/// How long a call waits for a frame to run it before it is withdrawn.
pub const default_wait_ms: u32 = 10_000;

/// The driver file is the person's alone.
const private_file: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

pub const Options = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Where `{port, token, pid}` go. Absolute: the editor's folder is not
    /// the terminal's.
    file: []const u8,
    /// The open project's root: the file may not be inside it.
    project_root: []const u8,
    /// 0 picks a free port.
    port: u16 = 0,
    wait_ms: u32 = default_wait_ms,
};

pub const StartError = error{
    /// `file` is relative.
    NotAbsolute,
    /// `file` is inside the project, where the agent could read the token.
    InsideProject,
    /// Something that is not a driver file is at `file`: it is never replaced.
    NotADriverFile,
    /// No secure random bytes for the token.
    NoRandom,
};

/// What the frame thread is asked to do, and its answer.
const Request = struct {
    call: driver_tools.Call,
    /// The listener's arena: the answer is written into it.
    arena: std.mem.Allocator,
    text: []const u8 = "",
    refused: bool = false,
    state: enum { queued, running, done } = .queued,
    next: ?*Request = null,
};

/// How a capture ended (`game.zig` takes it after the frame's present).
pub const CaptureResult = union(enum) {
    written: struct { width: u32, height: u32 },
    failed: []const u8,
};

pub const Driver = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *server_mod.Server,
    /// The driver file (owned).
    file: []u8,
    token: Token,
    wait_ms: u32,
    mutex: std.Io.Mutex = .init,
    finished: std.Io.Condition = .init,
    head: ?*Request = null,
    tail: ?*Request = null,
    closed: bool = false,
    /// The capture taken from the queue this frame, finished after present.
    capture: ?*Request = null,
    /// When the frame thread last pumped (milliseconds, the awake clock).
    last_frame_ms: std.atomic.Value(i64) = .init(0),
    /// The loop's turns (pumps) and the frames it presented, counted in the
    /// current second, and the last whole second's: how the driver measures
    /// whether a window nobody looks at still runs and still draws.
    frames_in_second: u32 = 0,
    second_started_ms: i64 = 0,
    frames_per_second: u32 = 0,
    presented_in_second: u32 = 0,
    presented_per_second: u32 = 0,
    /// The session's mailbox, when the runtime has one: what the frame thread
    /// is running for the agent, so a call withdrawn while a tool holds the
    /// frame names the tool instead of blaming a hidden window.
    mailbox: ?*const Mailbox = null,
    /// The shell's first-run tour, when the runtime has one: `editor_status`
    /// names it while it covers the chat and `editor_dismiss` closes it.
    tour: ?*tour_mod.Tour = null,

    /// Bind the server, then write the file. Nothing is left listening on
    /// failure.
    pub fn start(options: Options) !*Driver {
        if (!std.fs.path.isAbsolute(options.file)) return error.NotAbsolute;
        if (isInside(options.io, options.project_root, options.file)) return error.InsideProject;
        var random: [token_bytes]u8 = undefined;
        options.io.randomSecure(&random) catch return error.NoRandom;
        defer std.crypto.secureZero(u8, &random);

        const self = try options.allocator.create(Driver);
        errdefer options.allocator.destroy(self);
        const file = try options.allocator.dupe(u8, options.file);
        errdefer options.allocator.free(file);
        self.* = .{
            .allocator = options.allocator,
            .io = options.io,
            .server = undefined,
            .file = file,
            .token = std.fmt.bytesToHex(random, .lower),
            .wait_ms = options.wait_ms,
        };
        self.last_frame_ms.store(nowMs(options.io), .release);
        self.server = try server_mod.Server.startTools(options.allocator, .{
            .port = options.port,
            .io = options.io,
            .tool_set = self.toolSet(),
            .bearer_token = &self.token,
        });
        errdefer self.server.stop();
        try writeEndpoint(options.allocator, options.io, file, self.server.port(), &self.token);
        log.info("editor driver on 127.0.0.1:{d}; its port and token are in {s}", .{ self.server.port(), file });
        return self;
    }

    /// Fail what still waits, stop the server, remove the file (when it is
    /// still this driver's).
    pub fn stop(self: *Driver) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        var current = self.head;
        self.head = null;
        self.tail = null;
        while (current) |request| {
            current = request.next;
            request.text = "the editor is closing";
            request.refused = true;
            request.state = .done;
        }
        if (self.capture) |request| {
            request.text = "the editor is closing";
            request.refused = true;
            request.state = .done;
            self.capture = null;
        }
        self.finished.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.server.stop();
        removeEndpoint(self.allocator, self.io, self.file, &self.token);
        std.crypto.secureZero(u8, &self.token);
        self.allocator.free(self.file);
        self.allocator.destroy(self);
    }

    pub fn port(self: *const Driver) u16 {
        return self.server.port();
    }

    // ─── The frame thread ────────────────────────────────────────────────

    /// Run every queued call against `chat`, between frames. A capture is
    /// kept for `game.zig` to finish after this frame's present.
    pub fn pump(self: *Driver, chat: *ChatPane) void {
        const now = nowMs(self.io);
        self.last_frame_ms.store(now, .release);
        self.frames_in_second += 1;
        if (now - self.second_started_ms >= 1000) {
            self.frames_per_second = self.frames_in_second;
            self.presented_per_second = self.presented_in_second;
            self.presented_in_second = 0;
            self.frames_in_second = 0;
            self.second_started_ms = now;
        }
        // A capture no frame finished (nothing was presented) is failed.
        if (self.capture) |request| {
            self.capture = null;
            request.text = "no frame was presented to capture: the window may be minimised or zero-sized";
            request.refused = true;
            self.finish(request);
        }

        self.mutex.lockUncancelable(self.io);
        var current = self.head;
        self.head = null;
        self.tail = null;
        var marking = current;
        while (marking) |request| : (marking = request.next) request.state = .running;
        self.mutex.unlock(self.io);

        while (current) |request| {
            current = request.next;
            if (request.call == .editor_capture) {
                if (self.capture == null) {
                    self.capture = request;
                    continue;
                }
                request.text = "another capture is being taken this frame: call again";
                request.refused = true;
            } else self.execute(request, chat);
            self.finish(request);
        }
    }

    /// The frame loop presented a frame (`game.zig`, after its present).
    pub fn notePresented(self: *Driver) void {
        self.presented_in_second += 1;
    }

    /// The PNG a call waits for, when one is pending this frame.
    pub fn pendingCapture(self: *const Driver) ?[]const u8 {
        const request = self.capture orelse return null;
        return request.call.editor_capture.path;
    }

    /// Answer the pending capture.
    pub fn finishCapture(self: *Driver, result: CaptureResult) void {
        const request = self.capture orelse return;
        self.capture = null;
        const path = request.call.editor_capture.path;
        switch (result) {
            .written => |size| {
                request.text = std.fmt.allocPrint(request.arena, "wrote {s} ({d}x{d}, the window as on screen)\n", .{ path, size.width, size.height }) catch "wrote it";
            },
            .failed => |reason| {
                request.text = std.fmt.allocPrint(request.arena, "no picture: {s}\n", .{reason}) catch "no picture";
                request.refused = true;
            },
        }
        self.finish(request);
    }

    fn finish(self: *Driver, request: *Request) void {
        self.mutex.lockUncancelable(self.io);
        request.state = .done;
        self.finished.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn execute(self: *Driver, request: *Request, chat: *ChatPane) void {
        var text: std.Io.Writer.Allocating = .init(request.arena);
        const outcome = self.run(&text.writer, request, chat) catch {
            request.text = "out of memory";
            request.refused = true;
            return;
        };
        request.text = text.written();
        request.refused = outcome == .refused;
    }

    fn run(self: *Driver, out: *std.Io.Writer, request: *Request, chat: *ChatPane) std.Io.Writer.Error!driver_chat.Outcome {
        switch (request.call) {
            .editor_status => {
                try driver_chat.status(out, chat);
                try out.print("frames: {d} drawn and {d} loop turns in the last second\n", .{ self.presented_per_second, self.frames_per_second });
                if (self.tour) |tour| if (tour.isOpen()) {
                    try out.print("tour: the first-run tour is open over the window (step {d} of {d}); editor_dismiss closes it, as Esc does\n", .{ tour.position(), tour_mod.Step.count });
                };
                return .done;
            },
            .editor_transcript => |arguments| {
                try driver_chat.transcript(request.arena, out, chat, arguments.since, arguments.detail);
                return .done;
            },
            .editor_send => |arguments| return driver_chat.send(out, chat, arguments.text),
            .editor_answer => |arguments| return driver_chat.answer(out, chat, arguments.answers),
            .editor_decide => |arguments| return driver_chat.decide(out, chat, arguments.verdict, arguments.note),
            .editor_stop => return driver_chat.stop(out, chat),
            .editor_dismiss => {
                // The bubble's close button and Esc call this same function,
                // and the shell remembers it as seen (`tour.remember`).
                const tour = self.tour orelse return refuse(out, "nothing to close: this editor has no tour");
                if (!tour.isOpen()) return refuse(out, "nothing to close: the tour is not open");
                tour.dismiss();
                try out.writeAll("closed the first-run tour, as Esc does\n");
                return .done;
            },
            .editor_capture => unreachable,
        }
    }

    // ─── The listener ────────────────────────────────────────────────────

    fn toolSet(self: *Driver) server_mod.ToolSet {
        return .{
            .ctx = self,
            .name = driver_tools.server_name,
            .instructions = driver_tools.instructions,
            .list = listTools,
            .call = callTool,
        };
    }

    fn listTools(_: *anyopaque, out: *Stringify) Stringify.Error!void {
        try driver_tools.writeToolList(out);
    }

    fn callTool(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, arguments: ?std.json.ObjectMap, out: *Stringify, problem: *[]const u8) tools.CallError!void {
        const self: *Driver = @ptrCast(@alignCast(ctx));
        var request: Request = .{ .call = try driver_tools.parse(arena, name, arguments, problem), .arena = arena };
        self.submit(&request);
        try out.beginObject();
        try out.objectField("content");
        try out.beginArray();
        try out.beginObject();
        try out.objectField("type");
        try out.write("text");
        try out.objectField("text");
        try out.write(request.text);
        try out.endObject();
        try out.endArray();
        if (request.refused) {
            try out.objectField("isError");
            try out.write(true);
        }
        try out.endObject();
    }

    /// Queue `request` and wait for the frame thread to run it; withdrawn
    /// when no frame takes it within `wait_ms`.
    fn submit(self: *Driver, request: *Request) void {
        const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{ .raw = .fromMilliseconds(self.wait_ms), .clock = .awake });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) {
            request.text = "the editor is closing";
            request.refused = true;
            return;
        }
        if (self.tail) |tail| tail.next = request else self.head = request;
        self.tail = request;
        while (request.state != .done) {
            if (request.state == .running) {
                // The frame thread holds it: it finishes within this frame.
                self.finished.waitUncancelable(self.io, &self.mutex);
                continue;
            }
            self.finished.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch {
                if (request.state != .queued) continue;
                self.withdraw(request);
                const quiet = nowMs(self.io) - self.last_frame_ms.load(.acquire);
                // Which of the two it was, measured: a tool call the frame
                // thread is running for the agent (run 6: `blender_run`, about
                // 16 s for the fox), or no frame loop at all.
                const tool = if (self.mailbox) |mailbox| mailbox.running() else null;
                request.text = if (tool) |name|
                    std.fmt.allocPrint(request.arena, "the editor drew no frame for {d} ms because it is running the agent's {s} call: a tool call runs on the editor's frame thread and holds it until it returns, so nothing ran this call; call again when the tool is done\n", .{ quiet, name }) catch "the editor is running a tool call"
                else
                    std.fmt.allocPrint(request.arena, "the editor drew no frame for {d} ms, and no tool call is running, so nothing ran the call: a minimised or hidden window may not be drawn (restore it)\n", .{quiet}) catch "the editor drew no frame";
                request.refused = true;
                return;
            };
        }
    }

    /// Take a still-queued `request` out of the queue (the mutex is held).
    fn withdraw(self: *Driver, request: *Request) void {
        var previous: ?*Request = null;
        var current = self.head;
        while (current) |one| : ({
            previous = one;
            current = one.next;
        }) {
            if (one != request) continue;
            if (previous) |before| before.next = one.next else self.head = one.next;
            if (self.tail == one) self.tail = previous;
            return;
        }
    }
};

/// One line saying why, and a refusal.
fn refuse(out: *std.Io.Writer, why: []const u8) std.Io.Writer.Error!driver_chat.Outcome {
    try out.print("{s}\n", .{why});
    return .refused;
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn currentPid() i64 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

// ─── The file ────────────────────────────────────────────────────────────────

/// **Whether `file` would be inside `folder`** (`driver_tools.isInside`).
pub const isInside = driver_tools.isInside;
/// `path` is `folder` or below it.
pub const within = driver_tools.within;

/// Write `{port, token, pid}` to `path`, created 0600. A stale driver file
/// there is replaced; anything else is left alone and refused.
pub fn writeEndpoint(allocator: std.mem.Allocator, io: std.Io, path: []const u8, port: u16, token: []const u8) !void {
    if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(driver_tools.max_file_bytes))) |bytes| {
        defer allocator.free(bytes);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        _ = driver_tools.parseEndpoint(arena_state.allocator(), bytes) catch return error.NotADriverFile;
        try Dir.cwd().deleteFile(io, path);
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.StreamTooLong => return error.NotADriverFile,
        else => |other| return other,
    }
    var text_buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buffer, "{{\"port\":{d},\"token\":\"{s}\",\"pid\":{d}}}\n", .{ port, token, currentPid() });
    defer std.crypto.secureZero(u8, &text_buffer);
    // Exclusive: a file made between the delete and here is not written through.
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .permissions = private_file, .exclusive = true } });
}

/// Remove `path` when it still holds `token` (another editor may have taken
/// the file over since).
pub fn removeEndpoint(allocator: std.mem.Allocator, io: std.Io, path: []const u8, token: []const u8) void {
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(driver_tools.max_file_bytes)) catch return;
    defer allocator.free(bytes);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const endpoint = driver_tools.parseEndpoint(arena_state.allocator(), bytes) catch return;
    if (!server_mod.tokenMatches(token, endpoint.token)) return;
    Dir.cwd().deleteFile(io, path) catch |err| log.warn("driver file {s} not removed: {s}", .{ path, @errorName(err) });
}

test {
    _ = @import("driver_tests.zig");
    _ = @import("driver_capture.zig");
}
