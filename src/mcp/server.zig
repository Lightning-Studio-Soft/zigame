//! The MCP server (docs/ARCHITECTURE.md "MCP server"): Streamable
//! HTTP transport (MCP 2025-03-26 / 2025-06-18) on 127.0.0.1, serving the ops
//! contract. One endpoint, `POST /mcp`, answers every JSON-RPC request with a
//! single `application/json` body; `GET /mcp` is 405 because the server never
//! opens an SSE stream (the spec allows servers that do not stream). Tools and
//! resources are generated from `api.tools` / `api.resources`, never listed here.
//!
//! Threading: `start`
//! spawns one listener thread that only accepts. Every connection is served on
//! an `Io` task of its own, side by side with the others — an `approve` call
//! that waits ten minutes for the person's click holds its own connection and
//! nothing else — up to `Options.max_connections` at once (one more is answered
//! 503 once its request is read: `refuse`). A connection has `read_timeout_ms` from being accepted to
//! deliver its whole request and `write_timeout_ms` to take its response; past
//! either it is closed, so a client that connects and stalls costs a slot for
//! seconds and never the server. Running the call has no deadline (an approval
//! may take its ten minutes). Every response says `connection: close`, so an
//! idle keep-alive client never holds a slot either.
//!
//! `ops` is called from those tasks: the engine passes the mailbox proxy, so the
//! world is only touched by its owner (see the threading note in `ops/api.zig`);
//! the stub takes a mutex. An `Io` with no concurrency to give (a single-threaded
//! one) is served the old way: one connection at a time on the listener thread,
//! with no deadlines.
//!
//! ⚠ **The deadline is a cancellation**, never a socket closed under a reader:
//! on Windows the pinned std reads a socket with an AFD request whose
//! `STATUS_CANCELLED` is `unreachable` when the handle is closed by another
//! thread. A connection's exchange and its watchdog race in an `Io.Select`, and
//! the loser is canceled — the same mechanism `package/update.zig` measured
//! reaching a blocked call.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const jsonrpc = @import("jsonrpc.zig");
const tools = @import("tools.zig");
const port_owner = @import("port_owner.zig");
const resources = @import("resources.zig");
const listen_address = @import("../util/listen_address.zig");
const Stringify = std.json.Stringify;

const log = @import("../util/log.zig").scoped(.mcp);

/// Reported in `serverInfo.version`: the engine's (`version.zig`).
pub const version = @import("../version.zig").engine;
/// Reported in `serverInfo.name`.
pub const server_name = "zigame";
/// MCP revisions this server speaks (both use the Streamable HTTP transport).
/// The first is the newest and is offered when a client asks for another.
pub const supported_protocol_versions = [_][]const u8{ "2025-06-18", "2025-03-26" };
/// `MCP-Protocol-Version` header values that are not rejected with 400: the
/// supported revisions plus the neighbours a client may name for compatibility.
pub const accepted_header_versions = supported_protocol_versions ++ [_][]const u8{ "2025-11-25", "2024-11-05" };
/// Sent in the `initialize` result so an agent knows how to start.
pub const instructions =
    "zigame engine. Call list_entities and get_schema first; spawn and set_component take " ++
    "component fields as JSON objects keyed by the schema's field names; screenshot returns " ++
    "the rendered frame so you can verify your own work; check validates the project.";
/// `instructions` on a host that serves lanes (`Options.lanes`): the `lane`
/// argument, said once.
pub const instructions_with_lanes = instructions ++ " " ++ @import("../ops/api/tools_lanes.zig").lane_argument_sentence;
/// Largest POST body accepted.
pub const max_body_bytes = 4 * 1024 * 1024;
/// `Options.read_timeout_ms` unless the host says otherwise: a local client
/// sends its whole request in milliseconds.
pub const default_read_timeout_ms: u32 = 10_000;
/// `Options.write_timeout_ms` unless the host says otherwise: room for a 4K
/// screenshot's base64 to a client that reads it.
pub const default_write_timeout_ms: u32 = 30_000;
/// `Options.max_connections` unless the host says otherwise. A hosted agent
/// keeps one or two open; the rest is room for parallel tool calls and probes.
pub const default_max_connections: u16 = 32;
/// `Options.stop_patience_ms` unless the host says otherwise.
pub const default_stop_patience_ms: u32 = 3_000;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    /// 0 picks an ephemeral port; read it back with `port()`.
    port: u16 = 0,
    /// The MCP endpoint path.
    path: []const u8 = "/mcp",
    /// `Io` to serve with. `null` gives the server its own multi-threaded
    /// instance so connections still run side by side with deadlines.
    io: ?std.Io = null,
    /// Directory that project-relative op paths resolve against; used only to
    /// read back files the ops wrote (screenshot PNGs).
    project_dir: []const u8 = ".",
    /// The interactive host behind the `approve` tool (the editor's chat pane):
    /// called on the connection's task with the CLI's permission prompt and
    /// blocks until it is answered. Null (the stub, `zigame mcp`) makes
    /// `approve` deny with `tools.approve_no_host_reply`.
    approve: ?ApproveHandler = null,
    /// What refuses a tool right now (the hosted agent's read-only turn);
    /// null refuses nothing (`tools.ToolGate`).
    gate: ?tools.ToolGate = null,
    /// The agent's checkpoint reminder (`tools.CheckpointReminder`): the
    /// editor passes its session's, reset at every turn; null uses the
    /// server's own, which only a `checkpoint` call resets (`zigame mcp`).
    reminder: ?*tools.CheckpointReminder = null,
    /// **The person's edit trail in the copy this server serves**
    /// (`ops/edit_trail.zig`): the agent's next answer says what the person
    /// changed since its last call, and its calls are the windows in which
    /// a file changing on disk is its own. The host passes its session's
    /// (`&session.edit_trail`); null tells nothing.
    edit_trail: ?*tools.EditTrail = null,
    /// How long a connection has, from being accepted, to deliver its whole
    /// request (the head and the body). Past it the connection is closed.
    read_timeout_ms: u32 = default_read_timeout_ms,
    /// How long writing one response may take — a client that stops reading
    /// is closed rather than holding its connection.
    write_timeout_ms: u32 = default_write_timeout_ms,
    /// Connections served at once; one more is answered 503 (`refuse`).
    max_connections: u16 = default_max_connections,
    /// How long `stop` waits for its connections before the log says what is
    /// still open. Each is told to end first, so the usual wait is a moment.
    stop_patience_ms: u32 = default_stop_patience_ms,
    /// **Another tool set on this transport** (the editor driver): when
    /// set, `tools/list` and `tools/call` are its, never the engine's, the
    /// resources are none, and `ops` is never called. Null serves the ops.
    tool_set: ?ToolSet = null,
    /// When set, every request must carry `Authorization: Bearer <token>`,
    /// compared in constant time (`tokenMatches`), or it is answered 401
    /// before its body is read. The agent's own server sets none.
    bearer_token: ?[]const u8 = null,
    /// **Lanes**: who forwards a call that names a `lane` to
    /// that lane's worker (`tools.Context.lanes`); null serves none.
    lanes: ?tools.lane_route.Router = null,
    /// **Claude Code's lane hooks** (`lanes/hooks.zig`): a
    /// POST to `/hooks/<event>` carrying `hook_token_header` with its token
    /// is answered by it; one without the token is answered 401 before its
    /// body is read. Null serves none (the path is not found).
    hooks: ?HookHandler = null,
    /// **Codex's lane sessions**:
    /// a request whose `Authorization: Bearer` is a session's token
    /// is that lane's, pinned to it (`tools.Context.lane_session`); one with
    /// any other token is answered 401 before its body is read. Null: no
    /// request carries a lane (and `lane_agent` says only the editor starts
    /// sessions).
    lane_sessions: ?tools.lane_session_tools.LaneSessions = null,
    /// **What Blender's jobs came to**, for the next answer
    /// (`tools.Context.job_note`; `blender_background.takeNews`). Null tells nothing.
    job_note: ?tools.AnswerNote = null,
};

