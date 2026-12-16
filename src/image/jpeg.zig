//! Dependency-free JPEG decoder (ITU-T T.81): baseline, extended sequential
//! and progressive Huffman files of 8 bits, greyscale or three components, any
//! sampling factors (4:4:4, 4:2:2, 4:2:0, 4:4:0, 4:1:1 ...), restart markers.
//! Core tier and browser-clean: the same bytes decode to the same pixels on
//! every platform, in the editor, a packaged game and wasm.
//!
//! **The pixels are libjpeg's.** The inverse transform is the 13-bit integer
//! Loeffler-Ligtenberg-Moschytz one, the chroma upsampling is the triangle
//! filter and the colour conversion the 16-bit one that libjpeg uses by
//! default, so a texture looks like it did in the program that showed it.
//! `jpeg_tests.zig` compares against pictures libjpeg-turbo decoded, byte for
//! byte; `jpeg_stb_tests.zig` against stb_image.
//!
//! Refused, each with its own error so the caller can say it in words
//! (`picture.explain`): CMYK and YCCK, 12-bit samples, arithmetic coding,
//! lossless and hierarchical files. The EXIF orientation is left alone:
//! `decode` returns the pixels as stored, and `orientation` reads the tag for
//! whoever wants to mention it.
//!
//! Every byte here may come from a stranger's file: sizes are checked before
//! anything is allocated, arithmetic on coefficients wraps instead of
//! trapping, and the work a file can ask for is bounded by its own length
//! (`min_bits_per_block`, `max_coefficient_visits`).
const std = @import("std");
const png = @import("png.zig");
const span = @import("../util/span.zig");

const Allocator = std.mem.Allocator;

/// What a decode answers: the same RGBA8 image a PNG gives.
pub const Image = png.Image;

/// Start of image, then the `0xFF` every following marker begins with.
pub const signature = [_]u8{ 0xFF, 0xD8, 0xFF };

/// Whether `bytes` begin like a JPEG.
pub fn isJpeg(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, &signature);
}

pub const DecodeError = error{
    /// No start-of-image marker.
    NotJpeg,
    /// A segment whose length, table or fields make no sense, or one that is
    /// missing or repeated.
    BadMarker,
    /// The compressed stream holds a code no table has, a run past the end of
    /// a block, or restart markers out of order.
    BadData,
    /// The file ends before the picture does.
    Truncated,
    /// More pixels than `png.max_pixel_bytes` of RGBA.
    TooLarge,
    /// Four components: CMYK or YCCK, a print picture.
    Cmyk,
    /// 12 bits per sample.
    TwelveBit,
    /// Arithmetic coding, lossless, hierarchical, or a height given later.
    Unsupported,
    OutOfMemory,
};

/// The fewest bits a file can spend on one 8 x 8 block: a one-bit DC code,
/// plus a one-bit end-of-block in a sequential file (a progressive one can
/// leave every AC coefficient out). A header claiming more blocks than the
/// file has bits for is refused before anything is allocated.
const min_bits_per_block = struct {
    const sequential = 2;
    const progressive = 1;
};

/// How many times the scans of a progressive file may visit the coefficients
/// of one block: 64 of them, each sent once and refined at most 13 times
/// (T.81 G.1.2). A file with thousands of scans over a few bytes each would
/// otherwise cost minutes.
const max_coefficient_visits: u32 = 64 * 14;

/// Position in the 8 x 8 block (row major) of the k-th coefficient sent.
const natural_order = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const marker = struct {
    const sof0 = 0xC0;
    const sof2 = 0xC2;
    const dht = 0xC4;
    const dac = 0xCC;
    const sof15 = 0xCF;
    const rst0 = 0xD0;
    const rst7 = 0xD7;
    const soi = 0xD8;
    const eoi = 0xD9;
    const sos = 0xDA;
    const dqt = 0xDB;
    const dnl = 0xDC;
    const dri = 0xDD;
    const app0 = 0xE0;
    const app1 = 0xE1;
    const app14 = 0xEE;
    const tem = 0x01;
};

// ─── Markers ───────────────────────────────────────────────────────────────

/// One marker and the bytes of its segment (empty for the ones without).
const Segment = struct {
    code: u8,
    data: []const u8,
};

/// Walks the markers of a file from `pos`. Bytes between two segments are
/// skipped, as every decoder does: cameras and old editors leave some.
const Markers = struct {
    bytes: []const u8,
    pos: usize,

    /// The next marker, or null at the end of the bytes.
    fn next(self: *Markers) DecodeError!?Segment {
        while (true) {
            self.pos = std.mem.indexOfScalarPos(u8, self.bytes, self.pos, 0xFF) orelse {
                self.pos = self.bytes.len;
                return null;
            };
            while (self.pos < self.bytes.len and self.bytes[self.pos] == 0xFF) self.pos += 1;
            if (self.pos >= self.bytes.len) return null;
            const code = self.bytes[self.pos];
            self.pos += 1;
            switch (code) {
                // A stuffed 0xFF left over from a scan, or a marker with no
                // segment that means nothing here.
                0x00, marker.tem, marker.rst0...marker.rst7 => continue,
                marker.soi, marker.eoi => return .{ .code = code, .data = &.{} },
                else => {},
            }
            if (!span.fits(usize, self.pos, 2, self.bytes.len)) return error.Truncated;
            const length = std.mem.readInt(u16, self.bytes[self.pos..][0..2], .big);
            if (length < 2) return error.BadMarker;
            if (!span.fits(usize, self.pos, length, self.bytes.len)) return error.Truncated;
            const data = self.bytes[self.pos + 2 ..][0 .. length - 2];
            self.pos += length;
            return .{ .code = code, .data = data };
        }
    }
};

