//! **Messages over datagrams** (docs/NETWORKING.md → "Channels"): one
//! `Channel` per peer link turns a transport's datagrams into two kinds of
//! message — **unreliable** (sent once, delivered if it arrives) and
//! **reliable-ordered** (numbered, resent until acknowledged, delivered in
//! order) — and carries the protocol version and the game's identity on every
//! packet, so a peer running another engine or another project is refused on
//! the first byte it sends.
//!
//! The wire format, little-endian, every length checked against what is left
//! with `util/span.zig`'s `fits` (these are a stranger's bytes: the fuzz
//! target `net_packet` feeds this parser anything):
//!
//! ```
//! header (24 bytes)
//!   magic      u32   "ZGNT"
//!   version    u16   protocol_version
//!   flags      u8    bit 0: `ack` and `ack_bits` mean something (a peer that has
//!                    received nothing yet has nothing to acknowledge)
//!   peer       u8    the sender's peer id (0 before it has one)
//!   game_id    u64   the project's identity
//!   seq        u16   this packet's number
//!   ack        u16   the newest packet number received from the peer
//!   ack_bits   u32   bit N set: packet `ack - 1 - N` was received too
//! messages, until the datagram ends
//!   kind       u8    0 unreliable, 1 reliable
//!   channel    u8    what the message is (the session's vocabulary)
//!   [id        u32   reliable only: the message's number]
//!   len        u16
//!   bytes      [len]
//! ```
//!
//! Acknowledgement is Gaffer-style: every packet acks the newest packet seen
//! and the 32 before it; a packet's reliable messages are acknowledged when
//! that packet is, and a reliable message that has not been acknowledged after
//! `resendAfter` (from the RTT estimate the acks give) rides in the next
//! packet again. A sender never waits on anything: `flush` is called once per
//! tick and puts whatever is due on the wire.
const std = @import("std");
const transport_mod = @import("transport.zig");
const span = @import("../util/span.zig");

const Allocator = std.mem.Allocator;
const Address = transport_mod.Address;
const Transport = transport_mod.Transport;

/// The first four bytes of every packet.
pub const magic: u32 = 0x544E475A;
/// Bumped when the wire format changes; a peer on another version is refused.
/// 2 (2026-10-02): lockstep's input message became `input_wire.zig`'s — acks
/// and run-length coded frames, sent per link — where 1 carried the last
/// twelve 20-byte frames of one slot. 3 (2026-10-03): rollback's input message
/// became the same — acks, the frames a link has not acknowledged, run-length
/// coded, the host re-encoding per client — where 2 still carried rollback's
/// last twelve frames, relayed verbatim. 4 (2026-12-06): the `hello` names
/// the joiner's sync model and a host on another refuses it
/// (`session.RefuseReason.wrong_model`, a reason 3 would not know). 5
/// (2026-12-08): a `hello` may name no model and the `welcome` names the
/// host's, which such a joiner plays; `start` carries the digest interval;
/// a joiner on another version is answered in its own
/// (`session.answerOther`, `RefuseReason.wrong_version`). 6
/// (2026-12-09): an input frame carries 64 buttons, a map's most actions
/// (`input_frame.wire_len` 24 bytes, was 20; the input message's button
/// XOR may pass 32 bits). 7 (2026-12-09): a map holds any number of
/// actions and a frame is that map's own size (`input_frame.Shape`): the
/// input message codes each frame page by page (64 buttons and 8 axes a page,
/// one page for every map of up to 64 and 8, as in 6), and state sync's
/// input message carries each frame in the map's own bytes, a bit per
/// digital action and two bytes per axis (24 in 6), both read against the
/// reader's own map. What a copy says of itself in the handshake since 1.1.0
/// (`about.zig`) stands past what an earlier reader of 7 reads, so it took no
/// number of its own. 8 (2026-12-22), all of it state sync's: a client sends
/// what its player started (`actions.zig`) and the snapshot header answers;
/// cues ride beside the snapshots (`cues.zig`); what appears and what goes is
/// one stream (`roster.zig`) in place of a message each; a number with a range
/// travels in steps of a power of two (`quantize.boundedStep`); a character's
/// limbs that reach, its bones turned by hand and its fall go by their rows
/// (`replication.Table`); a state too big for a snapshot goes in parts
/// (`state_sync_part.zig`); and the header may say the scene's clock
/// (`scene_clock.zig`).
/// ⚠ The header and the message framing are what every version since 1
/// reads alike, and what that answer is written in: keep them.
pub const protocol_version: u16 = 8;
/// The fixed header.
pub const header_len: usize = 24;
/// A message's own header, at most (kind, channel, id, len).
pub const message_header_len: usize = 8;
/// The longest message one packet carries.
pub const max_message_len: usize = transport_mod.max_datagram - header_len - message_header_len;
/// Reliable messages in flight at once — counted from the OLDEST unacknowledged
/// one, so no message is ever numbered past the window the receiver keeps
/// (it would drop the message and still acknowledge the packet: found by
/// `channel_tests`' heavy-loss run, stuck at message 100 with nothing
/// unacknowledged). Past it `sendReliable` refuses.
pub const window: usize = 64;

