//! The faces a web build ships (`faces.zig`): the three the page loads, each a TrueType font,
//! and each the one dvui draws the native screens with.
const std = @import("std");
const faces = @import("faces.zig");
const web = @import("../package/web.zig");

test "the web build's faces are the three zigame-ui.js loads, each a TrueType file" {
    try std.testing.expectEqual(web.font_files.len, faces.files.len);
    for (faces.files, web.font_files) |file, name| {
        try std.testing.expectEqualStrings(name, file.name);
        // A TrueType file starts with the sfnt version 1.0.
        try std.testing.expect(file.bytes.len > 10_000);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0, 0 }, file.bytes[0..4]);
    }
    // Regular, bold and mono are three different faces.
    try std.testing.expect(!std.mem.eql(u8, faces.files[0].bytes, faces.files[1].bytes));
    try std.testing.expect(!std.mem.eql(u8, faces.files[0].bytes, faces.files[2].bytes));
}
