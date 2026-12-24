//! Fuzz target: a network packet (`net/channel.zig`) — the bytes a peer, or
//! anyone who found the port, sends a game. `Channel.accept` must return a
//! verdict on any datagram, and what a channel writes another channel reads
//! back: every message, in order, byte for byte. The wire sub-parsers —
//! `net/input_wire.zig`, `net/state_sync.zig` (`InputMessage`),
//! `net/actions.zig` (what a client's player started, what the host answers),
//! `net/cues.zig` (what a client is to show, the names it is told),
//! `net/roster.zig` and `net/description.zig` (what appears and what goes),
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
const actions = @import("../../net/actions.zig");
const channel_mod = @import("../../net/channel.zig");
const cues = @import("../../net/cues.zig");
const Description = @import("../../net/description.zig").Description;
const input_frame = @import("../../net/input_frame.zig");
const input_wire = @import("../../net/input_wire.zig");
const quantize = @import("../../net/quantize.zig");
const roster = @import("../../net/roster.zig");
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

/// `net/actions.zig`: a client's list of what its player started, and the
/// host's answers inside a snapshot.
fn actionsWire(bytes: []const u8) anyerror!void {
    var reader = quantize.BitReader.init(bytes);
    if (actions.readAnswers(&reader) catch null) |answers| {
        for (answers.refused[0..answers.refused_count]) |*refusal| {
            if (refusal.number == 0 or refusal.number > answers.up_to or answers.refusalOf(refusal.number) == null) return common.oracle("net_packet: an answer refuses an action past the ones it decides", bytes, "");
        }
    }
    var list: [actions.max_undecided]actions.Incoming = undefined;
    const read = actions.decode(bytes, &list) orelse return;
    var buffer: [actions.max_undecided * (actions.max_data_len + 32)]u8 = undefined;
    const again = actions.encode(&buffer, read) orelse return common.oracle("net_packet: actions read whole did not fit when written again", bytes, "");
    var round: [actions.max_undecided]actions.Incoming = undefined;
    const reread = actions.decode(again, &round) orelse return common.oracle("net_packet: actions written again were refused", bytes, again);
    if (read.len != reread.len) return common.oracle("net_packet: actions written again read back changed", bytes, again);
    for (read, reread) |*one, *other| {
        if (one.number != other.number or one.tick != other.tick or one.phase != other.phase or one.name != other.name or one.target != other.target or !std.mem.eql(u8, one.data.slice(), other.data.slice())) {
            return common.oracle("net_packet: an action written again read back changed", bytes, again);
        }
    }
}

/// `net/roster.zig` and `net/description.zig`: what a client is told of who
/// appeared and went, cut in two as messages would; and any bytes told as a
/// description come out as they went in.
fn rosterWire(allocator: Allocator, bytes: []const u8) anyerror!void {
    var listener = roster.Listener.init(allocator);
    defer listener.deinit();
    for ([_][]const u8{ bytes[0 .. bytes.len / 2], bytes[bytes.len / 2 ..] }) |half| {
        try listener.take(half);
        while (try listener.next()) |entry| {
            switch (entry.what) {
                .spawn, .shown => |description| try described(description),
                else => {},
            }
        }
    }
    try described(bytes);

    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    for (0..2) |_| _ = try teller.spawn(bytes, 7);
    const stays: roster.Stays = switch (bytes.len % 3) {
        0 => .none,
        1 => .all,
        else => .{ .these = &.{ 4, 70_000 } },
    };
    try teller.gone(3, stays, 9);
    try teller.scene(2, 9);
    try teller.away(10);
    try teller.together(true, 10);
    var other = roster.Listener.init(allocator);
    defer other.deinit();
    while (teller.unsent() > 0) {
        const message = teller.front(400);
        try other.take(message);
        teller.took(message.len);
    }
    for (0..2) |_| {
        const entry = (try other.next()) orelse return common.oracle("net_packet: a description told is not read", bytes, "");
        if (!std.mem.eql(u8, bytes, entry.what.spawn)) return common.oracle("net_packet: a description told is read as another", bytes, entry.what.spawn);
    }
    const last = (try other.next()) orelse return common.oracle("net_packet: what follows a description is not read", bytes, "");
    const same = last.tick == 9 and last.what == .gone and last.what.gone.entity == 3 and switch (last.what.gone.stays) {
        .these => |parts| stays == .these and std.mem.eql(u32, stays.these, parts),
        else => |read| std.meta.activeTag(read) == std.meta.activeTag(stays),
    };
    if (!same) return common.oracle("net_packet: what follows a description is read as another", bytes, "");
    for ([_]roster.Entry.What{ .{ .scene = 2 }, .away, .{ .together = true } }) |told| {
        const entry = (try other.next()) orelse return common.oracle("net_packet: another scene, or what comes together, is not read", bytes, "");
        if (!std.meta.eql(told, entry.what)) return common.oracle("net_packet: another scene, or what comes together, is read as something else", bytes, "");
    }
}

fn described(bytes: []const u8) anyerror!void {
    var told = Description.read(bytes) orelse return;
    var parts: usize = 0;
    while (told.nextPart()) |part| : (parts += 1) {
        if (part.under > parts) return common.oracle("net_packet: a part is under one that is not told of yet", bytes, "");
    }
}

