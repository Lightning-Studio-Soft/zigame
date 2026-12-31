//! The channels: unreliable messages arrive as sent; reliable ones arrive in
//! order through loss, duplication and reordering; every packet is checked
//! before anything in it is believed; the RTT estimate follows the wire.
const std = @import("std");
const channel_mod = @import("channel.zig");
const transport_mod = @import("transport.zig");
const sim_network = @import("sim_network.zig");

const Channel = channel_mod.Channel;
const SimNetwork = sim_network.SimNetwork;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

const game_id: u64 = 0x5EED_CAFE_F00D_0001;

/// Two peers over one simulated network, each with a channel to the other.
const Pair = struct {
    network: *SimNetwork,
    alice: Channel,
    bob: Channel,
    now_ms: u64 = 0,

    fn init(conditions: sim_network.Conditions, seed: u64) !Pair {
        const network = try SimNetwork.create(allocator, 2, conditions, seed);
        return .{
            .network = network,
            .alice = Channel.init(allocator, network.transport(0), .{ .hub = 1 }, game_id),
            .bob = Channel.init(allocator, network.transport(1), .{ .hub = 0 }, game_id),
        };
    }

    fn deinit(self: *Pair) void {
        self.alice.deinit();
        self.bob.deinit();
        self.network.destroy();
    }

    /// One millisecond: flush both, move the clock, take what arrived.
    fn tick(self: *Pair) !void {
        _ = try self.alice.flush(self.now_ms);
        _ = try self.bob.flush(self.now_ms);
        self.network.advance(1);
        self.now_ms += 1;
        var buffer: [transport_mod.max_datagram]u8 = undefined;
        while (self.network.transport(0).receive(&buffer)) |datagram| try self.alice.accept(self.now_ms, datagram.bytes);
        while (self.network.transport(1).receive(&buffer)) |datagram| try self.bob.accept(self.now_ms, datagram.bytes);
    }

    fn run(self: *Pair, milliseconds: u32) !void {
        var left = milliseconds;
        while (left > 0) : (left -= 1) try self.tick();
    }
};

test "provider: blocked sends discard transient input without losing a reliable message" {
    var pair = try Pair.init(.{}, 5);
    defer pair.deinit();
    pair.alice.remote = .{ .hub = 2 };
    try pair.alice.sendReliable(1, "once");
    for (0..400) |ms| {
        try pair.alice.sendUnreliable(2, "old");
        try expectError(error.NoSuchPeer, pair.alice.flush(ms));
        try expectEqual(0, pair.alice.unreliable_pending.items.len);
    }
    pair.alice.remote = .{ .hub = 1 };
    pair.now_ms = 2000;
    try pair.alice.sendUnreliable(2, "fresh");
    try pair.tick();
    try std.testing.expectEqualStrings("fresh", pair.bob.next().?.bytes);
    try std.testing.expectEqualStrings("once", pair.bob.next().?.bytes);
    try expect(pair.bob.next() == null);
}

test "unreliable messages arrive in the order sent, on the channel named" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    try pair.alice.sendUnreliable(7, "first");
    try pair.alice.sendUnreliable(9, "second");
    try expect(pair.bob.next() == null);
    try pair.tick();
    const first = pair.bob.next() orelse return error.NothingArrived;
    try expectEqual(@as(u8, 7), first.channel);
    try expect(!first.reliable);
    try std.testing.expectEqualStrings("first", first.bytes);
    const second = pair.bob.next() orelse return error.NothingArrived;
    try expectEqual(@as(u8, 9), second.channel);
    try std.testing.expectEqualStrings("second", second.bytes);
    try expect(pair.bob.next() == null);
    // Both rode in one packet; nothing in it is ever resent, so it owes no
    // ack and nothing comes back while Bob has nothing to say…
    try expectEqual(@as(u64, 1), pair.alice.stats.packets_sent);
    try pair.tick();
    try expectEqual(@as(u64, 0), pair.bob.stats.packets_sent);
    // …and the next packet Bob sends acknowledges it anyway.
    try pair.bob.sendUnreliable(3, "reply");
    try pair.tick();
    try expectEqual(@as(u64, 1), pair.alice.stats.acked_packets);
    try expectEqual(@as(u64, 0), pair.alice.stats.refused);
}

