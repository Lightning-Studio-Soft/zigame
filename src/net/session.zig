//! **A network session: who is in the game** (docs/NETWORKING.md → "Sessions").
//!
//! One machine **hosts**: it is peer 1 in player slot 1, hands every joiner a
//! peer id and the next free slot, tells the others, and is the reference
//! clock — its tick is the tick. The others **join**: a `hello` to the host,
//! a `welcome` back (or a `refuse` with the reason), then the game. Every
//! link is a `Channel` (`channel.zig`), so the handshake rides reliable
//! messages and the protocol version and game identity are checked before a
//! word of it is read.
//!
//! **Star topology**: every peer talks to the host and the host relays
//! (`relay`), so a client needs one address and NAT is one hole. The sync
//! models (`lockstep.zig`, `rollback.zig`) use `send`, `broadcast` and
//! `relay` for their own message kinds (`Kind.input` and up) and read them
//! back with `nextMessage`; joins, leaves and refusals are `nextEvent`.
//!
//! **Keepalive and clock**: a `ping` every `keepalive_ms` carries the sender's
//! tick; the `pong` echoes the send time and carries the answerer's tick, so
//! each side has an RTT and an estimate of the other's tick now
//! (`Peer.tick_offset`); a peer not heard from for `timeout_ms` has left.
//! Time is whatever the caller passes to `update` — the simulated clock in a
//! test, the wall clock live — so nothing here reads one.
const std = @import("std");
const transport_mod = @import("transport.zig");
const channel_mod = @import("channel.zig");
const about_mod = @import("about.zig");
const span = @import("../util/span.zig");

const Allocator = std.mem.Allocator;
const Address = transport_mod.Address;
const Transport = transport_mod.Transport;
const Channel = channel_mod.Channel;
const About = about_mod.About;

/// Peers in one session, the host included (one per player slot): sixteen,
/// a dedicated server's room (lockstep and rollback stop at eight,
/// `input_wire.max_slots`).
pub const max_peers: u8 = 16;
/// A tick at 60 Hz, in microseconds (the clock the tick estimates use).
pub const tick_us: u64 = 16_667;

/// **What one peer may have waiting** in one of the session's inboxes at once
/// (docs/NETWORKING.md → "Sessions"): a joined peer is still a
/// stranger, nothing drains the custom inbox before the scripts run or the
/// edit inbox of a world with no `Planet`, and nothing drains the sync
/// model's before the match starts. Past the limit a message is dropped and
/// counted (`Stats.inbox_dropped`), so a flood costs bounded memory, never
/// the process. The sync inbox's is wide: the driver drains it every frame.
pub const InboxLimit = struct { messages: u16, bytes: u32 };
pub const side_inbox_limit: InboxLimit = .{ .messages = 1024, .bytes = 256 * 1024 };
pub const sync_inbox_limit: InboxLimit = .{ .messages = 4096, .bytes = 4 * 1024 * 1024 };

/// What one peer has waiting in one inbox (by peer id).
const Pending = struct { messages: u16 = 0, bytes: u32 = 0 };
const Inbox = enum { sync, custom, edit };

pub const Role = enum { host, client };

/// The message kinds on the wire (`Channel`'s channel byte). Below `input`
/// are the session's own; from `input` up they belong to the sync model and
/// come out of `nextMessage`.
pub const Kind = enum(u8) {
    hello = 1,
    welcome = 2,
    refuse = 3,
    ping = 4,
    pong = 5,
    bye = 6,
    peer_joined = 7,
    peer_left = 8,
    /// The host says the match begins: everyone is at tick 0 now.
    start = 9,
    input = 16,
    digest = 17,
    desync = 18,
    /// State sync (`state_sync.zig`): the host's snapshot to one client.
    snapshot = 19,
    /// Who is in the host's world: the next bytes of the stream that tells one
    /// client what appears and what goes (`roster.zig`).
    roster = 20,
    /// How many entries of it a client has read.
    roster_ack = 22,
    /// A client's input frames and the snapshots it read whole.
    sync_input = 23,
    /// What a client's player started and the host has not decided yet
    /// (`actions.zig`).
    actions = 24,
    /// What a client should see and hear of the host's last ticks, and the
    /// names those are told by (`cues.zig`).
    cues = 25,
    cue_names = 26,
    /// A client's game went to another scene: which one (`state_sync.zig`).
    loaded = 27,
    /// Game-level custom RPC / message (`zigame.net.send` / `broadcast`).
    custom = 32,
    /// Procgen world edit sync, with the name of the world it is about ahead of it
    /// (`procgen/edit_sync.zig`, whose other kinds, 40 to 44, are only ever inside this one).
    edit_world = 43,
    _,
};

pub const RefuseReason = enum(u8) {
    full = 1,
    /// A second hello from an address that is already a peer.
    already_joined = 2,
    /// Not the host (a client got a hello).
    not_a_host = 3,
    /// The hello named another sync model than the host plays; the refusal
    /// carries the host's (`wireModel`) as its second byte.
    wrong_model = 4,
    /// The joiner has another version of the game: another network protocol,
    /// or a project that is not the same. The refusal carries the host's
    /// `protocol_version` (u16) after the reason, then what the host says of
    /// itself (`about.zig`), and is written in the JOINER's version so the
    /// joiner reads it (`answerOther`). A build before protocol 5 says "a
    /// reason this build does not know".
    wrong_version = 5,
    /// The same, for a joiner whose game has another name (since 1.1.0; sent
    /// only to one that said its name): another game, or a copy of this one
    /// somebody named differently.
    other_game = 6,
    _,
};

/// Whether the refusal is for the joiner's copy of the game, and says which
/// one the host has.
pub fn refusesTheCopy(reason: RefuseReason) bool {
    return reason == .wrong_version or reason == .other_game;
}

/// What the person reads for a refusal, for any byte a host sends.
pub fn refuseText(reason: RefuseReason) []const u8 {
    return switch (reason) {
        .full => "the match is full",
        .already_joined => "this address has joined already",
        .not_a_host => "that address is a player, not the host",
        .wrong_model => "the host plays another sync model",
        .wrong_version => "the host has another version of the game",
        .other_game => "the host plays another game, or another version of this one",
        _ => "the host gave a reason this build does not know",
    };
}

/// **A match's sync model** (`driver.zig` runs it). Every side of a match
/// plays the same one: a joiner names its own in its `hello`, and a host
/// refuses another (`RefuseReason.wrong_model`).
pub const Model = enum { lockstep, rollback, state_sync };