/// `net/cues.zig`: what a client is to show, and the names it is told.
fn cuesWire(bytes: []const u8) anyerror!void {
    if (cues.NameReader.init(bytes)) |found| {
        var names = found;
        while (names.next()) |name| std.mem.doNotOptimizeAway(name);
    }
    var list: [cues.max_count]cues.Sent = undefined;
    const read = cues.decode(bytes, &list, 70_000, 9, 2) orelse return;
    if (read.len == 0) return;
    var newest: u64 = 0;
    for (read) |*one| newest = @max(newest, one.tick);
    var buffer: [cues.max_count * 64]u8 = undefined;
    const again = cues.encode(&buffer, read, newest) orelse return common.oracle("net_packet: cues read whole did not fit when written again", bytes, "");
    var round: [cues.max_count]cues.Sent = undefined;
    const reread = cues.decode(again, &round, newest, read[0].number, 2) orelse return common.oracle("net_packet: cues written again were refused", bytes, again);
    if (read.len != reread.len) return common.oracle("net_packet: cues written again read back changed", bytes, again);
    for (read, reread) |*one, *other| {
        var same = one.*;
        // Four corners of the folded square are the one direction down.
        same.normal = other.normal;
        if (!std.meta.eql(same, other.*)) return common.oracle("net_packet: a cue written again read back changed", bytes, again);
        if ((one.normal == null) != (other.normal == null)) return common.oracle("net_packet: a cue written again lost its direction", bytes, again);
        if (one.normal) |normal| {
            const kept = other.normal.?;
            if (!(normal[0] * kept[0] + normal[1] * kept[1] + normal[2] * kept[2] > 0.9995)) return common.oracle("net_packet: a cue written again points elsewhere", bytes, again);
        }
    }
}

/// `procgen/edit_sync.zig`: round-trip `decodeEdit` and pump `EditSync.handleMessage`
/// on untrusted bytes for request, ordered, and log messages, and for one of them about
/// a world by name (`deliver`).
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
        fn cut(ctx: *anyopaque, left: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.applied = left;
        }
    };
    var sink_state: NullSink = .{};
    const sink: edit_sync.Sink = .{ .ctx = &sink_state, .apply = NullSink.apply, .count = NullSink.count, .at = NullSink.at, .cut = NullSink.cut };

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

    // The same bytes about a world by name: it answers to the one they begin with.
    if (bytes.len < edit_sync.name_bytes) return edit_sync.deliver((&host_sync)[0..1], .{ .peer = 2, .slot = 2, .kind = edit_sync.kind_world, .bytes = bytes });
    for ([_]*edit_sync.EditSync{ &host_sync, &client_sync }, [_]u8{ 2, 1 }) |world, peer| {
        world.entity = std.mem.readInt(u32, bytes[0..4], .little);
        world.shape = std.mem.readInt(u64, bytes[4..12], .little);
        try edit_sync.deliver(world[0..1], .{ .peer = peer, .slot = peer, .kind = edit_sync.kind_world, .bytes = bytes });
        // Under another number, as ground that each side made for itself.
        world.entity +%= 1;
        world.alone = true;
        try edit_sync.deliver(world[0..1], .{ .peer = peer, .slot = peer, .kind = edit_sync.kind_world, .bytes = bytes });
    }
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

/// The kinds a joined peer's chunk goes as: a custom message, the edit kinds
/// (with the world's name ahead of them), a goodbye, or whatever kind the
/// chunk's first byte names.
const joined_kinds = [_]?u8{ 32, 40, 41, 42, 44, 6, null };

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
        // No client's message takes an edit back on the host.
        fn cut(_: *anyopaque, _: usize) void {
            unreachable;
        }
    };
    var sink_state: NullSink = .{};
    var host_sync = edit_sync.EditSync.init(allocator, &host, game_id, .{ .ctx = &sink_state, .apply = NullSink.apply, .count = NullSink.count, .at = NullSink.at, .cut = NullSink.cut });
    defer host_sync.deinit();
    var pos: usize = 0;
    var index: usize = 0;
    while (pos < input.len and index < 64) : (index += 1) {
        const len = @min(input.len - pos, 1 + (input[pos] % 61));
        const chunk = input[pos .. pos + len];
        pos += len;
        const kind: u8 = joined_kinds[index % joined_kinds.len] orelse chunk[0];
        var name: [edit_sync.name_bytes + 61]u8 = @splat(0);
        const is_edit = kind >= 40 and kind <= 44 and kind != 43;
        if (is_edit) {
            std.mem.writeInt(u64, name[4..12], host_sync.shape, .little);
            name[13] = kind;
            @memcpy(name[edit_sync.name_bytes..][0..chunk.len], chunk);
        }
        const said = if (is_edit) name[0 .. edit_sync.name_bytes + chunk.len] else chunk;
        client.send(1, @fromBackingInt(if (is_edit) 43 else kind), said, index % 3 != 0) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
    }
    // And one that asks for the log.
    var ask: [edit_sync.name_bytes]u8 = @splat(0);
    std.mem.writeInt(u64, ask[4..12], host_sync.shape, .little);
    ask[13] = @backingInt(edit_sync.kind_ask);
    client.send(1, edit_sync.kind_world, &ask, true) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
    for (0..3) |_| {
        now_ms += 1;
        network.advance(1);
        client.update(now_ms) catch {};
        host.update(now_ms) catch {};
        while (host.nextEvent()) |event| try host_sync.handleEvent(event);
        edit_sync.pumpWorlds((&host_sync)[0..1], now_ms) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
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
        try actionsWire(message.bytes);
        try cuesWire(message.bytes);
        try rosterWire(allocator, message.bytes);
        try editSyncWire(allocator, message.bytes);
    }
    // The input itself as sub-protocol payloads and a raw session datagram, so
    // the fuzzer reaches those parsers without wrapping a packet around them.
    try inputMessage(allocator, datagram_slice);
    try stateSyncInput(datagram_slice);
    try actionsWire(datagram_slice);
    try cuesWire(datagram_slice);
    try rosterWire(allocator, datagram_slice);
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
