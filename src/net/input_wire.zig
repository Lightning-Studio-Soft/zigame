//! **The input message** (docs/NETWORKING.md → "Lockstep" → "The input
//! message"), lockstep's and rollback's alike (`input_links.zig` sends it):
//! what one peer tells one link on a tick — how far it holds every slot's
//! frames (its **acks**), and the frames of each slot that link has not
//! acknowledged yet, **run-length and delta coded**, because a player's frame
//! is nearly always the frame before (a held key, a stick at rest).
//!
//! A bit stream (`quantize.BitWriter`, least significant bit first), padded
//! with zero bits to a whole byte:
//!
//! ```
//! base          varint    the tick every other is written against: lockstep's next tick to
//!                         simulate, rollback's oldest ack (it holds no slot below it)
//! ack_count     4 bits    slots acknowledged, 0 … 8 (slot 1 first)
//!   held        varint    × ack_count: the first tick of that slot the sender does NOT hold
//!                         (it holds every one before it), minus `base`
//! block_count   4 bits    slots with frames, 0 … 8, each slot at most once
//!   slot        3 bits    the slot, minus 1
//!   first       zigzag    the tick of the block's first frame, minus `base`
//!   count       6 bits    frames in the block, minus 1 (1 … 64)
//!   runs                  until `count` frames are covered:
//!     length    varint    ticks this frame holds for, 1 … what is left of `count`
//!     pages               × the frame's pages (`input_frame.Shape`; one for every map
//!                         of up to 64 digital and 8 axis actions):
//!       buttons? 1 bit    the page's buttons differ from the frame before's
//!         xor   varint    the buttons XOR the frame before's
//!       axes?   1 bit     a page's axis differs from the frame before's
//!         mask  8 bits    which axes
//!         value 16 bits   × the bits set: that axis's new value
//! ```
//!
//! "The frame before" is the previous run's frame, and the empty frame for a
//! block's first run, so a block reads on its own: a lost message never makes
//! the next one unreadable. A held key over twelve ticks is one run — about
//! three bytes where twelve 20-byte frames were 240. A frame of several pages
//! costs two bits a run for each page that did not change.
//!
//! `decode` checks every count and every read against what is left — a peer's
//! packet is a stranger's bytes, and the fuzz target `net_packet` feeds this
//! parser anything — and refuses the whole message on the first thing wrong:
//! a count past its bound, a run of length 0 or past its block, a slot twice,
//! a tick that does not fit in 64 bits, trailing bytes, padding that is not
//! zero, a bit or an axis past the reader's own map (`Shape.holds`).
const std = @import("std");
const input_frame_mod = @import("input_frame.zig");
const quantize = @import("quantize.zig");

const InputFrame = input_frame_mod.InputFrame;
const Shape = input_frame_mod.Shape;
const BitWriter = quantize.BitWriter;
const BitReader = quantize.BitReader;
const Allocator = std.mem.Allocator;

/// Slots one message speaks of: lockstep's and rollback's players
/// (`input_links.max_players`); state sync's sixteen never use it.
pub const max_slots: usize = 8;
/// Frames one block carries at most.
pub const max_block_frames: usize = 64;

pub const Error = error{
    /// Not a message this version writes (the file comment lists why).
    Malformed,
};

/// One slot's frames for consecutive ticks from `first` (in
/// `Message.frames`).
pub const Block = struct {
    /// 1 … `max_slots`.
    slot: u8 = 0,
    first: u64 = 0,
    count: u8 = 0,
};

