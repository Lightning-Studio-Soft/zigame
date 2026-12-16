//! **The input links** (docs/NETWORKING.md → "The input message"): the half of
//! the input wire lockstep and rollback share. Every peer this side sends
//! input messages to is a **link** that says, in every message it sends back,
//! how far it holds every slot's frames (its acks). A message to it carries
//! this side's own acks and, for each slot this side owes that link, every
//! frame from the link's ack on — **repeated until acknowledged**, run-length
//! and delta coded (`input_wire.zig`). A lost datagram costs nothing (the
//! next message repeats what it carried), a frame stops crossing the wire
//! once the link has it, and a burst of loss of any length is recovered from,
//! because a sender always restarts at the link's ack.
//!
//! Star topology (`session.zig`): a client owes the host its own slot; the
//! host owes each client every other slot it holds — its own and the other
//! clients' — from THAT client's acks, re-encoded rather than relayed
//! verbatim, so a frame lost between the host and one client is resent by
//! the host alone.
//!
//! What "held" means is the model's: lockstep holds every frame below the
//! tick it runs (it cannot run without them); rollback holds the frames it
//! has confirmed — every one below a slot's first unknown tick — and predicts
//! past them. Each model works out its acks and hands them in; the links,
//! the message and the store are the same code.
const std = @import("std");
const input_frame_mod = @import("input_frame.zig");
const input_wire = @import("input_wire.zig");
const channel_mod = @import("channel.zig");
const session_mod = @import("session.zig");

const InputFrame = input_frame_mod.InputFrame;
const NetSession = session_mod.NetSession;
const Allocator = std.mem.Allocator;

/// Player slots lockstep and rollback carry: the input message speaks of
/// eight (`input_wire.max_slots`), fewer than a session's sixteen
/// (`session.max_peers`, state sync's), so their hosts admit eight at most
/// (`net_ops.host`, `Live.host`, `sim_harness.run`).
pub const max_players: usize = input_wire.max_slots;
/// Ticks of frames kept per slot.
pub const ring: usize = 256;

/// The frame store one sync model keeps per slot: a ring of frames by tick,
/// each as many pages as the match's map needs (`input_frame.Shape`): in
/// place for one, on the heap past it (`widen`, at the match's start).
pub const FrameStore = struct {
    frames: input_frame_mod.Frames(max_players * ring) = .{},
    /// `tick + 1` of the frame in each ring slot; 0 is unknown.
    known: [max_players][ring]u64 = @splat(@splat(0)),

    /// Room for frames of `page_count` pages, every one unknown.
    pub fn widen(self: *FrameStore, allocator: Allocator, page_count: usize) error{OutOfMemory}!void {
        try self.frames.widen(allocator, page_count);
        self.known = @splat(@splat(0));
    }

    pub fn deinit(self: *FrameStore) void {
        self.frames.deinit();
    }

    /// Pages a frame has.
    pub fn pages(self: *const FrameStore) usize {
        return self.frames.pages;
    }

    /// The frame of `slot` at `tick`, its pages, or null when unknown.
    pub fn get(self: *const FrameStore, slot: usize, tick: u64) ?[]const InputFrame {
        if (slot >= max_players or tick == std.math.maxInt(u64)) return null;
        const index: usize = @intCast(tick % ring);
        if (self.known[slot][index] != tick + 1) return null;
        return self.frames.get(slot * ring + index);
    }

    pub fn has(self: *const FrameStore, slot: usize, tick: u64) bool {
        return self.get(slot, tick) != null;
    }

    /// Keep `frame` (its first pages; any it lacks are empty).
    pub fn put(self: *FrameStore, slot: usize, tick: u64, frame: []const InputFrame) void {
        if (slot >= max_players or tick == std.math.maxInt(u64)) return;
        const index: usize = @intCast(tick % ring);
        const into = self.frames.at(slot * ring + index);
        const kept = @min(frame.len, into.len);
        @memcpy(into[0..kept], frame[0..kept]);
        @memset(into[kept..], .{});
        self.known[slot][index] = tick + 1;
    }

    /// The newest frame known for `slot` at or before `tick`, or null (an
    /// empty one).
    pub fn latestUpTo(self: *const FrameStore, slot: usize, tick: u64) ?[]const InputFrame {
        var back: u64 = 0;
        while (back < ring and back <= tick) : (back += 1) {
            if (self.get(slot, tick - back)) |frame| return frame;
        }
        return null;
    }
};

/// What one link — a peer this side sends input messages to — says it holds.
pub const Link = struct {
    peer: u8 = 0,
    in_use: bool = false,
    /// `held[slot - 1]`: the first tick of that slot the peer does not hold.
    held: [max_players]u64 = @splat(0),
};

/// What this side owes one link in one message.
pub const Outgoing = struct {
    /// Peer id and player slot of the link.
    peer: u8,
    link_slot: u8,
    /// This side's slot: a client owes the host this one alone.
    local_slot: u8,
    role: session_mod.Role,
    players: u8,
    /// The tick the message's ticks are written against: at or below every
    /// `held` (lockstep's next tick to run; rollback's oldest ack).
    base: u64,
    /// This side's acks, one per slot of the game: the first tick of that
    /// slot it does not hold. Also how far it can send each slot from.
    held: []const u64,
    /// Frames of one slot one message repeats at most.
    window: usize,
};

