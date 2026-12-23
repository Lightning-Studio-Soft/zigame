//! HUD layout: every visible `Label` in a world turned into screen-space items.
//! Pure arithmetic — no GPU, no dvui, no fonts — so both hosts share one
//! definition of *where* HUD text goes and it can be tested with no device.
//! `gpu/hud_dvui.zig` is the half that actually draws these.
//!
//! Coordinates are **physical pixels of the render target**, origin top-left,
//! +x right, +y down — the same space dvui calls "physical" and wgpu calls the
//! viewport. `Label.size` and `Label.offset` are authored in pixels at 1080p
//! and scaled here by `target_height / 1080`, so one HUD reads the same in a
//! 640×360 editor preview, a 1280×720 game window and a 4K screenshot.
//! See `docs/HUD.md`.
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const world_label = @import("../ui/world_label.zig");
const ui_layout = @import("../ui/layout.zig");

const Label = components.Label;

/// The height `Label.size` and `Label.offset` are authored against.
pub const reference_height: f32 = 1080;

/// The smallest font the HUD will ask for, in pixels: below this, glyphs are
/// noise and every distinct size costs a font bake.
pub const min_size_px: u16 = 6;

/// One line of text ready to draw.
pub const Item = struct {
    /// The text, borrowed from the `Label` component: valid until the world
    /// changes, which is why items are collected and drawn in the same frame.
    text: []const u8,
    /// Anchor point in the target's pixels (where the text is pinned).
    x: f32,
    y: f32,
    /// Which point of the *text box* sits on (`x`, `y`): 0 is left/top, 0.5
    /// centre, 1 right/bottom. It matches the anchor, so `top_right` text grows
    /// leftwards and stays on screen.
    align_x: f32,
    align_y: f32,
    /// Font height in whole pixels (rounded: a fractional size would bake a new
    /// font face nearly every frame).
    size_px: u16,
    /// RGBA, 0..1.
    color: [4]f32,
    /// The font's name: `sans`, `mono`, or a project font. Borrowed from the
    /// component like `text`, and resolved to a real face by `hud_dvui.zig`.
    font: []const u8,
    /// The bold face rather than the regular one.
    bold: bool = false,
    /// Outline thickness in the target's pixels (0 is none) and its colour.
    /// Painted by the one text painter a screen's `Text` uses too
    /// (`hud_dvui.paintLine`), so the two cannot drift apart.
    outline: f32 = 0,
    outline_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// Shadow offset in the target's pixels, down and to the right (0 is
    /// none), and its colour.
    shadow: f32 = 0,
    shadow_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// The whole line stays inside the picture (`corner`).
    keep_inside: bool = false,
};

/// Where the top left corner of a line goes, for words `size` pixels wide and
/// high: its alignment puts it on the item's point. A label that keeps itself
/// inside is then moved in by what a `width × height` picture would cut of it,
/// `stroke` counted (how far its outline and shadow reach). Words wider than
/// the picture show their start. `web/zigame-ui.js` places a page's lines by
/// the same rule.
pub fn corner(item: Item, size: [2]f32, stroke: f32, width: u32, height: u32) [2]f32 {
    var at: [2]f32 = .{ item.x - item.align_x * size[0], item.y - item.align_y * size[1] };
    if (!item.keep_inside) return at;
    const picture: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
    for (&at, size, picture) |*edge, length, limit| edge.* = @max(stroke, @min(edge.*, limit - stroke - length));
    return at;
}

/// Pixels per authored pixel for a target this tall.
pub fn scaleFor(height: u32) f32 {
    return @as(f32, @floatFromInt(height)) / reference_height;
}

/// **A world-space label**: the same item, placed over the entity it names
/// instead of pinned to a corner (`ui/world_label.zig`, docs/UI.md → "World
/// labels"). Null when the entity is behind the camera, the scene has no
/// camera, or the label draws nothing.
pub fn worldItemFor(world: *const World, entity: Entity, label: *const Label, width: u32, height: u32) ?Item {
    const larger = @max(world.viewer.text, 1);
    var item = itemAt(label, width, height, larger) orelse return null;
    const placed = world_label.place(world, entity, width, height) orelse return null;
    if (label.hide_offscreen and !placed.on_screen) return null;
    if (label.max_distance > 0 and placed.distance > label.max_distance) return null;
    const scale = scaleFor(height) * larger;
    item.x = placed.x + label.offset[0] * scale;
    item.y = placed.y + label.offset[1] * scale;
    // A tag sits ABOVE the point it names and centred on it, whatever the
    // component's `anchor` says: an anchor is a screen idea and this is not a
    // screen position.
    item.align_x = 0.5;
    item.align_y = 1.0;
    return item;
}

