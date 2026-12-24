const std = @import("std");
const fonts_mod = @import("fonts.zig");
const bundled = @import("../project/bundled_fonts.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn projectFont(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "Broken")) return "not a font at all";
    const font = bundled.find(name) orelse return null;
    return if (font.ttf.len == 0) null else font.ttf;
}

test "a widget's font name is the engine's face, the project's, or the engine's again" {
    if (!bundled.carried) return error.SkipZigTest;
    var fonts = fonts_mod.Fonts.init(allocator, projectFont);
    defer fonts.deinit();
    const sans = fonts.find("", false);
    try expectEqual(sans, fonts.find("sans", false));
    try expectEqual(sans, fonts.find("Nobody's Font", false));
    try expectEqual(sans, fonts.find("Broken", false));
    try expect(fonts.find("", true).width("Sword", 40) != sans.width("Sword", 40));
    try expect(fonts.find("mono", false).width("ii", 40) != sans.width("ii", 40));

    const bebas = fonts.find("Bebas Neue", false);
    try expect(bebas.width("Sword", 40) < sans.width("Sword", 40));
    // Read once: the next widget gets the same face, bold or not.
    try expectEqual(bebas, fonts.find("Bebas Neue", true));
    try expectEqual(@as(usize, 2), fonts.faces.count());
}
