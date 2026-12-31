//! The transports: a loopback delivers at once and in order; the simulated
//! network delays, drops, duplicates, reorders and throttles exactly as its
//! seed says; UDP and WebSocket cross a real socket on this machine; a mux
//! sends through the part of the address's kind.
const std = @import("std");
const transport = @import("transport.zig");
const sim_network = @import("sim_network.zig");
const udp = @import("udp.zig");
const ws = @import("ws.zig");
const Patience = @import("../harness/patience.zig").Patience;

const SimNetwork = sim_network.SimNetwork;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

test "a loopback delivers at once, in order, to the endpoint named" {
    const network = try SimNetwork.create(allocator, 3, .{}, 1);
    defer network.destroy();
    const first = network.transport(0);
    const second = network.transport(1);
    const third = network.transport(2);
    try expect(first.address().eql(.{ .hub = 0 }));

    try first.send(.{ .hub = 1 }, "one");
    try first.send(.{ .hub = 1 }, "two");
    try first.send(.{ .hub = 2 }, "three");
    var buffer: [transport.max_datagram]u8 = undefined;
    const got_one = second.receive(&buffer) orelse return error.NothingArrived;
    try std.testing.expectEqualStrings("one", got_one.bytes);
    try expect(got_one.from.eql(.{ .hub = 0 }));
    const got_two = second.receive(&buffer) orelse return error.NothingArrived;
    try std.testing.expectEqualStrings("two", got_two.bytes);
    try expect(second.receive(&buffer) == null);
    const got_three = third.receive(&buffer) orelse return error.NothingArrived;
    try std.testing.expectEqualStrings("three", got_three.bytes);
    // Nothing for the sender, and nowhere past the last endpoint.
    try expect(first.receive(&buffer) == null);
    try expectError(error.NoSuchPeer, first.send(.{ .hub = 3 }, "lost"));
    try expectError(error.NoSuchPeer, first.send(.{ .ip = .{ .ip4 = .loopback(1) } }, "lost"));
    try expectEqual(@as(u64, 3), network.stats.delivered);
}

test "a datagram past the largest is refused before any wire sees it" {
    const network = try SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    const big: [transport.max_datagram + 1]u8 = @splat(0);
    try expectError(error.MessageTooLarge, network.transport(0).send(.{ .hub = 1 }, &big));
    try expectEqual(@as(u64, 0), network.stats.sent);
    const fits: [transport.max_datagram]u8 = @splat(0);
    try network.transport(0).send(.{ .hub = 1 }, &fits);
    try expectEqual(@as(u64, 1), network.stats.sent);
}

test "latency holds a datagram until the clock reaches it" {
    const network = try SimNetwork.create(allocator, 2, .{ .latency_ms = 150 }, 1);
    defer network.destroy();
    var buffer: [transport.max_datagram]u8 = undefined;
    try network.transport(0).send(.{ .hub = 1 }, "late");
    try expect(network.transport(1).receive(&buffer) == null);
    network.advance(149);
    try expect(network.transport(1).receive(&buffer) == null);
    network.advance(1);
    const got = network.transport(1).receive(&buffer) orelse return error.NothingArrived;
    try std.testing.expectEqualStrings("late", got.bytes);
    try expectEqual(@as(usize, 0), network.pending());
}

/// Send `count` numbered datagrams from 0 to 1, then advance the clock a
/// millisecond at a time and record the order and time of every delivery.
const Delivery = struct { index: u32, at_ms: u32 };

fn runNumbered(conditions: sim_network.Conditions, seed: u64, count: u32, out: *std.ArrayList(Delivery)) !Stats {
    const network = try SimNetwork.create(allocator, 2, conditions, seed);
    defer network.destroy();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        try network.transport(0).send(.{ .hub = 1 }, std.mem.asBytes(&index));
    }
    var buffer: [transport.max_datagram]u8 = undefined;
    var at_ms: u32 = 0;
    while (at_ms < 2000) : (at_ms += 1) {
        while (network.transport(1).receive(&buffer)) |datagram| {
            try out.append(allocator, .{ .index = std.mem.bytesToValue(u32, datagram.bytes[0..4]), .at_ms = at_ms });
        }
        network.advance(1);
    }
    return .{ .stats = network.stats };
}

const Stats = struct { stats: sim_network.Stats };

fn sameDeliveries(left: []const Delivery, right: []const Delivery) bool {
    if (left.len != right.len) return false;
    for (left, right) |one, other| {
        if (!std.meta.eql(one, other)) return false;
    }
    return true;
}

