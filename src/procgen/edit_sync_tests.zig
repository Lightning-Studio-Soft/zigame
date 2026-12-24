//! Host-authoritative edits over a net session (docs/PROCGEN.md → "Edits over
//! the network"): the wire format and what it refuses, a client's request
//! ordered by the host and applied everywhere in one order, an early edit
//! held for its gap, a late joiner caught up from the log, and a joiner on
//! another world left alone, but not one that only draws the same world otherwise.
const std = @import("std");
const edit_sync = @import("edit_sync.zig");
const edits_mod = @import("edits.zig");
const field_mod = @import("field.zig");
const graph_mod = @import("graph.zig");
const chunk_world = @import("chunk_world.zig");
const sim_network = @import("../net/sim_network.zig");
const channel_mod = @import("../net/channel.zig");
const session_mod = @import("../net/session.zig");

const Edit = edits_mod.Edit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A world that is only its log.
const LogSink = struct {
    log: std.ArrayList(Edit) = .empty,

    fn sink(self: *LogSink) edit_sync.Sink {
        return .{ .ctx = self, .apply = apply, .count = count, .at = at, .cut = cut };
    }

    fn cut(ctx: *anyopaque, left: usize) void {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        self.log.shrinkRetainingCapacity(left);
    }

    fn apply(ctx: *anyopaque, edit: Edit) void {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        self.log.append(allocator, edit) catch {};
    }

    fn count(ctx: *anyopaque) usize {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        return self.log.items.len;
    }

    fn at(ctx: *anyopaque, index: usize) Edit {
        const self: *LogSink = @ptrCast(@alignCast(ctx));
        return self.log.items[index];
    }

    fn deinit(self: *LogSink) void {
        self.log.deinit(allocator);
    }
};

fn dig(x: f32) Edit {
    return .{ .op = .dig, .shape = .sphere, .center = .{ x, 10, 0 }, .radius = 1.5 };
}

test "an edit crosses the wire bit for bit, and anything malformed is refused" {
    const box = Edit{ .op = .fill, .shape = .box, .center = .{ -1.25, 3, 7.5 }, .half_extents = .{ 1, 2, 0.5 } };
    var bytes: [edit_sync.edit_bytes]u8 = undefined;
    edit_sync.encodeEdit(box, &bytes);
    const back = edit_sync.decodeEdit(&bytes).?;
    try expectEqual(box.op, back.op);
    try expectEqual(box.shape, back.shape);
    try expectEqual(box.center, back.center);
    try expectEqual(box.half_extents, back.half_extents);
    // Short, long, an unknown op, a NaN centre, a sphere of no size.
    try expectEqual(@as(?Edit, null), edit_sync.decodeEdit(bytes[0 .. bytes.len - 1]));
    var bad = bytes;
    bad[0] = 9;
    try expectEqual(@as(?Edit, null), edit_sync.decodeEdit(&bad));
    bad = bytes;
    std.mem.writeInt(u32, bad[2..6], @bitCast(std.math.nan(f32)), .little);
    try expectEqual(@as(?Edit, null), edit_sync.decodeEdit(&bad));
    edit_sync.encodeEdit(.{ .op = .dig, .shape = .sphere, .radius = 0.5 }, &bad);
    std.mem.writeInt(u32, bad[14..18], @bitCast(@as(f32, 0)), .little);
    try expectEqual(@as(?Edit, null), edit_sync.decodeEdit(&bad));
}

const Peer = struct {
    net: session_mod.NetSession,
    world: LogSink = .{},
    sync: edit_sync.EditSync = undefined,

    fn deinit(self: *Peer) void {
        self.sync.deinit();
        self.net.deinit();
        self.world.deinit();
    }
};

