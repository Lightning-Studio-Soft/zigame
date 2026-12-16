//! Sessions: a host hands joiners peer ids and slots and tells the others; a
//! full session refuses; pings measure the trip and place the peer's tick;
//! a silent peer times out; a client hears the host is gone; the sync model's
//! messages travel through the host's relay.
const std = @import("std");
const session_mod = @import("session.zig");
const sim_network = @import("sim_network.zig");

const NetSession = session_mod.NetSession;
const SimNetwork = sim_network.SimNetwork;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const game_id: u64 = 0x1234_5678_9ABC_DEF0;

/// A host and up to sixteen clients on one simulated network, pumped
/// together a millisecond at a time.
const Table = struct {
    network: *SimNetwork,
    sessions: [17]NetSession = undefined,
    count: u8,
    now_ms: u64 = 0,

    fn init(clients: u8, conditions: sim_network.Conditions, max_players: u8) !Table {
        const network = try SimNetwork.create(allocator, clients + 1, conditions, 5);
        errdefer network.destroy();
        var table = Table{ .network = network, .count = clients + 1 };
        table.sessions[0] = NetSession.host(allocator, network.transport(0), game_id, max_players);
        var index: u8 = 1;
        while (index <= clients) : (index += 1) {
            table.sessions[index] = try NetSession.join(allocator, network.transport(index), game_id, .{ .hub = 0 });
        }
        return table;
    }

    fn deinit(self: *Table) void {
        for (self.sessions[0..self.count]) |*session| session.deinit();
        self.network.destroy();
    }

    fn tick(self: *Table) !void {
        for (self.sessions[0..self.count]) |*session| try session.update(self.now_ms);
        self.network.advance(1);
        self.now_ms += 1;
    }

    fn run(self: *Table, milliseconds: u32) !void {
        var left = milliseconds;
        while (left > 0) : (left -= 1) try self.tick();
    }

    fn drainEvents(self: *Table, index: u8, out: *std.ArrayList(session_mod.Event)) !void {
        while (self.sessions[index].nextEvent()) |event| try out.append(allocator, event);
    }
};

test "two clients join a host: each gets its slot, everyone hears of everyone" {
    var table = try Table.init(2, .{ .latency_ms = 20 }, 4);
    defer table.deinit();
    try table.run(200);
    const host = &table.sessions[0];
    const alice = &table.sessions[1];
    const bob = &table.sessions[2];
    try expect(alice.isJoined());
    try expect(bob.isJoined());
    try expectEqual(@as(u8, 3), host.playerCount());
    try expect(alice.local_slot != bob.local_slot);
    try expect(alice.local_slot >= 2 and alice.local_slot <= 3);
    try expect(alice.local_id != bob.local_id);

    var host_events: std.ArrayList(session_mod.Event) = .empty;
    defer host_events.deinit(allocator);
    try table.drainEvents(0, &host_events);
    var joins: u32 = 0;
    for (host_events.items) |event| {
        if (event == .peer_joined) joins += 1;
    }
    try expectEqual(@as(u32, 2), joins);

    // The client that joined first heard about the second; the second was told of the first.
    var alice_events: std.ArrayList(session_mod.Event) = .empty;
    defer alice_events.deinit(allocator);
    try table.drainEvents(1, &alice_events);
    var alice_joined = false;
    var alice_heard_other = false;
    for (alice_events.items) |event| switch (event) {
        .joined => |joined| {
            alice_joined = true;
            try expectEqual(alice.local_slot, joined.slot);
        },
        .peer_joined => |other| {
            if (other.peer == bob.local_id) alice_heard_other = true;
        },
        else => {},
    };
    try expect(alice_joined);
    try expect(alice_heard_other);
    var bob_events: std.ArrayList(session_mod.Event) = .empty;
    defer bob_events.deinit(allocator);
    try table.drainEvents(2, &bob_events);
    var bob_heard_alice = false;
    for (bob_events.items) |event| {
        if (event == .peer_joined and event.peer_joined.peer == alice.local_id) bob_heard_alice = true;
    }
    try expect(bob_heard_alice);
}

test "a full session refuses the next joiner with the reason" {
    var table = try Table.init(2, .{}, 2);
    defer table.deinit();
    try table.run(50);
    var joined: u32 = 0;
    var refused_full = false;
    var index: u8 = 1;
    while (index <= 2) : (index += 1) {
        while (table.sessions[index].nextEvent()) |event| switch (event) {
            .joined => joined += 1,
            .refused => |reason| refused_full = reason == .full,
            else => {},
        };
    }
    try expectEqual(@as(u32, 1), joined);
    try expect(refused_full);
    try expectEqual(@as(u8, 2), table.sessions[0].playerCount());
}