// ─── Bits and Huffman codes ────────────────────────────────────────────────

/// Codes up to this long are answered by one table look-up.
const fast_bits = 9;

/// One Huffman table (T.81 Annex C): a direct look-up for short codes, and
/// for the rest the limit of each length.
const Huffman = struct {
    /// `length << 8 | symbol` for every `fast_bits`-long prefix, 0 for none.
    fast: [1 << fast_bits]u16,
    /// The first 16-bit window value past the codes of this length.
    limit: [17]u32,
    /// Added to a code of this length: its place in `symbols`.
    offset: [17]i32,
    symbols: [256]u8,

    fn build(counts: *const [16]u8, symbols: []const u8) error{BadMarker}!Huffman {
        var table: Huffman = .{
            .fast = @splat(0),
            .limit = @splat(0),
            .offset = @splat(0),
            .symbols = @splat(0),
        };
        @memcpy(table.symbols[0..symbols.len], symbols);
        var code: u32 = 0;
        var index: u32 = 0;
        for (counts, 1..) |count, length| {
            table.offset[length] = @as(i32, @intCast(index)) - @as(i32, @intCast(code));
            // More codes of this length than the bits can tell apart.
            if (code + count > @as(u32, 1) << @intCast(length)) return error.BadMarker;
            if (length <= fast_bits) {
                const shift: u5 = @intCast(fast_bits - length);
                for (0..count) |nth| {
                    const first = (code + @as(u32, @intCast(nth))) << shift;
                    const entry = @as(u16, @intCast(length << 8)) | symbols[index + nth];
                    @memset(table.fast[first..][0 .. @as(usize, 1) << shift], entry);
                }
            }
            code += count;
            index += count;
            table.limit[length] = code << @intCast(16 - length);
            code <<= 1;
        }
        return table;
    }
};

/// The bits of one scan: byte stuffing undone, stopping at the next marker,
/// with zeros after it so a code can always be peeked. `exhausted` says when
/// those zeros were used as if they were the picture.
const Bits = struct {
    bytes: []const u8,
    pos: usize,
    buffer: u64 = 0,
    /// Valid low bits of `buffer`, made-up ones included.
    count: u32 = 0,
    /// How many of them are made up.
    padding: u32 = 0,

    fn fill(self: *Bits) void {
        // Four plain bytes at once, which is nearly always.
        if (self.count <= 32 and self.padding == 0 and span.fits(usize, self.pos, 4, self.bytes.len)) {
            const word = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .big);
            // Some byte is 0xFF exactly when its complement has a zero byte.
            const flipped = ~word;
            if ((flipped -% 0x01010101) & ~flipped & 0x80808080 == 0) {
                self.buffer = self.buffer << 32 | word;
                self.count += 32;
                self.pos += 4;
                return;
            }
        }
        while (self.count <= 56) {
            self.buffer = self.buffer << 8 | (self.nextByte() orelse blk: {
                self.padding += 8;
                break :blk 0;
            });
            self.count += 8;
        }
    }

    /// The next byte of the scan, or null at a marker or the end.
    fn nextByte(self: *Bits) ?u8 {
        if (self.pos >= self.bytes.len) return null;
        const byte = self.bytes[self.pos];
        if (byte != 0xFF) {
            self.pos += 1;
            return byte;
        }
        var after = self.pos + 1;
        while (after < self.bytes.len and self.bytes[after] == 0xFF) after += 1;
        if (after >= self.bytes.len or self.bytes[after] != 0) return null;
        self.pos = after + 1;
        return 0xFF;
    }

    fn exhausted(self: *const Bits) bool {
        return self.padding > self.count;
    }

    fn symbol(self: *Bits, table: *const Huffman) error{BadData}!u8 {
        if (self.count < 16) self.fill();
        const window: u32 = @as(u16, @truncate(self.buffer >> @intCast(self.count - 16)));
        const entry = table.fast[window >> (16 - fast_bits)];
        if (entry != 0) {
            self.count -= entry >> 8;
            return @truncate(entry);
        }
        for (fast_bits + 1..17) |length| {
            if (window >= table.limit[length]) continue;
            self.count -= @intCast(length);
            const code: i32 = @intCast(window >> @intCast(16 - length));
            return table.symbols[@intCast(code + table.offset[length])];
        }
        return error.BadData;
    }

    /// `count` raw bits, at most 16.
    fn take(self: *Bits, count: u5) u32 {
        if (count == 0) return 0;
        if (self.count < count) self.fill();
        self.count -= count;
        const mask = (@as(u32, 1) << count) - 1;
        return @as(u32, @truncate(self.buffer >> @intCast(self.count))) & mask;
    }

    /// `size` bits as the signed value they stand for (T.81 F.2.2.1 EXTEND).
    fn signed(self: *Bits, size: u4) i32 {
        if (size == 0) return 0;
        const value: i32 = @intCast(self.take(size));
        const half = @as(i32, 1) << (size - 1);
        return if (value < half) value - 2 * half + 1 else value;
    }

    /// Skip to the restart marker that must come now, and past it.
    fn restart(self: *Bits, expected: u8) error{ BadData, Truncated }!void {
        self.buffer = 0;
        self.count = 0;
        self.padding = 0;
        while (true) {
            while (self.nextByte()) |_| {}
            if (self.pos >= self.bytes.len) return error.Truncated;
            // `nextByte` stopped on a 0xFF that is not stuffed.
            while (self.pos < self.bytes.len and self.bytes[self.pos] == 0xFF) self.pos += 1;
            if (self.pos >= self.bytes.len) return error.Truncated;
            const code = self.bytes[self.pos];
            if (code == marker.eoi) return error.Truncated;
            if (code != marker.rst0 + expected) return error.BadData;
            self.pos += 1;
            return;
        }
    }
};