fn joinAll(network: *sim_network.SimNetwork, peers: []*Peer, now_ms: *u64) !void {
    while (now_ms.* < 3000) : (now_ms.* += 1) {
        network.advance(1);
        for (peers) |peer| try peer.sync.update(now_ms.*);
        var everyone = true;
        for (peers) |peer| {
            if (!peer.net.isJoined()) everyone = false;
        }
        if (everyone and peers[0].net.playerCount() == peers.len) return;
    }
    return error.TestUnexpectedResult;
}

fn run(network: *sim_network.SimNetwork, peers: []*Peer, now_ms: *u64, milliseconds: u64) !void {
    for (0..milliseconds) |_| {
        now_ms.* += 1;
        network.advance(1);
        for (peers) |peer| try peer.sync.update(now_ms.*);
    }
}

test "a client's request is ordered by the host and applied by everyone in one order" {
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 20, .jitter_ms = 10 }, 7);
    defer network.destroy();
    var host = Peer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    var first = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    first.sync = edit_sync.EditSync.init(allocator, &first.net, 1234, first.world.sink());
    defer first.deinit();
    var second = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(2), 99, network.transport(0).address()) };
    second.sync = edit_sync.EditSync.init(allocator, &second.net, 1234, second.world.sink());
    defer second.deinit();
    var everyone = [_]*Peer{ &host, &first, &second };
    var now_ms: u64 = 0;
    try joinAll(network, &everyone, &now_ms);
    try run(network, &everyone, &now_ms, 200);

    // Two clients and the host all at once: the host's order is everyone's.
    try first.sync.request(dig(1), now_ms);
    try second.sync.request(dig(2), now_ms);
    try host.sync.request(dig(3), now_ms);
    try expectEqual(@as(usize, 0), first.world.log.items.len);
    try run(network, &everyone, &now_ms, 300);
    for (everyone) |peer| {
        try expectEqual(@as(usize, 3), peer.world.log.items.len);
        for (peer.world.log.items, host.world.log.items) |mine, theirs| try expectEqual(mine.center, theirs.center);
    }
    // The host's own edit was ordered first: it asked with no trip to make.
    try expectEqual(@as(f32, 3), host.world.log.items[0].center[0]);
    // A request that is not an edit is not one: refused, never ordered.
    try std.testing.expectError(error.InvalidEdit, first.sync.request(.{ .op = .dig, .radius = -1 }, now_ms));
}

test "an ordered edit that comes early waits for the one before it; a repeat is dropped" {
    const network = try sim_network.SimNetwork.create(allocator, 1, .{}, 1);
    defer network.destroy();
    var client = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(0), 99, network.transport(0).address()) };
    client.sync = edit_sync.EditSync.init(allocator, &client.net, 1234, client.world.sink());
    defer client.deinit();
    var bytes: [4 + edit_sync.edit_bytes]u8 = undefined;
    for ([_]u32{ 1, 2, 0, 1 }) |sequence| {
        std.mem.writeInt(u32, bytes[0..4], sequence, .little);
        edit_sync.encodeEdit(dig(@floatFromInt(sequence)), bytes[4..]);
        try client.sync.handleMessage(.{ .peer = 1, .slot = 1, .kind = edit_sync.kind_ordered, .bytes = &bytes });
        // 1 and 2 wait for 0; 0 lets all three in.
        try expectEqual(@as(usize, if (sequence == 0 or client.world.log.items.len == 3) 3 else 0), client.world.log.items.len);
    }
    try expectEqual(@as(usize, 3), client.world.log.items.len);
    for (client.world.log.items, 0..) |edit, index| try expectEqual(@as(f32, @floatFromInt(index)), edit.center[0]);
    // A message from anyone but the host is not an order.
    std.mem.writeInt(u32, bytes[0..4], 3, .little);
    try client.sync.handleMessage(.{ .peer = 2, .slot = 2, .kind = edit_sync.kind_ordered, .bytes = &bytes });
    try expectEqual(@as(usize, 3), client.world.log.items.len);
}

