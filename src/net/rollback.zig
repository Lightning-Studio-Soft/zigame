//! **Rollback** (docs/NETWORKING.md → "Rollback"): the local frame is applied
//! at once (after a small, adaptive delay), a remote slot whose frame has not
//! arrived is **predicted** to keep pressing what it last pressed, and every
//! tick's state is saved before it runs. When a remote frame arrives and is
//! not what was guessed, the driver **rolls back** to the saved state of the
//! first mispredicted tick and re-simulates up to the present with the truth
//! — at most `max_rollback` ticks; a frame older than that cannot be waited
//! for, which is what the wait frames are for.
//!
//! **Waits (frame advantage)**: a peer never runs more than `max_rollback`
//! ticks past the oldest tick it has not yet confirmed from every slot, so
//! the truth is always still restorable when it lands; both sides hold to
//! the same rule, so neither drifts away from the other.
//!
//! **Digests**: a tick is *confirmed* once every slot's frame for every tick
//! before it is known and no rollback below it is pending. Every
//! `digest_interval` confirmed ticks the digest at that tick's start (taken
//! with the save) goes to every peer reliably; a peer holding another number
//! has found a desync, reported with the tick.
//!
//! **The wire** is lockstep's (`input_links.zig`, `input_wire.zig`, protocol
//! 3): unreliable input messages, each carrying this side's acks — for every
//! slot, the first tick it has not confirmed — and, for each slot the link
//! needs from this side, every frame from that link's own ack on, run-length
//! and delta coded, **repeated until acknowledged**. What rollback keeps of
//! its own: a message goes out in the frame its frame is made (input latency
//! is the game: nothing is batched), its base is its oldest ack (a slot it
//! predicts is held below the tick it runs), and a message may repeat up to
//! `max_window` frames of a slot, a round trip at rollback's widest delay. In
//! the star the host re-encodes every other slot for each client from that
//! client's acks. Until 2026-10-03 every message was the last twelve 20-byte
//! frames of one slot, relayed verbatim — about 16.9 KB/s a peer whatever was
//! pressed, and a frame that slid out of the twelve during a burst of loss
//! was never sent again, so with a delay past four ticks both sides waited
//! for it forever (`rollback_tests.zig` → "a burst of loss…").
//!
//! This file owns no Session and takes no snapshot: the driver
//! (`sim_harness.zig`, the live host) captures `StateSnapshot`s, keeps them
//! in a `SaveRing`, and asks `plan` what to do this frame.
const std = @import("std");
const input_frame_mod = @import("input_frame.zig");
const input_wire = @import("input_wire.zig");
const input_links = @import("input_links.zig");
const session_mod = @import("session.zig");
const lockstep_mod = @import("lockstep.zig");

const Allocator = std.mem.Allocator;
const InputFrame = input_frame_mod.InputFrame;
const NetSession = session_mod.NetSession;
const FrameStore = input_links.FrameStore;

pub const max_players: usize = input_links.max_players;
pub const ring: usize = input_links.ring;
/// Frames of one slot one input message repeats at most. A link's ack lags a
/// round trip, so in play a message carries about a round trip of frames —
/// at rollback's widest delay (`max_delay`, a one-way trip of about 280 ms)
/// that is past lockstep's 32, and a frame left out waits a round trip more.
pub const max_window: usize = input_wire.max_block_frames;
/// Ticks a rollback may go back.
pub const max_rollback: u32 = 8;
/// Bounds on the adaptive input delay, in ticks.
pub const min_delay: u32 = 1;
pub const max_delay: u32 = 12;
/// Digest records kept per side.
pub const digest_ring: usize = 256;

pub const Desync = lockstep_mod.Desync;

/// What the driver should do this frame, in this order.
pub const Plan = struct {
    /// Restore the save of this tick and re-simulate to the present first.
    rollback_to: ?u64 = null,
    /// Do not run a tick this frame: a peer is too far behind.
    wait: bool = false,
};

