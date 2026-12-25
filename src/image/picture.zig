//! **A picture file of any format the engine reads**: PNG (`png.zig`) and
//! JPEG (`jpeg.zig`), told apart by their first bytes. Everything that takes a
//! texture goes through here (`assets/decode.zig`, the importer, `zigame
//! check`, thumbnails), so a door that opens for one opens for the other.
//!
//! The content decides, never the extension: asset sites serve JPEGs named
//! `.png`, and a glTF's `mimeType` is often wrong.
const std = @import("std");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");

pub const Image = png.Image;

pub const Format = enum {
    png,
    jpeg,

    /// As a person writes it.
    pub fn name(self: Format) []const u8 {
        return switch (self) {
            .png => "PNG",
            .jpeg => "JPEG",
        };
    }
};

/// The extensions a picture may have in a project, lower case.
pub const extensions = [_][]const u8{ ".png", ".jpg", ".jpeg" };

/// `extensions` for a sentence: "expected ...".
pub const extensions_text = ".png, .jpg or .jpeg";

/// Whether `path` has a picture's extension (any case).
pub fn isPicturePath(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    for (extensions) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

pub const DecodeError = error{
    /// Neither a PNG nor a JPEG, by its first bytes.
    UnknownFormat,
} || png.DecodeError || jpeg.DecodeError;

/// The format `bytes` begin like, or null.
pub fn formatOf(bytes: []const u8) ?Format {
    if (std.mem.startsWith(u8, bytes, &png.signature)) return .png;
    if (jpeg.isJpeg(bytes)) return .jpeg;
    return null;
}

/// How wide and how high a picture file says it is. Its head is read and
/// nothing is decoded, so a picture too large to open can still be told so.
pub fn sizeOf(bytes: []const u8) DecodeError![2]u32 {
    switch (formatOf(bytes) orelse return error.UnknownFormat) {
        .png => {
            var chunks = try png.ChunkIterator.init(bytes);
            const head = (try chunks.next()) orelse return error.BadChunk;
            if (!std.mem.eql(u8, &head.kind, "IHDR") or head.data.len != 13) return error.BadChunk;
            return .{ std.mem.readInt(u32, head.data[0..4], .big), std.mem.readInt(u32, head.data[4..8], .big) };
        },
        .jpeg => {
            const info = try jpeg.readInfo(bytes);
            return .{ info.width, info.height };
        },
    }
}

/// Decode a picture file image into RGBA8. Caller owns the result
/// (`Image.deinit`).
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Image {
    return switch (formatOf(bytes) orelse return error.UnknownFormat) {
        .png => png.decode(allocator, bytes),
        .jpeg => jpeg.decode(allocator, bytes),
    };
}

/// Why `decode` refused `bytes`, for a message: what the file is and, where
/// one exists, what to save it as instead. Reads after "x.jpg: " and after
/// "x.jpg is ".
pub fn explain(bytes: []const u8, err: DecodeError) []const u8 {
    const format = formatOf(bytes) orelse return "not a PNG or JPEG file";
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.TooLarge => "larger than the engine decodes",
        error.Cmyk => "a CMYK JPEG, made for print; save it as RGB",
        error.TwelveBit => "a 12-bit JPEG; save it as an ordinary 8-bit one",
        error.Truncated => "a JPEG that is cut short: the file ends before the picture does",
        error.Unsupported => switch (format) {
            .png => "a PNG that is not plain 8-bit (a palette, 16-bit or interlaced one); save it as 8-bit RGB or RGBA",
            .jpeg => "a JPEG coding the engine does not read (arithmetic, lossless or hierarchical); save it as an ordinary JPEG",
        },
        else => switch (format) {
            .png => "a damaged PNG",
            .jpeg => "a damaged JPEG",
        },
    };
}

test {
    _ = @import("picture_tests.zig");
}