test "jitter spreads deliveries within its bound, and the same seed is the same network" {
    var first: std.ArrayList(Delivery) = .empty;
    defer first.deinit(allocator);
    var again: std.ArrayList(Delivery) = .empty;
    defer again.deinit(allocator);
    var other: std.ArrayList(Delivery) = .empty;
    defer other.deinit(allocator);
    const conditions = sim_network.Conditions{ .latency_ms = 100, .jitter_ms = 20 };
    _ = try runNumbered(conditions, 7, 200, &first);
    _ = try runNumbered(conditions, 7, 200, &again);
    _ = try runNumbered(conditions, 8, 200, &other);
    try expectEqual(@as(usize, 200), first.items.len);
    try std.testing.expectEqualSlices(Delivery, first.items, again.items);
    try expect(!sameDeliveries(first.items, other.items));
    var reordered: usize = 0;
    var previous: ?u32 = null;
    for (first.items) |delivery| {
        try expect(delivery.at_ms >= 80 and delivery.at_ms <= 120);
        if (previous) |last| {
            if (delivery.index < last) reordered += 1;
        }
        previous = delivery.index;
    }
    // Jitter alone reorders a burst sent in one instant.
    try expect(reordered > 0);
}

test "loss drops about the share asked, and nothing else" {
    var out: std.ArrayList(Delivery) = .empty;
    defer out.deinit(allocator);
    const result = try runNumbered(.{ .latency_ms = 10, .loss_percent = 5 }, 3, 4000, &out);
    const dropped = result.stats.dropped;
    try expect(dropped > 120 and dropped < 280);
    try expectEqual(@as(usize, 4000 - dropped), out.items.len);
    try expectEqual(@as(u64, 0), result.stats.duplicated);
}

test "duplicates arrive twice and a reordered datagram lands behind the next ones" {
    var out: std.ArrayList(Delivery) = .empty;
    defer out.deinit(allocator);
    const result = try runNumbered(.{ .latency_ms = 10, .duplicate_percent = 100 }, 3, 50, &out);
    try expectEqual(@as(u64, 50), result.stats.duplicated);
    try expectEqual(@as(usize, 100), out.items.len);

    var held: std.ArrayList(Delivery) = .empty;
    defer held.deinit(allocator);
    const network = try SimNetwork.create(allocator, 2, .{ .latency_ms = 10, .reorder_percent = 100 }, 3);
    defer network.destroy();
    try network.transport(0).send(.{ .hub = 1 }, "held");
    var plain = try SimNetwork.create(allocator, 2, .{ .latency_ms = 10 }, 3);
    defer plain.destroy();
    try plain.transport(0).send(.{ .hub = 1 }, "plain");
    var buffer: [transport.max_datagram]u8 = undefined;
    network.advance(10);
    plain.advance(10);
    try expect(plain.transport(1).receive(&buffer) != null);
    try expect(network.transport(1).receive(&buffer) == null);
    network.advance(10);
    try expect(network.transport(1).receive(&buffer) != null);
    try expectEqual(@as(u64, 1), network.stats.reordered);
}

test "the bandwidth cap spaces datagrams out on the sender's link" {
    // 1000 bytes per second: a 100-byte datagram takes 100 ms of the link.
    const network = try SimNetwork.create(allocator, 2, .{ .bandwidth_bytes_per_second = 1000 }, 1);
    defer network.destroy();
    const payload: [100]u8 = @splat(1);
    try network.transport(0).send(.{ .hub = 1 }, &payload);
    try network.transport(0).send(.{ .hub = 1 }, &payload);
    try network.transport(0).send(.{ .hub = 1 }, &payload);
    var buffer: [transport.max_datagram]u8 = undefined;
    try expect(network.transport(1).receive(&buffer) == null);
    network.advance(100);
    try expect(network.transport(1).receive(&buffer) != null);
    try expect(network.transport(1).receive(&buffer) == null);
    network.advance(100);
    try expect(network.transport(1).receive(&buffer) != null);
    try expect(network.transport(1).receive(&buffer) == null);
    network.advance(100);
    try expect(network.transport(1).receive(&buffer) != null);
    // The other endpoint's link was idle all along.
    try network.transport(1).send(.{ .hub = 0 }, &payload);
    network.advance(100);
    try expect(network.transport(0).receive(&buffer) != null);
}

test "conditions no wire could have are refused" {
    try expectError(error.InvalidPercent, SimNetwork.create(allocator, 2, .{ .loss_percent = 101 }, 1));
    try expectError(error.InvalidPercent, SimNetwork.create(allocator, 2, .{ .duplicate_percent = -1 }, 1));
    try expectError(error.JitterPastLatency, SimNetwork.create(allocator, 2, .{ .latency_ms = 10, .jitter_ms = 20 }, 1));
    try expectError(error.NoEndpoints, SimNetwork.create(allocator, 0, .{}, 1));
}

