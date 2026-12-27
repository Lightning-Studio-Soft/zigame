//! **UDP, natively** (docs/NETWORKING.md → "Transport"): one bound socket over
//! `std.Io.net`, sending to any peer address and receiving from all of them.
//!
//! The receive side is a thread of its own blocking on the socket and putting
//! every datagram into a fixed ring the owner thread drains once per frame —
//! `receive` never blocks, like every other transport, and a frame that was
//! late finds everything that arrived meanwhile. The thread has an
//! `std.Io.Threaded` of its own, exactly as the asset loader does; closing
//! wakes it with a zero-length datagram to the socket's own address, so no
//! platform's "close a socket another thread is reading" rule is relied on.
//!
//! A single-threaded build (the browser) has no UDP: `bind` answers
//! `error.Unavailable`, and the browser's transport is Phase 28's.
const std = @import("std");
const builtin = @import("builtin");
const transport_mod = @import("transport.zig");
const listen_address = @import("../util/listen_address.zig");

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Address = transport_mod.Address;
const Datagram = transport_mod.Datagram;
const Transport = transport_mod.Transport;
const IpAddress = std.Io.net.IpAddress;
const Socket = std.Io.net.Socket;

/// Whether this build can open a socket at all.
pub const available = !builtin.single_threaded;

/// Datagrams the ring holds before the oldest is dropped (a frame is never
/// more than a few dozen behind; past that the peer resends anyway).
pub const ring_len: usize = 256;

const Slot = struct {
    from: IpAddress,
    len: u16,
    bytes: [transport_mod.max_datagram]u8,
};