/// `message` as the world numbered `entity` with ground of `shape` is told it.
fn named(buffer: []u8, entity: u32, shape: u64, alone: bool, kind: session_mod.Kind, message: []const u8) []const u8 {
    std.mem.writeInt(u32, buffer[0..4], entity, .little);
    std.mem.writeInt(u64, buffer[4..12], shape, .little);
    buffer[12] = @intFromBool(alone);
    buffer[13] = @backingInt(kind);
    @memcpy(buffer[edit_sync.name_bytes..][0..message.len], message);
    return buffer[0 .. edit_sync.name_bytes + message.len];
}

test "an edit says whose it is, and only that world takes it" {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 5);
    defer network.destroy();
    var host = Peer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    var client = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    client.sync = edit_sync.EditSync.init(allocator, &client.net, 1234, client.world.sink());
    defer client.deinit();
    var everyone = [_]*Peer{ &host, &client };
    var now_ms: u64 = 0;
    try joinAll(network, &everyone, &now_ms);

    // The host's scene: three grounds, two of them alike.
    var logs = [_]LogSink{ .{}, .{}, .{} };
    defer for (&logs) |*log| log.deinit();
    var worlds: [3]edit_sync.EditSync = undefined;
    for (&worlds, &logs, [_]u32{ 3, 70_000, 70_001 }, [_]u64{ 1234, 1234, 5678 }) |*world, *log, entity, shape| {
        world.* = edit_sync.EditSync.init(allocator, &host.net, shape, log.sink());
        world.entity = entity;
        world.alone = shape == 5678;
    }
    defer for (&worlds) |*world| world.deinit();

    var edit: [edit_sync.edit_bytes]u8 = undefined;
    edit_sync.encodeEdit(dig(4), &edit);
    var buffer: [edit_sync.name_bytes + edit_sync.edit_bytes]u8 = undefined;
    client.sync.entity = 70_000;
    try client.sync.request(dig(4), now_ms);
    now_ms += 1;
    network.advance(1);
    try host.net.update(now_ms);
    const message = host.net.nextEditMessage() orelse return error.TestUnexpectedResult;
    try expectEqual(edit_sync.kind_world, message.kind);
    try std.testing.expectEqualSlices(u8, named(&buffer, 70_000, 1234, false, edit_sync.kind_request, &edit), message.bytes);
    try edit_sync.deliver(&worlds, message);
    try expectEqual(@as(?session_mod.Message, null), host.net.nextEditMessage());
    for (logs, [_]usize{ 0, 1, 0 }) |log, length| try expectEqual(length, log.log.items.len);

    // One with no name is nobody's: the session drops it, and so does who reads the rest.
    try client.net.send(1, edit_sync.kind_request, &edit, true);
    try client.net.update(now_ms);
    now_ms += 1;
    network.advance(1);
    const dropped = host.net.stats.inbox_dropped;
    try host.net.update(now_ms);
    try expectEqual(dropped + 1, host.net.stats.inbox_dropped);
    try expectEqual(@as(?session_mod.Message, null), host.net.nextEditMessage());
    try edit_sync.deliver(&worlds, .{ .peer = 2, .slot = 1, .kind = edit_sync.kind_request, .bytes = &edit });
    for (logs, [_]usize{ 0, 1, 0 }) |log, length| try expectEqual(length, log.log.items.len);

    const Case = struct { entity: u32, shape: u64, alone: bool = false, lengths: [3]usize };
    for ([_]Case{
        // Its twin by its name.
        .{ .entity = 3, .shape = 1234, .lengths = .{ 1, 1, 0 } },
        // One that is not here, and other ground under a number that is.
        .{ .entity = 9, .shape = 1234, .lengths = .{ 1, 1, 0 } },
        .{ .entity = 70_001, .shape = 1234, .lengths = .{ 1, 1, 0 } },
        // The only one of its shape there is the only one of its shape here, whatever its number.
        .{ .entity = 9, .shape = 5678, .alone = true, .lengths = .{ 1, 1, 1 } },
        .{ .entity = 3, .shape = 5678, .alone = true, .lengths = .{ 1, 1, 2 } },
        // One of two here, or of several there, is not told apart so.
        .{ .entity = 9, .shape = 1234, .alone = true, .lengths = .{ 1, 1, 2 } },
        .{ .entity = 9, .shape = 5678, .lengths = .{ 1, 1, 2 } },
    }) |case| {
        const bytes = named(&buffer, case.entity, case.shape, case.alone, edit_sync.kind_request, &edit);
        try edit_sync.deliver(&worlds, .{ .peer = 2, .slot = 1, .kind = edit_sync.kind_world, .bytes = bytes });
        for (logs, case.lengths) |log, length| try expectEqual(length, log.log.items.len);
    }
    // A name and no edit: that world refuses it. Too short to name one: nobody's.
    const nothing = named(&buffer, 70_000, 1234, false, edit_sync.kind_request, "");
    try edit_sync.deliver(&worlds, .{ .peer = 2, .slot = 1, .kind = edit_sync.kind_world, .bytes = nothing });
    try edit_sync.deliver(&worlds, .{ .peer = 2, .slot = 1, .kind = edit_sync.kind_world, .bytes = nothing[0 .. nothing.len - 1] });
    for (worlds, [_]u32{ 0, 1, 0 }) |world, refused| try expectEqual(refused, world.refused);
}

