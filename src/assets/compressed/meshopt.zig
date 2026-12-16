//! Reading buffers packed with meshoptimizer (`EXT_meshopt_compression`, and
//! `KHR_meshopt_compression` with its newer vertex codec and colour filter):
//! vertex data, triangle lists, index sequences, and the filters applied after.
//!
//! Ported from meshoptimizer 1.2's portable code path (MIT; PORTING.md).
//! `meshopt_tests.zig` compares against what the reference decoded.
const std = @import("std");

pub const Error = error{
    /// Not the codec the file says, or a version of it that came later.
    Unsupported,
    /// The bytes end before the data does.
    Truncated,
    /// Bytes left over, a size the codec has no form for, or a code it never
    /// writes.
    BadData,
};

/// Most bytes a vertex may have.
pub const max_vertex_size = 256;

const group_size = 16;
/// The encoder leaves this many readable bytes after the last group, so the
/// reference may read ahead; a file without them is not one of its own.
const read_ahead = 24;
const block_bytes = 8192;
const block_vertices = 256;

/// Fill `out` with `out.len / vertex_size` vertices.
pub fn decodeVertices(out: []u8, vertex_size: usize, bytes: []const u8) Error!void {
    if (vertex_size == 0 or vertex_size > max_vertex_size or vertex_size % 4 != 0) return error.BadData;
    if (out.len % vertex_size != 0) return error.BadData;
    if (bytes.len == 0) return error.Truncated;
    if (bytes[0] & 0xF0 != 0xA0 or bytes[0] & 0x0F > 1) return error.Unsupported;
    const later = bytes[0] & 0x0F == 1;
    // The end of the stream holds the first vertex's "one before", and in the
    // later version how each four bytes are to be read.
    const tail_size = vertex_size + if (later) vertex_size / 4 else 0;
    const tail_room = @max(tail_size, @as(usize, if (later) 24 else 32));
    if (bytes.len - 1 < tail_room) return error.Truncated;
    const tail = bytes[bytes.len - tail_size ..];
    var last: [max_vertex_size]u8 = undefined;
    @memcpy(last[0..vertex_size], tail[0..vertex_size]);
    var blocks = Blocks{
        .bytes = bytes,
        .at = 1,
        .vertex_size = vertex_size,
        .last = &last,
        .channels = if (later) tail[vertex_size..] else null,
    };
    const most = @min(block_bytes / vertex_size / group_size * group_size, block_vertices);
    var start: usize = 0;
    while (start < out.len) {
        const length = @min(most * vertex_size, out.len - start);
        try blocks.next(out[start..][0..length]);
        start += length;
    }
    if (bytes.len - blocks.at != tail_room) return error.BadData;
}

