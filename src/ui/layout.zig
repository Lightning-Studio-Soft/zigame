//! **The layout pass** — a screen's world plus a window size becomes a list of
//! rectangles (docs/UI.md).
//!
//! Pure arithmetic: no GPU, no dvui, no fonts (text is measured through an
//! optional hook), so the geometry of every screen is testable with no device —
//! and the game host, the editor's preview, the `screen_layout` op and the
//! layout lint all read the SAME numbers. It is `gpu/hud.zig` for widgets.
//!
//! Coordinates are **physical pixels of the window**, origin top-left, +x right,
//! +y down, and every edge is rounded to a whole pixel. `offset` and a pixel
//! `size` are authored at 1080p and multiplied by `height / 1080`, so one screen
//! reads the same at 800×600 and at 4K (docs/HUD.md → "Units").
//!
//! **Placing one widget**, and it is the whole model:
//!
//! ```
//! anchor  a point of the PARENT's content box   (nine)
//! pivot   the point of the WIDGET put on it     (nine)
//! offset  a nudge from there, in pixels
//! size    pixels at 1080p, or a percentage of the parent
//! ```
//!
//! A `Panel` whose `layout` is `column` or `row` overrides its children's
//! main-axis placement: they are stacked `gap` apart and **centred as a group**
//! inside the padded box, each still aligned on the cross axis by its own
//! anchor. That is the whole flow model; a stack that must hug an edge is an
//! `absolute` panel.
//!
//! One widget places its children itself: a `SaveSlots` (the slot picker,
//! `save_slots.zig`) stacks the rows it made **from its top**, each the full
//! width and one row tall, `gap` apart -- a list, not a menu to centre.
//!
//! **Siblings go in the scene tree's order** — the order a person sees in the
//! editor's tree and changes by dragging a row between two others, which the
//! scene file keeps as `"children"` / `"roots"` (docs/PROJECT_FORMAT.md →
//! "Sibling order"). So dragging Quit above Play in the tree moves it to the
//! top of the menu, and the focus walk, which goes by position, follows.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const ui_common = @import("../components/ui_common.zig");
const button_run = @import("button_run.zig");
const theme_mod = @import("theme.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const Theme = theme_mod.Theme;
pub const Color = theme_mod.Color;
pub const Anchor = ui_common.Anchor;
pub const Box = ui_common.Box;

/// The height a screen is authored against (the same reference the HUD uses).
pub const reference_height: f32 = 1080;

/// How deep a screen's tree may go before the walk gives up. A screen is a
/// menu, not a document.
pub const max_depth: u16 = 12;

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn inset(self: Rect, dx: f32, dy: f32) Rect {
        const wide = @max(self.w - dx * 2, 0);
        const tall = @max(self.h - dy * 2, 0);
        return .{
            .x = self.x + (self.w - wide) / 2,
            .y = self.y + (self.h - tall) / 2,
            .w = wide,
            .h = tall,
        };
    }

    /// Every edge on a whole physical pixel: what makes a border one pixel
    /// wide instead of two grey ones (docs/UI.md → "Whole pixels").
    pub fn snapped(self: Rect) Rect {
        const left = @round(self.x);
        const top = @round(self.y);
        return .{
            .x = left,
            .y = top,
            .w = @round(self.x + self.w) - left,
            .h = @round(self.y + self.h) - top,
        };
    }

    /// The box held to `±max_coordinate`, finite, with a size of 0 or more
    /// (NaN reads as 0). A screen file is a stranger's: a panel offset 3e38 px
    /// inside another offset 3e38 px made `x = inf`, `w = inf - inf = NaN`,
    /// and a clamp's assert (pre-release review, 2026-12).
    pub fn bounded(self: Rect) Rect {
        return .{
            .x = boundedCoordinate(self.x),
            .y = boundedCoordinate(self.y),
            .w = std.math.clamp(boundedCoordinate(self.w), 0, max_coordinate),
            .h = std.math.clamp(boundedCoordinate(self.h), 0, max_coordinate),
        };
    }
};

/// The farthest a widget's edge or size may be from 0, in physical pixels:
/// far past any window, and small enough that every sum of two stays exact.
pub const max_coordinate: f32 = 1_000_000;

fn boundedCoordinate(value: f32) f32 {
    if (std.math.isNan(value)) return 0;
    return std.math.clamp(value, -max_coordinate, max_coordinate);
}