/// Header flag: the ack fields are meaningful.
pub const flag_has_ack: u8 = 1;
/// Packets remembered for acknowledgement.
pub const sent_ring_len: usize = 256;
/// Messages one packet may carry (the ack bookkeeping's bound).
pub const max_messages_per_packet: usize = 32;
/// Channel bytes the per-kind byte counts tell apart (`Stats.payload_bytes_sent`);
/// a message on a channel past the last is counted in the last.
pub const kind_slots: usize = 32;
/// Bounds on the resend timer, in milliseconds.
pub const min_resend_ms: f32 = 50;
pub const max_resend_ms: f32 = 1000;
/// The RTT estimate before any ack has measured one.
pub const initial_rtt_ms: f32 = 100;

pub const Kind = enum(u8) { unreliable = 0, reliable = 1 };

/// One delivered message. `bytes` is the channel's until the next `next`.
pub const Message = struct {
    channel: u8,
    reliable: bool,
    bytes: []const u8,
};

pub const SendError = error{
    /// Longer than `max_message_len`.
    MessageTooLarge,
    /// `window` reliable messages are already waiting for an ack.
    WindowFull,
    OutOfMemory,
};

pub const AcceptError = error{
    /// Not one of ours (the magic), or cut short.
    Malformed,
    /// Another protocol version.
    WrongVersion,
    /// Another game (or another build of this one).
    WrongGame,
    OutOfMemory,
};

/// What went over the link so far.
pub const Stats = struct {
    packets_sent: u64 = 0,
    packets_received: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    messages_sent: u64 = 0,
    messages_delivered: u64 = 0,
    /// Reliable messages sent again.
    resends: u64 = 0,
    acked_packets: u64 = 0,
    /// Packets refused: not ours, another version, another game, cut short.
    refused: u64 = 0,
    /// Packets seen twice (dropped whole).
    duplicate_packets: u64 = 0,
    /// Reliable messages already delivered or past the window (dropped).
    dropped_messages: u64 = 0,
    // What `bytes_sent` was, to the byte (docs/NETWORKING.md → "Bandwidth"):
    // the packet headers, the messages' own headers, and the message bodies
    // by channel byte add up to it.
    /// The packet headers (`header_len` a packet).
    header_bytes_sent: u64 = 0,
    /// Every message's own header (kind, channel, [id,] len).
    message_header_bytes_sent: u64 = 0,
    /// Message bodies by channel byte (`kind_slots`; the last takes every
    /// channel past it).
    payload_bytes_sent: [kind_slots]u64 = @splat(0),
    /// Packets that carried no message: an ack owed and nothing to say.
    ack_only_packets: u64 = 0,
};

/// The per-kind slot a channel byte is counted in.
pub fn kindSlot(channel: u8) usize {
    return @min(channel, kind_slots - 1);
}

