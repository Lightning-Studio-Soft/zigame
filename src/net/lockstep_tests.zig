//! Lockstep over a simulated network with a toy simulation: every peer
//! simulates the same tick with the same frames, a lost datagram costs a
//! stall and never a divergence, the digests agree, and a planted divergence
//! is reported with its tick.
const std = @import("std");
const lockstep_mod = @import("lockstep.zig");
const session_mod = @import("session.zig");
const sim_network = @import("sim_network.zig");
const input_frame_mod = @import("input_frame.zig");

const Lockstep = lockstep_mod.Lockstep;
const NetSession = session_mod.NetSession;
const SimNetwork = sim_network.SimNetwork;
const InputFrame = input_frame_mod.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const game_id: u64 = 0xABCD_0000_0000_0001;

/// A toy game: every slot's button bits are folded into one number per tick.
const Toy = struct {
    state: u64 = 0x9E37_79B9_7F4A_7C15,

    fn step(self: *Toy, tick: u64, frames: []const InputFrame) void {
        var hasher: std.hash.Wyhash = .init(self.state);
        hasher.update(std.mem.asBytes(&tick));
        for (frames) |frame| {
            hasher.update(std.mem.asBytes(&frame.buttons));
            hasher.update(std.mem.asBytes(&frame.axes));
        }
        self.state = hasher.final();
    }
};

/// How a toy slot presses.
const Style = enum {
    /// One of four buttons, changing its mind a tenth of the time.
    walk,
    /// Every axis somewhere new every tick: frames nothing compresses.
    noisy,
    /// One button and one stick held the whole time.
    held,
};

/// One peer: its session, its lockstep and its toy world.
const Peer = struct {
    session: NetSession,
    lockstep: Lockstep = undefined,
    toy: Toy = .{},
    prng: std.Random.Xoshiro256,
    style: Style = .walk,
    frames: [lockstep_mod.max_players]InputFrame = @splat(.{}),
    /// The digest at every tick, for the ground truth compare.
    digests: std.ArrayList(u64) = .empty,

    fn localFrame(self: *Peer) InputFrame {
        const random = self.prng.random();
        var frame = self.frames[self.lockstep.local_slot - 1];
        switch (self.style) {
            .walk => {
                if (random.float(f32) < 0.1) frame.buttons = @as(u32, 1) << random.intRangeAtMost(u5, 0, 3);
                if (random.float(f32) < 0.05) frame.axes[0] = random.int(i16);
            },
            .noisy => {
                frame.buttons = random.int(u32);
                for (&frame.axes) |*axis| axis.* = random.int(i16);
            },
            .held => frame = .{ .buttons = 0b100, .axes = .{ -32767, 0, 0, 0, 0, 0, 0, 0 } },
        }
        return frame;
    }

    /// Input bytes this peer put on the wire per input message.
    fn inputBytesPerMessage(self: *const Peer) f64 {
        const messages: f64 = @floatFromInt(@max(self.lockstep.stats.input_messages_sent, 1));
        return @as(f64, @floatFromInt(self.session.traffic().input)) / messages;
    }
};

