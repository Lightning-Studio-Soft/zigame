//! The input message's codec: what is written reads back the same, a held
//! key is one run, and anything else a peer could send is refused whole.
const std = @import("std");
const input_wire = @import("input_wire.zig");
const input_frame_mod = @import("input_frame.zig");
const quantize = @import("quantize.zig");

const Message = input_wire.Message;
const InputFrame = input_frame_mod.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A seeded message with every kind of content: acks, blocks before and after
/// the base, runs of held frames, buttons and axes changing.
fn randomMessage(random: std.Random) Message {
    var message = Message{ .base = random.intRangeAtMost(u64, 0, 1 << 40) };
    message.ack_count = random.intRangeAtMost(u8, 0, input_wire.max_slots);
    for (message.held[0..message.ack_count]) |*held| held.* = message.base + random.intRangeAtMost(u64, 0, 300);
    var slots: [input_wire.max_slots]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    random.shuffle(u8, &slots);
    message.block_count = random.intRangeAtMost(u8, 0, input_wire.max_slots);
    for (message.blocks[0..message.block_count], slots[0..message.block_count], 0..) |*block, slot, block_index| {
        block.slot = slot;
        block.first = message.base -| random.intRangeAtMost(u64, 0, 40) + random.intRangeAtMost(u64, 0, 40);
        block.count = random.intRangeAtMost(u8, 1, input_wire.max_block_frames);
        var frame = InputFrame{};
        for (message.blockFrames(block_index)[0..block.count]) |*out| {
            if (random.float(f32) < 0.3) frame.buttons ^= @as(u32, 1) << random.int(u5);
            if (random.float(f32) < 0.2) frame.axes[random.intRangeLessThan(usize, 0, input_frame_mod.max_axes)] = random.int(i16);
            out.* = frame;
        }
    }
    return message;
}

test "a message reads back as written: acks, slots in any order, blocks either side of the base, runs of every length" {
    var prng = std.Random.Xoshiro256.init(21);
    var buffer: [16 * 1024]u8 = undefined;
    var iteration: usize = 0;
    while (iteration < 400) : (iteration += 1) {
        const message = randomMessage(prng.random());
        const bytes = try input_wire.encode(&message, &buffer);
        var decoded: Message = .{};
        try input_wire.decode(bytes, &decoded);
        try expect(message.eql(&decoded));
    }
}

test "a held key over twelve ticks is one run: a few bytes where twelve 20-byte frames were 240" {
    var buffer: [1024]u8 = undefined;
    var message = Message{ .base = 36_000, .ack_count = 2, .held = .{ 36_010, 36_012, 0, 0, 0, 0, 0, 0 } };
    const header = (try input_wire.encode(&message, &buffer)).len;
    message.block_count = 1;
    message.blocks[0] = .{ .slot = 2, .first = 36_001, .count = 12 };
    // `fire` held and the stick pushed east the whole time.
    const held = InputFrame{ .buttons = 0b1000, .axes = .{ 32767, 0, 0, 0, 0, 0, 0, 0 } };
    @memset(message.blockFrames(0)[0..12], held);
    const with_block = (try input_wire.encode(&message, &buffer)).len;
    std.debug.print("\ninput message: acks {d} bytes, a held key over twelve ticks {d} more\n", .{ header, with_block - header });
    try expect(with_block - header <= 8);
    // …and a key let go halfway is a second run, a byte or two more.
    message.blockFrames(0)[6].buttons = 0;
    @memset(message.blockFrames(0)[7..12], InputFrame{ .axes = held.axes });
    const two_runs = (try input_wire.encode(&message, &buffer)).len;
    try expect(two_runs - with_block <= 3);
    var decoded: Message = .{};
    try input_wire.decode((try input_wire.encode(&message, &buffer)), &decoded);
    try expect(message.eql(&decoded));
}