test "a client asks for the log of ground that came while the match ran, and only a player who is there gets it" {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 6);
    defer network.destroy();
    var host = Peer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    var client = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    client.sync = edit_sync.EditSync.init(allocator, &client.net, 1234, client.world.sink());
    defer client.deinit();
    var everyone = [_]*Peer{ &host, &client };
    var now_ms: u64 = 0;
    try joinAll(network, &everyone, &now_ms);
    try run(network, &everyone, &now_ms, 100);
    // What the host did to it before this side had it; the first of them it has, and one of
    // its own.
    for (0..40) |index| try host.world.log.append(allocator, dig(@floatFromInt(index)));
    try client.world.log.appendSlice(allocator, &.{ dig(0), dig(-7) });

    try run(network, &everyone, &now_ms, 100);
    try expectEqual(@as(usize, 2), client.world.log.items.len);
    client.sync.is_anew = true;
    try run(network, &everyone, &now_ms, 100);
    try expect(!client.sync.is_anew);
    try std.testing.expectEqualSlices(Edit, host.world.log.items, client.world.log.items);

    // An ask from nobody that is here, one from who is, and one that says more than that.
    try host.sync.handleMessage(.{ .peer = 77, .slot = 3, .kind = edit_sync.kind_ask, .bytes = "" });
    try expectEqual(@as(usize, 0), host.sync.catch_up.items.len);
    try host.sync.handleMessage(.{ .peer = host.net.peers.items[0].id, .slot = 2, .kind = edit_sync.kind_ask, .bytes = "" });
    try expectEqual(@as(usize, 1), host.sync.catch_up.items.len);
    try run(network, &everyone, &now_ms, 1);
    try expectEqual(@as(usize, 0), host.sync.catch_up.items.len);
    try host.sync.handleMessage(.{ .peer = host.net.peers.items[0].id, .slot = 2, .kind = edit_sync.kind_ask, .bytes = "x" });
    try expectEqual(@as(u32, 1), host.sync.refused);
    // And a client is asked nothing.
    try client.sync.handleMessage(.{ .peer = 1, .slot = 1, .kind = edit_sync.kind_ask, .bytes = "" });
    try expectEqual(@as(usize, 0), client.sync.catch_up.items.len);
}