const Blocks = struct {
    bytes: []const u8,
    at: usize,
    vertex_size: usize,
    last: *[max_vertex_size]u8,
    channels: ?[]const u8,

    fn take(self: *Blocks, length: usize) Error![]const u8 {
        if (length > self.bytes.len - self.at) return error.Truncated;
        defer self.at += length;
        return self.bytes[self.at..][0..length];
    }

    fn next(self: *Blocks, out: []u8) Error!void {
        const count = out.len / self.vertex_size;
        const rounded = std.mem.alignForward(usize, count, group_size);
        const control: ?[]const u8 = if (self.channels != null) try self.take(self.vertex_size / 4) else null;
        // Four planes of one byte per vertex, with room for the last group.
        var planes: [4][block_vertices]u8 = undefined;
        for (0..self.vertex_size / 4) |word| {
            for (&planes, 0..) |*plane, index| {
                const form: u2 = if (control) |list| @truncate(list[word] >> @intCast(index * 2)) else 0;
                switch (form) {
                    3 => @memcpy(plane[0..count], try self.take(count)),
                    2 => @memset(plane[0..count], 0),
                    else => try self.groups(plane[0..rounded], if (control == null)
                        &.{ 0, 2, 4, 8 }
                    else if (form == 0)
                        &.{ 0, 1, 2, 4 }
                    else
                        &.{ 1, 2, 4, 8 }),
                }
            }
            const channel = if (self.channels) |list| list[word] else 0;
            const last = self.last[word * 4 ..][0..4];
            switch (@as(u2, @truncate(channel))) {
                0 => for (0..4) |index| {
                    var before = last[index];
                    for (0..count) |vertex| {
                        before +%= unfold(u8, planes[index][vertex]);
                        out[vertex * self.vertex_size + word * 4 + index] = before;
                    }
                },
                1 => for ([_]usize{ 0, 2 }) |index| {
                    var before = std.mem.readInt(u16, last[index..][0..2], .little);
                    for (0..count) |vertex| {
                        before +%= unfold(u16, @as(u16, planes[index + 1][vertex]) << 8 | planes[index][vertex]);
                        std.mem.writeInt(u16, out[vertex * self.vertex_size + word * 4 + index ..][0..2], before, .little);
                    }
                },
                2 => {
                    var before = std.mem.readInt(u32, last, .little);
                    for (0..count) |vertex| {
                        const bits = [4]u8{ planes[0][vertex], planes[1][vertex], planes[2][vertex], planes[3][vertex] };
                        before ^= std.math.rotr(u32, std.mem.readInt(u32, &bits, .little), channel >> 4);
                        std.mem.writeInt(u32, out[vertex * self.vertex_size + word * 4 ..][0..4], before, .little);
                    }
                },
                3 => return error.BadData,
            }
        }
        @memcpy(self.last[0..self.vertex_size], out[out.len - self.vertex_size ..]);
    }

    /// Groups of sixteen bytes, each written in one of four widths; a value of
    /// all ones means the whole byte follows the group.
    fn groups(self: *Blocks, out: []u8, widths: *const [4]u4) Error!void {
        const header = try self.take((out.len / group_size + 3) / 4);
        for (0..out.len / group_size) |index| {
            if (self.bytes.len - self.at < read_ahead) return error.Truncated;
            const width = widths[header[index / 4] >> @intCast(index % 4 * 2) & 3];
            const group = out[index * group_size ..][0..group_size];
            switch (width) {
                0 => @memset(group, 0),
                8 => @memcpy(group, try self.take(group_size)),
                else => {
                    const bits = try self.take(width * @as(usize, 2));
                    const escape = (@as(u8, 1) << @intCast(width)) - 1;
                    for (group, 0..) |*value, each| {
                        const within = each * width % 8;
                        // One bit a value goes from the low end, the rest from
                        // the high one.
                        const shift = if (width == 1) within else 8 - width - within;
                        value.* = bits[each * width / 8] >> @intCast(shift) & escape;
                        if (value.* == escape) value.* = (try self.take(1))[0];
                    }
                },
            }
        }
    }
};

/// The sign out of the low bit.
fn unfold(comptime Int: type, value: Int) Int {
    return (0 -% (value & 1)) ^ (value >> 1);
}

/// A 32-bit number in groups of seven bits. The fifth group's spare bits fall
/// off, as they do in the reference.
fn varint(bytes: []const u8, at: *usize) Error!u32 {
    var value: u32 = 0;
    for (0..5) |index| {
        if (at.* >= bytes.len) return error.Truncated;
        const next = bytes[at.*];
        at.* += 1;
        value |= @truncate(@as(u64, next & 0x7F) << @intCast(index * 7));
        if (next < 128) break;
    }
    return value;
}

fn indexAfter(bytes: []const u8, at: *usize, last: u32) Error!u32 {
    return last +% unfold(u32, try varint(bytes, at));
}

fn Ring(comptime Item: type) type {
    return struct {
        items: [16]Item,
        at: u4 = 0,

        fn back(self: *const @This(), count: u4) Item {
            return self.items[self.at -% count];
        }

        /// Write without counting it, when `keep` is false: the next one lands
        /// on top, which is what the encoder does too.
        fn push(self: *@This(), item: Item, keep: bool) void {
            self.items[self.at] = item;
            self.at +%= @intFromBool(keep);
        }
    };
}

