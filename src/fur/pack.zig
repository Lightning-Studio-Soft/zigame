//! FUR2, a coat's changed squares as a saved game keeps them: nothing is lost, and it is about half of what deflate alone
//! makes of them. Each value is told from the ones beside and above it, and only what is left is written. The values of
//! one channel lie together, and one whose square has nothing left takes a bit.
//! (docs/PROJECT_FORMAT.md -> "Saves")
const std = @import("std");
const edits = @import("edits.zig");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Patch = edits.Patch;
const Tile = edits.Tile;

pub const magic = "FUR2";
/// The magic, width and height, the coat's key and how many squares there are.
pub const header = 20;
/// The end: a sum over the head and the values. The standard library reads the one of a zlib stream and compares it with
/// nothing.
pub const footer = 4;
const side = edits.side;
const Row = @Vector(side * 4, u8);
const Texel = @Vector(4, u8);
/// The picture whose red and blue may be told from its green: a hair's grain is in all three.
const colour = 1;

pub const Head = struct {
    width: u32,
    height: u32,
    key: u64,
    count: u32,

    pub fn read(data: []const u8) ?Head {
        if (data.len < header or !std.mem.eql(u8, data[0..4], magic)) return null;
        return .{
            .width = std.mem.readInt(u16, data[4..6], .little),
            .height = std.mem.readInt(u16, data[6..8], .little),
            .key = std.mem.readInt(u64, data[8..16], .little),
            .count = std.mem.readInt(u32, data[16..20], .little),
        };
    }

    /// Whether `len` bytes can hold what is promised: a bit for every square there may be and a byte for every
    /// changed one, each of those bytes packed into one bit at best. `pack` looks for no repetitions, so its own always do.
    pub fn fits(self: Head, len: usize) bool {
        const slots = 3 * @as(usize, Patch.across(self.width)) * Patch.across(self.height);
        return (slots / 8 + self.count) / 8 + header + footer <= len;
    }
};

/// What stands beside and above a square's texels: a square that isn't there counts as nothing.
const Around = struct {
    left: ?*const Tile,
    above: ?*const Tile,
    corner: ?*const Tile,

    fn of(tiles: []const ?*Tile, at: usize, across: usize) Around {
        const col = at % across;
        const has_row = at >= across;
        return .{
            .left = if (col > 0) tiles[at - 1] else null,
            .above = if (has_row) tiles[at - across] else null,
            .corner = if (has_row and col > 0) tiles[at - across - 1] else null,
        };
    }
};

fn rowOf(tile: *const Tile, row: usize, green: bool) Row {
    const texels: Row = std.mem.sliceAsBytes(tile.pixels[row * side ..][0..side])[0 .. side * 4].*;
    return if (green) texels -% greens(texels) else texels;
}

/// Each texel's green under its red and its blue, and nothing under the rest.
inline fn greens(texels: anytype) @TypeOf(texels) {
    const lanes = @typeInfo(@TypeOf(texels)).vector.len;
    const from = comptime blk: {
        var mask: [lanes]i32 = undefined;
        for (&mask, 0..) |*lane, idx| lane.* = if (idx % 4 == 0 or idx % 4 == 2) @intCast(idx - idx % 4 + 1) else -1;
        break :blk mask;
    };
    return @shuffle(u8, texels, @as(@Vector(1, u8), .{0}), from);
}

/// The median of what stands left, above and of the slope the two make with the corner.
inline fn guess(left: anytype, above: @TypeOf(left), corner: @TypeOf(left)) @TypeOf(left) {
    const low = @min(left, above);
    const high = @max(left, above);
    return @select(u8, corner >= high, low, @select(u8, corner <= low, high, left +% above -% corner));
}

/// What is left of a square's texels once each is told from those around it.
fn leftover(tile: *const Tile, around: Around, green: bool, out: *[side * side * 4]u8) void {
    const nothing: Row = @splat(0);
    var above = if (around.above) |up| rowOf(up, side - 1, green) else nothing;
    var beside: Texel = if (around.corner) |far| lastOf(rowOf(far, side - 1, green)) else @splat(0);
    for (0..side) |row| {
        const texels = rowOf(tile, row, green);
        const next: Texel = if (around.left) |by| lastOf(rowOf(by, row, green)) else @splat(0);
        out[row * side * 4 ..][0 .. side * 4].* = texels -% guess(after(next, texels), above, after(beside, above));
        above = texels;
        beside = next;
    }
}

inline fn lastOf(row: Row) Texel {
    return @as([side * 4]u8, row)[side * 4 - 4 ..][0..4].*;
}

