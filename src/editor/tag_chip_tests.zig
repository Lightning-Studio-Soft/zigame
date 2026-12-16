//! The chip colours are theme-safe: every palette colour's chip clears the
//! body-text contrast bar in the editor's theme, and a person's own colour that
//! would not is inked in the theme's primary text instead (`tag_chip.zig`).
const std = @import("std");
const ds = @import("dvui_ds");
const tag_chip = @import("tag_chip.zig");
const tag_colors = @import("../project/tag_colors.zig");

const expect = std.testing.expect;

test "tag chip: every palette colour's word reads at 4.5:1 or better on its own chip, with the tonal ink" {
    const theme = ds.tokens.current;
    for (tag_colors.palette) |swatch| {
        const colors = tag_chip.tagColors(swatch.rgb);
        const ratio = ds.contrastRatio(colors.ink, colors.fill);
        if (ratio < tag_chip.min_contrast) {
            std.debug.print("{s}: {d:.2}:1\n", .{ swatch.name, ratio });
            return error.ChipUnreadable;
        }
        // The palette is one lightness family, so none of them needs the
        // fallback: the chip keeps the colour's own ink.
        try expect(!std.meta.eql(colors.ink, theme.text_primary));
        // …and the chip is a tint, not the raw colour and not the background.
        try expect(!std.meta.eql(colors.fill, tag_chip.colorOf(swatch.rgb)));
        try expect(!std.meta.eql(colors.fill, theme.surface_0));
    }
}

test "tag chip: a custom colour whose tonal ink would not read is inked in the theme's primary text" {
    const theme = ds.tokens.current;
    for ([_][]const u8{ "#000000", "#202020", "#1a0033", "#003300" }) |text| {
        const rgb = tag_colors.parseColor(text).?;
        const colors = tag_chip.tagColors(rgb);
        try expect(std.meta.eql(colors.ink, theme.text_primary));
        try expect(ds.contrastRatio(colors.ink, colors.fill) >= tag_chip.min_contrast);
    }
    // A light custom colour keeps its own ink, and still reads.
    const pale = tag_chip.tagColors(tag_colors.parseColor("#c0c0c0").?);
    try expect(ds.contrastRatio(pale.ink, pale.fill) >= tag_chip.min_contrast);
}

test "tag chip: the neutral layer chip reads too, and every swatch has its own tag" {
    const colors = tag_chip.layerColors();
    try expect(ds.contrastRatio(colors.ink, colors.fill) >= tag_chip.min_contrast);
    try expect(tag_chip.swatch_tags.len == tag_colors.palette.len);
    for (tag_chip.swatch_tags, tag_colors.palette) |tag, swatch| {
        try expect(std.mem.endsWith(u8, tag, swatch.name));
    }
}

test "tag chip: the pill sits on whole physical pixels in a tree row at 100 and 175 percent" {
    // The row is 28 logical px; the pill is centred in it. Its top edge must
    // land on a whole physical pixel at both scales, which is why it is 20
    // and not the 24 a pill usually is (3.5 physical px down at 175 %).
    for ([_]f32{ 1, 1.75 }) |scale| {
        const offset = (tag_chip.target_height - tag_chip.pill_height) / 2 * scale;
        try expect(@round(offset) == offset);
        const height = tag_chip.pill_height * scale;
        try expect(@round(height) == height);
    }
    try expect(tag_chip.target_height >= 24 and tag_chip.min_width >= 24);
}
