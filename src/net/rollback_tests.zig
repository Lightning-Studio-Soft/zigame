//! Rollback over a simulated network with a toy simulation: mispredicted
//! frames roll the toy back and re-simulate it to what lockstep would have
//! computed; the wait rule keeps a fast peer inside the window; confirmed
//! digests agree; the adaptive delay follows the link; the input wire repeats
//! a frame only until it is acknowledged, sends it the frame it is made, and
//! comes back from a burst of loss of any length.
const std = @import("std");
const rollback_mod = @import("rollback.zig");
const lockstep_mod = @import("lockstep.zig");
const session_mod = @import("session.zig");
const sim_network = @import("sim_network.zig");
const input_frame_mod = @import("input_frame.zig");

const Rollback = rollback_mod.Rollback;
const NetSession = session_mod.NetSession;
const SimNetwork = sim_network.SimNetwork;
const InputFrame = input_frame_mod.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const game_id: u64 = 0xABCD_0000_0000_0002;

/// The toy world: one number folded with every tick's frames. Its whole
/// state is the number, so a save is the number.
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

const Saves = rollback_mod.SaveRing(u64);

/// How a toy slot presses.
const Style = enum {
    /// One of four buttons, changing its mind now and then.
    walk,
    /// Every button and axis somewhere new every tick: frames nothing compresses.
    noisy,
    /// One button and one stick held the whole time.
    held,
};

const Peer = struct {
    session: NetSession,
    rollback: Rollback = undefined,
    toy: Toy = .{},
    saves: Saves = .{},
    prng: std.Random.Xoshiro256,
    frame: InputFrame = .{},
    style: Style = .walk,
    /// Pressed instead of the style's frame, when set.
    forced: ?InputFrame = null,
    /// The confirmed digest at every interval tick, by tick / interval.
    confirmed: std.AutoHashMap(u64, u64),

    fn localFrame(self: *Peer) InputFrame {
        if (self.forced) |frame| return frame;
        const random = self.prng.random();
        switch (self.style) {
            .walk => {
                if (random.float(f32) < 0.15) self.frame.buttons = @as(u32, 1) << random.intRangeAtMost(u5, 0, 3);
                if (random.float(f32) < 0.05) self.frame.axes[0] = random.int(i16);
            },
            .noisy => {
                self.frame.buttons = random.int(u32);
                for (&self.frame.axes) |*axis| axis.* = random.int(i16);
            },
            .held => self.frame = .{ .buttons = 0b100, .axes = .{ -32767, 0, 0, 0, 0, 0, 0, 0 } },
        }
        return self.frame;
    }

    /// Input bytes this peer put on the wire per input message.
    fn inputBytesPerMessage(self: *const Peer) f64 {
        const messages: f64 = @floatFromInt(@max(self.rollback.stats.input_messages_sent, 1));
        return @as(f64, @floatFromInt(self.session.traffic().input)) / messages;
    }

    /// Frames this peer's input messages carried per message.
    fn framesPerMessage(self: *const Peer) f64 {
        const messages: f64 = @floatFromInt(@max(self.rollback.stats.input_messages_sent, 1));
        return @as(f64, @floatFromInt(self.rollback.stats.frames_sent)) / messages;
    }

    /// One frame of the driver loop `sim_harness.zig` runs over a Session.
    fn drive(self: *Peer, players: usize) !void {
        self.session.setTick(self.rollback.tick);
        try self.rollback.submitLocal(&.{self.localFrame()});
        try self.rollback.update();
        const plan = self.rollback.plan();
        if (plan.rollback_to) |tick| {
            const save = self.saves.get(tick) orelse return error.NoSaveForTick;
            self.rollback.beginRollback(tick);
            self.toy.state = save;
            var again = tick;
            while (again < self.rollback.tick) : (again += 1) {
                var inputs: [rollback_mod.max_players]InputFrame = undefined;
                self.rollback.inputsFor(again, &inputs);
                _ = self.saves.put(again, self.toy.state);
                self.rollback.recordDigest(again, self.toy.state);
                self.toy.step(again, inputs[0..players]);
                self.rollback.resimulated();
            }
        }
        try self.rollback.exchangeDigests();
        if (plan.wait) {
            self.rollback.noteWait();
            return;
        }
        const tick = self.rollback.tick;
        var inputs: [rollback_mod.max_players]InputFrame = undefined;
        self.rollback.inputsFor(tick, &inputs);
        _ = self.saves.put(tick, self.toy.state);
        self.rollback.recordDigest(tick, self.toy.state);
        self.toy.step(tick, inputs[0..players]);
        self.rollback.advanced();
    }
};