/// `row` moved on by one texel, with `first` before it.
inline fn after(first: Texel, row: Row) Row {
    const mask = comptime blk: {
        var lanes: [side * 4]i32 = undefined;
        for (&lanes, 0..) |*lane, idx| lane.* = if (idx < 4) ~@as(i32, idx) else @intCast(idx - 4);
        break :blk lanes;
    };
    return @shuffle(u8, row, first, mask);
}

pub fn countOf(patch: *const Patch) u32 {
    var count: u32 = 0;
    for (patch.tiles) |slot| count += @intFromBool(edits.isChange(slot));
    return count;
}

/// Whether the colours come out smaller with red and blue told from green, by every eighth square.
fn greenPays(tiles: []const ?*Tile, across: usize) bool {
    var sums: [2]u64 = @splat(0);
    var seen: usize = 0;
    for (tiles, 0..) |slot, at| if (slot) |tile| {
        seen += 1;
        if (seen % 8 != 1) continue;
        for (&sums, [_]bool{ false, true }) |*sum, green| {
            var rest: [side * side * 4]u8 = undefined;
            leftover(tile, .of(tiles, at, across), green, &rest);
            for (rest) |value| sum.* += @min(value, 0 -% value);
        }
    };
    return sums[1] < sums[0];
}

/// `whole` as bytes. The caller's.
pub fn pack(alloc: Allocator, whole: *const Patch) error{OutOfMemory}![]u8 {
    const changes = try alloc.dupe(?*Tile, whole.tiles);
    defer alloc.free(changes);
    for (changes) |*slot| if (!edits.isChange(slot.*)) {
        slot.* = null;
    };
    var patch = whole.*;
    patch.tiles = changes;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const count = countOf(&patch);
    try out.ensureUnusedCapacity(header + 64 + patch.tiles.len / 8 + @as(usize, count) * 200);
    write(alloc, &out.writer, &patch, count) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(alloc: Allocator, out: *std.Io.Writer, patch: *const Patch, count: u32) !void {
    var head: [header]u8 = undefined;
    head[0..4].* = magic.*;
    std.mem.writeInt(u16, head[4..6], @intCast(patch.width), .little);
    std.mem.writeInt(u16, head[6..8], @intCast(patch.height), .little);
    std.mem.writeInt(u64, head[8..16], patch.key, .little);
    std.mem.writeInt(u32, head[16..20], count, .little);
    try out.writeAll(&head);
    const buffer = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(buffer);
    // Matches are rare in what is left, and looking for them takes ten times as long.
    var packer = try flate.Compress.Huffman.init(out, buffer, .raw);
    var into: Summed = .{ .writer = &packer.writer };
    into.sum.update(&head);
    var bits: u8 = 0;
    for (patch.tiles, 0..) |slot, at| {
        bits |= @as(u8, @intFromBool(slot != null)) << @intCast(at % 8);
        if (at % 8 == 7 or at + 1 == patch.tiles.len) {
            try into.write(&.{bits});
            bits = 0;
        }
    }
    const per = patch.tiles.len / 3;
    const across = Patch.across(patch.width);
    const rests = try alloc.alloc([4][side * side]u8, @min(per, count));
    defer alloc.free(rests);
    const told = try alloc.alloc(u8, rests.len);
    defer alloc.free(told);
    for (0..3) |map| {
        const tiles = patch.tiles[map * per ..][0..per];
        const green = map == colour and greenPays(tiles, across);
        var squares: usize = 0;
        for (tiles, 0..) |slot, at| if (slot) |tile| {
            var rest: [side * side * 4]u8 = undefined;
            leftover(tile, .of(tiles, at, across), green, &rest);
            var any: Texel = @splat(0);
            for (0..side * side) |texel| {
                const values: [4]u8 = rest[texel * 4 ..][0..4].*;
                any |= values;
                for (values, 0..) |value, channel| rests[squares][channel][texel] = value;
            }
            told[squares] = 0;
            for (@as([4]u8, any), 0..) |value, channel| told[squares] |= @as(u8, @intFromBool(value != 0)) << @intCast(channel);
            squares += 1;
        };
        try into.write(&.{@intFromBool(green)});
        try into.write(told[0..squares]);
        for (0..4) |channel| {
            for (rests[0..squares], told[0..squares]) |*rest, mask| {
                if (mask >> @intCast(channel) & 1 != 0) try into.write(&rest[channel]);
            }
        }
    }
    try packer.finish();
    try out.writeInt(u32, into.sum.adler, .little);
}

/// Values on their way out, and the sum of them.
const Summed = struct {
    writer: *std.Io.Writer,
    sum: std.hash.Adler32 = .{},

    fn write(self: *Summed, bytes: []const u8) std.Io.Writer.Error!void {
        self.sum.update(bytes);
        try self.writer.writeAll(bytes);
    }
};

/// Values on their way in, and the sum of them.
const Checked = struct {
    reader: *std.Io.Reader,
    sum: std.hash.Adler32 = .{},

    fn take(self: *Checked, into: []u8) std.Io.Reader.Error!void {
        try self.reader.readSliceAll(into);
        self.sum.update(into);
    }

    fn byte(self: *Checked) std.Io.Reader.Error!u8 {
        var one: [1]u8 = undefined;
        try self.take(&one);
        return one[0];
    }
};

pub const Error = error{ OutOfMemory, Malformed };

/// What `pack` made. The caller has compared the head with the coat and with what it has room for.
pub fn unpack(alloc: Allocator, data: []const u8) Error!Patch {
    const head = Head.read(data) orelse return error.Malformed;
    if (data.len < header + footer) return error.Malformed;
    const values = data[header .. data.len - footer];
    var patch = try Patch.init(alloc, head.width, head.height, head.key);
    errdefer patch.deinit(alloc);
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var input = std.Io.Reader.fixed(values);
    var inflate = flate.Decompress.init(&input, .raw, window);
    var from: Checked = .{ .reader = &inflate.reader };
    from.sum.update(data[0..header]);
    read(alloc, &from, &patch, head.count) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Malformed;
    if (inflate.reader.takeByte()) |_| return error.Malformed else |err| if (err != error.EndOfStream) return error.Malformed;
    if (input.seek != values.len or from.sum.adler != std.mem.readInt(u32, data[data.len - footer ..][0..4], .little)) return error.Malformed;
    patch.revision = 1;
    return patch;
}

fn read(alloc: Allocator, from: *Checked, patch: *Patch, count: u32) !void {
    var left = count;
    var bits: u8 = 0;
    for (patch.tiles, 0..) |*slot, at| {
        if (at % 8 == 0) bits = try from.byte();
        if (bits >> @intCast(at % 8) & 1 == 0) continue;
        if (left == 0) return error.Malformed;
        left -= 1;
        const tile = try alloc.create(Tile);
        tile.* = .{ .revision = 1, .pixels = @splat(@splat(0)) };
        slot.* = tile;
    }
    if (left != 0) return error.Malformed;
    const per = patch.tiles.len / 3;
    const across = Patch.across(patch.width);
    const told = try alloc.alloc(u8, @min(per, count));
    defer alloc.free(told);
    for (0..3) |map| {
        const tiles = patch.tiles[map * per ..][0..per];
        var squares: usize = 0;
        for (tiles) |slot| squares += @intFromBool(slot != null);
        const green = try from.byte();
        if (green > @intFromBool(map == colour)) return error.Malformed;
        try from.take(told[0..squares]);
        for (0..4) |channel| {
            var square: usize = 0;
            for (tiles) |slot| if (slot) |tile| {
                defer square += 1;
                if (told[square] >> @intCast(channel) & 1 == 0) continue;
                var values: [side * side]u8 = undefined;
                try from.take(&values);
                for (&tile.pixels, values) |*texel, value| texel[channel] = value;
            };
        }
        for (tiles, 0..) |slot, at| if (slot) |tile| restore(tile, .of(tiles, at, across));
        if (green != 0) for (tiles) |slot| if (slot) |tile| {
            for (&tile.pixels) |*texel| {
                texel[0] +%= texel[1];
                texel[2] +%= texel[1];
            }
        };
    }
}

/// `leftover` the other way round. The squares before this one are whole again.
fn restore(tile: *Tile, around: Around) void {
    for (0..side) |row| {
        var left: Texel = if (around.left) |by| by.pixels[row * side + side - 1] else @splat(0);
        var corner: Texel = if (row > 0)
            (if (around.left) |by| by.pixels[(row - 1) * side + side - 1] else @splat(0))
        else if (around.corner) |far| far.pixels[side * side - 1] else @splat(0);
        for (0..side) |col| {
            const above: Texel = if (row > 0) tile.pixels[(row - 1) * side + col] else if (around.above) |up| up.pixels[(side - 1) * side + col] else @splat(0);
            const texel = &tile.pixels[row * side + col];
            left = @as(Texel, texel.*) +% guess(left, above, corner);
            texel.* = left;
            corner = above;
        }
    }
}

test {
    _ = @import("pack_tests.zig");
}
