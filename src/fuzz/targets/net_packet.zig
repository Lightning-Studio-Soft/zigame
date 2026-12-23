//! Fuzz target: a network packet (`net/channel.zig`) — the bytes a peer, or
//! anyone who found the port, sends a game. `Channel.accept` must return a
//! verdict on any datagram, and what a channel writes another channel reads
//! back: every message, in order, byte for byte. The wire sub-parsers —
//! `net/input_wire.zig`, `net/state_sync.zig` (`InputMessage`),
//! `procgen/edit_sync.zig` (`decodeEdit` and `EditSync.handleMessage`), and
//! `net/session.zig` (`NetSession.update`) — get the same: a verdict on any
//! bytes and round-trip checks on accepted messages. A joined player's
//! messages (custom, the edit kinds, `bye`, any kind) reach the host past
//! the handshake, and what it keeps for its readers stays within
//! `session.InboxLimit`. What another version's copy says of itself
//! (`net/about.zig`) makes sentences of plain text, and what a host answers it
//! (`session.answerOther`) is a packet that copy reads.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const about_mod = @import("../../net/about.zig");
const channel_mod = @import("../../net/channel.zig");
const input_frame = @import("../../net/input_frame.zig");
const input_wire = @import("../../net/input_wire.zig");
const session_mod = @import("../../net/session.zig");
const sim_network = @import("../../net/sim_network.zig");
const state_sync = @import("../../net/state_sync.zig");
const transport = @import("../../net/transport.zig");
const edit_sync = @import("../../procgen/edit_sync.zig");
const edits_mod = @import("../../procgen/edits.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Channel = channel_mod.Channel;

/// The game every seed is for (`tests/fuzz/net_packet/*` carry it).
pub const game_id: u64 = 0x5EED_CAFE_F00D_0001;

/// A network packet (`net/channel.zig`): the bytes a peer sends a game.
pub const target = Target{
    .name = "net_packet",
    .format = .binary,
    .run = runPacket,
    .max_input_bytes = 4 * transport.max_datagram,
    .dictionary = &.{ "ZGNT", "\x03\x00", "\x00\x00\x00\x00", "\xff\xff", "\x01\x01", "\x00\x02", "\x00\x10", "\x80\x01" },
};

/// The shapes an input message is read against: an ordinary game's map (one
/// page, and the one-page default), a map of 200 actions (several pages) and
/// the most the network carries (`input_frame.max_pages`).
const shapes = [_]input_frame.Shape{
    .{},
    .{ .buttons = 20, .axes = 4 },
    .{ .buttons = 190, .axes = 10 },
    .{ .buttons = input_frame.max_pages * input_frame.page_buttons, .axes = input_frame.max_pages * input_frame.page_axes },
};

/// An input message (lockstep's or rollback's), read against every shape:
/// a verdict on any bytes and, when accepted, the same message after it is
/// written again and read back.
fn inputMessage(allocator: Allocator, bytes: []const u8) anyerror!void {
    for (shapes) |shape| {
        var decoded: input_wire.Message = .{};
        defer decoded.deinit();
        try decoded.widen(allocator, shape);
        input_wire.decode(bytes, &decoded) catch continue;
        // Written again it is never longer than what was read (runs merged,
        // varints at their shortest), so a datagram's worth always fits.
        var buffer: [2 * transport.max_datagram]u8 = undefined;
        const again = input_wire.encode(&decoded, &buffer) catch return common.oracle("net_packet: an input message read whole did not fit when written again", bytes, "");
        var round: input_wire.Message = .{};
        defer round.deinit();
        try round.widen(allocator, shape);
        input_wire.decode(again, &round) catch |err| return common.oracleRefused("net_packet: an input message written again was refused", again, err);
        if (!decoded.eql(&round)) return common.oracle("net_packet: an input message written again read back changed", bytes, again);
    }
}

/// State-sync's `InputMessage`, read against every shape: decode any bytes
/// and round-trip accepted ones, every frame read whole.
fn stateSyncInput(bytes: []const u8) anyerror!void {
    for (shapes) |shape| {
        const decoded = state_sync.InputMessage.decode(bytes, shape) catch continue;
        var pages: [input_frame.max_pages]input_frame.InputFrame = undefined;
        for (0..decoded.count) |index| {
            shape.decode(decoded.frameBytes(index), pages[0..shape.pages()]) catch |err| return common.oracleRefused("net_packet: a state_sync frame its message accepted was refused", bytes, err);
        }
        var buffer: [transport.max_datagram]u8 = undefined;
        const again = decoded.encode(&buffer);
        const round = state_sync.InputMessage.decode(again, shape) catch |err| return common.oracleRefused("net_packet: a state_sync InputMessage written again was refused", again, err);
        if (decoded.newest_tick != round.newest_tick or decoded.count != round.count or decoded.ack_newest != round.ack_newest or decoded.ack_mask != round.ack_mask or !std.mem.eql(u8, decoded.frames, round.frames)) {
            return common.oracle("net_packet: a state_sync InputMessage written again read back changed", bytes, again);
        }
    }
}

/// `procgen/edit_sync.zig`: round-trip `decodeEdit` and pump `EditSync.handleMessage`
/// on untrusted bytes for request, ordered, and log messages.
fn editSyncWire(allocator: Allocator, bytes: []const u8) anyerror!void {
    if (edit_sync.decodeEdit(bytes)) |decoded| {
        if (decoded.problem() != null) {
            return common.oracle("net_packet: decodeEdit accepted an invalid edit", bytes, "");
        }
        var encoded: [edit_sync.edit_bytes]u8 = undefined;
        edit_sync.encodeEdit(decoded, &encoded);
        const round = edit_sync.decodeEdit(&encoded) orelse return common.oracle("net_packet: encodeEdit output was refused by decodeEdit", bytes, &encoded);
        if (round.op != decoded.op or round.shape != decoded.shape) {
            return common.oracle("net_packet: edit_sync edit changed on round-trip", bytes, &encoded);
        }
    }
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 2);
    defer network.destroy();
    const NullSink = struct {
        applied: usize = 0,
        fn apply(ctx: *anyopaque, _: edits_mod.Edit) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.applied += 1;
        }
        fn count(ctx: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.applied;
        }
        fn at(_: *anyopaque, _: usize) edits_mod.Edit {
            return .{};
        }
    };
    var sink_state: NullSink = .{};
    const sink: edit_sync.Sink = .{ .ctx = &sink_state, .apply = NullSink.apply, .count = NullSink.count, .at = NullSink.at };

    var host_net = session_mod.NetSession.host(allocator, network.transport(0), game_id, 4);
    defer host_net.deinit();
    var host_sync = edit_sync.EditSync.init(allocator, &host_net, game_id, sink);
    defer host_sync.deinit();
    try host_sync.handleMessage(.{ .peer = 2, .slot = 2, .kind = edit_sync.kind_request, .bytes = bytes });

    var client_net = try session_mod.NetSession.join(allocator, network.transport(1), game_id, network.transport(0).address());
    defer client_net.deinit();
    var client_sync = edit_sync.EditSync.init(allocator, &client_net, game_id, sink);
    defer client_sync.deinit();
    try client_sync.handleMessage(.{ .peer = 1, .slot = 1, .kind = edit_sync.kind_ordered, .bytes = bytes });
    try client_sync.handleMessage(.{ .peer = 1, .slot = 1, .kind = edit_sync.kind_log, .bytes = bytes });
}

