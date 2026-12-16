//! **Lockstep** (docs/NETWORKING.md → "Lockstep"): every peer sends the frame
//! it is pressing for tick `T + delay`, and tick `T` is simulated only when
//! every slot's frame for it has arrived. Nothing is predicted and nothing is
//! rewound, so the simulation is the same on every machine by construction;
//! the price is that a late frame **stalls** everyone (`Stats.stalls`), which
//! is why the delay is chosen to cover the latency.
//!
//! Frames go **unreliable, repeated until acknowledged** (`input_links.zig`,
//! shared with rollback; the message is `input_wire.zig`): every input
//! message carries this side's acks — for every slot, the first tick it does
//! not hold yet — and, for each slot the link needs from this side, every
//! frame from that link's own ack on (at most `max_window`), run-length and
//! delta coded. A lost datagram costs nothing, a frame stops being sent once
//! the link says it has it, and a burst of loss of any length is recovered
//! from. Star topology: the host re-encodes every other slot for each client
//! from that client's acks. Messages go out from `update`, after what arrived
//! is taken, so a client's frame is passed on in the frame it reached the host.
//!
//! **Digests**: every `digest_interval` ticks each peer broadcasts the state
//! digest at the start of that tick (reliably); a peer that holds another
//! number for the same tick has found a **desync**, reported with the first
//! tick whose digests differ — the first useful fact about the bug.
//!
//! This file owns no Session: the driver (`sim_harness.zig`, the live host)
//! captures the local frame, calls `takeInputs`, applies them
//! (`Session.setNetworkInputs`) and steps; this is the bookkeeping between.
const std = @import("std");
const input_frame_mod = @import("input_frame.zig");
const input_wire = @import("input_wire.zig");
const input_links = @import("input_links.zig");
const session_mod = @import("session.zig");

const Allocator = std.mem.Allocator;
const InputFrame = input_frame_mod.InputFrame;
const NetSession = session_mod.NetSession;

/// Player slots a session has.
pub const max_players: usize = input_links.max_players;
/// Ticks of frames kept per slot.
pub const ring: usize = input_links.ring;
/// Frames of one slot one message repeats at most: the link's ack lags a
/// round trip, so in play a message carries about a round trip of frames;
/// this caps it at the start of a match and after a burst of loss.
pub const max_window: usize = 32;
/// Digest records kept per side.
pub const digest_ring: usize = 64;
/// The default: a state digest every second.
pub const default_digest_interval: u32 = 60;

/// Two peers disagree about the state at the start of `tick`.
pub const Desync = struct {
    tick: u64,
    mine: u64,
    theirs: u64,
    peer: u8,
};

pub const Stats = struct {
    /// Ticks handed out by `takeInputs`.
    ticks: u64 = 0,
    /// Calls of `takeInputs` that had to wait for a frame.
    stalls: u64 = 0,
    /// Digest pairs compared (mine and a peer's, same tick).
    digests_compared: u64 = 0,
    input_messages_sent: u64 = 0,
    input_messages_received: u64 = 0,
    /// Frames the input messages carried, every link together (a frame
    /// repeated until acknowledged counts each time).
    frames_sent: u64 = 0,
    /// Frames that arrived for a tick already simulated or past the ring.
    frames_dropped: u64 = 0,
    /// Input messages refused by `input_wire.decode`.
    malformed: u64 = 0,
};

const DigestRecord = struct {
    tick: u64 = 0,
    value: u64 = 0,
    set: bool = false,
    peer: u8 = 0,
};

/// The frame store one sync model keeps per slot (`input_links.zig`).
pub const FrameStore = input_links.FrameStore;