test "a log that begins anew on the host is the same on a client, whatever that one had and still waited for" {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 9);
    defer network.destroy();
    var host = Peer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    var client = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    client.sync = edit_sync.EditSync.init(allocator, &client.net, 1234, client.world.sink());
    defer client.deinit();
    var everyone = [_]*Peer{ &host, &client };
    var now_ms: u64 = 0;
    try joinAll(network, &everyone, &now_ms);
    try run(network, &everyone, &now_ms, 100);

    const Case = struct { before: []const f32, after: []const f32 };
    for ([_]Case{
        .{ .before = &.{ 1, 2, 3 }, .after = &.{} },
        .{ .before = &.{ 1, 2, 3 }, .after = &.{ 1, 2 } },
        .{ .before = &.{ 1, 2, 3 }, .after = &.{ 1, 8, 9 } },
        .{ .before = &.{ 1, 2, 3 }, .after = &.{ 7, 8, 9, 10, 11 } },
        .{ .before = &.{ 1, 2, 3 }, .after = &.{ 1, 2, 3 } },
        .{ .before = &.{}, .after = &.{ 1, 2 } },
    }) |case| {
        for ([_]*Peer{ &host, &client }) |side| {
            side.world.log.clearRetainingCapacity();
            for (case.before) |x| try side.world.log.append(allocator, dig(x));
        }
        // The sixth and the seventh edit of the log before are here; those between never came.
        for ([_]u32{ 5, 6 }) |sequence| {
            var early: [4 + edit_sync.edit_bytes]u8 = undefined;
            std.mem.writeInt(u32, early[0..4], sequence, .little);
            edit_sync.encodeEdit(dig(-1), early[4..]);
            try client.sync.handleMessage(.{ .peer = 1, .slot = 1, .kind = edit_sync.kind_ordered, .bytes = &early });
        }
        host.world.log.clearRetainingCapacity();
        for (case.after) |x| try host.world.log.append(allocator, dig(x));
        host.sync.is_anew = true;
        // The first of these, of the same tick, goes ahead of the log; the last ones have the
        // places of those that waited.
        for (0..8) |index| {
            try host.sync.request(dig(@floatFromInt(20 + index)), now_ms);
            try run(network, &everyone, &now_ms, 50);
            try std.testing.expectEqualSlices(Edit, host.world.log.items, client.world.log.items);
        }
    }

    // As many edits as before are another ground when they are others, and the same when not.
    for (client.world.log.items) |*edit| edit.* = dig(50);
    for ([_]bool{ true, false }) |is_other| {
        host.sync.is_anew = true;
        var is_changed = false;
        for (0..100) |_| {
            try run(network, &everyone, &now_ms, 1);
            is_changed = is_changed or client.sync.isChanged();
        }
        try expectEqual(is_other, is_changed);
        try std.testing.expectEqualSlices(Edit, host.world.log.items, client.world.log.items);
    }
}

test "a late joiner gets the whole log in pieces; one on other ground gets none of it" {
    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 30 }, 3);
    defer network.destroy();
    var host = Peer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    // A log longer than one piece.
    for (0..75) |index| try host.sync.request(dig(@floatFromInt(index)), 0);
    try expectEqual(@as(usize, 75), host.world.log.items.len);

    var late = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    late.sync = edit_sync.EditSync.init(allocator, &late.net, 1234, late.world.sink());
    defer late.deinit();
    var stranger = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(2), 99, network.transport(0).address()) };
    stranger.sync = edit_sync.EditSync.init(allocator, &stranger.net, 4321, stranger.world.sink());
    defer stranger.deinit();
    var everyone = [_]*Peer{ &host, &late, &stranger };
    var now_ms: u64 = 0;
    try joinAll(network, &everyone, &now_ms);
    try run(network, &everyone, &now_ms, 400);
    try expectEqual(@as(usize, 75), late.world.log.items.len);
    for (late.world.log.items, 0..) |edit, index| try expectEqual(@as(f32, @floatFromInt(index)), edit.center[0]);
    try expectEqual(@as(usize, 0), stranger.world.log.items.len);
    // New edits reach the joiner after the log, in order.
    try host.sync.request(dig(75), now_ms);
    try run(network, &everyone, &now_ms, 100);
    try expectEqual(@as(usize, 76), late.world.log.items.len);
}

