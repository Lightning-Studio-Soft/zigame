//! **The pictures an FBX or an OBJ names, as ones a `.glb` can hold**
//! (docs/ASSETS.md → "FBX and OBJ"). A PNG and a JPEG go through as they are.
//! A TGA and a BMP, which older kits ship, are written again as PNG. Anything
//! else (DDS, PSD, TIFF, ...) is named, not guessed at.
//!
//! Core layer: no GPU, no C. The bytes are a stranger's: every length is held
//! to what the file has (`util/span.zig`), and no picture is larger than
//! `max_pixels`.
const std = @import("std");
const png = @import("../image/png.zig");
const span = @import("../util/span.zig");

const Allocator = std.mem.Allocator;

/// The most pixels a picture may have: 8192 x 8192.
pub const max_pixels: u64 = 8192 * 8192;

pub const Picture = struct {
    mime: []const u8,
    /// With its dot, for the file name it is kept under.
    extension: []const u8,
    /// The input itself, or a new allocation for one written again.
    bytes: []const u8,
};

pub const Outcome = union(enum) {
    picture: Picture,
    /// Why it can't be carried, completing "<name>: ..." (static text).
    refused: []const u8,
};

/// `bytes` as a picture a `.glb` holds. `name` decides only a TGA, which has
/// no signature.
pub fn prepare(allocator: Allocator, name: []const u8, bytes: []const u8) error{OutOfMemory}!Outcome {
    if (std.mem.startsWith(u8, bytes, &png.signature)) {
        if (pngProblem(bytes)) |why| return .{ .refused = why };
        return .{ .picture = .{ .mime = "image/png", .extension = ".png", .bytes = bytes } };
    }
    if (std.mem.startsWith(u8, bytes, &.{ 0xff, 0xd8, 0xff })) {
        return .{ .picture = .{ .mime = "image/jpeg", .extension = ".jpg", .bytes = bytes } };
    }
    const known = [_]struct { start: []const u8, why: []const u8 }{
        .{ .start = "DDS ", .why = "a DDS texture, which isn't read; save it as PNG" },
        .{ .start = "8BPS", .why = "a Photoshop file, which isn't read; save it as PNG" },
        .{ .start = "II*\x00", .why = "a TIFF picture, which isn't read; save it as PNG" },
        .{ .start = "MM\x00*", .why = "a TIFF picture, which isn't read; save it as PNG" },
        .{ .start = "GIF8", .why = "a GIF picture, which isn't read; save it as PNG" },
        .{ .start = "RIFF", .why = "a WebP picture, which isn't read; save it as PNG" },
        .{ .start = "\x76\x2f\x31\x01", .why = "an OpenEXR picture, which isn't read; save it as PNG" },
    };
    for (known) |row| {
        if (std.mem.startsWith(u8, bytes, row.start)) return .{ .refused = row.why };
    }
    const decoded: ?png.Image = if (std.mem.startsWith(u8, bytes, "BM"))
        decodeBmp(allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => return .{ .refused = "a BMP of a kind that isn't read; save it as PNG" },
        }
    else if (std.ascii.eqlIgnoreCase(std.fs.path.extension(name), ".tga"))
        decodeTga(allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => return .{ .refused = "a TGA that can't be read; save it as PNG" },
        }
    else
        null;
    var image = decoded orelse return .{ .refused = "not a picture zigame reads (PNG, JPEG, TGA or BMP)" };
    defer image.deinit(allocator);
    const encoded = png.encodeRgba(allocator, image.width, image.height, image.rgba) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSize, error.WriteFailed => return .{ .refused = "a picture that couldn't be written as PNG" },
    };
    return .{ .picture = .{ .mime = "image/png", .extension = ".png", .bytes = encoded } };
}

/// Why the engine's PNG reader won't take this one, from its header alone
/// (`png.decode` reads 8-bit grey, grey and alpha, RGB and RGBA); null when it
/// will.
fn pngProblem(bytes: []const u8) ?[]const u8 {
    // The signature, then IHDR: length, name, width, height, depth, colour.
    if (bytes.len < 29) return "a PNG cut short";
    if (bytes[28] != 0) return "an interlaced PNG, which isn't read; save it without interlacing";
    if (bytes[25] == 3) return "a palette (indexed) PNG, which isn't read; save it as RGB or RGBA";
    if (bytes[24] != 8) return "a PNG with a depth other than 8 bits, which isn't read; save it as 8-bit";
    return null;
}

const DecodeError = error{ OutOfMemory, Unsupported };