// ─── The frame ─────────────────────────────────────────────────────────────

const Coding = enum { sequential, progressive };

const Component = struct {
    id: u8,
    /// Sampling factors, 1 to 4.
    across: u32,
    down: u32,
    quant_index: u2,
    /// Size in samples.
    width: u32 = 0,
    height: u32 = 0,
    /// Blocks that hold samples: what a scan of this component alone codes.
    blocks_x: u32 = 0,
    blocks_y: u32 = 0,
    /// Blocks stored, padded to whole MCUs: what a scan of several codes.
    stored_x: u32 = 0,
    stored_y: u32 = 0,
    /// `stored_x * 8` by `stored_y * 8`.
    samples: []u8 = &.{},
    /// Progressive only: the coefficients, until every scan is in.
    coefficients: [][64]i16 = &.{},
    /// The quantisation table as it was at the component's first scan, in
    /// row-major order.
    quant: [64]i32 = @splat(0),
    scanned: bool = false,
    visits: u32 = 0,
    dc: i32 = 0,

    fn stride(self: *const Component) usize {
        return @as(usize, self.stored_x) * 8;
    }

    fn row(self: *const Component, y: u32) []const u8 {
        return self.samples[y * self.stride() ..][0..self.width];
    }
};

const Frame = struct {
    coding: Coding,
    width: u32,
    height: u32,
    components: [3]Component = undefined,
    count: usize = 0,
    /// The largest sampling factors.
    across: u32 = 1,
    down: u32 = 1,
    mcus_x: u32 = 0,
    mcus_y: u32 = 0,

    fn all(self: *Frame) []Component {
        return self.components[0..self.count];
    }

    fn deinit(self: *Frame, allocator: Allocator) void {
        for (self.all()) |*component| {
            allocator.free(component.samples);
            allocator.free(component.coefficients);
        }
        self.* = undefined;
    }
};

/// The size and coding a file's header names.
pub const Info = struct {
    width: u32,
    height: u32,
    /// 1 for greyscale, 3 for colour.
    components: u8,
    progressive: bool,
};

/// Read the header only: what the frame claims, with nothing decoded.
pub fn readInfo(bytes: []const u8) DecodeError!Info {
    if (!isJpeg(bytes)) return error.NotJpeg;
    var markers = Markers{ .bytes = bytes, .pos = 2 };
    while (try markers.next()) |segment| {
        if (!isFrame(segment.code)) continue;
        const frame = try parseFrame(segment);
        return .{
            .width = frame.width,
            .height = frame.height,
            .components = @intCast(frame.count),
            .progressive = frame.coding == .progressive,
        };
    }
    return error.Truncated;
}

/// Whether `code` is a start-of-frame marker of any kind.
fn isFrame(code: u8) bool {
    return code >= marker.sof0 and code <= marker.sof15 and code != marker.dht and code != marker.dac;
}

/// A start-of-frame segment, its component sizes worked out.
fn parseFrame(segment: Segment) DecodeError!Frame {
    const coding: Coding = switch (segment.code) {
        marker.sof0, marker.sof0 + 1 => .sequential,
        marker.sof2 => .progressive,
        else => return error.Unsupported,
    };
    const data = segment.data;
    if (data.len < 6) return error.BadMarker;
    if (data[0] == 12) return error.TwelveBit;
    if (data[0] != 8) return error.Unsupported;
    var frame = Frame{
        .coding = coding,
        .height = std.mem.readInt(u16, data[1..3], .big),
        .width = std.mem.readInt(u16, data[3..5], .big),
    };
    if (frame.width == 0) return error.BadMarker;
    // A height of 0 means "a DNL marker says it after the first scan".
    if (frame.height == 0) return error.Unsupported;
    switch (data[5]) {
        1, 3 => frame.count = data[5],
        4 => return error.Cmyk,
        else => return error.Unsupported,
    }
    if (data.len != 6 + 3 * frame.count) return error.BadMarker;
    for (frame.all(), 0..) |*component, index| {
        const fields = data[6 + 3 * index ..][0..3];
        component.* = .{
            .id = fields[0],
            .across = fields[1] >> 4,
            .down = fields[1] & 15,
            .quant_index = std.math.cast(u2, fields[2]) orelse return error.BadMarker,
        };
        if (component.across < 1 or component.across > 4 or component.down < 1 or component.down > 4) return error.BadMarker;
        for (frame.components[0..index]) |earlier| {
            if (earlier.id == component.id) return error.BadMarker;
        }
        // One component is never interleaved, so its factors mean nothing.
        if (frame.count == 1) {
            component.across = 1;
            component.down = 1;
        }
        frame.across = @max(frame.across, component.across);
        frame.down = @max(frame.down, component.down);
    }
    frame.mcus_x = divCeil(frame.width, 8 * frame.across);
    frame.mcus_y = divCeil(frame.height, 8 * frame.down);
    for (frame.all()) |*component| {
        component.width = divCeil(frame.width * component.across, frame.across);
        component.height = divCeil(frame.height * component.down, frame.down);
        component.blocks_x = divCeil(component.width, 8);
        component.blocks_y = divCeil(component.height, 8);
        component.stored_x = frame.mcus_x * component.across;
        component.stored_y = frame.mcus_y * component.down;
    }
    return frame;
}

fn divCeil(value: u32, by: u32) u32 {
    return (value + by - 1) / by;
}

// ─── The decoder ───────────────────────────────────────────────────────────

