//! **Joining a match from a browser page** (docs/WEB.md -> "Joining a match",
//! docs/NETWORKING.md -> "The browser transport"): the page's `WebSocket` to a
//! host started with `zigame net host --ws-port N`, as a `Transport` the live
//! driver runs over exactly as it runs over UDP.
//!
//! The module imports nothing for it. The page moves the bytes through
//! exports (`src/web/host.zig`): after each frame it takes the datagrams the
//! session queued (`takeOutgoing`) and sends each as one binary message;
//! each binary message that arrives is handed in (`deliver`); and it reports
//! its socket's state (`setSocket`). Everything else (the join, what the page
//! tells the person) is decided here, in the core tier, where the native
//! tests drive it against a real host.
//!
//! A host is hostile like any peer: a message longer than a datagram is
//! dropped whole, and a page that cannot keep up loses datagrams (the queues
//! are bounded), which the session's own resends and timeouts cover.
const std = @import("std");
const transport_mod = @import("../net/transport.zig");
const ws_handshake = @import("../net/ws_handshake.zig");
const live_mod = @import("../net/live.zig");
const ops_mod = @import("../ops/ops.zig");

const IpAddress = std.Io.net.IpAddress;
const Transport = transport_mod.Transport;
const Address = transport_mod.Address;
const Session = ops_mod.Session;

const log = @import("../util/log.zig").scoped(.web);

/// The longest datagram, either way (`transport.max_datagram`).
pub const max_datagram = transport_mod.max_datagram;

/// The longest join URL a page hands in.
pub const max_url: usize = 512;
/// Datagrams held each way between two frames before the newest is dropped.
pub const queue_len: usize = 64;

/// The page's socket, as the page reports it.
pub const Socket = enum(u32) {
    connecting = 0,
    open = 1,
    /// Closed after it had opened: the host went away.
    closed = 2,
    /// Closed before it ever opened: nothing answered at that address.
    failed = 3,
    _,
};

/// What the page tells the person (`zigame_web_net_state`).
pub const Status = enum(u32) {
    /// No join was asked for.
    none = 0,
    /// The socket is opening.
    connecting = 1,
    /// Connected; the host has not started the match yet.
    waiting = 2,
    /// The match is running.
    playing = 3,
    /// The socket closed before it opened: no host answered.
    unreachable_host = 4,
    /// The socket closed after it opened: the host went away.
    host_gone = 5,
    /// The match stopped with the socket still open (a peer that left, a
    /// desync): `noteText` says which.
    stopped = 6,
    /// The host refused the join (another sync model, another zigame
    /// version, a full match):
    /// `noteText` says why. Reloading the same link will not help.
    refused = 7,
};

/// A match's sync model.
pub const Model = live_mod.Model;

/// `zigame_web_join`'s number for a link without `&model=`: the page names no
/// model and plays the host's (the host's welcome names it).
pub const host_model: u32 = 3;

/// The sync model a page asks for, by number (`zigame_web_join`): 0 lockstep,
/// 1 rollback, 2 state sync, or null for `host_model`, the host's.
pub fn modelFor(code: u32) error{UnknownModel}!?live_mod.Model {
    return switch (code) {
        0 => .lockstep,
        1 => .rollback,
        2 => .state_sync,
        host_model => null,
        else => error.UnknownModel,
    };
}

/// A bounded queue of datagrams.
const Queue = struct {
    lengths: [queue_len]u16 = undefined,
    bytes: [queue_len][max_datagram]u8 = undefined,
    head: usize = 0,
    count: usize = 0,
    dropped: u64 = 0,

    fn push(self: *Queue, datagram: []const u8) void {
        if (self.count == queue_len or datagram.len > max_datagram) {
            self.dropped += 1;
            return;
        }
        const at = (self.head + self.count) % queue_len;
        self.lengths[at] = @intCast(datagram.len);
        @memcpy(self.bytes[at][0..datagram.len], datagram);
        self.count += 1;
    }

    fn pop(self: *Queue, out: []u8) ?usize {
        if (self.count == 0) return null;
        const length: usize = self.lengths[self.head];
        @memcpy(out[0..length], self.bytes[self.head][0..length]);
        self.head = (self.head + 1) % queue_len;
        self.count -= 1;
        return length;
    }
};

pub const JoinError = error{
    /// Not a `ws://` or `wss://` URL with a host.
    BadUrl,
    /// A join (or a host) is already live in this Session.
    AlreadyLive,
} || live_mod.CreateError;