/// Poll `endpoint` until a datagram arrives. No deadline: the socket's
/// threads take what a busy machine gives them (CI's hang stop names a wait
/// that never ends).
fn waitFor(endpoint: transport.Transport, buffer: []u8) transport.Datagram {
    var patience: Patience = .start(std.testing.io, "a datagram on the transport");
    while (true) {
        if (endpoint.receive(buffer)) |datagram| return datagram;
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
}

test "UDP: two sockets on this machine exchange datagrams both ways" {
    if (!udp.available) return error.SkipZigTest;
    const alice = udp.Udp.bind(allocator, .{ .ip4 = .loopback(0) }) catch |err| switch (err) {
        error.BindFailed => return error.SkipZigTest,
        else => return err,
    };
    defer alice.destroy();
    const bob = try udp.Udp.bind(allocator, .{ .ip4 = .loopback(0) });
    defer bob.destroy();
    try expect(alice.localAddress().getPort() != 0);
    try expect(alice.localAddress().getPort() != bob.localAddress().getPort());

    var buffer: [transport.max_datagram]u8 = undefined;
    try alice.transport().send(bob.transport().address(), "hello bob");
    const to_bob = waitFor(bob.transport(), &buffer);
    try std.testing.expectEqualStrings("hello bob", to_bob.bytes);
    try expect(to_bob.from.eql(alice.transport().address()));

    try bob.transport().send(to_bob.from, "hello alice");
    const to_alice = waitFor(alice.transport(), &buffer);
    try std.testing.expectEqualStrings("hello alice", to_alice.bytes);
    try expect(alice.transport().receive(&buffer) == null);
    try expectError(error.NoSuchPeer, alice.transport().send(.{ .hub = 0 }, "nowhere"));
    try expectEqual(@as(u64, 1), alice.received);
    try expectEqual(@as(u64, 1), bob.sent);
}

test "adversarial: an oversized UDP datagram is dropped without stopping the reader or delivering a truncated packet" {
    if (!udp.available) return error.SkipZigTest;
    const alice = udp.Udp.bind(allocator, .{ .ip4 = .loopback(0) }) catch |err| switch (err) {
        error.BindFailed => return error.SkipZigTest,
        else => return err,
    };
    defer alice.destroy();
    const bob = try udp.Udp.bind(allocator, .{ .ip4 = .loopback(0) });
    defer bob.destroy();

    const raw = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(std.testing.io, .{ .mode = .dgram, .protocol = .udp });
    defer raw.close(std.testing.io);
    const oversize: [transport.max_datagram + 100]u8 = @splat(0x5a);
    const target = bob.localAddress();
    try raw.send(std.testing.io, &target, &oversize);
    std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};

    try alice.transport().send(bob.transport().address(), "after oversize");
    var buffer: [transport.max_datagram]u8 = undefined;
    const got = waitFor(bob.transport(), &buffer);
    try std.testing.expectEqualStrings("after oversize", got.bytes);
    try expectEqual(@as(u64, 1), bob.received);
}

/// A transport for the mux test: its own address kind, a record of what it
/// was asked to send, and datagrams waiting to be received.
const Fake = struct {
    own: transport.Address,
    sent: u32 = 0,
    last_to: ?transport.Address = null,
    waiting: u32 = 0,

    fn transport_(self: *Fake) transport.Transport {
        return .{ .ctx = self, .vtable = &fake_vtable };
    }

    const fake_vtable = transport.Transport.VTable{ .send = fakeSend, .receive = fakeReceive, .address = fakeAddress };

    fn fakeSend(ctx: *anyopaque, to: transport.Address, bytes: []const u8) transport.SendError!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        _ = bytes;
        self.sent += 1;
        self.last_to = to;
    }

    fn fakeReceive(ctx: *anyopaque, buffer: []u8) ?transport.Datagram {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (self.waiting == 0) return null;
        self.waiting -= 1;
        buffer[0] = @truncate(self.waiting);
        return .{ .from = self.own, .bytes = buffer[0..1] };
    }

    fn fakeAddress(ctx: *anyopaque) transport.Address {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return self.own;
    }
};