const Decoder = struct {
    allocator: Allocator,
    bytes: []const u8,
    frame: ?Frame = null,
    /// In the order they are sent, like the file.
    quant: [4]?[64]u16 = @splat(null),
    dc_tables: [4]?Huffman = @splat(null),
    ac_tables: [4]?Huffman = @splat(null),
    /// MCUs between two restart markers, 0 for none.
    restart_interval: u32 = 0,
    jfif: bool = false,
    /// The Adobe segment's transform: 0 says the components are RGB.
    adobe_transform: ?u8 = null,

    fn startFrame(self: *Decoder, segment: Segment) DecodeError!void {
        if (self.frame != null) return error.BadMarker;
        var frame = try parseFrame(segment);
        const pixels = @as(u64, frame.width) * frame.height;
        if (pixels * 4 > png.max_pixel_bytes) return error.TooLarge;
        var blocks: u64 = 0;
        for (frame.all()) |component| blocks += @as(u64, component.blocks_x) * component.blocks_y;
        const bits: u64 = switch (frame.coding) {
            .sequential => blocks * min_bits_per_block.sequential,
            .progressive => blocks * min_bits_per_block.progressive,
        };
        if (bits / 8 > self.bytes.len) return error.Truncated;
        // From here the frame's `deinit` frees whatever was allocated.
        self.frame = frame;
        for (self.frame.?.all()) |*component| {
            const stored = @as(u64, component.stored_x) * component.stored_y;
            // The coefficients are the larger of the two buffers.
            if (stored * @sizeOf([64]i16) > png.max_pixel_bytes) return error.TooLarge;
            switch (frame.coding) {
                .sequential => component.samples = try self.allocator.alloc(u8, @intCast(stored * 64)),
                .progressive => {
                    component.coefficients = try self.allocator.alloc([64]i16, @intCast(stored));
                    @memset(std.mem.sliceAsBytes(component.coefficients), 0);
                },
            }
        }
    }

    fn readQuant(self: *Decoder, data: []const u8) DecodeError!void {
        var pos: usize = 0;
        while (pos < data.len) {
            const wide = switch (data[pos] >> 4) {
                0 => false,
                1 => true,
                else => return error.BadMarker,
            };
            const index = std.math.cast(u2, data[pos] & 15) orelse return error.BadMarker;
            pos += 1;
            const size: usize = if (wide) 128 else 64;
            if (!span.fits(usize, pos, size, data.len)) return error.BadMarker;
            var table: [64]u16 = undefined;
            for (&table, 0..) |*value, k| {
                value.* = if (wide) std.mem.readInt(u16, data[pos + 2 * k ..][0..2], .big) else data[pos + k];
            }
            self.quant[index] = table;
            pos += size;
        }
    }

    fn readHuffman(self: *Decoder, data: []const u8) DecodeError!void {
        var pos: usize = 0;
        while (pos < data.len) {
            if (!span.fits(usize, pos, 17, data.len)) return error.BadMarker;
            const class = data[pos] >> 4;
            const index = std.math.cast(u2, data[pos] & 15) orelse return error.BadMarker;
            const counts = data[pos + 1 ..][0..16];
            pos += 17;
            var total: usize = 0;
            for (counts) |count| total += count;
            if (total > 256 or !span.fits(usize, pos, total, data.len)) return error.BadMarker;
            const symbols = data[pos..][0..total];
            pos += total;
            switch (class) {
                0 => {
                    // A DC symbol is a size in bits.
                    for (symbols) |symbol| if (symbol > 15) return error.BadMarker;
                    self.dc_tables[index] = try Huffman.build(counts, symbols);
                },
                1 => self.ac_tables[index] = try Huffman.build(counts, symbols),
                else => return error.BadMarker,
            }
        }
    }

    /// Decode the scan whose header is `data` and whose bits start at `pos`.
    /// Answers where the next marker can be looked for.
    fn readScan(self: *Decoder, data: []const u8, pos: usize) DecodeError!usize {
        const frame = if (self.frame) |*frame| frame else return error.BadMarker;
        if (data.len < 1) return error.BadMarker;
        const count: usize = data[0];
        if (count < 1 or count > frame.count or data.len != 4 + 2 * count) return error.BadMarker;
        const selection = data[1 + 2 * count ..][0..3];
        var scan = Scan{
            .bits = .{ .bytes = self.bytes, .pos = pos },
            .first = selection[0],
            .last = selection[1],
            .previous_shift = selection[2] >> 4,
            .shift = @intCast(selection[2] & 15),
        };
        const kind: Scan.Kind = switch (frame.coding) {
            // The selection of a sequential scan is fixed, and files that
            // write it wrong are read all the same.
            .sequential => .sequential,
            .progressive => blk: {
                if (scan.last > 63 or scan.first > scan.last or scan.shift > 13) return error.BadData;
                if (scan.previous_shift != 0 and scan.previous_shift != @as(u8, scan.shift) + 1) return error.BadData;
                if (scan.first == 0) {
                    if (scan.last != 0) return error.BadData;
                    break :blk if (scan.previous_shift == 0) .dc_first else .dc_refine;
                }
                if (count != 1) return error.BadData;
                break :blk if (scan.previous_shift == 0) .ac_first else .ac_refine;
            },
        };
        for (0..count) |nth| {
            const fields = data[1 + 2 * nth ..][0..2];
            const index = for (frame.all(), 0..) |component, index| {
                if (component.id == fields[0]) break index;
            } else return error.BadMarker;
            const component = &frame.components[index];
            for (scan.parts[0..nth]) |part| if (part.component == component) return error.BadMarker;
            const dc = std.math.cast(u2, fields[1] >> 4) orelse return error.BadMarker;
            const ac = std.math.cast(u2, fields[1] & 15) orelse return error.BadMarker;
            const part = &scan.parts[nth];
            part.* = .{ .component = component };
            if (kind == .sequential or kind == .dc_first) {
                part.dc = if (self.dc_tables[dc]) |*table| table else return error.BadMarker;
            }
            if (kind == .sequential or kind == .ac_first or kind == .ac_refine) {
                part.ac = if (self.ac_tables[ac]) |*table| table else return error.BadMarker;
            }
            if (component.scanned and kind == .sequential) return error.BadMarker;
            if (!component.scanned) {
                const table = self.quant[component.quant_index] orelse return error.BadMarker;
                for (table, natural_order) |value, at| component.quant[at] = value;
                component.scanned = true;
            }
            if (kind != .sequential) component.visits += @as(u32, scan.last - scan.first) + 1;
            if (component.visits > max_coefficient_visits) return error.BadData;
        }
        scan.count = count;
        switch (kind) {
            inline else => |comptime_kind| try scan.run(comptime_kind, frame, self.restart_interval),
        }
        return scan.bits.pos;
    }

    /// Every scan is in: turn a progressive file's coefficients into samples.
    fn finishCoefficients(self: *Decoder) DecodeError!void {
        for (self.frame.?.all()) |*component| {
            if (component.coefficients.len == 0) continue;
            component.samples = try self.allocator.alloc(u8, component.coefficients.len * 64);
            const stride = component.stride();
            for (component.coefficients, 0..) |*coefficients, index| {
                var block: [64]i32 = undefined;
                var ac: i16 = 0;
                for (&block, coefficients, component.quant) |*out, value, quant| out.* = @as(i32, value) *% quant;
                for (coefficients[1..]) |value| ac |= value;
                const at = (index / component.stored_x) * stride * 8 + (index % component.stored_x) * 8;
                writeBlock(&block, ac != 0, component.samples[at..], stride);
            }
            self.allocator.free(component.coefficients);
            component.coefficients = &.{};
        }
    }

    /// Whether the three components are red, green and blue already, decided
    /// as libjpeg does: JFIF is always YCbCr, then Adobe's word, then names.
    fn isRgb(self: *Decoder) bool {
        if (self.jfif) return false;
        if (self.adobe_transform) |transform| return transform == 0;
        const components = self.frame.?.all();
        return components[0].id == 'R' and components[1].id == 'G' and components[2].id == 'B';
    }
};

