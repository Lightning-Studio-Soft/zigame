const std = @import("std");
const theme_mod = @import("theme.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a hex colour round-trips through the eight-digit spelling" {
    const parsed = theme_mod.parseHex("#528df1").?;
    try expectEqual(@as(f32, 0x52) / 255.0, parsed[0]);
    try expectEqual(@as(f32, 1), parsed[3]);
    var buffer: [10]u8 = undefined;
    try expectEqualStrings("#528df1ff", theme_mod.formatHex(parsed, &buffer));
    // Eight digits carry the alpha.
    const half = theme_mod.parseHex("#00000080").?;
    try expectEqual(@as(f32, 0x80) / 255.0, half[3]);
    // Anything else is not a colour.
    try expect(theme_mod.parseHex("accent") == null);
    try expect(theme_mod.parseHex("#12345") == null);
    try expect(theme_mod.parseHex("#zzzzzz") == null);
}

test "a widget's colour field is a role, a literal, none, or the fallback" {
    const theme = theme_mod.default();
    try expectEqual(theme.accent, theme.color("accent", "surface"));
    try expectEqual(theme.surface, theme.color("", "surface"));
    try expectEqual(theme.text, theme.color("#eceff6ff", "surface"));
    // `none` is transparent, which is what stops a background being drawn.
    try expectEqual(@as(f32, 0), theme.color("none", "surface")[3]);
    // A typo is VISIBLE (the text colour), never invisible.
    try expectEqual(theme.text, theme.color("acccent", "surface"));
}

test "the three presets parse, and differ where they say they do" {
    try expectEqual(@as(usize, 3), theme_mod.presets.len);
    const clean = try theme_mod.fromJson(theme_mod.preset("clean").?.json);
    const pixel = try theme_mod.fromJson(theme_mod.preset("pixel").?.json);
    const rounded = try theme_mod.fromJson(theme_mod.preset("rounded").?.json);
    try expectEqual(@as(f32, 8), clean.radius);
    try expectEqual(@as(f32, 0), pixel.radius);
    try expectEqual(@as(f32, 20), rounded.radius);
    try expectEqualStrings("mono", pixel.getFont());
    // `rounded` is the light one: its background is brighter than its text.
    try expect(rounded.background[0] > rounded.text[0]);
    try expect(clean.background[0] < clean.text[0]);
    try expect(theme_mod.preset("neon") == null);
}

test "a project.json with no theme gets clean, and one key overrides only itself" {
    const bare = try theme_mod.fromManifestJson(std.testing.allocator, "{\"name\":\"x\"}");
    try expectEqual(@as(f32, 8), bare.radius);

    const tweaked = try theme_mod.fromManifestJson(std.testing.allocator,
        \\{"name":"x","theme":{"accent":"#ff0000ff","radius":2}}
    );
    try expectEqual(@as(f32, 2), tweaked.radius);
    try expectEqual(@as(f32, 1), tweaked.accent[0]);
    // …and everything it did not name is still clean's.
    try expectEqual(@as(f32, 28), tweaked.text_md);
}

test "a theme writes as one object and reads back the same" {
    var theme = theme_mod.default();
    theme.accent = .{ 1, 0, 0, 1 };
    theme.radius = 3;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try theme_mod.writeJson(&theme, &out.writer);
    const again = try theme_mod.fromJson(out.written());
    try expectEqual(theme.accent, again.accent);
    try expectEqual(theme.radius, again.radius);
    try expectEqual(theme.button_height, again.button_height);
}

test "a font name with a quote or a backslash writes as JSON and reads back the same" {
    // `set_theme` takes any string, and the written object becomes
    // `project.json`'s `theme` key: a bare `"{s}"` broke the file.
    var theme = theme_mod.default();
    theme.setFont("My \"Bold\" C:\\Fonts\\face");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try theme_mod.writeJson(&theme, &out.writer);
    const again = try theme_mod.fromJson(out.written());
    try expectEqualStrings("My \"Bold\" C:\\Fonts\\face", again.getFont());
}

test "a widget's own -1 radius and 0 text size take the theme's" {
    const theme = theme_mod.default();
    try expectEqual(theme.radius, theme.radiusOf(-1));
    try expectEqual(@as(f32, 0), theme.radiusOf(0));
    try expectEqual(theme.text_md, theme.textSizeOf(0));
    try expectEqual(@as(f32, 40), theme.textSizeOf(40));
    try expectEqual(theme.padding, theme.paddingOf(-1));
}

// ─── Styles: a look a widget names (docs/UI.md -> "Styles and glow") ───────

test "a theme's styles parse, merge by name, and keep the built-in ones" {
    const theme = try theme_mod.fromManifestJson(std.testing.allocator,
        \\{"theme":{"styles":{
        \\  "neon":{"font":"Monoton","size":72,"color":"#ff3fb4","weight":"bold","outline":2,
        \\          "outline_color":"#2a0030","shadow":1,"glow":18,"glow_color":"accent","glow_strength":1.5},
        \\  "card":{"image":"assets/ui/card.png","image_slice":24,"glow":10},
        \\  "title":{"glow":12}}}}
    );
    const neon = theme.style("neon").?;
    try expectEqualStrings("Monoton", neon.getFont());
    try expectEqual(@as(f32, 72), neon.size);
    try expectEqualStrings("#ff3fb4", neon.getColor());
    try expect(neon.bold);
    try expectEqual(@as(f32, 2), neon.outline);
    try expectEqualStrings("#2a0030", neon.getOutlineColor());
    try expectEqual(@as(f32, 1), neon.shadow);
    try expectEqual(@as(f32, 18), neon.glow);
    try expectEqualStrings("accent", neon.getGlowColor());
    try expectEqual(@as(f32, 1.5), neon.glow_strength);
    const card = theme.style("card").?;
    try expectEqualStrings("assets/ui/card.png", card.getImage());
    try expectEqual(@as(f32, 24), card.image_slice);
    // A built-in style keeps what the theme did not name…
    const title = theme.style("title").?;
    try expect(title.bold);
    try expectEqual(@as(f32, 12), title.glow);
    // …and the ones it never mentioned are still there.
    try expectEqualStrings("accent", theme.style("heading").?.getColor());
    try expectEqualStrings("muted", theme.style("hint").?.getColor());
    try expect(theme.style("nope") == null);
    // A clean project has the built-ins and nothing else.
    const bare = theme_mod.default();
    try expect(bare.style("title").?.bold);
    try expect(bare.style("neon") == null);
}

test "styles round-trip through the written theme, and null removes one" {
    var theme = try theme_mod.fromJson(
        \\{"styles":{"neon":{"glow":18,"glow_color":"#00f0ffff","font":"Monoton"},"heading":{"color":""}}}
    );
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try theme_mod.writeJson(&theme, &out.writer);
    const again = try theme_mod.fromJson(out.written());
    try expectEqual(@as(f32, 18), again.style("neon").?.glow);
    try expectEqualStrings("#00f0ffff", again.style("neon").?.getGlowColor());
    try expectEqualStrings("Monoton", again.style("neon").?.getFont());
    // A built-in key cleared stays cleared after the trip.
    try expectEqualStrings("", again.style("heading").?.getColor());
    try expect(again.style("title").?.bold);

    // `set_theme {theme: {styles: {neon: null}}}` takes one away.
    theme = try theme_mod.overlay(theme, "{\"styles\":{\"neon\":null,\"fresh\":{\"glow\":4}}}");
    try expect(theme.style("neon") == null);
    try expectEqual(@as(f32, 4), theme.style("fresh").?.glow);
    try expect(theme.style("title") != null);
}

test "a style past the table's room, or with an overlong name, is dropped, not a crash" {
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"styles\":{");
    for (0..theme_mod.max_styles + 4) |index| {
        if (index > 0) try json.writer.writeAll(",");
        try json.writer.print("\"s{d}\":{{\"glow\":{d}}}", .{ index, index });
    }
    try json.writer.writeAll(",\"a_name_that_is_far_too_long_to_keep\":{\"glow\":1}}}");
    const theme = try theme_mod.fromJson(json.written());
    try expectEqual(theme_mod.max_styles, theme.style_count);
    try expect(theme.style("a_name_that_is_far_too_long_to_keep") == null);
}