/// **One page's connection to its host.** On the heap: the live driver holds
/// its transport.
pub const Browser = struct {
    /// The host, as every datagram from it is addressed (`hostAddress`).
    host: IpAddress,
    url: [max_url]u8 = undefined,
    url_len: usize = 0,
    socket: Socket = .connecting,
    /// The socket was open at some point.
    opened: bool = false,
    outgoing: Queue = .{},
    incoming: Queue = .{},

    /// **Join the host at `url_text`** on `session`, which is playing its
    /// default scene: the session's live driver now runs over this
    /// connection. The page opens its socket to the same URL. `model` null
    /// (a link without `&model=`) plays the host's.
    pub fn join(allocator: std.mem.Allocator, session: *Session, url_text: []const u8, model: ?live_mod.Model) JoinError!*Browser {
        if (session.net_live != null) return error.AlreadyLive;
        if (url_text.len > max_url) return error.BadUrl;
        const url = ws_handshake.parseUrl(url_text) catch return error.BadUrl;
        const self = try allocator.create(Browser);
        errdefer allocator.destroy(self);
        self.* = .{ .host = hostAddress(url) };
        @memcpy(self.url[0..url_text.len], url_text);
        self.url_len = url_text.len;
        session.net_live = try live_mod.Live.join(allocator, session.io, session, self.transport(), null, .{ .ws = self.host }, .{ .model = model });
        log.info("joining {s} ({s})", .{ url_text, session.net_live.?.modelText() });
        return self;
    }

    /// Free it, after the Session (whose live driver sends through it to the
    /// last, its leaving included).
    pub fn destroy(self: *Browser, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    pub fn transport(self: *Browser) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = Transport.VTable{ .send = send, .receive = receive, .address = address };

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) transport_mod.SendError!void {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        if (to != .ws or !to.ws.eql(&self.host)) return error.NoSuchPeer;
        // Nothing goes out once the socket has closed.
        if (self.socket == .closed or self.socket == .failed) return;
        self.outgoing.push(bytes);
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?transport_mod.Datagram {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        const length = self.incoming.pop(buffer) orelse return null;
        return .{ .from = .{ .ws = self.host }, .bytes = buffer[0..length] };
    }

    fn address(ctx: *anyopaque) Address {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        return .{ .ws = self.host };
    }

    /// The page's side: the next datagram to send, copied to `out` (a
    /// datagram's room), or null. Only while the socket is open: what the
    /// session sends before that waits here.
    pub fn takeOutgoing(self: *Browser, out: []u8) ?usize {
        std.debug.assert(out.len >= max_datagram);
        if (self.socket != .open) return null;
        return self.outgoing.pop(out);
    }

    /// The page's side: one binary message arrived. Longer than a datagram
    /// is not a zigame host's, and is dropped.
    pub fn deliver(self: *Browser, bytes: []const u8) void {
        if (bytes.len > max_datagram) {
            self.incoming.dropped += 1;
            return;
        }
        self.incoming.push(bytes);
    }

    /// The page's side: its socket's state changed.
    pub fn setSocket(self: *Browser, state: Socket) void {
        switch (state) {
            .connecting, .open, .closed, .failed => {},
            _ => return,
        }
        if (state == .open) self.opened = true;
        // A socket that had opened and then closed is a host gone, however the page says it.
        self.socket = if (state == .failed and self.opened) .closed else state;
        if (self.socket == .closed or self.socket == .failed) {
            log.info("the connection to {s} {s}", .{ self.urlText(), if (self.socket == .closed) "closed" else "could not be opened" });
        }
    }

    pub fn urlText(self: *const Browser) []const u8 {
        return self.url[0..self.url_len];
    }

    /// What the page tells the person, from the socket and the live driver.
    pub fn status(self: *const Browser, session: *const Session) Status {
        switch (self.socket) {
            .failed => return .unreachable_host,
            .closed => return .host_gone,
            else => {},
        }
        const live = session.net_live orelse return .host_gone;
        if (live.refused) return .refused;
        if (live.stopped) return .stopped;
        if (live.isRunning()) return .playing;
        return if (self.socket == .open) .waiting else .connecting;
    }

    /// Datagrams dropped: queues full, or a message too long.
    pub fn dropped(self: *const Browser) u64 {
        return self.outgoing.dropped + self.incoming.dropped;
    }
};

/// The address a page's host goes by: the URL's IP and port, or `0.0.0.0`
/// with the URL's port for a host name (a page cannot resolve one, and needs
/// none: it has one peer).
pub fn hostAddress(url: ws_handshake.Url) IpAddress {
    return IpAddress.parse(url.host, url.port) catch .{ .ip4 = .unspecified(url.port) };
}

test {
    _ = @import("net_tests.zig");
}
