//! KTX2 textures (`KHR_texture_basisu`): the largest picture in the file, from
//! either of the two codecs glTF allows there, ETC1S (always packed as
//! "BasisLZ") and UASTC (plain or inside Zstandard).
//!
//! Ported from basis_universal 1.16.4 (Apache-2.0; PORTING.md). Zstandard is
//! the standard library's.
const std = @import("std");
const bits = @import("bits.zig");
const etc1s = @import("basis_etc1s.zig");
const uastc = @import("basis_uastc.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;
pub const Picture = bits.Picture;

pub const Error = bits.Error || error{
    /// Not a KTX2 file.
    NotKtx2,
    /// A KTX2 file of some other kind: pixels in a graphics card's own format,
    /// a volume, or a codec glTF does not allow.
    Unsupported,
};

pub const signature = [12]u8{ 0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n' };

const header_size = 80;
const level_size = 24;

/// Little-endian numbers and runs of bytes, each checked to lie in the file.
const View = struct {
    bytes: []const u8,

    fn int(self: View, comptime Int: type, at: usize) error{Truncated}!Int {
        const size = @sizeOf(Int);
        if (at > self.bytes.len or self.bytes.len - at < size) return error.Truncated;
        return std.mem.readInt(Int, self.bytes[at..][0..size], .little);
    }

    fn run(self: View, at: u64, length: u64) error{Truncated}![]const u8 {
        if (at > self.bytes.len or self.bytes.len - at < length) return error.Truncated;
        return self.bytes[@intCast(at)..][0..@intCast(length)];
    }
};

/// The file's largest picture. Its pixels live in `arena`.
pub fn decode(arena: Allocator, budget: *Budget, bytes: []const u8) Error!Picture {
    if (!std.mem.startsWith(u8, bytes, &signature)) return error.NotKtx2;
    const file = View{ .bytes = bytes };
    const format = try file.int(u32, 12);
    const width = try file.int(u32, 20);
    const height = try file.int(u32, 24);
    const depth = try file.int(u32, 28);
    const packing = try file.int(u32, 44);
    if (format != 0 or depth != 0) return error.Unsupported;
    const descriptor = View{ .bytes = try file.run(try file.int(u32, 48), try file.int(u32, 52)) };
    const model = try descriptor.int(u8, 12);
    const channel = try descriptor.int(u8, 31) & 15;
    const level = View{ .bytes = try file.run(
        try file.int(u64, header_size),
        try file.int(u64, header_size + 8),
    ) };
    const two_channels = model == 163 and channel == 3 and descriptor.bytes.len >= 60 or model == 166 and channel == 5;
    const picture = switch (model) {
        163 => if (packing == 1) try etc1sPicture(arena, budget, file, level, width, height) else return error.Unsupported,
        166 => try uastcPicture(arena, budget, switch (packing) {
            0 => level.bytes,
            2 => try unpack(arena, budget, level.bytes, width, height),
            else => return error.Unsupported,
        }, width, height),
        else => return error.Unsupported,
    };
    // A red and green picture keeps its green where others keep alpha.
    if (two_channels) for (picture.pixels) |*pixel| {
        pixel.* = .{ pixel[0], pixel[3], 0, 255 };
    };
    return picture;
}

fn etc1sPicture(arena: Allocator, budget: *Budget, file: View, level: View, width: u32, height: u32) Error!Picture {
    const picture = try Picture.init(arena, budget, width, height);
    const shared = View{ .bytes = try file.run(try file.int(u64, 64), try file.int(u64, 72)) };
    const endpoint_bytes = try shared.int(u32, 4);
    const selector_bytes = try shared.int(u32, 8);
    const table_bytes = try shared.int(u32, 12);
    const pictures = @as(u64, @max(try file.int(u32, 32), 1)) * @max(try file.int(u32, 36), 1) * @max(try file.int(u32, 40), 1);
    const palettes_at = 20 +| pictures *| 20;
    const codebook = try etc1s.Codebook.init(
        arena,
        budget,
        try shared.int(u16, 0),
        try shared.run(palettes_at, endpoint_bytes),
        try shared.int(u16, 2),
        try shared.run(palettes_at +| endpoint_bytes, selector_bytes),
        try shared.run(palettes_at +| endpoint_bytes +| selector_bytes, table_bytes),
    );
    // The first picture's entry: flags, then where its two streams are.
    if (try shared.int(u32, 20) & 2 != 0) return error.Unsupported;
    const color = try level.run(try shared.int(u32, 24), try shared.int(u32, 28));
    try etc1s.decode(arena, budget, &codebook, color, picture, .color);
    const alpha_length = try shared.int(u32, 36);
    if (alpha_length > 0) {
        const alpha = try level.run(try shared.int(u32, 32), alpha_length);
        try etc1s.decode(arena, budget, &codebook, alpha, picture, .alpha);
    }
    return picture;
}

fn uastcPicture(arena: Allocator, budget: *Budget, blocks: []const u8, width: u32, height: u32) Error!Picture {
    const across = (@as(usize, width) + 3) / 4;
    const down = (@as(usize, height) + 3) / 4;
    if (blocks.len < @as(u64, across) * down * 16) return error.Truncated;
    const picture = try Picture.init(arena, budget, width, height);
    try budget.spend(@as(u64, across) * down * 16);
    for (0..down) |block_y| for (0..across) |block_x| {
        const block = try uastc.decodeBlock(blocks[(block_y * across + block_x) * 16 ..][0..16]);
        picture.putBlock(block_x, block_y, &block);
    };
    return picture;
}

/// One picture's blocks out of Zstandard.
fn unpack(arena: Allocator, budget: *Budget, bytes: []const u8, width: u32, height: u32) Error![]const u8 {
    if (width == 0 or height == 0) return error.BadData;
    if (width > bits.max_side or height > bits.max_side) return error.TooComplex;
    const length = (@as(usize, width) + 3) / 4 * ((@as(usize, height) + 3) / 4) * 16;
    if (length > bits.max_pixels) return error.TooComplex;
    try budget.spend(length);
    const out = try arena.alloc(u8, length);
    const zstd = std.compress.zstd;
    const window: u32 = @intCast(@max(length, zstd.default_window_len));
    var input = std.Io.Reader.fixed(bytes);
    var stream = zstd.Decompress.init(&input, try arena.alloc(u8, window + zstd.block_size_max), .{ .window_len = window });
    stream.reader.readSliceAll(out) catch |failure| return switch (failure) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => error.BadData,
    };
    return out;
}

test {
    _ = @import("ktx2_tests.zig");
}