/// Fill `out` with a triangle list: three indices a triangle, most of them
/// named by the edge or corner they were last seen at.
pub fn decodeTriangles(out: []u32, bytes: []const u8) Error!void {
    if (out.len % 3 != 0) return error.BadData;
    if (bytes.len < 1 + 16) return error.Truncated;
    if (bytes[0] & 0xF0 != 0xE0 or bytes[0] & 0x0F > 1) return error.Unsupported;
    if (bytes.len - 1 - 16 < out.len / 3) return error.Truncated;
    const free_from: u4 = if (bytes[0] & 0x0F == 1) 13 else 15;
    const codes = bytes[1..][0 .. out.len / 3];
    const end = bytes.len - 16;
    const table = bytes[end..][0..16];
    var at = 1 + codes.len;
    var edges: Ring([2]u32) = .{ .items = @splat(@splat(std.math.maxInt(u32))) };
    var vertices: Ring(u32) = .{ .items = @splat(std.math.maxInt(u32)) };
    var next: u32 = 0;
    var last: u32 = 0;
    for (codes, 0..) |code, triangle| {
        if (at > end) return error.Truncated;
        const low: u4 = @truncate(code);
        const high: u4 = @intCast(code >> 4);
        if (high < 15) {
            const first, const second = edges.back(high +% 1);
            var third: u32 = undefined;
            if (low < free_from) {
                third = if (low == 0) next else vertices.back(low +% 1);
                next +%= @intFromBool(low == 0);
                vertices.push(third, low == 0);
            } else {
                third = switch (low) {
                    13 => last -% 1,
                    14 => last +% 1,
                    else => try indexAfter(bytes, &at, last),
                };
                last = third;
                vertices.push(third, true);
            }
            edges.push(.{ third, second }, true);
            edges.push(.{ first, third }, true);
            out[triangle * 3 ..][0..3].* = .{ first, second, third };
            continue;
        }
        // No shared edge. The two other corners are in the table, or in a byte
        // of their own with the first corner maybe given in full.
        const listed = low < 14;
        const pair = if (listed) table[low] else blk: {
            if (at >= bytes.len) return error.Truncated;
            defer at += 1;
            break :blk bytes[at];
        };
        if (!listed and pair == 0) next = 0;
        var corners: [3]u32 = undefined;
        const given = [3]u4{ if (low == 15) 15 else 0, @intCast(pair >> 4), @truncate(pair) };
        for (&corners, given) |*corner, from| {
            corner.* = if (from == 0) next else vertices.back(from);
            next +%= @intFromBool(from == 0);
        }
        if (!listed) for (&corners, given) |*corner, from| {
            if (from != 15) continue;
            corner.* = try indexAfter(bytes, &at, last);
            last = corner.*;
        };
        vertices.push(corners[0], true);
        vertices.push(corners[1], given[1] == 0 or (!listed and given[1] == 15));
        vertices.push(corners[2], given[2] == 0 or (!listed and given[2] == 15));
        edges.push(.{ corners[1], corners[0] }, true);
        edges.push(.{ corners[2], corners[1] }, true);
        edges.push(.{ corners[0], corners[2] }, true);
        out[triangle * 3 ..][0..3].* = corners;
    }
    if (at != end) return error.BadData;
}

/// Fill `out` with indices that are not a triangle list, each a step from one
/// of two running values.
pub fn decodeSequence(out: []u32, bytes: []const u8) Error!void {
    if (bytes.len < 1 + 4) return error.Truncated;
    if (bytes[0] & 0xF0 != 0xD0 or bytes[0] & 0x0F > 1) return error.Unsupported;
    if (bytes.len - 1 - 4 < out.len) return error.Truncated;
    const end = bytes.len - 4;
    var at: usize = 1;
    var last: [2]u32 = @splat(0);
    for (out) |*index| {
        if (at >= end) return error.Truncated;
        const value = try varint(bytes, &at);
        const which = value & 1;
        last[which] +%= unfold(u32, value >> 1);
        index.* = last[which];
    }
    if (at != end) return error.BadData;
}

/// What a file asks for after the bytes are unpacked.
pub const Filter = enum { octahedral, quaternion, exponential, color };

/// Undo `filter` in place over vertices of `vertex_size` bytes.
pub fn unfilter(filter: Filter, data: []u8, vertex_size: usize) Error!void {
    const right_size = switch (filter) {
        .octahedral, .color => vertex_size == 4 or vertex_size == 8,
        .quaternion => vertex_size == 8,
        .exponential => vertex_size > 0 and vertex_size % 4 == 0,
    };
    if (!right_size or data.len % vertex_size != 0) return error.BadData;
    switch (filter) {
        .octahedral => if (vertex_size == 4) eachFour(i8, data, octahedral) else eachFour(i16, data, octahedral),
        .quaternion => eachFour(i16, data, quaternion),
        .color => if (vertex_size == 4) eachFour(u8, data, color) else eachFour(u16, data, color),
        .exponential => {
            var at: usize = 0;
            while (at < data.len) : (at += 4) {
                const word = std.mem.readInt(i32, data[at..][0..4], .little);
                const mantissa: i24 = @truncate(word);
                const power: i32 = word >> 24;
                const scale: f32 = @bitCast(@as(u32, @truncate(@as(u64, @as(u32, @bitCast(power +% 127))) << 23)));
                std.mem.writeInt(u32, data[at..][0..4], @bitCast(scale * @as(f32, @floatFromInt(mantissa))), .little);
            }
        },
    }
}

