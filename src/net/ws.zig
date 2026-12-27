//! **The WebSocket transport, natively** (docs/NETWORKING.md → "The browser
//! transport"): a host listens on a TCP port and takes joiners that speak
//! RFC 6455 (a browser page's `WebSocket`, or another zigame through
//! `connect`); a joiner connects to one host. One datagram is one binary
//! message each way, so the session above cannot tell this from UDP: peers
//! are `.ws` addresses (the other end of each connection), `send` never
//! blocks, `receive` never blocks.
//!
//! Plain `ws://` only: a host reached as `wss://` (the page itself on https)
//! sits behind a proxy that ends the TLS and forwards plain WebSocket here.
//!
//! **Threads.** Built like the MCP server (`mcp/server.zig`), for the same
//! reason (Windows: a socket is never closed under a reader, a stuck read is
//! canceled): the transport owns its `std.Io.Threaded`; a host's listener is
//! a thread parked in `accept`, woken by a connection to itself; every
//! connection is one task in `tasks`, whose reader and writer race in an
//! `Io.Select`; `destroy` gives the writers a moment to send what is queued
//! and their close frames, then ends whatever is left itself (`endAll`).
//!
//! **A peer cannot hurt the host.** The upgrade has `handshake_ms` to arrive
//! and `ws_handshake.max_head` bytes; a frame that breaks the protocol, or
//! announces more than one datagram, closes that one connection with the
//! matching status code (`ws_frame.zig`); at most `max_connections` are
//! served. A peer that stops reading fills only its own queue of
//! `out_limit` bytes, after which datagrams to it are dropped as UDP would
//! lose them, and the session's own timeouts decide what that peer is.
const std = @import("std");
const builtin = @import("builtin");
const transport_mod = @import("transport.zig");
const listen_address = @import("../util/listen_address.zig");
const ws_frame = @import("ws_frame.zig");
const handshake = @import("ws_handshake.zig");

const Allocator = std.mem.Allocator;
const IpAddress = std.Io.net.IpAddress;
const Stream = std.Io.net.Stream;
const Transport = transport_mod.Transport;
const Address = transport_mod.Address;
const max_datagram = transport_mod.max_datagram;
const log = std.log.scoped(.net);

/// The transport needs threads; the browser's is `web/net.zig`.
pub const available = !builtin.single_threaded;

/// Connections a host serves at once, upgraded or still upgrading.
pub const max_connections: u32 = 64;
/// Encoded frames one connection may have waiting to be written.
pub const out_limit: usize = 64 * 1024;
/// How long a connection has to finish its upgrade.
pub const handshake_ms: u64 = 5000;
/// After a peer closes or breaks the protocol, how long its writer may take
/// to send the close frame and what was queued before it.
const linger_ms: u64 = 1000;
/// How long `destroy` lets the writers flush before it ends their connections.
const destroy_flush_ms: u64 = 500;
/// Received datagrams held before the oldest is dropped.
const ring_len: usize = 256;
/// The longest `host[:port]` and path a joiner sends in its request.
const max_target: usize = 255;

const Slot = struct {
    from: IpAddress,
    len: u16,
    bytes: [max_datagram]u8,
};

/// One TCP connection, on the heap (`std.heap.page_allocator`: allocated on
/// the listener thread and freed on its task, so never the caller's).
const Conn = struct {
    stream: Stream = undefined,
    /// `stream` is open (a joiner's is opened on its task).
    connected: bool = false,
    peer: IpAddress,
    decoder: ws_frame.Decoder,
    /// The upgrade head as it arrives.
    head: [handshake.max_head]u8 = undefined,
    /// Encoded frames waiting for the writer (under `Ws.mutex`).
    pending: [out_limit]u8 = undefined,
    pending_len: usize = 0,
    /// The writer's copy, written outside the lock.
    sending: [out_limit]u8 = undefined,
    /// Signaled when `pending` gains bytes or `finishing` is set.
    wake: std.Io.Condition = .init,
    /// A close frame is queued (or the connection is ending): nothing more is
    /// queued, and the writer stops once `pending` is written.
    finishing: bool = false,
    /// Upgraded: the reader and writer run.
    open: bool = false,
    /// The transport has ended the connection (`Ws.endAll`): what its timers
    /// wait on.
    over: std.Io.Event = .unset,
    /// A full queue was reported for this connection already.
    told_full: bool = false,
};