/// Decode a JPEG file image into RGBA8 (alpha 255). Caller owns the result
/// (`Image.deinit`).
pub fn decode(allocator: Allocator, bytes: []const u8) DecodeError!Image {
    if (!isJpeg(bytes)) return error.NotJpeg;
    // The tables are some 10 KiB, more than a loader thread's stack should
    // carry through the scan's calls.
    const decoder = try allocator.create(Decoder);
    defer allocator.destroy(decoder);
    decoder.* = .{ .allocator = allocator, .bytes = bytes };
    defer if (decoder.frame) |*frame| frame.deinit(allocator);

    var markers = Markers{ .bytes = bytes, .pos = 2 };
    var ended = false;
    while (try markers.next()) |segment| switch (segment.code) {
        marker.eoi => {
            ended = true;
            break;
        },
        marker.soi => return error.BadMarker,
        marker.dqt => try decoder.readQuant(segment.data),
        marker.dht => try decoder.readHuffman(segment.data),
        marker.dri => {
            if (segment.data.len != 2) return error.BadMarker;
            decoder.restart_interval = std.mem.readInt(u16, segment.data[0..2], .big);
        },
        marker.sos => markers.pos = try decoder.readScan(segment.data, markers.pos),
        marker.dnl => return error.Unsupported,
        marker.app0 => {
            if (std.mem.startsWith(u8, segment.data, "JFIF\x00")) decoder.jfif = true;
        },
        marker.app14 => {
            if (segment.data.len >= 12 and std.mem.startsWith(u8, segment.data, "Adobe")) decoder.adobe_transform = segment.data[11];
        },
        else => if (isFrame(segment.code)) try decoder.startFrame(segment),
    };
    const frame = if (decoder.frame) |*frame| frame else return error.Truncated;
    for (frame.all()) |component| if (!component.scanned) return error.Truncated;
    // A sequential picture is complete once every component had its scan, so
    // a missing end marker is forgiven. A progressive one may have lost
    // refinements, and nothing else tells.
    if (!ended and frame.coding == .progressive) return error.Truncated;
    try decoder.finishCoefficients();
    return toRgba(allocator, frame, frame.count == 3 and decoder.isRgb());
}

// ─── Scans ─────────────────────────────────────────────────────────────────

