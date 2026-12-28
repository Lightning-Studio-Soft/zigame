//! FUR1. Sorted tiles, no paths and no native structs. Snapshots are
//! directly copyable strings. Save slots wrap them in zlib and base64.
const std = @import("std");
const edits = @import("edits.zig");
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
    for (patch.tiles) |slot| if (slot != null) {
        count += 1;
    };
    const out = try alloc.alloc(u8, header + count * stride);
    @memcpy(out[0..4], "FUR1");
    std.mem.writeInt(u16, out[4..6], @intCast(patch.width), .little);
    std.mem.writeInt(u16, out[6..8], @intCast(patch.height), .little);
    std.mem.writeInt(u64, out[8..16], patch.key, .little);
    std.mem.writeInt(u32, out[16..20], count, .little);
    var cursor: usize = header;
    for (patch.tiles, 0..) |slot, index| if (slot) |tile| {
        std.mem.writeInt(u32, out[cursor..][0..4], @intCast(index), .little);
        @memcpy(out[cursor + 4 ..][0..pixels], std.mem.asBytes(&tile.pixels));
        cursor += stride;
    };
    return out;
}
pub fn parse(alloc: Allocator, raw: []const u8, key: u64) !edits.Patch {
    if (raw.len < header or !std.mem.eql(u8, raw[0..4], "FUR1")) return error.Malformed;
    const width = std.mem.readInt(u16, raw[4..6], .little);
    const height = std.mem.readInt(u16, raw[6..8], .little);
    const count = std.mem.readInt(u32, raw[16..20], .little);
    if (width == 0 or height == 0 or width > max_side or height > max_side or count == 0 or count > max_tiles or raw.len != header + count * stride or std.mem.readInt(u64, raw[8..16], .little) != key) return error.Malformed;
    var patch = try edits.Patch.init(alloc, width, height, key);
    errdefer patch.deinit(alloc);
    var cursor: usize = header;
    var next: usize = 0;
    while (cursor < raw.len) : (cursor += stride) {
        const index = std.mem.readInt(u32, raw[cursor..][0..4], .little);
        if (index < next or index >= patch.tiles.len) return error.Malformed;
        next = index + 1;
        const tile = try alloc.create(edits.Tile);
        tile.revision = 1;
        @memcpy(std.mem.asBytes(&tile.pixels), raw[cursor + 4 ..][0..pixels]);
        patch.tiles[index] = tile;
    }
    patch.revision = 1;
    return patch;
}
pub fn encode(alloc: Allocator, patch: *const edits.Patch) ![]u8 {
    const raw = try snapshot(alloc, patch);
    defer alloc.free(raw);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.ensureUnusedCapacity(64);
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(raw.len), .little);
    try out.writer.writeAll(&length);
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    const compressor = try alloc.create(flate.Compress);
    defer alloc.destroy(compressor);
    compressor.* = try flate.Compress.init(&out.writer, window, .zlib, .fastest);
    try compressor.writer.writeAll(raw);
    try compressor.finish();
    const data = out.written();
    const text = try alloc.alloc(u8, base64.Encoder.calcSize(data.len));
    _ = base64.Encoder.encode(text, data);
    return text;
}
pub fn decode(alloc: Allocator, text: []const u8, key: u64, budget: *usize) !edits.Patch {
    const size = try base64.Decoder.calcSizeForSlice(text);
    if (size < 8) return error.Malformed;
    const data = try alloc.alloc(u8, size);
    defer alloc.free(data);
    try base64.Decoder.decode(data, text);
    const length = std.mem.readInt(u32, data[0..4], .little);
    if (length > max_bytes or length > budget.* or length < header or length / 1024 > size) return error.Malformed;
    var input = std.Io.Reader.fixed(data[4..]);
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var inflate = flate.Decompress.init(&input, .zlib, window);
    const raw = try alloc.alloc(u8, length);
    defer alloc.free(raw);
    try inflate.reader.readSliceAll(raw);
    if (inflate.reader.takeByte()) |_| return error.Malformed else |err| if (err != error.EndOfStream) return error.Malformed;
    budget.* -= length;
    return parse(alloc, raw, key);
}