/// What this copy of the game says of itself.
const mine: about_mod.About = .{ .engine = .of("1.1.0"), .version = .of("1.2.0"), .name = .of("Kart") };

/// The end of a `hello`, a `welcome` or a refusal as another copy wrote it:
/// what is read of it is written the same, and what a player is told of it is
/// plain text that fits.
fn otherCopy(bytes: []const u8) anyerror!void {
    const theirs = about_mod.About.read(bytes) orelse return;
    var room: [about_mod.max_len]u8 = undefined;
    const written = theirs.write(&room);
    const again = about_mod.About.read(written) orelse return common.oracle("net_packet: what a copy says of itself, written again, was refused", bytes, written);
    var same = true;
    for ([_]*const about_mod.Text{ &theirs.engine, &theirs.version, &theirs.name }, [_]*const about_mod.Text{ &again.engine, &again.version, &again.name }) |text, other| {
        same = same and std.mem.eql(u8, text.get(), other.get());
    }
    if (!same) return common.oracle("net_packet: what a copy says of itself, written again, read back changed", bytes, written);
    for ([_]bool{ false, true }) |newer| for ([_]bool{ false, true }) |other_game| {
        const other: about_mod.Other = .{ .about = &theirs, .newer = newer, .other_game = other_game };
        for ([_]@TypeOf(&about_mod.joinerWords){ about_mod.joinerWords, about_mod.hostWords }) |words| {
            var buffer: [about_mod.max_words]u8 = undefined;
            const said = words(&buffer, &mine, other);
            for (said) |byte| if (!std.ascii.isPrint(byte)) return common.oracle("net_packet: a stranger's bytes are in what a player is told", bytes, said);
            if (said.len == 0) return common.oracle("net_packet: a player is told nothing of another version", bytes, "");
            // Its version is the only text of its own there: numbers, never a name.
            var parts = std.mem.tokenizeAny(u8, said, " ();:,");
            while (parts.next()) |part| {
                if (std.mem.indexOfScalar(u8, part, '.') == null) continue;
                for (part) |byte| if (byte != '.' and !std.ascii.isDigit(byte)) return common.oracle("net_packet: a player is told an address a stranger made up", bytes, said);
            }
        }
    };
}