const Table = struct {
    network: *SimNetwork,
    peers: []Peer,
    now_ms: u64 = 0,

    fn init(count: u8, conditions: sim_network.Conditions, delay: ?u32, seed: u64) !Table {
        const network = try SimNetwork.create(allocator, count, conditions, seed);
        errdefer network.destroy();
        const peers = try allocator.alloc(Peer, count);
        errdefer allocator.free(peers);
        peers[0] = .{ .session = NetSession.host(allocator, network.transport(0), game_id, count), .prng = std.Random.Xoshiro256.init(seed), .confirmed = std.AutoHashMap(u64, u64).init(allocator) };
        var index: u8 = 1;
        while (index < count) : (index += 1) {
            peers[index] = .{ .session = try NetSession.join(allocator, network.transport(index), game_id, .{ .hub = 0 }), .prng = std.Random.Xoshiro256.init(seed + index), .confirmed = std.AutoHashMap(u64, u64).init(allocator) };
        }
        var table = Table{ .network = network, .peers = peers };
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
        // Long enough for a few pings, so the adaptive delay has an RTT.
        try table.pumpFor(600);
        for (peers) |*peer| {
            while (peer.session.nextEvent()) |_| {}
            peer.rollback = Rollback.init(allocator, &peer.session, peer.session.local_slot, count, delay, 10);
        }
        return table;
    }

    fn deinit(self: *Table) void {
        for (self.peers) |*peer| {
            peer.confirmed.deinit();
            peer.rollback.deinit();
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

    fn frame(self: *Table) !void {
        for (self.peers) |*peer| try peer.drive(self.peers.len);
        try self.pumpFor(17);
    }

    fn run(self: *Table, frames: u32) !void {
        var left = frames;
        while (left > 0) : (left -= 1) try self.frame();
    }

    /// Drive with no new input until every peer has run `ticks` ticks and
    /// every frame below is confirmed, then answer whether the toys agree.
    fn settle(self: *Table, ticks: u64) !bool {
        var left: u32 = 3000;
        while (left > 0) : (left -= 1) {
            var done = true;
            for (self.peers) |*peer| {
                if (peer.rollback.tick < ticks or peer.rollback.minConfirmed() < ticks or peer.rollback.pending_rollback != null) done = false;
            }
            if (done) break;
            for (self.peers) |*peer| {
                if (peer.rollback.tick >= ticks) {
                    // Keep pumping the network and the bookkeeping, run no tick.
                    peer.session.setTick(peer.rollback.tick);
                    try peer.rollback.submitLocal(&.{peer.frame});
                    try peer.rollback.update();
                    const plan = peer.rollback.plan();
                    if (plan.rollback_to) |tick| {
                        const save = peer.saves.get(tick) orelse return error.NoSaveForTick;
                        peer.rollback.beginRollback(tick);
                        peer.toy.state = save;
                        var again = tick;
                        while (again < peer.rollback.tick) : (again += 1) {
                            var inputs: [rollback_mod.max_players]InputFrame = undefined;
                            peer.rollback.inputsFor(again, &inputs);
                            _ = peer.saves.put(again, peer.toy.state);
                            peer.rollback.recordDigest(again, peer.toy.state);
                            peer.toy.step(again, inputs[0..self.peers.len]);
                            peer.rollback.resimulated();
                        }
                    }
                    try peer.rollback.exchangeDigests();
                } else try peer.drive(self.peers.len);
            }
            try self.pumpFor(17);
        }
        for (self.peers) |*peer| try peer.rollback.update();
        const first = self.peers[0].toy.state;
        for (self.peers[1..]) |*peer| {
            if (peer.toy.state != first) return false;
        }
        return true;
    }
};

test "two peers at 150 ms / 5 % loss roll back and re-simulate to one state, with no desync reported" {
    var table = try Table.init(2, .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 }, null, 3);
    defer table.deinit();
    try table.run(600);
    try expect(try table.settle(600));
    for (table.peers) |*peer| {
        try expect(peer.rollback.desync == null);
        try expect(peer.rollback.stats.digests_compared > 20);
        try expect(peer.rollback.stats.late_frames == 0);
        // Predictions were wrong now and then: that is what rollback is for.
        try expect(peer.rollback.stats.rollbacks > 0);
        try expect(peer.rollback.stats.resimulated > 0);
        try expect(peer.rollback.stats.deepest <= rollback_mod.max_rollback);
        try expect(peer.rollback.stats.delay >= rollback_mod.min_delay);
    }
    std.debug.print("rollback toy: host {d} rollbacks, {d} resimulated, deepest {d}, {d} waits, delay {d}; client {d} rollbacks, {d} waits\n", .{
        table.peers[0].rollback.stats.rollbacks, table.peers[0].rollback.stats.resimulated, table.peers[0].rollback.stats.deepest, table.peers[0].rollback.stats.waits, table.peers[0].rollback.stats.delay,
        table.peers[1].rollback.stats.rollbacks, table.peers[1].rollback.stats.waits,
    });
}

test "the wait rule keeps a peer inside the rollback window when the other stops" {
    var table = try Table.init(2, .{ .latency_ms = 30 }, 2, 5);
    defer table.deinit();
    try table.run(60);
    // The client freezes: the host runs on alone.
    var left: u32 = 60;
    while (left > 0) : (left -= 1) {
        try table.peers[0].drive(2);
        try table.pumpFor(17);
    }
    const host = &table.peers[0].rollback;
    try expect(host.stats.waits > 30);
    // Never more than max_rollback past what the client confirmed.
    try expect(host.tick <= host.minConfirmed() + rollback_mod.max_rollback);
    try expect(host.stats.late_frames == 0);
}

test "a fixed delay is kept; an adaptive one follows the RTT, inside its bounds" {
    try expectEqual(@as(u32, rollback_mod.min_delay), rollback_mod.Rollback.delayForRtt(20, 1));
    try expectEqual(@as(u32, 4), rollback_mod.Rollback.delayForRtt(300, 1));
    try expectEqual(@as(u32, rollback_mod.max_delay), rollback_mod.Rollback.delayForRtt(2000, 1));
    var fixed = try Table.init(2, .{ .latency_ms = 150 }, 3, 7);
    defer fixed.deinit();
    try fixed.run(30);
    try expectEqual(@as(u32, 3), fixed.peers[0].rollback.delay);
    var adaptive = try Table.init(2, .{ .latency_ms = 150 }, null, 7);
    defer adaptive.deinit();
    try adaptive.run(30);
    try expect(adaptive.peers[0].rollback.delay >= 3 and adaptive.peers[0].rollback.delay <= 5);
}

test "a planted divergence is a desync at its digest tick, on both sides" {
    var table = try Table.init(2, .{ .latency_ms = 10 }, 2, 11);
    defer table.deinit();
    try table.run(45);
    table.peers[1].toy.state +%= 1;
    try table.run(90);
    try expect(try table.settle(130) == false);
    for (table.peers) |*peer| {
        const found = peer.rollback.desync orelse return error.NoDesyncReported;
        try expect(found.tick >= 45 and found.tick <= 60);
        try expectEqual(@as(u64, 0), found.tick % 10);
    }
}

test "three peers: every client's frames reach the other through the host, and all roll back to one state" {
    var table = try Table.init(3, .{ .latency_ms = 30, .jitter_ms = 5, .loss_percent = 2 }, null, 17);
    defer table.deinit();
    try table.run(300);
    try expect(try table.settle(300));
    for (table.peers) |*peer| {
        try expect(peer.rollback.desync == null);
        try expect(peer.rollback.stats.digests_compared > 10);
        try expectEqual(@as(u64, 0), peer.rollback.stats.late_frames);
    }
}

test "on a clean link a message carries only the frames the link has not acknowledged, not a fixed twelve" {
    var table = try Table.init(2, .{}, 2, 31);
    defer table.deinit();
    for (table.peers) |*peer| peer.style = .noisy;
    try table.run(240);
    try expect(try table.settle(240));
    for (table.peers) |*peer| {
        try expect(peer.rollback.desync == null);
        std.debug.print("\nrollback, clean link, noisy frames: {d:.1} frames and {d:.1} input bytes a message\n", .{ peer.framesPerMessage(), peer.inputBytesPerMessage() });
        // Every frame is new and incompressible (about 23 bytes); twelve of
        // them were 250 bytes a message.
        try expect(peer.inputBytesPerMessage() <= 100);
        try expect(peer.framesPerMessage() <= 4);
    }
}

test "a held key costs a few bytes a message across a 150 ms link, where twelve frames were 250" {
    var table = try Table.init(2, .{ .latency_ms = 150, .jitter_ms = 20 }, null, 32);
    defer table.deinit();
    for (table.peers) |*peer| peer.style = .held;
    try table.run(300);
    try expect(try table.settle(300));
    for (table.peers) |*peer| {
        try expect(peer.rollback.desync == null);
        std.debug.print("\nrollback, held key at 150 ms: {d:.1} frames and {d:.1} input bytes a message\n", .{ peer.framesPerMessage(), peer.inputBytesPerMessage() });
        try expect(peer.inputBytesPerMessage() <= 24);
    }
}

/// Two peers at 20 ms with a twelve-tick delay, then `frames` frames with
/// every datagram lost both ways, then 240 clean ones: the game goes on and
/// both sides settle to one state.
fn burst(frames: u32) !void {
    var table = try Table.init(2, .{ .latency_ms = 20 }, 12, 33);
    defer table.deinit();
    try table.run(120);
    const before = table.peers[0].rollback.tick;
    table.network.conditions.loss_percent = 100;
    try table.run(frames);
    table.network.conditions.loss_percent = 0;
    try table.run(240);
    for (table.peers) |*peer| {
        std.debug.print("\nrollback burst of {d} frames: slot {d} at tick {d} before it, {d} after {d} more frames ({d} waits, {d} rollbacks)\n", .{ frames, peer.rollback.local_slot, before, peer.rollback.tick, frames + 240, peer.rollback.stats.waits, peer.rollback.stats.rollbacks });
        // The burst cost its length in waits, then the game went on.
        try expect(peer.rollback.tick >= before + 200);
    }
    const ticks = @min(table.peers[0].rollback.tick, table.peers[1].rollback.tick);
    try expect(try table.settle(ticks));
    for (table.peers) |*peer| {
        try expect(peer.rollback.desync == null);
        try expectEqual(@as(u64, 0), peer.rollback.stats.late_frames);
    }
}

test "a burst of loss longer than any message's window is recovered from, with no divergence" {
    // A delay of twelve ticks: with a fixed window of the last twelve frames
    // a frame lost in a burst slid out of every later message, and both
    // sides waited for it forever (the wait rule stops each eight ticks past
    // what it has confirmed). 40 frames is about 0.7 s.
    try burst(40);
}

test "a burst of four seconds, just inside the session's timeout, is recovered from too" {
    try burst(240);
}

test "a frame goes out in the frame it is made: across a 20 ms link the other side holds it 21 ms later" {
    var table = try Table.init(2, .{ .latency_ms = 20 }, 2, 13);
    defer table.deinit();
    try table.run(30);
    const host = &table.peers[0];
    const client = &table.peers[1];
    var press: u32 = 1;
    while (press <= 12) : (press += 1) {
        host.forced = .{ .buttons = press << 4 };
        const target = host.rollback.tick + host.rollback.delay;
        try expectEqual(target, host.rollback.local_filled);
        try host.drive(2);
        try table.pumpFor(21);
        try client.rollback.update();
        const arrived = client.rollback.store.get(0, target) orelse return error.FrameNotHere;
        try expect(arrived[0].eql(host.forced.?));
        try client.drive(2);
    }
}
