//! **Host-authoritative edits over a net session** (docs/PROCGEN.md →
//! "Edits over the network", docs/NETWORKING.md): the world is its seed plus
//! an ordered edit log, so a networked world only has to agree on the LOG.
//!
//! - **A client's dig is a request.** It goes to the host on the reliable
//!   channel; nothing changes on the client yet.
//! - **The host orders it.** The host checks it (the same rule `edit_planet`
//!   checks with), appends it to its log — that position is the edit's
//!   sequence number — applies it, and broadcasts `(sequence, edit)` to every
//!   joined peer, the one who asked included.
//! - **Everyone applies in order.** A peer applies sequence `n` when its log
//!   holds exactly `n` edits; one that arrives early is held until the gap
//!   fills, a repeat is dropped. The chunk digests agree because the logs do
//!   (a remesh IS a fresh generation, docs/PROCGEN.md → "Editing").
//! - **A late joiner gets the seed + the log.** When a peer joins, the host
//!   sends the world's identity (the spec's and the graph's digests) and the
//!   whole log in pieces of `edits_per_piece`, as fast as the channel's
//!   window allows; a joiner whose identity differs keeps its own world and
//!   says so (`mismatch`), because replaying a log onto another planet is
//!   nonsense.
//!
//! One pump (`update`) reads the session's events and messages, then flushes
//! at once what handling them sent, so an edit crosses a hop in the wire's
//! latency and no frame more: at 100 ms, the host has a client's dig in
//! 100 ms and the other clients in 200. Everything on the wire is checked
//! before it is believed — lengths exactly, numbers finite, sizes in range —
//! because a peer's datagram is a stranger's file.
//!
//! Core tier: the net session's public API and an edit sink; no Session, no
//! GPU. `ChunkWorldSink` applies straight to a `ChunkWorld`.
const std = @import("std");
const edits_mod = @import("edits.zig");
const chunk_world = @import("chunk_world.zig");
const session_mod = @import("../net/session.zig");

const Edit = edits_mod.Edit;
const NetSession = session_mod.NetSession;
const Kind = session_mod.Kind;
const Allocator = std.mem.Allocator;

/// The message kinds (the session's vocabulary above the sync models').
pub const kind_request: Kind = @fromBackingInt(@intCast(40));
pub const kind_ordered: Kind = @fromBackingInt(@intCast(41));
pub const kind_log: Kind = @fromBackingInt(@intCast(42));

/// One edit on the wire: op, shape, centre, radius, half extents.
pub const edit_bytes: usize = 2 + 12 + 4 + 12;
/// A log piece's header: identity, the log's length, the first index, the count.
const log_header_bytes: usize = 8 + 4 + 4 + 1;
/// Edits per log piece (well inside one 1200-byte datagram).
pub const edits_per_piece: usize = 32;

/// Where edits go: the world a peer keeps.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Apply one edit (in order).
    apply: *const fn (ctx: *anyopaque, edit: Edit) void,
    /// How many edits the world's log holds.
    count: *const fn (ctx: *anyopaque) usize,
    /// The log's edit at `index` (the host's, for a late joiner).
    at: *const fn (ctx: *anyopaque, index: usize) Edit,
};

/// A `Sink` straight onto a `ChunkWorld`: an ordered edit is `world.edit`.
pub const ChunkWorldSink = struct {
    pub fn of(world: *chunk_world.ChunkWorld) Sink {
        return .{ .ctx = world, .apply = apply, .count = count, .at = at };
    }

    fn apply(ctx: *anyopaque, edit: Edit) void {
        const world: *chunk_world.ChunkWorld = @ptrCast(@alignCast(ctx));
        _ = world.edit(edit) catch {};
    }

    fn count(ctx: *anyopaque) usize {
        const world: *chunk_world.ChunkWorld = @ptrCast(@alignCast(ctx));
        return world.edits.count();
    }

    fn at(ctx: *anyopaque, index: usize) Edit {
        const world: *chunk_world.ChunkWorld = @ptrCast(@alignCast(ctx));
        return world.edits.slice()[index];
    }
};

/// **Which world this is**: the spec's and the graph's digests together —
/// what a late joiner must share with the host before its log means anything.
pub fn identityOf(world: *const chunk_world.ChunkWorld) u64 {
    var hasher: std.hash.Wyhash = .init(0xED17_5A7C_0000_0027);
    const spec = world.currentSpec().digest();
    const graph = world.graph.digest();
    hasher.update(std.mem.asBytes(&spec));
    hasher.update(std.mem.asBytes(&graph));
    return hasher.final();
}