/// A packet as one from a copy of another version: when the host answers it,
/// the copy that sent it reads the answer.
fn otherVersion(allocator: Allocator, packet: []const u8) anyerror!void {
    var out: [session_mod.other_answer_len]u8 = undefined;
    const own_version = channel_mod.protocol_version + 1;
    const answer = session_mod.answerOther(&out, packet, game_id +% 1, own_version, &mine) orelse return;
    if (answer.bytes.len > packet.len + about_mod.max_len) return common.oracle("net_packet: an answer to a stranger is far longer than what it sent", packet, answer.bytes);
    // Only a copy of this protocol can be asked to read it here.
    if (answer.version != channel_mod.protocol_version) return;
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 5);
    defer network.destroy();
    const their_game = std.mem.readInt(u64, packet[8..16], .little);
    var joiner = Channel.init(allocator, network.transport(1), .{ .hub = 0 }, their_game);
    defer joiner.deinit();
    joiner.accept(1, answer.bytes) catch |err| return common.oracleRefused("net_packet: a joiner refused the packet that says why it is turned away", answer.bytes, err);
    const message = joiner.next() orelse return common.oracle("net_packet: the answer to another version holds no message", packet, answer.bytes);
    if (message.channel != @backingInt(session_mod.Kind.refuse)) return common.oracle("net_packet: the answer to another version is no refusal", packet, answer.bytes);
}

/// The kinds a joined peer's chunk goes as: a custom message, the three
/// edit kinds, a goodbye, or whatever kind the chunk's first byte names.
const joined_kinds = [_]?u8{ 32, 40, 41, 42, 6, null };

/// `net/session.zig` past the handshake: a JOINED peer's messages, where a
/// custom message, an edit or a goodbye from a player is believed. The host
/// takes each chunk of the input as one message of a kind from
/// `joined_kinds`; its edit sync reads the edits it keeps, and what it
/// keeps for its readers stays within `session.InboxLimit`.
fn joinedPeer(allocator: Allocator, input: []const u8) anyerror!void {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 4);
    defer network.destroy();
    var host = session_mod.NetSession.host(allocator, network.transport(0), game_id, 4);
    defer host.deinit();
    var client = try session_mod.NetSession.join(allocator, network.transport(1), game_id, network.transport(0).address());
    defer client.deinit();
    var now_ms: u64 = 1;
    while (now_ms < 50 and !client.isJoined()) : (now_ms += 1) {
        network.advance(1);
        try host.update(now_ms);
        try client.update(now_ms);
    }
    if (!client.isJoined()) return common.oracle("net_packet: a client on a clean wire never joined", "", "");
    const NullSink = struct {
        applied: usize = 0,
        fn apply(ctx: *anyopaque, _: edits_mod.Edit) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.applied += 1;
        }
        fn count(ctx: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.applied;
        }
        fn at(_: *anyopaque, _: usize) edits_mod.Edit {
            return .{};
        }
    };
    var sink_state: NullSink = .{};
    var host_sync = edit_sync.EditSync.init(allocator, &host, game_id, .{ .ctx = &sink_state, .apply = NullSink.apply, .count = NullSink.count, .at = NullSink.at });
    defer host_sync.deinit();
    var pos: usize = 0;
    var index: usize = 0;
    while (pos < input.len and index < 64) : (index += 1) {
        const len = @min(input.len - pos, 1 + (input[pos] % 61));
        const chunk = input[pos .. pos + len];
        pos += len;
        const kind: u8 = joined_kinds[index % joined_kinds.len] orelse chunk[0];
        client.send(1, @fromBackingInt(kind), chunk, index % 3 != 0) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
    }
    for (0..3) |_| {
        now_ms += 1;
        network.advance(1);
        client.update(now_ms) catch {};
        host.update(now_ms) catch {};
        while (host.nextEvent()) |event| try host_sync.handleEvent(event);
        while (host.nextEditMessage()) |message| try host_sync.handleMessage(message);
        if (host.custom_inbox.items.len - host.custom_head > session_mod.side_inbox_limit.messages or host.inbox.items.len - host.inbox_head > session_mod.sync_inbox_limit.messages) {
            return common.oracle("net_packet: a joined peer made the host keep more than its inbox limit", "", "");
        }
        while (host.nextMessage()) |_| {}
        while (host.nextCustomMessage()) |_| {}
    }
}

