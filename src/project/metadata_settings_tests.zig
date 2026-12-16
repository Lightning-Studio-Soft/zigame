const std = @import("std");
const manifest = @import("manifest.zig");
const allocator = std.testing.allocator;

test "project metadata icon decoder bounds allocation and rejects a second image header" {
    const png = @import("../image/png.zig");
    const icon = @import("icon.zig");
    const pixels: [16 * 16 * 4]u8 = @splat(255);
    const bytes = try png.encodeRgba(allocator, 16, 16, &pixels);
    defer allocator.free(bytes);
    var decoded = try icon.decode(allocator, bytes);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.rgba);
    const duplicate = try std.mem.concat(allocator, u8, &.{ bytes[0..33], bytes[8..33], bytes[33..] });
    defer allocator.free(duplicate);
    try std.testing.expectError(error.InvalidIconImage, icon.decode(allocator, duplicate));
    std.mem.writeInt(u32, bytes[16..20], 8192, .big);
    std.mem.writeInt(u32, bytes[20..24], 8192, .big);
    std.mem.writeInt(u32, bytes[29..33], std.hash.Crc32.hash(bytes[12..29]), .big);
    try std.testing.expectError(error.InvalidIconSize, icon.decode(allocator, bytes));
}

test "a refused icon is described in words a person can act on, not an error name" {
    // Found by the Phase 15 Linux run (2026-09-25): ImageMagick's default
    // 16-bit PNG was refused as `icon: InvalidIconImage`, and the CLI added "a
    // field name or value does not match the component" — neither said what
    // was wrong with the picture.
    const icon = @import("icon.zig");
    const png = @import("../image/png.zig");
    const pixels: [16 * 64 * 4]u8 = @splat(255);
    const rectangle = try png.encodeRgba(allocator, 16, 64, &pixels);
    defer allocator.free(rectangle);
    const cases = [_]struct { bytes: []const u8, words: []const u8 }{
        .{ .bytes = "not an image", .words = "8-bit" },
        .{ .bytes = rectangle, .words = "square" },
    };
    for (cases) |case| {
        const err = if (icon.decode(allocator, case.bytes)) |decoded| {
            var image = decoded;
            image.deinit(allocator);
            return error.IconAccepted;
        } else |err| err;
        const text = icon.describe(err);
        try std.testing.expect(std.mem.indexOf(u8, text, case.words) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "InvalidIcon") == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, icon.describe(error.IconReadFailed), "cannot be read") != null);
    try std.testing.expect(std.mem.indexOf(u8, icon.describe(error.InvalidIconPath), "assets/") != null);
}

test "project metadata defaults and authored fields survive a manifest round trip" {
    var empty = try manifest.parse(allocator, "{\"name\":\"Game\"}");
    defer empty.deinit();
    const defaults = try empty.value.metadataSettings();
    try std.testing.expectEqualStrings("0.0.0", defaults.version);
    try std.testing.expectEqualStrings("", defaults.author);
    try std.testing.expectEqualStrings("", defaults.icon);
    var authored = try manifest.parse(allocator,
        \\{"name":"Game","version":"1.2.3-beta.2+build.4","author":"Érick & Studio","icon":"assets/icons/moon.png"}
    );
    defer authored.deinit();
    const encoded = try manifest.encode(allocator, authored.value);
    defer allocator.free(encoded);
    var reopened = try manifest.parse(allocator, encoded);
    defer reopened.deinit();
    try std.testing.expectEqualDeep(try authored.value.metadataSettings(), try reopened.value.metadataSettings());
    try std.testing.expectEqualStrings("Érick & Studio", reopened.value.author.?);
    try std.testing.expectEqualStrings("assets/icons/moon.png", reopened.value.icon.?);
}

test "project metadata keeps supported dotted versions and empty version defaults" {
    for ([_][]const u8{ "", "1", "1.2", "1.2.3.4", "1.0-rc.2", "1.0+release-4" }) |version| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Game\",\"version\":\"{s}\"}}", .{version});
        defer allocator.free(json);
        var parsed = try manifest.parse(allocator, json);
        defer parsed.deinit();
        const value = try parsed.value.metadataSettings();
        try std.testing.expectEqualStrings(if (version.len == 0) "0.0.0" else version, value.version);
    }
}

test "project metadata rejects malformed versions and unsafe icon paths before opening" {
    for ([_][]const u8{
        "\"version\":4",
        "\"version\":\"1..2\"",
        "\"version\":\"1.2/next\"",
        "\"version\":\"1.0-\"",
        "\"version\":\"1.0+\"",
        "\"version\":\"18446744073709551616\"",
        "\"author\":\"bad\\u0000name\"",
        "\"icon\":\"../outside.png\"",
        "\"icon\":\"assets/../outside.png\"",
        "\"icon\":\"assets/drive:icon.png\"",
        "\"icon\":\"assets/icon.jpg\"",
        "\"icon\":\"C:/icon.png\"",
        "\"icon\":\"assets/icon.png#part\"",
    }) |fields| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Game\",{s}}}", .{fields});
        defer allocator.free(json);
        if (manifest.parse(allocator, json)) |parsed| {
            parsed.deinit();
            std.debug.print("invalid metadata accepted: {s}\n", .{json});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}