test "sixteen players: the host admits fifteen joiners into slots 2 … 16 and refuses the sixteenth for want of a slot" {
    var table = try Table.init(16, .{ .latency_ms = 5 }, 16);
    defer table.deinit();
    try table.run(300);
    try expectEqual(@as(u8, 16), table.sessions[0].playerCount());
    var seen: [17]bool = @splat(false);
    var refused: u32 = 0;
    var index: u8 = 1;
    while (index <= 16) : (index += 1) {
        const client = &table.sessions[index];
        while (client.nextEvent()) |event| switch (event) {
            // (A joiner's hello goes out at 0 ms and again at 1 ms here, so a
            // joined one also hears `already_joined`.)
            .refused => |reason| refused += @intFromBool(reason == .full),
            else => {},
        };
        if (!client.isJoined()) continue;
        try expect(client.local_slot >= 2 and client.local_slot <= 16);
        try expect(!seen[client.local_slot]);
        seen[client.local_slot] = true;
    }
    var joined: u32 = 0;
    for (seen[2..]) |taken| joined += @intFromBool(taken);
    try expectEqual(@as(u32, 15), joined);
    try expectEqual(@as(u32, 1), refused);
}

test "server: a host with no slot of its own gives joiners slots 1 … N, counts only them, and gives a leaver's slot to the next" {
    var table = try Table.init(3, .{ .latency_ms = 5 }, 2);
    defer table.deinit();
    table.sessions[0].deinit();
    table.sessions[0] = NetSession.serve(allocator, table.network.transport(0), game_id, 2);
    const server = &table.sessions[0];
    try expectEqual(@as(u8, 0), server.playerCount());
    // It starts with nobody there, for every slot it has.
    try server.start(0);
    try expectEqual(@as(u8, 2), server.started_players);
    try table.run(300);
    try expectEqual(@as(u8, 2), server.playerCount());

    var in: [2]u8 = .{ 0, 0 };
    var count: usize = 0;
    var refused: u8 = 0;
    var index: u8 = 1;
    while (index <= 3) : (index += 1) {
        const client = &table.sessions[index];
        if (!client.isJoined()) {
            refused = index;
            continue;
        }
        try expect(client.local_slot >= 1 and client.local_slot <= 2);
        // The server is nobody's player 1, and the match has its two slots.
        try expectEqual(@as(u8, 0), client.hostPeer().?.slot);
        try expect(client.started);
        try expectEqual(@as(u8, 2), client.started_players);
        in[count] = index;
        count += 1;
    }
    try expectEqual(@as(usize, 2), count);
    try expect(refused != 0);
    try expect(table.sessions[in[0]].local_slot != table.sessions[in[1]].local_slot);

    // The player in slot 1 leaves; the one turned away comes back and takes it.
    const leaver = if (table.sessions[in[0]].local_slot == 1) in[0] else in[1];
    table.sessions[leaver].leave(table.now_ms);
    try table.run(100);
    try expectEqual(@as(u8, 1), server.playerCount());
    table.sessions[refused].deinit();
    table.sessions[refused] = try NetSession.join(allocator, table.network.transport(refused), game_id, .{ .hub = 0 });
    try table.run(300);
    try expect(table.sessions[refused].isJoined());
    try expectEqual(@as(u8, 1), table.sessions[refused].local_slot);
    try expectEqual(@as(u8, 2), server.playerCount());
}

test "pings measure the round trip and place the peer's tick; a silent peer times out" {
    var table = try Table.init(1, .{ .latency_ms = 50 }, 2);
    defer table.deinit();
    table.sessions[0].timeout_ms = 1000;
    try table.run(200);
    try expect(table.sessions[1].isJoined());
    // The host is 30 ticks ahead of the client, and says so through pings.
    table.sessions[0].setTick(130);
    table.sessions[1].setTick(100);
    try table.run(800);
    const host_link = table.sessions[1].hostPeer().?;
    try expect(host_link.pongs > 0);
    try expect(host_link.rtt_ms > 95 and host_link.rtt_ms < 110);
    // The host's tick now is about 130 + half a trip (3 ticks): 30..35 ahead.
    try expect(host_link.tick_offset >= 30 and host_link.tick_offset <= 36);
    try expect(table.sessions[1].worstRttMs() > 95);

    // The client goes silent: the host drops it and says so.
    const client_transport = table.sessions[1].transport;
    _ = client_transport;
    var left: u32 = 1200;
    while (left > 0) : (left -= 1) {
        try table.sessions[0].update(table.now_ms);
        table.network.advance(1);
        table.now_ms += 1;
    }
    var timed_out = false;
    while (table.sessions[0].nextEvent()) |event| {
        if (event == .peer_left and event.peer_left.reason == .timeout) timed_out = true;
    }
    try expect(timed_out);
    try expectEqual(@as(u8, 1), table.sessions[0].playerCount());
}