pub const Links = struct {
    links: [max_players]Link = @splat(.{}),
    /// The message being written, and the one last read: frames of the
    /// match's shape (`widen`).
    sending: input_wire.Message = .{},
    received: input_wire.Message = .{},

    /// Room for frames of `shape` in both messages (a match's start).
    pub fn widen(self: *Links, allocator: Allocator, shape: input_frame_mod.Shape) error{OutOfMemory}!void {
        try self.sending.widen(allocator, shape);
        try self.received.widen(allocator, shape);
    }

    pub fn deinit(self: *Links) void {
        self.sending.deinit();
        self.received.deinit();
    }

    /// The link to peer `id`, made the first time it is asked for, holding
    /// nothing until it says otherwise. Never "the `delay` empty frames every
    /// side starts with": two sides may have started with different delays
    /// (a live lockstep match once did; a live rollback match picks its own
    /// delay on each side), and a frame a peer lacks that this side thought
    /// it had was never sent (the live lockstep test stalled for good so).
    /// The first message repeats the empty frames: one run.
    pub fn linkFor(self: *Links, id: u8) ?*Link {
        for (&self.links) |*link| {
            if (link.in_use and link.peer == id) return link;
        }
        for (&self.links) |*link| {
            if (link.in_use) continue;
            link.* = .{ .peer = id, .in_use = true };
            return link;
        }
        return null;
    }

    /// **One input message to a link**: this side's acks, and every slot it
    /// owes the link — a client its own, the host every slot but the link's —
    /// from the link's ack up to what this side holds, at most `window`
    /// frames of each. A message that would not fit in a packet carries fewer
    /// frames of each slot, and when one frame of every slot is still too
    /// much (a map of many pages, every one changing), each slot goes in a
    /// message of its own. Answers the frames it carried, or null when no
    /// message went out (no link left, or not even one frame a slot fitted).
    pub fn sendTo(self: *Links, session: *NetSession, store: *const FrameStore, outgoing: Outgoing) session_mod.Error!?u64 {
        const link = self.linkFor(outgoing.peer) orelse return null;
        if (try self.sendSlots(session, store, link, outgoing, null)) |frames| return frames;
        var sent: ?u64 = null;
        for (0..@min(outgoing.players, max_players, outgoing.held.len)) |slot| {
            if (try self.sendSlots(session, store, link, outgoing, slot)) |frames| sent = (sent orelse 0) + frames;
        }
        return sent;
    }

    /// One message of every slot owed (`only` null) or of slot `only` alone.
    fn sendSlots(self: *Links, session: *NetSession, store: *const FrameStore, link: *const Link, outgoing: Outgoing, only: ?usize) session_mod.Error!?u64 {
        const players: usize = @min(outgoing.players, max_players, outgoing.held.len);
        const message = &self.sending;
        message.base = outgoing.base;
        message.ack_count = @intCast(players);
        @memcpy(message.held[0..players], outgoing.held[0..players]);
        var buffer: [channel_mod.max_message_len]u8 = undefined;
        var window: usize = @min(outgoing.window, input_wire.max_block_frames);
        while (true) : (window /= 2) {
            message.block_count = 0;
            var frames: u64 = 0;
            var slot: usize = 0;
            while (slot < players) : (slot += 1) {
                if (only) |one| if (slot != one) continue;
                if (slot + 1 == outgoing.link_slot) continue;
                if (outgoing.role != .host and slot + 1 != outgoing.local_slot) continue;
                const until = message.held[slot];
                // Never older than the ring keeps.
                const from = @max(link.held[slot], until -| (ring - 1));
                if (from >= until) continue;
                const count: usize = @intCast(@min(until - from, window));
                const block = message.block_count;
                message.blocks[block] = .{ .slot = @intCast(slot + 1), .first = from, .count = @intCast(count) };
                for (0..count) |index| {
                    const into = message.frameMut(block, index);
                    if (store.get(slot, from + index)) |frame| @memcpy(into, frame) else @memset(into, .{});
                }
                message.block_count += 1;
                frames += count;
            }
            if (only != null and message.block_count == 0) return null;
            const bytes = input_wire.encode(message, &buffer) catch {
                if (window > 1) continue;
                return null;
            };
            try session.send(outgoing.peer, .input, bytes, false);
            return frames;
        }
    }

    /// **An input message from peer `peer`**: decoded against this side's
    /// map (`widen`), its acks noted for the link to it (slots of the game
    /// only). Null — and nothing believed — when `input_wire.decode` refuses
    /// it; the message is good until the next one is read.
    pub fn accept(self: *Links, peer: u8, bytes: []const u8, players: u8) ?*const input_wire.Message {
        const out = &self.received;
        input_wire.decode(bytes, out) catch return null;
        if (self.linkFor(peer)) |link| {
            for (out.held[0..@min(out.ack_count, players, max_players)], 0..) |held, slot| {
                link.held[slot] = @max(link.held[slot], held);
            }
        }
        return out;
    }
};

test {
    _ = @import("input_links_tests.zig");
}
