//! **Glow, painted** (docs/UI.md -> "Styles and glow"): a theme style's glow
//! reaches the words that name it and lights the pixels AROUND them, over a
//! dark background and a light one, through the same dvui window every host
//! draws its screens with (`gpu/hud_dvui.zig`). And a panel's glow lights the
//! pixels around its border.
//!
//! The pictures can be kept to read: `ZIGAME_GLOW_PNG_DIR=<folder>` writes
//! each render there (nothing is written otherwise).
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const hud_dvui = @import("../gpu/hud_dvui.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const blocking_io = @import("../util/blocking_io.zig");
const png = @import("../image/png.zig");
const layout_mod = @import("layout.zig");
const theme_mod = @import("theme.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const World = world_mod.World;

const width: u32 = 960;
const height: u32 = 540;

const Pixels = struct {
    rgba: []u8,

    fn at(self: Pixels, x: usize, y: usize) [4]u8 {
        const index = (y * width + x) * 4;
        return self.rgba[index..][0..4].*;
    }
};

/// A world with a full-screen `back` panel and one `Text` "NEON" in the
/// middle naming `style` (empty: none).
fn signWorld(back: []const u8, style: []const u8) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const root = try world.createEntity();
    try world.setName(root, "Screen");
    var screen = components.Screen{};
    screen.setName("sign");
    try world.setComponent(root, components.Screen, screen);

    const panel_entity = try world.createEntity();
    try world.setName(panel_entity, "Back");
    try world.setParent(panel_entity, root);
    var panel = components.Panel{ .radius = 0 };
    components.ui_common.setString(&panel.color, &panel.color_len, back);
    try world.setComponent(panel_entity, components.Panel, panel);

    const text_entity = try world.createEntity();
    try world.setName(text_entity, "Sign");
    try world.setParent(text_entity, panel_entity);
    var text = components.Text{ .text_size = 160, .size = .{ 900, 240, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .wrap = false };
    text.setText("NEON");
    components.ui_common.setString(&text.color, &text.color_len, "#ffffffff");
    components.ui_common.setString(&text.style, &text.style_len, style);
    try world.setComponent(text_entity, components.Text, text);
    return world;
}

/// Lay `world` out with `theme`, paint it, read it back. Caller frees.
fn paint(overlay: *hud_dvui.HudOverlay, device: *headless.HeadlessDevice, world: *World, theme: *const theme_mod.Theme, name: []const u8) ![]u8 {
    var nodes: std.ArrayList(layout_mod.Node) = .empty;
    defer nodes.deinit(allocator);
    try layout_mod.layout(allocator, world, .{ .width = width, .height = height, .theme = theme }, &nodes);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    // Twice: a glow is captured on one frame and may be drawn from the cache
    // on the next, and both must show it.
    overlay.drawScreens(nodes.items, target.view, width, height);
    overlay.drawScreens(nodes.items, target.view, width, height);
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    keep(name, pixels);
    return pixels;
}

fn keep(name: []const u8, pixels: []const u8) void {
    const folder = std.c.getenv("ZIGAME_GLOW_PNG_DIR") orelse return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{ std.mem.span(folder), name }) catch return;
    const encoded = png.encodeRgba(allocator, width, height, pixels) catch return;
    defer allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded }) catch return;
    std.debug.print("wrote {s}\n", .{path});
}

/// The words' ink: the box of pixels bright in all three channels.
const Ink = struct { left: usize = width, right: usize = 0, top: usize = height, bottom: usize = 0 };

fn inkOf(pixels: Pixels) Ink {
    var ink = Ink{};
    for (0..height) |y| {
        for (0..width) |x| {
            const pixel = pixels.at(x, y);
            if (pixel[0] < 230 or pixel[1] < 230 or pixel[2] < 230) continue;
            ink.left = @min(ink.left, x);
            ink.right = @max(ink.right, x);
            ink.top = @min(ink.top, y);
            ink.bottom = @max(ink.bottom, y);
        }
    }
    return ink;
}

/// How many pixels in the bands just left and right of the ink (4…14 px out,
/// across the words' height) are magenta-ish: red and blue `lift` above the
/// background's and green not.
fn glowingBeside(pixels: Pixels, ink: Ink, background: [4]u8, lift: u8) usize {
    var count: usize = 0;
    var y = ink.top;
    while (y <= ink.bottom) : (y += 1) {
        for (4..15) |out| {
            for ([_]usize{ ink.left -| out, @min(width - 1, ink.right + out) }) |x| {
                const pixel = pixels.at(x, y);
                const red_up = pixel[0] >= background[0] +| lift;
                const blue_up = pixel[2] >= background[2] +| lift;
                const green_flat = pixel[1] <= background[1] +| 8;
                if (red_up and blue_up and green_flat) count += 1;
            }
        }
    }
    return count;
}

/// The same bands, on a light background: magenta over white takes green away.
fn darkenedGreenBeside(pixels: Pixels, ink: Ink, background: [4]u8, drop: u8) usize {
    var count: usize = 0;
    var y = ink.top;
    while (y <= ink.bottom) : (y += 1) {
        for (4..15) |out| {
            for ([_]usize{ ink.left -| out, @min(width - 1, ink.right + out) }) |x| {
                const pixel = pixels.at(x, y);
                if (pixel[1] +| drop <= background[1] and pixel[0] +| 16 >= background[0]) count += 1;
            }
        }
    }
    return count;
}

const neon_theme =
    \\{"styles":{"neon":{"glow":28,"glow_color":"#ff00ffff","glow_strength":1.5}}}
;