/// What one packet carried, folded into `Stats` once it is on the wire.
const PacketTally = struct {
    message_headers: u64 = 0,
    payload: [kind_slots]u64 = @splat(0),

    fn add(self: *PacketTally, channel: u8, header: usize, body: usize) void {
        self.message_headers += header;
        self.payload[kindSlot(channel)] += body;
    }
};

const SentPacket = struct {
    seq: u16 = 0,
    sent_at_ms: u64 = 0,
    in_use: bool = false,
    acked: bool = false,
    ids: [max_messages_per_packet]u32 = @splat(0),
    id_count: u8 = 0,
};

/// A reliable message waiting for its ack.
const Outgoing = struct {
    id: u32,
    channel: u8,
    bytes: []u8,
    last_sent_ms: ?u64 = null,
    sends: u32 = 0,
};

/// An unreliable message waiting for the next flush.
const Pending = struct {
    channel: u8,
    bytes: []u8,
};

/// A reliable message that arrived ahead of the one expected.
const Buffered = struct {
    id: u32,
    channel: u8,
    bytes: []u8,
};

const Inbox = struct {
    channel: u8,
    reliable: bool,
    bytes: []u8,
};

pub const Channel = struct {
    allocator: Allocator,
    transport: Transport,
    remote: Address,
    game_id: u64,
    /// This side's peer id in every header (0 until the session assigns one).
    local_peer: u8 = 0,
    /// The peer id the last accepted packet carried.
    remote_peer: u8 = 0,

    // ─── Packets out ────────────────────────────────────────────────────
    local_seq: u16 = 0,
    sent: [sent_ring_len]SentPacket = @splat(.{}),
    rtt_ms: f32 = initial_rtt_ms,
    rtt_samples: u32 = 0,

    // ─── Packets in ─────────────────────────────────────────────────────
    remote_seq: ?u16 = null,
    received_bits: u32 = 0,
    /// A packet with a RELIABLE message arrived since the last flush: even
    /// with nothing to say, the next flush sends a header so the peer gets
    /// its ack and stops resending. Unreliable messages are never resent, so
    /// they owe nothing: their ack rides the next packet this side sends
    /// anyway. Until 2026-10-02 every packet was owed one, and lockstep at
    /// 30 Hz answered about every other input packet with a bare 24-byte
    /// header (`channel_tests`: 30 of 30).
    owe_ack: bool = false,

    // ─── Messages ───────────────────────────────────────────────────────
    reliable_next: u32 = 0,
    unacked: std.ArrayList(Outgoing) = .empty,
    unreliable_pending: std.ArrayList(Pending) = .empty,
    reliable_expected: u32 = 0,
    buffered: std.ArrayList(Buffered) = .empty,
    inbox: std.ArrayList(Inbox) = .empty,
    inbox_head: usize = 0,
    /// The message `next` last handed out, freed on the next call.
    last_delivered: ?[]u8 = null,
    stats: Stats = .{},

    /// A link to `remote` over `transport`, for the game `game_id`.
    pub fn init(allocator: Allocator, transport: Transport, remote: Address, game_id: u64) Channel {
        return .{ .allocator = allocator, .transport = transport, .remote = remote, .game_id = game_id };
    }

    pub fn deinit(self: *Channel) void {
        for (self.unacked.items) |item| self.allocator.free(item.bytes);
        self.unacked.deinit(self.allocator);
        for (self.unreliable_pending.items) |item| self.allocator.free(item.bytes);
        self.unreliable_pending.deinit(self.allocator);
        for (self.buffered.items) |item| self.allocator.free(item.bytes);
        self.buffered.deinit(self.allocator);
        for (self.inbox.items[self.inbox_head..]) |item| self.allocator.free(item.bytes);
        self.inbox.deinit(self.allocator);
        if (self.last_delivered) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    /// Queue an unreliable message for the next `flush`.
    pub fn sendUnreliable(self: *Channel, channel: u8, bytes: []const u8) SendError!void {
        if (bytes.len > max_message_len) return error.MessageTooLarge;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.unreliable_pending.append(self.allocator, .{ .channel = channel, .bytes = copy });
    }

    /// Queue a reliable-ordered message: numbered now, sent by the next
    /// `flush`, resent until acknowledged.
    pub fn sendReliable(self: *Channel, channel: u8, bytes: []const u8) SendError!void {
        if (bytes.len > max_message_len) return error.MessageTooLarge;
        if (self.reliableRoom() == 0) return error.WindowFull;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.unacked.append(self.allocator, .{ .id = self.reliable_next, .channel = channel, .bytes = copy });
        self.reliable_next +%= 1;
    }

    /// Reliable messages sent and not yet acknowledged.
    pub fn unackedCount(self: *const Channel) usize {
        return self.unacked.items.len;
    }

    /// Reliable messages `sendReliable` takes before `window` is full: counted
    /// from the oldest one still waiting for its ack.
    pub fn reliableRoom(self: *const Channel) usize {
        if (self.unacked.items.len == 0) return window;
        return window -| (self.reliable_next -% self.unacked.items[0].id);
    }

    /// How long a reliable message waits before it is sent again.
    pub fn resendAfterMs(self: *const Channel) f32 {
        return std.math.clamp(self.rtt_ms * 1.5 + 10, min_resend_ms, max_resend_ms);
    }

    /// Put everything due on the wire: every queued unreliable message, every
    /// reliable one never sent or sent longer than `resendAfterMs` ago, and a
    /// bare header when only an ack is owed. Answers the packets sent.
    pub fn flush(self: *Channel, now_ms: u64) (SendError || transport_mod.SendError)!u32 {
        // A failed send loses this frame's disposable messages. Keeping
        // them would grow the queue and replay stale input on recovery.
        defer {
            for (self.unreliable_pending.items) |item| self.allocator.free(item.bytes);
            self.unreliable_pending.clearRetainingCapacity();
        }
        var packets: u32 = 0;
        var unreliable_index: usize = 0;
        var reliable_index: usize = 0;
        const resend_after: u64 = @intFromFloat(@ceil(self.resendAfterMs()));
        while (true) {
            var buffer: [transport_mod.max_datagram]u8 = undefined;
            var pos: usize = header_len;
            var ids: [max_messages_per_packet]u32 = undefined;
            var id_count: u8 = 0;
            var carried: u32 = 0;
            var tally: PacketTally = .{};
            // Unreliable first: they are the newest thing the peer wants.
            while (unreliable_index < self.unreliable_pending.items.len) : (unreliable_index += 1) {
                const item = self.unreliable_pending.items[unreliable_index];
                const need = 4 + item.bytes.len;
                if (pos + need > buffer.len) break;
                buffer[pos] = @backingInt(Kind.unreliable);
                buffer[pos + 1] = item.channel;
                std.mem.writeInt(u16, buffer[pos + 2 ..][0..2], @intCast(item.bytes.len), .little);
                @memcpy(buffer[pos + 4 ..][0..item.bytes.len], item.bytes);
                pos += need;
                carried += 1;
                tally.add(item.channel, 4, item.bytes.len);
            }
            while (reliable_index < self.unacked.items.len and id_count < max_messages_per_packet) : (reliable_index += 1) {
                const item = &self.unacked.items[reliable_index];
                if (item.last_sent_ms) |last| {
                    if (now_ms -| last < resend_after) continue;
                }
                const need = message_header_len + item.bytes.len;
                if (pos + need > buffer.len) break;
                buffer[pos] = @backingInt(Kind.reliable);
                buffer[pos + 1] = item.channel;
                std.mem.writeInt(u32, buffer[pos + 2 ..][0..4], item.id, .little);
                std.mem.writeInt(u16, buffer[pos + 6 ..][0..2], @intCast(item.bytes.len), .little);
                @memcpy(buffer[pos + 8 ..][0..item.bytes.len], item.bytes);
                pos += need;
                if (item.last_sent_ms != null) self.stats.resends += 1;
                item.last_sent_ms = now_ms;
                item.sends += 1;
                ids[id_count] = item.id;
                id_count += 1;
                carried += 1;
                tally.add(item.channel, message_header_len, item.bytes.len);
            }
            const more_unreliable = unreliable_index < self.unreliable_pending.items.len;
            const more_reliable = reliable_index < self.unacked.items.len;
            if (carried == 0 and !self.owe_ack) break;
            self.writeHeader(buffer[0..header_len]);
            const slot = &self.sent[self.local_seq % sent_ring_len];
            slot.* = .{ .seq = self.local_seq, .sent_at_ms = now_ms, .in_use = true, .ids = ids, .id_count = id_count };
            self.local_seq +%= 1;
            self.owe_ack = false;
            try self.transport.send(self.remote, buffer[0..pos]);
            self.stats.packets_sent += 1;
            self.stats.bytes_sent += pos;
            self.stats.messages_sent += carried;
            self.stats.header_bytes_sent += header_len;
            self.stats.message_header_bytes_sent += tally.message_headers;
            for (&self.stats.payload_bytes_sent, tally.payload) |*total, bytes| total.* += bytes;
            if (carried == 0) self.stats.ack_only_packets += 1;
            packets += 1;
            if (!more_unreliable and !more_reliable) break;
            // A message that did not fit this packet starts the next one; a
            // reliable one not yet due is simply skipped, never a reason to
            // loop again.
            if (carried == 0) break;
        }
        return packets;
    }

    /// **A bare header, now**: the peer hears that this side is there. What waits
    /// to be sent goes on waiting for `flush`, and the ack of this one measures
    /// nothing, so it needs no clock.
    pub fn sendHeader(self: *Channel) transport_mod.SendError!void {
        var header: [header_len]u8 = undefined;
        self.writeHeader(&header);
        self.sent[self.local_seq % sent_ring_len] = .{};
        self.local_seq +%= 1;
        try self.transport.send(self.remote, &header);
        self.stats.packets_sent += 1;
        self.stats.bytes_sent += header.len;
        self.stats.header_bytes_sent += header.len;
        self.stats.ack_only_packets += 1;
    }

    fn writeHeader(self: *const Channel, out: []u8) void {
        std.mem.writeInt(u32, out[0..4], magic, .little);
        std.mem.writeInt(u16, out[4..6], protocol_version, .little);
        out[6] = if (self.remote_seq == null) 0 else flag_has_ack;
        out[7] = self.local_peer;
        std.mem.writeInt(u64, out[8..16], self.game_id, .little);
        std.mem.writeInt(u16, out[16..18], self.local_seq, .little);
        std.mem.writeInt(u16, out[18..20], self.remote_seq orelse 0, .little);
        std.mem.writeInt(u32, out[20..24], if (self.remote_seq == null) 0 else self.received_bits, .little);
    }

    /// Take one datagram from the peer: check it is ours, note what it acks,
    /// deliver its messages. A refusal names why and delivers nothing.
    pub fn accept(self: *Channel, now_ms: u64, bytes: []const u8) AcceptError!void {
        if (bytes.len < header_len) return self.refuse(error.Malformed);
        if (std.mem.readInt(u32, bytes[0..4], .little) != magic) return self.refuse(error.Malformed);
        if (std.mem.readInt(u16, bytes[4..6], .little) != protocol_version) return self.refuse(error.WrongVersion);
        if (std.mem.readInt(u64, bytes[8..16], .little) != self.game_id) return self.refuse(error.WrongGame);
        const flags = bytes[6];
        const seq = std.mem.readInt(u16, bytes[16..18], .little);
        const ack = std.mem.readInt(u16, bytes[18..20], .little);
        const ack_bits = std.mem.readInt(u32, bytes[20..24], .little);
        // Walk the messages before anything is delivered or noted, so a
        // packet cut short in its third message changes nothing at all.
        validateMessages(bytes[header_len..]) catch |err| return self.refuse(err);
        if (!self.noteReceived(seq)) {
            self.stats.duplicate_packets += 1;
            return;
        }
        self.remote_peer = bytes[7];
        self.stats.packets_received += 1;
        self.stats.bytes_received += bytes.len;
        if (flags & flag_has_ack != 0) self.processAcks(now_ms, ack, ack_bits);
        var pos: usize = header_len;
        var carried_reliable = false;
        while (pos < bytes.len) {
            const kind: Kind = @fromBackingInt(@intCast(bytes[pos]));
            const channel = bytes[pos + 1];
            switch (kind) {
                .unreliable => {
                    const len = std.mem.readInt(u16, bytes[pos + 2 ..][0..2], .little);
                    const payload = bytes[pos + 4 ..][0..len];
                    try self.deliver(channel, false, payload);
                    pos += 4 + len;
                },
                .reliable => {
                    const id = std.mem.readInt(u32, bytes[pos + 2 ..][0..4], .little);
                    const len = std.mem.readInt(u16, bytes[pos + 6 ..][0..2], .little);
                    const payload = bytes[pos + 8 ..][0..len];
                    try self.acceptReliable(id, channel, payload);
                    pos += 8 + len;
                    carried_reliable = true;
                },
            }
        }
        if (carried_reliable) self.owe_ack = true;
    }

    fn refuse(self: *Channel, err: AcceptError) AcceptError {
        self.stats.refused += 1;
        return err;
    }

    /// Every message header and length in `body` is inside it, and every kind
    /// is one this version knows.
    fn validateMessages(body: []const u8) AcceptError!void {
        var pos: usize = 0;
        while (pos < body.len) {
            if (!span.fits(usize, pos, 2, body.len)) return error.Malformed;
            const kind = body[pos];
            switch (kind) {
                @backingInt(Kind.unreliable) => {
                    if (!span.fits(usize, pos, 4, body.len)) return error.Malformed;
                    const len = std.mem.readInt(u16, body[pos + 2 ..][0..2], .little);
                    if (!span.fits(usize, pos + 4, len, body.len)) return error.Malformed;
                    pos += 4 + len;
                },
                @backingInt(Kind.reliable) => {
                    if (!span.fits(usize, pos, 8, body.len)) return error.Malformed;
                    const len = std.mem.readInt(u16, body[pos + 6 ..][0..2], .little);
                    if (!span.fits(usize, pos + 8, len, body.len)) return error.Malformed;
                    pos += 8 + len;
                },
                else => return error.Malformed,
            }
        }
    }

    /// Note packet `seq` as received. False when it was seen already (or is
    /// older than the 33 the bitfield remembers).
    fn noteReceived(self: *Channel, seq: u16) bool {
        const newest = self.remote_seq orelse {
            self.remote_seq = seq;
            self.received_bits = 0;
            return true;
        };
        if (seq == newest) return false;
        if (sequenceGreater(seq, newest)) {
            const distance: u16 = seq -% newest;
            if (distance >= 32) {
                self.received_bits = 0;
            } else {
                self.received_bits <<= @intCast(distance);
                self.received_bits |= @as(u32, 1) << @intCast(distance - 1);
            }
            self.remote_seq = seq;
            return true;
        }
        const behind: u16 = newest -% seq;
        if (behind > 32) return false;
        const bit = @as(u32, 1) << @intCast(behind - 1);
        if (self.received_bits & bit != 0) return false;
        self.received_bits |= bit;
        return true;
    }

    /// What the peer says it has: our packet `ack` and the 32 before it as
    /// `ack_bits` says. Every reliable message those packets carried is done.
    fn processAcks(self: *Channel, now_ms: u64, ack: u16, ack_bits: u32) void {
        var offset: u16 = 0;
        while (offset <= 32) : (offset += 1) {
            const acked = offset == 0 or (ack_bits & (@as(u32, 1) << @intCast(offset - 1))) != 0;
            if (!acked) continue;
            const seq = ack -% offset;
            const slot = &self.sent[seq % sent_ring_len];
            if (!slot.in_use or slot.seq != seq or slot.acked) continue;
            slot.acked = true;
            self.stats.acked_packets += 1;
            if (offset == 0) self.sampleRtt(now_ms -| slot.sent_at_ms);
            for (slot.ids[0..slot.id_count]) |id| self.settle(id);
        }
    }

    fn sampleRtt(self: *Channel, sample_ms: u64) void {
        const sample: f32 = @floatFromInt(@min(sample_ms, 60_000));
        if (self.rtt_samples == 0) {
            self.rtt_ms = sample;
        } else {
            self.rtt_ms = self.rtt_ms * 0.875 + sample * 0.125;
        }
        self.rtt_samples += 1;
    }

    /// Reliable message `id` is acknowledged: forget it.
    fn settle(self: *Channel, id: u32) void {
        for (self.unacked.items, 0..) |item, index| {
            if (item.id != id) continue;
            self.allocator.free(item.bytes);
            _ = self.unacked.orderedRemove(index);
            return;
        }
    }

    fn deliver(self: *Channel, channel: u8, reliable: bool, payload: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(copy);
        try self.inbox.append(self.allocator, .{ .channel = channel, .reliable = reliable, .bytes = copy });
        self.stats.messages_delivered += 1;
    }

    /// A reliable message: delivered when it is the one expected, kept when
    /// it is ahead (inside the window), dropped when it is behind or too far.
    fn acceptReliable(self: *Channel, id: u32, channel: u8, payload: []const u8) error{OutOfMemory}!void {
        if (id == self.reliable_expected) {
            try self.deliver(channel, true, payload);
            self.reliable_expected +%= 1;
            try self.drainBuffered();
            return;
        }
        const ahead = id -% self.reliable_expected;
        if (ahead == 0 or ahead >= window) {
            self.stats.dropped_messages += 1;
            return;
        }
        for (self.buffered.items) |item| {
            if (item.id == id) {
                self.stats.dropped_messages += 1;
                return;
            }
        }
        const copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(copy);
        try self.buffered.append(self.allocator, .{ .id = id, .channel = channel, .bytes = copy });
    }

    /// Deliver every buffered message that is now the expected one.
    fn drainBuffered(self: *Channel) error{OutOfMemory}!void {
        var progressed = true;
        while (progressed) {
            progressed = false;
            for (self.buffered.items, 0..) |item, index| {
                if (item.id != self.reliable_expected) continue;
                const taken = self.buffered.orderedRemove(index);
                errdefer self.allocator.free(taken.bytes);
                try self.inbox.append(self.allocator, .{ .channel = taken.channel, .reliable = true, .bytes = taken.bytes });
                self.stats.messages_delivered += 1;
                self.reliable_expected +%= 1;
                progressed = true;
                break;
            }
        }
    }

    /// The next delivered message, or null. Its bytes stay valid until the
    /// next call.
    pub fn next(self: *Channel) ?Message {
        if (self.last_delivered) |bytes| {
            self.allocator.free(bytes);
            self.last_delivered = null;
        }
        if (self.inbox_head >= self.inbox.items.len) {
            self.inbox.clearRetainingCapacity();
            self.inbox_head = 0;
            return null;
        }
        const item = self.inbox.items[self.inbox_head];
        self.inbox_head += 1;
        self.last_delivered = item.bytes;
        return .{ .channel = item.channel, .reliable = item.reliable, .bytes = item.bytes };
    }

    /// Messages delivered and not yet taken by `next`.
    pub fn waiting(self: *const Channel) usize {
        return self.inbox.items.len - self.inbox_head;
    }
};

/// `a` is newer than `b`, allowing for the wrap of a 16-bit sequence number.
pub fn sequenceGreater(a: u16, b: u16) bool {
    return (a > b and a - b <= 32768) or (a < b and b - a > 32768);
}

test {
    _ = @import("channel_tests.zig");
}