/// Where Claude Code's lane hooks post: `/hooks/<event>` (`Options.hooks`).
pub const hooks_path = "/hooks/";

/// The header a hook carries its token in. Claude Code fills it from the
/// child's environment (`agent/claude.zig` → `hooks_token_variable`), so the
/// token is on no command line and in no file.
pub const hook_token_header = "x-zigame-hooks-token";

/// One hook's answer: its status and its JSON body.
pub const HookReply = struct {
    status: std.http.Status = .ok,
    body: []const u8,
};

/// The host behind `/hooks/<event>`: `answer` runs on the connection's task
/// with the event's name and the posted body (strings in `arena`).
pub const HookHandler = struct {
    ctx: *anyopaque,
    token: []const u8,
    answer: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, event: []const u8, body: []const u8) error{OutOfMemory}!HookReply,
    /// What the hooks have to tell the agent on its next answer of the main
    /// copy (`lanes/hooks.zig` → `takeNote`); null for nothing.
    note: ?tools.AnswerNote = null,
};

/// The event a hook request's target names (`/hooks/WorktreeCreate` →
/// `WorktreeCreate`), or null when it is not a hook's path.
pub fn hookEvent(target: []const u8) ?[]const u8 {
    const without_query = if (std.mem.findScalar(u8, target, '?')) |query_start| target[0..query_start] else target;
    if (!std.mem.startsWith(u8, without_query, hooks_path)) return null;
    const event = without_query[hooks_path.len..];
    if (event.len == 0 or event.len > 64) return null;
    for (event) |byte| if (!std.ascii.isAlphanumeric(byte)) return null;
    return event;
}

/// **A tool set that is not the engine's** (`Options.tool_set`): its own
/// `serverInfo.name`, its `initialize` instructions, its list and its calls.
/// `call` runs on the connection's task, as `tools.call` does.
pub const ToolSet = struct {
    ctx: *anyopaque,
    name: []const u8,
    instructions: []const u8,
    list: *const fn (ctx: *anyopaque, out: *Stringify) Stringify.Error!void,
    call: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, arguments: ?std.json.ObjectMap, out: *Stringify, problem: *[]const u8) tools.CallError!void,
};

/// Whether `given` is `expected`, in time that depends on neither: both are
/// hashed and the digests compared with `timing_safe.eql`.
pub fn tokenMatches(expected: []const u8, given: []const u8) bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var want: [Sha256.digest_length]u8 = undefined;
    var got: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(expected, &want, .{});
    Sha256.hash(given, &got, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, want, got);
}

/// The token of an `Authorization: Bearer <token>` header's value; null for
/// another scheme or none.
pub fn bearerToken(authorization: []const u8) ?[]const u8 {
    const scheme = "Bearer ";
    if (authorization.len < scheme.len or !std.ascii.eqlIgnoreCase(authorization[0..scheme.len], scheme)) return null;
    const token = std.mem.trim(u8, authorization[scheme.len..], " \t");
    return if (token.len == 0) null else token;
}

/// Whether an `Authorization` header's value carries `token` as a bearer.
pub fn bearerMatches(token: []const u8, authorization: ?[]const u8) bool {
    const value = authorization orelse return false;
    const scheme = "Bearer ";
    if (value.len < scheme.len or !std.ascii.eqlIgnoreCase(value[0..scheme.len], scheme)) return false;
    return tokenMatches(token, std.mem.trim(u8, value[scheme.len..], " \t"));
}

/// The `approve` bridge (see `tools.ApproveHandler`).
pub const ApproveHandler = tools.ApproveHandler;

pub const StartError = error{
    /// `Options.host` is not an IP literal, or in a test build not the loopback.
    InvalidHost,
} || std.Io.net.IpAddress.ListenError || std.Thread.SpawnError || std.mem.Allocator.Error;

