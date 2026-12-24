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
//!   sends the whole log in pieces of `edits_per_piece`, as fast as the
//!   channel's window allows.
//! - **Each world has a log of its own.** A scene may hold several, and they come and
//!   go: `Live` keeps an `EditSync` for each, and every message names its world
//!   (`kind_world`): the number its entity has on the host, and the shape of its ground
//!   (`shapeOf`), so that nothing meant for ground that is gone lands in what took its
//!   number. Ground that each side made for itself, as a player's script does on both,
//!   may have another number on each: the only one of its shape on both sides is the
//!   same one (`alone`). A log is nonsense on any other ground, so there it is dropped.
//! - **A log that begins anew** (`EditSync.is_anew`). What the host did to a world before
//!   a client had it went to nobody there, and a level started again or a save that is
//!   loaded puts a log back to what it was. Then the client asks for the whole of it once
//!   (`kind_ask`), or the host sends it to everyone, and a client keeps its own only as far
//!   as it is the same.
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
const channel_mod = @import("../net/channel.zig");

const Edit = edits_mod.Edit;
const NetSession = session_mod.NetSession;
const Kind = session_mod.Kind;
const Allocator = std.mem.Allocator;

/// The message kinds (the session's vocabulary above the sync models'), each only ever
/// inside a `kind_world`.
pub const kind_request: Kind = @fromBackingInt(@intCast(40));
pub const kind_ordered: Kind = @fromBackingInt(@intCast(41));
pub const kind_log: Kind = @fromBackingInt(@intCast(42));
/// One of the others with its world's name ahead of it:
/// `u32 entity | u64 shape | u8 alone | u8 kind | the message`.
pub const kind_world: Kind = @fromBackingInt(@intCast(43));
/// Nothing but the name: a client asks for a world's log.
pub const kind_ask: Kind = @fromBackingInt(@intCast(44));

/// One edit on the wire: op, shape, centre, radius, half extents.
pub const edit_bytes: usize = 2 + 12 + 4 + 12;
/// A log piece's header: the log's length, the first index, the count.
const log_header_bytes: usize = 4 + 4 + 1;
/// Edits per log piece (well inside one 1200-byte datagram).
pub const edits_per_piece: usize = 32;
/// What `kind_world` puts ahead of a message.
pub const name_bytes: usize = 4 + 8 + 1 + 1;
/// The longest message: a whole piece of a log.
const max_message_bytes: usize = log_header_bytes + edits_per_piece * edit_bytes;

/// Where edits go: the world a peer keeps.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Apply one edit (in order).
    apply: *const fn (ctx: *anyopaque, edit: Edit) void,
    /// How many edits the world's log holds.
    count: *const fn (ctx: *anyopaque) usize,
    /// The log's edit at `index` (the host's, for a late joiner).
    at: *const fn (ctx: *anyopaque, index: usize) Edit,
    /// Forget the log's edits past the first `left`.
    cut: *const fn (ctx: *anyopaque, left: usize) void,
};