/// Which widget a node is.
pub const Kind = enum {
    screen,
    panel,
    bar,
    image,
    button,
    text,
    /// The slot picker: the saves as rows of buttons (`save_slots.zig`).
    save_slots,
    /// The level select: the game's levels as rows of buttons
    /// (`level_select.zig`).
    level_select,
    /// One of the player's options: a label and a value (`setting_rows.zig`).
    setting,
    /// The credits: one line per record of `credits.json`
    /// (`credits_rows.zig`).
    credits,
    /// The player's own controls and options (`settings_page.zig`).
    settings_page,

    /// The component's name, as the scene file and the lint spell it.
    pub fn componentName(self: Kind) []const u8 {
        return switch (self) {
            .screen => "Screen",
            .panel => "Panel",
            .bar => "Bar",
            .image => "Image",
            .button => "Button",
            .text => "Text",
            .save_slots => "SaveSlots",
            .level_select => "LevelSelect",
            .setting => "Setting",
            .credits => "Credits",
            .settings_page => "SettingsPage",
        };
    }
};

/// One laid-out widget. Everything a painter, a dump or a hit test needs, and
/// nothing that needs a device.
pub const Node = struct {
    entity: Entity = 0,
    /// Index into the node list of the parent, or null for the screen root.
    parent: ?usize = null,
    depth: u16 = 0,
    kind: Kind = .panel,
    /// The entity's name, borrowed from the world.
    name: []const u8 = "",
    /// The widget's box, physical pixels.
    rect: Rect = .{},
    /// What its children are placed against (a `Panel`'s padded box).
    content: Rect = .{},
    /// Fill / background colour; alpha 0 means nothing is drawn.
    color: Color = .{ 0, 0, 0, 0 },
    border_color: Color = .{ 0, 0, 0, 0 },
    border: f32 = 0,
    radius: f32 = 0,
    /// The line to draw, borrowed from the component (already resolved).
    text: []const u8 = "",
    text_size: f32 = 0,
    text_color: Color = .{ 0, 0, 0, 0 },
    /// 0 left, 0.5 centre, 1 right — which point of the text box sits where.
    align_x: f32 = 0.5,
    wrap: bool = true,
    bold: bool = false,
    outline: f32 = 0,
    outline_color: Color = .{ 0, 0, 0, 0 },
    shadow: f32 = 0,
    font: []const u8 = "",
    /// A soft light around the words (a panel: its border), physical pixels;
    /// 0 is none (docs/UI.md -> "Styles and glow").
    glow: f32 = 0,
    glow_color: Color = .{ 0, 0, 0, 0 },
    /// 1 is the default brightness.
    glow_strength: f32 = 1,
    /// How wide the text measured, when a measurer was given; 0 otherwise.
    text_width: f32 = 0,
    /// An `Image`'s texture path, or a `Panel`'s picture, borrowed.
    texture: []const u8 = "",
    /// A `Panel`'s picture: the border kept unstretched, in the picture's own
    /// pixels, and how wide that border is drawn here (physical pixels). 0
    /// covers the box with the whole picture.
    image_slice: f32 = 0,
    image_inset: f32 = 0,
    fit: ui_common.Fit = .contain,
    /// A `Bar`: how full it reads, 0…1, and the filled rectangle.
    fill: f32 = 0,
    fill_rect: Rect = .{},
    /// A `Button`: state the theme draws differently.
    focused: bool = false,
    hovered: bool = false,
    focusable: bool = false,
    enabled: bool = true,
    /// A `Screen`: how much it darkens what is behind it.
    dim: f32 = 0,
};

/// Measuring text needs a font, which nothing here has. A host hands in its
/// own (dvui's), a headless caller a synthetic advance, and a caller that does
/// not care hands in nothing — in which case `text_width` stays 0 and the
/// `clipped` rule stays quiet.
pub const Measure = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, text: []const u8, size_px: f32, font: []const u8) f32,
};

/// A measurer for headless callers: a fixed advance per byte. It is not a
/// font, and it does not pretend to be — it is a monospace approximation that
/// makes "this line cannot fit its box" answerable without a device, and it is
/// deterministic, which a real font on two machines is not.
pub const synthetic_advance: f32 = 0.5;

pub fn syntheticMeasure() Measure {
    return .{ .ctx = undefined, .call = syntheticCall };
}

fn syntheticCall(_: *anyopaque, text: []const u8, size_px: f32, _: []const u8) f32 {
    if (button_run.has(text)) return button_run.width(text, synthetic_advance) * size_px;
    return @as(f32, @floatFromInt(text.len)) * size_px * synthetic_advance;
}