pub const Server = struct {
    allocator: std.mem.Allocator,
    options: Options,
    ops: api.Ops,
    /// Owns the `Io` when `Options.io` is null.
    threaded: std.Io.Threaded,
    io: std.Io,
    listener: std.Io.net.Server,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Every connection being served, one `Io` task each (`serveConnection`).
    /// `stop` cancels what is left of it.
    connections: std.Io.Group = .init,
    /// How many connections are being served right now — the listener's
    /// count against `Options.max_connections`.
    active: std.atomic.Value(u32) = .init(0),
    /// How many refusals are being answered right now, each on a task of its
    /// own (`refuse`).
    refusing: std.atomic.Value(u32) = .init(0),
    /// The exchange of every connection being served, refusals too, so `stop`
    /// can end each one (`endAll`); under `open_lock`.
    open: std.DoublyLinkedList = .{},
    open_lock: std.Io.Mutex = .init,
    /// `stop` has said in the log what it still waits for (a test waits for it).
    told_open: std.atomic.Value(bool) = .init(false),
    /// The project tools the person approved while this server has run:
    /// shared by the calls served side by side, so it locks.
    grants: tools.ProjectToolGrants = .{},
    /// The checkpoint reminder when the host passed none.
    own_reminder: tools.CheckpointReminder = .{},
    /// The old names its answers have said already, each said once.
    old_names: tools.old_name_note.Told = .{},

    /// Binds, spawns the listener thread and returns once the port is open.
    /// `ops` is called from the connections' tasks — pass a thread-safe
    /// implementation (the mailbox proxy, or the stub).
    pub fn start(allocator: std.mem.Allocator, options: Options, ops: api.Ops) StartError!*Server {
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .options = options,
            .ops = ops,
            .threaded = if (options.io == null) .init(std.heap.page_allocator, .{}) else undefined,
            .io = undefined,
            .listener = undefined,
        };
        errdefer if (options.io == null) self.threaded.deinit();
        self.io = options.io orelse self.threaded.io();
        const address = std.Io.net.IpAddress.parse(options.host, options.port) catch return error.InvalidHost;
        if (listen_address.refusesInTest(address)) return error.InvalidHost;
        // A port somebody already listens on is busy — on Windows the bind
        // itself would succeed and two editors would share it (port_owner.zig).
        if (options.port != 0 and address == .ip4 and port_owner.listening(address.ip4.bytes, options.port)) return error.AddressInUse;
        self.listener = try address.listen(self.io, .{});
        errdefer self.listener.deinit(self.io);
        self.thread = try std.Thread.spawn(.{}, listenLoop, .{self});
        return self;
    }

    /// `start` for a server of another tool set (`Options.tool_set`, which
    /// must be set): it has no ops, and none is ever called.
    pub fn startTools(allocator: std.mem.Allocator, options: Options) StartError!*Server {
        std.debug.assert(options.tool_set != null);
        return start(allocator, options, undefined);
    }

    /// The port actually bound (the ephemeral one when `Options.port` was 0).
    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    /// `http://<host>:<port><path>`, allocated with `allocator`.
    pub fn url(self: *const Server, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "http://{s}:{d}{s}", .{ self.options.host, self.port(), self.options.path });
    }

    /// Stops accepting, waits for the listener thread, which closes its socket,
    /// ends every connection still being served and frees the server. Safe to
    /// call from any thread but the listener's.
    ///
    /// A connection still reading a stalled client, or writing to one that
    /// stopped reading, is ended; a call waiting on the person's card is
    /// canceled (the bridge answers it with a deny); a call in the mailbox
    /// finishes, or fails because its owner closed the mailbox first — the
    /// teardown order: stop the agent, close the mailbox,
    /// stop the server, free the agent. Nothing more is written to anyone.
    pub fn stop(self: *Server) void {
        self.stopping.store(true, .release);
        self.endAll();
        if (self.thread) |thread| {
            self.wake();
            thread.join();
            self.thread = null;
        }
        self.awaitConnections(self.options.stop_patience_ms);
        self.connections.cancel(self.io);
        if (self.options.io == null) self.threaded.deinit();
        self.allocator.destroy(self);
    }

    /// **End every connection, without counting on a cancel to reach it.** The
    /// group's cancel can pass a connection by: the pinned std marks the group
    /// and then goes through the list of its threads, while a thread made for
    /// a new task puts itself on that list and then looks at the mark. Nothing
    /// orders the two, so on arm64 each can miss the other, and `stop` waited
    /// for ever for a task nobody had told (an editor that never closed). So
    /// each exchange is ended by its own phase, which its watchdog sleeps on:
    /// the connection's race is decided, and that cancels a call that waits.
    /// One not begun yet finds `stopping` set (`enter`).
    fn endAll(self: *Server) void {
        self.open_lock.lockUncancelable(self.io);
        defer self.open_lock.unlock(self.io);
        var at = self.open.first;
        while (at) |node| : (at = node.next) {
            const exchange: *Exchange = @fieldParentPtr("node", node);
            exchange.end();
        }
    }

    /// Wait until no connection is served any more, or `patience_ms` have
    /// passed and the log says what is still open.
    fn awaitConnections(self: *Server, patience_ms: u32) void {
        const clock: std.Io.Clock = .awake;
        const began = clock.now(self.io);
        while (self.active.load(.acquire) + self.refusing.load(.acquire) > 0) {
            if (began.durationTo(clock.now(self.io)).toMilliseconds() >= patience_ms) {
                var buffer: [128]u8 = undefined;
                log.warn("the MCP server is stopping; after {d} ms these connections are still open: {s}", .{ patience_ms, self.stillOpen(&buffer) });
                self.told_open.store(true, .release);
                return;
            }
            std.Io.sleep(self.io, .fromMilliseconds(1), clock) catch return;
        }
    }

    /// The connections still served, counted by where they are: "1 reading,
    /// 2 processing".
    pub fn stillOpen(self: *Server, buffer: []u8) []const u8 {
        var counts: std.EnumArray(Exchange.Phase, u32) = .initFill(0);
        {
            self.open_lock.lockUncancelable(self.io);
            defer self.open_lock.unlock(self.io);
            var at = self.open.first;
            while (at) |node| : (at = node.next) {
                const exchange: *Exchange = @fieldParentPtr("node", node);
                if (exchange.phase.load(.acquire) == .stopped) counts.getPtr(exchange.ended_in.load(.acquire)).* += 1;
            }
        }
        var writer: std.Io.Writer = .fixed(buffer);
        for ([_]Exchange.Phase{ .reading, .processing, .writing }) |phase| {
            if (counts.get(phase) == 0) continue;
            writer.print("{s}{d} {s}", .{ if (writer.end > 0) ", " else "", counts.get(phase), @tagName(phase) }) catch break;
        }
        return if (writer.end > 0) writer.buffered() else "one that is closing";
    }

    /// Put a connection on the list `stop` goes through; false when the server
    /// is stopping, and the connection is closed unread.
    fn enter(self: *Server, exchange: *Exchange) bool {
        self.open_lock.lockUncancelable(self.io);
        defer self.open_lock.unlock(self.io);
        if (self.stopping.load(.acquire)) return false;
        self.open.append(&exchange.node);
        return true;
    }

    /// Off the list again, before its socket is closed.
    fn leave(self: *Server, exchange: *Exchange) void {
        self.open_lock.lockUncancelable(self.io);
        defer self.open_lock.unlock(self.io);
        self.open.remove(&exchange.node);
    }

    /// Blocks the calling thread until the listener exits — for a main thread
    /// with nothing else to do (`mcp-stub`), where Ctrl+C ends the process.
    pub fn wait(self: *Server) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    /// Unblocks a listener parked in `accept` by connecting to it once; the
    /// loop sees `stopping` and exits.
    fn wake(self: *Server) void {
        const address = self.listener.socket.address;
        const stream = address.connect(self.io, .{ .mode = .stream }) catch |err| {
            switch (err) {
                // Somebody else's connection ended it before this one. A Mac
                // resets the one that stands at the door while it closes.
                error.ConnectionRefused, error.ConnectionResetByPeer => {},
                else => log.warn("could not wake the listener: {s}", .{@errorName(err)}),
            }
            return;
        };
        stream.close(self.io);
    }

    fn listenLoop(self: *Server) void {
        // Closed as soon as nobody accepts any more. With a hundred clients at
        // the door `wake` waits behind them, for two minutes if nobody comes to
        // open; at a closed one it is refused at once.
        defer self.listener.socket.close(self.io);
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| {
                if (self.stopping.load(.acquire)) return;
                switch (err) {
                    error.ConnectionAborted, error.WouldBlock, error.ProtocolFailure => continue,
                    else => {
                        log.err("accept failed, listener exiting: {s}", .{@errorName(err)});
                        return;
                    },
                }
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            self.admit(stream);
        }
    }

    /// Hand an accepted connection to a task of its own — or, past
    /// `max_connections`, refuse it. The listener's (and a test's).
    pub fn admit(self: *Server, stream: std.Io.net.Stream) void {
        if (self.active.load(.acquire) >= self.options.max_connections) {
            log.warn("the MCP server is at its limit of {d} connections; one more was refused (503)", .{self.options.max_connections});
            self.refuse(stream);
            return;
        }
        _ = self.active.fetchAdd(1, .acq_rel);
        self.connections.concurrent(self.io, serveConnection, .{ self, stream, false }) catch {
            // No unit of concurrency to be had (a single-threaded `Io`): this
            // connection is served here, and the next waits for it.
            serveInline(self, stream);
        };
    }

    /// Refusals answered side by side. Each holds a task until its request is
    /// in (the read deadline at most), so a flood of clients costs a few
    /// tasks, never the listener.
    const max_refusing: u32 = 4;

    /// **A connection past `max_connections`** is answered 503 once its
    /// request is read, on a task of its own with the read deadline, never on
    /// the listener. A connection closed with its request unread is reset, and
    /// a client reading its answer can meet the reset instead of the 503 (on
    /// Windows a read that fails, with a stack trace in a Debug build).
    /// Past `max_refusing`, or with no unit of concurrency, the 503 is written
    /// from here and the connection closed at once (`refuseBusy`).
    fn refuse(self: *Server, stream: std.Io.net.Stream) void {
        if (self.refusing.fetchAdd(1, .acq_rel) < max_refusing) {
            if (self.connections.concurrent(self.io, serveConnection, .{ self, stream, true })) |_| return else |_| {}
        }
        _ = self.refusing.fetchSub(1, .acq_rel);
        refuseBusy(self.io, stream);
    }

    /// Which side of a connection's race finished first.
    const Race = union(enum) {
        served: void,
        watched: void,
    };

    /// One connection, on its own task: the exchange and its watchdog race,
    /// and whichever finishes first cancels the other. A `refused` one is
    /// answered 503 (`refuse`).
    fn serveConnection(self: *Server, stream: std.Io.net.Stream, refused: bool) void {
        const count = if (refused) &self.refusing else &self.active;
        defer _ = count.fetchSub(1, .acq_rel);
        defer stream.close(self.io);
        var exchange: Exchange = .{ .server = self, .stream = stream, .refused = refused };
        if (!self.enter(&exchange)) return;
        defer self.leave(&exchange);
        exchange.arm();
        var results: [2]Race = undefined;
        var select: std.Io.Select(Race) = .init(self.io, &results);
        select.concurrent(.served, Exchange.run, .{&exchange}) catch {
            select.cancelDiscard();
            exchange.run();
            return;
        };
        select.concurrent(.watched, Exchange.watch, .{&exchange}) catch {
            // No unit left for a watchdog: the exchange runs without a deadline.
            awaitFirst(&select);
            select.cancelDiscard();
            return;
        };
        // Canceled here means the server is stopping: the select below cancels both.
        awaitFirst(&select);
        select.cancelDiscard();
        if (exchange.phase.load(.acquire) == .expired) {
            const how = exchange.ended_in.load(.acquire);
            if (how == .writing) {
                log.info("closed an MCP connection that did not take its response within {d} ms", .{self.options.write_timeout_ms});
            } else {
                log.info("closed an MCP connection that did not send a whole request within {d} ms", .{self.options.read_timeout_ms});
            }
        }
    }

    /// Wait for the first side of a connection's race to finish — or for the
    /// server's stop, which cancels the wait; either way the caller then
    /// cancels what is left.
    fn awaitFirst(select: *std.Io.Select(Race)) void {
        if (select.await()) |_| {} else |_| {}
    }

    /// A connection served on the calling thread, start to end, with no deadline.
    fn serveInline(self: *Server, stream: std.Io.net.Stream) void {
        defer _ = self.active.fetchSub(1, .acq_rel);
        defer stream.close(self.io);
        var exchange: Exchange = .{ .server = self, .stream = stream };
        if (!self.enter(&exchange)) return;
        defer self.leave(&exchange);
        exchange.arm();
        exchange.run();
    }

    /// **One connection's request and response**, and where it is between
    /// them. `phase` is the only state the exchange and its watchdog share:
    /// the watchdog moves `reading` or `writing` to `expired` once the
    /// deadline passes, the exchange moves itself on, and a compare-and-swap
    /// decides which happened first — so a call never starts running after
    /// its connection was given up, and a running call is never cut off.
    const Exchange = struct {
        /// In `Server.open`.
        node: std.DoublyLinkedList.Node = .{},
        server: *Server,
        stream: std.Io.net.Stream,
        /// Past `max_connections`: the request is read and answered 503
        /// (`busyReply`), never run.
        refused: bool = false,
        phase: std.atomic.Value(Phase) = .init(.reading),
        /// Awake-clock nanoseconds the current `reading` or `writing` phase
        /// must end by.
        deadline_ns: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),
        /// The phase the watchdog expired, or `stop` ended (for the log line).
        ended_in: std.atomic.Value(Phase) = .init(.reading),

        /// `stopped`: the server stops, and nothing more is read, run or
        /// written (`end`).
        const Phase = enum(u32) { reading, processing, writing, done, expired, stopped };

        /// The reading deadline, from now (the connection was just accepted).
        fn arm(self: *Exchange) void {
            self.deadline_ns.store(self.deadlineIn(self.server.options.read_timeout_ms), .release);
        }

        fn deadlineIn(self: *Exchange, milliseconds: u32) i64 {
            const now = std.Io.Clock.awake.now(self.server.io).nanoseconds;
            const until = now + @as(i96, milliseconds) * std.time.ns_per_ms;
            return std.math.cast(i64, until) orelse std.math.maxInt(i64);
        }

        /// The request is in: run it with no deadline. False when the
        /// watchdog gave the connection up first.
        fn beginProcessing(self: *Exchange) bool {
            return self.move(.reading, .processing);
        }

        /// The response goes out, within `write_timeout_ms`. False when the
        /// watchdog gave the connection up first.
        fn beginWriting(self: *Exchange) bool {
            self.deadline_ns.store(self.deadlineIn(self.server.options.write_timeout_ms), .release);
            const from = self.phase.load(.acquire);
            if (from != .reading and from != .processing) return false;
            return self.move(from, .writing);
        }

        fn move(self: *Exchange, from: Phase, to: Phase) bool {
            if (self.phase.cmpxchgStrong(from, to, .acq_rel, .acquire) != null) return false;
            self.server.io.futexWake(Phase, &self.phase.raw, 1);
            return true;
        }

        /// The exchange itself (one side of the race).
        fn run(self: *Exchange) void {
            // `stop` may have come before this side had begun, and a cancel
            // then can miss it too.
            if (self.phase.load(.acquire) == .stopped) return;
            self.server.handleConnection(self);
            _ = self.moveOn(.done);
            self.server.io.futexWake(Phase, &self.phase.raw, 1);
        }

        /// From whatever phase it is in to `to`, a last one; the phase it was
        /// in, or null when it had ended already.
        fn moveOn(self: *Exchange, to: Phase) ?Phase {
            while (true) {
                const current = self.phase.load(.acquire);
                switch (current) {
                    .done, .expired, .stopped => return null,
                    .reading, .processing, .writing => {},
                }
                if (self.phase.cmpxchgWeak(current, to, .acq_rel, .acquire) == null) return current;
            }
        }

        /// The server stops (`Server.endAll`): wake the watchdog, and end what
        /// reads from the socket or writes to it.
        fn end(self: *Exchange) void {
            self.ended_in.store(self.moveOn(.stopped) orelse return, .release);
            const io = self.server.io;
            io.futexWake(Phase, &self.phase.raw, 1);
            // On Windows only a cancel may end a read: the pinned std has no
            // answer for the status a socket shut down under one gives.
            if (builtin.os.tag != .windows) self.stream.shutdown(io, .both) catch {};
        }

        /// The watchdog (the other side): returns when the exchange is done,
        /// or once it has expired a phase that ran past its deadline.
        fn watch(self: *Exchange) void {
            const io = self.server.io;
            while (true) {
                const phase = self.phase.load(.acquire);
                switch (phase) {
                    .done, .expired, .stopped => return,
                    // A running call has no deadline; wait for it to move on.
                    .processing => io.futexWait(Phase, &self.phase.raw, .processing) catch return,
                    .reading, .writing => {
                        const deadline = self.deadline_ns.load(.acquire);
                        const now = std.Io.Clock.awake.now(io).nanoseconds;
                        if (now >= deadline) {
                            if (self.phase.cmpxchgStrong(phase, .expired, .acq_rel, .acquire) == null) {
                                self.ended_in.store(phase, .release);
                                return;
                            }
                            continue;
                        }
                        const timeout: std.Io.Timeout = .{ .deadline = .{ .raw = .fromNanoseconds(deadline), .clock = .awake } };
                        io.futexWaitTimeout(Phase, &self.phase.raw, phase, timeout) catch return;
                    },
                }
            }
        }
    };

    /// A refused request's answer: its body is read and dropped first (up to
    /// the most a request may carry), so the connection closes with nothing
    /// unread and the client reads the 503 (`refuse`).
    fn busyReply(request: *std.http.Server.Request, transfer_buffer: []u8) RequestError!Reply {
        const busy = plain(.service_unavailable, busy_body);
        const body_reader = request.readerExpectContinue(transfer_buffer) catch |err| switch (err) {
            error.HttpExpectationFailed => return busy,
            error.WriteFailed => return error.WriteFailed,
        };
        _ = body_reader.discard(.limited(max_body_bytes)) catch |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return error.ReadFailed,
        };
        return busy;
    }

    /// What a request is answered with, built before anything is written.
    const Reply = struct {
        status: std.http.Status,
        content_type: ?[]const u8 = null,
        body: []const u8 = "",
        extra_headers: []const std.http.Header = &.{},
    };

    const allow_post = [_]std.http.Header{.{ .name = "allow", .value = "POST" }};
    const bearer_challenge = [_]std.http.Header{.{ .name = "www-authenticate", .value = "Bearer" }};

    fn plain(status: std.http.Status, body: []const u8) Reply {
        return .{ .status = status, .content_type = "text/plain", .body = body };
    }

    /// One HTTP request per connection, then close.
    fn handleConnection(self: *Server, exchange: *Exchange) void {
        var in_buffer: [16 * 1024]u8 = undefined;
        var out_buffer: [16 * 1024]u8 = undefined;
        var transfer_buffer: [8 * 1024]u8 = undefined;
        var stream_reader = exchange.stream.reader(self.io, &in_buffer);
        var stream_writer = exchange.stream.writer(self.io, &out_buffer);
        var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
        var request = http_server.receiveHead() catch |err| {
            log.debug("dropped connection before a request head: {s}", .{@errorName(err)});
            return;
        };
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const replied = if (exchange.refused)
            busyReply(&request, &transfer_buffer)
        else
            self.handleRequest(arena_state.allocator(), &request, exchange, &transfer_buffer);
        const reply = replied catch |err| {
            switch (err) {
                // Given up at its deadline, or cut off mid-body (a client that
                // went away, a deadline, a stop): nothing to answer.
                error.Expired, error.ReadFailed => log.debug("request not read: {s}", .{@errorName(err)}),
                error.OutOfMemory, error.WriteFailed => log.warn("request failed: {s}", .{@errorName(err)}),
            }
            return;
        };
        if (!exchange.beginWriting()) return;
        // The server is stopping: whoever asked is going away with it, and a
        // write to a client that stopped reading would only wait.
        if (self.stopping.load(.acquire)) return;
        respondWith(&request, reply.status, reply.content_type, reply.body, reply.extra_headers) catch |err| {
            log.debug("response not delivered: {s}", .{@errorName(err)});
            return;
        };
        exchange.stream.shutdown(self.io, .send) catch {};
    }

    const RequestError = error{ Expired, OutOfMemory, WriteFailed, ReadFailed };

    fn handleRequest(
        self: *Server,
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        exchange: *Exchange,
        transfer_buffer: []u8,
    ) RequestError!Reply {
        if (self.options.hooks) |hooks| if (hookEvent(request.head.target)) |event| {
            return handleHook(arena, request, exchange, transfer_buffer, hooks, event);
        };
        if (!pathMatches(request.head.target, self.options.path)) {
            return plain(.not_found, "not found; the MCP endpoint is POST " ++ "/mcp\n");
        }
        if (request.head.method != .POST) {
            return .{
                .status = .method_not_allowed,
                .content_type = "text/plain",
                .body = "method not allowed: the MCP endpoint accepts POST only (this server does not stream)\n",
                .extra_headers = &allow_post,
            };
        }

        // Header strings live in the read buffer and die when the body is read:
        // copy what matters first.
        var accept: ?[]const u8 = null;
        var origin: ?[]const u8 = null;
        var protocol_version: ?[]const u8 = null;
        var authorization: ?[]const u8 = null;
        // The editor's own agent says its approvals are the editor's cards
        // (`tools.Context.approvals_by_card`).
        var approvals_by_card = false;
        var header_it = request.iterateHeaders();
        while (header_it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "accept")) {
                accept = try arena.dupe(u8, header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
                origin = try arena.dupe(u8, header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version")) {
                protocol_version = try arena.dupe(u8, header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                authorization = try arena.dupe(u8, header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "x-zigame-approvals")) {
                approvals_by_card = std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "card");
            }
        }
        const content_type: ?[]const u8 = if (request.head.content_type) |value| try arena.dupe(u8, value) else null;

        // A server with a token (the editor driver) answers nobody without
        // it, before anything else is read.
        if (self.options.bearer_token) |token| if (!bearerMatches(token, authorization)) {
            return .{
                .status = .unauthorized,
                .content_type = "text/plain",
                .body = "unauthorized: this server needs its bearer token\n",
                .extra_headers = &bearer_challenge,
            };
        };
        // A lane session's token pins the request to its lane; a token that
        // is no session's is refused (a session that ended, or a stranger).
        var lane_session: ?[]const u8 = null;
        if (self.options.lane_sessions) |sessions| if (authorization) |value| {
            const unknown: Reply = .{ .status = .unauthorized, .content_type = "text/plain", .body = "unauthorized: no lane session holds this token\n", .extra_headers = &bearer_challenge };
            const token = bearerToken(value) orelse return unknown;
            lane_session = (try sessions.laneOfToken(arena, token)) orelse return unknown;
        };
        if (origin) |value| if (!isLocalOrigin(value)) {
            return plain(.forbidden, "origin not allowed: this server only serves local clients\n");
        };
        if (protocol_version) |value| if (!isAcceptedHeaderVersion(value)) {
            return plain(.bad_request, "unsupported MCP-Protocol-Version\n");
        };
        if (accept) |value| if (!acceptsJson(value)) {
            return plain(.not_acceptable, "the MCP endpoint answers with application/json only\n");
        };
        if (content_type) |value| if (!isJsonContentType(value)) {
            return plain(.unsupported_media_type, "content-type must be application/json\n");
        };

        const body_reader = request.readerExpectContinue(transfer_buffer) catch |err| switch (err) {
            error.HttpExpectationFailed => return plain(.expectation_failed, "unsupported expect header\n"),
            error.WriteFailed => return error.WriteFailed,
        };
        const body = body_reader.allocRemaining(arena, .limited(max_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return plain(.payload_too_large, "body too large\n"),
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return error.ReadFailed,
        };

        // The whole request is in: the call runs with no deadline (an
        // approval waits for its person), unless the watchdog was first.
        if (!exchange.beginProcessing()) return error.Expired;
        const outcome = try self.dispatchBody(arena, body, .{ .approvals_by_card = approvals_by_card, .lane_session = lane_session });
        if (outcome.status == .accepted) return .{ .status = .accepted };
        return .{ .status = outcome.status, .content_type = "application/json", .body = outcome.body };
    }

    /// **A lane hook** (`Options.hooks`): POST only, its token before its
    /// body, then the host's answer as JSON.
    fn handleHook(
        arena: std.mem.Allocator,
        request: *std.http.Server.Request,
        exchange: *Exchange,
        transfer_buffer: []u8,
        hooks: HookHandler,
        event: []const u8,
    ) RequestError!Reply {
        if (request.head.method != .POST) {
            return .{ .status = .method_not_allowed, .content_type = "text/plain", .body = "method not allowed: a hook is a POST\n", .extra_headers = &allow_post };
        }
        var given: ?[]const u8 = null;
        var header_it = request.iterateHeaders();
        while (header_it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, hook_token_header)) given = try arena.dupe(u8, std.mem.trim(u8, header.value, " \t"));
        }
        const token = given orelse return plain(.unauthorized, "unauthorized: a hook needs its token\n");
        if (!tokenMatches(hooks.token, token)) return plain(.unauthorized, "unauthorized: a hook needs its token\n");
        const body_reader = request.readerExpectContinue(transfer_buffer) catch |err| switch (err) {
            error.HttpExpectationFailed => return plain(.expectation_failed, "unsupported expect header\n"),
            error.WriteFailed => return error.WriteFailed,
        };
        const body = body_reader.allocRemaining(arena, .limited(max_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return plain(.payload_too_large, "body too large\n"),
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return error.ReadFailed,
        };
        // Making a lane waits on git and a worker's start: no deadline.
        if (!exchange.beginProcessing()) return error.Expired;
        const reply = try hooks.answer(hooks.ctx, arena, event, if (body.len == 0) "{}" else body);
        return .{ .status = reply.status, .content_type = "application/json", .body = reply.body };
    }

    const Outcome = struct {
        status: std.http.Status,
        body: []const u8,
    };

    /// Runs every message in a body and renders the JSON-RPC response(s).
    /// Who sent a request, from its headers.
    const Caller = struct {
        /// `x-zigame-approvals: card` (`tools.Context.approvals_by_card`).
        approvals_by_card: bool = false,
        /// The lane a lane session's token pins it to (`Options.lane_sessions`).
        lane_session: ?[]const u8 = null,
    };

    fn dispatchBody(self: *Server, arena: std.mem.Allocator, body: []const u8, caller: Caller) error{ OutOfMemory, WriteFailed }!Outcome {
        const parsed = jsonrpc.parse(arena, body) catch |err| switch (err) {
            error.ParseError, error.TooDeep => |parse_err| {
                var allocating: std.Io.Writer.Allocating = .init(arena);
                var out: Stringify = .{ .writer = &allocating.writer };
                const message = if (parse_err == error.TooDeep) "Parse error: the body nests arrays and objects deeper than 64 levels" else "Parse error: the body is not valid JSON";
                try jsonrpc.writeError(&out, .null, .parse_error, message, null);
                return .{ .status = .bad_request, .body = allocating.written() };
            },
            error.OutOfMemory => return error.OutOfMemory,
        };

        var allocating: std.Io.Writer.Allocating = .init(arena);
        var out: Stringify = .{ .writer = &allocating.writer };
        if (parsed.is_batch) try out.beginArray();
        var response_count: usize = 0;
        var status: std.http.Status = .ok;
        for (parsed.items) |item| switch (item) {
            .invalid => |invalid| {
                try jsonrpc.writeError(&out, invalid.id, .invalid_request, invalid.reason, null);
                response_count += 1;
                if (!parsed.is_batch) status = .bad_request;
            },
            .response => {},
            .message => |message| {
                const id = message.id orelse {
                    log.debug("notification {s}", .{message.method});
                    continue;
                };
                var failure: Failure = undefined;
                const result = self.produceResult(arena, message, &failure, caller) catch |err| switch (err) {
                    error.Failed => {
                        try jsonrpc.writeError(&out, id, failure.code, failure.message, failure.data_json);
                        response_count += 1;
                        continue;
                    },
                    else => |other| return other,
                };
                try jsonrpc.beginResult(&out, id);
                try out.print("{s}", .{result});
                try jsonrpc.endResponse(&out);
                response_count += 1;
            },
        };
        if (parsed.is_batch) try out.endArray();
        if (response_count == 0) return .{ .status = .accepted, .body = "" };
        return .{ .status = status, .body = allocating.written() };
    }

    /// Why a request could not produce a result (becomes the error object).
    const Failure = struct {
        code: jsonrpc.ErrorCode,
        message: []const u8,
        data_json: ?[]const u8 = null,
    };

    const ProduceError = error{ Failed, OutOfMemory, WriteFailed };

    const Method = enum {
        initialize,
        ping,
        @"tools/list",
        @"tools/call",
        @"resources/list",
        @"resources/read",
        @"resources/templates/list",
    };

    fn fail(arena: std.mem.Allocator, failure: *Failure, code: jsonrpc.ErrorCode, comptime format: []const u8, format_args: anytype) ProduceError {
        failure.* = .{
            .code = code,
            .message = std.fmt.allocPrint(arena, format, format_args) catch return error.OutOfMemory,
        };
        return error.Failed;
    }

    /// The JSON text of a request's `result`, or `Failed` with `failure` filled.
    fn produceResult(self: *Server, arena: std.mem.Allocator, message: jsonrpc.Message, failure: *Failure, caller: Caller) ProduceError![]const u8 {
        var allocating: std.Io.Writer.Allocating = .init(arena);
        var out: Stringify = .{ .writer = &allocating.writer };
        const method = std.meta.stringToEnum(Method, message.method) orelse
            return fail(arena, failure, .method_not_found, "Method not found: {s}", .{message.method});
        const ctx: tools.Context = .{
            .arena = arena,
            .io = self.io,
            .ops = self.ops,
            .project_dir = self.options.project_dir,
            .approve = self.options.approve,
            .gate = self.options.gate,
            .grants = &self.grants,
            .reminder = self.options.reminder orelse &self.own_reminder,
            .edit_trail = self.options.edit_trail,
            // Only where a card stands behind the call: `zigame mcp` has none.
            .approvals_by_card = caller.approvals_by_card and self.options.approve != null,
            .lanes = self.options.lanes,
            .lane_sessions = self.options.lane_sessions,
            .lane_session = caller.lane_session,
            .answer_note = if (self.options.hooks) |hooks| hooks.note else null,
            .job_note = self.options.job_note,
            .old_names = &self.old_names,
        };
        const set = self.options.tool_set;
        switch (method) {
            .initialize => try writeInitializeResult(
                &out,
                message.params,
                if (set) |own| own.name else server_name,
                if (set) |own| own.instructions else if (self.options.lanes != null) instructions_with_lanes else instructions,
            ),
            .ping => {
                try out.beginObject();
                try out.endObject();
            },
            .@"tools/list" => if (set) |own| {
                try out.beginObject();
                try out.objectField("tools");
                try own.list(own.ctx, &out);
                try out.endObject();
            } else {
                try out.beginObject();
                try out.objectField("tools");
                // A lane session's calls have one lane: no `lane` argument.
                var listed = ctx;
                if (ctx.lane_session != null) listed.lanes = null;
                tools.writeToolListWith(listed, &out) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WriteFailed => return error.WriteFailed,
                    error.UnknownTool, error.InvalidParams => unreachable,
                };
                try out.endObject();
            },
            .@"tools/call" => {
                const params = paramsObject(message.params) orelse
                    return fail(arena, failure, .invalid_params, "Invalid params: tools/call needs an object with \"name\"", .{});
                const name_value = params.get("name") orelse
                    return fail(arena, failure, .invalid_params, "Invalid params: missing tool \"name\"", .{});
                const name = switch (name_value) {
                    .string => |string| string,
                    else => return fail(arena, failure, .invalid_params, "Invalid params: \"name\" must be a string", .{}),
                };
                const arguments: ?std.json.ObjectMap = if (params.get("arguments")) |value| switch (value) {
                    .object => |object| object,
                    .null => null,
                    else => return fail(arena, failure, .invalid_params, "Invalid params: \"arguments\" must be an object", .{}),
                } else null;
                var problem: []const u8 = "";
                const called = if (set) |own| own.call(own.ctx, arena, name, arguments, &out, &problem) else tools.call(ctx, name, arguments, &out, &problem);
                called catch |err| switch (err) {
                    error.UnknownTool => return fail(arena, failure, .invalid_params, "Unknown tool: {s}", .{name}),
                    error.InvalidParams => return fail(arena, failure, .invalid_params, "Invalid params: {s}", .{problem}),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WriteFailed => return error.WriteFailed,
                };
            },
            .@"resources/list" => {
                try out.beginObject();
                try out.objectField("resources");
                if (set == null) try resources.writeResourceList(&out) else {
                    try out.beginArray();
                    try out.endArray();
                }
                try out.endObject();
            },
            .@"resources/read" => {
                const params = paramsObject(message.params) orelse
                    return fail(arena, failure, .invalid_params, "Invalid params: resources/read needs an object with \"uri\"", .{});
                const uri_value = params.get("uri") orelse
                    return fail(arena, failure, .invalid_params, "Invalid params: missing \"uri\"", .{});
                const uri = switch (uri_value) {
                    .string => |string| string,
                    else => return fail(arena, failure, .invalid_params, "Invalid params: \"uri\" must be a string", .{}),
                };
                var problem: []const u8 = "";
                const read = if (set == null) resources.read(ctx, uri, &out, &problem) else error.ResourceNotFound;
                read catch |err| switch (err) {
                    error.ResourceNotFound => {
                        failure.* = .{
                            .code = .resource_not_found,
                            .message = "Resource not found",
                            .data_json = try Stringify.valueAlloc(arena, .{ .uri = uri }, .{}),
                        };
                        return error.Failed;
                    },
                    error.Failed => return fail(arena, failure, .internal_error, "Internal error: {s}", .{problem}),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WriteFailed => return error.WriteFailed,
                };
            },
            .@"resources/templates/list" => {
                try out.beginObject();
                try out.objectField("resourceTemplates");
                try out.beginArray();
                try out.endArray();
                try out.endObject();
            },
        }
        return allocating.written();
    }

    fn paramsObject(params: ?std.json.Value) ?std.json.ObjectMap {
        const value = params orelse return null;
        return switch (value) {
            .object => |object| object,
            else => null,
        };
    }

    fn writeInitializeResult(out: *Stringify, params: ?std.json.Value, name: []const u8, text: []const u8) Stringify.Error!void {
        var negotiated: []const u8 = supported_protocol_versions[0];
        if (paramsObject(params)) |object| {
            if (object.get("protocolVersion")) |requested| {
                if (requested == .string and isSupportedProtocolVersion(requested.string)) negotiated = requested.string;
            }
        }
        try out.beginObject();
        try out.objectField("protocolVersion");
        try out.write(negotiated);
        try out.objectField("capabilities");
        try out.beginObject();
        try out.objectField("tools");
        try out.beginObject();
        try out.objectField("listChanged");
        try out.write(false);
        try out.endObject();
        try out.objectField("resources");
        try out.beginObject();
        try out.endObject();
        try out.endObject();
        try out.objectField("serverInfo");
        try out.beginObject();
        try out.objectField("name");
        try out.write(name);
        try out.objectField("version");
        try out.write(version);
        try out.endObject();
        try out.objectField("instructions");
        try out.write(text);
        try out.endObject();
    }
};

