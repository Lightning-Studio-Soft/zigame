//! FUR1. Sorted tiles, no paths and no native structs. Snapshots are
//! directly copyable strings. Save slots pack the tiles (FUR2, `pack.zig`)
//! and wrap them in base64.
const std = @import("std");
const edits = @import("edits.zig");
const pack = @import("pack.zig");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const base64 = std.base64.standard;
const max_side = @import("../assets/fur_map.zig").max_side;
const max_tiles = 3 * (max_side / edits.side) * (max_side / edits.side);
const pixels = edits.side * edits.side * 4;
const stride = pixels + 4;
const header = 20;
const max_bytes = header + max_tiles * stride;
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
pub fn layout(world: *const World, entity: u32) ?u64 {
    const fur = world.getComponent(entity, components.Fur) orelse return null;
    const mesh = world.getComponent(entity, components.MeshRenderer) orelse return null;
    return edits.source(mesh.getMesh(), fur);
}

pub fn snapshot(alloc: Allocator, patch: *const edits.Patch) ![]u8 {
    var count: u32 = 0;
    for (patch.tiles) |slot| count += @intFromBool(edits.isChange(slot));
    const out = try alloc.alloc(u8, header + count * stride);
    @memcpy(out[0..4], "FUR1");
    std.mem.writeInt(u16, out[4..6], @intCast(patch.width), .little);
    std.mem.writeInt(u16, out[6..8], @intCast(patch.height), .little);
    std.mem.writeInt(u64, out[8..16], patch.key, .little);
    std.mem.writeInt(u32, out[16..20], count, .little);
    var cursor: usize = header;
    for (patch.tiles, 0..) |slot, index| if (slot) |tile| {
        if (tile.authored) continue;
        std.mem.writeInt(u32, out[cursor..][0..4], @intCast(index), .little);
        @memcpy(out[cursor + 4 ..][0..pixels], std.mem.asBytes(&tile.pixels));
        cursor += stride;
    };
    return out;
}
/// The size of the pictures, by the first bytes of a copy that is `len` bytes long.
fn sizeOf(start: *const [header]u8, len: usize, key: u64) error{Malformed}![2]u32 {
    if (!std.mem.eql(u8, start[0..4], "FUR1")) return error.Malformed;
    const width = std.mem.readInt(u16, start[4..6], .little);
    const height = std.mem.readInt(u16, start[6..8], .little);
    const count = std.mem.readInt(u32, start[16..20], .little);
    if (width == 0 or height == 0 or width > max_side or height > max_side or count == 0 or count > max_tiles or len != header + count * stride or std.mem.readInt(u64, start[8..16], .little) != key) return error.Malformed;
    return .{ width, height };
}
pub fn parse(alloc: Allocator, raw: []const u8, key: u64) !edits.Patch {
    if (raw.len < header) return error.Malformed;
    const width, const height = try sizeOf(raw[0..header], raw.len, key);
    var patch = try edits.Patch.init(alloc, width, height, key);
    errdefer patch.deinit(alloc);
    var cursor: usize = header;
    var next: usize = 0;
    while (cursor < raw.len) : (cursor += stride) {
        const index = std.mem.readInt(u32, raw[cursor..][0..4], .little);
        if (index < next or index >= patch.tiles.len) return error.Malformed;
        next = index + 1;
        const tile = try alloc.create(edits.Tile);
        tile.* = .{ .revision = 1, .pixels = undefined };
        @memcpy(std.mem.asBytes(&tile.pixels), raw[cursor + 4 ..][0..pixels]);
        patch.tiles[index] = tile;
    }
    patch.revision = 1;
    return patch;
}
/// A coat's changed squares as a saved game has them: packed (`pack.zig`), in base64. The caller's.
pub fn encode(alloc: Allocator, patch: *const edits.Patch) error{OutOfMemory}![]u8 {
    const data = try pack.pack(alloc, patch);
    defer alloc.free(data);
    const text = try alloc.alloc(u8, base64.Encoder.calcSize(data.len));
    _ = base64.Encoder.encode(text, data);
    return text;
}

/// What a coat takes once it is unpacked: a list of all its squares, and the changed ones.
fn bytesOf(width: u32, height: u32, count: usize) usize {
    return header + 3 * @as(usize, edits.Patch.across(width)) * edits.Patch.across(height) * 8 +| count *| stride;
}

/// `bytesOf` a saved coat, by the start of its text; 0 for one that `decode` refuses for its start. Of one from before
/// coats were packed it is the changed squares alone.
pub fn unpackedBytes(text: []const u8) usize {
    const chars = comptime base64.Encoder.calcSize(24);
    if (text.len < chars) return 0;
    var start: [24]u8 = undefined;
    base64.Decoder.decode(&start, text[0..chars]) catch return 0;
    if (pack.Head.read(&start)) |head| return bytesOf(head.width, head.height, head.count);
    const length = std.mem.readInt(u32, start[0..4], .little);
    return if (length > max_bytes) 0 else length;
}

/// What `encode` made, or what it made before it packed: a FUR1 behind its length and deflate alone. `budget` is what
/// all the coats of one save may still take. A coat takes what it promises, before anything is unpacked: one that turns
/// out damaged was as much work.
pub fn decode(alloc: Allocator, text: []const u8, key: u64, budget: *usize) !edits.Patch {
    const size = try base64.Decoder.calcSizeForSlice(text);
    if (size < 24) return error.Malformed;
    const data = try alloc.alloc(u8, size);
    defer alloc.free(data);
    try base64.Decoder.decode(data, text);
    if (pack.Head.read(data)) |head| {
        if (head.width == 0 or head.height == 0 or head.width > max_side or head.height > max_side or head.count == 0 or
            head.count > 3 * edits.Patch.across(head.width) * edits.Patch.across(head.height)) return error.Malformed;
        if (head.key != key) return error.OtherPictures;
        if (!head.fits(data.len)) return error.Malformed;
        try take(budget, bytesOf(head.width, head.height, head.count));
        return pack.unpack(alloc, data);
    }
    const length = std.mem.readInt(u32, data[0..4], .little);
    if (length > max_bytes or length < header or length / 1024 > size) return error.Malformed;
    var input = std.Io.Reader.fixed(data[4..]);
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var inflate = flate.Decompress.init(&input, .zlib, window);
    var start: [header]u8 = undefined;
    try inflate.reader.readSliceAll(&start);
    const width, const height = try sizeOf(&start, length, key);
    try take(budget, bytesOf(width, height, (length - header) / stride));
    const raw = try alloc.alloc(u8, length);
    defer alloc.free(raw);
    @memcpy(raw[0..header], &start);
    try inflate.reader.readSliceAll(raw[header..]);
    if (inflate.reader.takeByte()) |_| return error.Malformed else |err| if (err != error.EndOfStream) return error.Malformed;
    return parse(alloc, raw, key);
}

fn take(budget: *usize, bytes: usize) error{TooManyCoats}!void {
    if (bytes > budget.*) return error.TooManyCoats;
    budget.* -= bytes;
}