/// What the host still owes a peer that joined: the log from `next` on.
const CatchUp = struct {
    peer: u8,
    next: usize,
};

pub const EditSync = struct {
    allocator: Allocator,
    net: *NetSession,
    identity: u64,
    sink: Sink,
    /// Ordered edits that arrived before the ones they follow, by sequence.
    held: std.AutoHashMapUnmanaged(u32, Edit) = .empty,
    /// The host: late joiners still being sent the log.
    catch_up: std.ArrayList(CatchUp) = .empty,
    /// A client: the host's world is another world (its log is ignored).
    mismatch: bool = false,
    /// Messages refused as malformed or out of range.
    refused: u32 = 0,
    /// Something was sent while handling; flush before the pump returns.
    sent: bool = false,

    pub fn init(allocator: Allocator, net: *NetSession, identity: u64, sink: Sink) EditSync {
        return .{ .allocator = allocator, .net = net, .identity = identity, .sink = sink };
    }

    pub fn deinit(self: *EditSync) void {
        self.held.deinit(self.allocator);
        self.catch_up.deinit(self.allocator);
        self.* = undefined;
    }

    /// **Ask for an edit** at `now_ms`, on the wire at once. The host orders
    /// it; a client sends the request to the host and applies it when the
    /// ordered edit comes back.
    pub fn request(self: *EditSync, edit: Edit, now_ms: u64) (session_mod.Error || error{InvalidEdit})!void {
        if (edit.problem() != null) return error.InvalidEdit;
        if (self.net.role == .host) {
            try self.order(edit);
        } else {
            var bytes: [edit_bytes]u8 = undefined;
            encodeEdit(edit, &bytes);
            try self.net.send(1, kind_request, &bytes, true);
        }
        self.sent = false;
        try self.net.update(now_ms);
    }

    /// **One pump**: the session's datagrams, then every event and message
    /// the edits care about, then what that sent — flushed now, not a frame
    /// later. The session's other readers (a sync model) use
    /// `handleEvent`/`pumpMessages` instead.
    pub fn update(self: *EditSync, now_ms: u64) session_mod.Error!void {
        try self.net.update(now_ms);
        while (self.net.nextEvent()) |event| try self.handleEvent(event);
        try self.pumpMessages(now_ms);
    }

    /// Drain edit-channel messages and pending late-join catch-up without touching
    /// the sync model's own inbox or session events (`Live` calls this).
    pub fn pumpMessages(self: *EditSync, now_ms: u64) session_mod.Error!void {
        while (self.net.nextEditMessage()) |message| try self.handleMessage(message);
        try self.pumpCatchUp();
        if (self.sent) {
            self.sent = false;
            try self.net.update(now_ms);
        }
    }

    /// A session event: the host starts sending a newcomer the log.
    pub fn handleEvent(self: *EditSync, event: session_mod.Event) session_mod.Error!void {
        switch (event) {
            .peer_joined => |joined| {
                if (self.net.role != .host) return;
                try self.catch_up.append(self.allocator, .{ .peer = joined.peer, .next = 0 });
            },
            .peer_left => |left| {
                var index: usize = 0;
                while (index < self.catch_up.items.len) {
                    if (self.catch_up.items[index].peer == left.peer) {
                        _ = self.catch_up.orderedRemove(index);
                    } else index += 1;
                }
            },
            else => {},
        }
    }

    /// A message: a request (host), an ordered edit or a log piece (client).
    pub fn handleMessage(self: *EditSync, message: session_mod.Message) session_mod.Error!void {
        if (message.kind == kind_request) {
            if (self.net.role != .host) return;
            const edit = decodeEdit(message.bytes) orelse {
                self.refused +|= 1;
                return;
            };
            if (edit.problem() != null) {
                self.refused +|= 1;
                return;
            }
            try self.order(edit);
        } else if (message.kind == kind_ordered) {
            if (self.net.role != .client or message.peer != 1) return;
            if (message.bytes.len != 4 + edit_bytes) {
                self.refused +|= 1;
                return;
            }
            const sequence = std.mem.readInt(u32, message.bytes[0..4], .little);
            const edit = decodeEdit(message.bytes[4..]) orelse {
                self.refused +|= 1;
                return;
            };
            try self.receive(sequence, edit);
        } else if (message.kind == kind_log) {
            if (self.net.role != .client or message.peer != 1) return;
            try self.receiveLog(message.bytes);
        }
    }

    /// The host: append, apply, send to every client.
    fn order(self: *EditSync, edit: Edit) session_mod.Error!void {
        const sequence: u32 = @intCast(self.sink.count(self.sink.ctx));
        self.sink.apply(self.sink.ctx, edit);
        // The world refused it (a full log): nothing to tell anyone.
        if (self.sink.count(self.sink.ctx) != sequence + 1) return;
        var bytes: [4 + edit_bytes]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], sequence, .little);
        encodeEdit(edit, bytes[4..]);
        // To each client on its own: one whose window is full, or that is
        // still catching up, gets this edit from the log (`pumpCatchUp`), so
        // one slow peer never costs another an edit, nor itself one.
        for (self.net.peers.items) |*peer| {
            if (!peer.joined or self.catchingUp(peer.id)) continue;
            self.net.send(peer.id, kind_ordered, &bytes, true) catch |err| switch (err) {
                error.WindowFull => try self.catch_up.append(self.allocator, .{ .peer = peer.id, .next = sequence }),
                else => return err,
            };
        }
        self.sent = true;
    }

    fn catchingUp(self: *const EditSync, peer: u8) bool {
        for (self.catch_up.items) |owed| {
            if (owed.peer == peer) return true;
        }
        return false;
    }

    /// A client: apply in order, hold what came early, drop repeats.
    fn receive(self: *EditSync, sequence: u32, edit: Edit) session_mod.Error!void {
        if (self.mismatch) return;
        const have = self.sink.count(self.sink.ctx);
        if (sequence < have) return;
        if (sequence > have) {
            if (self.held.count() >= edits_mod.max_edits) return;
            try self.held.put(self.allocator, sequence, edit);
            return;
        }
        self.sink.apply(self.sink.ctx, edit);
        // Whatever was waiting on this one.
        while (self.held.fetchRemove(@intCast(self.sink.count(self.sink.ctx)))) |next| self.sink.apply(self.sink.ctx, next.value);
    }

    /// A client: one piece of the host's log for a late joiner.
    fn receiveLog(self: *EditSync, bytes: []const u8) session_mod.Error!void {
        if (bytes.len < log_header_bytes) {
            self.refused +|= 1;
            return;
        }
        const identity = std.mem.readInt(u64, bytes[0..8], .little);
        const first = std.mem.readInt(u32, bytes[12..16], .little);
        const count = bytes[16];
        if (count > edits_per_piece or bytes.len != log_header_bytes + @as(usize, count) * edit_bytes) {
            self.refused +|= 1;
            return;
        }
        // A peer's `first` near 2^32 made `first + index` overflow (a crash
        // from one packet): a piece starts inside a log.
        if (@as(u64, first) + count > edits_mod.max_edits) {
            self.refused +|= 1;
            return;
        }
        if (identity != self.identity) {
            self.mismatch = true;
            return;
        }
        for (0..count) |index| {
            const start = log_header_bytes + index * edit_bytes;
            const edit = decodeEdit(bytes[start..][0..edit_bytes]) orelse {
                self.refused +|= 1;
                return;
            };
            try self.receive(first + @as(u32, @intCast(index)), edit);
        }
    }

    /// The host: send each late joiner the next pieces of the log while the
    /// channel's window has room (a full window waits for the next pump).
    fn pumpCatchUp(self: *EditSync) session_mod.Error!void {
        if (self.net.role != .host) return;
        var index: usize = 0;
        while (index < self.catch_up.items.len) {
            const owed = &self.catch_up.items[index];
            const total = self.sink.count(self.sink.ctx);
            var done = false;
            // An empty log still says which world it is.
            if (total == 0 and owed.next == 0) {
                self.sendPiece(owed.peer, 0, 0, total) catch |err| switch (err) {
                    error.WindowFull => {},
                    else => return err,
                };
                done = true;
            }
            while (!done and owed.next < total) {
                const count = @min(edits_per_piece, total - owed.next);
                self.sendPiece(owed.peer, owed.next, count, total) catch |err| switch (err) {
                    error.WindowFull => break,
                    else => return err,
                };
                owed.next += count;
            }
            if (done or owed.next >= total) {
                _ = self.catch_up.orderedRemove(index);
            } else index += 1;
        }
    }

    fn sendPiece(self: *EditSync, peer: u8, first: usize, count: usize, total: usize) session_mod.Error!void {
        var bytes: [log_header_bytes + edits_per_piece * edit_bytes]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], self.identity, .little);
        std.mem.writeInt(u32, bytes[8..12], @intCast(total), .little);
        std.mem.writeInt(u32, bytes[12..16], @intCast(first), .little);
        bytes[16] = @intCast(count);
        for (0..count) |index| {
            encodeEdit(self.sink.at(self.sink.ctx, first + index), bytes[log_header_bytes + index * edit_bytes ..][0..edit_bytes]);
        }
        try self.net.send(peer, kind_log, bytes[0 .. log_header_bytes + count * edit_bytes], true);
        self.sent = true;
    }
};