const Table = struct {
    network: *SimNetwork,
    peers: []Peer,
    now_ms: u64 = 0,

    fn init(count: u8, conditions: sim_network.Conditions, delay: u32, seed: u64) !Table {
        const network = try SimNetwork.create(allocator, count, conditions, seed);
        errdefer network.destroy();
        const peers = try allocator.alloc(Peer, count);
        errdefer allocator.free(peers);
        peers[0] = .{ .session = NetSession.host(allocator, network.transport(0), game_id, count), .prng = std.Random.Xoshiro256.init(seed) };
        var index: u8 = 1;
        while (index < count) : (index += 1) {
            peers[index] = .{ .session = try NetSession.join(allocator, network.transport(index), game_id, .{ .hub = 0 }), .prng = std.Random.Xoshiro256.init(seed + index) };
        }
        var table = Table{ .network = network, .peers = peers };
        // Everyone joins, the host starts.
        var waited: u32 = 0;
        while (waited < 2000) : (waited += 1) {
            try table.pump();
            var joined: u8 = 1;
            for (peers[1..]) |*peer| {
                if (peer.session.isJoined()) joined += 1;
            }
            if (joined == count) break;
        }
        try peers[0].session.start(table.now_ms);
        try table.pumpFor(60);
        for (peers) |*peer| {
            while (peer.session.nextEvent()) |_| {}
            peer.lockstep = Lockstep.init(allocator, &peer.session, peer.session.local_slot, count, delay, 10);
        }
        return table;
    }

    fn deinit(self: *Table) void {
        for (self.peers) |*peer| {
            peer.digests.deinit(allocator);
            peer.lockstep.deinit();
            peer.session.deinit();
        }
        allocator.free(self.peers);
        self.network.destroy();
    }

    fn pump(self: *Table) !void {
        for (self.peers) |*peer| try peer.session.update(self.now_ms);
        self.network.advance(1);
        self.now_ms += 1;
    }

    fn pumpFor(self: *Table, milliseconds: u32) !void {
        var left = milliseconds;
        while (left > 0) : (left -= 1) try self.pump();
    }

    /// One 60 Hz frame for every peer: submit, update, take, step.
    fn frame(self: *Table) !void {
        for (self.peers) |*peer| {
            peer.session.setTick(peer.lockstep.tick);
            const local = peer.localFrame();
            peer.frames[peer.lockstep.local_slot - 1] = local;
            try peer.lockstep.submitLocal(&.{local});
            try peer.lockstep.update();
            var inputs: [lockstep_mod.max_players]InputFrame = undefined;
            const tick = peer.lockstep.tick;
            if (peer.lockstep.takeInputs(&inputs)) {
                try peer.lockstep.noteDigest(tick, peer.toy.state);
                try peer.digests.append(allocator, peer.toy.state);
                peer.toy.step(tick, inputs[0..self.peers.len]);
            }
        }
        // A frame is 16.67 ms of the wire.
        try self.pumpFor(17);
    }

    fn run(self: *Table, frames: u32) !void {
        var left = frames;
        while (left > 0) : (left -= 1) try self.frame();
    }
};

test "two peers in lockstep simulate the same ticks with the same frames through latency and loss" {
    var table = try Table.init(2, .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 }, Lockstep.delayFor(150, 20, 1, 2), 3);
    defer table.deinit();
    try table.run(600);
    // Let the tail arrive.
    try table.pumpFor(500);
    for (table.peers) |*peer| {
        try peer.lockstep.update();
        try expect(peer.lockstep.desync == null);
        try expect(peer.lockstep.stats.ticks > 500);
        try expect(peer.lockstep.stats.digests_compared > 10);
    }
    // Ground truth: every tick both simulated, they simulated alike.
    const host = table.peers[0].digests.items;
    const client = table.peers[1].digests.items;
    const common = @min(host.len, client.len);
    try expect(common > 500);
    try std.testing.expectEqualSlices(u64, host[0..common], client[0..common]);
    try expect(table.peers[0].lockstep.stats.input_messages_received > 100);
}

test "a delay too short for the link stalls, and a stall is never a divergence" {
    var table = try Table.init(2, .{ .latency_ms = 100 }, 1, 4);
    defer table.deinit();
    try table.run(120);
    try table.pumpFor(300);
    const host = &table.peers[0];
    const client = &table.peers[1];
    try expect(host.lockstep.stats.stalls > 20);
    try expect(host.lockstep.stats.ticks < 120);
    const common = @min(host.digests.items.len, client.digests.items.len);
    try std.testing.expectEqualSlices(u64, host.digests.items[0..common], client.digests.items[0..common]);
    try expect(host.lockstep.desync == null);
}

test "three peers: the host relays every client's frames to the other" {
    var table = try Table.init(3, .{ .latency_ms = 30, .loss_percent = 2 }, Lockstep.delayFor(30, 0, Lockstep.hopsFor(3), 2), 9);
    defer table.deinit();
    try table.run(240);
    try table.pumpFor(300);
    const first = table.peers[0].digests.items;
    for (table.peers[1..]) |*peer| {
        const common = @min(first.len, peer.digests.items.len);
        try expect(common > 200);
        try std.testing.expectEqualSlices(u64, first[0..common], peer.digests.items[0..common]);
        try expect(peer.lockstep.desync == null);
    }
}