fn eachFour(comptime Int: type, data: []u8, comptime change: fn (comptime type, [4]Int) [4]Int) void {
    const size = @sizeOf(Int);
    var at: usize = 0;
    while (at < data.len) : (at += size * 4) {
        var values: [4]Int = undefined;
        for (&values, 0..) |*value, index| value.* = std.mem.readInt(Int, data[at + index * size ..][0..size], .little);
        values = change(Int, values);
        for (values, 0..) |value, index| std.mem.writeInt(Int, data[at + index * size ..][0..size], value, .little);
    }
}

/// The nearest whole number, halves away from zero.
fn nearest(comptime Int: type, value: f32) Int {
    return whole(Int, value + if (value >= 0) @as(f32, 0.5) else -0.5);
}

/// A direction from two numbers on an octahedron; the third says how many one
/// is, and the fourth is left alone.
fn octahedral(comptime Int: type, stored: [4]Int) [4]Int {
    var x: f32 = @floatFromInt(stored[0]);
    var y: f32 = @floatFromInt(stored[1]);
    const z = @as(f32, @floatFromInt(stored[2])) - @abs(x) - @abs(y);
    const fold = if (z >= 0) 0 else z;
    x += if (x >= 0) fold else -fold;
    y += if (y >= 0) fold else -fold;
    const scale = @as(f32, std.math.maxInt(Int)) / @sqrt(x * x + y * y + z * z);
    return .{ nearest(Int, x * scale), nearest(Int, y * scale), nearest(Int, z * scale), stored[3] };
}

/// A turn from its three smaller parts; the fourth number holds their scale
/// and which part is missing.
fn quaternion(comptime Int: type, stored: [4]Int) [4]Int {
    const one: f32 = @floatFromInt(@as(i32, stored[3]) | 3);
    const x: f32 = @floatFromInt(stored[0]);
    const y: f32 = @floatFromInt(stored[1]);
    const z: f32 = @floatFromInt(stored[2]);
    const squared = one * one * 2 - x * x - y * y - z * z;
    const w = @sqrt(if (squared >= 0) squared else 0);
    const scale = @as(f32, 32767) / @sqrt(@as(f32, 2)) / one;
    const missing: u2 = @truncate(@as(u16, @bitCast(stored[3])));
    var out: [4]Int = undefined;
    out[missing +% 1] = nearest(Int, x * scale);
    out[missing +% 2] = nearest(Int, y * scale);
    out[missing +% 3] = nearest(Int, z * scale);
    out[missing] = nearest(Int, w * scale);
    return out;
}

/// A colour from brightness and two differences; the highest bit set in the
/// fourth number says how many bits all four have.
fn color(comptime Int: type, stored: [4]Int) [4]Int {
    const Signed = @Int(.signed, @bitSizeOf(Int));
    const alpha: i32 = stored[3];
    const full: i32 = if (alpha == 0) 0 else (@as(i32, 1) << @intCast(32 - @clz(@as(u32, stored[3])))) - 1;
    const light: i32 = stored[0];
    const orange: i32 = @as(Signed, @bitCast(stored[1]));
    const green: i32 = @as(Signed, @bitCast(stored[2]));
    const parts = [4]i32{
        light + orange - green,
        light + green,
        light - orange - green,
        (alpha << 1 & full) | (alpha & 1),
    };
    const scale = @as(f32, std.math.maxInt(Int)) / @as(f32, @floatFromInt(full));
    var out: [4]Int = undefined;
    for (&out, parts) |*value, part| value.* = whole(Int, @as(f32, @floatFromInt(part)) * scale + 0.5);
    return out;
}

/// What is left of the point, cut to the bits that fit. A direction of no length
/// comes here as NaN and answers zero.
fn whole(comptime Int: type, value: f32) Int {
    if (std.math.isNan(value)) return 0;
    const cut: i32 = @intFromFloat(std.math.clamp(@trunc(value), -2147483648, 2147483520));
    const low: @Int(.unsigned, @bitSizeOf(Int)) = @truncate(@as(u32, @bitCast(cut)));
    return @bitCast(low);
}

test {
    _ = @import("meshopt_tests.zig");
}