const Scan = struct {
    bits: Bits,
    /// Progressive: the band of coefficients, and the bit they start from.
    first: u8,
    last: u8,
    previous_shift: u8,
    shift: u4,
    parts: [3]Part = undefined,
    count: usize = 0,
    /// Progressive: how many blocks still have nothing more in this band.
    empty_run: u32 = 0,

    const Kind = enum { sequential, dc_first, dc_refine, ac_first, ac_refine };

    const Part = struct {
        component: *Component,
        dc: ?*const Huffman = null,
        ac: ?*const Huffman = null,
    };

    fn run(self: *Scan, comptime kind: Kind, frame: *const Frame, restart_interval: u32) DecodeError!void {
        // One component alone is coded block by block, without the padding
        // that fills an MCU.
        const alone = self.count == 1;
        const mcus_x = if (alone) self.parts[0].component.blocks_x else frame.mcus_x;
        const mcus_y = if (alone) self.parts[0].component.blocks_y else frame.mcus_y;
        self.resetPredictions();
        var until_restart = restart_interval;
        var next_restart: u8 = 0;
        for (0..mcus_y) |y| {
            for (0..mcus_x) |x| {
                if (restart_interval != 0) {
                    if (until_restart == 0) {
                        try self.bits.restart(next_restart);
                        next_restart = (next_restart + 1) % 8;
                        until_restart = restart_interval;
                        self.resetPredictions();
                    }
                    until_restart -= 1;
                }
                if (alone) {
                    try self.block(kind, &self.parts[0], x, y);
                } else for (self.parts[0..self.count]) |*part| {
                    const component = part.component;
                    for (0..component.down) |down| {
                        for (0..component.across) |across| {
                            try self.block(kind, part, x * component.across + across, y * component.down + down);
                        }
                    }
                }
                if (self.bits.exhausted()) return error.Truncated;
            }
        }
    }

    fn resetPredictions(self: *Scan) void {
        for (self.parts[0..self.count]) |part| part.component.dc = 0;
        self.empty_run = 0;
    }

    fn block(self: *Scan, comptime kind: Kind, part: *const Part, x: usize, y: usize) DecodeError!void {
        const component = part.component;
        if (kind == .sequential) {
            const stride = component.stride();
            return self.sequential(part, component.samples[y * stride * 8 + x * 8 ..], stride);
        }
        const coefficients = &component.coefficients[y * component.stored_x + x];
        switch (kind) {
            .sequential => comptime unreachable,
            .dc_first => {
                component.dc +%= self.bits.signed(@intCast(try self.bits.symbol(part.dc.?)));
                coefficients[0] = @truncate(component.dc << self.shift);
            },
            .dc_refine => if (self.bits.take(1) != 0) {
                coefficients[0] |= @as(i16, 1) << self.shift;
            },
            .ac_first => try self.acFirst(part.ac.?, coefficients),
            .ac_refine => try self.acRefine(part.ac.?, coefficients),
        }
    }

    /// One whole block of a sequential file, straight to samples.
    fn sequential(self: *Scan, part: *const Part, out: []u8, stride: usize) DecodeError!void {
        const component = part.component;
        var coefficients: [64]i32 = @splat(0);
        component.dc +%= self.bits.signed(@intCast(try self.bits.symbol(part.dc.?)));
        coefficients[0] = component.dc *% component.quant[0];
        var has_ac = false;
        var k: usize = 1;
        while (k < 64) : (k += 1) {
            const symbol = try self.bits.symbol(part.ac.?);
            const size: u4 = @truncate(symbol);
            const zeros = symbol >> 4;
            if (size == 0) {
                if (zeros != 15) break;
                k += 15;
                continue;
            }
            k += zeros;
            if (k > 63) return error.BadData;
            const at = natural_order[k];
            coefficients[at] = self.bits.signed(size) *% component.quant[at];
            has_ac = true;
        }
        writeBlock(&coefficients, has_ac, out, stride);
    }

    /// The first scan of a band (T.81 G.1.2.2).
    fn acFirst(self: *Scan, table: *const Huffman, coefficients: *[64]i16) DecodeError!void {
        if (self.empty_run > 0) {
            self.empty_run -= 1;
            return;
        }
        var k: usize = self.first;
        while (k <= self.last) : (k += 1) {
            const symbol = try self.bits.symbol(table);
            const size: u4 = @truncate(symbol);
            const zeros: u4 = @truncate(symbol >> 4);
            if (size == 0) {
                if (zeros != 15) {
                    // This block and the next `empty_run` have no more.
                    self.empty_run = (@as(u32, 1) << zeros) - 1 + self.bits.take(zeros);
                    break;
                }
                k += 15;
                continue;
            }
            k += zeros;
            if (k > self.last) return error.BadData;
            coefficients[natural_order[k]] = @truncate(self.bits.signed(size) << self.shift);
        }
    }

    /// One more bit for a band already sent (T.81 G.1.2.3): a correction bit
    /// for every coefficient that is not zero, and new ones of size 1.
    fn acRefine(self: *Scan, table: *const Huffman, coefficients: *[64]i16) DecodeError!void {
        const bit = @as(i16, 1) << self.shift;
        var k: usize = self.first;
        if (self.empty_run == 0) {
            while (k <= self.last) : (k += 1) {
                const symbol = try self.bits.symbol(table);
                var zeros: u4 = @truncate(symbol >> 4);
                var fresh: i16 = 0;
                switch (symbol & 15) {
                    0 => if (zeros != 15) {
                        self.empty_run = (@as(u32, 1) << zeros) + self.bits.take(zeros);
                        break;
                    },
                    1 => fresh = if (self.bits.take(1) != 0) bit else -bit,
                    else => return error.BadData,
                }
                // Past `zeros` coefficients that are still zero, correcting
                // the others on the way, to the one `fresh` belongs to.
                while (k <= self.last) : (k += 1) {
                    const coefficient = &coefficients[natural_order[k]];
                    if (coefficient.* != 0) {
                        self.correct(coefficient, bit);
                    } else {
                        if (zeros == 0) break;
                        zeros -= 1;
                    }
                }
                if (fresh != 0) {
                    if (k > self.last) return error.BadData;
                    coefficients[natural_order[k]] = fresh;
                }
            }
        }
        if (self.empty_run > 0) {
            while (k <= self.last) : (k += 1) {
                const coefficient = &coefficients[natural_order[k]];
                if (coefficient.* != 0) self.correct(coefficient, bit);
            }
            self.empty_run -= 1;
        }
    }

    fn correct(self: *Scan, coefficient: *i16, bit: i16) void {
        if (self.bits.take(1) == 0 or coefficient.* & bit != 0) return;
        coefficient.* = if (coefficient.* > 0) coefficient.* +% bit else coefficient.* -% bit;
    }
};