/// What a connection past `Options.max_connections` is told when even the
/// refusals are full (`Server.refuse`): written whole, without reading its
/// request.
const busy_response = "HTTP/1.1 503 Service Unavailable\r\n" ++
    "content-type: text/plain\r\n" ++
    "connection: close\r\n" ++
    "content-length: " ++ std.fmt.comptimePrint("{d}", .{busy_body.len}) ++ "\r\n\r\n" ++ busy_body;
const busy_body = "the zigame MCP server is serving as many connections as it allows; try again\n";

/// Answer 503 and close, on the listener thread: the last resort past
/// `Server.max_refusing`. A few dozen bytes into a fresh connection's send
/// buffer never wait on the client, but the request is never read, so the
/// close resets the connection and the client may see the reset instead.
fn refuseBusy(io: std.Io, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    var buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writer.interface.writeAll(busy_response) catch return;
    writer.interface.flush() catch return;
    stream.shutdown(io, .send) catch {};
}

fn respondWith(
    request: *std.http.Server.Request,
    status: std.http.Status,
    content_type: ?[]const u8,
    body: []const u8,
    extra_headers: []const std.http.Header,
) !void {
    var headers: [4]std.http.Header = undefined;
    var count: usize = 0;
    if (content_type) |value| {
        headers[count] = .{ .name = "content-type", .value = value };
        count += 1;
    }
    for (extra_headers) |header| {
        headers[count] = header;
        count += 1;
    }
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = headers[0..count],
    });
}