/// One edit as `edit_bytes` little-endian bytes.
pub fn encodeEdit(edit: Edit, out: []u8) void {
    out[0] = @backingInt(edit.op);
    out[1] = @backingInt(edit.shape);
    var offset: usize = 2;
    for (edit.center) |value| {
        std.mem.writeInt(u32, out[offset..][0..4], @bitCast(value), .little);
        offset += 4;
    }
    std.mem.writeInt(u32, out[offset..][0..4], @bitCast(edit.radius), .little);
    offset += 4;
    for (edit.half_extents) |value| {
        std.mem.writeInt(u32, out[offset..][0..4], @bitCast(value), .little);
        offset += 4;
    }
}

/// An edit from exactly `edit_bytes` bytes, or null for anything else: an
/// unknown op or shape, a number that is not finite, a size out of range.
pub fn decodeEdit(bytes: []const u8) ?Edit {
    if (bytes.len != edit_bytes) return null;
    if (bytes[0] > @backingInt(edits_mod.Op.smooth) or bytes[1] > @backingInt(edits_mod.Shape.box)) return null;
    var edit = Edit{ .op = @fromBackingInt(@intCast(bytes[0])), .shape = @fromBackingInt(@intCast(bytes[1])) };
    var offset: usize = 2;
    for (&edit.center) |*value| {
        value.* = @bitCast(std.mem.readInt(u32, bytes[offset..][0..4], .little));
        offset += 4;
    }
    edit.radius = @bitCast(std.mem.readInt(u32, bytes[offset..][0..4], .little));
    offset += 4;
    for (&edit.half_extents) |*value| {
        value.* = @bitCast(std.mem.readInt(u32, bytes[offset..][0..4], .little));
        offset += 4;
    }
    if (edit.problem() != null) return null;
    return edit;
}