test "a message that does not fit says so, and the caller sends fewer frames" {
    var prng = std.Random.Xoshiro256.init(5);
    var message = Message{ .block_count = 1 };
    message.blocks[0] = .{ .slot = 1, .first = 0, .count = 64 };
    for (message.blockFrames(0)) |*frame| {
        frame.buttons = prng.random().int(u32);
        for (&frame.axes) |*axis| axis.* = prng.random().int(i16);
    }
    var small: [64]u8 = undefined;
    try expectError(error.NoSpace, input_wire.encode(&message, &small));
    message.blocks[0].count = 1;
    _ = try input_wire.encode(&message, &small);
}

/// Bytes from a hand-written bit stream.
const Hand = struct {
    buffer: [64]u8 = undefined,
    writer: quantize.BitWriter = undefined,

    fn begin(self: *Hand) void {
        self.writer = quantize.BitWriter.init(&self.buffer);
    }

    fn bytes(self: *Hand) []const u8 {
        return self.buffer[0..self.writer.byteLen()];
    }
};

/// base 10, no acks, then `blocks` written by the caller.
fn startBlocks(hand: *Hand, block_count: u4) void {
    hand.begin();
    hand.writer.varint(10);
    hand.writer.bits(0, 4);
    hand.writer.bits(block_count, 4);
}

fn blockHeader(hand: *Hand, slot: u8, offset: i64, count: u8) void {
    hand.writer.bits(slot - 1, 3);
    hand.writer.signed(offset);
    hand.writer.bits(count - 1, 6);
}

/// A run of `length` ticks of the empty frame's neighbour: one button.
fn run(hand: *Hand, length: u64) void {
    hand.writer.varint(length);
    hand.writer.flag(true);
    hand.writer.varint(1);
    hand.writer.flag(false);
}

test "a stranger's message is refused whole: counts past their bounds, empty or overlong runs, a slot twice, ticks past 64 bits, trailing bytes" {
    var decoded: Message = .{};
    var hand: Hand = .{};

    // The well-formed reference the cases below break one thing of.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, -3, 4);
    run(&hand, 4);
    try input_wire.decode(hand.bytes(), &decoded);
    try expectEqual(@as(u64, 7), decoded.blocks[0].first);
    try expectEqual(@as(u64, 1), decoded.frame(0, 3)[0].buttons);

    // Nine acks.
    hand.begin();
    hand.writer.varint(10);
    hand.writer.bits(9, 4);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // Nine blocks.
    startBlocks(&hand, 9);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // A run of length 0.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 4);
    run(&hand, 0);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // A run longer than what is left of its block.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 4);
    run(&hand, 3);
    run(&hand, 2);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // The same slot twice.
    startBlocks(&hand, 2);
    blockHeader(&hand, 3, 0, 1);
    run(&hand, 1);
    blockHeader(&hand, 3, 1, 1);
    run(&hand, 1);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // A block that starts before tick 0.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, -11, 1);
    run(&hand, 1);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // A block whose last tick is past 64 bits.
    hand.begin();
    hand.writer.varint(std.math.maxInt(u64) - 1);
    hand.writer.bits(0, 4);
    hand.writer.bits(1, 4);
    blockHeader(&hand, 2, 0, 3);
    run(&hand, 3);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // An ack past 64 bits.
    hand.begin();
    hand.writer.varint(std.math.maxInt(u64) - 1);
    hand.writer.bits(1, 4);
    hand.writer.varint(5);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // A buttons change of nothing, an axis mask of nothing.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 1);
    hand.writer.varint(1);
    hand.writer.flag(true);
    hand.writer.varint(0);
    hand.writer.flag(false);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 1);
    hand.writer.varint(1);
    hand.writer.flag(false);
    hand.writer.flag(true);
    hand.writer.bits(0, 8);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
    // A buttons change past 32 bits is a map's 33rd to 64th action
    // (protocol 6); one wider than 64 bits is not a number at all.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 1);
    hand.writer.varint(1);
    hand.writer.flag(true);
    hand.writer.varint(1 << 63 | 1 << 32);
    hand.writer.flag(false);
    try input_wire.decode(hand.bytes(), &decoded);
    try expectEqual(@as(u64, 1 << 63 | 1 << 32), decoded.frame(0, 0)[0].buttons);
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 1);
    hand.writer.varint(1);
    hand.writer.flag(true);
    for (0..10) |_| {
        hand.writer.bits(0x7f, 7);
        hand.writer.flag(true);
    }
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));

    // Trailing bytes, and padding that is not zero.
    startBlocks(&hand, 1);
    blockHeader(&hand, 2, 0, 1);
    run(&hand, 1);
    var longer: [65]u8 = undefined;
    const valid = hand.bytes();
    @memcpy(longer[0..valid.len], valid);
    longer[valid.len] = 0;
    try input_wire.decode(valid, &decoded);
    try expectError(error.Malformed, input_wire.decode(longer[0 .. valid.len + 1], &decoded));
    const padding_bits = valid.len * 8 - hand.writer.bit;
    try expect(padding_bits > 0);
    longer[valid.len - 1] |= 0x80;
    try expectError(error.Malformed, input_wire.decode(longer[0..valid.len], &decoded));
}

