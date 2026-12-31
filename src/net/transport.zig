//! **Datagrams to a peer, behind one interface** (docs/NETWORKING.md →
//! "Transport"). Everything above this file — the channels, the session, the
//! two sync models — sends and receives fixed-size datagrams to and from an
//! `Address` and never knows whether the wire is a loop in this process, a
//! simulated network with latency and loss, a UDP socket or a WebSocket:
//!
//! | implementation | file | what it is for |
//! | --- | --- | --- |
//! | `SimNetwork` (perfect conditions: a loopback) | `sim_network.zig` | tests, `zigame net simulate`, the gate |
//! | `Udp` | `udp.zig` | two machines (or two processes on one), natively |
//! | `Ws` | `ws.zig` | WebSocket, natively: a host taking browser and native joiners, a native joiner |
//! | `Provider` | `provider.zig` | connections made by an outside service |
//! | the browser's | `web/net.zig` | the page's `WebSocket`: one connection, to the host |
//! | `Mux` | here | several of the above as one: a host taking UDP and WebSocket joiners at once |
//!
//! A datagram is at most `max_datagram` bytes and is delivered whole or not
//! at all; nothing here retries, orders or acknowledges — that is
//! `channel.zig`'s job. `receive` never blocks: a host polls it once per
//! frame until it answers null.
const std = @import("std");

/// The largest datagram any transport carries. Below every common path MTU
/// with headers to spare, so a packet is never fragmented on the way.
pub const max_datagram: usize = 1200;

/// Local to this process. A connection gets a new one even for the same user.
pub const Handle = enum(u64) { _ };

/// Where a peer is.
pub const Address = union(enum) {
    /// An endpoint of an in-process hub (`SimNetwork`), by index.
    hub: u16,
    /// One connection through a provider, never a network or account address.
    provider: Handle,
    /// A UDP peer.
    ip: std.Io.net.IpAddress,
    /// A WebSocket peer: natively the other end of its TCP connection; in the
    /// browser the page's one connection, by the URL's address (`0.0.0.0`
    /// with the URL's port when the URL names a host rather than an IP).
    ws: std.Io.net.IpAddress,

    pub fn eql(self: Address, other: Address) bool {
        return switch (self) {
            .hub => |index| other == .hub and other.hub == index,
            .provider => |handle| other == .provider and other.provider == handle,
            .ip => |*address| other == .ip and address.eql(&other.ip),
            .ws => |*address| other == .ws and address.eql(&other.ws),
        };
    }

    /// `hub:3`, `127.0.0.1:4200` (UDP) or `ws://127.0.0.1:4243`: the
    /// transport is in the text, which is how `net_status` names it per peer.
    pub fn format(self: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .hub => |index| try writer.print("hub:{d}", .{index}),
            .provider => |handle| try writer.print("provider:{d}", .{@intFromEnum(handle)}),
            .ip => |address| try address.format(writer),
            .ws => |address| try writer.print("ws://{f}", .{address}),
        }
    }
};

