//! **Quantisation and bit packing for state sync** (docs/NETWORKING.md →
//! "State sync"): the few ways a field's value becomes a small integer, and
//! the bit stream those integers travel in.
//!
//! | what | how | error |
//! | --- | --- | --- |
//! | a position, a scale, a velocity (`vec2`/`vec3` lanes) | fixed point: `round(value / quantum)` as an `i32`, the quantum 1 mm (1 cm/s for a velocity) unless the `Replicated` says otherwise | half a quantum |
//! | a rotation (a quaternion `vec4`) | **smallest three**: the largest of the four components is left out (2 bits say which) and rebuilt from the others, which lie in ±1/√2 and take 10 bits each — 32 bits | ±0.0007 a component, under 0.2° |
//! | a float with finite `min` and `max` | `bits` spread over the range (16 up to a range of 1,000, 24 up to 1,000,000) | half a step |
//! | any other float | its own 32 (or 64) bits | none |
//! | an integer, an enum, an entity | a varint (zigzag for a signed difference) | none |
//!
//! Every mapping is IEEE-754 basic operations and a square root, which is the
//! same bits on every target, and every integer maps back to the one
//! float every machine computes — so a client's copy of a quantised state is
//! the host's bit for bit. A NaN or an infinity quantises to 0.
const std = @import("std");

/// A stream of bits, least significant first, into a fixed buffer. Writing
/// past the end sets `overflow` and writes nothing more, so a caller packs
/// greedily and checks once.
pub const BitWriter = struct {
    buffer: []u8,
    /// Bits written so far.
    bit: usize = 0,
    overflow: bool = false,

    pub fn init(buffer: []u8) BitWriter {
        @memset(buffer, 0);
        return .{ .buffer = buffer };
    }

    /// Bytes the bits written so far occupy.
    pub fn byteLen(self: *const BitWriter) usize {
        return (self.bit + 7) / 8;
    }

    /// The low `count` bits of `value` (at most 64).
    pub fn bits(self: *BitWriter, value: u64, count: u7) void {
        if (count == 0 or self.overflow) return;
        if (self.bit + count > self.buffer.len * 8) {
            self.overflow = true;
            return;
        }
        var left: u7 = count;
        var rest: u64 = if (count == 64) value else value & ((@as(u64, 1) << @intCast(count)) - 1);
        while (left > 0) {
            const byte_index = self.bit / 8;
            const offset: u3 = @intCast(self.bit % 8);
            const room: u7 = 8 - @as(u7, offset);
            const take: u7 = @min(room, left);
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(take)) - 1);
            self.buffer[byte_index] |= @as(u8, @intCast(rest & mask)) << offset;
            rest = if (take == 64) 0 else rest >> @intCast(take);
            left -= take;
            self.bit += take;
        }
    }

    pub fn flag(self: *BitWriter, value: bool) void {
        self.bits(@intFromBool(value), 1);
    }

    /// An unsigned number in groups of seven bits, each followed by a bit
    /// that says whether another group comes.
    pub fn varint(self: *BitWriter, value: u64) void {
        var rest = value;
        while (true) {
            self.bits(rest & 0x7f, 7);
            rest >>= 7;
            self.flag(rest != 0);
            if (rest == 0) return;
        }
    }

    /// A signed number as a zigzag varint (small magnitudes stay small).
    pub fn signed(self: *BitWriter, value: i64) void {
        self.varint(zigzag(value));
    }

    /// Bytes, eight bits each.
    pub fn bytes(self: *BitWriter, data: []const u8) void {
        for (data) |byte| self.bits(byte, 8);
    }
};

pub const ReadError = error{Truncated};

