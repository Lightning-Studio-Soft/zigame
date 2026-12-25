//! **A baked sheet as a file** (docs/EFFECTS.md -> "Baking a sheet"): one
//! picture that holds how smoke is lit from six sides, how solid it is and how
//! hot (`six_way.zig`).
//!
//! - `<name>.six.jpg`: three pictures one below the other, no colour in any of
//!   them but numbers: right, above, behind; left, below, front; solid, hot.
//!   A twentieth of the memory it takes on the card.
//! - `<name>.six.png`: two pictures with an alpha, right, above, behind and
//!   solid; left, below, front and hot. Exact, and several times as large.
const std = @import("std");
const bake = @import("bake.zig");
const png = @import("../image/png.zig");
const jpeg_encode = @import("../image/jpeg_encode.zig");
const picture = @import("../image/picture.zig");

const Allocator = std.mem.Allocator;

pub const small_ending = ".six.jpg";
pub const exact_ending = ".six.png";

/// What a JPEG leaves in an empty pixel is no smoke.
const noise = 4;
const quality = 88;

/// Whether `path` names a baked sheet.
pub fn isSheet(path: []const u8) bool {
    return std.mem.endsWith(u8, path, small_ending) or std.mem.endsWith(u8, path, exact_ending);
}

pub const EncodeError = error{ OutOfMemory, BadSize };

/// `sheet` as the file called `path`. The caller frees it.
pub fn encode(allocator: Allocator, path: []const u8, sheet: *const bake.Sheet) EncodeError![]u8 {
    if (std.mem.endsWith(u8, path, exact_ending)) return png.encodeRgba(allocator, sheet.width, sheet.height, sheet.rgba) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadSize,
    };
    const half = sheet.rgba.len / 2;
    const three = try allocator.alloc(u8, half * 3);
    defer allocator.free(three);
    @memcpy(three[0 .. half * 2], sheet.rgba);
    for (0..half / 4) |pixel| {
        three[half * 2 + pixel * 4 ..][0..4].* = .{ sheet.first()[pixel * 4 + 3], sheet.second()[pixel * 4 + 3], 0, 255 };
    }
    for (0..half / 2) |pixel| three[pixel * 4 + 3] = 255;
    return jpeg_encode.encodeChannels(allocator, sheet.width, sheet.height / 2 * 3, three, quality) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadSize,
    };
}

/// The two layers a sheet is drawn from.
pub const Layers = struct {
    width: u32,
    height: u32,
    /// Right, above, behind, solid; left, below, front, hot.
    each: [2][]u8,
    hot: bool,

    pub fn deinit(self: *Layers, allocator: Allocator) void {
        for (&self.each) |layer| allocator.free(layer);
        self.* = undefined;
    }
};

pub const DecodeError = picture.DecodeError || error{ OutOfMemory, BadSheet };

/// How many pictures, one below the other, the file of a sheet is.
pub fn partsOf(file: []const u8) u32 {
    return if (picture.formatOf(file) == .png) 2 else 3;
}

/// The layers of a file `encode` wrote.
pub fn decode(allocator: Allocator, file: []const u8) DecodeError!Layers {
    const parts = partsOf(file);
    const exact = parts == 2;
    var image = try picture.decode(allocator, file);
    defer image.deinit(allocator);
    if (image.width == 0 or image.height == 0 or image.height % parts != 0) return error.BadSheet;
    const high = image.height / parts;
    const size = @as(usize, image.width) * high * 4;
    const first = try allocator.dupe(u8, image.rgba[0..size]);
    errdefer allocator.free(first);
    const second = try allocator.dupe(u8, image.rgba[size..][0..size]);
    var out: Layers = .{ .width = image.width, .height = high, .each = .{ first, second }, .hot = false };
    if (!exact) {
        const third = image.rgba[size * 2 ..][0..size];
        for (0..size / 4) |pixel| {
            first[pixel * 4 + 3] = quiet(third[pixel * 4]);
            second[pixel * 4 + 3] = quiet(third[pixel * 4 + 1]);
        }
    }
    for (0..size / 4) |pixel| out.hot = out.hot or second[pixel * 4 + 3] > 12;
    return out;
}

fn quiet(value: u8) u8 {
    return @intCast(@as(u32, value -| noise) * 255 / (255 - noise));
}

test "effects: a baked sheet comes back from its file, small or exact" {
    const testing = std.testing;
    const side = 32;
    var rgba: [side * side * 2 * 4]u8 = undefined;
    for (0..side * side) |pixel| {
        const across: u8 = @intCast(pixel % side);
        const down: u8 = @intCast(pixel / side);
        // Empty on the left, solid and hot on the right.
        const solid: u8 = if (across < 8) 0 else (across - 8) * 10;
        rgba[pixel * 4 ..][0..4].* = .{ 40 + across * 4, 60 + down * 4, 90, solid };
        rgba[(side * side + pixel) * 4 ..][0..4].* = .{ 120 - across, 30, 70 + down, if (across > 20) 200 else 0 };
    }
    const sheet: bake.Sheet = .{ .width = side, .height = side * 2, .rgba = &rgba, .burning = &.{}, .hot = true, .filled = 1 };
    for ([_][]const u8{ "a.six.jpg", "a.six.png" }, [_]i32{ 14, 0 }) |path, most| {
        try testing.expect(isSheet(path));
        const file = try encode(testing.allocator, path, &sheet);
        defer testing.allocator.free(file);
        var back = try decode(testing.allocator, file);
        defer back.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, side), back.height);
        try testing.expect(back.hot);
        for (0..side * side * 4) |byte| for (back.each, [_][]const u8{ sheet.first(), sheet.second() }) |layer, wanted| {
            try testing.expect(@abs(@as(i32, layer[byte]) - wanted[byte]) <= most + @as(i32, if (byte % 4 == 3 and most > 0) 12 else 0));
        };
        // What was empty is empty, or every puff would have a grey square.
        for (0..side) |down| try testing.expectEqual(@as(u8, 0), back.each[0][(down * side + 2) * 4 + 3]);
    }
    try testing.expect(!isSheet("assets/smoke.png"));
    try testing.expectError(error.BadSheet, decode(testing.allocator, @embedFile("../image/fixtures/" ++ one_by_one)));
}

const one_by_one = "one-pixel.png";