/// **Several transports as one** (docs/NETWORKING.md → "The browser
/// transport"): a host that takes UDP and WebSocket joiners in one match.
/// `send` goes to the part whose own address is of the destination's kind
/// (`.ip` to the UDP socket, `.ws` to the WebSocket listener); `receive`
/// asks each part in turn, starting one further every call, so a busy part
/// never starves another; `address` is the first part's. The parts stay
/// with whoever made them.
pub const Mux = struct {
    parts: [max_parts]Transport = undefined,
    count: usize = 0,
    /// The part `receive` asks first next time.
    turn: usize = 0,

    pub const max_parts: usize = 4;

    /// A mux over `parts` (1 to `max_parts`, each of its own address kind).
    pub fn init(parts: []const Transport) Mux {
        std.debug.assert(parts.len > 0 and parts.len <= max_parts);
        var self: Mux = .{ .count = parts.len };
        @memcpy(self.parts[0..parts.len], parts);
        return self;
    }

    /// The transport over the parts. `self` must stay where it is.
    pub fn transport(self: *Mux) Transport {
        return .{ .ctx = self, .vtable = &mux_vtable };
    }

    const mux_vtable = Transport.VTable{ .send = send, .receive = receive, .address = address, .poll = poll, .close = close };

    fn poll(ctx: *anyopaque) void {
        const self: *Mux = @ptrCast(@alignCast(ctx));
        for (self.parts[0..self.count]) |part| part.poll();
    }

    fn close(ctx: *anyopaque) void {
        const self: *Mux = @ptrCast(@alignCast(ctx));
        for (self.parts[0..self.count]) |part| part.close();
    }

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) SendError!void {
        const self: *Mux = @ptrCast(@alignCast(ctx));
        for (self.parts[0..self.count]) |part| {
            if (std.meta.activeTag(part.address()) == std.meta.activeTag(to)) return part.send(to, bytes);
        }
        return error.NoSuchPeer;
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?Datagram {
        const self: *Mux = @ptrCast(@alignCast(ctx));
        for (0..self.count) |_| {
            const part = self.parts[self.turn];
            self.turn = (self.turn + 1) % self.count;
            if (part.receive(buffer)) |datagram| return datagram;
        }
        return null;
    }

    fn address(ctx: *anyopaque) Address {
        const self: *Mux = @ptrCast(@alignCast(ctx));
        return self.parts[0].address();
    }
};

/// One received datagram: its sender and its bytes, which live in the buffer
/// the caller handed to `receive` until the next call.
pub const Datagram = struct {
    from: Address,
    bytes: []u8,
};

pub const SendError = error{
    /// Longer than `max_datagram`.
    MessageTooLarge,
    /// The address is not one this transport can reach (a hub index past the
    /// last endpoint, an IP on a hub).
    NoSuchPeer,
    /// The platform refused the send; the reason is in the log.
    SendFailed,
    OutOfMemory,
};

/// The one interface. A value type: copy it freely, it points at the
/// implementation.
pub const Transport = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        send: *const fn (ctx: *anyopaque, to: Address, bytes: []const u8) SendError!void,
        /// The next datagram, copied into `buffer` (at least `max_datagram`
        /// bytes), or null when nothing is waiting. Never blocks.
        receive: *const fn (ctx: *anyopaque, buffer: []u8) ?Datagram,
        address: *const fn (ctx: *anyopaque) Address,
        poll: ?*const fn (ctx: *anyopaque) void = null,
        close: ?*const fn (ctx: *anyopaque) void = null,
    };

    /// Once per display frame, before draining the session's inbox.
    pub fn poll(self: Transport) void {
        if (self.vtable.poll) |pump| pump(self.ctx);
    }

    /// End provider connections. Storage and sockets stay with their owners.
    pub fn close(self: Transport) void {
        if (self.vtable.close) |end| end(self.ctx);
    }

    /// Send one datagram to `to`.
    pub fn send(self: Transport, to: Address, bytes: []const u8) SendError!void {
        if (bytes.len > max_datagram) return error.MessageTooLarge;
        return self.vtable.send(self.ctx, to, bytes);
    }

    /// The next datagram waiting, or null. `buffer` must hold `max_datagram`.
    pub fn receive(self: Transport, buffer: []u8) ?Datagram {
        std.debug.assert(buffer.len >= max_datagram);
        return self.vtable.receive(self.ctx, buffer);
    }

    /// This endpoint's own address (what a peer sends to).
    pub fn address(self: Transport) Address {
        return self.vtable.address(self.ctx);
    }
};

pub const SimNetwork = @import("sim_network.zig").SimNetwork;
pub const Conditions = @import("sim_network.zig").Conditions;
pub const Udp = @import("udp.zig").Udp;
pub const Ws = @import("ws.zig").Ws;
/// A third-party datagram service.
pub const Provider = @import("provider.zig").Provider;

test {
    _ = @import("transport_tests.zig");
    _ = @import("provider_tests.zig");
    _ = @import("sim_network.zig");
    _ = @import("udp.zig");
    _ = @import("ws_frame.zig");
    _ = @import("ws_handshake.zig");
    _ = @import("ws.zig");
}