/// `target` names the endpoint, ignoring a query string and a trailing slash.
pub fn pathMatches(target: []const u8, path: []const u8) bool {
    const without_query = if (std.mem.findScalar(u8, target, '?')) |query_start| target[0..query_start] else target;
    const trimmed = if (without_query.len > 1 and without_query[without_query.len - 1] == '/')
        without_query[0 .. without_query.len - 1]
    else
        without_query;
    return std.mem.eql(u8, trimmed, path);
}

pub fn isSupportedProtocolVersion(candidate: []const u8) bool {
    for (supported_protocol_versions) |supported| {
        if (std.mem.eql(u8, supported, candidate)) return true;
    }
    return false;
}

pub fn isAcceptedHeaderVersion(candidate: []const u8) bool {
    for (accepted_header_versions) |accepted| {
        if (std.mem.eql(u8, accepted, candidate)) return true;
    }
    return false;
}

/// DNS-rebinding guard (the transport spec's MUST): an `Origin`, when a client
/// sends one, has to name this machine.
pub fn isLocalOrigin(origin: []const u8) bool {
    const scheme_end = std.mem.find(u8, origin, "://") orelse return false;
    var host = origin[scheme_end + 3 ..];
    if (std.mem.findScalar(u8, host, '/')) |path_start| host = host[0..path_start];
    if (host.len > 0 and host[0] == '[') {
        const close = std.mem.findScalar(u8, host, ']') orelse return false;
        host = host[0 .. close + 1];
    } else if (std.mem.findScalar(u8, host, ':')) |port_start| {
        host = host[0..port_start];
    }
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]");
}

/// The client's `Accept` allows a JSON body.
pub fn acceptsJson(accept: []const u8) bool {
    var entries = std.mem.splitScalar(u8, accept, ',');
    while (entries.next()) |entry| {
        const media_range = std.mem.trim(u8, entry, " \t");
        const media_type = if (std.mem.findScalar(u8, media_range, ';')) |params_start|
            std.mem.trim(u8, media_range[0..params_start], " \t")
        else
            media_range;
        if (std.ascii.eqlIgnoreCase(media_type, "application/json") or
            std.mem.eql(u8, media_type, "*/*") or
            std.ascii.eqlIgnoreCase(media_type, "application/*")) return true;
    }
    return false;
}

/// `Content-Type` is JSON (parameters such as `charset` allowed).
pub fn isJsonContentType(content_type: []const u8) bool {
    const media_type = if (std.mem.findScalar(u8, content_type, ';')) |params_start|
        content_type[0..params_start]
    else
        content_type;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media_type, " \t"), "application/json");
}

test {
    _ = @import("server_tests.zig");
    _ = @import("server_concurrency_tests.zig");
    _ = @import("server_port_tests.zig");
}