pub const Lockstep = struct {
    allocator: Allocator,
    session: *NetSession,
    local_slot: u8,
    /// Slots in the game, 1 … `players`.
    players: u8,
    /// Ticks between a frame's capture and the tick it is for.
    delay: u32,
    digest_interval: u32,
    /// The next tick to simulate.
    tick: u64 = 0,
    store: FrameStore = .{},
    /// The local frames have been filled through this tick (exclusive).
    local_filled: u64 = 0,
    /// A local frame was submitted since the last send: the next `update`
    /// puts the input messages on the wire.
    send_due: bool = false,
    /// What each link has acknowledged.
    links: input_links.Links = .{},
    local_digests: [digest_ring]DigestRecord = @splat(.{}),
    remote_digests: [digest_ring]DigestRecord = @splat(.{}),
    desync: ?Desync = null,
    stats: Stats = .{},

    /// `delay` ticks: the first `delay` ticks run on empty frames everyone
    /// agrees on, so the game starts at once.
    pub fn init(allocator: Allocator, session: *NetSession, local_slot: u8, players: u8, delay: u32, digest_interval: u32) Lockstep {
        const cap: u8 = @intCast(max_players);
        const clamped_slot: u8 = std.math.clamp(local_slot, 1, cap);
        const clamped_players: u8 = @max(clamped_slot, std.math.clamp(players, 1, cap));
        const clamped_delay: u32 = @min(delay, @as(u32, ring / 2));
        var self = Lockstep{
            .allocator = allocator,
            .session = session,
            .local_slot = clamped_slot,
            .players = clamped_players,
            .delay = clamped_delay,
            .digest_interval = if (digest_interval == 0) default_digest_interval else digest_interval,
        };
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) {
            var tick: u64 = 0;
            while (tick < clamped_delay) : (tick += 1) self.store.put(slot, tick, &.{});
        }
        self.local_filled = clamped_delay;
        return self;
    }

    /// **Frames of `shape`** (the match's map), before the first tick: the
    /// store and the messages make room for its pages, and the `delay` empty
    /// frames are kept again.
    pub fn widen(self: *Lockstep, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        std.debug.assert(self.tick == 0);
        try self.store.widen(self.allocator, shape.pages());
        try self.links.widen(self.allocator, shape);
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) {
            var tick: u64 = 0;
            while (tick < self.local_filled) : (tick += 1) self.store.put(slot, tick, &.{});
        }
    }

    pub fn deinit(self: *Lockstep) void {
        self.store.deinit();
        self.links.deinit();
        self.* = undefined;
    }

    /// The delay a link needs: one way plus its jitter, in whole ticks, times
    /// the hops a frame crosses (one between two peers; two with three or
    /// more, because a client's frame reaches the other clients through the
    /// host), plus one for the frame to be captured — never below `minimum`.
    pub fn delayFor(latency_ms: u32, jitter_ms: u32, hops: u32, minimum: u32) u32 {
        return delayForRate(latency_ms, jitter_ms, hops, minimum, 1);
    }

    /// `delayFor` in ticks of `steps_per_tick` fixed steps (2 at 30 Hz): the
    /// same wire in half as many ticks, rounded up.
    pub fn delayForRate(latency_ms: u32, jitter_ms: u32, hops: u32, minimum: u32, steps_per_tick: u32) u32 {
        const one_way_us: u64 = (@as(u64, latency_ms) + jitter_ms) * std.time.us_per_ms * @max(hops, 1);
        const tick_length_us: u64 = session_mod.tick_us * @max(steps_per_tick, 1);
        const ticks: u32 = @intCast((one_way_us + tick_length_us - 1) / tick_length_us);
        return @max(minimum, ticks + 1);
    }

    /// Hops a frame crosses in a session of `players`: one link between two
    /// peers, two through the host with more.
    pub fn hopsFor(players: u8) u32 {
        return if (players <= 2) 1 else 2;
    }

    /// **What this slot is pressing now**, for tick `tick + delay`; the next
    /// `update` puts it on the wire.
    pub fn submitLocal(self: *Lockstep, frame: []const InputFrame) session_mod.Error!void {
        const target = self.tick + self.delay;
        const slot: usize = self.local_slot - 1;
        // A tick this side has not filled yet (a wait frame filled none) gets
        // the frame now; ticks already sent are never rewritten.
        while (self.local_filled <= target) : (self.local_filled += 1) {
            self.store.put(slot, self.local_filled, frame);
        }
        self.send_due = true;
    }

    /// Take what the session delivered — frames into the store, each link's
    /// acks noted, digests compared (the host passes a client's on) — then,
    /// when a local frame was submitted since the last send, put on every
    /// link the frames it has not acknowledged.
    pub fn update(self: *Lockstep) session_mod.Error!void {
        while (self.session.nextMessage()) |message| {
            if (self.session.role == .client and message.peer != 1) continue;
            switch (message.kind) {
                .input => self.acceptFrames(message.peer, message.slot, message.bytes),
                .digest => {
                    if (self.session.role == .host and (message.bytes.len != 17 or message.bytes[0] != message.slot)) continue;
                    self.acceptDigest(message.peer, message.bytes);
                    if (self.session.role == .host) {
                        self.session.relay(message.peer, .digest, message.bytes, true) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {},
                        };
                    }
                },
                else => {},
            }
        }
        if (!self.send_due) return;
        self.send_due = false;
        for (self.session.peers.items) |*peer| {
            if (!peer.joined) continue;
            try self.sendTo(peer.id, peer.slot);
        }
    }

    /// The first tick of `slot` (0-based) this side does not hold, counting
    /// from the next tick to simulate: what its acks say.
    pub fn heldUntil(self: *const Lockstep, slot: usize) u64 {
        var tick = self.tick;
        while (tick < self.tick + ring and self.store.has(slot, tick)) tick += 1;
        return tick;
    }

    /// One input message to peer `id` (in slot `link_slot`): this side's
    /// acks, and every slot this side owes that link from the link's ack on
    /// (`input_links.Links.sendTo`).
    fn sendTo(self: *Lockstep, id: u8, link_slot: u8) session_mod.Error!void {
        var held: [max_players]u64 = undefined;
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) held[slot] = self.heldUntil(slot);
        const frames = try self.links.sendTo(self.session, &self.store, .{
            .peer = id,
            .link_slot = link_slot,
            .local_slot = self.local_slot,
            .role = self.session.role,
            .players = self.players,
            .base = self.tick,
            .held = held[0..self.players],
            .window = max_window,
        }) orelse return;
        self.stats.input_messages_sent += 1;
        self.stats.frames_sent += frames;
    }

    /// An input message from peer `peer`: its acks noted for its link, its
    /// frames into the store (slots of the game but this side's own).
    fn acceptFrames(self: *Lockstep, peer: u8, sender_slot: u8, bytes: []const u8) void {
        const message = self.links.accept(peer, bytes, self.players) orelse {
            self.stats.malformed += 1;
            return;
        };
        self.stats.input_messages_received += 1;
        for (message.blockSlice(), 0..) |*block, block_index| {
            if (block.slot > self.players or block.slot == self.local_slot) continue;
            if (self.session.role == .host and block.slot != sender_slot) continue;
            const slot: usize = block.slot - 1;
            for (0..block.count) |index| {
                const frame = message.frame(block_index, index);
                const tick = block.first + index;
                if (tick < self.tick or tick >= self.tick + ring) {
                    if (!self.store.has(slot, tick)) self.stats.frames_dropped += 1;
                    continue;
                }
                if (!self.store.has(slot, tick)) self.store.put(slot, tick, frame);
            }
        }
    }

    /// Whether every slot's frame for the next tick is here.
    pub fn ready(self: *const Lockstep) bool {
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) {
            if (!self.store.has(slot, self.tick)) return false;
        }
        return true;
    }

    /// **The frames for the next tick**, one per slot from 1 (each the
    /// store's pages, one after another), and the tick advances. False —
    /// and a stall — when a frame is still on its way.
    pub fn takeInputs(self: *Lockstep, out: []InputFrame) bool {
        if (!self.ready()) {
            self.stats.stalls += 1;
            return false;
        }
        var slot: usize = 0;
        const pages = self.store.pages();
        while (slot < self.players) : (slot += 1) @memcpy(out[slot * pages ..][0..pages], self.store.get(slot, self.tick).?);
        self.tick += 1;
        self.stats.ticks += 1;
        return true;
    }

    /// **The digest at the start of `tick`**: on an interval tick it is
    /// recorded, sent to every peer and compared with what they sent.
    pub fn noteDigest(self: *Lockstep, tick: u64, value: u64) session_mod.Error!void {
        if (tick % self.digest_interval != 0) return;
        const index: usize = @intCast((tick / self.digest_interval) % digest_ring);
        self.local_digests[index] = .{ .tick = tick, .value = value, .set = true, .peer = self.local_slot };
        var body: [17]u8 = undefined;
        body[0] = self.local_slot;
        std.mem.writeInt(u64, body[1..9], tick, .little);
        std.mem.writeInt(u64, body[9..17], value, .little);
        try self.session.broadcast(.digest, &body, true);
        self.compare(index);
    }

    fn acceptDigest(self: *Lockstep, peer: u8, bytes: []const u8) void {
        if (bytes.len < 17) return;
        const tick = std.mem.readInt(u64, bytes[1..9], .little);
        const value = std.mem.readInt(u64, bytes[9..17], .little);
        if (tick % self.digest_interval != 0) return;
        const index: usize = @intCast((tick / self.digest_interval) % digest_ring);
        // A second peer's digest for the same tick replaces the first; one
        // disagreement is enough to find.
        self.remote_digests[index] = .{ .tick = tick, .value = value, .set = true, .peer = peer };
        self.compare(index);
    }

    fn compare(self: *Lockstep, index: usize) void {
        const mine = self.local_digests[index];
        const theirs = self.remote_digests[index];
        if (!mine.set or !theirs.set or mine.tick != theirs.tick) return;
        self.stats.digests_compared += 1;
        if (mine.value != theirs.value and self.desync == null) {
            self.desync = .{ .tick = mine.tick, .mine = mine.value, .theirs = theirs.value, .peer = theirs.peer };
        }
    }
};

test {
    _ = @import("lockstep_tests.zig");
}
