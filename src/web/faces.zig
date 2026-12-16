//! **The faces a web build's page paints the screens and the HUD with** (docs/WEB.md ->
//! "The page"). `web/zigame-ui.js` loads the design system's Geist from `fonts/` beside
//! `index.html` — the same faces dvui draws the native HUD and screens with — and dvui_ds already
//! embeds them in this binary. The core layer (`package/web.zig`) cannot import the design
//! system, so this engine-tier file picks the three the page names (`web/page.zig`
//! `font_files`) and `main.zig` hands them over at start (`web.setDefaultFonts`).
const std = @import("std");
const ds = @import("dvui_ds");
const dvui = @import("dvui");
const web = @import("../package/web.zig");

/// The bytes of the design system's `family` face at `weight`; a compile error when dvui_ds
/// stops embedding it, so a dvui_ds bump can never ship a page without its faces.
fn face(comptime family: []const u8, comptime weight: dvui.Font.Weight) []const u8 {
    comptime {
        for (ds.tokens.embeddedFonts()) |source| {
            if (std.mem.eql(u8, dvui.Font.string(&source.family), family) and source.weight == weight) return source.bytes;
        }
        @compileError("the design system embeds no " ++ family ++ " face at weight " ++ @tagName(weight));
    }
}

/// `fonts/Geist-Regular.ttf`, `fonts/Geist-Bold.ttf` and `fonts/GeistMono-Regular.ttf`, in the
/// order `web.font_files` names them.
pub const files = [_]web.PageFile{
    .{ .name = web.font_files[0], .bytes = face("Geist", .normal) },
    .{ .name = web.font_files[1], .bytes = face("Geist", .bold) },
    .{ .name = web.font_files[2], .bytes = face("Geist Mono", .normal) },
};

test {
    _ = @import("faces_tests.zig");
}