pub const Stats = struct {
    /// Ticks run (re-simulated ones not counted).
    ticks: u64 = 0,
    rollbacks: u64 = 0,
    /// Ticks run again after a misprediction.
    resimulated: u64 = 0,
    /// The deepest rollback so far, in ticks.
    deepest: u32 = 0,
    /// Ticks run with at least one slot predicted.
    predicted: u64 = 0,
    /// Frames the driver skipped a tick on.
    waits: u64 = 0,
    digests_compared: u64 = 0,
    /// Input messages sent, one per link (a client has one, the host one
    /// per client).
    input_messages_sent: u64 = 0,
    input_messages_received: u64 = 0,
    /// Frames the input messages carried, every link together (a frame
    /// repeated until acknowledged counts each time).
    frames_sent: u64 = 0,
    /// Input messages refused by `input_wire.decode`.
    malformed: u64 = 0,
    /// A remote frame arrived for a tick no save could reach: unrecoverable.
    late_frames: u64 = 0,
    /// The current delay, in ticks.
    delay: u32 = 0,
};

const DigestRecord = struct {
    tick: u64 = 0,
    value: u64 = 0,
    set: bool = false,
    peer: u8 = 0,
    /// Local only: already sent to the peers.
    sent: bool = false,
};

pub const Rollback = struct {
    allocator: Allocator,
    session: *NetSession,
    local_slot: u8,
    players: u8,
    delay: u32,
    /// Follow the link's RTT (`refreshDelay`), or keep `delay` as given.
    adaptive: bool,
    digest_interval: u32,
    /// The next tick to simulate.
    tick: u64 = 0,
    store: FrameStore = .{},
    /// The frame applied at each tick on the current timeline (predicted or
    /// known), to notice a misprediction when the truth lands.
    used: FrameStore = .{},
    /// The local frames are filled through this tick (exclusive).
    local_filled: u64 = 0,
    /// Per slot, the first tick whose frame is not known (everything below is).
    confirmed_through: [max_players]u64 = @splat(0),
    /// The earliest tick whose frame turned out not to be what was used.
    pending_rollback: ?u64 = null,
    /// A local frame was submitted since the last send: `update` puts the
    /// input messages on the wire once it has taken what arrived.
    send_due: bool = false,
    /// What each link has acknowledged.
    links: input_links.Links = .{},
    local_digests: [digest_ring]DigestRecord = @splat(.{}),
    remote_digests: [digest_ring]DigestRecord = @splat(.{}),
    /// Digests through this tick have been sent (exclusive).
    digests_sent_through: u64 = 0,
    desync: ?Desync = null,
    stats: Stats = .{},

    pub fn init(allocator: Allocator, session: *NetSession, local_slot: u8, players: u8, delay: ?u32, digest_interval: u32) Rollback {
        const cap: u8 = @intCast(max_players);
        const clamped_slot: u8 = std.math.clamp(local_slot, 1, cap);
        const clamped_players: u8 = @max(clamped_slot, std.math.clamp(players, 1, cap));
        var self = Rollback{
            .allocator = allocator,
            .session = session,
            .local_slot = clamped_slot,
            .players = clamped_players,
            .delay = std.math.clamp(delay orelse 2, min_delay, max_delay),
            .adaptive = delay == null,
            .digest_interval = if (digest_interval == 0) lockstep_mod.default_digest_interval else digest_interval,
        };
        self.stats.delay = self.delay;
        // The first `delay` ticks of every slot are empty frames all agree on.
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) {
            var tick: u64 = 0;
            while (tick < self.delay) : (tick += 1) self.store.put(slot, tick, &.{});
            self.confirmed_through[slot] = self.delay;
        }
        self.local_filled = self.delay;
        return self;
    }

    /// **Frames of `shape`** (the match's map), before the first tick: the
    /// stores and the messages make room for its pages, and the `delay`
    /// empty frames are kept again.
    pub fn widen(self: *Rollback, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        std.debug.assert(self.tick == 0);
        try self.store.widen(self.allocator, shape.pages());
        try self.used.widen(self.allocator, shape.pages());
        try self.links.widen(self.allocator, shape);
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) {
            var tick: u64 = 0;
            while (tick < self.confirmed_through[slot]) : (tick += 1) self.store.put(slot, tick, &.{});
        }
    }

    pub fn deinit(self: *Rollback) void {
        self.store.deinit();
        self.used.deinit();
        self.links.deinit();
        self.* = undefined;
    }

    /// **The delay a link wants**: the one-way trip in ticks, less what a
    /// rollback can absorb, plus a margin for jitter — so a remote frame
    /// usually lands inside the rollback window and a wait is rare.
    pub fn delayForRtt(rtt_ms: f32, hops: u32) u32 {
        const one_way_ticks: f32 = rtt_ms / 2 * 1000 / @as(f32, @floatFromInt(session_mod.tick_us)) * @as(f32, @floatFromInt(@max(hops, 1)));
        const wanted: i64 = @as(i64, @intFromFloat(@ceil(one_way_ticks))) - max_rollback + 3;
        return @intCast(std.math.clamp(wanted, min_delay, max_delay));
    }

    /// Follow the session's measured RTT (adaptive sessions only). A larger
    /// delay takes effect on the ticks not yet filled; a smaller one never
    /// rewrites a frame already sent.
    pub fn refreshDelay(self: *Rollback) void {
        if (!self.adaptive) return;
        const rtt = self.session.worstRttMs();
        if (rtt <= 0) return;
        self.delay = delayForRtt(rtt, lockstep_mod.Lockstep.hopsFor(self.players));
        self.stats.delay = self.delay;
    }

    /// **What this slot is pressing now**, for tick `tick + delay`. Ticks not
    /// filled yet (the delay grew, a wait frame) take this frame too. The
    /// `update` of the same frame puts it on the wire.
    pub fn submitLocal(self: *Rollback, frame: []const InputFrame) session_mod.Error!void {
        const slot: usize = self.local_slot - 1;
        const target = self.tick + self.delay;
        while (self.local_filled <= target) : (self.local_filled += 1) self.store.put(slot, self.local_filled, frame);
        self.confirmed_through[slot] = @max(self.confirmed_through[slot], self.local_filled);
        self.send_due = true;
    }

    /// Take what the session delivered — remote frames into the store (a
    /// misprediction noted), each link's acks, digests compared (the host
    /// passes a client's on) — then, when a local frame was submitted since
    /// the last send, put on every link the frames it has not acknowledged.
    /// Taking first means the host passes a client's frame on in the frame
    /// it arrived, and every ack sent is the freshest.
    pub fn update(self: *Rollback) session_mod.Error!void {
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
        if (self.send_due) {
            self.send_due = false;
            for (self.session.peers.items) |*peer| {
                if (!peer.joined) continue;
                try self.sendTo(peer.id, peer.slot);
            }
        }
        self.refreshDelay();
    }

    /// One input message to peer `id` (in slot `link_slot`): this side's
    /// acks — every slot's first unconfirmed tick, written against the
    /// oldest of them — and every slot this side owes that link from the
    /// link's ack on (`input_links.Links.sendTo`).
    fn sendTo(self: *Rollback, id: u8, link_slot: u8) session_mod.Error!void {
        const frames = try self.links.sendTo(self.session, &self.store, .{
            .peer = id,
            .link_slot = link_slot,
            .local_slot = self.local_slot,
            .role = self.session.role,
            .players = self.players,
            .base = self.minConfirmed(),
            .held = self.confirmed_through[0..self.players],
            .window = max_window,
        }) orelse return;
        self.stats.input_messages_sent += 1;
        self.stats.frames_sent += frames;
    }

    /// An input message from peer `peer`: its acks noted for its link, its
    /// frames into the store (slots of the game but this side's own), each
    /// slot's confirmation moved as far as it goes.
    fn acceptFrames(self: *Rollback, peer: u8, sender_slot: u8, bytes: []const u8) void {
        const message = self.links.accept(peer, bytes, self.players) orelse {
            self.stats.malformed += 1;
            return;
        };
        self.stats.input_messages_received += 1;
        for (message.blockSlice(), 0..) |*block, block_index| {
            if (block.slot > self.players or block.slot == self.local_slot) continue;
            if (self.session.role == .host and block.slot != sender_slot) continue;
            const slot: usize = block.slot - 1;
            for (0..block.count) |index| self.takeFrame(slot, block.first + index, message.frame(block_index, index));
            // Confirmed through: the first unknown tick, moved as far as it goes.
            while (self.store.has(slot, self.confirmed_through[slot])) self.confirmed_through[slot] += 1;
        }
    }

    /// One remote frame: kept if it is new and inside the ring; when its tick
    /// already ran on a guess that was wrong, a rollback to it is pending.
    fn takeFrame(self: *Rollback, slot: usize, tick: u64, frame: []const InputFrame) void {
        if (self.store.has(slot, tick)) return;
        if (tick >= self.tick + ring) return;
        if (tick + ring <= self.tick) return;
        self.store.put(slot, tick, frame);
        if (tick >= self.tick) return;
        // Already simulated: was the guess right?
        const right = if (self.used.get(slot, tick)) |guessed| input_frame_mod.eqlPages(guessed, frame) else input_frame_mod.isEmptyPages(frame);
        if (right) return;
        if (tick + max_rollback < self.tick) {
            self.stats.late_frames += 1;
        } else if (self.pending_rollback == null or tick < self.pending_rollback.?) {
            self.pending_rollback = tick;
        }
    }

    /// The oldest tick some slot has not confirmed yet.
    pub fn minConfirmed(self: *const Rollback) u64 {
        var least: u64 = std.math.maxInt(u64);
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) least = @min(least, self.confirmed_through[slot]);
        return least;
    }

    /// **What to do this frame**: roll back first if a guess was wrong; wait
    /// when running another tick would put the oldest unconfirmed tick out
    /// of the rollback window.
    pub fn plan(self: *Rollback) Plan {
        var result = Plan{};
        if (self.pending_rollback) |tick| {
            result.rollback_to = tick;
        }
        if (self.tick >= self.minConfirmed() + max_rollback) result.wait = true;
        return result;
    }

    /// The driver rolled back to `tick` and is about to re-simulate.
    pub fn beginRollback(self: *Rollback, tick: u64) void {
        const depth: u32 = @intCast(self.tick - tick);
        self.stats.rollbacks += 1;
        self.stats.deepest = @max(self.stats.deepest, depth);
        self.pending_rollback = null;
    }

    /// The driver skipped a tick this frame.
    pub fn noteWait(self: *Rollback) void {
        self.stats.waits += 1;
    }

    /// **The frames for tick `tick`**, one per slot from 1 (each the store's
    /// pages, one after another): the known frame, or the slot's newest
    /// known one before it as the guess. Records what was used, so the truth
    /// can be checked against it later.
    pub fn inputsFor(self: *Rollback, tick: u64, out: []InputFrame) void {
        var predicted = false;
        const pages = self.store.pages();
        var slot: usize = 0;
        while (slot < self.players) : (slot += 1) {
            const into = out[slot * pages ..][0..pages];
            if (self.store.get(slot, tick)) |frame| {
                @memcpy(into, frame);
            } else {
                if (self.store.latestUpTo(slot, tick)) |guess| @memcpy(into, guess) else @memset(into, .{});
                predicted = true;
            }
            self.used.put(slot, tick, into);
        }
        if (predicted and tick == self.tick) self.stats.predicted += 1;
    }

    /// The driver simulated `tick` for the first time.
    pub fn advanced(self: *Rollback) void {
        self.tick += 1;
        self.stats.ticks += 1;
    }

    /// The driver re-simulated one tick.
    pub fn resimulated(self: *Rollback) void {
        self.stats.resimulated += 1;
    }

    /// **The digest at the start of `tick`**, from the save the driver just
    /// took (a re-simulation records it again). Sent once the tick is
    /// confirmed (`exchangeDigests`).
    pub fn recordDigest(self: *Rollback, tick: u64, value: u64) void {
        if (tick % self.digest_interval != 0) return;
        const index: usize = @intCast((tick / self.digest_interval) % digest_ring);
        const record = &self.local_digests[index];
        if (record.set and record.tick == tick and record.sent) return; // final already
        record.* = .{ .tick = tick, .value = value, .set = true, .peer = self.local_slot };
    }

    /// Send every recorded digest whose tick is confirmed and not yet sent,
    /// comparing each with a peer's. Call after any rollback of the frame.
    pub fn exchangeDigests(self: *Rollback) session_mod.Error!void {
        const confirmed = self.minConfirmed();
        if (self.pending_rollback != null) return;
        var tick = (self.digests_sent_through + self.digest_interval - 1) / self.digest_interval * self.digest_interval;
        while (tick <= confirmed and tick < self.tick) : (tick += self.digest_interval) {
            const index: usize = @intCast((tick / self.digest_interval) % digest_ring);
            const record = &self.local_digests[index];
            if (!record.set or record.tick != tick) break;
            var body: [17]u8 = undefined;
            body[0] = self.local_slot;
            std.mem.writeInt(u64, body[1..9], tick, .little);
            std.mem.writeInt(u64, body[9..17], record.value, .little);
            try self.session.broadcast(.digest, &body, true);
            record.sent = true;
            self.digests_sent_through = tick + 1;
            self.compare(index);
        }
    }

    fn acceptDigest(self: *Rollback, peer: u8, bytes: []const u8) void {
        if (bytes.len < 17) return;
        const tick = std.mem.readInt(u64, bytes[1..9], .little);
        const value = std.mem.readInt(u64, bytes[9..17], .little);
        if (tick % self.digest_interval != 0) return;
        const index: usize = @intCast((tick / self.digest_interval) % digest_ring);
        self.remote_digests[index] = .{ .tick = tick, .value = value, .set = true, .peer = peer };
        self.compare(index);
    }

    fn compare(self: *Rollback, index: usize) void {
        const mine = self.local_digests[index];
        const theirs = self.remote_digests[index];
        if (!mine.set or !mine.sent or !theirs.set or mine.tick != theirs.tick) return;
        self.stats.digests_compared += 1;
        if (mine.value != theirs.value and self.desync == null) {
            self.desync = .{ .tick = mine.tick, .mine = mine.value, .theirs = theirs.value, .peer = theirs.peer };
        }
    }
};

