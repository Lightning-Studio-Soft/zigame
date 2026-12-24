//! Fuzz target: JPEG (`image/jpeg.zig`) — textures a person drops in, and the
//! ones inside a glTF. Most random edits only damage the entropy-coded bits,
//! so the target also edits the structure: the frame's size and sampling, a
//! table, the order and number of the segments.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const jpeg = @import("../../image/jpeg.zig");
const picture_head = @import("../../image/picture_head.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// JPEG (`image/jpeg.zig`): a texture from a camera or an asset site.
pub const target = Target{
    .name = "jpeg",
    .format = .binary,
    .run = runJpeg,
    .mutate = mutateJpeg,
    // A block is 128 bytes of coefficients, 64 of samples and up to 256 of
    // RGBA (twice that with uneven sampling), and a progressive file can
    // claim eight of them per byte. The base is the padding of the longest
    // picture one pixel wide: 3 components of 32768 blocks, 19 MiB.
    .budget = .{ .base = 24 << 20, .per_input_byte = 8 * (128 + 64 + 2 * 256) },
    .max_input_bytes = 16 * 1024,
    .dictionary = &.{ "\xff\xd8", "\xff\xd9", "\xff\xda", "\xff\xc0", "\xff\xc2", "\xff\xc4", "\xff\xdb", "\xff\xdd\x00\x04\x00\x01", "\xff\xd0", "\xff\xd7", "\xff\x00", "\xff\xff", "Adobe", "Exif\x00\x00" },
};

fn runJpeg(allocator: Allocator, input: []const u8) anyerror!void {
    _ = jpeg.orientation(input);
    const info = jpeg.readInfo(input);
    // What `zigame check` reads of one, whole or broken.
    _ = picture_head.of(input);
    var image = try jpeg.decode(allocator, input);
    defer image.deinit(allocator);
    const claimed = info catch return common.oracleRefused("jpeg: a file that decodes has no readable header", input, error.NoHeader);
    if (claimed.width != image.width or claimed.height != image.height or
        image.rgba.len != @as(usize, image.width) * image.height * 4)
    {
        return common.oracleRefused("jpeg: the picture is not the size its header says", input, error.WrongSize);
    }
}

/// Where one segment starts (its 0xFF) and ends, the scan's bits included.
const Piece = struct { start: usize, end: usize, code: u8 };

const max_pieces = 64;

fn pieces(input: []const u8, out: *[max_pieces]Piece) []Piece {
    var count: usize = 0;
    var pos: usize = 0;
    while (pos + 1 < input.len) : (pos += 1) {
        if (input[pos] != 0xFF) continue;
        const code = input[pos + 1];
        // Not a segment: a stuffed byte, a fill byte, a restart.
        if (code == 0 or code == 0xFF or (code >= 0xD0 and code <= 0xD7)) continue;
        if (count > 0) out[count - 1].end = pos;
        if (count == out.len) return out;
        out[count] = .{ .start = pos, .end = input.len, .code = code };
        count += 1;
        // Past the segment, so its bytes are not read as markers.
        if (code != 0xD8 and code != 0xD9 and pos + 4 <= input.len) pos += std.mem.readInt(u16, input[pos + 2 ..][0..2], .big);
    }
    return out[0..count];
}

fn mutateJpeg(edits: *fuzz.Mutator, allocator: Allocator, input: []const u8) error{OutOfMemory}!?[]u8 {
    const random = edits.random;
    var buffer: [max_pieces]Piece = undefined;
    const found = pieces(input, &buffer);
    if (found.len < 2) return null;
    const piece = found[random.uintLessThan(usize, found.len)];
    const size = piece.end - piece.start;
    switch (random.uintLessThan(u8, 6)) {
        // The frame: a side, a sampling factor, a table number.
        0, 1 => for (found) |frame| {
            if (frame.code < 0xC0 or frame.code > 0xC2 or frame.end - frame.start < 13) continue;
            const out = try allocator.dupe(u8, input);
            const at = frame.start;
            switch (random.uintLessThan(u8, 4)) {
                0 => std.mem.writeInt(u16, out[at + 5 ..][0..2], interestingSide(random), .big),
                1 => std.mem.writeInt(u16, out[at + 7 ..][0..2], interestingSide(random), .big),
                2 => out[at + 11] = @as(u8, random.uintLessThan(u8, 6)) << 4 | random.uintLessThan(u8, 6),
                else => out[at + 4 + random.uintLessThan(usize, 9)] = random.int(u8) % 8,
            }
            return out;
        } else return null,
        // One byte of a segment, its length left right.
        2 => {
            if (size < 5) return null;
            const out = try allocator.dupe(u8, input);
            out[piece.start + 4 + random.uintLessThan(usize, size - 4)] = if (random.boolean()) random.int(u8) else random.uintLessThan(u8, 65);
            return out;
        },
        // A segment (a scan, a table) sent again somewhere else.
        3 => {
            const before = found[random.uintLessThan(usize, found.len)].start;
            return try std.mem.concat(allocator, u8, &.{ input[0..before], input[piece.start..piece.end], input[before..] });
        },
        // A segment that never comes.
        4 => return try std.mem.concat(allocator, u8, &.{ input[0..piece.start], input[piece.end..] }),
        else => return null,
    }
}

fn interestingSide(random: std.Random) u16 {
    return ([_]u16{ 0, 1, 2, 3, 7, 8, 9, 64, 255, 1024, 16384, 65535 })[random.uintLessThan(usize, 12)];
}