/// A `Sink` straight onto a `ChunkWorld`: an ordered edit is `world.edit`.
pub const ChunkWorldSink = struct {
    pub fn of(world: *chunk_world.ChunkWorld) Sink {
        return .{ .ctx = world, .apply = apply, .count = count, .at = at, .cut = cut };
    }

    fn cut(ctx: *anyopaque, left: usize) void {
        const world: *chunk_world.ChunkWorld = @ptrCast(@alignCast(ctx));
        _ = world.truncateEdits(left) catch {};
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

/// **What a world's ground is made from**: the spec's and the graph's digests together,
/// without how finely this machine builds and shows it. A player who has set `resolution`,
/// `detail` or `lod_distance` for their own machine has the same ground, and the same holes
/// in it.
pub fn shapeOf(world: *const chunk_world.ChunkWorld) u64 {
    const default: chunk_world.Spec = .{};
    var spec = world.currentSpec();
    spec.resolution = default.resolution;
    spec.detail = default.detail;
    spec.lod_distance = default.lod_distance;
    var hasher: std.hash.Wyhash = .init(0xED17_5A7C_0000_0027);
    const spec_digest = spec.digest();
    const graph_digest = world.graph.digest();
    hasher.update(std.mem.asBytes(&spec_digest));
    hasher.update(std.mem.asBytes(&graph_digest));
    return hasher.final();
}

/// What the host still owes a peer: the log from `next` on.
const CatchUp = struct {
    peer: u8,
    next: usize,
};

pub const EditSync = struct {
    allocator: Allocator,
    net: *NetSession,
    sink: Sink,
    /// The number its entity has on the host: what its messages name it by, with `shape`.
    entity: u32 = 0,
    /// `shapeOf` its world.
    shape: u64,
    /// Whether it is the only ground of that shape on this side and was not sent by the
    /// host (`Replicated`): then so is one like it on the other side, whatever its number.
    alone: bool = false,
    /// Its entity on this side, the instance it was made on (`Instance.serial`), and how
    /// often that one's log had been put back (`ChunkWorld.log_resets`).
    local: u32 = 0,
    serial: u64 = 0,
    resets: u32 = 0,
    /// What the sides told each other of its log until now is not what counts: it is new
    /// here, was put back, or had another name. The next pump asks for the whole log on a
    /// client, and sends it to everyone from the host.
    is_anew: bool = false,
    /// How many edits its world held as `pumpWorlds` began, and whether some were taken
    /// back since.
    held_before: usize = 0,
    was_cut: bool = false,
    /// Ordered edits that arrived before the ones they follow, by sequence.
    held: std.AutoHashMapUnmanaged(u32, Edit) = .empty,
    /// The host: peers still being sent the log.
    catch_up: std.ArrayList(CatchUp) = .empty,
    /// Messages refused as malformed or out of range.
    refused: u32 = 0,
    /// Something was sent while handling; flush before the pump returns.
    sent: bool = false,

    pub fn init(allocator: Allocator, net: *NetSession, shape: u64, sink: Sink) EditSync {
        return .{ .allocator = allocator, .net = net, .shape = shape, .sink = sink };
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
            try self.send(1, kind_request, &bytes);
        }
        self.sent = false;
        try self.net.update(now_ms);
    }

    /// **One pump**: the session's datagrams, then every event and message
    /// the edits care about, then what that sent — flushed now, not a frame
    /// later. A session with other readers (a sync model), or with several
    /// worlds, uses `handleEvent` and `pumpWorlds` instead.
    pub fn update(self: *EditSync, now_ms: u64) session_mod.Error!void {
        try self.net.update(now_ms);
        while (self.net.nextEvent()) |event| try self.handleEvent(event);
        try pumpWorlds(self[0..1], now_ms);
    }

    /// A session event: the host starts sending a newcomer the log.
    pub fn handleEvent(self: *EditSync, event: session_mod.Event) session_mod.Error!void {
        switch (event) {
            .peer_joined => |joined| {
                if (self.net.role != .host) return;
                try self.owe(joined.peer, 0);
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
        } else if (message.kind == kind_ask) {
            if (self.net.role != .host) return;
            if (message.bytes.len != 0) {
                self.refused +|= 1;
                return;
            }
            // Who asked may have left since.
            if (self.net.peerById(message.peer) == null) return;
            try self.owe(message.peer, 0);
        }
    }

    /// A message on the reliable channel, with this world's name ahead of it. The host never
    /// fills the last quarter of a window: what else has to get through (that somebody
    /// joined, that a thing is gone) does not wait for a long log.
    fn send(self: *EditSync, peer: u8, kind: Kind, bytes: []const u8) session_mod.Error!void {
        if (self.net.role == .host and self.net.reliableRoom(peer) <= channel_mod.window / 4) return error.WindowFull;
        var out: [name_bytes + max_message_bytes]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], self.entity, .little);
        std.mem.writeInt(u64, out[4..12], self.shape, .little);
        out[12] = @intFromBool(self.alone);
        out[13] = @backingInt(kind);
        @memcpy(out[name_bytes..][0..bytes.len], bytes);
        return self.net.send(peer, kind_world, out[0 .. name_bytes + bytes.len], true);
    }

    /// The log from its beginning, once (`is_anew`): the host owes it to everyone, a client
    /// asks for it, as soon as there is room.
    fn beginAnew(self: *EditSync) session_mod.Error!void {
        if (!self.is_anew) return;
        if (self.net.role == .host) {
            for (self.net.peers.items) |*peer| {
                if (peer.joined) try self.owe(peer.id, 0);
            }
        } else {
            if (!self.net.isJoined()) return;
            self.send(1, kind_ask, "") catch |err| switch (err) {
                error.WindowFull => return,
                else => return err,
            };
            self.sent = true;
        }
        self.is_anew = false;
    }

    /// Whether `pumpWorlds` changed its world: the ground is to be made again.
    pub fn isChanged(self: *const EditSync) bool {
        return self.was_cut or self.sink.count(self.sink.ctx) != self.held_before;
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
            self.send(peer.id, kind_ordered, &bytes) catch |err| switch (err) {
                error.WindowFull => try self.owe(peer.id, sequence),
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

    /// The host: `peer` is to be sent the log from `next` on.
    fn owe(self: *EditSync, peer: u8, next: usize) error{OutOfMemory}!void {
        for (self.catch_up.items) |*owed| {
            if (owed.peer != peer) continue;
            owed.next = @min(owed.next, next);
            return;
        }
        try self.catch_up.append(self.allocator, .{ .peer = peer, .next = next });
    }

    /// A client: the host's log is not this side's past the first `left` edits.
    fn cut(self: *EditSync, left: usize) void {
        // All of these came before what tells the two apart.
        self.held.clearRetainingCapacity();
        if (left >= self.sink.count(self.sink.ctx)) return;
        self.sink.cut(self.sink.ctx, left);
        self.was_cut = true;
    }

    /// A client: apply in order, hold what came early, drop repeats. Another edit in the
    /// place of one that is here is of a log that began anew.
    fn receive(self: *EditSync, sequence: u32, edit: Edit) session_mod.Error!void {
        if (sequence < self.sink.count(self.sink.ctx)) {
            if (std.meta.eql(self.sink.at(self.sink.ctx, sequence), edit)) return;
            self.cut(sequence);
        }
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
        const total = std.mem.readInt(u32, bytes[0..4], .little);
        const first = std.mem.readInt(u32, bytes[4..8], .little);
        const count = bytes[8];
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
        for (0..count) |index| {
            const start = log_header_bytes + index * edit_bytes;
            const edit = decodeEdit(bytes[start..][0..edit_bytes]) orelse {
                self.refused +|= 1;
                return;
            };
            try self.receive(first + @as(u32, @intCast(index)), edit);
        }
        // The host sent all it had before this, so what is here past its log's end, or waits
        // for a place there, is of the log before.
        if (total <= self.sink.count(self.sink.ctx)) self.cut(total);
    }

    /// The host: send each late joiner the next pieces of the log while the
    /// channel's window has room (a full window waits for the next pump).
    fn pumpCatchUp(self: *EditSync) session_mod.Error!void {
        if (self.net.role != .host) return;
        const total = self.sink.count(self.sink.ctx);
        var index: usize = 0;
        while (index < self.catch_up.items.len) {
            const owed = &self.catch_up.items[index];
            // An empty log still says that it is empty.
            const is_sent = while (owed.next < total or (total == 0 and owed.next == 0)) {
                const count = @min(edits_per_piece, total - owed.next);
                self.sendPiece(owed.peer, owed.next, count, total) catch |err| switch (err) {
                    error.WindowFull => break false,
                    else => return err,
                };
                owed.next += count;
                if (count == 0) break true;
            } else true;
            if (is_sent) {
                _ = self.catch_up.orderedRemove(index);
            } else index += 1;
        }
    }

    fn sendPiece(self: *EditSync, peer: u8, first: usize, count: usize, total: usize) session_mod.Error!void {
        var bytes: [max_message_bytes]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], @intCast(total), .little);
        std.mem.writeInt(u32, bytes[4..8], @intCast(first), .little);
        bytes[8] = @intCast(count);
        for (0..count) |index| {
            encodeEdit(self.sink.at(self.sink.ctx, first + index), bytes[log_header_bytes + index * edit_bytes ..][0..edit_bytes]);
        }
        try self.send(peer, kind_log, bytes[0 .. log_header_bytes + count * edit_bytes]);
        self.sent = true;
    }
};