/// One input message, decoded (or about to be encoded).
pub const Message = struct {
    /// The tick the others are written against, at or below every `held`:
    /// lockstep's next tick to simulate, rollback's oldest ack.
    base: u64 = 0,
    /// Slots acknowledged, from slot 1.
    ack_count: u8 = 0,
    /// `held[slot - 1]`: the first tick of that slot the sender does not
    /// hold; it holds every tick before it. Never below `base`.
    held: [max_slots]u64 = @splat(0),
    block_count: u8 = 0,
    blocks: [max_slots]Block = @splat(.{}),
    /// Every block's frames: block `b`'s `i`-th is `frame(b, i)`. One page
    /// each, unless `widen` made room for a map of more.
    frames: input_frame_mod.Frames(max_slots * max_block_frames) = .{},
    /// The map the frames are read against (`decode` refuses a frame past it).
    shape: Shape = .{},

    /// Room for frames of `shape` (a match's start); `deinit` frees it.
    pub fn widen(self: *Message, allocator: Allocator, shape: Shape) error{OutOfMemory}!void {
        try self.frames.widen(allocator, shape.pages());
        self.shape = shape;
    }

    pub fn deinit(self: *Message) void {
        self.frames.deinit();
    }

    /// The blocks in the message.
    pub fn blockSlice(self: *const Message) []const Block {
        return self.blocks[0..self.block_count];
    }

    /// Block `block`'s `index`-th frame, its pages.
    pub fn frame(self: *const Message, block: usize, index: usize) []const InputFrame {
        return self.frames.get(block * max_block_frames + index);
    }

    pub fn frameMut(self: *Message, block: usize, index: usize) []InputFrame {
        return self.frames.at(block * max_block_frames + index);
    }

    /// Block `block`'s room: `max_block_frames` frames, each frame's pages
    /// one after another.
    pub fn blockFrames(self: *Message, block: usize) []InputFrame {
        return self.frames.run(block * max_block_frames, max_block_frames);
    }

    /// Whether two messages say the same thing (`frames` past `count` and
    /// acks past `ack_count` are not part of a message).
    pub fn eql(self: *const Message, other: *const Message) bool {
        if (self.base != other.base or self.ack_count != other.ack_count or self.block_count != other.block_count) return false;
        if (!std.mem.eql(u64, self.held[0..self.ack_count], other.held[0..other.ack_count])) return false;
        for (self.blockSlice(), other.blockSlice(), 0..) |*mine, *theirs, block| {
            if (mine.slot != theirs.slot or mine.first != theirs.first or mine.count != theirs.count) return false;
            for (0..mine.count) |index| {
                if (!input_frame_mod.eqlPages(self.frame(block, index), other.frame(block, index))) return false;
            }
        }
        return true;
    }
};

/// **Write `message` into `out`**: the bytes used, or `NoSpace` when it does
/// not fit (the caller sends fewer frames). Every count must be in bounds and
/// every `held` at or past `base` — the message's own invariants, asserted.
pub fn encode(message: *const Message, out: []u8) error{NoSpace}![]const u8 {
    std.debug.assert(message.ack_count <= max_slots and message.block_count <= max_slots);
    var writer = BitWriter.init(out);
    writer.varint(message.base);
    writer.bits(message.ack_count, 4);
    for (message.held[0..message.ack_count]) |held| {
        std.debug.assert(held >= message.base);
        writer.varint(held - message.base);
    }
    writer.bits(message.block_count, 4);
    const empty: [1]InputFrame = .{.{}};
    for (message.blockSlice(), 0..) |*block, block_index| {
        std.debug.assert(block.slot >= 1 and block.slot <= max_slots);
        std.debug.assert(block.count >= 1 and block.count <= max_block_frames);
        writer.bits(block.slot - 1, 3);
        writer.signed(tickOffset(block.first, message.base));
        writer.bits(block.count - 1, 6);
        var previous: ?[]const InputFrame = null;
        var index: usize = 0;
        while (index < block.count) {
            const frame = message.frame(block_index, index);
            var length: usize = 1;
            while (index + length < block.count and input_frame_mod.eqlPages(message.frame(block_index, index + length), frame)) length += 1;
            writer.varint(length);
            for (frame, 0..) |page, at| writeDelta(&writer, if (previous) |before| before[at] else empty[0], page);
            previous = frame;
            index += length;
        }
    }
    if (writer.overflow) return error.NoSpace;
    return out[0..writer.byteLen()];
}

/// `first - base` as a signed number (a block may start before the
/// sender's own tick: a link that is behind still needs those frames).
fn tickOffset(first: u64, base: u64) i64 {
    const wide: i128 = @as(i128, first) - @as(i128, base);
    return @intCast(std.math.clamp(wide, std.math.minInt(i64), std.math.maxInt(i64)));
}