test "the host's start reaches every client, and the sync model's messages travel through the relay" {
    var table = try Table.init(2, .{ .latency_ms = 10 }, 4);
    defer table.deinit();
    try table.run(100);
    try table.sessions[0].start(table.now_ms);
    try table.run(50);
    var started: u32 = 0;
    var index: u8 = 0;
    while (index < 3) : (index += 1) {
        while (table.sessions[index].nextEvent()) |event| {
            if (event == .started) started += 1;
        }
    }
    try expectEqual(@as(u32, 3), started);

    // Alice sends an input message to the host; the host relays it to Bob.
    const alice = &table.sessions[1];
    try alice.send(1, .input, "alice's frame", false);
    try table.run(30);
    const host = &table.sessions[0];
    const at_host = host.nextMessage() orelse return error.NothingArrived;
    try expectEqual(session_mod.Kind.input, at_host.kind);
    try expectEqual(alice.local_id, at_host.peer);
    try expectEqual(alice.local_slot, at_host.slot);
    try std.testing.expectEqualStrings("alice's frame", at_host.bytes);
    try host.relay(at_host.peer, .input, at_host.bytes, false);
    try table.run(30);
    try expect(alice.nextMessage() == null);
    const bob = &table.sessions[2];
    const at_bob = bob.nextMessage() orelse return error.NothingArrived;
    try std.testing.expectEqualStrings("alice's frame", at_bob.bytes);
    // A relayed message names the host as its sender: the slot it is for
    // travels in the body, which is the sync model's business.
    try expectEqual(@as(u8, 1), at_bob.peer);
    // A stranger's datagram is counted and dropped, never a peer.
    try table.network.transport(2).send(.{ .hub = 1 }, "not a packet");
    try table.run(20);
    try expect(alice.stats.strays >= 1);
    try expectEqual(@as(usize, 1), alice.peers.items.len);
}

test "when the host goes away a client hears host_lost, and a bye is a clean leave" {
    var table = try Table.init(2, .{}, 4);
    defer table.deinit();
    table.sessions[1].timeout_ms = 500;
    try table.run(50);
    // Bob leaves politely.
    table.sessions[2].leave(table.now_ms);
    try table.run(20);
    var bob_left = false;
    while (table.sessions[0].nextEvent()) |event| {
        if (event == .peer_left and event.peer_left.reason == .bye) bob_left = true;
    }
    try expect(bob_left);
    try expectEqual(@as(u8, 2), table.sessions[0].playerCount());
    // The host falls silent: alice hears the host is gone.
    var left: u32 = 700;
    while (left > 0) : (left -= 1) {
        try table.sessions[1].update(table.now_ms);
        table.network.advance(1);
        table.now_ms += 1;
    }
    var host_lost = false;
    while (table.sessions[1].nextEvent()) |event| {
        if (event == .peer_left and event.peer_left.reason == .host_lost) host_lost = true;
    }
    try expect(host_lost);
}

test "adversarial: unjoined packets without hello do not hold peer slots or block real joiners" {
    const channel_mod = @import("channel.zig");
    const network = try SimNetwork.create(allocator, 12, .{}, 5);
    defer network.destroy();
    var host = session_mod.NetSession.host(allocator, network.transport(0), game_id, 4);
    defer host.deinit();

    // Ten endpoints send valid empty Channel headers (no .hello) to try to exhaust max_peers + 2.
    var endpoint: u8 = 1;
    while (endpoint <= 10) : (endpoint += 1) {
        var fake = channel_mod.Channel.init(allocator, network.transport(endpoint), .{ .hub = 0 }, game_id);
        defer fake.deinit();
        try fake.sendUnreliable(@backingInt(session_mod.Kind.input), "junk");
        _ = try fake.flush(1);
    }
    network.advance(1);
    try host.update(2);
    try expectEqual(@as(usize, 0), host.peers.items.len);

    // Real client on endpoint 11 joins immediately without waiting 5s for timeout.
    var client = try session_mod.NetSession.join(allocator, network.transport(11), game_id, .{ .hub = 0 });
    defer client.deinit();
    var now_ms: u64 = 10;
    while (now_ms < 30) : (now_ms += 1) {
        try client.update(now_ms);
        try host.update(now_ms);
        network.advance(1);
    }
    try expect(client.isJoined());

    // Hostile pong with remote_tick >= 1 << 63 and invalid peer_left reason must not panic.
    var huge_pong: [16]u8 = @splat(0);
    std.mem.writeInt(u64, huge_pong[8..16], @as(u64, 1) << 63, .little);
    try host.send(client.local_id, .pong, &huge_pong, false);
    try host.send(client.local_id, .peer_left, &.{ 3, 2, 99 }, true);
    try host.update(40);
    network.advance(1);
    try client.update(41);
    while (client.nextEvent()) |event| {
        try expect(event != .peer_left);
    }
}