fn runPacket(allocator: Allocator, input: []const u8) anyerror!void {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    var receiver = Channel.init(allocator, network.transport(0), .{ .hub = 1 }, game_id);
    defer receiver.deinit();
    var peer = Channel.init(allocator, network.transport(1), .{ .hub = 0 }, game_id);
    defer peer.deinit();

    // 1. The input as one datagram from the peer: a verdict, never a panic,
    //    and whatever it delivered is taken.
    const datagram_slice = input[0..@min(input.len, transport.max_datagram)];
    const accepted = if (receiver.accept(0, datagram_slice)) true else |_| false;
    while (receiver.next()) |message| {
        try inputMessage(allocator, message.bytes);
        try stateSyncInput(message.bytes);
        try editSyncWire(allocator, message.bytes);
    }
    // The input itself as sub-protocol payloads and a raw session datagram, so
    // the fuzzer reaches those parsers without wrapping a packet around them.
    try inputMessage(allocator, datagram_slice);
    try stateSyncInput(datagram_slice);
    try editSyncWire(allocator, datagram_slice);
    try otherCopy(datagram_slice);
    if (datagram_slice.len > channel_mod.header_len) try otherCopy(datagram_slice[channel_mod.header_len..]);
    try otherVersion(allocator, datagram_slice);
    {
        const session_net = try sim_network.SimNetwork.create(allocator, 2, .{}, 3);
        defer session_net.destroy();
        var host_session = session_mod.NetSession.host(allocator, session_net.transport(0), game_id, 4);
        defer host_session.deinit();
        session_net.transport(1).send(session_net.transport(0).address(), datagram_slice) catch {};
        host_session.update(0) catch {};
    }
    // The input as a joined player's messages: past the handshake.
    try joinedPeer(allocator, input);
    // 2. What it acknowledges is a packet the peer takes in turn.
    _ = try receiver.flush(1);
    var buffer: [transport.max_datagram]u8 = undefined;
    while (network.transport(1).receive(&buffer)) |datagram| {
        peer.accept(1, datagram.bytes) catch |err| return common.oracleRefused("net_packet: the peer refused a packet the channel wrote", datagram.bytes, err);
    }

    // 3. The input as MESSAGES: chunks sent by the peer, reliable and
    //    unreliable in turn, come out of a clean receiver as sent — each kind
    //    in its own order (a packet carries its unreliable messages first).
    //    Clean, because the receiver above has already believed the input's
    //    own sequence numbers, and a fresh peer's would read as duplicates.
    var clean = Channel.init(allocator, network.transport(0), .{ .hub = 1 }, game_id);
    defer clean.deinit();
    var sent_reliable: std.ArrayList([]const u8) = .empty;
    defer sent_reliable.deinit(allocator);
    var sent_unreliable: std.ArrayList([]const u8) = .empty;
    defer sent_unreliable.deinit(allocator);
    var pos: usize = 0;
    var index: usize = 0;
    while (pos < input.len and index < 40) : (index += 1) {
        const len = @min(input.len - pos, 1 + (input[pos] % 197));
        const chunk = input[pos .. pos + len];
        if (index % 2 == 0) {
            peer.sendReliable(@intCast(index % 7), chunk) catch |err| switch (err) {
                error.WindowFull => break,
                else => return err,
            };
            try sent_reliable.append(allocator, chunk);
        } else {
            try peer.sendUnreliable(@intCast(index % 7), chunk);
            try sent_unreliable.append(allocator, chunk);
        }
        pos += len;
    }
    _ = try peer.flush(2);
    while (network.transport(0).receive(&buffer)) |datagram| {
        clean.accept(2, datagram.bytes) catch |err| return common.oracleRefused("net_packet: the receiver refused a packet the channel wrote", datagram.bytes, err);
    }
    var reliable_index: usize = 0;
    var unreliable_index: usize = 0;
    while (clean.next()) |message| {
        if (message.reliable) {
            if (reliable_index >= sent_reliable.items.len) return common.oracle("net_packet: more reliable messages came out than went in", "", message.bytes);
            if (!std.mem.eql(u8, message.bytes, sent_reliable.items[reliable_index])) return common.oracle("net_packet: a reliable message came out changed", sent_reliable.items[reliable_index], message.bytes);
            reliable_index += 1;
        } else {
            if (unreliable_index >= sent_unreliable.items.len) return common.oracle("net_packet: more unreliable messages came out than went in", "", message.bytes);
            if (!std.mem.eql(u8, message.bytes, sent_unreliable.items[unreliable_index])) return common.oracle("net_packet: an unreliable message came out changed", sent_unreliable.items[unreliable_index], message.bytes);
            unreliable_index += 1;
        }
    }
    if (reliable_index != sent_reliable.items.len) return common.oracle("net_packet: a reliable message the peer sent never came out", sent_reliable.items[reliable_index], "");
    if (unreliable_index != sent_unreliable.items.len) return common.oracle("net_packet: an unreliable message the peer sent never came out", sent_unreliable.items[unreliable_index], "");
    if (!accepted) return error.Refused;
}
