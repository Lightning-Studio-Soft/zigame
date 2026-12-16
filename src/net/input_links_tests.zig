//! The input links on their own: a link holds nothing until it says
//! otherwise, a message carries a slot from the link's ack up to what the
//! sender holds, the host owes a client every slot but the client's own, and
//! a message nobody can read is refused whole with nothing believed.
const std = @import("std");
const input_links = @import("input_links.zig");
const input_wire = @import("input_wire.zig");
const session_mod = @import("session.zig");
const sim_network = @import("sim_network.zig");
const input_frame_mod = @import("input_frame.zig");

const Links = input_links.Links;
const FrameStore = input_links.FrameStore;
const NetSession = session_mod.NetSession;
const SimNetwork = sim_network.SimNetwork;
const InputFrame = input_frame_mod.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const game_id: u64 = 0xABCD_0000_0000_0003;

/// A host and `count - 1` clients, joined, on a clean simulated wire.
const Star = struct {
    network: *SimNetwork,
    sessions: []NetSession,
    now_ms: u64 = 0,

    fn init(count: u8) !Star {
        const network = try SimNetwork.create(allocator, count, .{}, 1);
        errdefer network.destroy();
        const sessions = try allocator.alloc(NetSession, count);
        errdefer allocator.free(sessions);
        sessions[0] = NetSession.host(allocator, network.transport(0), game_id, count);
        var index: u8 = 1;
        while (index < count) : (index += 1) sessions[index] = try NetSession.join(allocator, network.transport(index), game_id, .{ .hub = 0 });
        var star = Star{ .network = network, .sessions = sessions };
        var waited: u32 = 0;
        while (waited < 500) : (waited += 1) {
            try star.pump();
            var joined: u8 = 1;
            for (sessions[1..]) |*session| {
                if (session.isJoined()) joined += 1;
            }
            if (joined == count) break;
        }
        try star.pump();
        for (sessions) |*session| {
            while (session.nextEvent()) |_| {}
        }
        return star;
    }

    fn deinit(self: *Star) void {
        for (self.sessions) |*session| session.deinit();
        allocator.free(self.sessions);
        self.network.destroy();
    }

    fn pump(self: *Star) !void {
        var step: u32 = 0;
        while (step < 3) : (step += 1) {
            for (self.sessions) |*session| try session.update(self.now_ms);
            self.network.advance(1);
            self.now_ms += 1;
        }
    }

    /// The next input message `index` received, decoded.
    fn nextInput(self: *Star, index: usize, out: *input_wire.Message) !bool {
        while (self.sessions[index].nextMessage()) |message| {
            if (message.kind != .input) continue;
            try input_wire.decode(message.bytes, out);
            return true;
        }
        return false;
    }
};

fn frameFor(tick: u64) InputFrame {
    return .{ .buttons = @intCast(tick / 4 % 3) };
}

test "a new link holds nothing, so the first message starts at tick 0; once it acks, the next starts there" {
    var star = try Star.init(2);
    defer star.deinit();
    var store: FrameStore = .{};
    var tick: u64 = 0;
    while (tick < 10) : (tick += 1) store.put(1, tick, &.{frameFor(tick)});
    var links: Links = .{};
    const held = [_]u64{ 0, 10 };
    // The client (slot 2) sends its own slot to the host.
    const client = &star.sessions[1];
    const frames = try links.sendTo(client, &store, .{ .peer = 1, .link_slot = 1, .local_slot = 2, .role = .client, .players = 2, .base = 0, .held = &held, .window = 32 });
    try expectEqual(@as(?u64, 10), frames);
    try star.pump();
    var message: input_wire.Message = .{};
    try expect(try star.nextInput(0, &message));
    try expectEqual(@as(u8, 1), message.block_count);
    try expectEqual(@as(u8, 2), message.blocks[0].slot);
    try expectEqual(@as(u64, 0), message.blocks[0].first);
    try expectEqual(@as(u8, 10), message.blocks[0].count);
    for (0..message.blocks[0].count) |index| try expect(message.frame(0, index)[0].eql(frameFor(index)));

    // The host says it holds slot 2 through tick 6.
    var reply: input_wire.Message = .{ .base = 0, .ack_count = 2 };
    reply.held = .{ 3, 7, 0, 0, 0, 0, 0, 0 };
    var buffer: [256]u8 = undefined;
    try expect(links.accept(1, try input_wire.encode(&reply, &buffer), 2) != null);
    try expectEqual(@as(u64, 7), links.linkFor(1).?.held[1]);
    // An older ack never takes it back.
    reply.held = .{ 3, 5, 0, 0, 0, 0, 0, 0 };
    try expect(links.accept(1, try input_wire.encode(&reply, &buffer), 2) != null);
    try expectEqual(@as(u64, 7), links.linkFor(1).?.held[1]);
    try expectEqual(@as(?u64, 3), try links.sendTo(client, &store, .{ .peer = 1, .link_slot = 1, .local_slot = 2, .role = .client, .players = 2, .base = 0, .held = &held, .window = 32 }));
    try star.pump();
    try expect(try star.nextInput(0, &message));
    try expectEqual(@as(u64, 7), message.blocks[0].first);
    try expectEqual(@as(u8, 3), message.blocks[0].count);
    // A window caps one message; the rest goes in the next.
    try expectEqual(@as(?u64, 2), try links.sendTo(client, &store, .{ .peer = 1, .link_slot = 1, .local_slot = 2, .role = .client, .players = 2, .base = 0, .held = &held, .window = 2 }));
}

test "the host owes a client every slot but the client's own, each from that client's acks" {
    var star = try Star.init(3);
    defer star.deinit();
    var store: FrameStore = .{};
    var tick: u64 = 0;
    while (tick < 8) : (tick += 1) {
        store.put(0, tick, &.{frameFor(tick)});
        store.put(1, tick, &.{frameFor(tick + 1)});
        store.put(2, tick, &.{frameFor(tick + 2)});
    }
    var links: Links = .{};
    // The host holds slots 1 and 2 through 7, slot 3 only through 4. A
    // rollback's base is its oldest ack.
    const held = [_]u64{ 8, 8, 5 };
    const host = &star.sessions[0];
    const client_slot: u8 = star.sessions[1].local_slot;
    const expected: u64 = 8 + @as(u64, if (client_slot == 3) 8 else 5);
    try expectEqual(@as(?u64, expected), try links.sendTo(host, &store, .{ .peer = star.sessions[1].local_id, .link_slot = client_slot, .local_slot = 1, .role = .host, .players = 3, .base = 5, .held = &held, .window = 32 }));
    try star.pump();
    var message: input_wire.Message = .{};
    try expect(try star.nextInput(1, &message));
    try expectEqual(@as(u64, 5), message.base);
    try expectEqual(@as(u8, 3), message.ack_count);
    try expectEqual(@as(u8, 2), message.block_count);
    for (message.blockSlice()) |*block| {
        try expect(block.slot != client_slot);
        try expectEqual(@as(u64, 0), block.first);
        try expectEqual(@as(u8, if (block.slot == 3) 5 else 8), block.count);
    }
}

test "a message nobody can read is refused whole, and its acks are not believed" {
    var links: Links = .{};
    // Fifteen slots acknowledged, where a message speaks of eight at most.
    try expect(links.accept(4, &.{ 0x00, 0x0F }, 2) == null);
    try expect(links.accept(4, &.{}, 2) == null);
    // Nothing noted: the link (made on asking) holds nothing.
    try expectEqual(@as(u64, 0), links.linkFor(4).?.held[0]);
}