test "the fuzz corpus's lockstep-input seed carries the input message it says it does" {
    const corpus = @import("fuzz_corpus");
    const channel_mod = @import("channel.zig");
    const seed = for (corpus.seedsOf("net_packet")) |entry| {
        if (std.mem.eql(u8, entry.name, "lockstep-input.bin")) break entry.bytes;
    } else return error.SeedMissing;
    // The packet header, then one unreliable message on the `input` channel.
    try expectEqual(channel_mod.protocol_version, std.mem.readInt(u16, seed[4..6], .little));
    const body = seed[channel_mod.header_len + 4 ..];
    try expectEqual(@as(u8, 16), seed[channel_mod.header_len + 1]);
    var decoded: Message = .{};
    try input_wire.decode(body, &decoded);
    try expectEqual(@as(u64, 36_000), decoded.base);
    try expectEqual(@as(u8, 2), decoded.ack_count);
    try expectEqual(@as(u64, 36_022), decoded.held[0]);
    try expectEqual(@as(u64, 36_013), decoded.held[1]);
    try expectEqual(@as(u8, 1), decoded.block_count);
    const block = decoded.blocks[0];
    try expectEqual(@as(u8, 1), block.slot);
    try expectEqual(@as(u64, 36_010), block.first);
    try expectEqual(@as(u8, 12), block.count);
    // Fire held with the stick east for seven ticks, then fire let go.
    try expectEqual(@as(u64, 0b1000), decoded.frame(0, 6)[0].buttons);
    try expectEqual(@as(i16, 32767), decoded.frame(0, 6)[0].axes[0]);
    try expectEqual(@as(u64, 0), decoded.frame(0, 7)[0].buttons);
    try expect(decoded.frame(0, 11)[0].eql(.{ .axes = .{ 32767, 0, 0, 0, 0, 0, 0, 0 } }));
}

test "the fuzz corpus's rollback-input seed carries a rollback client's message: its base its oldest ack, a block from before it" {
    const corpus = @import("fuzz_corpus");
    const channel_mod = @import("channel.zig");
    const seed = for (corpus.seedsOf("net_packet")) |entry| {
        if (std.mem.eql(u8, entry.name, "rollback-input.bin")) break entry.bytes;
    } else return error.SeedMissing;
    try expectEqual(channel_mod.protocol_version, std.mem.readInt(u16, seed[4..6], .little));
    try expectEqual(@as(u8, 16), seed[channel_mod.header_len + 1]);
    var decoded: Message = .{};
    try input_wire.decode(seed[channel_mod.header_len + 4 ..], &decoded);
    // Slot 1 confirmed through 36,000 (the base), its own slot 2 held
    // through 36,013; the host acknowledged slot 2 through 35,994.
    try expectEqual(@as(u64, 36_000), decoded.base);
    try expectEqual(@as(u8, 2), decoded.ack_count);
    try expectEqual(@as(u64, 36_000), decoded.held[0]);
    try expectEqual(@as(u64, 36_013), decoded.held[1]);
    try expectEqual(@as(u8, 1), decoded.block_count);
    const block = decoded.blocks[0];
    try expectEqual(@as(u8, 2), block.slot);
    try expectEqual(@as(u64, 35_995), block.first);
    try expectEqual(@as(u8, 18), block.count);
    // Walking right, then 236 + light: down, down-right, right + light, let go.
    try expectEqual(@as(u64, 0b100), decoded.frame(0, 4)[0].buttons);
    try expectEqual(@as(u64, 0b10000), decoded.frame(0, 5)[0].buttons);
    try expectEqual(@as(u64, 0b10100), decoded.frame(0, 7)[0].buttons);
    try expectEqual(@as(u64, 0b1100), decoded.frame(0, 9)[0].buttons);
    try expectEqual(@as(u64, 0), decoded.frame(0, 17)[0].buttons);
}