test {
    _ = @import("edit_sync_tests.zig");
}

test "a log piece whose first index is near 2^32 is refused, never a u32 overflow from one packet" {
    const sim_network = @import("../net/sim_network.zig");
    const allocator = std.testing.allocator;
    const network = try sim_network.SimNetwork.create(allocator, 1, .{}, 1);
    defer network.destroy();
    var net = try session_mod.NetSession.join(allocator, network.transport(0), 99, network.transport(0).address());
    defer net.deinit();
    const Nowhere = struct {
        fn apply(_: *anyopaque, _: Edit) void {}
        fn count(_: *anyopaque) usize {
            return 0;
        }
        fn at(_: *anyopaque, _: usize) Edit {
            return .{};
        }
    };
    var anchor: u8 = 0;
    var sync = EditSync.init(allocator, &net, 1234, .{ .ctx = &anchor, .apply = Nowhere.apply, .count = Nowhere.count, .at = Nowhere.at });
    defer sync.deinit();

    var bytes: [log_header_bytes + 2 * edit_bytes]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], 1234, .little);
    std.mem.writeInt(u32, bytes[8..12], 2, .little);
    std.mem.writeInt(u32, bytes[12..16], 0xFFFF_FFFF, .little);
    bytes[16] = 2;
    const edit: Edit = .{ .op = .dig, .shape = .sphere, .center = .{ 0, 10, 0 }, .radius = 1.5 };
    encodeEdit(edit, bytes[log_header_bytes..][0..edit_bytes]);
    encodeEdit(edit, bytes[log_header_bytes + edit_bytes ..][0..edit_bytes]);
    try sync.receiveLog(&bytes);
    try std.testing.expect(sync.refused >= 1);
}