test "a long log leaves a quarter of a player's window to everything else, and one with nothing in it waits for room too" {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 8);
    defer network.destroy();
    var host = Peer{ .net = session_mod.NetSession.host(allocator, network.transport(0), 99, 4) };
    host.sync = edit_sync.EditSync.init(allocator, &host.net, 1234, host.world.sink());
    defer host.deinit();
    var client = Peer{ .net = try session_mod.NetSession.join(allocator, network.transport(1), 99, network.transport(0).address()) };
    client.sync = edit_sync.EditSync.init(allocator, &client.net, 1234, client.world.sink());
    defer client.deinit();
    var everyone = [_]*Peer{ &host, &client };
    var now_ms: u64 = 0;
    try joinAll(network, &everyone, &now_ms);
    try run(network, &everyone, &now_ms, 100);
    const peer = host.net.peers.items[0].id;
    try expectEqual(channel_mod.window, host.net.reliableRoom(peer));

    for (0..3000) |index| try host.world.log.append(allocator, dig(@floatFromInt(index)));
    const joined: session_mod.Event = .{ .peer_joined = .{ .peer = peer, .slot = 2 } };
    try host.sync.handleEvent(joined);
    try edit_sync.pumpWorlds((&host.sync)[0..1], now_ms);
    try expectEqual(channel_mod.window / 4, host.net.reliableRoom(peer));
    // An edit of now waits for its turn in the log, and what else there is goes.
    try host.sync.request(dig(3000), now_ms);
    try expectEqual(channel_mod.window / 4, host.net.reliableRoom(peer));
    try host.net.send(peer, .custom, "somebody joined", true);

    // A log with no hole in it yet says which ground it is of, as soon as there is room.
    host.sync.catch_up.clearRetainingCapacity();
    host.world.log.clearRetainingCapacity();
    try host.sync.handleEvent(joined);
    try edit_sync.pumpWorlds((&host.sync)[0..1], now_ms);
    try expectEqual(@as(usize, 1), host.sync.catch_up.items.len);
    try run(network, &everyone, &now_ms, 300);
    try expectEqual(@as(usize, 0), host.sync.catch_up.items.len);
}

test "a ground's shape is what it is made from, not how finely it is built and shown" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const spec: chunk_world.Spec = .{ .kind = .volume, .size = .{ 32, 16, 32 }, .seed = 3, .max_height = 4, .resolution = 8, .detail = 2 };
    var world = try chunk_world.ChunkWorld.init(allocator, &graph, spec, .{ .threads = 1 });
    defer world.deinit();
    const Case = struct { spec: chunk_world.Spec, is_same: bool };
    var finer = spec;
    finer.resolution = 16;
    finer.detail = 3;
    finer.lod_distance = 3;
    var reseeded = spec;
    reseeded.seed = 4;
    var higher = spec;
    higher.max_height = 5;
    for ([_]Case{ .{ .spec = finer, .is_same = true }, .{ .spec = reseeded, .is_same = false }, .{ .spec = higher, .is_same = false } }) |case| {
        var other = try chunk_world.ChunkWorld.init(allocator, &graph, case.spec, .{ .threads = 1 });
        defer other.deinit();
        try expectEqual(case.is_same, edit_sync.shapeOf(&world) == edit_sync.shapeOf(&other));
    }
}

test "who joins has the host's world though it draws its levels another way" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const host = field_mod.Spec{ .kind = .planet, .radius = 100, .max_height = 10, .seed = 3 };
    var guest = host;
    guest.seamless = true;
    var stranger = host;
    stranger.seed = 4;
    var identities: [3]u64 = undefined;
    for ([_]field_mod.Spec{ host, guest, stranger }, &identities) |spec, *identity| {
        var world = try chunk_world.ChunkWorld.init(allocator, &graph, spec, .{});
        defer world.deinit();
        identity.* = edit_sync.shapeOf(&world);
    }
    try expectEqual(identities[0], identities[1]);
    try expect(identities[0] != identities[2]);
}