/// Reads what a `BitWriter` wrote. Every read checks what is left first, so
/// a short or hostile stream is `Truncated`, never an out-of-bounds read.
pub const BitReader = struct {
    data: []const u8,
    bit: usize = 0,
    /// Bits the stream holds (at most `data.len * 8`).
    limit: usize,

    pub fn init(data: []const u8) BitReader {
        return .{ .data = data, .limit = data.len * 8 };
    }

    /// A reader over `count` bits of `data` starting at bit `start`.
    pub fn slice(data: []const u8, start: usize, count: usize) ReadError!BitReader {
        if (start > data.len * 8 or count > data.len * 8 - start) return error.Truncated;
        return .{ .data = data, .bit = start, .limit = start + count };
    }

    pub fn remaining(self: *const BitReader) usize {
        return self.limit - self.bit;
    }

    pub fn bits(self: *BitReader, count: u7) ReadError!u64 {
        if (count == 0) return 0;
        if (count > self.remaining()) return error.Truncated;
        var value: u64 = 0;
        var done: u7 = 0;
        while (done < count) {
            const byte_index = self.bit / 8;
            const offset: u3 = @intCast(self.bit % 8);
            const room: u7 = 8 - @as(u7, offset);
            const take: u7 = @min(room, count - done);
            const mask: u16 = (@as(u16, 1) << @intCast(take)) - 1;
            const piece: u64 = (@as(u16, self.data[byte_index]) >> offset) & mask;
            value |= piece << @intCast(done);
            done += take;
            self.bit += take;
        }
        return value;
    }

    pub fn flag(self: *BitReader) ReadError!bool {
        return try self.bits(1) != 0;
    }

    /// At most ten groups (64 bits); a longer run is `Truncated`.
    pub fn varint(self: *BitReader) ReadError!u64 {
        var value: u64 = 0;
        var shift: u7 = 0;
        while (shift < 70) : (shift += 7) {
            const group = try self.bits(7);
            if (shift == 63 and group > 1) return error.Truncated;
            value |= group << @intCast(shift);
            if (!try self.flag()) return value;
        }
        return error.Truncated;
    }

    pub fn signed(self: *BitReader) ReadError!i64 {
        return unzigzag(try self.varint());
    }

    pub fn bytes(self: *BitReader, out: []u8) ReadError!void {
        if (out.len > self.remaining() / 8) return error.Truncated;
        for (out) |*byte| byte.* = @intCast(try self.bits(8));
    }

    /// Skip `count` bits.
    pub fn skip(self: *BitReader, count: usize) ReadError!void {
        if (count > self.remaining()) return error.Truncated;
        self.bit += count;
    }
};

/// Signed to unsigned so that -1 is 1, 1 is 2, -2 is 3: small either way.
pub fn zigzag(value: i64) u64 {
    const raw: u64 = @bitCast(value);
    const sign: u64 = @bitCast(value >> 63);
    return (raw << 1) ^ sign;
}

pub fn unzigzag(value: u64) i64 {
    const half: i64 = @bitCast(value >> 1);
    return half ^ -@as(i64, @intCast(value & 1));
}

/// **A length in whole quanta**: `round(value / quantum)`, held to the `i32`
/// range; a NaN or infinity is 0.
pub fn toFixed(value: f32, quantum: f32) i32 {
    if (!std.math.isFinite(value) or !(quantum > 0)) return 0;
    const steps = @round(value / quantum);
    if (!std.math.isFinite(steps)) return 0;
    const limit: f32 = 2147483520.0; // the largest f32 below 2^31
    return @intFromFloat(std.math.clamp(steps, -limit, limit));
}

pub fn fromFixed(steps: i32, quantum: f32) f32 {
    return @as(f32, @floatFromInt(steps)) * quantum;
}

/// Bits a float between `min` and `max` travels in, or 0 when its range is
/// too wide (or no range, or not finite) and it goes as its own 32 bits
/// instead.
pub fn boundedBits(min: f64, max: f64) u7 {
    if (!std.math.isFinite(min) or !std.math.isFinite(max) or !(max - min > 1.0e-6)) return 0;
    const range = max - min;
    if (range <= 1_000) return 16;
    if (range <= 1_000_000) return 24;
    return 0;
}

/// **The step a bounded number is sent in**: a power of two, the finest one
/// the range has room for in `bits`. Every whole number comes out as it went
/// in, so a purse of 50 pays a price of 50 on a client too.
pub fn boundedStep(min: f64, max: f64, bits: u7) f64 {
    // One less than the bits hold: the first step begins at or under `min`.
    const room: f64 = @floatFromInt((@as(u64, 1) << @intCast(bits)) - 2);
    const parts = std.math.frexp((max - min) / room);
    const exponent = if (parts.significand > 0.5) parts.exponent else parts.exponent - 1;
    return std.math.ldexp(@as(f64, 1), exponent);
}

