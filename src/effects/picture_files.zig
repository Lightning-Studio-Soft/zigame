//! **The picture files an effect names** (docs/EFFECTS.md -> "Built-in
//! pictures"): how large one may be, and opening it. The card's pictures and
//! `zigame check` both open one here, so what the check lets pass is drawn.
const std = @import("std");
const picture = @import("../image/picture.zig");
const six_file = @import("six_file.zig");

const Allocator = std.mem.Allocator;

/// Pixels a side of the largest place there is for a picture on the card:
/// more of a file is read, made smaller and never seen.
pub const shown_side = 1024;
/// A picture with more pixels a side is not opened: it takes a gigabyte and
/// ten seconds, to show 1024 of them.
pub const most_side = 8192;
/// A longer file is not read.
pub const most_bytes = 32 << 20;

pub const Error = picture.DecodeError || six_file.DecodeError || error{PictureTooLarge};

/// Pixels a side, by the file's head alone. Of a baked sheet, those of one of
/// the pictures it is made of.
pub fn sideOf(file: []const u8, is_sheet: bool) picture.DecodeError!u32 {
    const size = try picture.sizeOf(file);
    return @max(size[0], if (is_sheet) size[1] / six_file.partsOf(file) else size[1]);
}

/// Open a picture. The caller frees it.
pub fn open(allocator: Allocator, file: []const u8) Error!picture.Image {
    if (try sideOf(file, false) > most_side) return error.PictureTooLarge;
    return picture.decode(allocator, file);
}

/// Open a baked sheet. The caller frees it.
pub fn openSheet(allocator: Allocator, file: []const u8) Error!six_file.Layers {
    if (try sideOf(file, true) > most_side) return error.PictureTooLarge;
    return six_file.decode(allocator, file);
}

/// What is wrong with a picture that will not open, after "x.png is ".
pub fn explain(file: []const u8, err: Error) []const u8 {
    return switch (err) {
        error.PictureTooLarge => std.fmt.comptimePrint("more than {d} pixels a side", .{most_side}),
        error.BadSheet => "no sheet that was baked here (`zigame effect <project> bake` writes one)",
        else => |other| picture.explain(file, other),
    };
}

test {
    _ = @import("picture_files_tests.zig");
}