/// `model` on the wire: 1 lockstep, 2 rollback, 3 state sync; 0 names none
/// (a bare session, as the session tests make, is not checked).
pub fn wireModel(model: Model) u8 {
    return @as(u8, @backingInt(model)) + 1;
}

/// The name of a model byte from the wire, for any byte a peer sends.
pub fn modelName(code: u8) []const u8 {
    if (code == 0 or code - 1 > @backingInt(Model.state_sync)) return "another model";
    return @tagName(@as(Model, @fromBackingInt(@intCast(code - 1))));
}

/// Where a `hello`, a `welcome` and a refusal for the joiner's copy say which
/// copy of the game this is (`about.zig`), up to their end.
/// ⚠ Every later version keeps it here.
const about_in_hello = 2;
const about_in_welcome = 13;
const about_in_refusal = 3;

/// The longest `answerOther` answer: a header and one reliable `refuse`.
pub const other_answer_len = channel_mod.header_len + channel_mod.message_header_len + about_in_refusal + about_mod.max_len;

/// What `answerOther` wrote, and what it read of the joiner it is for.
pub const OtherAnswer = struct {
    bytes: []const u8,
    /// The joiner's `protocol_version`.
    version: u16,
    /// What the joiner said of itself; null for a zigame before 1.1.0.
    about: ?About,
    reason: RefuseReason,
};

/// **The answer to a joiner with another version of the game**: one reliable
/// `refuse` that says which one this host has (`mine`, less its name, and
/// `own_version`), written in the JOINER's version and for the joiner's game —
/// its header with the version and the identity it sent, acknowledging its
/// packet, the message framing every version since 1 shares — so it can read
/// why, where a packet of this side's own would be refused unread. A build
/// before protocol 5 reads "a reason this build does not know"; 1.0.0, that
/// the host runs another version of zigame.
///
/// Null unless `packet` is a zigame packet of another version or for another
/// game, whose first message is a reliable `hello`: nothing else is answered.
/// A joiner that says nothing of itself reads nothing of this side either, so
/// its answer has not a byte more than it needs: a forged address never gets
/// much sent to it for little.
pub fn answerOther(out: *[other_answer_len]u8, packet: []const u8, game_id: u64, own_version: u16, mine: *const About) ?OtherAnswer {
    const header_len = channel_mod.header_len;
    const body_at = header_len + channel_mod.message_header_len;
    if (packet.len < body_at) return null;
    if (std.mem.readInt(u32, packet[0..4], .little) != channel_mod.magic) return null;
    const their_version = std.mem.readInt(u16, packet[4..6], .little);
    const their_game = std.mem.readInt(u64, packet[8..16], .little);
    if (their_version == own_version and their_game == game_id) return null;
    if (packet[header_len] != @backingInt(channel_mod.Kind.reliable) or packet[header_len + 1] != @backingInt(Kind.hello)) return null;
    const hello_len = std.mem.readInt(u16, packet[header_len + 6 ..][0..2], .little);
    if (!span.fits(usize, body_at, hello_len, packet.len)) return null;
    const theirs = saidIn(packet[body_at..][0..hello_len], about_in_hello);
    const other_game = their_game != game_id and if (theirs) |*about| about.namesAnother(mine) else false;
    const reason: RefuseReason = if (other_game) .other_game else .wrong_version;
    const seq = std.mem.readInt(u16, packet[16..18], .little);
    std.mem.writeInt(u32, out[0..4], channel_mod.magic, .little);
    std.mem.writeInt(u16, out[4..6], their_version, .little);
    out[6] = channel_mod.flag_has_ack;
    // From the host, peer 1.
    out[7] = 1;
    std.mem.writeInt(u64, out[8..16], their_game, .little);
    std.mem.writeInt(u16, out[16..18], 0, .little);
    std.mem.writeInt(u16, out[18..20], seq, .little);
    std.mem.writeInt(u32, out[20..24], 0, .little);
    const message = out[header_len..];
    message[0] = @backingInt(channel_mod.Kind.reliable);
    message[1] = @backingInt(Kind.refuse);
    // The first reliable message the joiner hears.
    std.mem.writeInt(u32, message[2..6], 0, .little);
    const body = out[body_at..];
    body[0] = @backingInt(reason);
    std.mem.writeInt(u16, body[1..3], own_version, .little);
    const said = if (theirs != null) mine.nameless().write(body[about_in_refusal..]).len else 0;
    std.mem.writeInt(u16, message[6..8], @intCast(about_in_refusal + said), .little);
    return .{ .bytes = out[0 .. body_at + about_in_refusal + said], .version = their_version, .about = theirs, .reason = reason };
}

/// What the end of a message, from `start`, says of the copy that sent it.
fn saidIn(body: []const u8, start: usize) ?About {
    return if (body.len > start) About.read(body[start..]) else null;
}

pub const LeaveReason = enum(u8) {
    bye = 1,
    timeout = 2,
    /// The host went away, so the session did.
    host_lost = 3,
};

/// What changed in the session since the last `nextEvent`.
pub const Event = union(enum) {
    /// This peer's own join was accepted (clients).
    joined: struct { peer: u8, slot: u8, players: u8 },
    /// Another peer is in.
    peer_joined: struct { peer: u8, slot: u8 },
    peer_left: struct { peer: u8, slot: u8, reason: LeaveReason },
    /// The host said no.
    refused: RefuseReason,
    /// The host turned a joiner away for naming another sync model
    /// (`model`, on the wire), or for having another version of the game
    /// (`version`, its `protocol_version`, what it said of itself, and `model`
    /// 0); nothing of it was kept.
    turned_away: struct { address: Address, model: u8 = 0, version: u16 = 0, about: ?About = null, other_game: bool = false },
    /// The host started the match (clients; the host raises its own), with
    /// how many players are in it.
    started: struct { players: u8 },
};

/// A sync-model message from a peer. `bytes` is valid until the next
/// `nextMessage`.
pub const Message = struct {
    peer: u8,
    slot: u8,
    kind: Kind,
    bytes: []const u8,
};

pub const Stats = struct {
    packets_sent: u64 = 0,
    packets_received: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    /// Datagrams from nobody we know that were not a hello (dropped).
    strays: u64 = 0,
    /// Messages a peer sent past its `InboxLimit`, or of a kind nobody here
    /// reads (dropped).
    inbox_dropped: u64 = 0,
};