fn allocImage(allocator: Allocator, width: u32, height: u32) DecodeError!png.Image {
    if (width == 0 or height == 0) return error.Unsupported;
    const pixels = @as(u64, width) * height;
    if (pixels > max_pixels) return error.Unsupported;
    const rgba = try allocator.alloc(u8, @intCast(pixels * 4));
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// One TGA or BMP colour of `size` bytes (blue first) as RGBA.
fn colorOf(raw: []const u8) [4]u8 {
    return switch (raw.len) {
        1 => .{ raw[0], raw[0], raw[0], 255 },
        2 => blk: {
            const packed_color = std.mem.readInt(u16, raw[0..2], .little);
            break :blk .{ expand5(packed_color >> 10), expand5(packed_color >> 5), expand5(packed_color), 255 };
        },
        3 => .{ raw[2], raw[1], raw[0], 255 },
        else => .{ raw[2], raw[1], raw[0], raw[3] },
    };
}

fn expand5(value: u16) u8 {
    const five: u16 = value & 31;
    return @intCast((five << 3) | (five >> 2));
}

/// A 32-bit picture whose alpha is zero everywhere was saved by a tool that
/// left the byte unused: it is opaque.
fn fillUnusedAlpha(rgba: []u8) void {
    var at: usize = 3;
    while (at < rgba.len) : (at += 4) {
        if (rgba[at] != 0) return;
    }
    at = 3;
    while (at < rgba.len) : (at += 4) rgba[at] = 255;
}

/// Truevision TGA: true colour, grey and colour-mapped, plain or run-length.
pub fn decodeTga(allocator: Allocator, bytes: []const u8) DecodeError!png.Image {
    if (bytes.len < 18) return error.Unsupported;
    const kind = bytes[2];
    const mapped = kind == 1 or kind == 9;
    const grey = kind == 3 or kind == 11;
    const runs = kind >= 9;
    if (!mapped and !grey and kind != 2 and kind != 10) return error.Unsupported;

    const depth = bytes[16];
    const pixel_bytes: usize = switch (depth) {
        8 => 1,
        15, 16 => 2,
        24 => 3,
        32 => 4,
        else => return error.Unsupported,
    };
    if (mapped and pixel_bytes != 1) return error.Unsupported;
    if (!mapped and !grey and pixel_bytes == 1) return error.Unsupported;
    if (grey and pixel_bytes > 2) return error.Unsupported;

    var at: usize = 18;
    if (!span.fits(usize, at, bytes[0], bytes.len)) return error.Unsupported;
    at += bytes[0];

    // The colour map: present when byte 1 says so, read only by a mapped one.
    var map: []const u8 = &.{};
    var map_entry: usize = 0;
    const map_first = std.mem.readInt(u16, bytes[3..5], .little);
    if (bytes[1] == 1) {
        map_entry = switch (bytes[7]) {
            15, 16 => 2,
            24 => 3,
            32 => 4,
            else => return error.Unsupported,
        };
        const length = @as(usize, std.mem.readInt(u16, bytes[5..7], .little)) * map_entry;
        if (!span.fits(usize, at, length, bytes.len)) return error.Unsupported;
        map = bytes[at..][0..length];
        at += length;
    }
    if (mapped and map.len == 0) return error.Unsupported;

    const width = std.mem.readInt(u16, bytes[12..14], .little);
    const height = std.mem.readInt(u16, bytes[14..16], .little);
    // The least the file must hold for a picture this size, checked before the memory is
    // asked for: every pixel, or a run's byte and its colour for each 128 of them.
    const pixels = @as(usize, width) * height;
    if (pixels > max_pixels) return error.Unsupported;
    const least = if (runs) pixels / 128 * (1 + pixel_bytes) else pixels * pixel_bytes;
    if (!span.fits(usize, at, least, bytes.len)) return error.Unsupported;
    var image = try allocImage(allocator, width, height);
    errdefer image.deinit(allocator);

    const total = image.rgba.len / 4;
    const from_right = bytes[17] & 0x10 != 0;
    const from_top = bytes[17] & 0x20 != 0;
    var pixel: usize = 0;
    var repeat: usize = 0;
    var literal: usize = 0;
    var color: [4]u8 = .{ 0, 0, 0, 255 };
    while (pixel < total) : (pixel += 1) {
        if (repeat > 0) {
            repeat -= 1;
        } else {
            if (runs and literal == 0) {
                if (at >= bytes.len) return error.Unsupported;
                const packet = bytes[at];
                at += 1;
                if (packet & 0x80 != 0) repeat = packet & 0x7f else literal = @as(usize, packet) + 1;
            }
            if (literal > 0) literal -= 1;
            if (!span.fits(usize, at, pixel_bytes, bytes.len)) return error.Unsupported;
            const raw = bytes[at..][0..pixel_bytes];
            at += pixel_bytes;
            if (mapped) {
                const index = std.math.sub(usize, raw[0], map_first) catch return error.Unsupported;
                if (index >= map.len / map_entry) return error.Unsupported;
                color = colorOf(map[index * map_entry ..][0..map_entry]);
            } else if (grey) {
                color = .{ raw[0], raw[0], raw[0], if (pixel_bytes == 2) raw[1] else 255 };
            } else {
                color = colorOf(raw);
            }
        }
        const column = pixel % width;
        const row = pixel / width;
        const x = if (from_right) width - 1 - column else column;
        const y = if (from_top) row else height - 1 - row;
        image.rgba[(y * width + x) * 4 ..][0..4].* = color;
    }
    fillUnusedAlpha(image.rgba);
    return image;
}

/// Windows BMP: 24- and 32-bit, and 8-bit with a palette, uncompressed.
pub fn decodeBmp(allocator: Allocator, bytes: []const u8) DecodeError!png.Image {
    if (bytes.len < 54) return error.Unsupported;
    const pixels_at: usize = std.mem.readInt(u32, bytes[10..14], .little);
    const header: usize = std.mem.readInt(u32, bytes[14..18], .little);
    if (header < 40) return error.Unsupported;
    const width_raw = std.mem.readInt(i32, bytes[18..22], .little);
    const height_raw = std.mem.readInt(i32, bytes[22..26], .little);
    if (width_raw <= 0 or height_raw == 0 or height_raw == std.math.minInt(i32)) return error.Unsupported;
    const depth = std.mem.readInt(u16, bytes[28..30], .little);
    const compression = std.mem.readInt(u32, bytes[30..34], .little);
    // 3 is "bit fields": the usual blue, green, red, alpha order is taken.
    if (compression != 0 and !(compression == 3 and depth == 32)) return error.Unsupported;
    const pixel_bytes: usize = switch (depth) {
        8 => 1,
        24 => 3,
        32 => 4,
        else => return error.Unsupported,
    };

    var palette: []const u8 = &.{};
    if (depth == 8) {
        const used = std.mem.readInt(u32, bytes[46..50], .little);
        const count: usize = if (used == 0 or used > 256) 256 else used;
        const start = std.math.add(usize, 14, header) catch return error.Unsupported;
        if (!span.fits(usize, start, count * 4, bytes.len)) return error.Unsupported;
        palette = bytes[start..][0 .. count * 4];
    }

    const width: u32 = @intCast(width_raw);
    const height: u32 = @abs(height_raw);
    if (@as(u64, width) * height > max_pixels) return error.Unsupported;
    const stride = (@as(usize, width) * pixel_bytes + 3) / 4 * 4;
    const wanted = std.math.mul(usize, stride, height) catch return error.Unsupported;
    if (!span.fits(usize, pixels_at, wanted, bytes.len)) return error.Unsupported;

    const image = try allocImage(allocator, width, height);
    for (0..height) |row| {
        const line = bytes[pixels_at + row * stride ..][0..stride];
        const y = if (height_raw < 0) row else height - 1 - row;
        for (0..width) |x| {
            const raw = line[x * pixel_bytes ..][0..pixel_bytes];
            var color: [4]u8 = undefined;
            if (depth == 8) {
                const index = @as(usize, raw[0]) * 4;
                color = if (index + 4 <= palette.len) .{ palette[index + 2], palette[index + 1], palette[index], 255 } else .{ 0, 0, 0, 255 };
            } else {
                color = colorOf(raw);
            }
            image.rgba[(y * width + x) * 4 ..][0..4].* = color;
        }
    }
    fillUnusedAlpha(image.rgba);
    return image;
}

/// Whether some pixel of a PNG or a picture written again is see-through.
pub fn hasAlpha(allocator: Allocator, picture: Picture) error{OutOfMemory}!bool {
    if (!std.mem.eql(u8, picture.mime, "image/png")) return false;
    if (picture.bytes.len < 26 or (picture.bytes[25] != 4 and picture.bytes[25] != 6)) return false;
    var image = png.decode(allocator, picture.bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer image.deinit(allocator);
    var at: usize = 3;
    while (at < image.rgba.len) : (at += 4) {
        if (image.rgba[at] < 250) return true;
    }
    return false;
}

test {
    _ = @import("fbx_textures_tests.zig");
}
