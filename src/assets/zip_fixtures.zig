//! ZIP archives made in memory for the tests and the fuzz seeds: the classic
//! layout `zip_reader.zig` reads (a local header and data per entry, the
//! central directory, the end record), stored or deflated, with the knobs a
//! test needs to make a hostile one (a lying size, a name that climbs out).
const std = @import("std");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// One entry to write.
pub const File = struct {
    /// Written as given — `..`, `\` and all.
    name: []const u8,
    bytes: []const u8,
    deflate: bool = false,
    /// Overrides the uncompressed size the headers claim (a bomb's lie).
    claimed_size: ?u32 = null,
    /// Overrides the CRC-32 the headers claim.
    claimed_crc: ?u32 = null,
};

/// A whole archive holding `files`, in order. Caller frees.
pub fn build(allocator: Allocator, files: []const File) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const Record = struct { offset: u32, crc: u32, compressed: u32, size: u32, method: u16 };
    const records = try allocator.alloc(Record, files.len);
    defer allocator.free(records);

    for (files, records) |file, *record| {
        const data = if (file.deflate) try deflate(allocator, file.bytes) else try allocator.dupe(u8, file.bytes);
        defer allocator.free(data);
        record.* = .{
            .offset = @intCast(out.written().len),
            .crc = file.claimed_crc orelse std.hash.Crc32.hash(file.bytes),
            .compressed = @intCast(data.len),
            .size = file.claimed_size orelse @intCast(file.bytes.len),
            .method = if (file.deflate) 8 else 0,
        };
        var header: [30]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], 0x04034b50, .little);
        std.mem.writeInt(u16, header[4..6], 20, .little);
        std.mem.writeInt(u16, header[6..8], 0x0800, .little);
        std.mem.writeInt(u16, header[8..10], record.method, .little);
        std.mem.writeInt(u16, header[10..12], 0, .little);
        std.mem.writeInt(u16, header[12..14], 0x21, .little);
        std.mem.writeInt(u32, header[14..18], record.crc, .little);
        std.mem.writeInt(u32, header[18..22], record.compressed, .little);
        std.mem.writeInt(u32, header[22..26], record.size, .little);
        std.mem.writeInt(u16, header[26..28], @intCast(file.name.len), .little);
        std.mem.writeInt(u16, header[28..30], 0, .little);
        try out.writer.writeAll(&header);
        try out.writer.writeAll(file.name);
        try out.writer.writeAll(data);
    }
    const directory_start: u32 = @intCast(out.written().len);
    for (files, records) |file, record| {
        var header: [46]u8 = @splat(0);
        std.mem.writeInt(u32, header[0..4], 0x02014b50, .little);
        std.mem.writeInt(u16, header[4..6], 20, .little);
        std.mem.writeInt(u16, header[6..8], 20, .little);
        std.mem.writeInt(u16, header[8..10], 0x0800, .little);
        std.mem.writeInt(u16, header[10..12], record.method, .little);
        std.mem.writeInt(u16, header[14..16], 0x21, .little);
        std.mem.writeInt(u32, header[16..20], record.crc, .little);
        std.mem.writeInt(u32, header[20..24], record.compressed, .little);
        std.mem.writeInt(u32, header[24..28], record.size, .little);
        std.mem.writeInt(u16, header[28..30], @intCast(file.name.len), .little);
        std.mem.writeInt(u32, header[42..46], record.offset, .little);
        try out.writer.writeAll(&header);
        try out.writer.writeAll(file.name);
    }
    const directory_end: u32 = @intCast(out.written().len);
    var end: [22]u8 = @splat(0);
    std.mem.writeInt(u32, end[0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, end[8..10], @intCast(files.len), .little);
    std.mem.writeInt(u16, end[10..12], @intCast(files.len), .little);
    std.mem.writeInt(u32, end[12..16], directory_end - directory_start, .little);
    std.mem.writeInt(u32, end[16..20], directory_start, .little);
    try out.writer.writeAll(&end);
    return out.toOwnedSlice();
}

/// `bytes` as a raw deflate stream. Caller frees.
pub fn deflate(allocator: Allocator, bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.ensureUnusedCapacity(64);
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    const compressor = try allocator.create(flate.Compress);
    defer allocator.destroy(compressor);
    compressor.* = try flate.Compress.init(&out.writer, window, .raw, .fastest);
    try compressor.writer.writeAll(bytes);
    try compressor.finish();
    return out.toOwnedSlice();
}