pub const Options = struct {
    /// The window, in physical pixels.
    width: u32,
    height: u32,
    theme: *const Theme,
    /// Which widget has the focus (`sparse_set.null_entity` for none).
    focus: Entity = sparse_set.null_entity,
    measure: ?Measure = null,
    /// How much larger than its maker drew it, words, pictures and the room
    /// round them alike (`enlarge.zig`): the window is that much smaller to it.
    enlarged: f32 = 1,
};

/// Pixels per authored pixel for a window this tall.
pub fn scaleFor(height: u32) f32 {
    return @as(f32, @floatFromInt(height)) / reference_height;
}

/// **An outline or a shadow, in whole pixels of this window.** Authored at
/// 1080p and scaled like everything else, then rounded — but never to nothing:
/// a stroke someone turned on is at least one pixel, or a 1 px outline would
/// vanish in a small preview while the same line at 1080p has one. The one
/// rule for a screen's `Text` and a HUD `Label` (`gpu/hud.zig`).
pub fn strokePixels(authored: f32, scale: f32) f32 {
    if (!(authored > 0) or !std.math.isFinite(authored)) return 0;
    return @max(1, @round(authored * scale));
}

/// **A glow's width in whole pixels of this window**, like a stroke: never
/// rounded to nothing, never past the theme's cap (a stranger's file is
/// hostile: a glow of 1e30 must not ask the GPU for a texture that wide).
pub fn glowPixels(authored: f32, scale: f32) f32 {
    return strokePixels(sanePositive(authored, theme_mod.max_style_glow), scale);
}

/// `value` when it is a finite number above 0, else 0; never past `limit`.
fn sanePositive(value: f32, limit: f32) f32 {
    if (!(value > 0) or !std.math.isFinite(value)) return 0;
    return @min(value, limit);
}

/// The first of two words that says anything.
fn firstOf(own: []const u8, styled: []const u8) []const u8 {
    return if (own.len != 0) own else styled;
}

/// **The style a widget takes**: the one it names, else the one its kind
/// takes by default (`text` for a `Text`, `button` for a `Button`) when the
/// theme has one. A name the theme lacks is no style (`zigame check` says so).
fn styleOf(theme: *const Theme, own: []const u8, kind_default: []const u8) ?*const theme_mod.Style {
    if (own.len != 0) return theme.style(own);
    return theme.style(kind_default);
}

fn glowStrength(own: f32, look: ?*const theme_mod.Style) f32 {
    const chosen = if (own > 0) own else if (look) |found| found.glow_strength else 0;
    const sane = sanePositive(chosen, theme_mod.max_style_glow_strength);
    return if (sane > 0) sane else 1;
}

/// What a widget itself says about its words; 0 and empty are "unset".
const OwnLook = struct {
    size: f32 = 0,
    color: []const u8 = "",
    bold: bool = false,
    outline: f32 = 0,
    outline_color: []const u8 = "",
    shadow: f32 = 0,
    font: []const u8 = "",
    glow: f32 = 0,
    glow_color: []const u8 = "",
    glow_strength: f32 = 0,
};

/// **The words' look, resolved**: the widget's own field, else its style's,
/// else the theme's default — one rule for every field, for a `Text` and a
/// `Button` alike (docs/UI.md -> "Styles and glow").
fn applyLook(
    node: *Node,
    theme: *const Theme,
    scale: f32,
    own: OwnLook,
    look: ?*const theme_mod.Style,
    default_color: []const u8,
) void {
    const empty: theme_mod.Style = .{};
    const style = look orelse &empty;
    const size = if (own.size > 0) own.size else style.size;
    node.text_size = @round(theme.textSizeOf(size) * scale);
    node.text_color = theme.color(firstOf(own.color, style.getColor()), default_color);
    node.bold = own.bold or style.bold;
    node.outline = strokePixels(if (own.outline > 0) own.outline else style.outline, scale);
    node.outline_color = theme.color(firstOf(own.outline_color, style.getOutlineColor()), "background");
    node.shadow = strokePixels(if (own.shadow > 0) own.shadow else style.shadow, scale);
    const font = firstOf(own.font, style.getFont());
    node.font = if (font.len != 0) font else theme.getFont();
    node.glow = glowPixels(if (own.glow > 0) own.glow else style.glow, scale);
    const glow_color = firstOf(own.glow_color, style.getGlowColor());
    node.glow_color = if (glow_color.len != 0) theme.color(glow_color, "accent") else node.text_color;
    node.glow_strength = glowStrength(own.glow_strength, look);
}