/// **The saves a rollback restores from**: one per tick for the last
/// `max_rollback + 1` ticks, whatever the save is (the harness keeps
/// `*StateSnapshot`s; a test keeps numbers).
pub fn SaveRing(comptime Save: type) type {
    return struct {
        const Self = @This();
        pub const len: usize = max_rollback + 1;

        saves: [len]?Save = @splat(null),
        ticks: [len]u64 = @splat(0),

        /// Keep `save` as the state at the start of `tick`; answers the save
        /// it replaced, for the caller to free.
        pub fn put(self: *Self, tick: u64, save: Save) ?Save {
            const index: usize = @intCast(tick % len);
            const old = self.saves[index];
            self.saves[index] = save;
            self.ticks[index] = tick;
            return old;
        }

        pub fn get(self: *const Self, tick: u64) ?Save {
            const index: usize = @intCast(tick % len);
            if (self.ticks[index] != tick) return null;
            return self.saves[index];
        }

        /// Every save still held (to free them).
        pub fn all(self: *Self) []?Save {
            return &self.saves;
        }
    };
}

test {
    _ = @import("rollback_tests.zig");
    _ = @import("rollback_silence_tests.zig");
    _ = @import("rollback_sound_tests.zig");
    _ = @import("rollback_story_tests.zig");
    _ = @import("rollback_physics_tests.zig");
}