/// **One pump for all the worlds of a scene**: each waiting message to the world it
/// is about, then what each world owes, flushed at once. They share one session.
pub fn pumpWorlds(worlds: []EditSync, now_ms: u64) session_mod.Error!void {
    if (worlds.len == 0) return;
    const net = worlds[0].net;
    for (worlds) |*world| {
        world.held_before = world.sink.count(world.sink.ctx);
        world.was_cut = false;
    }
    while (net.nextEditMessage()) |message| try deliver(worlds, message);
    var sent = false;
    for (worlds) |*world| {
        try world.beginAnew();
        try world.pumpCatchUp();
        sent = sent or world.sent;
        world.sent = false;
    }
    if (sent) try net.update(now_ms);
}

/// Hand `message` to the world it is about. One about a world that is not here is
/// dropped: the edits of a world nobody has are nobody's.
pub fn deliver(worlds: []EditSync, message: session_mod.Message) session_mod.Error!void {
    const bytes = message.bytes;
    if (message.kind != kind_world or bytes.len < name_bytes) return;
    const entity = std.mem.readInt(u32, bytes[0..4], .little);
    const shape = std.mem.readInt(u64, bytes[4..12], .little);
    const world = worldNamed(worlds, entity, shape, bytes[12] != 0) orelse return;
    var about = message;
    about.kind = @fromBackingInt(bytes[13]);
    about.bytes = bytes[name_bytes..];
    return world.handleMessage(about);
}

/// The world that the other side calls so, or null (`EditSync.alone`).
fn worldNamed(worlds: []EditSync, entity: u32, shape: u64, alone: bool) ?*EditSync {
    for (worlds) |*world| {
        if (world.entity == entity and world.shape == shape) return world;
    }
    if (!alone) return null;
    for (worlds) |*world| {
        if (world.alone and world.shape == shape) return world;
    }
    return null;
}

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
        fn cut(_: *anyopaque, _: usize) void {}
    };
    var anchor: u8 = 0;
    var sync = EditSync.init(allocator, &net, 1234, .{ .ctx = &anchor, .apply = Nowhere.apply, .count = Nowhere.count, .at = Nowhere.at, .cut = Nowhere.cut });
    defer sync.deinit();

    var bytes: [log_header_bytes + 2 * edit_bytes]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], 2, .little);
    std.mem.writeInt(u32, bytes[4..8], 0xFFFF_FFFF, .little);
    bytes[8] = 2;
    const edit: Edit = .{ .op = .dig, .shape = .sphere, .center = .{ 0, 10, 0 }, .radius = 1.5 };
    encodeEdit(edit, bytes[log_header_bytes..][0..edit_bytes]);
    encodeEdit(edit, bytes[log_header_bytes + edit_bytes ..][0..edit_bytes]);
    try sync.receiveLog(&bytes);
    try std.testing.expect(sync.refused >= 1);
}
