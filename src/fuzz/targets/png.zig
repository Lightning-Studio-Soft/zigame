//! Fuzz target: PNG (`image/png.zig`) — textures, sprite sheets, icons and
//! every screenshot the engine reads back. The target repairs chunk CRCs after
//! an edit and edits the INFLATED pixel stream (recompressed), so a variant
//! reaches the IHDR arithmetic and the unfilter instead of dying at `BadCrc`.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const picture_head = @import("../../image/picture_head.zig");
const png = @import("../../image/png.zig");
const import_settings = @import("../../assets/import_settings.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// PNG (`image/png.zig`): textures, sprite sheets, icons, and every
/// screenshot the engine reads back.
pub const target = Target{
    .name = "png",
    .format = .binary,
    .run = runPng,
    .repair = repairPngCrcs,
    .mutate = mutatePng,
    // RGBA output can be four times the filtered stream, which can be 1032
    // times the compressed one (deflate's ceiling): the budget follows it.
    .budget = .{ .base = 16 << 20, .per_input_byte = 5 * 1032 + 64 },
};

fn runPng(allocator: Allocator, input: []const u8) anyerror!void {
    // What `zigame check` reads of one, whole or broken.
    const head = picture_head.of(input);
    const mean = try picture_head.meanOf(allocator, input);
    var image = try png.decode(allocator, input);
    defer image.deinit(allocator);
    const said = head orelse return common.oracleRefused("png: a file that decodes has no readable head", input, error.NoHead);
    if (said.refused.len > 0 or said.width != image.width or said.height != image.height) {
        return common.oracleRefused("png: the picture is not what its head says", input, error.WrongHead);
    }
    if (mean) |told| {
        var totals: [3]u64 = @splat(0);
        for (0..image.rgba.len / 4) |texel| for (&totals, image.rgba[texel * 4 ..][0..3]) |*total, value| {
            total.* += value;
        };
        for (told, totals) |value, total| {
            const right = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(image.rgba.len / 4));
            if (@abs(value - right) > 0.01) return common.oracleRefused("png: its rows do not have the mean it was given", input, error.WrongMean);
        }
    }
    // What the importer does next with a picture: look for a sprite grid.
    _ = import_settings.detectGrid(&image);
    // What the engine decodes, it can encode and decode again, unchanged.
    if (@as(u64, image.width) * image.height > 64 * 64) return;
    const encoded = try png.encodeRgba(allocator, image.width, image.height, image.rgba);
    defer allocator.free(encoded);
    var again = png.decode(allocator, encoded) catch |err| return common.oracleRefused("png: the engine's own encoding does not decode", encoded, err);
    defer again.deinit(allocator);
    if (!std.mem.eql(u8, image.rgba, again.rgba)) return common.oracle("png: pixels changed through encode and decode", image.rgba, again.rgba);
}

/// Put a correct CRC on every chunk the bytes still hold, so an edit reaches
/// the IHDR and IDAT logic instead of stopping at `BadCrc`.
fn repairPngCrcs(bytes: []u8) void {
    if (bytes.len < png.signature.len or !std.mem.eql(u8, bytes[0..png.signature.len], &png.signature)) return;
    var at: usize = png.signature.len;
    while (at + 12 <= bytes.len) {
        const len: usize = std.mem.readInt(u32, bytes[at..][0..4], .big);
        if (len > bytes.len - at - 12) return;
        var crc = std.hash.Crc32.init();
        crc.update(bytes[at + 4 ..][0 .. 4 + len]);
        std.mem.writeInt(u32, bytes[at + 8 + len ..][0..4], crc.final(), .big);
        at += 12 + len;
    }
}

/// A PNG edit that keeps the container intact: new IHDR numbers, or the
/// decompressed pixel stream edited and compressed again.
fn mutatePng(edits: *fuzz.Mutator, allocator: Allocator, input: []const u8) error{OutOfMemory}!?[]u8 {
    var chunks = png.ChunkIterator.init(input) catch return null;
    var ihdr: ?[13]u8 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    while (chunks.next() catch return null) |chunk| {
        if (std.mem.eql(u8, &chunk.kind, "IHDR") and chunk.data.len == 13) ihdr = chunk.data[0..13].*;
        if (std.mem.eql(u8, &chunk.kind, "IDAT")) try idat.appendSlice(allocator, chunk.data);
    }
    var header = ihdr orelse return null;
    const random = edits.random;
    var stream: []u8 = try allocator.dupe(u8, idat.items);
    defer allocator.free(stream);
    if (random.boolean()) {
        // The header: a dimension, the bit depth, the colour type, interlace.
        switch (random.uintLessThan(u8, 4)) {
            0 => std.mem.writeInt(u32, header[0..4], interestingSide(random), .big),
            1 => std.mem.writeInt(u32, header[4..8], interestingSide(random), .big),
            2 => header[8] = ([_]u8{ 1, 2, 4, 8, 16, 0, 255 })[random.uintLessThan(usize, 7)],
            else => header[9 + random.uintLessThan(usize, 4)] = random.int(u8) % 8,
        }
    } else {
        // The pixels: filter bytes and rows, compressed again so the zlib
        // stream is valid and the edit reaches the unfilter.
        const raw = inflate(allocator, stream) catch return null;
        defer allocator.free(raw);
        const edited = try edits.mutateBytes(allocator, raw, .binary, 1 << 20);
        defer allocator.free(edited);
        const compressed = deflate(allocator, edited) catch return null;
        allocator.free(stream);
        stream = compressed;
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writePngChunks(&out.writer, &header, stream) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn interestingSide(random: std.Random) u32 {
    return ([_]u32{ 0, 1, 2, 3, 7, 64, 255, 4096, 16384, 65535, 0x7fffffff, 0xffffffff })[random.uintLessThan(usize, 12)];
}

fn writePngChunks(writer: *std.Io.Writer, header: *const [13]u8, stream: []const u8) error{WriteFailed}!void {
    try writer.writeAll(&png.signature);
    try writeChunk(writer, "IHDR", header);
    try writeChunk(writer, "IDAT", stream);
    try writeChunk(writer, "IEND", &.{});
}

fn writeChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) error{WriteFailed}!void {
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, crc.final(), .big);
}

fn inflate(allocator: Allocator, stream: []const u8) ![]u8 {
    var input = std.Io.Reader.fixed(stream);
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var decompress = std.compress.flate.Decompress.init(&input, .zlib, window);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try decompress.reader.streamRemaining(&out.writer);
    return out.toOwnedSlice();
}

fn deflate(allocator: Allocator, raw: []const u8) ![]u8 {
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    // The compressor wants an output buffer of more than eight bytes.
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer out.deinit();
    const compress = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(compress);
    compress.* = try std.compress.flate.Compress.init(&out.writer, window, .zlib, .fastest);
    try compress.writer.writeAll(raw);
    try compress.finish();
    return out.toOwnedSlice();
}