test "a theme style's glow lights the pixels around the words, over a dark and a light background" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    const theme = try theme_mod.overlay(theme_mod.default(), neon_theme);

    // Dark: the same words with and without the style.
    const dark: [4]u8 = .{ 0x10, 0x10, 0x18, 0xff };
    var plain_world = try signWorld("#101018ff", "");
    defer plain_world.deinit();
    const plain = try paint(overlay, device, &plain_world, &theme, "glow_dark_none");
    defer allocator.free(plain);
    var neon_world = try signWorld("#101018ff", "neon");
    defer neon_world.deinit();
    const neon = try paint(overlay, device, &neon_world, &theme, "glow_dark_neon");
    defer allocator.free(neon);

    const ink = inkOf(.{ .rgba = plain });
    try std.testing.expect(ink.right > ink.left + 100);
    try std.testing.expect(ink.left > 20 and ink.right + 20 < width);
    // Without a glow the bands beside the words are the background.
    try std.testing.expectEqual(@as(usize, 0), glowingBeside(.{ .rgba = plain }, ink, dark, 24));
    // With one, most of them are lit magenta.
    const lit = glowingBeside(.{ .rgba = neon }, inkOf(.{ .rgba = neon }), dark, 24);
    const band = (ink.bottom - ink.top + 1) * 11 * 2;
    std.debug.print("dark: {d} of {d} pixels beside the words glow\n", .{ lit, band });
    try std.testing.expect(lit * 3 > band);

    // Light: magenta over a pale background shows as green taken away.
    const light: [4]u8 = .{ 0xe8, 0xe8, 0xf0, 0xff };
    var light_world = try signWorld("#e8e8f0ff", "neon");
    defer light_world.deinit();
    const on_light = try paint(overlay, device, &light_world, &theme, "glow_light_neon");
    defer allocator.free(on_light);
    var light_plain_world = try signWorld("#e8e8f0ff", "");
    defer light_plain_world.deinit();
    const light_plain = try paint(overlay, device, &light_plain_world, &theme, "glow_light_none");
    defer allocator.free(light_plain);
    try std.testing.expectEqual(@as(usize, 0), darkenedGreenBeside(.{ .rgba = light_plain }, ink, light, 24));
    const tinted = darkenedGreenBeside(.{ .rgba = on_light }, ink, light, 24);
    std.debug.print("light: {d} of {d} pixels beside the words glow\n", .{ tinted, band });
    try std.testing.expect(tinted * 3 > band);
}

test "a panel's glow lights the pixels outside its border, and none is drawn without one" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    const theme = try theme_mod.overlay(theme_mod.default(),
        \\{"styles":{"seat":{"glow":24,"glow_strength":1.5}}}
    );
    var pictures: [2][]u8 = undefined;
    for ([_][]const u8{ "", "seat" }, 0..) |style, index| {
        var world = World.init(allocator);
        defer world.deinit();
        const root = try world.createEntity();
        var screen = components.Screen{};
        screen.setName("card");
        try world.setComponent(root, components.Screen, screen);
        const back = try world.createEntity();
        try world.setParent(back, root);
        var fill = components.Panel{ .radius = 0 };
        components.ui_common.setString(&fill.color, &fill.color_len, "#101018ff");
        try world.setComponent(back, components.Panel, fill);
        const card = try world.createEntity();
        try world.setName(card, "Card");
        try world.setParent(card, back);
        var panel = components.Panel{ .border = 6, .radius = 12, .size = .{ 600, 400, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
        components.ui_common.setString(&panel.color, &panel.color_len, "none");
        components.ui_common.setString(&panel.border_color, &panel.border_color_len, "#00f0ffff");
        components.ui_common.setString(&panel.style, &panel.style_len, style);
        try world.setComponent(card, components.Panel, panel);
        pictures[index] = try paint(overlay, device, &world, &theme, if (index == 0) "glow_card_none" else "glow_card_seat");
    }
    defer for (pictures) |picture| allocator.free(picture);
    // The card is 300x200 px at this size, centred: its left border at x 330.
    // Six pixels outside it, mid-height, is background without a glow and
    // cyan with one.
    const y = height / 2;
    const bare = (Pixels{ .rgba = pictures[0] }).at(330 - 6, y);
    const lit = (Pixels{ .rgba = pictures[1] }).at(330 - 6, y);
    std.debug.print("outside the border: bare {any}, glowing {any}\n", .{ bare, lit });
    // Even on every side: the glow sits on the border, not beside it. The
    // card spans x 330-630 and y 170-370; six pixels out from each edge, and
    // six in, the light is about the same.
    const shown = Pixels{ .rgba = pictures[1] };
    const outside = [4]u8{ shown.at(330 - 6, y)[2], shown.at(630 + 5, y)[2], shown.at(width / 2, 170 - 6)[2], shown.at(width / 2, 370 + 5)[2] };
    const inside = [4]u8{ shown.at(330 + 9, y)[2], shown.at(630 - 10, y)[2], shown.at(width / 2, 170 + 9)[2], shown.at(width / 2, 370 - 10)[2] };
    std.debug.print("glow left, right, top, bottom: outside {any}, inside {any}\n", .{ outside, inside });
    try std.testing.expect(bare[1] < 0x20 and bare[2] < 0x20);
    try std.testing.expect(lit[1] > bare[1] + 30 and lit[2] > bare[2] + 30);
    try std.testing.expect(lit[0] < lit[1]);
    for ([2][4]u8{ outside, inside }) |sides| {
        const low = std.mem.min(u8, &sides);
        const high = std.mem.max(u8, &sides);
        try std.testing.expect(high - low < 24);
    }
}