/// Turn one label into an item for a `width × height` target. Returns null when
/// the label draws nothing (hidden, empty, or scaled away).
pub fn itemFor(label: *const Label, width: u32, height: u32) ?Item {
    return itemAt(label, width, height, 1);
}

/// The same for somebody who wants every word `wanted` times as large
/// (`Viewer.text`): the letters and the room to the edge, as far as the label
/// stays in the picture.
pub fn itemLarger(label: *const Label, width: u32, height: u32, wanted: f32) ?Item {
    return itemAt(label, width, height, largest(label, width, height, wanted));
}

/// How wide a letter is at most in its size, where nobody has the font.
const letter_width: f32 = 0.6;

fn largest(label: *const Label, width: u32, height: u32, wanted: f32) f32 {
    if (!(wanted > 1)) return 1;
    const scale = scaleFor(height);
    var letters: usize = 0;
    var lines: usize = 0;
    var each = std.mem.splitScalar(u8, label.getText(), '\n');
    while (each.next()) |line| : (lines += 1) letters = @max(letters, std.unicode.utf8CountCodepoints(line) catch line.len);
    const size = label.size * scale;
    const wide = @as(f32, @floatFromInt(letters)) * letter_width * size;
    const tall = @as(f32, @floatFromInt(lines)) * size * 1.2;
    const across = roomFor(@floatFromInt(width), label.anchor.fractionX(), label.offset[0] * scale, wide);
    const down = roomFor(@floatFromInt(height), label.anchor.fractionY(), label.offset[1] * scale, tall);
    return @max(1, @min(wanted, @min(across, down)));
}

/// How many times as large something `long` can be, `offset` from the point
/// `fraction` of the way along a side of `whole` that it is pinned to, before
/// it leaves that side. It is pinned at the same share of itself.
fn roomFor(whole: f32, fraction: f32, offset: f32, long: f32) f32 {
    const before = long * fraction - offset;
    const after = long * (1 - fraction) + offset;
    const low = if (before > 0) whole * fraction / before else std.math.floatMax(f32);
    const high = if (after > 0) whole * (1 - fraction) / after else std.math.floatMax(f32);
    return @min(low, high);
}

fn itemAt(label: *const Label, width: u32, height: u32, larger: f32) ?Item {
    if (!label.visible) return null;
    const text = label.getText();
    if (text.len == 0) return null;

    const scale = scaleFor(height) * larger;
    const scaled = @round(label.size * scale);
    if (!std.math.isFinite(scaled) or scaled < @as(f32, @floatFromInt(min_size_px))) return null;

    const fraction_x = label.anchor.fractionX();
    const fraction_y = label.anchor.fractionY();
    return .{
        .text = text,
        .x = fraction_x * @as(f32, @floatFromInt(width)) + label.offset[0] * scale,
        .y = fraction_y * @as(f32, @floatFromInt(height)) + label.offset[1] * scale,
        .align_x = fraction_x,
        .align_y = fraction_y,
        .size_px = @intFromFloat(@min(scaled, @as(f32, std.math.maxInt(u16)))),
        .color = .{ label.color[0], label.color[1], label.color[2], label.color[3] },
        .font = label.fontName(),
        .bold = label.weight == .bold,
        // Strokes scale with the frame like the text does, by the rule a
        // screen's `Text` follows, so one authored outline reads the same in a
        // preview and in a 4K screenshot and never rounds away to nothing.
        .outline = ui_layout.strokePixels(label.outline, scale),
        .outline_color = .{ label.outline_color[0], label.outline_color[1], label.outline_color[2], label.outline_color[3] },
        .shadow = ui_layout.strokePixels(label.shadow, scale),
        .shadow_color = .{ label.shadow_color[0], label.shadow_color[1], label.shadow_color[2], label.shadow_color[3] },
        .keep_inside = label.keep_inside,
    };
}

/// Append every drawable `Label` in `world`, laid out for a `width × height`
/// target, to `out`. The order is the world's component order, so the same
/// scene always draws its labels in the same order. `out` is not cleared: the
/// caller owns it (hosts keep one list and reuse its capacity).
pub fn collect(
    allocator: std.mem.Allocator,
    world: *const World,
    width: u32,
    height: u32,
    out: *std.ArrayList(Item),
) std.mem.Allocator.Error!void {
    if (width == 0 or height == 0) return;
    for (world.entitiesWith(Label)) |entity| {
        const label = world.getComponent(entity, Label) orelse continue;
        const item = if (label.world)
            worldItemFor(world, entity, label, width, height) orelse continue
        else
            itemLarger(label, width, height, world.viewer.text) orelse continue;
        try out.append(allocator, item);
    }
}

test {
    _ = @import("hud_tests.zig");
}