test "a mux sends through the part of the address's kind and receives from every part in turn" {
    var udp_part: Fake = .{ .own = .{ .ip = .{ .ip4 = .loopback(4242) } }, .waiting = 3 };
    var ws_part: Fake = .{ .own = .{ .ws = .{ .ip4 = .loopback(4243) } }, .waiting = 3 };
    var mux = transport.Mux.init(&.{ udp_part.transport_(), ws_part.transport_() });
    const both = mux.transport();
    try expect(both.address().eql(udp_part.own));

    try both.send(.{ .ws = .{ .ip4 = .loopback(50000) } }, "to a browser");
    try expectEqual(@as(u32, 1), ws_part.sent);
    try expectEqual(@as(u32, 0), udp_part.sent);
    try both.send(.{ .ip = .{ .ip4 = .loopback(50001) } }, "to a desktop");
    try expectEqual(@as(u32, 1), udp_part.sent);
    try expectError(error.NoSuchPeer, both.send(.{ .hub = 1 }, "to nobody"));
    try expectError(error.MessageTooLarge, both.send(.{ .ws = .{ .ip4 = .loopback(50000) } }, &@as([transport.max_datagram + 1]u8, @splat(0))));

    // Six datagrams waiting, three a part: they alternate, none is skipped.
    var buffer: [transport.max_datagram]u8 = undefined;
    var kinds: [6]std.meta.Tag(transport.Address) = undefined;
    for (&kinds) |*kind| kind.* = std.meta.activeTag((both.receive(&buffer) orelse return error.NothingArrived).from);
    try expect(both.receive(&buffer) == null);
    for (kinds, 0..) |kind, index| {
        try expectEqual(if (index % 2 == 0) std.meta.Tag(transport.Address).ip else .ws, kind);
    }
}

test "provider: a mux routes three kinds of peer without treating a handle as a port" {
    var udp_part: Fake = .{ .own = .{ .ip = .{ .ip4 = .loopback(42) } }, .waiting = 1 };
    var ws_part: Fake = .{ .own = .{ .ws = .{ .ip4 = .loopback(42) } }, .waiting = 1 };
    var service: Fake = .{ .own = .{ .provider = @fromBackingInt(42) }, .waiting = 1 };
    var mux = transport.Mux.init(&.{ udp_part.transport_(), ws_part.transport_(), service.transport_() });
    const all = mux.transport();
    var buffer: [transport.max_datagram]u8 = undefined;
    for ([_]*Fake{ &udp_part, &ws_part, &service }) |part| {
        const packet = all.receive(&buffer) orelse return error.NothingArrived;
        try expect(packet.from.eql(part.own));
        try all.send(packet.from, "reply");
        try expectEqual(1, part.sent);
        try expect(part.last_to.?.eql(part.own));
    }
    try expect(all.receive(&buffer) == null);
}

test "a WebSocket address says its transport: ws:// before the endpoint" {
    var text: [64]u8 = undefined;
    const address: transport.Address = .{ .ws = .{ .ip4 = .loopback(4243) } };
    try std.testing.expectEqualStrings("ws://127.0.0.1:4243", try std.fmt.bufPrint(&text, "{f}", .{address}));
    try expect(!address.eql(.{ .ip = .{ .ip4 = .loopback(4243) } }));
    try expect(address.eql(.{ .ws = .{ .ip4 = .loopback(4243) } }));
}

test "WebSocket: a host and a joiner on this machine exchange datagrams both ways" {
    if (!ws.available) return error.SkipZigTest;
    const host = ws.Ws.listen(allocator, .{ .ip4 = .loopback(0) }) catch |err| switch (err) {
        error.BindFailed => return error.SkipZigTest,
        else => return err,
    };
    defer host.destroy();
    const host_address = host.transport().address();
    try expect(host_address == .ws and host_address.ws.getPort() != 0);
    const joiner = try ws.Ws.connect(allocator, host_address.ws, "127.0.0.1", "/");
    defer joiner.destroy();
    try expect(joiner.transport().address() == .ws);

    var buffer: [transport.max_datagram]u8 = undefined;
    // Sent before the connection is up: it waits, then goes.
    try joiner.transport().send(host_address, "hello host");
    const to_host = waitFor(host.transport(), &buffer);
    try std.testing.expectEqualStrings("hello host", to_host.bytes);
    try expect(to_host.from == .ws);

    const full: [transport.max_datagram]u8 = @splat(0xab);
    try host.transport().send(to_host.from, &full);
    try host.transport().send(to_host.from, "hello joiner");
    const first = waitFor(joiner.transport(), &buffer);
    try std.testing.expectEqualSlices(u8, &full, first.bytes);
    try expect(first.from.eql(host_address));
    const second = waitFor(joiner.transport(), &buffer);
    try std.testing.expectEqualStrings("hello joiner", second.bytes);
    try expect(joiner.transport().receive(&buffer) == null);
    try expectError(error.NoSuchPeer, host.transport().send(.{ .hub = 0 }, "nowhere"));
    try expectError(error.NoSuchPeer, host.transport().send(.{ .ip = to_host.from.ws }, "a UDP peer is not this transport's"));
    try expectError(error.MessageTooLarge, host.transport().send(to_host.from, &@as([transport.max_datagram + 1]u8, @splat(0))));
    try expectEqual(@as(u64, 1), host.received);
    try expectEqual(@as(u64, 2), joiner.received);
}