test "only a reliable message is owed a bare ack: a stream of unreliable packets gets none back" {
    var pair = try Pair.init(.{}, 2);
    defer pair.deinit();
    // Thirty packets of unreliable messages, one a millisecond: Bob, who has
    // nothing to say, sends nothing back.
    var index: u32 = 0;
    while (index < 30) : (index += 1) {
        try pair.alice.sendUnreliable(16, "frames");
        try pair.tick();
    }
    try pair.tick();
    try expectEqual(@as(u64, 30), pair.bob.stats.packets_received);
    try expectEqual(@as(u64, 0), pair.bob.stats.packets_sent);
    try expectEqual(@as(u64, 0), pair.bob.stats.ack_only_packets);
    // A reliable one is resent until acknowledged, so its ack goes back at
    // once, alone, and Alice stops sending it.
    try pair.alice.sendReliable(17, "digest");
    try pair.run(3);
    try expectEqual(@as(u64, 1), pair.bob.stats.ack_only_packets);
    try expectEqual(@as(usize, 0), pair.alice.unackedCount());
    try expectEqual(@as(u64, 0), pair.alice.stats.resends);
}

test "a message too large for one packet is refused, and many small ones fill several" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    const big: [channel_mod.max_message_len + 1]u8 = @splat(1);
    try expectError(error.MessageTooLarge, pair.alice.sendUnreliable(1, &big));
    try expectError(error.MessageTooLarge, pair.alice.sendReliable(1, &big));
    const fits: [channel_mod.max_message_len]u8 = @splat(2);
    try pair.alice.sendUnreliable(1, &fits);
    try pair.alice.sendUnreliable(1, &fits);
    try pair.alice.sendUnreliable(1, &fits);
    try expectEqual(@as(u32, 3), try pair.alice.flush(0));
}

test "reliable messages arrive complete and in order through heavy loss" {
    var pair = try Pair.init(.{ .latency_ms = 30, .jitter_ms = 10, .loss_percent = 40, .duplicate_percent = 10, .reorder_percent = 10 }, 11);
    defer pair.deinit();
    var sent: u32 = 0;
    var received: u32 = 0;
    var elapsed: u32 = 0;
    while (received < 300 and elapsed < 60_000) : (elapsed += 1) {
        // A steady trickle, never more than the window allows.
        if (sent < 300 and elapsed % 5 == 0) {
            var payload: [4]u8 = undefined;
            std.mem.writeInt(u32, &payload, sent, .little);
            pair.alice.sendReliable(3, &payload) catch |err| switch (err) {
                error.WindowFull => {},
                else => return err,
            };
            if (pair.alice.unackedCount() > 0 and pair.alice.unacked.items[pair.alice.unacked.items.len - 1].id == sent) sent += 1;
        }
        try pair.tick();
        while (pair.bob.next()) |message| {
            try expect(message.reliable);
            try expectEqual(@as(u8, 3), message.channel);
            try expectEqual(received, std.mem.readInt(u32, message.bytes[0..4], .little));
            received += 1;
        }
    }
    if (received != 300) {
        std.debug.print("stalled: received {d} sent {d} unacked {d} expected {d} buffered {d} rtt {d:.1} resends {d} acked {d} alice_sent {d} bob_recv {d} dup {d} dropped {d} refused {d}/{d}\n", .{
            received,                      sent,                            pair.alice.unackedCount(),        pair.bob.reliable_expected,
            pair.bob.buffered.items.len,   pair.alice.rtt_ms,               pair.alice.stats.resends,         pair.alice.stats.acked_packets,
            pair.alice.stats.packets_sent, pair.bob.stats.packets_received, pair.bob.stats.duplicate_packets, pair.bob.stats.dropped_messages,
            pair.alice.stats.refused,      pair.bob.stats.refused,
        });
        if (pair.alice.unackedCount() > 0) std.debug.print("first unacked id {d} sends {d} last_sent {?d} now {d}\n", .{ pair.alice.unacked.items[0].id, pair.alice.unacked.items[0].sends, pair.alice.unacked.items[0].last_sent_ms, pair.now_ms });
    }
    try expectEqual(@as(u32, 300), received);
    try expect(pair.alice.stats.resends > 0);
    try expectEqual(@as(u64, 0), pair.alice.stats.refused);
    try expectEqual(@as(u64, 0), pair.bob.stats.refused);
    // Everything acknowledged in the end.
    try pair.run(2000);
    try expectEqual(@as(usize, 0), pair.alice.unackedCount());
}