pub const Ws = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    io: std.Io,
    side: Side,
    /// A host's address for joiners on this machine; a joiner's host.
    own: IpAddress,
    /// A host's listening socket.
    listener: std.Io.net.Server = undefined,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Every connection's task.
    tasks: std.Io.Group = .init,
    /// Connection tasks running.
    active: std.atomic.Value(u32) = .init(0),
    /// Guards `conns`, the ring and every connection's queue.
    mutex: std.Io.Mutex = .init,
    /// Every connection there is, from its start, so that `destroy` can end
    /// each one. A datagram can be sent on a host's once it is upgraded, on a
    /// joiner's one at any time (it waits for the upgrade).
    conns: std.ArrayList(*Conn) = .empty,
    ring: []Slot,
    ring_head: usize = 0,
    ring_count: usize = 0,
    /// Datagrams dropped because the ring was full.
    ring_dropped: u64 = 0,
    /// Datagrams `receive` handed out (the caller's thread only).
    received: u64 = 0,
    /// Datagrams dropped because the peer's queue was full.
    sends_dropped: std.atomic.Value(usize) = .init(0),
    /// Connections closed for breaking the protocol, or refused the upgrade.
    peers_dropped: std.atomic.Value(usize) = .init(0),
    /// A joiner's connection could not be opened, or has ended.
    ended: std.atomic.Value(bool) = .init(false),
    /// A joiner's request target.
    authority: [max_target]u8 = undefined,
    authority_len: usize = 0,
    path: [max_target]u8 = undefined,
    path_len: usize = 0,

    const Side = enum { host, joiner };

    pub const OpenError = error{ Unavailable, OutOfMemory, BindFailed, SpawnFailed, BadTarget };

    fn create(allocator: Allocator, side: Side, own: IpAddress) error{OutOfMemory}!*Ws {
        const self = try allocator.create(Ws);
        errdefer allocator.destroy(self);
        const ring = try allocator.alloc(Slot, ring_len);
        errdefer allocator.free(ring);
        self.* = .{
            .allocator = allocator,
            .threaded = .init(std.heap.page_allocator, .{}),
            .io = undefined,
            .side = side,
            .own = own,
            .ring = ring,
        };
        self.io = self.threaded.io();
        errdefer self.threaded.deinit();
        try self.conns.ensureTotalCapacityPrecise(allocator, max_connections);
        return self;
    }

    fn free(self: *Ws) void {
        self.conns.deinit(self.allocator);
        self.allocator.free(self.ring);
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    /// **Host**: listen on `at` (port 0 for any free one) for joiners. A test
    /// build listens on the loopback only (`listen_address.zig`).
    pub fn listen(allocator: Allocator, at: IpAddress) OpenError!*Ws {
        if (comptime !available) return error.Unavailable;
        if (listen_address.refusesInTest(at)) return error.BindFailed;
        const self = try create(allocator, .host, at);
        errdefer self.free();
        self.listener = at.listen(self.io, .{ .reuse_address = true }) catch |err| {
            log.warn("ws: could not listen on {f} ({s})", .{ at, @errorName(err) });
            return error.BindFailed;
        };
        errdefer self.listener.deinit(self.io);
        self.own = resolvedLocal(self.listener.socket.address);
        self.thread = std.Thread.spawn(.{}, listenLoop, .{self}) catch return error.SpawnFailed;
        return self;
    }

    /// **Joiner**: connect to the host at `peer`, asking for `path` on
    /// `authority` (the URL's `host[:port]`). Returns at once: the connection
    /// is made on a task, and datagrams sent meanwhile wait for it.
    pub fn connect(allocator: Allocator, peer: IpAddress, authority: []const u8, path: []const u8) OpenError!*Ws {
        if (comptime !available) return error.Unavailable;
        if (authority.len == 0 or authority.len > max_target or path.len == 0 or path.len > max_target) return error.BadTarget;
        const self = try create(allocator, .joiner, peer);
        errdefer self.free();
        @memcpy(self.authority[0..authority.len], authority);
        self.authority_len = authority.len;
        @memcpy(self.path[0..path.len], path);
        self.path_len = path.len;
        const conn = try std.heap.page_allocator.create(Conn);
        conn.* = .{ .peer = peer, .decoder = .init(.client) };
        self.conns.appendAssumeCapacity(conn);
        _ = self.active.fetchAdd(1, .acq_rel);
        self.tasks.concurrent(self.io, serveJoiner, .{ self, conn }) catch {
            _ = self.active.fetchSub(1, .acq_rel);
            self.conns.clearRetainingCapacity();
            std.heap.page_allocator.destroy(conn);
            return error.SpawnFailed;
        };
        return self;
    }

    /// Stop listening, tell every peer the host is going away (close 1001,
    /// after whatever was queued for it), and free everything. What is not
    /// done in `destroy_flush_ms` is ended (`endAll`).
    pub fn destroy(self: *Ws) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| {
            self.wake();
            thread.join();
            self.thread = null;
        }
        self.mutex.lockUncancelable(self.io);
        for (self.conns.items) |conn| self.queueClose(conn, ws_frame.close_going_away);
        self.mutex.unlock(self.io);
        var waited: u64 = 0;
        while (self.openCount() > 0 and waited < destroy_flush_ms) : (waited += 5) {
            std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch break;
        }
        self.endAll();
        self.tasks.cancel(self.io);
        self.free();
    }

    /// **End every connection that is still there, without counting on a
    /// cancel to reach it.** One can pass by a task that has only just begun
    /// (`mcp.Server.endAll` says how), and then `destroy` waited for ever for a
    /// client that had connected and said nothing. So the timers are told, and
    /// a read or a write ends with its socket.
    fn endAll(self: *Ws) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.conns.items) |conn| {
            conn.over.set(self.io);
            // On Windows only a cancel may end a read: the pinned std has no
            // answer for the status a socket shut down under one gives.
            if (builtin.os.tag != .windows and conn.connected) conn.stream.shutdown(self.io, .both) catch {};
        }
    }

    pub fn transport(self: *Ws) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// A host's address for a joiner on this machine (the loopback when it
    /// listens on every address); a joiner's host.
    pub fn localAddress(self: *const Ws) IpAddress {
        return self.own;
    }

    /// Connections closed for breaking the protocol, or refused the upgrade.
    pub fn peersDropped(self: *const Ws) u64 {
        return self.peers_dropped.load(.acquire);
    }

    /// Datagrams dropped because their peer had stopped taking them.
    pub fn sendsDropped(self: *const Ws) u64 {
        return self.sends_dropped.load(.acquire);
    }

    /// A joiner whose connection could not be made, or has closed: nothing
    /// more will arrive.
    pub fn failed(self: *const Ws) bool {
        return self.ended.load(.acquire);
    }

    const vtable = Transport.VTable{ .send = send, .receive = receive, .address = address };

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) transport_mod.SendError!void {
        const self: *Ws = @ptrCast(@alignCast(ctx));
        if (to != .ws) return error.NoSuchPeer;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.conns.items) |conn| {
            if (!conn.peer.eql(&to.ws) or (self.side == .host and !conn.open)) continue;
            self.queue(conn, .binary, bytes);
            return;
        }
        return error.NoSuchPeer;
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?transport_mod.Datagram {
        const self: *Ws = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ring_count == 0) return null;
        const slot = &self.ring[self.ring_head];
        self.ring_head = (self.ring_head + 1) % ring_len;
        self.ring_count -= 1;
        @memcpy(buffer[0..slot.len], slot.bytes[0..slot.len]);
        self.received += 1;
        return .{ .from = .{ .ws = slot.from }, .bytes = buffer[0..slot.len] };
    }

    fn address(ctx: *anyopaque) Address {
        const self: *Ws = @ptrCast(@alignCast(ctx));
        return .{ .ws = self.own };
    }

    /// Connections still writing (upgraded and not yet ended).
    fn openCount(self: *Ws) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.conns.items) |conn| count += @intFromBool(conn.open);
        return count;
    }

    /// Queue one frame for `conn` (mutex held). A frame that does not fit is
    /// dropped: the peer has stopped taking what it is sent.
    fn queue(self: *Ws, conn: *Conn, opcode: ws_frame.Opcode, payload: []const u8) void {
        if (conn.finishing) return;
        const masked = self.side == .joiner;
        const size = ws_frame.encodedLen(payload.len, masked);
        if (out_limit - conn.pending_len < size) {
            _ = self.sends_dropped.fetchAdd(1, .acq_rel);
            if (!conn.told_full) {
                conn.told_full = true;
                log.info("ws: {f} is not taking what it is sent; datagrams to it are dropped until it does", .{conn.peer});
            }
            return;
        }
        _ = ws_frame.encode(conn.pending[conn.pending_len..], opcode, payload, if (masked) self.maskKey() else null) catch unreachable;
        conn.pending_len += size;
        conn.wake.signal(self.io);
    }

    /// Queue a close frame with `code` and end the connection's writing
    /// (mutex held). Without room for the frame the connection just ends.
    fn queueClose(self: *Ws, conn: *Conn, code: u16) void {
        if (conn.finishing) return;
        const masked = self.side == .joiner;
        if (out_limit - conn.pending_len >= ws_frame.encodedLen(2, masked)) {
            _ = ws_frame.encodeClose(conn.pending[conn.pending_len..], code, if (masked) self.maskKey() else null) catch unreachable;
            conn.pending_len += ws_frame.encodedLen(2, masked);
        }
        conn.finishing = true;
        conn.wake.signal(self.io);
    }

    fn maskKey(self: *Ws) [4]u8 {
        var key: [4]u8 = undefined;
        self.io.random(&key);
        return key;
    }

    /// A datagram arrived from `from`. A full ring drops its oldest.
    fn deliver(self: *Ws, from: IpAddress, bytes: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ring_count == ring_len) {
            self.ring_head = (self.ring_head + 1) % ring_len;
            self.ring_count -= 1;
            self.ring_dropped += 1;
        }
        const slot = &self.ring[(self.ring_head + self.ring_count) % ring_len];
        slot.from = from;
        slot.len = @intCast(bytes.len);
        @memcpy(slot.bytes[0..bytes.len], bytes);
        self.ring_count += 1;
    }

    /// Unblocks a listener parked in `accept` by connecting to it once.
    fn wake(self: *Ws) void {
        const stream = self.own.connect(self.io, .{ .mode = .stream }) catch |err| {
            switch (err) {
                // Somebody else's connection ended it before this one
                // (`mcp.Server.wake`).
                error.ConnectionRefused, error.ConnectionResetByPeer => {},
                else => log.warn("ws: could not wake the listener: {s}", .{@errorName(err)}),
            }
            return;
        };
        stream.close(self.io);
    }

    fn listenLoop(self: *Ws) void {
        // Closed as soon as nobody accepts any more, so that `wake` is refused
        // there and never waits behind a hundred others (`mcp.Server.listenLoop`).
        defer self.listener.socket.close(self.io);
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| {
                if (self.stopping.load(.acquire)) return;
                switch (err) {
                    error.ConnectionAborted, error.WouldBlock, error.ProtocolFailure => continue,
                    else => {
                        log.warn("ws: accept failed, no more joiners are taken ({s})", .{@errorName(err)});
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

    /// Give an accepted connection a task of its own, or past
    /// `max_connections` answer it 503 and close it.
    fn admit(self: *Ws, stream: Stream) void {
        if (self.active.load(.acquire) >= max_connections) {
            log.info("ws: at its limit of {d} connections; one more was refused", .{max_connections});
            writeAll(self.io, stream, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
            stream.close(self.io);
            return;
        }
        const conn = std.heap.page_allocator.create(Conn) catch {
            stream.close(self.io);
            return;
        };
        conn.* = .{ .stream = stream, .connected = true, .peer = stream.socket.address, .decoder = .init(.server) };
        _ = self.active.fetchAdd(1, .acq_rel);
        self.mutex.lockUncancelable(self.io);
        self.conns.appendAssumeCapacity(conn);
        self.mutex.unlock(self.io);
        self.tasks.concurrent(self.io, serveHost, .{ self, conn }) catch self.finish(conn);
    }

    /// The end of a connection's task: out of the table, closed, freed.
    fn finish(self: *Ws, conn: *Conn) void {
        self.mutex.lockUncancelable(self.io);
        for (self.conns.items, 0..) |item, index| {
            if (item == conn) {
                _ = self.conns.swapRemove(index);
                break;
            }
        }
        self.mutex.unlock(self.io);
        if (self.side == .joiner) self.ended.store(true, .release);
        if (conn.connected) conn.stream.close(self.io);
        std.heap.page_allocator.destroy(conn);
        _ = self.active.fetchSub(1, .acq_rel);
    }

    /// A joiner's connection, on a host: the upgrade within `handshake_ms`,
    /// then frames both ways until either side ends it.
    fn serveHost(self: *Ws, conn: *Conn) void {
        defer self.finish(conn);
        if (!self.withDeadline(conn, upgradeAsHost)) return;
        self.mutex.lockUncancelable(self.io);
        conn.open = true;
        self.mutex.unlock(self.io);
        self.pump(conn);
    }

    /// A joiner's one connection: made, upgraded, then frames both ways.
    fn serveJoiner(self: *Ws, conn: *Conn) void {
        defer self.finish(conn);
        if (!self.withDeadline(conn, upgradeAsJoiner)) {
            log.warn("ws: could not join {f}: no WebSocket host answered there in time (is it running, with --ws-port, and reachable?)", .{conn.peer});
            return;
        }
        self.mutex.lockUncancelable(self.io);
        conn.open = true;
        self.mutex.unlock(self.io);
        self.pump(conn);
    }

    const Step = union(enum) { done: bool, timer: void };

    /// `step` raced against `handshake_ms`; false when it failed, ran out of
    /// time or the transport is closing.
    fn withDeadline(self: *Ws, conn: *Conn, comptime step: fn (*Ws, *Conn) bool) bool {
        var results: [2]Step = undefined;
        var select: std.Io.Select(Step) = .init(self.io, &results);
        defer select.cancelDiscard();
        select.concurrent(.done, step, .{ self, conn }) catch return false;
        select.concurrent(.timer, timer, .{ self.io, conn, handshake_ms }) catch return false;
        const first = select.await() catch return false;
        return switch (first) {
            .done => |ok| ok,
            .timer => false,
        };
    }

    /// Returns after `ms`, or as soon as the transport ends `conn`.
    fn timer(io: std.Io, conn: *Conn, ms: u64) void {
        const clock: std.Io.Clock = .awake;
        const end = clock.now(io).addDuration(.fromMilliseconds(@intCast(ms)));
        // A wait may also end for no reason.
        while (clock.now(io).nanoseconds < end.nanoseconds) {
            conn.over.waitTimeout(io, .{ .deadline = .{ .raw = end, .clock = clock } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
            return;
        }
    }

    /// Read a joiner's upgrade request and answer it: 101, or a refusal.
    fn upgradeAsHost(self: *Ws, conn: *Conn) bool {
        var got: usize = 0;
        const end = while (true) {
            var parts = [_][]u8{conn.head[got..]};
            const count = conn.stream.read(self.io, &parts) catch return false;
            if (count == 0) return false;
            got += count;
            if (handshake.headEnd(conn.head[0..got]) catch {
                self.refuse(conn, error.BadRequest);
                return false;
            }) |at| break at;
        };
        const request = handshake.parseRequest(conn.head[0..end]) catch |err| {
            self.refuse(conn, err);
            return false;
        };
        var answer: [256]u8 = undefined;
        const response = handshake.writeResponse(&answer, request.key) catch unreachable;
        writeAll(self.io, conn.stream, response) catch return false;
        // A client may not send before the answer, but bytes that came
        // with the head are frames all the same.
        return self.feed(conn, conn.head[end..got]);
    }

    fn refuse(self: *Ws, conn: *Conn, reason: handshake.RequestError) void {
        _ = self.peers_dropped.fetchAdd(1, .acq_rel);
        log.info("ws: refused {f}: not a WebSocket upgrade ({s})", .{ conn.peer, @errorName(reason) });
        var answer: [256]u8 = undefined;
        const refusal = handshake.writeRefusal(&answer, reason) catch unreachable;
        writeAll(self.io, conn.stream, refusal) catch {};
    }

    /// Connect, send the upgrade request and check the host's answer.
    fn upgradeAsJoiner(self: *Ws, conn: *Conn) bool {
        const stream = conn.peer.connect(self.io, .{ .mode = .stream }) catch return false;
        self.mutex.lockUncancelable(self.io);
        conn.stream = stream;
        conn.connected = true;
        self.mutex.unlock(self.io);
        // `endAll` came before there was a socket to end.
        if (conn.over.isSet()) return false;
        var raw: [16]u8 = undefined;
        self.io.random(&raw);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &raw);
        var request: [2 * max_target + 160]u8 = undefined;
        const text = handshake.writeRequest(&request, self.authority[0..self.authority_len], self.path[0..self.path_len], &key) catch unreachable;
        writeAll(self.io, conn.stream, text) catch return false;
        var got: usize = 0;
        const end = while (true) {
            var parts = [_][]u8{conn.head[got..]};
            const count = conn.stream.read(self.io, &parts) catch return false;
            if (count == 0) return false;
            got += count;
            if (handshake.headEnd(conn.head[0..got]) catch return false) |at| break at;
        };
        handshake.checkResponse(conn.head[0..end], &key) catch |err| {
            log.warn("ws: {f} did not accept the upgrade ({s})", .{ conn.peer, @errorName(err) });
            return false;
        };
        return self.feed(conn, conn.head[end..got]);
    }

    const Pump = union(enum) { read: void, write: void, linger: void };

    /// An upgraded connection: its reader and writer race. When the reader
    /// ends (the peer closed, or broke the protocol and was answered with a
    /// close), the writer gets `linger_ms` to send what is queued; when the
    /// writer ends (it sent the close, or the socket failed), the reader is
    /// canceled.
    fn pump(self: *Ws, conn: *Conn) void {
        var results: [3]Pump = undefined;
        var select: std.Io.Select(Pump) = .init(self.io, &results);
        defer select.cancelDiscard();
        select.concurrent(.read, readLoop, .{ self, conn }) catch return;
        select.concurrent(.write, writeLoop, .{ self, conn }) catch return;
        const first = select.await() catch return;
        if (first != .read) return;
        self.mutex.lockUncancelable(self.io);
        self.queueClose(conn, ws_frame.close_normal);
        self.mutex.unlock(self.io);
        select.concurrent(.linger, timer, .{ self.io, conn, linger_ms }) catch return;
        _ = select.await() catch return;
    }

    fn readLoop(self: *Ws, conn: *Conn) void {
        while (self.drain(conn)) {
            var parts = [_][]u8{conn.decoder.writable()};
            const count = conn.stream.read(self.io, &parts) catch return;
            if (count == 0) return;
            conn.decoder.commit(count);
        }
    }

    fn writeLoop(self: *Ws, conn: *Conn) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (conn.pending_len == 0 and !conn.finishing) {
                conn.wake.wait(self.io, &self.mutex) catch {
                    self.mutex.unlock(self.io);
                    return;
                };
            }
            const count = conn.pending_len;
            @memcpy(conn.sending[0..count], conn.pending[0..count]);
            conn.pending_len = 0;
            const last = conn.finishing;
            self.mutex.unlock(self.io);
            if (count > 0) writeAll(self.io, conn.stream, conn.sending[0..count]) catch return;
            if (last) return;
        }
    }

    /// Bytes that arrived outside the read loop (with the upgrade's head).
    fn feed(self: *Ws, conn: *Conn, bytes: []const u8) bool {
        var rest = bytes;
        while (rest.len > 0) {
            const room = conn.decoder.writable();
            const count = @min(room.len, rest.len);
            @memcpy(room[0..count], rest[0..count]);
            conn.decoder.commit(count);
            rest = rest[count..];
            if (!self.drain(conn)) return false;
        }
        return true;
    }

    /// Act on every whole frame received; false once the connection ends.
    fn drain(self: *Ws, conn: *Conn) bool {
        while (true) {
            const event = conn.decoder.next() catch |err| {
                _ = self.peers_dropped.fetchAdd(1, .acq_rel);
                log.info("ws: closed {f}: it broke the protocol ({s})", .{ conn.peer, @errorName(err) });
                self.mutex.lockUncancelable(self.io);
                self.queueClose(conn, ws_frame.closeCodeFor(err));
                self.mutex.unlock(self.io);
                return false;
            } orelse return true;
            switch (event) {
                .message => |bytes| self.deliver(conn.peer, bytes),
                .ping => |bytes| {
                    self.mutex.lockUncancelable(self.io);
                    self.queue(conn, .pong, bytes);
                    self.mutex.unlock(self.io);
                },
                .pong => {},
                .close => {
                    self.mutex.lockUncancelable(self.io);
                    self.queueClose(conn, ws_frame.close_normal);
                    self.mutex.unlock(self.io);
                    return false;
                },
            }
        }
    }
};

fn writeAll(io: std.Io, stream: Stream, bytes: []const u8) std.Io.Writer.Error!void {
    var writer = stream.writer(io, &.{});
    return writer.interface.writeAll(bytes);
}

/// The address a joiner on this machine connects to for a socket listening
/// on every address: the loopback on the same port (as `udp.zig`).
fn resolvedLocal(bound: IpAddress) IpAddress {
    switch (bound) {
        .ip4 => |ip4| {
            if (std.mem.eql(u8, &ip4.bytes, &.{ 0, 0, 0, 0 })) return .{ .ip4 = .loopback(ip4.port) };
            return bound;
        },
        .ip6 => |ip6| {
            if (std.mem.allEqual(u8, &ip6.bytes, 0)) return .{ .ip6 = .loopback(ip6.port) };
            return bound;
        },
    }
}

test {
    _ = @import("ws_tests.zig");
}