test "on a clean link a message carries only the frames the link has not acknowledged, not a fixed twelve" {
    var table = try Table.init(2, .{}, 2, 31);
    defer table.deinit();
    for (table.peers) |*peer| peer.style = .noisy;
    try table.run(240);
    try table.pumpFor(100);
    for (table.peers) |*peer| {
        try peer.lockstep.update();
        try expect(peer.lockstep.desync == null);
        try expect(peer.lockstep.stats.ticks > 200);
        const frames_per_message = @as(f64, @floatFromInt(peer.lockstep.stats.frames_sent)) / @as(f64, @floatFromInt(peer.lockstep.stats.input_messages_sent));
        std.debug.print("\nclean link, noisy frames: {d:.1} frames and {d:.1} input bytes a message\n", .{ frames_per_message, peer.inputBytesPerMessage() });
        // Every frame is new and incompressible (about 23 bytes); twelve of
        // them were 250 bytes a message.
        try expect(peer.inputBytesPerMessage() <= 100);
        try expect(frames_per_message <= 4);
    }
    const common = @min(table.peers[0].digests.items.len, table.peers[1].digests.items.len);
    try std.testing.expectEqualSlices(u64, table.peers[0].digests.items[0..common], table.peers[1].digests.items[0..common]);
}

test "a held key costs a few bytes a message across a 150 ms link, where twelve frames were 250" {
    var table = try Table.init(2, .{ .latency_ms = 150, .jitter_ms = 20 }, Lockstep.delayFor(150, 20, 1, 2), 32);
    defer table.deinit();
    for (table.peers) |*peer| peer.style = .held;
    try table.run(300);
    try table.pumpFor(500);
    for (table.peers) |*peer| {
        try peer.lockstep.update();
        try expect(peer.lockstep.desync == null);
        std.debug.print("\nheld key at 150 ms: {d:.1} input bytes a message\n", .{peer.inputBytesPerMessage()});
        try expect(peer.inputBytesPerMessage() <= 24);
    }
}

test "a burst of loss longer than any message's window is recovered from, with no divergence" {
    // A delay past eleven ticks: with a fixed window of the last twelve
    // frames, a frame lost through a burst was never sent again, and both
    // sides waited for it forever.
    var table = try Table.init(2, .{ .latency_ms = 20 }, 12, 33);
    defer table.deinit();
    try table.run(120);
    const before = table.peers[0].lockstep.stats.ticks;
    // 40 frames (about 0.7 s) with every datagram lost, both ways.
    table.network.conditions.loss_percent = 100;
    try table.run(40);
    table.network.conditions.loss_percent = 0;
    try table.run(240);
    try table.pumpFor(300);
    for (table.peers) |*peer| {
        try peer.lockstep.update();
        try expect(peer.lockstep.desync == null);
        std.debug.print("\nburst: slot {d} at tick {d} before it, {d} after 280 more frames ({d} stalls)\n", .{ peer.lockstep.local_slot, before, peer.lockstep.stats.ticks, peer.lockstep.stats.stalls });
        // The burst cost its length in stalls, then the game went on.
        try expect(peer.lockstep.stats.ticks >= before + 200);
    }
    const common = @min(table.peers[0].digests.items.len, table.peers[1].digests.items.len);
    try expect(common >= before + 200);
    try std.testing.expectEqualSlices(u64, table.peers[0].digests.items[0..common], table.peers[1].digests.items[0..common]);
}

test "a planted divergence is reported with the first tick whose digests differ" {
    var table = try Table.init(2, .{ .latency_ms = 10 }, 2, 21);
    defer table.deinit();
    try table.run(45);
    // The client's world drifts on its own at tick 45.
    table.peers[1].toy.state +%= 1;
    try table.run(60);
    try table.pumpFor(200);
    for (table.peers) |*peer| try peer.lockstep.update();
    const found = table.peers[0].lockstep.desync orelse return error.NoDesyncReported;
    // Digests go out every 10 ticks: the first differing one is 50.
    try expectEqual(@as(u64, 50), found.tick);
    try expect(found.mine != found.theirs);
    try expect(table.peers[1].lockstep.desync != null);
}

test "adversarial: a client cannot forge another player's input slot on the host" {
    const input_wire = @import("input_wire.zig");
    var table = try Table.init(3, .{ .latency_ms = 5 }, 4, 17);
    defer table.deinit();
    // Peer 1 (slot 2) sends a forged block claiming to be slot 3 at tick 4.
    var forged = input_wire.Message{ .base = 4, .block_count = 1 };
    forged.blocks[0] = .{ .slot = 3, .first = 4, .count = 1 };
    forged.frameMut(0, 0)[0] = .{ .buttons = 0xCAFE };
    var wire: [128]u8 = undefined;
    const encoded = try input_wire.encode(&forged, &wire);
    try table.peers[1].session.send(1, .input, encoded, false);
    try table.pumpFor(20);
    try table.peers[0].lockstep.update();
    try expect(!table.peers[0].lockstep.store.has(2, 4));
}