test "every strict prefix of a message is refused" {
    var prng = std.Random.Xoshiro256.init(77);
    var buffer: [16 * 1024]u8 = undefined;
    var iteration: usize = 0;
    while (iteration < 40) : (iteration += 1) {
        const message = randomMessage(prng.random());
        const bytes = try input_wire.encode(&message, &buffer);
        var decoded: Message = .{};
        var cut: usize = 0;
        while (cut < bytes.len) : (cut += 1) {
            try expectError(error.Malformed, input_wire.decode(bytes[0..cut], &decoded));
        }
    }
}

test "adversarial: a block at maxInt(u64) is refused so FrameStore tick + 1 never overflows" {
    var decoded: Message = .{};
    var hand: Hand = .{};
    hand.begin();
    hand.writer.varint(std.math.maxInt(u64));
    hand.writer.bits(0, 4);
    hand.writer.bits(1, 4);
    blockHeader(&hand, 2, 0, 1);
    run(&hand, 1);
    try expectError(error.Malformed, input_wire.decode(hand.bytes(), &decoded));
}

test "a 200-action map's message carries every page: a press past the first 64 reads back, and a bit or an axis past the reader's map is refused" {
    const shape = input_frame_mod.Shape{ .buttons = 198, .axes = 10 };
    var message: Message = .{ .base = 500, .block_count = 1 };
    try message.widen(std.testing.allocator, shape);
    defer message.deinit();
    message.blocks[0] = .{ .slot = 2, .first = 500, .count = 6 };
    // act150 pressed from the second tick, the tenth axis pushed from the fifth.
    for (0..6) |index| {
        const frame = message.frameMut(0, index);
        if (index >= 1) frame[2].buttons |= @as(u64, 1) << 22;
        if (index >= 4) frame[1].axes[1] = -32768;
    }
    var buffer: [1024]u8 = undefined;
    const bytes = try input_wire.encode(&message, &buffer);
    var decoded: Message = .{};
    try decoded.widen(std.testing.allocator, shape);
    defer decoded.deinit();
    try input_wire.decode(bytes, &decoded);
    try expect(message.eql(&decoded));
    try expectEqual(@as(u64, 1 << 22), decoded.frame(0, 3)[2].buttons);
    try expectEqual(@as(i16, -32768), decoded.frame(0, 5)[1].axes[1]);
    std.debug.print("\na 200-action map's six ticks in one block: {d} bytes\n", .{bytes.len});

    // A reader whose map is four pages too, but of 197 digital actions,
    // refuses a press of the 198th; one of nine axes, a push of the tenth.
    var other_buffer: [1024]u8 = undefined;
    message.frameMut(0, 2)[3].buttons = 1 << 5;
    const past_button = try input_wire.encode(&message, &other_buffer);
    var short: Message = .{};
    try short.widen(std.testing.allocator, .{ .buttons = 197, .axes = 10 });
    defer short.deinit();
    try expectError(error.Malformed, input_wire.decode(past_button, &short));
    try input_wire.decode(past_button, &decoded);
    var fewer_axes: Message = .{};
    try fewer_axes.widen(std.testing.allocator, .{ .buttons = 198, .axes = 9 });
    defer fewer_axes.deinit();
    try expectError(error.Malformed, input_wire.decode(bytes, &fewer_axes));
}