/// **What went out, by what it was for** (docs/NETWORKING.md → "Bandwidth"):
/// the parts add up to `Stats.bytes_sent` to the byte, so a change to the
/// wire is a number in the column it moved.
pub const Traffic = struct {
    /// Packet headers (`channel.header_len` a packet).
    packet_headers: u64 = 0,
    /// Every message's own header (4 bytes unreliable, 8 reliable).
    message_headers: u64 = 0,
    /// The sync model's input frames: lockstep's and rollback's `input`, state
    /// sync's `sync_input`.
    input: u64 = 0,
    /// State digests.
    digests: u64 = 0,
    /// Pings and pongs.
    pings: u64 = 0,
    /// Predicted actions, on their way to the host.
    actions: u64 = 0,
    /// Cues and their names, on their way to the clients.
    cues: u64 = 0,
    /// Everything else: the handshake, state sync's snapshots and spawns.
    other: u64 = 0,
    /// Packets that carried nothing but an ack (their header is in
    /// `packet_headers`).
    ack_only_packets: u64 = 0,

    /// Every byte counted.
    pub fn total(self: Traffic) u64 {
        return self.packet_headers + self.message_headers + self.input + self.digests + self.pings + self.actions + self.cues + self.other;
    }

    /// Both headers together: what every packet and message costs on top of
    /// what it carries.
    pub fn headers(self: Traffic) u64 {
        return self.packet_headers + self.message_headers;
    }

    /// Add one link's counts.
    pub fn addChannel(self: *Traffic, stats: *const channel_mod.Stats) void {
        self.packet_headers += stats.header_bytes_sent;
        self.message_headers += stats.message_header_bytes_sent;
        self.ack_only_packets += stats.ack_only_packets;
        for (stats.payload_bytes_sent, 0..) |bytes, slot| {
            const kind: Kind = @fromBackingInt(@intCast(slot));
            switch (kind) {
                .input, .sync_input => self.input += bytes,
                .digest => self.digests += bytes,
                .ping, .pong => self.pings += bytes,
                .actions => self.actions += bytes,
                .cues, .cue_names => self.cues += bytes,
                else => self.other += bytes,
            }
        }
    }

    pub fn add(self: *Traffic, other: Traffic) void {
        self.packet_headers += other.packet_headers;
        self.message_headers += other.message_headers;
        self.input += other.input;
        self.digests += other.digests;
        self.pings += other.pings;
        self.actions += other.actions;
        self.cues += other.cues;
        self.other += other.other;
        self.ack_only_packets += other.ack_only_packets;
    }
};

pub const Peer = struct {
    id: u8,
    slot: u8,
    address: Address,
    channel: Channel,
    joined: bool = false,
    last_heard_ms: u64,
    last_ping_ms: u64 = 0,
    /// Round trip as the pings measure it; the channel's own estimate before
    /// the first pong.
    rtt_ms: f32 = 0,
    pongs: u32 = 0,
    /// The peer's tick as it last said it, and when it said it.
    remote_tick: u64 = 0,
    remote_tick_at_ms: u64 = 0,
    /// The peer's tick minus ours, as estimated from the last pong: positive
    /// when it is ahead.
    tick_offset: i64 = 0,
    /// Which copy of the game it has, as it said when it joined, or as the
    /// host's welcome said; null for a zigame before 1.1.0.
    about: ?About = null,
};

const OwnedMessage = struct {
    peer: u8,
    slot: u8,
    kind: Kind,
    bytes: []u8,
};

pub const Error = error{
    OutOfMemory,
    /// Sent to a peer id the session has not got.
    NoSuchPeer,
    /// The channel's reliable window is full for that peer.
    WindowFull,
    /// The transport refused (the log has it).
    SendFailed,
    /// A client tried something only the host does.
    NotTheHost,
};