test "a duplicated packet is dropped whole, and a reordered reliable message waits its turn" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    // Hand-deliver: capture alice's packets and feed them to bob out of order.
    try pair.alice.sendReliable(1, "one");
    _ = try pair.alice.flush(0);
    try pair.alice.sendReliable(1, "two");
    _ = try pair.alice.flush(0);
    var first: [transport_mod.max_datagram]u8 = undefined;
    var second: [transport_mod.max_datagram]u8 = undefined;
    const packet_one = pair.network.transport(1).receive(&first) orelse return error.NothingArrived;
    const packet_two = pair.network.transport(1).receive(&second) orelse return error.NothingArrived;
    try pair.bob.accept(1, packet_two.bytes);
    // "two" is ahead of the one expected: held, not delivered.
    try expect(pair.bob.next() == null);
    try pair.bob.accept(1, packet_two.bytes);
    try expectEqual(@as(u64, 1), pair.bob.stats.duplicate_packets);
    try pair.bob.accept(2, packet_one.bytes);
    try std.testing.expectEqualStrings("one", (pair.bob.next() orelse return error.NothingArrived).bytes);
    try std.testing.expectEqualStrings("two", (pair.bob.next() orelse return error.NothingArrived).bytes);
    try expect(pair.bob.next() == null);
    // The same message again in a fresh packet is old news.
    try pair.alice.sendReliable(1, "three");
    _ = try pair.alice.flush(3);
    var third: [transport_mod.max_datagram]u8 = undefined;
    const packet_three = pair.network.transport(1).receive(&third) orelse return error.NothingArrived;
    try pair.bob.accept(3, packet_three.bytes);
    try std.testing.expectEqualStrings("three", (pair.bob.next() orelse return error.NothingArrived).bytes);
    try expectEqual(@as(u64, 0), pair.bob.stats.refused);
}

test "a packet is checked whole before anything in it is believed" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    try pair.alice.sendUnreliable(1, "good");
    try pair.alice.sendReliable(2, "also good");
    _ = try pair.alice.flush(0);
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    const packet = pair.network.transport(1).receive(&buffer) orelse return error.NothingArrived;
    const bytes = packet.bytes;

    // Cut inside the second message: nothing from it is delivered.
    try expectError(error.Malformed, pair.bob.accept(0, bytes[0 .. bytes.len - 3]));
    try expect(pair.bob.next() == null);
    // A length past the end of the datagram.
    var lying = try allocator.dupe(u8, bytes);
    defer allocator.free(lying);
    std.mem.writeInt(u16, lying[channel_mod.header_len + 2 ..][0..2], 5000, .little);
    try expectError(error.Malformed, pair.bob.accept(0, lying));
    // Too short to be a header, the wrong magic, another version, another game.
    try expectError(error.Malformed, pair.bob.accept(0, bytes[0..10]));
    var other = try allocator.dupe(u8, bytes);
    defer allocator.free(other);
    other[0] = 'X';
    try expectError(error.Malformed, pair.bob.accept(0, other));
    @memcpy(other, bytes);
    std.mem.writeInt(u16, other[4..6], channel_mod.protocol_version + 1, .little);
    try expectError(error.WrongVersion, pair.bob.accept(0, other));
    @memcpy(other, bytes);
    std.mem.writeInt(u64, other[8..16], game_id + 1, .little);
    try expectError(error.WrongGame, pair.bob.accept(0, other));
    // An unknown message kind.
    @memcpy(other, bytes);
    other[channel_mod.header_len] = 9;
    try expectError(error.Malformed, pair.bob.accept(0, other));
    try expectEqual(@as(u64, 7), pair.bob.stats.refused);
    try expect(pair.bob.next() == null);
    try expectEqual(@as(u64, 0), pair.bob.stats.packets_received);

    // The real packet is still good.
    try pair.bob.accept(0, bytes);
    try std.testing.expectEqualStrings("good", (pair.bob.next() orelse return error.NothingArrived).bytes);
    try std.testing.expectEqualStrings("also good", (pair.bob.next() orelse return error.NothingArrived).bytes);
}