fn writeDelta(writer: *BitWriter, previous: InputFrame, frame: InputFrame) void {
    const buttons = frame.buttons ^ previous.buttons;
    writer.flag(buttons != 0);
    if (buttons != 0) writer.varint(buttons);
    var mask: u8 = 0;
    for (frame.axes, previous.axes, 0..) |now, before, axis| {
        if (now != before) mask |= @as(u8, 1) << @intCast(axis);
    }
    writer.flag(mask != 0);
    if (mask == 0) return;
    writer.bits(mask, 8);
    for (frame.axes, 0..) |value, axis| {
        if (mask & (@as(u8, 1) << @intCast(axis)) != 0) writer.bits(@as(u16, @bitCast(value)), 16);
    }
}

/// **Read a message** a peer sent, against `out.shape` (this side's map:
/// `Message.widen`). The first thing wrong refuses all of it (`out` is then
/// half-written and means nothing).
pub fn decode(bytes: []const u8, out: *Message) Error!void {
    decodeInner(bytes, out) catch return error.Malformed;
}

fn decodeInner(bytes: []const u8, out: *Message) (Error || quantize.ReadError)!void {
    const pages = out.shape.pages();
    std.debug.assert(out.frames.pages == pages);
    var reader = BitReader.init(bytes);
    out.base = try reader.varint();
    const ack_count = try reader.bits(4);
    if (ack_count > max_slots) return error.Malformed;
    out.ack_count = @intCast(ack_count);
    for (out.held[0..out.ack_count]) |*held| {
        held.* = std.math.add(u64, out.base, try reader.varint()) catch return error.Malformed;
    }
    const block_count = try reader.bits(4);
    if (block_count > max_slots) return error.Malformed;
    out.block_count = @intCast(block_count);
    var seen: [max_slots + 1]bool = @splat(false);
    for (out.blocks[0..out.block_count], 0..) |*block, block_index| {
        block.slot = @as(u8, @intCast(try reader.bits(3))) + 1;
        if (seen[block.slot]) return error.Malformed;
        seen[block.slot] = true;
        const offset = try reader.signed();
        const first: i128 = @as(i128, out.base) + offset;
        block.count = @as(u8, @intCast(try reader.bits(6))) + 1;
        // The block's last tick must fit below maxInt(u64) (FrameStore stores tick + 1).
        if (first < 0 or first + block.count - 1 >= std.math.maxInt(u64)) return error.Malformed;
        block.first = @intCast(first);
        var covered: usize = 0;
        while (covered < block.count) {
            const length = try reader.varint();
            if (length == 0 or length > block.count - covered) return error.Malformed;
            const frame = out.frameMut(block_index, covered);
            if (covered == 0) @memset(frame, .{}) else @memcpy(frame, out.frame(block_index, covered - 1));
            for (frame) |*page| page.* = try readDelta(&reader, page.*);
            if (!out.shape.holds(frame)) return error.Malformed;
            for (1..@intCast(length)) |again| @memcpy(out.frameMut(block_index, covered + again), frame);
            covered += @intCast(length);
        }
    }
    // Only the zero bits that pad to a byte may follow.
    const left = reader.remaining();
    if (left >= 8) return error.Malformed;
    if (try reader.bits(@intCast(left)) != 0) return error.Malformed;
}

fn readDelta(reader: *BitReader, previous: InputFrame) (Error || quantize.ReadError)!InputFrame {
    var frame = previous;
    if (try reader.flag()) {
        const xor = try reader.varint();
        if (xor == 0) return error.Malformed;
        frame.buttons ^= xor;
    }
    if (try reader.flag()) {
        const mask: u8 = @intCast(try reader.bits(8));
        if (mask == 0) return error.Malformed;
        for (&frame.axes, 0..) |*value, axis| {
            if (mask & (@as(u8, 1) << @intCast(axis)) != 0) value.* = @bitCast(@as(u16, @intCast(try reader.bits(16))));
        }
    }
    return frame;
}

test {
    _ = @import("input_wire_tests.zig");
}
