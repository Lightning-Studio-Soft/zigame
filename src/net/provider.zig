//! A non-blocking datagram service for a live match. The service knows its
//! native connections. Only the local handle for each crosses this boundary.
const std = @import("std");
const log = @import("../util/log.zig").scoped(.net);
const wire = @import("transport.zig");
const Handle = wire.Handle;

// A new provider must not resurrect an earlier one's connections either.
// This counter never goes on the wire or into the simulation.
var last: std.atomic.Value(u64) = .init(0);

fn fresh() error{Exhausted}!Handle {
    var seen = last.load(.monotonic);
    while (seen < std.math.maxInt(u64)) {
        seen = last.cmpxchgWeak(seen, seen + 1, .monotonic, .monotonic) orelse return @fromBackingInt(@intCast(seen + 1));
    }
    return error.Exhausted;
}

/// One endpoint. Keep it and its context in place until Live closes it.
/// All calls are on the session thread. No callback may wait for the network.
pub const Provider = struct {
    ctx: *anyopaque,
    callbacks: *const Callbacks,
    own: Handle,
    closed: bool = false,
    peers: [32]Handle = undefined,
    count: usize = 0,
    // A close event can precede the last read from the service. Remember
    // only these handles, for one bounded drain, never for sending.
    draining: [32]Handle = undefined,
    draining_count: usize = 0,
    queue: [capacity]Packet = undefined,
    head: usize = 0,
    waiting: usize = 0,

    /// Maximum queued packets and maximum reads per poll, even for bad input.
    pub const capacity = 256;

    /// One complete message, borrowed until the next call into the service.
    pub const Incoming = struct { from: Handle, bytes: []const u8 };

    /// Poll processes connection events (accept/retire). False means the
    /// service is gone. Send consumes the bytes before returning. Receive
    /// returns null when empty. Close releases every native connection.
    pub const Callbacks = struct {
        poll: *const fn (*anyopaque, *Provider) bool,
        send: *const fn (*anyopaque, Handle, []const u8) wire.SendError!void,
        receive: *const fn (*anyopaque) ?Incoming,
        close: *const fn (*anyopaque) void,
    };

    const Packet = struct { from: Handle, len: usize, bytes: [wire.max_datagram]u8 };

    /// Start an endpoint. Allocate the queue with its owner, off the stack.
    pub fn init(self: *Provider, ctx: *anyopaque, callbacks: *const Callbacks) error{Exhausted}!void {
        self.* = .{ .ctx = ctx, .callbacks = callbacks, .own = try fresh() };
    }

    /// Assign a fresh handle to an accepted or outgoing connection.
    pub fn accept(self: *Provider) error{ Closed, Full, Exhausted }!Handle {
        if (self.closed) return error.Closed;
        if (self.count == self.peers.len) return error.Full;
        const handle = try fresh();
        self.peers[self.count] = handle;
        self.count += 1;
        return handle;
    }

    /// Stop sending immediately. Already received packets keep the old
    /// identity, including a goodbye waiting for the next read.
    pub fn retire(self: *Provider, handle: Handle) void {
        const index = std.mem.indexOfScalar(Handle, self.peers[0..self.count], handle) orelse return;
        self.count -= 1;
        self.peers[index] = self.peers[self.count];
        if (self.draining_count < self.draining.len) {
            self.draining[self.draining_count] = handle;
            self.draining_count += 1;
        }
    }

    fn active(self: *const Provider, handle: Handle) bool {
        return std.mem.indexOfScalar(Handle, self.peers[0..self.count], handle) != null;
    }

    /// Pass to Live.host or Live.join, or as one part of a Mux.
    pub fn transport(self: *Provider) wire.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = wire.Transport.VTable{
        .poll = poll,
        .send = send,
        .receive = receive,
        .address = address,
        .close = end,
    };

    fn poll(ctx: *anyopaque) void {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        if (self.closed) return;
        if (!self.callbacks.poll(self.ctx, self)) {
            log.warn("The network provider stopped responding. Its connections are closed.", .{});
            return self.close();
        }
        defer self.draining_count = 0;
        for (0..capacity) |_| {
            if (self.closed or self.waiting == capacity) break;
            const message = self.callbacks.receive(self.ctx) orelse break;
            if (self.closed) break;
            if (message.bytes.len > wire.max_datagram) continue;
            if (!self.active(message.from) and
                std.mem.indexOfScalar(Handle, self.draining[0..self.draining_count], message.from) == null) continue;
            const packet = &self.queue[(self.head + self.waiting) % capacity];
            packet.from = message.from;
            packet.len = message.bytes.len;
            @memcpy(packet.bytes[0..packet.len], message.bytes);
            self.waiting += 1;
        }
    }

    fn send(ctx: *anyopaque, to: wire.Address, bytes: []const u8) wire.SendError!void {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        if (to != .provider or !self.active(to.provider)) return error.NoSuchPeer;
        return self.callbacks.send(self.ctx, to.provider, bytes);
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?wire.Datagram {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        if (self.waiting > 0) {
            const packet = &self.queue[self.head];
            self.head = (self.head + 1) % capacity;
            self.waiting -= 1;
            @memcpy(buffer[0..packet.len], packet.bytes[0..packet.len]);
            return .{ .from = .{ .provider = packet.from }, .bytes = buffer[0..packet.len] };
        }
        return null;
    }

    fn address(ctx: *anyopaque) wire.Address {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        return .{ .provider = self.own };
    }

    fn end(ctx: *anyopaque) void {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        self.close();
    }

    /// Safe to repeat, including after a failed poll or failed Live creation.
    pub fn close(self: *Provider) void {
        if (self.closed) return;
        self.closed = true;
        self.waiting = 0;
        self.count = 0;
        self.draining_count = 0;
        self.callbacks.close(self.ctx);
    }
};