/// `value` held to `[min, max]`, in steps from the last whole one at or under
/// `min`.
pub fn toBounded(value: f64, min: f64, max: f64, bits: u7) u64 {
    if (!std.math.isFinite(value)) return 0;
    const step = boundedStep(min, max, bits);
    const top: f64 = @floatFromInt((@as(u64, 1) << @intCast(bits)) - 1);
    return @intFromFloat(std.math.clamp(@round(std.math.clamp(value, min, max) / step) - @floor(min / step), 0, top));
}

pub fn fromBounded(steps: u64, min: f64, max: f64, bits: u7) f64 {
    const step = boundedStep(min, max, bits);
    const held: f64 = @floatFromInt(@min(steps, (@as(u64, 1) << @intCast(bits)) - 1));
    return std.math.clamp((@floor(min / step) + held) * step, min, max);
}

/// Steps either side of zero one smallest-three component takes: 511, so 0
/// is exactly a step (a quaternion with a zero component keeps it exactly).
const quaternion_steps: f32 = 511;
const quaternion_bits: u5 = 10;
const inverse_sqrt2: f32 = 0.70710678118654752440;

/// **Smallest three**: a unit quaternion (x, y, z, w) in 32 bits — two for
/// which component was largest (and so left out), ten for each of the other
/// three, which lie within ±1/√2. `q` and `-q` are the same rotation, so the
/// sign is chosen to make the left-out component positive. A zero or
/// non-finite quaternion packs as the identity.
pub fn packQuaternion(quaternion: [4]f32) u32 {
    var lanes = quaternion;
    var length_squared: f32 = 0;
    for (lanes) |lane| length_squared += lane * lane;
    if (!std.math.isFinite(length_squared) or !(length_squared > 1.0e-12)) return packQuaternion(.{ 0, 0, 0, 1 });
    const inverse_length = 1 / @sqrt(length_squared);
    for (&lanes) |*lane| lane.* *= inverse_length;
    var largest: usize = 0;
    for (lanes, 0..) |lane, index| {
        if (@abs(lane) > @abs(lanes[largest])) largest = index;
    }
    if (lanes[largest] < 0) {
        for (&lanes) |*lane| lane.* = -lane.*;
    }
    var packed_value: u32 = @intCast(largest);
    var shift: u5 = 2;
    for (lanes, 0..) |lane, index| {
        if (index == largest) continue;
        const unit = std.math.clamp(lane / inverse_sqrt2, -1.0, 1.0);
        const steps: i32 = @intFromFloat(@round(unit * quaternion_steps));
        const stored: u32 = @intCast(steps + @as(i32, @intFromFloat(quaternion_steps)));
        packed_value |= stored << shift;
        shift +%= quaternion_bits;
    }
    return packed_value;
}

/// The quaternion `packQuaternion` stood for; the left-out component is
/// rebuilt from the other three.
pub fn unpackQuaternion(packed_value: u32) [4]f32 {
    const largest: usize = packed_value & 3;
    var lanes: [4]f32 = .{ 0, 0, 0, 0 };
    var shift: u5 = 2;
    var sum: f32 = 0;
    for (&lanes, 0..) |*lane, index| {
        if (index == largest) continue;
        const stored: i32 = @intCast((packed_value >> shift) & ((@as(u32, 1) << quaternion_bits) - 1));
        const steps: f32 = @floatFromInt(@min(stored, 1022) - @as(i32, @intFromFloat(quaternion_steps)));
        lane.* = steps / quaternion_steps * inverse_sqrt2;
        sum += lane.* * lane.*;
        shift +%= quaternion_bits;
    }
    lanes[largest] = @sqrt(@max(1 - sum, 0));
    return lanes;
}

/// A colour lane (0 … 1) in 8 bits.
pub fn toByte(value: f32) u64 {
    if (!std.math.isFinite(value)) return 0;
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

pub fn fromByte(value: u64) f32 {
    return @as(f32, @floatFromInt(@min(value, 255))) / 255;
}

test {
    _ = @import("quantize_tests.zig");
}