// ─── Samples ───────────────────────────────────────────────────────────────

const Lanes = @Vector(8, i32);

/// The inverse transform of one dequantised block, written to 8 x 8 samples.
fn writeBlock(coefficients: *const [64]i32, has_ac: bool, out: []u8, stride: usize) void {
    if (!has_ac) {
        // Flat: what both passes come to when only the average is there.
        const value = clampSample(((coefficients[0] +% 4) >> 3) +% 128);
        for (0..8) |y| @memset(out[y * stride ..][0..8], value);
        return;
    }
    var rows: [8]Lanes = undefined;
    for (&rows, 0..) |*row, y| row.* = coefficients[y * 8 ..][0..8].*;
    inversePass(&rows, constant_bits - pass_bits);
    transpose(&rows);
    inversePass(&rows, constant_bits + pass_bits + 3);
    transpose(&rows);
    for (rows, 0..) |row, y| {
        const clamped = @min(@max(row +% @as(Lanes, @splat(128)), @as(Lanes, @splat(0))), @as(Lanes, @splat(255)));
        out[y * stride ..][0..8].* = @as(@Vector(8, u8), @intCast(clamped));
    }
}

fn clampSample(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, 255));
}

/// Fraction bits of the transform's constants, and the extra ones kept
/// between its two passes.
const constant_bits = 13;
const pass_bits = 2;

fn fixed(comptime value: comptime_float) Lanes {
    return @splat(@intFromFloat(@round(value * (1 << constant_bits))));
}

/// Eight one-dimensional inverse DCTs at once, one per lane, over `v[0..8]`
/// (Loeffler, Ligtenberg and Moschytz, 1989: 12 multiplications), each result
/// rounded and shifted down by `shift`. Wraps on a hostile file's values.
fn inversePass(v: *[8]Lanes, comptime shift: u5) void {
    // Even part.
    const even = (v[2] +% v[6]) *% fixed(0.541196100);
    const even_low = even -% v[6] *% fixed(1.847759065);
    const even_high = even +% v[2] *% fixed(0.765366865);
    const scale: @Vector(8, u5) = @splat(constant_bits);
    const sum = (v[0] +% v[4]) << scale;
    const difference = (v[0] -% v[4]) << scale;
    const a0 = sum +% even_high;
    const a3 = sum -% even_high;
    const a1 = difference +% even_low;
    const a2 = difference -% even_low;
    // Odd part.
    const turn = (v[7] +% v[3] +% v[5] +% v[1]) *% fixed(1.175875602);
    const z1 = (v[7] +% v[1]) *% fixed(-0.899976223);
    const z2 = (v[5] +% v[3]) *% fixed(-2.562915447);
    const z3 = (v[7] +% v[3]) *% fixed(-1.961570560) +% turn;
    const z4 = (v[5] +% v[1]) *% fixed(-0.390180644) +% turn;
    const b3 = v[7] *% fixed(0.298631336) +% z1 +% z3;
    const b2 = v[5] *% fixed(2.053119869) +% z2 +% z4;
    const b1 = v[3] *% fixed(3.072711026) +% z2 +% z3;
    const b0 = v[1] *% fixed(1.501321110) +% z1 +% z4;

    const half: Lanes = @splat(@as(i32, 1) << (shift - 1));
    const down: @Vector(8, u5) = @splat(shift);
    v[0] = (a0 +% b0 +% half) >> down;
    v[7] = (a0 -% b0 +% half) >> down;
    v[1] = (a1 +% b1 +% half) >> down;
    v[6] = (a1 -% b1 +% half) >> down;
    v[2] = (a2 +% b2 +% half) >> down;
    v[5] = (a2 -% b2 +% half) >> down;
    v[3] = (a3 +% b3 +% half) >> down;
    v[4] = (a3 -% b3 +% half) >> down;
}

fn transpose(v: *[8]Lanes) void {
    const low = [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 };
    const high = [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 };
    const even = [8]i32{ 0, -1, 2, -3, 4, -5, 6, -7 };
    const odd = [8]i32{ 1, -2, 3, -4, 5, -6, 7, -8 };
    const pair_even = [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 };
    const pair_odd = [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 };
    var a: [8]Lanes = undefined;
    for (0..4) |n| {
        a[2 * n] = @shuffle(i32, v[2 * n], v[2 * n + 1], even);
        a[2 * n + 1] = @shuffle(i32, v[2 * n], v[2 * n + 1], odd);
    }
    var b: [8]Lanes = undefined;
    for ([_]usize{ 0, 1, 4, 5 }) |n| {
        b[n] = @shuffle(i32, a[n], a[n + 2], pair_even);
        b[n + 2] = @shuffle(i32, a[n], a[n + 2], pair_odd);
    }
    for (0..4) |n| {
        v[n] = @shuffle(i32, b[n], b[n + 4], low);
        v[n + 4] = @shuffle(i32, b[n], b[n + 4], high);
    }
}

// ─── To RGBA ───────────────────────────────────────────────────────────────

fn toRgba(allocator: Allocator, frame: *Frame, is_rgb: bool) DecodeError!Image {
    const width: usize = frame.width;
    // Fits: `startFrame` held `width * height * 4` to `max_pixel_bytes`.
    const rgba = try allocator.alloc(u8, width * frame.height * 4);
    errdefer allocator.free(rgba);
    // One full-width row for each component that has fewer samples.
    const scratch = try allocator.alloc(u8, width * frame.count);
    defer allocator.free(scratch);
    for (0..frame.height) |y| {
        const out = rgba[y * width * 4 ..][0 .. width * 4];
        var rows: [3][]const u8 = undefined;
        for (frame.all(), 0..) |*component, index| {
            rows[index] = fullRow(frame, component, @intCast(y), scratch[index * width ..][0..width]);
        }
        if (frame.count == 1) {
            for (rows[0], 0..) |value, x| out[x * 4 ..][0..4].* = .{ value, value, value, 255 };
        } else if (is_rgb) {
            for (rows[0], rows[1], rows[2], 0..) |r, g, b, x| out[x * 4 ..][0..4].* = .{ r, g, b, 255 };
        } else {
            convertRow(rows, out);
        }
    }
    return .{ .width = frame.width, .height = frame.height, .rgba = rgba };
}