pub const Udp = struct {
    allocator: Allocator,
    /// The owner thread's blocking Io (send, destroy, mutex).
    threaded: std.Io.Threaded,
    io: std.Io,
    /// The reader thread's own blocking Io (single-caller rule).
    reader_threaded: std.Io.Threaded,
    reader_io: std.Io,
    socket: Socket,
    /// The address the socket really has (the port resolved when 0 was asked).
    local: IpAddress,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    /// The received ring: `head` is the oldest, `len` how many are waiting.
    ring: []Slot,
    head: usize = 0,
    len: usize = 0,
    /// Datagrams dropped because the ring was full.
    dropped: u64 = 0,
    received: u64 = 0,
    sent: u64 = 0,
    closing: bool = false,

    pub const BindError = error{ Unavailable, OutOfMemory, BindFailed, SpawnFailed };

    /// Bind `at` (port 0 for any free one) and start receiving. A test build
    /// binds the loopback only (`listen_address.zig`).
    /// Heap-allocated: the thread holds the address.
    pub fn bind(allocator: Allocator, at: IpAddress) BindError!*Udp {
        if (comptime !available) return error.Unavailable;
        if (listen_address.refusesInTest(at)) return error.BindFailed;
        const self = try allocator.create(Udp);
        errdefer allocator.destroy(self);
        const ring = try allocator.alloc(Slot, ring_len);
        errdefer allocator.free(ring);
        self.* = .{
            .allocator = allocator,
            .threaded = .init_single_threaded,
            .io = undefined,
            .reader_threaded = .init_single_threaded,
            .reader_io = undefined,
            .socket = undefined,
            .local = at,
            .ring = ring,
        };
        self.threaded.allocator = std.heap.page_allocator;
        self.io = self.threaded.io();
        self.reader_threaded.allocator = std.heap.page_allocator;
        self.reader_io = self.reader_threaded.io();
        errdefer self.threaded.deinit();
        errdefer self.reader_threaded.deinit();
        self.socket = at.bind(self.io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
            log.warn("udp: could not bind {f} ({s})", .{ at, @errorName(err) });
            return error.BindFailed;
        };
        errdefer self.socket.close(self.io);
        self.local = self.socket.address;
        // A socket bound to "any" answers its port but not an address a peer
        // could send to; the loopback is what "this machine" means to one.
        self.local = resolvedLocal(self.local);
        self.thread = std.Thread.spawn(.{}, readerMain, .{self}) catch return error.SpawnFailed;
        return self;
    }

    /// Stop receiving, close the socket and free everything.
    pub fn destroy(self: *Udp) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.mutex.unlock(self.io);
        // Wake the reader with an empty datagram to ourselves; it sees
        // `closing` and returns. Never close the socket under a reader on
        // Windows (STATUS_CANCELLED panics in std) or close the handle twice.
        self.socket.send(self.io, &self.local, "") catch {
            const wake_addr: IpAddress = switch (self.local) {
                .ip4 => .{ .ip4 = .loopback(0) },
                .ip6 => .{ .ip6 = .loopback(0) },
            };
            if (wake_addr.bind(self.io, .{ .mode = .dgram, .protocol = .udp })) |waker| {
                defer waker.close(self.io);
                waker.send(self.io, &self.local, "") catch {};
            } else |_| {}
        };
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.socket.close(self.io);
        self.reader_threaded.deinit();
        self.threaded.deinit();
        self.allocator.free(self.ring);
        self.allocator.destroy(self);
    }

    pub fn transport(self: *Udp) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The address a peer on this machine sends to.
    pub fn localAddress(self: *const Udp) IpAddress {
        return self.local;
    }

    const vtable = Transport.VTable{
        .send = send,
        .receive = receive,
        .address = address,
    };

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) transport_mod.SendError!void {
        const self: *Udp = @ptrCast(@alignCast(ctx));
        if (to != .ip) return error.NoSuchPeer;
        self.socket.send(self.io, &to.ip, bytes) catch |err| {
            log.warn("udp: send to {f} failed ({s})", .{ to.ip, @errorName(err) });
            return error.SendFailed;
        };
        self.sent += 1;
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?Datagram {
        const self: *Udp = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.len == 0) return null;
        const slot = &self.ring[self.head];
        self.head = (self.head + 1) % self.ring.len;
        self.len -= 1;
        const len = @min(@as(usize, slot.len), buffer.len);
        @memcpy(buffer[0..len], slot.bytes[0..len]);
        return .{ .from = .{ .ip = slot.from }, .bytes = buffer[0..len] };
    }

    fn address(ctx: *anyopaque) Address {
        const self: *Udp = @ptrCast(@alignCast(ctx));
        return .{ .ip = self.local };
    }

    fn readerMain(self: *Udp) void {
        var buffer: [transport_mod.max_datagram + 1]u8 = undefined;
        while (true) {
            const message = self.socket.receive(self.reader_io, &buffer) catch |err| {
                self.mutex.lockUncancelable(self.reader_io);
                const closing = self.closing;
                self.mutex.unlock(self.reader_io);
                if (closing) return;
                switch (err) {
                    // An oversized datagram on Windows (STATUS_BUFFER_OVERFLOW) or an
                    // ICMP port-unreachable from a peer that left is one dropped packet,
                    // never the end of the listener.
                    error.SystemResources => continue,
                    else => {
                        const name = @errorName(err);
                        if (std.mem.eql(u8, name, "MessageOversize") or
                            std.mem.eql(u8, name, "PortUnreachable") or
                            std.mem.eql(u8, name, "ConnectionResetByPeer") or
                            std.mem.eql(u8, name, "NetworkUnreachable"))
                        {
                            continue;
                        }
                        log.warn("udp: receive failed ({s}); the reader stops", .{name});
                        return;
                    },
                }
            };
            self.mutex.lockUncancelable(self.reader_io);
            defer self.mutex.unlock(self.reader_io);
            if (self.closing) return;
            // The wake-up datagram is ours and empty; an oversized or truncated
            // datagram is dropped whole rather than delivered cut short.
            if (message.data.len == 0 or message.data.len > transport_mod.max_datagram or message.flags.trunc) continue;
            if (self.len == self.ring.len) {
                // Full: the oldest goes, the newest is what the game wants.
                self.head = (self.head + 1) % self.ring.len;
                self.len -= 1;
                self.dropped += 1;
            }
            const slot = &self.ring[(self.head + self.len) % self.ring.len];
            slot.from = message.from;
            slot.len = @intCast(message.data.len);
            @memcpy(slot.bytes[0..message.data.len], message.data);
            self.len += 1;
            self.received += 1;
        }
    }
};

/// The address a peer sends to for a socket bound to the unspecified address:
/// the loopback on the same port (what "this machine" means to a test and to
/// `zigame net join 127.0.0.1:<port>`).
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