test "a host refuses a joiner on another sync model, naming its own; the joiner hears it, the host hears whom it turned away" {
    var table = try Table.init(3, .{}, 4);
    defer table.deinit();
    table.sessions[0].model = session_mod.wireModel(.rollback);
    table.sessions[1].model = session_mod.wireModel(.lockstep);
    table.sessions[2].model = session_mod.wireModel(.rollback);
    // A bare session that names no model is not checked.
    table.sessions[3].model = 0;
    try table.run(50);

    var refused: ?session_mod.RefuseReason = null;
    while (table.sessions[1].nextEvent()) |event| switch (event) {
        .refused => |reason| refused = reason,
        else => {},
    };
    try expectEqual(@as(?session_mod.RefuseReason, .wrong_model), refused);
    try expectEqual(session_mod.wireModel(.rollback), table.sessions[1].refused_model);
    try expectEqualStrings("rollback", session_mod.modelName(table.sessions[1].refused_model));
    try expect(!table.sessions[1].isJoined());
    try expect(table.sessions[2].isJoined());
    try expect(table.sessions[3].isJoined());

    var turned_away: ?u8 = null;
    while (table.sessions[0].nextEvent()) |event| switch (event) {
        .turned_away => |away| {
            turned_away = away.model;
            try expect(away.address.eql(.{ .hub = 1 }));
        },
        else => {},
    };
    try expectEqual(@as(?u8, session_mod.wireModel(.lockstep)), turned_away);
    try expectEqual(@as(u8, 3), table.sessions[0].playerCount());
    // A name for any byte a peer sends, never a crash.
    try expectEqualStrings("another model", session_mod.modelName(0));
    try expectEqualStrings("another model", session_mod.modelName(200));
}

test "a joiner that names no sync model is welcomed with the host's, and start brings the host's numbers" {
    var table = try Table.init(2, .{}, 4);
    defer table.deinit();
    table.sessions[0].model = session_mod.wireModel(.state_sync);
    // One names none (it plays the host's), one names the host's.
    table.sessions[1].model = 0;
    table.sessions[2].model = session_mod.wireModel(.state_sync);
    try table.run(50);
    for (table.sessions[1..3]) |*client| {
        try expect(client.isJoined());
        try expectEqual(session_mod.wireModel(.state_sync), client.host_model);
    }
    while (table.sessions[0].nextEvent()) |event| try expect(event != .turned_away);
    // What every side makes its model from travels with `start`.
    table.sessions[0].match_delay = 4;
    table.sessions[0].match_digest_interval = 30;
    try table.sessions[0].start(table.now_ms);
    try table.run(50);
    for (table.sessions[1..3]) |*client| {
        try expect(client.started);
        try expectEqual(@as(u8, 4), client.match_delay);
        try expectEqual(@as(u16, 30), client.match_digest_interval);
    }
}

/// The first packet a peer on protocol `version` sends: the header, then a
/// reliable `hello` naming lockstep — the framing every version since 1 shares.
fn helloOn(version: u16, game: u64) [34]u8 {
    const channel_mod = @import("channel.zig");
    var packet: [34]u8 = @splat(0);
    std.mem.writeInt(u32, packet[0..4], channel_mod.magic, .little);
    std.mem.writeInt(u16, packet[4..6], version, .little);
    std.mem.writeInt(u64, packet[8..16], game, .little);
    std.mem.writeInt(u16, packet[16..18], 7, .little);
    packet[24] = 1;
    packet[25] = @backingInt(session_mod.Kind.hello);
    std.mem.writeInt(u16, packet[30..32], 2, .little);
    packet[32] = 1;
    packet[33] = session_mod.wireModel(.lockstep);
    return packet;
}

