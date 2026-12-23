//! **Cues on the wire** (docs/NETWORKING.md → "Cues"): which one, where, its
//! seed — a few bytes for what would be a dozen entities as state.
//!
//! The host writes the cues of the last ticks beside each snapshot, unreliably,
//! each one with three of them (`repeats`; `host_cues.zig` says which): one lost
//! packet loses none, and nothing waits for an acknowledgement. A client plays
//! each once, by its number (`client_cues.zig`), when what it draws has reached
//! the cue's tick.
//!
//! A name travels once, reliably; from then on it is its place in the list.
const std = @import("std");
const quantize = @import("quantize.zig");
const cue_file = @import("../cues/cue_file.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const Entity = sparse_set.Entity;
const BitReader = quantize.BitReader;
const BitWriter = quantize.BitWriter;

/// Snapshots a cue rides with.
pub const repeats: u8 = 3;
/// A cue older than this, in ticks, is over: nobody is shown it any more.
pub const max_age: u64 = 30;
/// The most cues one message carries.
pub const max_count: usize = 63;
/// The most names a match may use.
pub const max_names: usize = 1024;
/// Places are sent in 1/64 m.
const place_quantum: f32 = 1.0 / 64.0;
/// Bits of each half of a direction: right to a degree, and exact for a floor,
/// a wall and a ceiling.
const direction_bits: u7 = 8;

/// One cue as it travels.
pub const Sent = struct {
    /// The host's count of them.
    number: u32 = 0,
    tick: u64 = 0,
    /// Its name's place in the list.
    name: u16 = 0,
    /// The host's id of whom it is about; null for a place alone.
    entity: ?Entity = null,
    /// Metres: from the entity when there is one, else in the world. Null: the
    /// entity's own place.
    at: ?[3]f32 = null,
    normal: ?[3]f32 = null,
    scale: f32 = 1,
    /// Null: every machine works it out (`cue_ops.seedOf`).
    seed: ?u32 = null,
    nth: u8 = 0,
    /// The action it is part of, told only to the player who started it.
    part: ?cue_ops.Part = null,
};

/// What a message begins with, before its cues.
pub const header_bits: usize = 16 + 16 + 6;

/// Bits `cue` takes after one numbered `before` in a message of `tick`.
pub fn sizeOf(cue: *const Sent, before: u32, tick: u64) usize {
    var scratch: [64]u8 = undefined;
    var writer = BitWriter.init(&scratch);
    writeOne(&writer, cue, before, tick);
    return writer.bit;
}

/// `list`, ascending by number, as one message; null when it does not fit.
pub fn encode(buffer: []u8, list: []const Sent, tick: u64) ?[]const u8 {
    if (list.len == 0 or list.len > max_count) return null;
    var writer = BitWriter.init(buffer);
    writer.bits(tick & 0xFFFF, 16);
    writer.bits(list[0].number & 0xFFFF, 16);
    writer.bits(list.len, 6);
    var before = list[0].number -% 1;
    for (list) |*cue| {
        writeOne(&writer, cue, before, tick);
        before = cue.number;
    }
    if (writer.overflow) return null;
    return buffer[0..writer.byteLen()];
}

fn writeOne(writer: *BitWriter, cue: *const Sent, before: u32, tick: u64) void {
    const step = cue.number -% before;
    writer.flag(step == 1);
    if (step != 1) writer.varint(step);
    writer.bits(@min(tick -| cue.tick, 31), 5);
    writer.flag(cue.name >= 16);
    if (cue.name < 16) writer.bits(cue.name, 4) else writer.varint(cue.name);
    writer.flag(cue.entity != null);
    if (cue.entity) |entity| writer.varint(entity);
    writer.flag(cue.at != null);
    if (cue.at) |at| writePlace(writer, at);
    writer.flag(cue.normal != null);
    if (cue.normal) |normal| writeDirection(writer, normal);
    // Most have none of these.
    const more = cue.scale != 1 or cue.seed != null or cue.nth > 0 or cue.part != null;
    writer.flag(more);
    if (!more) return;
    writer.flag(cue.scale != 1);
    if (cue.scale != 1) writer.bits(scaleToByte(cue.scale), 8);
    writer.flag(cue.seed != null);
    if (cue.seed) |seed| {
        // What is rolled for a cue is 1 … 16,384 (`cue_ops.zig`); a seed that a
        // script names may be anything.
        const short = seed >= 1 and seed <= 1 << 14;
        writer.flag(short);
        if (short) writer.bits(seed - 1, 14) else writer.bits(seed, 32);
    }
    writer.flag(cue.nth > 0);
    if (cue.nth > 0) writer.bits(@min(cue.nth, 15), 4);
    writer.flag(cue.part != null);
    if (cue.part) |part| {
        writer.varint(part.number);
        writer.bits(@min(part.made, 15), 4);
        writer.bits(@min(part.nth, 15), 4);
    }
}

/// Read a message into `out`. The full tick and numbers are the ones nearest to
/// `tick_near` and `number_near`; `slot` is the reader's own, whose actions are
/// the only ones told. Null: not a message this build writes.
pub fn decode(bytes: []const u8, out: *[max_count]Sent, tick_near: u64, number_near: u32, slot: u8) ?[]const Sent {
    return read(bytes, out, tick_near, number_near, slot) catch null;
}

fn read(bytes: []const u8, out: *[max_count]Sent, tick_near: u64, number_near: u32, slot: u8) quantize.ReadError![]const Sent {
    var reader = BitReader.init(bytes);
    const tick = nearest(tick_near, try reader.bits(16));
    const first: u32 = @truncate(nearest(number_near, try reader.bits(16)));
    const count: usize = @intCast(try reader.bits(6));
    var before = first -% 1;
    for (out[0..count]) |*cue| {
        cue.* = .{};
        const step: u32 = if (try reader.flag()) 1 else @truncate(try reader.varint());
        cue.number = before +% step;
        before = cue.number;
        cue.tick = tick -| try reader.bits(5);
        const far = try reader.flag();
        const name = if (far) try reader.varint() else try reader.bits(4);
        if (name >= max_names) return error.Truncated;
        cue.name = @intCast(name);
        if (try reader.flag()) {
            const entity = try reader.varint();
            cue.entity = std.math.cast(Entity, entity) orelse return error.Truncated;
        }
        if (try reader.flag()) cue.at = try readPlace(&reader);
        if (try reader.flag()) cue.normal = try readDirection(&reader);
        if (!try reader.flag()) continue;
        if (try reader.flag()) cue.scale = byteToScale(@intCast(try reader.bits(8)));
        if (try reader.flag()) {
            const short = try reader.flag();
            cue.seed = if (short) @as(u32, @intCast(try reader.bits(14))) + 1 else @intCast(try reader.bits(32));
        }
        if (try reader.flag()) cue.nth = @intCast(try reader.bits(4));
        if (try reader.flag()) {
            const number: u32 = @truncate(try reader.varint());
            const made: u8 = @intCast(try reader.bits(4));
            cue.part = .{ .slot = slot, .number = number, .made = made, .nth = @intCast(try reader.bits(4)) };
        }
    }
    return out[0..count];
}

/// The number whose low 16 bits are `low`, the nearest to `near`.
fn nearest(near: u64, low: u64) u64 {
    const base = near & ~@as(u64, 0xFFFF);
    const same = base | (low & 0xFFFF);
    if (same + 0x8000 < near) return same + 0x1_0000;
    if (same > near + 0x8000 and same >= 0x1_0000) return same - 0x1_0000;
    return same;
}

/// Three lengths in as many bits as the longest needs.
fn writePlace(writer: *BitWriter, at: [3]f32) void {
    var steps: [3]u64 = undefined;
    var width: u7 = 0;
    for (&steps, at) |*step, lane| {
        step.* = quantize.zigzag(quantize.toFixed(lane, place_quantum));
        width = @max(width, @as(u7, @intCast(64 - @clz(step.*))));
    }
    writer.bits(width, 6);
    for (steps) |step| writer.bits(step, width);
}

fn readPlace(reader: *BitReader) quantize.ReadError![3]f32 {
    const width: u7 = @intCast(try reader.bits(6));
    if (width > 33) return error.Truncated;
    var at: [3]f32 = undefined;
    for (&at) |*lane| {
        const step = quantize.unzigzag(try reader.bits(width));
        lane.* = quantize.fromFixed(std.math.cast(i32, step) orelse return error.Truncated, place_quantum);
    }
    return at;
}

/// A direction folded onto a square (an octahedron laid flat).
fn writeDirection(writer: *BitWriter, direction: [3]f32) void {
    const sum = @abs(direction[0]) + @abs(direction[1]) + @abs(direction[2]);
    if (!(sum > 1e-6)) {
        writer.bits(0, direction_bits * 2);
        return;
    }
    var left = direction[0] / sum;
    var right = direction[2] / sum;
    if (direction[1] < 0) {
        const folded = (1 - @abs(right)) * signOf(left);
        right = (1 - @abs(left)) * signOf(right);
        left = folded;
    }
    writer.bits(toUnit(left), direction_bits);
    writer.bits(toUnit(right), direction_bits);
}

fn readDirection(reader: *BitReader) quantize.ReadError![3]f32 {
    var left = fromUnit(try reader.bits(direction_bits));
    var right = fromUnit(try reader.bits(direction_bits));
    const up = 1 - @abs(left) - @abs(right);
    if (up < 0) {
        const folded = (1 - @abs(right)) * signOf(left);
        right = (1 - @abs(left)) * signOf(right);
        left = folded;
    }
    const length = @sqrt(left * left + up * up + right * right);
    if (!(length > 1e-6)) return .{ 0, 1, 0 };
    return .{ left / length, up / length, right / length };
}

const unit_steps: f32 = (1 << (direction_bits - 1)) - 1;

fn toUnit(value: f32) u64 {
    return @intFromFloat(@round((std.math.clamp(value, -1, 1) + 1) * unit_steps));
}

fn fromUnit(value: u64) f32 {
    return @min(@as(f32, @floatFromInt(value)) / unit_steps - 1, 1);
}

fn signOf(value: f32) f32 {
    return if (value < 0) -1 else 1;
}

/// A size in steps of 2 %, from a sixteenth to sixteen.
fn scaleToByte(scale: f32) u64 {
    return @intFromFloat(std.math.clamp(@round(@log2(@max(scale, 1e-3)) * 32) + 128, 0, 255));
}

fn byteToScale(value: u8) f32 {
    return std.math.exp2((@as(f32, @floatFromInt(value)) - 128) / 32);
}

// ─── The names ──────────────────────────────────────────────────────────────

/// `names`, the first of them at place `first`, as one reliable message; how
/// many went in is `count`.
pub fn encodeNames(buffer: []u8, names: []const cue_ops.Name, first: usize, count: *usize) []const u8 {
    std.mem.writeInt(u16, buffer[0..2], @intCast(first), .little);
    var len: usize = 2;
    count.* = 0;
    for (names) |*name| {
        const text = name.slice();
        if (len + 1 + text.len > buffer.len) break;
        buffer[len] = @intCast(text.len);
        @memcpy(buffer[len + 1 ..][0..text.len], text);
        len += 1 + text.len;
        count.* += 1;
    }
    return buffer[0..len];
}

/// The names of a message, one after another.
pub const NameReader = struct {
    first: usize,
    rest: []const u8,

    pub fn init(bytes: []const u8) ?NameReader {
        if (bytes.len < 2) return null;
        return .{ .first = std.mem.readInt(u16, bytes[0..2], .little), .rest = bytes[2..] };
    }

    pub fn next(self: *NameReader) ?cue_ops.Name {
        if (self.rest.len == 0) return null;
        const len: usize = self.rest[0];
        if (len == 0 or len > cue_file.max_name_len or len > self.rest.len - 1) {
            self.rest = &.{};
            return null;
        }
        const name = cue_ops.Name.of(self.rest[1..][0..len]);
        self.rest = self.rest[1 + len ..];
        return name;
    }
};

test {
    _ = @import("cues_tests.zig");
}