pub const NetSession = struct {
    allocator: Allocator,
    transport: Transport,
    game_id: u64,
    role: Role,
    /// This peer's id (the host is 1; a client learns its own from `welcome`).
    local_id: u8 = 0,
    /// This peer's player slot (the host is 1).
    local_slot: u8 = 0,
    max_players: u8,
    /// The sync model this side plays (`wireModel`): a joiner names it in its
    /// `hello`, a host refuses a hello naming another. 0 names none.
    model: u8 = 0,
    /// A joiner the host refused for its model: the host's (`wireModel`).
    refused_model: u8 = 0,
    /// A joiner the host refused for its version of the game: the host's
    /// `protocol_version`, and which copy it has.
    refused_version: u16 = 0,
    refused_about: ?About = null,
    /// Which copy of the game this side has: said in its `hello`, its
    /// `welcome` and to a joiner it turns away. A bare session says nothing.
    about: About = .{},
    /// The host's sync model as its `welcome` named it (`wireModel`; 0 before
    /// the welcome, or from a host that names none). A joiner whose hello
    /// named none plays this one.
    host_model: u8 = 0,
    peers: std.ArrayList(Peer) = .empty,
    /// The host's address, for a client.
    host_address: ?Address = null,
    /// A client has sent `hello` and has no answer yet.
    joining: bool = false,
    last_hello_ms: u64 = 0,
    /// The host's `start` has been sent or received.
    started: bool = false,
    /// How many players the match started with (the host's count at `start`).
    started_players: u8 = 0,
    /// What the host chose for the match, carried by `start` so every side
    /// makes its model from the same numbers: lockstep's input delay in its
    /// ticks (0: picked from the round trip) and the host's worst round trip
    /// in milliseconds. The host sets them before `start`; a client reads
    /// them once `started`. A side that picked its own from its own round
    /// trip could start with fewer empty frames than another, and a press in
    /// those first ticks was then a desync (`live_tests.zig`).
    match_delay: u8 = 0,
    match_rtt_ms: u16 = 0,
    /// The match's digest interval in fixed steps (0: the model's default),
    /// carried by `start` like the delay, so every side compares digests at
    /// the same ticks whatever it was started with.
    match_digest_interval: u16 = 0,
    /// The match admits players after `start` and plays on when one leaves
    /// (state sync's drop-in, `Live.Options.max_players > expected_players`).
    /// The host sets it before `start`, which carries it, so a client knows too
    /// and does not stop when another client leaves.
    match_drop_in: bool = false,
    /// What the players' actions roll with in this match (`actions.Action.seed`):
    /// the host draws it before `start`, which carries it.
    match_luck: u32 = 0,
    /// The local tick, as the driver last said (`setTick`); carried in pings.
    tick: u64 = 0,
    events: std.ArrayList(Event) = .empty,
    events_head: usize = 0,
    inbox: std.ArrayList(OwnedMessage) = .empty,
    inbox_head: usize = 0,
    last_delivered: ?[]u8 = null,
    /// Side-channel inbox for game-level `.custom` messages (never swallowed by sync models).
    custom_inbox: std.ArrayList(OwnedMessage) = .empty,
    custom_head: usize = 0,
    last_custom: ?[]u8 = null,
    /// Side-channel inbox for `procgen/edit_sync.zig` messages (never swallowed by sync models).
    edit_inbox: std.ArrayList(OwnedMessage) = .empty,
    edit_head: usize = 0,
    last_edit: ?[]u8 = null,
    /// What each peer (by id) has waiting in each inbox, against `InboxLimit`.
    pending: [3][256]Pending = @splat(@splat(.{})),
    /// By slot, 0 unused (`seated`).
    slots_taken: [max_peers + 1]bool = @splat(false),
    next_peer_id: u8 = 2,
    /// Bytes sent on links to peers that have since been dropped, so the
    /// total survives a leave.
    retired_bytes_sent: u64 = 0,
    /// The same links' `Traffic`, for the same reason.
    retired_traffic: Traffic = .{},
    keepalive_ms: u64 = 250,
    timeout_ms: u64 = 5000,
    hello_resend_ms: u64 = 500,
    stats: Stats = .{},

    /// Host a session on `transport`, as peer 1 in slot 1.
    pub fn host(allocator: Allocator, transport: Transport, game_id: u64, max_players: u8) NetSession {
        var self = NetSession{
            .allocator = allocator,
            .transport = transport,
            .game_id = game_id,
            .role = .host,
            .local_id = 1,
            .local_slot = 1,
            .max_players = @min(max_players, max_peers),
        };
        self.slots_taken[1] = true;
        return self;
    }

    /// **A dedicated server** (`net/server.zig`): a host with no player of
    /// its own (`local_slot` 0). Every slot 1 … `max_players` is a joiner's,
    /// it counts only them, and its `start` gives the match all its slots.
    pub fn serve(allocator: Allocator, transport: Transport, game_id: u64, max_players: u8) NetSession {
        var self = host(allocator, transport, game_id, max_players);
        self.local_slot = 0;
        self.slots_taken[1] = false;
        return self;
    }

    /// Join the session hosted at `host_address`. The `hello` goes out on the
    /// first `update`; `nextEvent` answers `joined` or `refused`.
    pub fn join(allocator: Allocator, transport: Transport, game_id: u64, host_address: Address) error{OutOfMemory}!NetSession {
        var self = NetSession{
            .allocator = allocator,
            .transport = transport,
            .game_id = game_id,
            .role = .client,
            .max_players = max_peers,
            .host_address = host_address,
            .joining = true,
        };
        try self.peers.append(allocator, .{
            .id = 1,
            .slot = 1,
            .address = host_address,
            .channel = Channel.init(allocator, transport, host_address, game_id),
            .last_heard_ms = 0,
        });
        return self;
    }

    pub fn deinit(self: *NetSession) void {
        for (self.peers.items) |*peer| peer.channel.deinit();
        self.peers.deinit(self.allocator);
        self.events.deinit(self.allocator);
        for (self.inbox.items[self.inbox_head..]) |item| self.allocator.free(item.bytes);
        self.inbox.deinit(self.allocator);
        if (self.last_delivered) |bytes| self.allocator.free(bytes);
        for (self.custom_inbox.items[self.custom_head..]) |item| self.allocator.free(item.bytes);
        self.custom_inbox.deinit(self.allocator);
        if (self.last_custom) |bytes| self.allocator.free(bytes);
        for (self.edit_inbox.items[self.edit_head..]) |item| self.allocator.free(item.bytes);
        self.edit_inbox.deinit(self.allocator);
        if (self.last_edit) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    /// The driver's current tick, carried in the next ping.
    pub fn setTick(self: *NetSession, tick: u64) void {
        self.tick = tick;
    }

    /// Whether this peer is in the game (the host always is).
    pub fn isJoined(self: *const NetSession) bool {
        return self.role == .host or self.local_slot != 0;
    }

    /// Players in the session: the host counts itself and every joined peer;
    /// a client knows the count the host said at `start`, and before that
    /// itself plus the host once it is in (the other clients it only hears
    /// of, `peer_joined`).
    pub fn playerCount(self: *const NetSession) u8 {
        if (self.role == .client) {
            if (self.started) return self.started_players;
            var count: u8 = if (self.isJoined()) 1 else 0;
            for (self.peers.items) |peer| {
                if (peer.joined) count += 1;
            }
            return count;
        }
        // A server (`serve`, slot 0) is nobody's player.
        var count: u8 = @intFromBool(self.local_slot != 0);
        for (self.peers.items) |peer| {
            if (peer.joined) count += 1;
        }
        return count;
    }

    /// The slots with a player on them, a bit each from slot 1. The host gives them out;
    /// a client is told who was there before it (`welcome`, `peer_joined`), who comes and
    /// who goes.
    pub fn seated(self: *const NetSession) u32 {
        var bits: u32 = 0;
        for (self.slots_taken[1..], 0..) |taken, index| {
            if (taken) bits |= @as(u32, 1) << @intCast(index);
        }
        return bits;
    }

    pub fn peerById(self: *NetSession, id: u8) ?*Peer {
        for (self.peers.items) |*peer| {
            if (peer.id == id) return peer;
        }
        return null;
    }

    /// A peer id no one here holds (2 to 255: 0 is a stranger, 1 the host).
    /// The counter wraps after 254 joins; an id a player still holds is
    /// skipped, so a newcomer never takes over a player's inputs or its
    /// `bye` (at most `max_peers` ids are held, so one is always free).
    fn freshPeerId(self: *NetSession) u8 {
        while (true) {
            const id = self.next_peer_id;
            self.next_peer_id +%= 1;
            if (self.next_peer_id < 2) self.next_peer_id = 2;
            if (self.peerById(id) == null) return id;
        }
    }

    /// **Everything this side sent, by what it was for**, every link
    /// together (the dropped ones too); `total()` is `stats.bytes_sent` as of
    /// the last `update`.
    pub fn traffic(self: *const NetSession) Traffic {
        var out = self.retired_traffic;
        for (self.peers.items) |*peer| out.addChannel(&peer.channel.stats);
        return out;
    }

    /// The host's link, for a client.
    pub fn hostPeer(self: *NetSession) ?*Peer {
        if (self.role == .host) return null;
        return self.peerById(1);
    }

    /// The RTT to the host (a client) or the largest RTT to any peer (the host).
    pub fn worstRttMs(self: *const NetSession) f32 {
        var worst: f32 = 0;
        for (self.peers.items) |peer| {
            if (!peer.joined) continue;
            const rtt = if (peer.pongs > 0) peer.rtt_ms else peer.channel.rtt_ms;
            worst = @max(worst, rtt);
        }
        return worst;
    }

    /// **The host begins the match**: every joined peer is told, and everyone
    /// counts ticks from 0 from here. Host only.
    pub fn start(self: *NetSession, now_ms: u64) Error!void {
        if (self.role != .host) return error.NotTheHost;
        self.started = true;
        // A server starts alone, for every slot it has.
        self.started_players = if (self.local_slot == 0) self.max_players else self.playerCount();
        const body = self.startBody();
        try self.broadcast(.start, &body, true);
        try self.events.append(self.allocator, .{ .started = .{ .players = self.started_players } });
        _ = now_ms;
    }

    /// `start`'s body: the player count, the match's delay, the host's round
    /// trip, whether players may drop in and out, the digest interval, what
    /// its actions roll with.
    fn startBody(self: *const NetSession) [11]u8 {
        var body: [11]u8 = @splat(0);
        body[0] = self.started_players;
        body[1] = self.match_delay;
        std.mem.writeInt(u16, body[2..4], self.match_rtt_ms, .little);
        body[4] = @intFromBool(self.match_drop_in);
        std.mem.writeInt(u16, body[5..7], self.match_digest_interval, .little);
        std.mem.writeInt(u32, body[7..11], self.match_luck, .little);
        return body;
    }

    /// Send a sync-model message to one peer.
    pub fn send(self: *NetSession, peer_id: u8, kind: Kind, bytes: []const u8, reliable: bool) Error!void {
        const peer = self.peerById(peer_id) orelse return error.NoSuchPeer;
        return sendOn(&peer.channel, kind, bytes, reliable);
    }

    /// Reliable messages `peer_id`'s link takes before `error.WindowFull`.
    pub fn reliableRoom(self: *NetSession, peer_id: u8) usize {
        const peer = self.peerById(peer_id) orelse return 0;
        return peer.channel.reliableRoom();
    }

    /// Send to every joined peer.
    pub fn broadcast(self: *NetSession, kind: Kind, bytes: []const u8, reliable: bool) Error!void {
        return self.relay(0, kind, bytes, reliable);
    }

    /// Send to every joined peer but `from` — how the host passes one
    /// client's message to the others. A peer that cannot take it (a full
    /// window) costs the others nothing: each is tried, and the first error
    /// comes back after.
    pub fn relay(self: *NetSession, from: u8, kind: Kind, bytes: []const u8, reliable: bool) Error!void {
        var first: ?Error = null;
        for (self.peers.items) |*peer| {
            if (!peer.joined or peer.id == from) continue;
            sendOn(&peer.channel, kind, bytes, reliable) catch |err| {
                if (first == null) first = err;
            };
        }
        if (first) |err| return err;
    }

    /// Tell the others that `whom` came or went. One whose window is full does not
    /// hear it, and that is all: who came is let in, and who went is gone.
    fn tellOthers(self: *NetSession, whom: u8, kind: Kind, bytes: []const u8) error{OutOfMemory}!void {
        self.relay(whom, kind, bytes, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    fn sendOn(channel: *Channel, kind: Kind, bytes: []const u8, reliable: bool) Error!void {
        const result = if (reliable) channel.sendReliable(@backingInt(kind), bytes) else channel.sendUnreliable(@backingInt(kind), bytes);
        result catch |err| switch (err) {
            error.MessageTooLarge => return error.SendFailed,
            error.WindowFull => return error.WindowFull,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// **One pump**: take every datagram, run the handshake and keepalive,
    /// time peers out, then flush every link. Call it once per frame with
    /// the clock the session lives by.
    pub fn update(self: *NetSession, now_ms: u64) Error!void {
        self.transport.poll();
        var buffer: [transport_mod.max_datagram]u8 = undefined;
        while (self.transport.receive(&buffer)) |datagram| {
            self.stats.packets_received += 1;
            self.stats.bytes_received += datagram.bytes.len;
            try self.accept(now_ms, datagram);
        }
        try self.handshake(now_ms);
        try self.keepalive(now_ms);
        try self.timeouts(now_ms);
        for (self.peers.items) |*peer| {
            const sent = peer.channel.flush(now_ms) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            self.stats.packets_sent += sent;
        }
        self.stats.bytes_sent = self.retired_bytes_sent;
        for (self.peers.items) |*peer| self.stats.bytes_sent += peer.channel.stats.bytes_sent;
    }

    fn accept(self: *NetSession, now_ms: u64, datagram: transport_mod.Datagram) Error!void {
        var index: ?usize = null;
        for (self.peers.items, 0..) |*peer, position| {
            if (peer.address.eql(datagram.from)) {
                index = position;
                break;
            }
        }
        if (index == null) {
            // A stranger: the host takes a hello from one; nobody else does.
            if (self.role != .host or self.peers.items.len >= max_peers + 2) {
                self.stats.strays += 1;
                return;
            }
            try self.peers.append(self.allocator, .{
                .id = 0,
                .slot = 0,
                .address = datagram.from,
                .channel = Channel.init(self.allocator, self.transport, datagram.from, self.game_id),
                .last_heard_ms = now_ms,
            });
            index = self.peers.items.len - 1;
        }
        const peer = &self.peers.items[index.?];
        peer.channel.accept(now_ms, datagram.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // Not ours, another game, cut short: a stranger after all.
                const stranger = !peer.joined and peer.id == 0;
                if (stranger) self.dropPeer(index.?);
                self.stats.strays += 1;
                // A joiner with another version of the game hears why.
                if (stranger and self.role == .host and (err == error.WrongVersion or err == error.WrongGame)) try self.turnAway(datagram);
                return;
            },
        };
        peer.last_heard_ms = now_ms;
        // Take every message the packet delivered.
        const peer_index = index.?;
        var saw_hello = false;
        while (self.peers.items[peer_index].channel.next()) |message| {
            const kind: Kind = @fromBackingInt(@intCast(message.channel));
            if (kind == .hello) saw_hello = true;
            try self.handle(now_ms, peer_index, kind, message.bytes);
            if (peer_index >= self.peers.items.len) return;
        }
        // A stranger's first packet must carry a hello; otherwise drop it so
        // unjoined headers cannot hold peer slots for timeout_ms. When a hello
        // was refused (full or not a host), flush the refusal first so the
        // joiner hears the reason before the temporary entry is dropped.
        if (peer_index < self.peers.items.len and !self.peers.items[peer_index].joined and self.peers.items[peer_index].id == 0) {
            if (saw_hello) {
                _ = self.peers.items[peer_index].channel.flush(now_ms) catch {};
            } else {
                self.stats.strays += 1;
            }
            self.dropPeer(peer_index);
        }
    }

    /// A stranger's packet on another protocol version or for another game:
    /// when it is a hello, the refusal goes back in words it can read
    /// (`answerOther`) and the host hears whom it turned away. Nothing of it
    /// is kept.
    fn turnAway(self: *NetSession, datagram: transport_mod.Datagram) Error!void {
        var out: [other_answer_len]u8 = undefined;
        const answer = answerOther(&out, datagram.bytes, self.game_id, channel_mod.protocol_version, &self.about) orelse return;
        self.transport.send(datagram.from, answer.bytes) catch {};
        self.stats.packets_sent += 1;
        self.retired_bytes_sent += answer.bytes.len;
        self.retired_traffic.packet_headers += channel_mod.header_len;
        self.retired_traffic.message_headers += channel_mod.message_header_len;
        self.retired_traffic.other += answer.bytes.len - channel_mod.header_len - channel_mod.message_header_len;
        try self.events.append(self.allocator, .{ .turned_away = .{
            .address = datagram.from,
            .version = answer.version,
            .about = answer.about,
            .other_game = answer.reason == .other_game,
        } });
    }

    fn handle(self: *NetSession, now_ms: u64, peer_index: usize, kind: Kind, bytes: []const u8) Error!void {
        const peer = &self.peers.items[peer_index];
        switch (kind) {
            .hello => {
                if (self.role != .host) {
                    try sendOn(&peer.channel, .refuse, &.{@backingInt(RefuseReason.not_a_host)}, true);
                    return;
                }
                if (peer.joined) {
                    try sendOn(&peer.channel, .refuse, &.{@backingInt(RefuseReason.already_joined)}, true);
                    return;
                }
                // The hello's second byte is the joiner's model; a joiner
                // that names none (0, or a one-byte hello) plays the host's,
                // which its welcome names.
                const asked: u8 = if (bytes.len >= 2) bytes[1] else 0;
                if (self.model != 0 and asked != 0 and asked != self.model) {
                    try sendOn(&peer.channel, .refuse, &.{ @backingInt(RefuseReason.wrong_model), self.model }, true);
                    try self.events.append(self.allocator, .{ .turned_away = .{ .address = peer.address, .model = asked } });
                    return;
                }
                const slot = self.freeSlot() orelse {
                    try sendOn(&peer.channel, .refuse, &.{@backingInt(RefuseReason.full)}, true);
                    return;
                };
                peer.id = self.freshPeerId();
                peer.slot = slot;
                peer.joined = true;
                peer.channel.local_peer = self.local_id;
                peer.about = saidIn(bytes, about_in_hello);
                self.slots_taken[slot] = true;
                var welcome: [about_in_welcome + about_mod.max_len]u8 = undefined;
                welcome[0] = peer.id;
                welcome[1] = slot;
                welcome[2] = self.playerCount();
                std.mem.writeInt(u64, welcome[3..11], self.tick, .little);
                // The host's own slot: 0 for a server, which is nobody's player.
                welcome[11] = self.local_slot;
                // The host's model (since protocol 5): what a joiner that
                // named none plays.
                welcome[12] = self.model;
                const said = self.about.write(welcome[about_in_welcome..]);
                try sendOn(&peer.channel, .welcome, welcome[0 .. about_in_welcome + said.len], true);
                // The others hear of the newcomer, and the newcomer of the others.
                const joined_body = [_]u8{ peer.id, slot };
                const new_id = peer.id;
                try self.tellOthers(new_id, .peer_joined, &joined_body);
                for (self.peers.items) |*other| {
                    if (!other.joined or other.id == new_id) continue;
                    const body = [_]u8{ other.id, other.slot };
                    try self.send(new_id, .peer_joined, &body, true);
                }
                if (self.started) {
                    const body = self.startBody();
                    try self.send(new_id, .start, &body, true);
                }
                try self.events.append(self.allocator, .{ .peer_joined = .{ .peer = new_id, .slot = slot } });
            },
            .welcome => {
                if (self.role != .client or bytes.len < 11) return;
                const given_id = bytes[0];
                const given_slot = bytes[1];
                const given_players = bytes[2];
                if (given_id < 2 or given_slot < 1 or given_slot > max_peers or given_players < 1 or given_players > max_peers) return;
                self.local_id = given_id;
                self.local_slot = given_slot;
                self.joining = false;
                peer.joined = true;
                peer.channel.local_peer = self.local_id;
                peer.remote_tick = std.mem.readInt(u64, bytes[3..11], .little);
                peer.remote_tick_at_ms = now_ms;
                if (bytes.len >= 12 and bytes[11] <= max_peers) peer.slot = bytes[11];
                self.slots_taken[given_slot] = true;
                if (peer.slot != 0) self.slots_taken[peer.slot] = true;
                if (bytes.len >= 13) self.host_model = bytes[12];
                peer.about = saidIn(bytes, about_in_welcome);
                try self.events.append(self.allocator, .{ .joined = .{ .peer = self.local_id, .slot = self.local_slot, .players = given_players } });
            },
            .refuse => {
                if (self.role != .client) return;
                self.joining = false;
                const reason: RefuseReason = if (bytes.len >= 1) @fromBackingInt(@intCast(bytes[0])) else .full;
                if (reason == .wrong_model and bytes.len >= 2) self.refused_model = bytes[1];
                if (refusesTheCopy(reason) and bytes.len >= about_in_refusal) {
                    self.refused_version = std.mem.readInt(u16, bytes[1..3], .little);
                    self.refused_about = saidIn(bytes, about_in_refusal);
                }
                try self.events.append(self.allocator, .{ .refused = reason });
            },
            .ping => {
                if (!peer.joined or bytes.len < 16) return;
                var pong: [16]u8 = undefined;
                @memcpy(pong[0..8], bytes[0..8]);
                std.mem.writeInt(u64, pong[8..16], self.tick, .little);
                peer.remote_tick = std.mem.readInt(u64, bytes[8..16], .little);
                peer.remote_tick_at_ms = now_ms;
                try sendOn(&peer.channel, .pong, &pong, false);
            },
            .pong => {
                if (!peer.joined or bytes.len < 16) return;
                const sent_ms = std.mem.readInt(u64, bytes[0..8], .little);
                const rtt_clamped_ms = @min(now_ms -| sent_ms, 600_000);
                const rtt: f32 = @floatFromInt(rtt_clamped_ms);
                peer.rtt_ms = if (peer.pongs == 0) rtt else peer.rtt_ms * 0.8 + rtt * 0.2;
                peer.pongs += 1;
                peer.remote_tick = std.mem.readInt(u64, bytes[8..16], .little);
                peer.remote_tick_at_ms = now_ms;
                // Their tick now is the tick they had plus half a trip.
                const half_trip_ticks: i128 = @intFromFloat(@round(peer.rtt_ms / 2 * 1000 / @as(f32, @floatFromInt(tick_us))));
                const offset: i128 = @as(i128, peer.remote_tick) + half_trip_ticks - @as(i128, self.tick);
                peer.tick_offset = @intCast(std.math.clamp(offset, std.math.minInt(i64), std.math.maxInt(i64)));
            },
            .bye => {
                if (!peer.joined) return;
                const id = peer.id;
                const slot = peer.slot;
                self.dropPeer(peer_index);
                try self.noteLeft(id, slot, .bye);
            },
            .peer_joined => {
                if (self.role != .client or bytes.len < 2) return;
                if (bytes[1] < 1 or bytes[1] > max_peers) return;
                self.slots_taken[bytes[1]] = true;
                try self.events.append(self.allocator, .{ .peer_joined = .{ .peer = bytes[0], .slot = bytes[1] } });
            },
            .peer_left => {
                if (self.role != .client or bytes.len < 3) return;
                const reason = std.enums.fromInt(LeaveReason, bytes[2]) orelse return;
                if (bytes[1] <= max_peers) self.slots_taken[bytes[1]] = false;
                try self.events.append(self.allocator, .{ .peer_left = .{ .peer = bytes[0], .slot = bytes[1], .reason = reason } });
            },
            .start => {
                if (self.role != .client or !peer.joined) return;
                const given_players = if (bytes.len >= 1) bytes[0] else self.playerCount();
                if (given_players < 1 or given_players > max_peers) return;
                self.started = true;
                self.started_players = @max(given_players, self.local_slot);
                if (bytes.len >= 4) {
                    self.match_delay = bytes[1];
                    self.match_rtt_ms = std.mem.readInt(u16, bytes[2..4], .little);
                }
                if (bytes.len >= 5) self.match_drop_in = bytes[4] & 1 != 0;
                if (bytes.len >= 7) self.match_digest_interval = std.mem.readInt(u16, bytes[5..7], .little);
                if (bytes.len >= 11) self.match_luck = std.mem.readInt(u32, bytes[7..11], .little);
                try self.events.append(self.allocator, .{ .started = .{ .players = self.started_players } });
            },
            .custom => {
                if (!peer.joined or bytes.len < 3 or bytes.len > transport_mod.max_datagram) return;
                const target_slot = bytes[0];
                const origin_slot = if (self.role == .host) peer.slot else bytes[1];
                const from = peer.id;
                if (self.role == .host) {
                    // Stamp the true sender slot so clients cannot spoof origin_slot.
                    var stamped_buffer: [transport_mod.max_datagram]u8 = undefined;
                    const stamped = stamped_buffer[0..bytes.len];
                    @memcpy(stamped, bytes);
                    stamped[1] = origin_slot;
                    if (target_slot == 0) {
                        // Broadcast from a client: relay to all other clients and deliver locally.
                        self.relay(from, .custom, stamped, true) catch {};
                        try self.keep(.custom, from, origin_slot, .custom, stamped);
                    } else if (target_slot == self.local_slot) {
                        try self.keep(.custom, from, origin_slot, .custom, stamped);
                    } else {
                        // Direct client-to-client message via host star relay.
                        for (self.peers.items) |*other| {
                            if (!other.joined or other.slot != target_slot) continue;
                            self.send(other.id, .custom, stamped, true) catch {};
                            break;
                        }
                    }
                } else {
                    try self.keep(.custom, from, origin_slot, .custom, bytes);
                }
            },
            .edit_world => {
                if (!peer.joined) return;
                try self.keep(.edit, peer.id, peer.slot, kind, bytes);
            },
            .input, .digest, .desync, .snapshot, .roster, .roster_ack, .sync_input, .actions, .cues, .cue_names, .loaded => {
                // The sync model's: kept for `nextMessage`, from a joined peer only.
                if (!peer.joined) return;
                try self.keep(.sync, peer.id, peer.slot, kind, bytes);
            },
            // A kind nobody here reads: never kept (it would wait forever).
            else => self.stats.inbox_dropped += 1,
        }
    }

    /// **Keep a message for its reader**, unless `peer` already has its
    /// `InboxLimit` waiting there (then it is dropped and counted).
    fn keep(self: *NetSession, which: Inbox, peer: u8, slot: u8, kind: Kind, bytes: []const u8) Error!void {
        const limit = if (which == .sync) sync_inbox_limit else side_inbox_limit;
        const owed = &self.pending[@backingInt(which)][peer];
        if (owed.messages >= limit.messages or owed.bytes + bytes.len > limit.bytes) {
            self.stats.inbox_dropped += 1;
            return;
        }
        const list = switch (which) {
            .sync => &self.inbox,
            .custom => &self.custom_inbox,
            .edit => &self.edit_inbox,
        };
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try list.append(self.allocator, .{ .peer = peer, .slot = slot, .kind = kind, .bytes = copy });
        owed.messages += 1;
        owed.bytes += @intCast(bytes.len);
    }

    fn freeSlot(self: *NetSession) ?u8 {
        var slot: u8 = 1;
        while (slot <= self.max_players) : (slot += 1) {
            if (!self.slots_taken[slot]) return slot;
        }
        return null;
    }

    fn dropPeer(self: *NetSession, index: usize) void {
        var peer = self.peers.orderedRemove(index);
        if (peer.joined and peer.slot != 0) self.slots_taken[peer.slot] = false;
        self.retired_bytes_sent += peer.channel.stats.bytes_sent;
        self.retired_traffic.addChannel(&peer.channel.stats);
        peer.channel.deinit();
    }

    /// A peer left: tell the others (host) and the driver.
    fn noteLeft(self: *NetSession, id: u8, slot: u8, reason: LeaveReason) Error!void {
        if (self.role == .host) {
            const body = [_]u8{ id, slot, @backingInt(reason) };
            try self.tellOthers(id, .peer_left, &body);
        }
        try self.events.append(self.allocator, .{ .peer_left = .{ .peer = id, .slot = slot, .reason = if (self.role == .client and id == 1) .host_lost else reason } });
    }

    fn handshake(self: *NetSession, now_ms: u64) Error!void {
        if (self.role != .client or !self.joining) return;
        if (self.last_hello_ms != 0 and now_ms - self.last_hello_ms < self.hello_resend_ms) return;
        // Reliable: the channel resends it; this is the timer for a host that
        // is not there yet at all (nothing acks, nothing arrives).
        if (self.last_hello_ms == 0) {
            const host_peer = self.peerById(1) orelse return;
            // It names this side's sync model (since protocol 4), or none
            // (0) to play the host's (since 5), then which copy of the game
            // this is.
            var hello: [about_in_hello + about_mod.max_len]u8 = undefined;
            hello[0] = 1;
            hello[1] = self.model;
            const said = self.about.write(hello[about_in_hello..]);
            try sendOn(&host_peer.channel, .hello, hello[0 .. about_in_hello + said.len], true);
        }
        self.last_hello_ms = now_ms;
    }

    fn keepalive(self: *NetSession, now_ms: u64) Error!void {
        for (self.peers.items) |*peer| {
            if (!peer.joined) continue;
            if (peer.last_ping_ms != 0 and now_ms - peer.last_ping_ms < self.keepalive_ms) continue;
            var ping: [16]u8 = undefined;
            std.mem.writeInt(u64, ping[0..8], now_ms, .little);
            std.mem.writeInt(u64, ping[8..16], self.tick, .little);
            try sendOn(&peer.channel, .ping, &ping, false);
            peer.last_ping_ms = now_ms;
        }
    }

    /// **This side is still there**, though its frame waits for seconds and
    /// nobody calls `update`: without a word from it the others would hold it
    /// for gone after `timeout_ms`. A bare header to each and no `keepalive`:
    /// the pong of a ping would be measured by a clock that stands still for as
    /// long, and call a fast line slow. Nothing is read, and nothing that waits
    /// to be sent goes out.
    pub fn stillHere(self: *NetSession) void {
        for (self.peers.items) |*peer| {
            // Who joins may have been let in and not have read it yet.
            if (!peer.joined and !self.joining) continue;
            peer.channel.sendHeader() catch continue;
            self.stats.packets_sent += 1;
        }
    }

    fn timeouts(self: *NetSession, now_ms: u64) Error!void {
        var index: usize = 0;
        while (index < self.peers.items.len) {
            const peer = &self.peers.items[index];
            // A client's host is waited for while joining: nothing has been
            // heard yet, and that is not a timeout.
            const heard = if (peer.last_heard_ms == 0) now_ms else peer.last_heard_ms;
            if (peer.last_heard_ms == 0 and self.joining) {
                index += 1;
                continue;
            }
            if (now_ms - heard < self.timeout_ms) {
                index += 1;
                continue;
            }
            const id = peer.id;
            const slot = peer.slot;
            const was_joined = peer.joined;
            self.dropPeer(index);
            if (was_joined) try self.noteLeft(id, slot, .timeout);
        }
    }

    /// The next session event, or null.
    pub fn nextEvent(self: *NetSession) ?Event {
        if (self.events_head >= self.events.items.len) {
            self.events.clearRetainingCapacity();
            self.events_head = 0;
            return null;
        }
        const event = self.events.items[self.events_head];
        self.events_head += 1;
        return event;
    }

    /// The next sync-model message, or null. Its bytes live until the next call.
    pub fn nextMessage(self: *NetSession) ?Message {
        return popInbox(self.allocator, &self.inbox, &self.inbox_head, &self.last_delivered, &self.pending[@backingInt(Inbox.sync)]);
    }

    /// The next game-level `.custom` message, or null. Its bytes live until the next call.
    pub fn nextCustomMessage(self: *NetSession) ?Message {
        return popInbox(self.allocator, &self.custom_inbox, &self.custom_head, &self.last_custom, &self.pending[@backingInt(Inbox.custom)]);
    }

    /// The next `procgen/edit_sync` message, or null. Its bytes live until the next call.
    pub fn nextEditMessage(self: *NetSession) ?Message {
        return popInbox(self.allocator, &self.edit_inbox, &self.edit_head, &self.last_edit, &self.pending[@backingInt(Inbox.edit)]);
    }

    /// Send a game-level custom message (`topic`, `data`) reliably to `target_slot`
    /// (`0` = broadcast to all other peers; `1..8` = specific slot).
    pub fn sendCustom(self: *NetSession, target_slot: u8, topic: []const u8, data: []const u8) Error!void {
        if (topic.len > 64 or 3 + topic.len + data.len > 1000) return error.SendFailed;
        var buffer: [1000]u8 = undefined;
        buffer[0] = target_slot;
        buffer[1] = self.local_slot;
        buffer[2] = @intCast(topic.len);
        @memcpy(buffer[3 .. 3 + topic.len], topic);
        @memcpy(buffer[3 + topic.len .. 3 + topic.len + data.len], data);
        const frame = buffer[0 .. 3 + topic.len + data.len];
        if (self.role == .host) {
            if (target_slot == 0) {
                try self.broadcast(.custom, frame, true);
            } else {
                for (self.peers.items) |*peer| {
                    if (!peer.joined or peer.slot != target_slot) continue;
                    try self.send(peer.id, .custom, frame, true);
                    return;
                }
                return error.NoSuchPeer;
            }
        } else {
            try self.send(1, .custom, frame, true);
        }
    }

    fn popInbox(
        allocator: Allocator,
        list: *std.ArrayList(OwnedMessage),
        head: *usize,
        last: *?[]u8,
        pending: *[256]Pending,
    ) ?Message {
        if (last.*) |bytes| {
            allocator.free(bytes);
            last.* = null;
        }
        // A reader that keeps up with a steady flow never finds the list
        // empty: drop the read front now and then, so it cannot grow.
        if (head.* >= 256 and head.* * 2 >= list.items.len) {
            const rest = list.items.len - head.*;
            std.mem.copyForwards(OwnedMessage, list.items[0..rest], list.items[head.*..]);
            list.shrinkRetainingCapacity(rest);
            head.* = 0;
        }
        if (head.* >= list.items.len) {
            list.clearRetainingCapacity();
            head.* = 0;
            return null;
        }
        const item = list.items[head.*];
        head.* += 1;
        last.* = item.bytes;
        const owed = &pending[item.peer];
        owed.messages -|= 1;
        owed.bytes -|= @intCast(item.bytes.len);
        return .{ .peer = item.peer, .slot = item.slot, .kind = item.kind, .bytes = item.bytes };
    }

    /// Say goodbye to every peer (the host: the session ends for all) and
    /// put it on the wire now.
    pub fn leave(self: *NetSession, now_ms: u64) void {
        for (self.peers.items) |*peer| {
            if (!peer.joined) continue;
            sendOn(&peer.channel, .bye, &.{}, true) catch {};
            _ = peer.channel.flush(now_ms) catch {};
        }
    }
};

test {
    _ = span;
    _ = @import("session_tests.zig");
}