test "a peer on protocol 2 — rollback's twelve frames a message — is refused as another version" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    try pair.alice.sendUnreliable(16, "frames");
    _ = try pair.alice.flush(0);
    pair.network.advance(1);
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    const packet = pair.network.transport(1).receive(&buffer) orelse return error.NothingArrived;
    var old = try allocator.dupe(u8, packet.bytes);
    defer allocator.free(old);
    // Protocol 2 sent rollback's input as the last twelve 20-byte frames of
    // one slot, a message protocol 3 would misread: nothing of it is believed.
    std.mem.writeInt(u16, old[4..6], 2, .little);
    try expectError(error.WrongVersion, pair.bob.accept(0, old));
    try expect(pair.bob.next() == null);
    try pair.bob.accept(0, packet.bytes);
    try std.testing.expectEqualStrings("frames", (pair.bob.next() orelse return error.NothingArrived).bytes);
}

test "the RTT estimate follows the wire" {
    var pair = try Pair.init(.{ .latency_ms = 100 }, 1);
    defer pair.deinit();
    var elapsed: u32 = 0;
    while (elapsed < 3000) : (elapsed += 1) {
        if (elapsed % 50 == 0) try pair.alice.sendReliable(1, "ping");
        try pair.tick();
        while (pair.bob.next()) |_| {}
    }
    try expect(pair.alice.rtt_samples > 10);
    // Two one-way trips plus the millisecond a tick takes to answer.
    try expect(pair.alice.rtt_ms > 190 and pair.alice.rtt_ms < 215);
    try expect(pair.alice.resendAfterMs() > 300);
}

test "the window holds sixty-four reliable messages and then refuses" {
    var pair = try Pair.init(.{ .loss_percent = 100 }, 1);
    defer pair.deinit();
    var count: usize = 0;
    while (count < channel_mod.window) : (count += 1) try pair.alice.sendReliable(1, "x");
    try expectError(error.WindowFull, pair.alice.sendReliable(1, "one too many"));
    try expectEqual(channel_mod.window, pair.alice.unackedCount());
    // Nothing ever arrives: they are resent, never forgotten.
    try pair.run(1500);
    try expect(pair.alice.stats.resends >= channel_mod.window);
    try expectEqual(channel_mod.window, pair.alice.unackedCount());
}

test "the room left in the window is counted from the oldest message still waiting, so one lost packet takes the room of all after it" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    try expectEqual(channel_mod.window, pair.alice.reliableRoom());
    // The first is lost on the way.
    try pair.alice.sendReliable(1, "first");
    _ = try pair.alice.flush(pair.now_ms);
    pair.network.advance(1);
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    try expect(pair.network.transport(1).receive(&buffer) != null);
    // Ten after it arrive and are acknowledged, before it is sent again.
    for (0..10) |_| try pair.alice.sendReliable(1, "later");
    try pair.run(3);
    try expectEqual(@as(usize, 1), pair.alice.unackedCount());
    try expectEqual(channel_mod.window - 11, pair.alice.reliableRoom());
    while (pair.alice.reliableRoom() > 0) try pair.alice.sendReliable(1, "more");
    try expect(pair.alice.unackedCount() < channel_mod.window);
    try expectError(error.WindowFull, pair.alice.sendReliable(1, "one too many"));
    // It is sent again, and all the room is back.
    try pair.run(500);
    try expectEqual(channel_mod.window, pair.alice.reliableRoom());
    var delivered: usize = 0;
    while (pair.bob.next()) |_| delivered += 1;
    try expectEqual(channel_mod.window, delivered);
}

test "sequence numbers wrap and the peer id rides in every header" {
    var pair = try Pair.init(.{}, 1);
    defer pair.deinit();
    pair.alice.local_seq = std.math.maxInt(u16) - 2;
    pair.alice.local_peer = 5;
    var index: u32 = 0;
    while (index < 8) : (index += 1) {
        try pair.alice.sendReliable(1, "w");
        try pair.tick();
    }
    try pair.run(5);
    var delivered: u32 = 0;
    while (pair.bob.next()) |_| delivered += 1;
    try expectEqual(@as(u32, 8), delivered);
    try expectEqual(@as(usize, 0), pair.alice.unackedCount());
    try expectEqual(@as(u8, 5), pair.bob.remote_peer);
    try expect(channel_mod.sequenceGreater(0, std.math.maxInt(u16)));
    try expect(!channel_mod.sequenceGreater(std.math.maxInt(u16), 0));
    try expect(channel_mod.sequenceGreater(100, 99));
}