/// Which widget an entity is, or null when it is not one. The order is the
/// registry's, and an entity carrying two widget components is drawn as the
/// first — a `Screen` root that also has a `Panel` is a screen.
pub fn kindOf(world: *const World, entity: Entity) ?Kind {
    if (world.getComponent(entity, components.Screen) != null) return .screen;
    if (world.getComponent(entity, components.Panel) != null) return .panel;
    if (world.getComponent(entity, components.Bar) != null) return .bar;
    if (world.getComponent(entity, components.Image) != null) return .image;
    if (world.getComponent(entity, components.Button) != null) return .button;
    if (world.getComponent(entity, components.Text) != null) return .text;
    if (world.getComponent(entity, components.SaveSlots) != null) return .save_slots;
    if (world.getComponent(entity, components.LevelSelect) != null) return .level_select;
    if (world.getComponent(entity, components.Setting) != null) return .setting;
    if (world.getComponent(entity, components.Credits) != null) return .credits;
    if (world.getComponent(entity, components.SettingsPage) != null) return .settings_page;
    return null;
}

/// The screen's root: the lowest-id entity carrying a `Screen`. Null when the
/// world holds no screen at all.
pub fn rootOf(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(components.Screen)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// **Lay a screen out.** Appends one `Node` per visible widget in draw order
/// (parents before children, siblings in the scene tree's order), so a
/// painter walks the list forwards and a hit test walks it backwards. `out`
/// is not cleared: the caller owns it and reuses its capacity.
pub fn layout(
    allocator: std.mem.Allocator,
    world: *const World,
    options: Options,
    out: *std.ArrayList(Node),
) std.mem.Allocator.Error!void {
    if (options.width == 0 or options.height == 0) return;

    const window = Rect{
        .x = 0,
        .y = 0,
        .w = @floatFromInt(options.width),
        .h = @floatFromInt(options.height),
    };
    const scale = scaleFor(options.height) * options.enlarged;

    if (rootOf(world)) |root| {
        const screen = world.getComponent(root, components.Screen).?;
        try out.append(allocator, .{
            .entity = root,
            .depth = 0,
            .kind = .screen,
            .name = world.getName(root) orelse "",
            .rect = window,
            .content = window,
            .dim = std.math.clamp(screen.dim, 0, 1),
            .color = .{ 0, 0, 0, std.math.clamp(screen.dim, 0, 1) },
        });
        try walk(allocator, world, root, out.items.len - 1, window, Flow.absolute, 0, scale, options, out);
        return;
    }
    // No `Screen` root: every widget with no widget parent is laid out against
    // the window. That is what an editor previewing one widget file sees.
    try walk(allocator, world, sparse_set.null_entity, null, window, Flow.absolute, 0, scale, options, out);
}

/// `parent`'s children in the scene tree's order — its `Children` list, or,
/// for no parent, the world's roots (`World.appendRoots`) — into `out`.
///
/// ⚠ Not by id. It used to be, and a menu reordered in the tree kept its old
/// order on screen: the tree, the scene file and the game disagreed about
/// which button came first.
fn treeChildren(allocator: std.mem.Allocator, world: *const World, parent: Entity, out: *std.ArrayList(Entity)) std.mem.Allocator.Error!void {
    if (parent == sparse_set.null_entity) return world.appendRoots(allocator, out);
    try out.appendSlice(allocator, world.getChildren(parent) orelse &.{});
}

fn walk(
    allocator: std.mem.Allocator,
    world: *const World,
    parent: Entity,
    parent_index: ?usize,
    content: Rect,
    parent_layout: Flow,
    depth: u16,
    scale: f32,
    options: Options,
    out: *std.ArrayList(Node),
) std.mem.Allocator.Error!void {
    if (depth >= max_depth) return;

    // The children that are widgets, in the tree's order.
    var children: std.ArrayList(Entity) = .empty;
    defer children.deinit(allocator);
    try treeChildren(allocator, world, parent, &children);
    var kept: usize = 0;
    for (children.items) |entity| {
        if (kindOf(world, entity) == null) continue;
        if (!isVisible(world, entity)) continue;
        children.items[kept] = entity;
        kept += 1;
    }
    children.shrinkRetainingCapacity(kept);
    if (children.items.len == 0) return;

    // A column or a row places the group along the main axis; everything else
    // lets each child place itself.
    var flow_cursor: f32 = 0;
    var gap: f32 = 0;
    var row_height: f32 = 0;
    if (parent_layout == .list) {
        // A list's rows (the slot picker's, the level select's, the
        // credits'): from the top, a row tall, `gap` apart.
        const rows = listRowsOf(world, parent, options.theme);
        row_height = @round(rows.height * scale);
        gap = @round(@max(rows.gap, 0) * scale);
        flow_cursor = content.y;
    } else if (parent_layout != .absolute) {
        gap = flowGap(world, parent) * scale;
        var total: f32 = 0;
        for (children.items) |entity| {
            const size = sizeOf(world, entity, content, scale, options.theme);
            total += if (parent_layout == .column) size[1] else size[0];
        }
        total += gap * @as(f32, @floatFromInt(children.items.len - 1));
        flow_cursor = if (parent_layout == .column)
            content.y + (content.h - total) / 2
        else
            content.x + (content.w - total) / 2;
    }

    for (children.items) |entity| {
        const kind = kindOf(world, entity).?;
        const size = sizeOf(world, entity, content, scale, options.theme);
        const box = boxOf(world, entity) orelse continue;
        const area = if (box.safe_area)
            content.inset(options.theme.safe_area_x * scale, options.theme.safe_area_y * scale)
        else
            content;

        var rect: Rect = undefined;
        if (parent_layout == .list) {
            rect = .{ .x = content.x, .y = flow_cursor, .w = content.w, .h = row_height };
            flow_cursor += row_height + gap;
        } else if (parent_layout == .column) {
            const x = area.x + box.anchor.fractionX() * area.w - box.pivot.fractionX() * size[0] + box.offset[0] * scale;
            rect = .{ .x = x, .y = flow_cursor + box.offset[1] * scale, .w = size[0], .h = size[1] };
            flow_cursor += size[1] + gap;
        } else if (parent_layout == .row) {
            const y = area.y + box.anchor.fractionY() * area.h - box.pivot.fractionY() * size[1] + box.offset[1] * scale;
            rect = .{ .x = flow_cursor + box.offset[0] * scale, .y = y, .w = size[0], .h = size[1] };
            flow_cursor += size[0] + gap;
        } else {
            rect = .{
                .x = area.x + box.anchor.fractionX() * area.w - box.pivot.fractionX() * size[0] + box.offset[0] * scale,
                .y = area.y + box.anchor.fractionY() * area.h - box.pivot.fractionY() * size[1] + box.offset[1] * scale,
                .w = size[0],
                .h = size[1],
            };
        }
        const raw_rect = rect.bounded();
        rect = raw_rect.snapped();

        var node = try describe(world, entity, kind, raw_rect, rect, scale, options);
        node.parent = parent_index;
        node.depth = depth;
        try out.append(allocator, node);
        const index = out.items.len - 1;

        const own_layout: Flow = switch (kind) {
            .panel => switch (world.getComponent(entity, components.Panel).?.layout) {
                .absolute => .absolute,
                .column => .column,
                .row => .row,
            },
            .save_slots, .level_select, .credits, .settings_page => .list,
            else => .absolute,
        };
        try walk(allocator, world, entity, index, out.items[index].content, own_layout, depth + 1, scale, options, out);
    }
}

/// The `gap` a flow parent puts between children, in authored pixels.
fn flowGap(world: *const World, parent: Entity) f32 {
    const panel = world.getComponent(parent, components.Panel) orelse return 0;
    return @max(panel.gap, 0);
}

/// How a widget places its children: a `Panel`'s own three, plus the slot
/// picker's list (internal -- it is not a value a `Panel` can take).
const Flow = enum { absolute, column, row, list };

/// Is this widget (and every widget above it) drawn? A slot picker with
/// nothing to show is not: it takes no room, so a column closes up around it.
fn isVisible(world: *const World, entity: Entity) bool {
    const box = boxOf(world, entity) orelse return false;
    if (world.getComponent(entity, components.SaveSlots)) |slots| {
        if (slots.collapsed) return false;
    }
    return box.visible;
}

/// A slot picker's row height in authored pixels: its own, or the theme's
/// button height (its rows ARE buttons).
fn rowHeight(slots: *const components.SaveSlots, theme: *const Theme) f32 {
    return if (slots.row_height > 0) slots.row_height else theme.button_height;
}

/// One list widget's rows, in authored pixels: how tall each, the gap, and
/// how many it spans.
const ListRows = struct { height: f32, gap: f32, span: usize };

/// The rows of whichever list widget `entity` is (a `SaveSlots`, a
/// `LevelSelect`, a `Credits`, a `SettingsPage`).
fn listRowsOf(world: *const World, entity: Entity, theme: *const Theme) ListRows {
    if (world.getComponent(entity, components.SaveSlots)) |slots| {
        return .{ .height = rowHeight(slots, theme), .gap = slots.gap, .span = slots.rowSpan() };
    }
    if (world.getComponent(entity, components.LevelSelect)) |select| {
        return .{ .height = if (select.row_height > 0) select.row_height else theme.button_height, .gap = select.gap, .span = select.rowSpan() };
    }
    if (world.getComponent(entity, components.Credits)) |credits| {
        return .{ .height = credits.row_height, .gap = credits.gap, .span = credits.rowSpan() };
    }
    if (world.getComponent(entity, components.SettingsPage)) |page| {
        return .{ .height = if (page.row_height > 0) page.row_height else theme.button_height, .gap = page.gap, .span = page.rowSpan() };
    }
    return .{ .height = theme.button_height, .gap = 0, .span = 1 };
}

/// What an unfilled list says in the editor when its own empty line is blank.
const placeholder_line = "Saved games";

/// The eight common fields of whichever widget this is.
pub fn boxOf(world: *const World, entity: Entity) ?Box {
    if (world.getComponent(entity, components.Panel)) |panel| return ui_common.boxOf(panel.*);
    if (world.getComponent(entity, components.Bar)) |bar| return ui_common.boxOf(bar.*);
    if (world.getComponent(entity, components.Image)) |image| return ui_common.boxOf(image.*);
    if (world.getComponent(entity, components.Button)) |button| return ui_common.boxOf(button.*);
    if (world.getComponent(entity, components.Text)) |text| return ui_common.boxOf(text.*);
    if (world.getComponent(entity, components.SaveSlots)) |slots| return ui_common.boxOf(slots.*);
    if (world.getComponent(entity, components.LevelSelect)) |select| return ui_common.boxOf(select.*);
    if (world.getComponent(entity, components.Setting)) |setting| return ui_common.boxOf(setting.*);
    if (world.getComponent(entity, components.Credits)) |credits| return ui_common.boxOf(credits.*);
    if (world.getComponent(entity, components.SettingsPage)) |page| return ui_common.boxOf(page.*);
    return null;
}

/// A widget's size in physical pixels. A pixel lane of 0 takes the theme's
/// default for that widget (a button's height, a bar's height); a percent lane
/// is a share of the parent.
fn sizeOf(world: *const World, entity: Entity, parent: Rect, scale: f32, theme: *const Theme) [2]f32 {
    const box = boxOf(world, entity) orelse return .{ 0, 0 };
    var defaults: [2]f32 = .{ 0, 0 };
    if (world.getComponent(entity, components.Button) != null) defaults[1] = theme.button_height;
    if (world.getComponent(entity, components.Bar) != null) defaults[1] = theme.bar_height;
    // A setting is one row: as tall as the button its value is.
    if (world.getComponent(entity, components.Setting) != null) defaults[1] = theme.button_height;
    const width = switch (box.width_mode) {
        .pixels => (if (box.size[0] > 0) box.size[0] else defaults[0]) * scale,
        .percent => parent.w * box.size[0] / 100.0,
    };
    var height = switch (box.height_mode) {
        .pixels => (if (box.size[1] > 0) box.size[1] else defaults[1]) * scale,
        .percent => parent.h * box.size[1] / 100.0,
    };
    if (world.getComponent(entity, components.SaveSlots) != null or
        world.getComponent(entity, components.LevelSelect) != null or
        world.getComponent(entity, components.Credits) != null or
        world.getComponent(entity, components.SettingsPage) != null)
    {
        // As tall as what it shows (the most it WILL show, before it is
        // filled in), so a title's column is laid out around the real list.
        // Summed from the SAME rounded row and gap the list flow uses, or the
        // last row would hang a pixel out of its own widget.
        if (box.height_mode == .pixels and box.size[1] <= 0) height = listHeight(listRowsOf(world, entity, theme), scale);
    }
    return .{ @max(width, 0), @max(height, 0) };
}

/// A list widget's height in physical pixels: its rows and the gaps between
/// them, each rounded exactly as `walk` places them.
fn listHeight(rows: ListRows, scale: f32) f32 {
    const span: f32 = @floatFromInt(rows.span);
    const row = @round(rows.height * scale);
    const gap = @round(@max(rows.gap, 0) * scale);
    return span * row + (span - 1) * gap;
}

/// Fill in everything about one node that is not its rectangle.
fn describe(
    world: *const World,
    entity: Entity,
    kind: Kind,
    raw_rect: Rect,
    rect: Rect,
    scale: f32,
    options: Options,
) std.mem.Allocator.Error!Node {
    const theme = options.theme;
    var node = Node{
        .entity = entity,
        .kind = kind,
        .name = world.getName(entity) orelse "",
        .rect = rect,
        .content = rect,
    };
    switch (kind) {
        .screen => {},
        .panel => {
            const panel = world.getComponent(entity, components.Panel).?;
            // A panel takes a style only when it names one: a layout box is a
            // panel too, and must not turn into a picture frame.
            const look = theme.style(panel.getStyle());
            const fill = firstOf(panel.getColor(), if (look) |found| found.getColor() else "");
            node.color = theme.color(fill, "surface");
            node.border_color = theme.color(panel.getBorderColor(), fill);
            node.border = @round(panel.border * scale);
            node.radius = @round(theme.radiusOf(panel.radius) * scale);
            node.texture = firstOf(panel.getImage(), if (look) |found| found.getImage() else "");
            node.image_slice = sanePositive(if (panel.image_slice > 0) panel.image_slice else if (look) |found| found.image_slice else 0, theme_mod.max_style_size);
            node.image_inset = @round(node.image_slice * scale);
            const glow = if (panel.glow > 0) panel.glow else if (look) |found| found.glow else 0;
            node.glow = glowPixels(glow, scale);
            const own_glow_color = firstOf(panel.getGlowColor(), if (look) |found| found.getGlowColor() else "");
            node.glow_color = if (own_glow_color.len != 0)
                theme.color(own_glow_color, "accent")
            else if (node.border > 0 and node.border_color[3] > 0) node.border_color else node.color;
            node.glow_strength = glowStrength(0, look);
            // Inset from the unrounded box and snap once: rounding the outer
            // box and the padding separately can pinch the inner box 2 px
            // smaller than a child authored to `width - 2 * padding`.
            const padding = @max(theme.paddingOf(panel.padding), 0) * scale;
            const snapped = raw_rect.inset(padding, padding).snapped();
            // `@max` then `@min`, not `std.math.clamp`, which asserts its
            // bounds are ordered: no box can stop a screen from laying out.
            const left = @min(@max(snapped.x, rect.x), rect.right());
            const right = @min(@max(snapped.right(), left), rect.right());
            const top = @min(@max(snapped.y, rect.y), rect.bottom());
            const bottom = @min(@max(snapped.bottom(), top), rect.bottom());
            node.content = .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
        },
        .bar => {
            const bar = world.getComponent(entity, components.Bar).?;
            node.color = theme.color(bar.getColor(), "surface");
            node.border_color = theme.color(bar.getFillColor(), "accent");
            node.radius = @round(theme.radiusOf(bar.radius) * scale);
            node.fill = bar.fraction();
            node.fill_rect = fillRect(rect, node.fill, bar.direction);
        },
        .image => {
            const image = world.getComponent(entity, components.Image).?;
            node.texture = image.getTexture();
            node.fit = image.fit;
            node.color = theme.color(image.getTint(), "#ffffffff");
            node.radius = @round(theme.radiusOf(image.radius) * scale);
        },
        .button => {
            const button = world.getComponent(entity, components.Button).?;
            var base_color = theme.color(button.getColor(), "surface");
            if (button.hovered and button.enabled) {
                // Brighten slightly on pointer hover for immediate tactile feedback.
                base_color = .{
                    @min(base_color[0] * 1.15 + 0.05, 1.0),
                    @min(base_color[1] * 1.15 + 0.05, 1.0),
                    @min(base_color[2] * 1.15 + 0.05, 1.0),
                    base_color[3],
                };
            }
            node.color = base_color;
            node.text = button.getText();
            applyLook(&node, theme, scale, .{
                .size = button.text_size,
                .color = button.getTextColor(),
                .glow = button.glow,
                .glow_color = button.getGlowColor(),
                .glow_strength = button.glow_strength,
            }, styleOf(theme, button.getStyle(), "button"), if (button.enabled) "text" else "muted");
            // A disabled button reads as disabled whatever its style says.
            if (!button.enabled and button.getTextColor().len == 0) node.text_color = theme.muted;
            node.align_x = 0.5;
            node.wrap = false;
            node.radius = @round(theme.radiusOf(button.radius) * scale);
            node.focusable = button.focusable and button.enabled and button.visible;
            node.enabled = button.enabled;
            node.focused = options.focus == entity;
            node.hovered = button.hovered and button.enabled;
            node.border_color = theme.focus;
            node.border = if (node.focused) @round(theme.focus_ring * scale) else 0;
        },
        .text => {
            const text = world.getComponent(entity, components.Text).?;
            node.text = text.getText();
            applyLook(&node, theme, scale, .{
                .size = text.text_size,
                .color = text.getColor(),
                .bold = text.weight == .bold,
                .outline = text.outline,
                .outline_color = text.getOutlineColor(),
                .shadow = text.shadow,
                .font = text.getFont(),
                .glow = text.glow,
                .glow_color = text.getGlowColor(),
                .glow_strength = text.glow_strength,
            }, styleOf(theme, text.getStyle(), "text"), "text");
            node.align_x = switch (text.text_align) {
                .left => 0,
                .center => 0.5,
                .right => 1,
            };
            node.wrap = text.wrap;
        },
        // Its rows are buttons of their own; the widget draws only the
        // editor's placeholder, below.
        .save_slots, .level_select, .setting, .credits, .settings_page => {},
    }
    if (kind == .save_slots) {
        const slots = world.getComponent(entity, components.SaveSlots).?;
        if (!slots.expanded) {
            // A screen FILE (the editor, a file measured with no session): the
            // rows do not exist yet, so show where they will be.
            node.text = if (slots.mode == .latest)
                slots.getRowText()
            else if (slots.getEmptyText().len != 0) slots.getEmptyText() else placeholder_line;
            node.text_size = @round(theme.textSizeOf(0) * scale);
            node.text_color = theme.color("muted", "muted");
            node.border_color = theme.color("muted", "muted");
            node.border = strokePixels(1, scale);
            node.radius = @round(theme.radiusOf(-1) * scale);
            node.wrap = false;
            node.align_x = 0.5;
            node.font = theme.getFont();
        }
    }
    // The level select, a setting and the credits: their rows are made when a
    // screen is SHOWN; a screen file in the editor shows where they will be.
    const placeholder: ?[]const u8 = switch (kind) {
        .level_select => if (world.getComponent(entity, components.LevelSelect).?.expanded) null else "Levels",
        .setting => blk: {
            const setting = world.getComponent(entity, components.Setting).?;
            break :blk if (setting.expanded) null else setting.getLabel();
        },
        .credits => if (world.getComponent(entity, components.Credits).?.expanded) null else "Credits",
        .settings_page => if (world.getComponent(entity, components.SettingsPage).?.expanded) null else "Settings",
        else => null,
    };
    if (placeholder) |line| {
        node.text = line;
        node.text_size = @round(theme.textSizeOf(0) * scale);
        node.text_color = theme.color("muted", "muted");
        node.border_color = theme.color("muted", "muted");
        node.border = strokePixels(1, scale);
        node.radius = @round(theme.radiusOf(-1) * scale);
        node.wrap = false;
        node.align_x = 0.5;
        node.font = theme.getFont();
    }
    if (node.text.len != 0) {
        if (options.measure) |measure| {
            node.text_width = measure.call(measure.ctx, node.text, node.text_size, node.font);
        }
    }
    return node;
}

/// The filled part of a bar, for a fraction and a direction.
pub fn fillRect(rect: Rect, fraction: f32, direction: ui_common.Direction) Rect {
    const share = std.math.clamp(fraction, 0, 1);
    return switch (direction) {
        .left_to_right => .{ .x = rect.x, .y = rect.y, .w = @round(rect.w * share), .h = rect.h },
        .right_to_left => blk: {
            const wide = @round(rect.w * share);
            break :blk .{ .x = rect.right() - wide, .y = rect.y, .w = wide, .h = rect.h };
        },
        .bottom_to_top => blk: {
            const tall = @round(rect.h * share);
            break :blk .{ .x = rect.x, .y = rect.bottom() - tall, .w = rect.w, .h = tall };
        },
        .top_to_bottom => .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @round(rect.h * share) },
    };
}

test {
    _ = @import("layout_tests.zig");
}
