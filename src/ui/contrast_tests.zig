//! How well words stand out: `src/ui/contrast.zig`.
const std = @import("std");
const contrast = @import("contrast.zig");
const theme_mod = @import("theme.zig");

const testing = std.testing;

test "ui.contrast: the ratios are the ones the rules for readable pages give" {
    const black = theme_mod.parseHex("#000000").?;
    const white = theme_mod.parseHex("#ffffff").?;
    try testing.expectApproxEqAbs(@as(f32, 21), contrast.ratio(black, white), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1), contrast.ratio(white, white), 0.001);
    // The lightest grey that may carry common words on white, and one too light.
    try testing.expectApproxEqAbs(@as(f32, 4.54), contrast.ratio(theme_mod.parseHex("#767676").?, white), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 4.48), contrast.ratio(white, theme_mod.parseHex("#777777").?), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 8.59), contrast.ratio(theme_mod.parseHex("#0000ff").?, white), 0.01);
}

test "ui.contrast: what shows through counts, and the readable one of two is taken" {
    const half = theme_mod.parseHex("#ffffff80").?;
    const grey = contrast.laid(half, theme_mod.parseHex("#000000").?);
    try testing.expectApproxEqAbs(@as(f32, 0.502), grey[0], 0.001);
    try testing.expectEqual(@as(f32, 1), grey[3]);
    const dark = try theme_mod.fromJson("{\"background\":\"#0c0e14\",\"text\":\"#e9edf6\",\"accent\":\"#e0a63a\"}");
    try testing.expectEqualStrings("background", contrast.readable(&dark, "accent", "text", "background"));
    const blue = try theme_mod.fromJson("{\"background\":\"#0c0e14\",\"text\":\"#ffffff\",\"accent\":\"#1b3fae\"}");
    try testing.expectEqualStrings("text", contrast.readable(&blue, "accent", "text", "background"));
}

test "ui.contrast: what is behind words is made darker under light ones and lighter under dark ones, by as little as it takes" {
    const yellow = theme_mod.parseHex("#ffe666").?;
    const light = theme_mod.parseHex("#eceff6").?;
    const darker = contrast.awayFrom(yellow, light, 2.5);
    try testing.expect(contrast.ratio(light, darker) >= 2.5 and contrast.ratio(light, darker) < 2.7);
    try testing.expect(darker[0] > darker[1] and darker[1] > darker[2]);
    const lighter = contrast.awayFrom(theme_mod.parseHex("#30384a").?, theme_mod.parseHex("#101010").?, 4.5);
    try testing.expect(contrast.ratio(lighter, theme_mod.parseHex("#101010").?) >= 4.5);
    // One that will do is left as it is.
    try testing.expectEqual(yellow, contrast.awayFrom(yellow, theme_mod.parseHex("#101010").?, 4.5));
}