test "a joiner on an older protocol is answered in its own version: refused for the version, the host's named, and the host says whom it turned away" {
    const channel_mod = @import("channel.zig");
    const transport_mod = @import("transport.zig");
    const network = try SimNetwork.create(allocator, 2, .{}, 5);
    defer network.destroy();
    var host = NetSession.host(allocator, network.transport(0), game_id, 4);
    defer host.deinit();
    host.model = session_mod.wireModel(.rollback);
    const old = network.transport(1);
    // The protocol before this one (4 when this is 5).
    const older = channel_mod.protocol_version - 1;
    const hello = helloOn(older, game_id);
    try old.send(.{ .hub = 0 }, &hello);
    network.advance(1);
    try host.update(1);
    network.advance(1);
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    const reply = (old.receive(&buffer) orelse return error.NoAnswer).bytes;
    // Written in the joiner's version, for this game, acknowledging its hello…
    try expectEqual(@as(usize, channel_mod.header_len + 8 + 3), reply.len);
    try expectEqual(channel_mod.magic, std.mem.readInt(u32, reply[0..4], .little));
    try expectEqual(older, std.mem.readInt(u16, reply[4..6], .little));
    try expectEqual(game_id, std.mem.readInt(u64, reply[8..16], .little));
    try expect(reply[6] & channel_mod.flag_has_ack != 0);
    try expectEqual(@as(u16, 7), std.mem.readInt(u16, reply[18..20], .little));
    // …one reliable `refuse`: the reason, then the host's version.
    const message = reply[channel_mod.header_len..];
    try expectEqual(@as(u8, 1), message[0]);
    try expectEqual(@backingInt(session_mod.Kind.refuse), message[1]);
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, message[2..6], .little));
    try expectEqual(@as(u16, 3), std.mem.readInt(u16, message[6..8], .little));
    try expectEqual(@backingInt(session_mod.RefuseReason.wrong_version), message[8]);
    try expectEqual(channel_mod.protocol_version, std.mem.readInt(u16, message[9..11], .little));
    // Nothing of it is kept, and the host hears whom it turned away.
    try expectEqual(@as(usize, 0), host.peers.items.len);
    var turned: ?u16 = null;
    while (host.nextEvent()) |event| switch (event) {
        .turned_away => |away| {
            turned = away.version;
            try expect(away.address.eql(.{ .hub = 1 }));
        },
        else => {},
    };
    try expectEqual(@as(?u16, older), turned);
    // Another game's packet, or one that is not a hello, gets no word back
    // (a host refuses another game without a word).
    const other_game = helloOn(older, game_id + 1);
    try old.send(.{ .hub = 0 }, &other_game);
    var not_hello = helloOn(older, game_id);
    not_hello[25] = @backingInt(session_mod.Kind.ping);
    try old.send(.{ .hub = 0 }, &not_hello);
    network.advance(1);
    try host.update(2);
    network.advance(1);
    try expect(old.receive(&buffer) == null);
    try expectEqual(@as(usize, 0), host.peers.items.len);
}

test "a joiner a newer host answers for its protocol version hears it refused, and the host's version" {
    const channel_mod = @import("channel.zig");
    const transport_mod = @import("transport.zig");
    const network = try SimNetwork.create(allocator, 2, .{}, 5);
    defer network.destroy();
    var client = try NetSession.join(allocator, network.transport(1), game_id, .{ .hub = 0 });
    defer client.deinit();
    try client.update(1);
    network.advance(1);
    const raw = network.transport(0);
    var buffer: [transport_mod.max_datagram]u8 = undefined;
    const hello = (raw.receive(&buffer) orelse return error.NoHello).bytes;
    // The host on the next protocol answers in this joiner's version.
    var answer: [session_mod.other_version_answer_len]u8 = undefined;
    try expect(session_mod.answerOtherVersion(&answer, hello, game_id, channel_mod.protocol_version) == null);
    const reply = session_mod.answerOtherVersion(&answer, hello, game_id, channel_mod.protocol_version + 1) orelse return error.NoAnswer;
    try raw.send(.{ .hub = 1 }, reply);
    network.advance(1);
    try client.update(2);
    var refused: ?session_mod.RefuseReason = null;
    while (client.nextEvent()) |event| switch (event) {
        .refused => |reason| refused = reason,
        else => {},
    };
    try expectEqual(@as(?session_mod.RefuseReason, .wrong_version), refused);
    try expectEqual(channel_mod.protocol_version + 1, client.refused_version);
    try expect(!client.joining and !client.isJoined());
    try expectEqualStrings("the host runs another version of zigame", session_mod.refuseText(.wrong_version));
}