/// YCbCr to RGB (JFIF's BT.601, full range) in 16-bit fixed point.
fn convertRow(rows: [3][]const u8, out: []u8) void {
    const half = 1 << 15;
    for (rows[0], rows[1], rows[2], 0..) |luma, blue, red, x| {
        const y: i32 = luma;
        const cb = @as(i32, blue) - 128;
        const cr = @as(i32, red) - 128;
        out[x * 4 ..][0..4].* = .{
            clampSample(y + ((91881 * cr + half) >> 16)),
            clampSample(y + ((-22554 * cb - 46802 * cr + half) >> 16)),
            clampSample(y + ((116130 * cb + half) >> 16)),
            255,
        };
    }
}

/// Row `y` of the picture from one component, brought to full width: its own
/// samples when it has them all, else `out` filled. Halved chroma goes through
/// the triangle filter (three parts the nearer sample, one the farther), which
/// is what keeps a coloured edge from showing 2 x 2 steps.
fn fullRow(frame: *const Frame, component: *const Component, y: u32, out: []u8) []const u8 {
    const same_x = component.across == frame.across;
    const same_y = component.down == frame.down;
    const half_x = component.across * 2 == frame.across;
    const half_y = component.down * 2 == frame.down;
    if (same_x and same_y) return component.row(y);
    // The filter needs a middle: a chroma row of one or two is repeated.
    const smooth_x = half_x and component.width > 2;
    if (half_y and (same_x or smooth_x)) {
        const near = component.row(y / 2);
        const far = component.row(if (y % 2 == 0) (y / 2) -| 1 else @min(y / 2 + 1, component.height - 1));
        if (same_x) {
            const bias: u32 = if (y % 2 == 0) 1 else 2;
            for (out, near, far) |*value, a, b| value.* = @intCast((@as(u32, a) * 3 + b + bias) >> 2);
        } else {
            smoothRow(near, far, 8, 7, out);
        }
        return out;
    }
    if (smooth_x and same_y) {
        const row = component.row(y);
        smoothRow(row, row, 4, 8, out);
        return out;
    }
    const row = component.row(y * component.down / frame.down);
    for (out, 0..) |*value, x| value.* = row[x * component.across / frame.across];
    return out;
}

/// Twice as many samples across, from the nearer row and the farther one.
/// With the two the same row it is the one-dimensional filter. `even` and
/// `odd` are added before the shift by 4 and differ so that the rounding does
/// not brighten the picture: they are libjpeg's.
fn smoothRow(near: []const u8, far: []const u8, comptime even: u32, comptime odd: u32, out: []u8) void {
    const last = near.len - 1;
    var before: u32 = undefined;
    var here: u32 = @as(u32, near[0]) * 3 + far[0];
    for (0..near.len) |x| {
        const after: u32 = if (x < last) @as(u32, near[x + 1]) * 3 + far[x + 1] else here;
        if (x == 0) before = here;
        out[2 * x] = @intCast((here * 3 + before + even) >> 4);
        if (2 * x + 1 < out.len) out[2 * x + 1] = @intCast((here * 3 + after + odd) >> 4);
        before = here;
        here = after;
    }
}

// ─── Orientation ───────────────────────────────────────────────────────────

/// The EXIF orientation a camera wrote: 1 for upright, 3 upside down, 6 and 8
/// a quarter turn, the even ones mirrored. 1 when there is none or it cannot
/// be read. `decode` does not apply it.
pub fn orientation(bytes: []const u8) u8 {
    if (!isJpeg(bytes)) return 1;
    var markers = Markers{ .bytes = bytes, .pos = 2 };
    while (markers.next() catch null) |segment| switch (segment.code) {
        marker.app1 => if (exifOrientation(segment.data)) |value| return value,
        marker.sos, marker.eoi => return 1,
        else => {},
    };
    return 1;
}

fn exifOrientation(segment: []const u8) ?u8 {
    const head = "Exif\x00\x00";
    if (!std.mem.startsWith(u8, segment, head)) return null;
    const tiff = segment[head.len..];
    if (tiff.len < 8) return null;
    const endian: std.builtin.Endian = if (std.mem.startsWith(u8, tiff, "II")) .little else if (std.mem.startsWith(u8, tiff, "MM")) .big else return null;
    const directory: usize = std.mem.readInt(u32, tiff[4..8], endian);
    if (!span.fits(usize, directory, 2, tiff.len)) return null;
    const entries = std.mem.readInt(u16, tiff[directory..][0..2], endian);
    var at = directory + 2;
    for (0..entries) |_| {
        if (!span.fits(usize, at, 12, tiff.len)) return null;
        const entry = tiff[at..][0..12];
        at += 12;
        if (std.mem.readInt(u16, entry[0..2], endian) != 0x0112) continue;
        const value = std.mem.readInt(u16, entry[8..10], endian);
        return if (value >= 1 and value <= 8) @intCast(value) else null;
    }
    return null;
}

test {
    _ = @import("jpeg_tests.zig");
    _ = @import("jpeg_wasm32_tests.zig");
}
