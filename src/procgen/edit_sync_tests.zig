//! Host-authoritative edits over a net session (docs/PROCGEN.md → "Edits over
//! the network"): the wire format and what it refuses, a client's request
//! ordered by the host and applied everywhere in one order, an early edit
//! held for its gap, a late joiner caught up from the log, and a joiner on
//! another world left alone.
const std = @import("std");
const edit_sync = @import("edit_sync.zig");
const edits_mod = @import("edits.zig");
const sim_network = @import("../net/sim_network.zig");
const session_mod = @import("../net/session.zig");

const Edit = edits_mod.Edit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A world that is only its log.
const LogSink = struct {
    log: std.ArrayList(Edit) = .empty,

    fn sink(self: *LogSink) edit_sync.Sink {
        return .{ .ctx = self, .apply = apply, .count = count, .at = at };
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

test "a late joiner gets the whole log in pieces; a joiner on another world keeps its own" {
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
    try expect(!late.sync.mismatch);
    try expect(stranger.sync.mismatch);
    try expectEqual(@as(usize, 0), stranger.world.log.items.len);
    // New edits reach the joiner after the log, in order.
    try host.sync.request(dig(75), now_ms);
    try run(network, &everyone, &now_ms, 100);
    try expectEqual(@as(usize, 76), late.world.log.items.len);
}
