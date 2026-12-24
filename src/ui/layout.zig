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
//! A `Panel` whose `layout` is `column` or `row` overrides its children's
//! main-axis placement: they are stacked `gap` apart and **centred as a group**
//! inside the padded box (or put where its `justify` says), each still aligned on
//! the cross axis by its own anchor; a `grid` lays them in lines of cells the same
//! way. That is the whole flow model; a panel whose `scroll` is on moves all of it
//! up or left inside its own box and shows only what falls there.
//!
//! One widget places its children itself: a `SaveSlots` (the slot picker,
//! `save_slots.zig`) stacks the rows it made **from its top**, each the full
//! width and one row tall, `gap` apart -- a list, not a menu to centre. A `List`
//! draws its first child once for every row in sight (`list_layout.zig`).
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
const enlarge_mod = @import("enlarge.zig");
const theme_mod = @import("theme.zig");
const strings_mod = @import("strings.zig");
const look_mod = @import("look.zig");
const words = @import("words.zig");
const window_layout = @import("window_layout.zig");
const data = @import("data.zig");
const conditions = @import("conditions.zig");
const fonts_mod = @import("fonts.zig");
const font_metrics = @import("font_metrics.zig");
const text_lines = @import("text_lines.zig");
const bidi = @import("bidi.zig");
const view_mod = @import("view.zig");
const kept_mod = @import("kept.zig");
const list_layout = @import("list_layout.zig");
const field_layout = @import("field_layout.zig");
const value_layout = @import("value_layout.zig");
const bar_layout = @import("bar_layout.zig");
const icon_layout = @import("icon_layout.zig");
const rich_layout = @import("rich_layout.zig");
const BarShape = @import("../components/bar.zig").Shape;
const popup_mod = @import("popup.zig");
const tips_mod = @import("tips.zig");
const carry = @import("carry.zig");
const carry_layout = @import("carry_layout.zig");
const motions_mod = @import("motions.zig");
const motion_layout = @import("motion_layout.zig");
const model_layout = @import("model_layout.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const Theme = theme_mod.Theme;
pub const Color = theme_mod.Color;
pub const Anchor = ui_common.Anchor;
pub const Box = ui_common.Box;
pub const List = components.List;

/// The height a screen is authored against (the same reference the HUD uses).
pub const reference_height: f32 = 1080;

/// How deep a screen's tree may go before the walk gives up. A screen is a
/// menu, not a document.
pub const max_depth: u16 = 12;

/// The least a finger hits, physical pixels (WCAG 2.2, "target size").
pub const finger: f32 = 24;
/// The scale of the smallest window somebody plays in; a smaller picture is only looked at.
const smallest_played: f32 = 0.3;

/// The least that what the engine itself makes to press is tall, a window's title or a
/// column's: a theme made them for a bigger window.
pub fn leastPressed(scale: f32) f32 {
    return @ceil(finger * @min(scale / smallest_played, 1));
}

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

    /// Whether a point is on it, its edges included.
    pub fn holds(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and x <= self.right() and y >= self.y and y <= self.bottom();
    }

    pub fn moved(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }

    /// What two boxes share; a box of no size when they do not touch.
    pub fn meet(self: Rect, other: Rect) Rect {
        const left = @max(self.x, other.x);
        const top = @max(self.y, other.y);
        return .{
            .x = left,
            .y = top,
            .w = @max(@min(self.right(), other.right()) - left, 0),
            .h = @max(@min(self.bottom(), other.bottom()) - top, 0),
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
    /// Many things of one kind, drawn through a template (`list_layout.zig`).
    list,
    /// Where a player types (`field_layout.zig`).
    field,
    /// What a player sets a value with (`value_layout.zig`).
    slider,
    toggle,
    tabs,
    dropdown,
    /// A 3D model, live (`model_layout.zig`).
    model,
    /// A piece of a widget that is no widget: a list's row, a scroll bar's thumb
    /// (`Node.part`).
    part,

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
            .list => "List",
            .field => "TextField",
            .slider => "Slider",
            .toggle => "Toggle",
            .tabs => "Tabs",
            .dropdown => "Dropdown",
            .model => "ModelView",
            .part => "Part",
        };
    }
};

/// Which piece a `.part` node is. A painter draws them all alike (the box, the
/// picture, then the words); the input and the lint tell them apart.
pub const Part = enum {
    none,
    /// The box behind one row of a list, and what has the focus of a row.
    row,
    /// The ring round the row with the focus, over what is in the row.
    row_ring,
    /// One value of a table's row that has no template.
    cell,
    /// A table's header, and one column's title in it.
    header,
    header_cell,
    /// What a list says when it has nothing to show.
    empty,
    scroll_track,
    scroll_thumb,
    /// What a field holds: the box behind what is chosen, its words, the line under
    /// what is half typed, and the caret.
    chosen,
    words,
    underline,
    caret,
    /// A stretch of a rich text that is pressed: `Node.leads_to` says where to.
    link,
    /// A slider's: the whole of its way, how much of it the number is, and the knob. The
    /// knob is a switch's too, and the dot of a radio button.
    track,
    filled,
    knob,
    /// The box a tick is in, the ring of a radio button, a switch's track.
    box,
    /// One of a row of tabs, and the picture before its words.
    tab,
    picture,
    /// The list that is open over the screen, and one line of it (`popup.zig`).
    popup,
    option,
    /// The box of what a widget says of itself (`tips.zig`).
    tip,
    /// The box of the row that is in the hand (`carry_layout.zig`).
    held,
    /// The bar over a player's window, its lock or its cross, and the corner it is made
    /// bigger at or an edge that lights up (`window_layout.zig`).
    title_bar,
    window_button,
    window_grip,
};

/// A small drawing beside or instead of words, which needs no font to have it.
pub const Mark = enum {
    none,
    /// Triangles: sorted up or down, a list that opens.
    up,
    down,
    left,
    right,
    /// Yes: a tick box that is on, the line of a drop-down that is chosen.
    tick,
    /// A window's: it goes, it stays where it is, it does not, and its corner.
    cross,
    lock,
    unlock,
    grip,
};

/// Words that know where they stand: one line, or one stretch of a line.
pub const Run = struct {
    text: []const u8,
    /// From the node's left and top to the line's, physical pixels.
    x: f32,
    y: f32,
    w: f32,
};

/// **How a painter draws what moves** (`motion_paint.zig`): so many times its size, so many
/// pixels away, and how much of it is seen. Everything else a node says is of the widget
/// at rest, which is where it is pressed.
pub const Drawn = struct {
    zoom: f32 = 1,
    by: [2]f32 = .{ 0, 0 },
    seen: f32 = 1,

    /// The biggest anything is drawn: far past what still fits any window.
    pub const max_zoom: f32 = 1000;

    pub fn isRest(self: *const Drawn) bool {
        return self.zoom == 1 and self.by[0] == 0 and self.by[1] == 0 and self.seen == 1;
    }

    /// Held to what can be drawn, as `Rect.bounded` holds a box: two slides of 3e38 px are
    /// an infinite way, and a widget that grows in one that grows has no end either.
    pub fn bounded(self: Drawn) Drawn {
        return .{
            .zoom = if (std.math.isNan(self.zoom)) 1 else std.math.clamp(self.zoom, 0, max_zoom),
            .by = .{ boundedCoordinate(self.by[0]), boundedCoordinate(self.by[1]) },
            .seen = self.seen,
        };
    }

    /// Where a rectangle of the widget at rest is drawn.
    pub fn of(self: *const Drawn, rect: Rect) Rect {
        if (self.zoom == 1 and self.by[0] == 0 and self.by[1] == 0) return rect;
        return .{ .x = rect.x * self.zoom + self.by[0], .y = rect.y * self.zoom + self.by[1], .w = rect.w * self.zoom, .h = rect.h * self.zoom };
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
    part: Part = .none,
    /// The entity's name, borrowed from the world.
    name: []const u8 = "",
    /// The list it is in a row of, that row's identity in its table (0 for none)
    /// and its place among the rows shown.
    list: Entity = sparse_set.null_entity,
    row: u32 = 0,
    row_index: u32 = 0,
    /// Which piece of its widget it is, for one that is pressed by itself (`Spot.piece`).
    piece: u32 = 0,
    /// It is over everything else on every screen: the list that is open, a tooltip.
    over: bool = false,
    /// It is only looked at: what is under it is pointed at and pressed through it.
    is_ghost: bool = false,
    /// It is gone, and is drawn until its way out is over (`motion_layout.zig`).
    leaves: bool = false,
    drawn: Drawn = .{},
    /// It is no more than looked at but says something of itself, so the keys and a pad
    /// come to it for that.
    tells: bool = false,
    /// It can be dragged; and what it says, as a slot, to what is, and whether that would
    /// go here if it were let go now.
    lifts: bool = false,
    offer: carry.Answer = .none,
    is_wanted: bool = false,
    /// The widget's box, physical pixels.
    rect: Rect = .{},
    /// What its children are placed against (a `Panel`'s padded box).
    content: Rect = .{},
    /// What of it can be seen, when it is in something that scrolls: nothing is
    /// drawn or pressed outside it. Null is no limit.
    clip: ?Rect = null,
    /// Which way what is in it scrolls.
    scroll: ui_common.ScrollMode = .none,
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
    /// The same words already in lines and in their places: what is drawn when
    /// there is any (`text` is then only what they say).
    runs: []const Run = &.{},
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
    /// How tall its lines are, where its words are pieces of their own.
    text_height: f32 = 0,
    /// How many pixels of its words an ellipsis stands for, where they had less room.
    cut: f32 = 0,
    /// Its words are drawn by pieces of their own (`rich_layout.zig`): `text` is only
    /// what they say.
    words_apart: bool = false,
    /// What a link stands for.
    leads_to: []const u8 = "",
    /// An `Image`'s texture path, or a `Panel`'s picture, borrowed.
    texture: []const u8 = "",
    /// A `Panel`'s picture: the border kept unstretched, in the picture's own
    /// pixels, and how wide that border is drawn here (physical pixels). 0
    /// covers the box with the whole picture.
    image_slice: f32 = 0,
    image_inset: f32 = 0,
    fit: ui_common.Fit = .contain,
    /// An `Image` that is `contain`: how many pixels of the window one of the picture's own
    /// takes at most. 0 is as many as fill the box, which an icon does.
    most: f32 = 0,
    /// Off for a picture of a game made with 1.0, which is drawn as 1.0 drew it
    /// (`Theme.draws_as_written`): never bigger than its own pixels, and a panel's not cut.
    as_written: bool = true,
    /// A small drawing in the words' colour, and where.
    mark: Mark = .none,
    mark_rect: Rect = .{},
    /// A `Bar`: how full it reads, 0…1, and the filled rectangle. A `Slider`: how far
    /// its number is on its way.
    fill: f32 = 0,
    fill_rect: Rect = .{},
    /// A round `Bar`, and its filled part: what of it `content` holds, from where to
    /// where in turns from the top (`arc.zig`), how wide a ring is, and whether its ends
    /// are round.
    shape: BarShape = .bar,
    turns: [2]f32 = .{ 0, 0 },
    thickness: f32 = 0,
    rounded: bool = false,
    /// What a widget that holds a value holds: a slider's number, 1 for a toggle that is
    /// on, the place of the chosen tab or option from 0 (−1 for none).
    value: f64 = 0,
    /// A `Button`: state the theme draws differently.
    focused: bool = false,
    hovered: bool = false,
    focusable: bool = false,
    enabled: bool = true,
    /// A row of a list that is chosen.
    selected: bool = false,
    /// A `Screen`: how much it darkens what is behind it.
    dim: f32 = 0,
    /// A 3D model: what there is to see. The three after it are of the frame that is
    /// painted: how long its screen has been there, how far it has turned by itself, and
    /// which of the host's pictures it is, from 1 (`gpu/model_views.zig`).
    model: ?*const model_layout.Look = null,
    seconds: f64 = 0,
    turned: f32 = 0,
    picture: u32 = 0,

    /// Whether it belongs to a row of a list, and not to the list's header.
    pub fn isInRow(self: *const Node) bool {
        return self.list != sparse_set.null_entity and self.row < view_mod.first_piece;
    }

    /// Whether any of it is in sight.
    pub fn isSeen(self: *const Node) bool {
        const clip = self.clip orelse return true;
        const rect = self.drawn.of(self.rect);
        return rect.x < clip.right() and rect.right() > clip.x and
            rect.y < clip.bottom() and rect.bottom() > clip.y;
    }

    /// Whether a point is on what is seen of it.
    pub fn isUnder(self: *const Node, x: f32, y: f32) bool {
        return self.rect.holds(x, y) and (self.clip == null or self.clip.?.holds(x, y));
    }

    /// The same node somewhere else, a whole number of pixels away.
    pub fn moved(self: Node, dx: f32, dy: f32) Node {
        var out = self;
        out.rect = self.rect.moved(dx, dy);
        out.content = self.content.moved(dx, dy);
        out.fill_rect = self.fill_rect.moved(dx, dy);
        out.mark_rect = self.mark_rect.moved(dx, dy);
        if (self.clip) |clip| out.clip = clip.moved(dx, dy);
        return out;
    }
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

pub const Edges = @import("edges.zig").Edges;

/// **The window as a widget with `safe_area` knows it**: without its `edges`, and no wider
/// than the theme's `max_aspect` allows, in the middle.
pub fn clearOf(theme: *const Theme, edges: Edges, window: Rect) Rect {
    var clear = edges.within(window);
    const widest = clear.h * theme.max_aspect;
    if (theme.max_aspect > 0 and clear.w > widest) {
        clear.x += (clear.w - widest) / 2;
        clear.w = widest;
    }
    return clear;
}

pub const Options = struct {
    /// The window, in physical pixels.
    width: u32,
    height: u32,
    edges: Edges = .{},
    theme: *const Theme,
    /// Which widget has the focus (`sparse_set.null_entity` for none).
    focus: Entity = sparse_set.null_entity,
    measure: ?Measure = null,
    /// How much larger than its maker drew it, words, pictures and the room
    /// round them alike (`enlarge.zig`): the window is that much smaller to it.
    enlarged: f32 = 1,
    /// Whoever says how much, for a screen that is kept (`kept.zig`).
    enlarge: ?enlarge_mod.Ask = null,
    /// What the player is doing with the screen: scrolled, chosen, pointed at.
    /// Null draws it untouched.
    view: ?*view_mod.View = null,
    /// Rows laid out before, for this window's size (`kept.zig`).
    kept: ?*kept_mod.Kept = null,
    /// Where words and looks made for a node live; the nodes borrow from it.
    /// Null for a caller that wants rectangles only: a list then shows its
    /// template once, and no node carries `runs`.
    arena: ?std.mem.Allocator = null,
    /// Memory that is free again when the layout is done; null makes its own.
    working: ?std.mem.Allocator = null,
    /// The tables the lists show.
    data: ?*const data.Store = null,
    fonts: ?*fonts_mod.Fonts = null,
    strings: ?*const strings_mod.Table = null,
    /// Whoever knows a `{name}` that is not a row's, and a number that moves when
    /// one of its answers the screen shows does (`view.OutsideNames`). Without
    /// one a widget shows what `bindings.resolve` last wrote in it.
    outside: ?words.Outside = null,
    outside_hash: u64 = 0,
    /// Moves when the theme, the strings or the fonts change.
    environment: u64 = 0,
    /// The screen's file is being looked at, not played: everything on it shows,
    /// and it `draws_templates`.
    is_design: bool = false,
    /// A list whose table is not there shows its template once, as it is written.
    draws_templates: bool = false,
    /// The game is stopped, and no frame comes: nothing takes time. What comes is there
    /// at once, and what goes is gone (`motion_layout.zig`).
    is_stopped: bool = false,
};

/// The smallest words are drawn, in pixels, however small the window.
pub const min_text_size: f32 = 6;

/// The size words are drawn at when `size` is asked for: a painter's fonts come in
/// whole pixels.
pub fn drawnSize(size: f32) f32 {
    return @floor(std.math.clamp(size, min_text_size, 4096));
}

/// Pixels per authored pixel for a window this tall.
pub fn scaleFor(height: u32) f32 {
    return @as(f32, @floatFromInt(height)) / reference_height;
}

/// The same in a game whose theme is `theme`: a window narrower than its `min_width` has
/// that many authored pixels across, and everything in it is smaller.
pub fn scaleOf(theme: *const Theme, width: u32, height: u32) f32 {
    const tall = scaleFor(height);
    if (!(theme.min_width > 0)) return tall;
    return @min(tall, @as(f32, @floatFromInt(width)) / theme.min_width);
}

pub const strokePixels = look_mod.strokePixels;
pub const glowPixels = look_mod.glowPixels;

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
    if (world.getComponent(entity, components.List) != null) return .list;
    if (world.getComponent(entity, components.TextField) != null) return .field;
    if (world.getComponent(entity, components.Slider) != null) return .slider;
    if (world.getComponent(entity, components.Toggle) != null) return .toggle;
    if (world.getComponent(entity, components.Tabs) != null) return .tabs;
    if (world.getComponent(entity, components.Dropdown) != null) return .dropdown;
    if (world.getComponent(entity, components.ModelView) != null) return .model;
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
    // What is made on the way and thrown away with it: sizes of what is `fit`.
    var own_working = std.heap.ArenaAllocator.init(allocator);
    defer own_working.deinit();
    const working = options.working orelse own_working.allocator();
    var fits: Fits = .empty;
    var pass = Pass{
        .allocator = allocator,
        .arena = options.arena orelse working,
        .working = working,
        .world = world,
        .options = &options,
        .scale = scaleOf(options.theme, options.width, options.height) * options.enlarged,
        .out = out,
        .fits = &fits,
        .scope = .{ .outside = options.outside, .strings = options.strings },
    };
    const clear = clearOf(options.theme, options.edges, window);
    if (!std.meta.eql(clear, window)) pass.clear = clear;
    motion_layout.begin(&pass);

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
        const index = out.items.len - 1;
        try motion_layout.meet(&pass, root, .screen, window);
        try pass.walk(root, index, window, .absolute, 0);
        motion_layout.close(&pass, root, index);
    } else {
        // No `Screen` root: every widget with no widget parent is laid out against
        // the window. That is what an editor previewing one widget file sees.
        try pass.walk(sparse_set.null_entity, null, window, .absolute, 0);
    }
    // What comes up over the screen comes up where it can be seen.
    const seen = options.edges.within(window);
    try tips_mod.markTellers(&pass);
    try popup_mod.layoutPopup(&pass, seen);
    try tips_mod.layoutTips(&pass, seen);
    try carry_layout.finish(&pass);
    motion_layout.finish(&pass);
}

/// How a widget places its children: a `Panel`'s own four, plus the slot
/// picker's list (internal -- it is not a value a `Panel` can take).
const Flow = enum { absolute, column, row, grid, list };

/// Sizes of what is as big as what is in it, by widget, the room it had and
/// which way it is measured.
pub const Fits = std.AutoHashMapUnmanaged(struct { entity: Entity, room: [2]u32, open: [2]bool }, [2]f32);

/// Which row of which list a widget is drawn for.
pub const RowTag = struct {
    list: Entity = sparse_set.null_entity,
    identity: u32 = 0,
    index: u32 = 0,
    /// What the row as a whole is doing: everything in it looks chosen when the
    /// row is.
    states: theme_mod.States = .empty,

    pub fn isNone(self: RowTag) bool {
        return self.list == sparse_set.null_entity;
    }
};

/// **One walk over a screen's widgets**, or over a list's template for one row.
pub const Pass = struct {
    /// The node list's own.
    allocator: std.mem.Allocator,
    /// What the nodes borrow from: words with values in them, mixed looks, runs.
    arena: std.mem.Allocator,
    /// What nobody needs once the walk is over.
    working: std.mem.Allocator,
    world: *const World,
    options: *const Options,
    scale: f32,
    out: *std.ArrayList(Node),
    fits: *Fits,
    scope: words.Scope,
    row: RowTag = .{},
    /// In how many lists' rows this is, a tooltip counted as one: 0 is the screen itself.
    within: u8 = 0,
    clip: ?Rect = null,
    /// The window as what keeps clear of its edges knows it (`clearOf`), when that is not
    /// all of it.
    clear: ?Rect = null,
    /// A widget that looks chosen whatever it says itself: the card of a tooltip that is
    /// kept.
    chosen: Entity = sparse_set.null_entity,
    /// What moves on the screen, while something does and this layout is the player's own.
    moves: ?*motions_mod.Motions = null,

    pub const Error = std.mem.Allocator.Error;

    /// `parent`'s children in the scene tree's order — its `Children` list, or,
    /// for no parent, the world's roots (`World.appendRoots`) — the ones that are
    /// widgets and are shown.
    ///
    /// ⚠ Not by id. It used to be, and a menu reordered in the tree kept its old
    /// order on screen: the tree, the scene file and the game disagreed about
    /// which button came first.
    fn childrenOf(self: *Pass, parent: Entity) Error![]Entity {
        var children: std.ArrayList(Entity) = .empty;
        if (parent == sparse_set.null_entity) {
            try self.world.appendRoots(self.working, &children);
        } else {
            try children.appendSlice(self.working, self.world.getChildren(parent) orelse &.{});
        }
        var kept: usize = 0;
        for (children.items) |entity| {
            if (kindOf(self.world, entity) == null) continue;
            if (!self.isShown(entity)) continue;
            children.items[kept] = entity;
            kept += 1;
        }
        return children.items[0..kept];
    }

    /// Is this widget (and every widget above it) drawn? A slot picker with
    /// nothing to show is not: it takes no room, so a column closes up around it.
    pub fn isShown(self: *Pass, entity: Entity) bool {
        const box = boxOf(self.world, entity) orelse return false;
        if (self.world.getComponent(entity, components.SaveSlots)) |slots| {
            if (slots.collapsed) return false;
        }
        if (!box.visible) return false;
        const shown = self.world.getComponent(entity, components.ShowWhen) orelse return true;
        return shown.effect != .show or self.holds(shown);
    }

    /// Whether what a widget waits for is so. A file being looked at shows
    /// everything, or half of it could not be edited.
    fn holds(self: *Pass, shown: *const components.ShowWhen) bool {
        if (self.options.is_design) return true;
        return conditions.met(shown.getWhen(), &self.scope);
    }

    fn walk(self: *Pass, parent: Entity, parent_index: ?usize, box: Rect, flow: Flow, depth: u16) Error!void {
        if (depth >= max_depth) return;
        var children = if (self.moves == null) try self.childrenOf(parent) else try motion_layout.childrenOf(self, parent);
        if (children.len == 0) return;
        if (flow == .absolute) try window_layout.inOrder(self, children);
        const going = if (self.moves == null) null else try motion_layout.takeOut(self, &children);
        const panel = if (parent == sparse_set.null_entity) null else self.world.getComponent(parent, components.Panel);
        const scroll: ui_common.ScrollMode = if (panel) |found| found.scroll else .none;
        if (scroll != .none) return self.walkArea(parent, parent_index, children, going, box, flow, scroll, depth);

        const rects = try self.working.alloc(Rect, children.len);
        const sizes = try self.sizesOf(children, parent, box, flow, .{ false, false });
        self.arrange(parent, children, sizes, box, flow, rects);
        for (children, rects, 0..) |entity, rect, place| {
            if (going) |list| try motion_layout.emitGoing(self, list, place, parent_index, depth);
            try self.emit(entity, parent_index, rect, depth);
        }
        if (going) |list| try motion_layout.emitGoing(self, list, children.len, parent_index, depth);
    }

    /// The children of a panel that scrolls: laid out in as much room as they
    /// need, moved by how far it is scrolled, and seen through its box.
    fn walkArea(
        self: *Pass,
        parent: Entity,
        parent_index: ?usize,
        children: []const Entity,
        going: ?[]const motion_layout.Going,
        box: Rect,
        flow: Flow,
        scroll: ui_common.ScrollMode,
        depth: u16,
    ) Error!void {
        var room = box;
        var sizes = try self.sizesOf(children, parent, room, flow, .{ false, false });
        const rects = try self.working.alloc(Rect, children.len);
        var extent = self.extentOf(parent, children, sizes, room, flow, rects);
        const bar = self.barRoom();
        // A bar takes its room from what it scrolls, which can make that need the
        // other bar: twice round settles both.
        var bars: [2]bool = .{ false, false };
        for (0..2) |_| {
            const needs = [2]bool{
                scroll.isHorizontal() and extent[0] > room.w + 0.5,
                scroll.isVertical() and extent[1] > room.h + 0.5,
            };
            if (needs[0] == bars[0] and needs[1] == bars[1]) break;
            bars = .{ bars[0] or needs[0], bars[1] or needs[1] };
            room = .{
                .x = box.x,
                .y = box.y,
                .w = @max(box.w - (if (bars[1]) bar else 0), 0),
                .h = @max(box.h - (if (bars[0]) bar else 0), 0),
            };
            sizes = try self.sizesOf(children, parent, room, flow, .{ false, false });
            extent = self.extentOf(parent, children, sizes, room, flow, rects);
        }

        var area = room;
        if (flow != .absolute) {
            if (scroll.isHorizontal()) area.w = @max(room.w, extent[0]);
            if (scroll.isVertical()) area.h = @max(room.h, extent[1]);
        }
        self.arrange(parent, children, sizes, area, flow, rects);
        var state: view_mod.Area = .{};
        const live: ?*view_mod.Area = if (self.options.view) |view| try view.areaOf(parent) else null;
        const held = live orelse &state;
        if (live == null or self.options.kept == null or self.options.kept.?.leads) {
            held.x.measure(extent[0] / self.scale, room.w / self.scale);
            held.y.measure(extent[1] / self.scale, room.h / self.scale);
        }
        const dx: f32 = if (scroll.isHorizontal()) @floatCast(@round(@min(held.x.offset * self.scale, @max(extent[0] - room.w, 0)))) else 0;
        const dy: f32 = if (scroll.isVertical()) @floatCast(@round(@min(held.y.offset * self.scale, @max(extent[1] - room.h, 0)))) else 0;

        const outer = self.clip;
        // A ring or a border at the very edge of the room is not cut in half.
        const spill = @round(self.options.theme.focus_ring * self.scale);
        const frame = if (parent_index) |index| self.out.items[index].rect else box;
        self.clip = seenThrough(outer, room.inset(-spill, -spill).meet(frame));
        for (children, rects, 0..) |entity, rect, place| {
            if (going) |list| try motion_layout.emitGoing(self, list, place, parent_index, depth);
            try self.emit(entity, parent_index, rect.moved(-dx, -dy), depth);
        }
        if (going) |list| try motion_layout.emitGoing(self, list, children.len, parent_index, depth);
        self.clip = outer;

        if (bars[1]) try self.addBar(parent, parent_index, depth, .{ .x = box.right() - bar, .y = room.y, .w = bar, .h = room.h }, &held.y, true);
        if (bars[0]) try self.addBar(parent, parent_index, depth, .{ .x = room.x, .y = box.bottom() - bar, .w = room.w, .h = bar }, &held.x, false);
    }

    /// How much of a box its scroll bar takes: the bar and a little air beside it.
    pub fn barRoom(self: *Pass) f32 {
        return self.barWidth() + @round(bar_air * self.scale);
    }

    fn barWidth(self: *Pass) f32 {
        const style = self.options.theme.style("scroll_bar");
        const authored = if (style) |found| (if (found.size > 0) found.size else bar_width) else bar_width;
        return @max(@round(authored * self.scale), 2);
    }

    /// A scroll bar in `room`, which is as long as what it scrolls: the track,
    /// then the thumb.
    pub fn addBar(self: *Pass, owner: Entity, parent_index: ?usize, depth: u16, room: Rect, scroll: *const view_mod.Scroll, is_vertical: bool) Error!void {
        const theme = self.options.theme;
        const wide = self.barWidth();
        const track: Rect = if (is_vertical)
            .{ .x = room.right() - wide, .y = room.y, .w = wide, .h = room.h }
        else
            .{ .x = room.x, .y = room.bottom() - wide, .w = room.w, .h = wide };
        const long: f32 = if (is_vertical) track.h else track.w;
        const thumb = scroll.thumb(long / self.scale);
        const start: f32 = @floatCast(@round(thumb.start * self.scale));
        const length: f32 = @floatCast(@round(thumb.length * self.scale));
        var states: theme_mod.States = .empty;
        if (self.options.view) |view| {
            const spot = view_mod.Spot{ .entity = owner, .row = if (is_vertical) view_mod.vertical_bar else view_mod.horizontal_bar };
            if (view.hover.is(spot)) states.insert(.hover);
            if (view.pressed.is(spot)) states.insert(.pressed);
        }
        const look = try self.lookOf("scroll_bar", states);
        const radius = if (look) |found| (if (found.radius >= 0) @round(found.radius * self.scale) else @floor(wide / 2)) else @floor(wide / 2);
        var node = Node{
            .entity = owner,
            .parent = parent_index,
            .depth = depth,
            .kind = .part,
            .part = .scroll_track,
            .name = self.world.getName(owner) orelse "",
            .row = if (is_vertical) view_mod.vertical_bar else view_mod.horizontal_bar,
            .rect = track.bounded().snapped(),
            .clip = self.clip,
            .radius = radius,
            .color = if (look != null and look.?.fill_len != 0) theme.color(look.?.getFill(), "") else look_mod.faded(theme.surface, 0.5),
        };
        node.content = node.rect;
        try self.out.append(self.allocator, node);
        node.part = .scroll_thumb;
        node.rect = if (is_vertical)
            .{ .x = node.rect.x, .y = node.rect.y + start, .w = node.rect.w, .h = length }
        else
            .{ .x = node.rect.x + start, .y = node.rect.y, .w = length, .h = node.rect.h };
        node.content = node.rect;
        const thumb_color = if (look) |found| found.getColor() else "";
        node.color = theme.color(thumb_color, "muted");
        const says_more = if (theme.styleIn("scroll_bar", .hover) != null) true else false;
        if (!says_more and (states.contains(.hover) or states.contains(.pressed))) node.color = look_mod.brighter(node.color);
        node.hovered = states.contains(.hover);
        try self.out.append(self.allocator, node);
    }

    /// One widget at `raw`, then everything in it.
    pub fn emit(self: *Pass, entity: Entity, parent_index: ?usize, raw: Rect, depth: u16) Error!void {
        const kind = kindOf(self.world, entity) orelse return;
        if (self.moves == null) return self.emitKind(entity, kind, parent_index, raw, depth);
        const index = self.out.items.len;
        try motion_layout.meet(self, entity, kind, raw);
        try self.emitKind(entity, kind, parent_index, raw, depth);
        motion_layout.close(self, entity, index);
    }

    fn emitKind(self: *Pass, entity: Entity, kind: Kind, parent_index: ?usize, raw: Rect, depth: u16) Error!void {
        const window = if (kind == .panel) self.world.getComponent(entity, components.Window) else null;
        const raw_rect = if (window) |own| (try window_layout.placed(self, entity, own, raw.bounded())).bounded() else raw.bounded();
        const rect = raw_rect.snapped();
        const grows = (kind == .panel or kind == .text) and self.growsDown(entity);
        var node = try self.describe(entity, kind, if (grows) roomIn(raw_rect, rect) else raw_rect, rect);
        node.parent = parent_index;
        node.depth = depth;
        node.clip = self.clip;
        node.list = self.row.list;
        node.row = self.row.identity;
        node.row_index = self.row.index;
        if (kind != .list and kind != .screen) try self.markDrag(entity, kind, &node);
        const picture = if (kind == .button) try icon_layout.place(self, self.world.getComponent(entity, components.Button).?, &node) else null;
        // Words that turn are put in their order here: a painter only draws.
        if (kind != .field and node.runs.len == 0 and self.options.arena != null and self.turnsWords(node.text)) try self.setRuns(&node, rect, .show);
        try self.out.append(self.allocator, node);
        const index = self.out.items.len - 1;
        if (picture) |found| {
            try self.out.append(self.allocator, found);
            self.out.items[index + 1].parent = index;
            self.out.items[index + 1].depth = depth + 1;
        }
        if (kind == .list) return list_layout.layoutList(self, entity, index, depth + 1);
        if (kind == .field) return field_layout.layoutField(self, entity, index, depth + 1);
        if (value_layout.isOne(kind)) try value_layout.layoutPieces(self, entity, index, depth + 1);
        if (kind == .text) {
            const text = self.world.getComponent(entity, components.Text).?;
            if (text.rich) try rich_layout.layoutPieces(self, text, index, depth + 1);
        }
        if (kind == .bar) {
            const bar = self.world.getComponent(entity, components.Bar).?;
            if (bar_layout.isOne(bar)) try bar_layout.layoutPieces(self, bar, index, depth + 1);
        }
        const flow: Flow = switch (kind) {
            .panel => flowOf(self.world.getComponent(entity, components.Panel).?),
            .save_slots, .level_select, .credits, .settings_page => .list,
            else => .absolute,
        };
        const own = window orelse return self.walk(entity, index, self.out.items[index].content, flow, depth + 1);
        const seen = self.clip;
        const inside = try window_layout.layoutBar(self, own, index, depth + 1);
        // One made smaller than what is in it shows a part of that.
        if (own.resizes) self.clip = seenThrough(seen, inside);
        try self.walk(entity, index, self.out.items[index].content, flow, depth + 1);
        self.clip = seen;
        try window_layout.layoutGrip(self, own, index, depth + 1);
    }

    /// Whether a widget is as tall as what is in it, or as what a row gives it that is.
    fn growsDown(self: *const Pass, entity: Entity) bool {
        const box = boxOf(self.world, entity) orelse return false;
        return box.height_mode == .fit or box.height_mode == .fill;
    }

    /// Whether a widget that is no list can be dragged, and what it says to what is.
    fn markDrag(self: *Pass, entity: Entity, kind: Kind, node: *Node) Error!void {
        node.lifts = carry_layout.canTake(self, entity, &self.scope);
        const answer = carry_layout.answerOf(self, entity, null, 0);
        if (answer == .none) return;
        const style = switch (kind) {
            .panel => self.world.getComponent(entity, components.Panel).?.getStyle(),
            .button => firstLine(self.world.getComponent(entity, components.Button).?.getStyle(), "button"),
            else => "",
        };
        const view = self.options.view.?;
        const spot = view_mod.Spot{ .entity = entity, .row = self.row.identity };
        carry_layout.mark(self, node, answer, try self.plainLine(style), view.wanted.is(spot));
    }

    /// How big each of `children` is in `box`, in physical pixels. `open` says
    /// which way the parent is as big as what is in it.
    fn sizesOf(self: *Pass, children: []const Entity, parent: Entity, box: Rect, flow: Flow, open: [2]bool) Error![][2]f32 {
        const sizes = try self.working.alloc([2]f32, children.len);
        var room = box;
        if (flow == .grid) {
            // A percentage is of one cell when the grid says how many there are.
            const panel = self.world.getComponent(parent, components.Panel).?;
            if (panel.across > 0) {
                const across: f32 = @floatFromInt(@min(panel.across, max_across));
                room.w = @max((box.w - self.gapOf(parent) * (across - 1)) / across, 0);
            }
        }
        for (children, sizes) |entity, *size| size.* = try self.sizeOf(entity, .{ .box = self.clearFor(entity, parent) orelse room, .open = open });
        const along: usize = switch (flow) {
            .column => 1,
            .row => 0,
            else => return sizes,
        };
        if (!open[along]) try self.shareOut(children, sizes, room, along, self.gapOf(parent), open);
        return sizes;
    }

    /// The window as this child of `parent` knows it, when that is another than there is:
    /// one that keeps clear of the edges, right on the screen.
    fn clearFor(self: *const Pass, entity: Entity, parent: Entity) ?Rect {
        const clear = self.clear orelse return null;
        if (parent != sparse_set.null_entity and self.world.getComponent(parent, components.Screen) == null) return null;
        const place = boxOf(self.world, entity) orelse return null;
        return if (place.safe_area) clear else null;
    }

    /// The children of a column or a row that `fill` it get what the others leave,
    /// alike, and each at least its own `size`.
    fn shareOut(self: *Pass, children: []const Entity, sizes: [][2]f32, room: Rect, along: usize, gap: f32, open: [2]bool) Error!void {
        const least = try self.working.alloc(?f32, children.len);
        var sharing: usize = 0;
        var left = (if (along == 0) room.w else room.h) - gap * @as(f32, @floatFromInt(children.len -| 1));
        for (children, sizes, least) |entity, size, *own| {
            const box = boxOf(self.world, entity) orelse Box{};
            const mode = if (along == 0) box.width_mode else box.height_mode;
            own.* = if (mode == .fill) @max(box.size[along], 0) * self.scale else null;
            if (own.* == null) left -= size[along] else sharing += 1;
        }
        // One that needs more than its share takes it, and the rest share what is
        // left then: settled after as many rounds as there are such ones.
        var share: f32 = 0;
        while (sharing > 0) {
            share = @max(left, 0) / @as(f32, @floatFromInt(sharing));
            var is_settled = true;
            for (children, sizes, least) |entity, *size, *own| {
                const needs = own.* orelse continue;
                if (needs <= share) continue;
                size.* = try self.sizeOf(entity, .{ .box = room, .open = open, .along = along, .given = needs });
                left -= needs;
                own.* = null;
                sharing -= 1;
                is_settled = false;
            }
            if (is_settled) break;
        }
        for (children, sizes, least) |entity, *size, own| {
            if (own != null) size.* = try self.sizeOf(entity, .{ .box = room, .open = open, .along = along, .given = share });
        }
    }

    /// The space a flow parent puts between children, in physical pixels.
    fn gapOf(self: *Pass, parent: Entity) f32 {
        const panel = self.world.getComponent(parent, components.Panel) orelse return 0;
        return @max(panel.gap, 0) * self.scale;
    }

    /// How a grid's cells are: all as big as the biggest child.
    const Cells = struct {
        across: usize,
        lines: usize,
        size: [2]f32,

        fn of(sizes: []const [2]f32, across: i32, gap: f32, wide: f32) Cells {
            var size: [2]f32 = .{ 0, 0 };
            for (sizes) |one| size = .{ @max(size[0], one[0]), @max(size[1], one[1]) };
            const count: usize = if (across > 0)
                @intCast(@min(across, max_across))
            else
                fitting(wide, size[0], gap, sizes.len);
            return .{ .across = count, .lines = (sizes.len + count - 1) / count, .size = size };
        }

        fn extent(self: Cells, gap: f32) [2]f32 {
            const across: f32 = @floatFromInt(self.across);
            const lines: f32 = @floatFromInt(self.lines);
            return .{ across * self.size[0] + (across - 1) * gap, lines * self.size[1] + (lines - 1) * gap };
        }
    };

    /// How big `children` are together, laid in `box`. Uses `rects` for the ones
    /// that place themselves.
    fn extentOf(self: *Pass, parent: Entity, children: []const Entity, sizes: []const [2]f32, box: Rect, flow: Flow, rects: []Rect) [2]f32 {
        var out: [2]f32 = .{ 0, 0 };
        const count: f32 = @floatFromInt(children.len);
        const gap = self.gapOf(parent);
        switch (flow) {
            .column => {
                for (sizes) |size| out = .{ @max(out[0], size[0]), out[1] + size[1] };
                out[1] += gap * (count - 1);
            },
            .row => {
                for (sizes) |size| out = .{ out[0] + size[0], @max(out[1], size[1]) };
                out[0] += gap * (count - 1);
            },
            .grid => out = Cells.of(sizes, self.world.getComponent(parent, components.Panel).?.across, gap, box.w).extent(gap),
            .absolute, .list => {
                self.arrange(parent, children, sizes, box, flow, rects);
                for (rects) |rect| out = .{ @max(out[0], rect.right() - box.x), @max(out[1], rect.bottom() - box.y) };
            },
        }
        return out;
    }

    /// **Where each child goes in `box`**, unrounded.
    fn arrange(self: *Pass, parent: Entity, children: []const Entity, sizes: []const [2]f32, box: Rect, flow: Flow, rects: []Rect) void {
        const theme = self.options.theme;
        const scale = self.scale;
        // A column or a row places the group along the main axis; everything else
        // lets each child place itself.
        var cursor: f32 = 0;
        var gap: f32 = 0;
        var row_height: f32 = 0;
        var cells: Cells = undefined;
        var justify: ui_common.Justify = .center;
        var cell_gap: f32 = 0;
        if (self.world.getComponent(parent, components.Panel)) |panel| justify = panel.justify;
        switch (flow) {
            .absolute => {},
            .list => {
                // A list's rows (the slot picker's, the level select's, the
                // credits'): from the top, a row tall, `gap` apart.
                const rows = listRowsOf(self.world, parent, theme);
                row_height = @round(rows.height * scale);
                gap = @round(@max(rows.gap, 0) * scale);
                cursor = box.y;
            },
            .column, .row => {
                gap = self.gapOf(parent);
                const axis: usize = if (flow == .column) 1 else 0;
                var total: f32 = 0;
                for (sizes) |size| total += size[axis];
                total += gap * @as(f32, @floatFromInt(children.len -| 1));
                const start = if (flow == .column) box.y else box.x;
                const long = if (flow == .column) box.h else box.w;
                cursor = switch (justify) {
                    .center => start + (long - total) / 2,
                    .start, .spread => start,
                    .end => start + long - total,
                };
                if (justify == .spread and long > total) {
                    const count: f32 = @floatFromInt(children.len);
                    if (children.len > 1) gap += (long - total) / (count - 1) else cursor = start + (long - total) / 2;
                }
            },
            .grid => {
                gap = self.gapOf(parent);
                cell_gap = gap;
                const panel = self.world.getComponent(parent, components.Panel).?;
                cells = Cells.of(sizes, panel.across, gap, box.w);
                const extent = cells.extent(gap);
                const free = [2]f32{ box.w - extent[0], box.h - extent[1] };
                const share: f32 = switch (justify) {
                    .center => 0.5,
                    .start, .spread => 0,
                    .end => 1,
                };
                cells.size[0] = @max(cells.size[0], 0);
                cursor = box.x + free[0] * share;
                row_height = box.y + free[1] * share;
                if (justify == .spread and cells.across > 1 and free[0] > 0) cell_gap += free[0] / @as(f32, @floatFromInt(cells.across - 1));
            },
        }

        for (children, sizes, rects, 0..) |entity, size, *rect, index| {
            const place = boxOf(self.world, entity) orelse Box{};
            const area = if (place.safe_area)
                (self.clearFor(entity, parent) orelse box).inset(theme.safe_area_x * scale, theme.safe_area_y * scale)
            else
                box;
            switch (flow) {
                .list => {
                    rect.* = .{ .x = box.x, .y = cursor, .w = box.w, .h = row_height };
                    cursor += row_height + gap;
                },
                .column => {
                    const x = area.x + place.anchor.fractionX() * area.w - place.pivot.fractionX() * size[0] + place.offset[0] * scale;
                    rect.* = .{ .x = x, .y = cursor + place.offset[1] * scale, .w = size[0], .h = size[1] };
                    cursor += size[1] + gap;
                },
                .row => {
                    const y = area.y + place.anchor.fractionY() * area.h - place.pivot.fractionY() * size[1] + place.offset[1] * scale;
                    rect.* = .{ .x = cursor + place.offset[0] * scale, .y = y, .w = size[0], .h = size[1] };
                    cursor += size[0] + gap;
                },
                .grid => {
                    const column: f32 = @floatFromInt(index % cells.across);
                    const down: f32 = @floatFromInt(index / cells.across);
                    const x = cursor + column * (cells.size[0] + cell_gap);
                    const y = row_height + down * (cells.size[1] + gap);
                    rect.* = .{
                        .x = x + place.anchor.fractionX() * cells.size[0] - place.pivot.fractionX() * size[0] + place.offset[0] * scale,
                        .y = y + place.anchor.fractionY() * cells.size[1] - place.pivot.fractionY() * size[1] + place.offset[1] * scale,
                        .w = size[0],
                        .h = size[1],
                    };
                },
                .absolute => rect.* = .{
                    .x = area.x + place.anchor.fractionX() * area.w - place.pivot.fractionX() * size[0] + place.offset[0] * scale,
                    .y = area.y + place.anchor.fractionY() * area.h - place.pivot.fractionY() * size[1] + place.offset[1] * scale,
                    .w = size[0],
                    .h = size[1],
                },
            }
        }
    }

    /// What a widget is measured in.
    pub const Room = struct {
        box: Rect,
        /// Which way the parent is as big as what is in it: a `fill` counts as a
        /// `fit` there, or it would take all there is to have.
        open: [2]bool = .{ false, false },
        /// What a column or a row shared out to it, along `along`.
        along: usize = 0,
        given: ?f32 = null,
    };

    /// A widget's size in physical pixels. A pixel lane of 0 takes the theme's
    /// default for that widget (a button's height, a bar's height); a percent lane
    /// is a share of the parent; a `fit` one is as big as what is in it.
    pub fn sizeOf(self: *Pass, entity: Entity, room: Room) Error![2]f32 {
        const world = self.world;
        const theme = self.options.theme;
        const scale = self.scale;
        const parent = room.box;
        var box = boxOf(world, entity) orelse return .{ 0, 0 };
        if (room.open[0] and box.width_mode == .fill) box.width_mode = .fit;
        if (room.open[1] and box.height_mode == .fill) box.height_mode = .fit;
        var defaults: [2]f32 = .{ 0, 0 };
        if (world.getComponent(entity, components.Button) != null) defaults[1] = theme.button_height;
        if (world.getComponent(entity, components.Bar) != null) defaults[1] = theme.bar_height;
        // A setting is one row: as tall as the button its value is.
        if (world.getComponent(entity, components.Setting) != null) defaults[1] = theme.button_height;
        if (world.getComponent(entity, components.TextField)) |field| defaults[1] = theme.button_height * @as(f32, if (field.multiline) 3 else 1);
        if (value_layout.defaultHeight(world, entity)) |buttons| defaults[1] = theme.button_height * buttons;
        var width = switch (box.width_mode) {
            .pixels => (if (box.size[0] > 0) box.size[0] else defaults[0]) * scale,
            .percent => parent.w * box.size[0] / 100.0,
            .fit => box.size[0] * scale,
            .fill => @max(if (room.along == 0) room.given orelse parent.w else parent.w, box.size[0] * scale),
        };
        var height = switch (box.height_mode) {
            .pixels => (if (box.size[1] > 0) box.size[1] else defaults[1]) * scale,
            .percent => parent.h * box.size[1] / 100.0,
            .fit => box.size[1] * scale,
            .fill => @max(if (room.along == 1) room.given orelse parent.h else parent.h, box.size[1] * scale),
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
        if (box.width_mode == .fit or box.height_mode == .fit) {
            // In the whole pixels it is drawn in at the least: with the part of one more
            // that is lost there, a line breaks earlier than it was measured to.
            const natural = try self.naturalSize(entity, .{
                if (box.width_mode == .fit) parent.w else @floor(width),
                if (box.height_mode == .fit) parent.h else height,
            }, .{ box.width_mode == .fit, box.height_mode == .fit });
            if (box.width_mode == .fit) width = @max(width, natural[0]);
            if (box.height_mode == .fit) height = @max(height, natural[1]);
        }
        return .{ @max(width, 0), @max(height, 0) };
    }

    /// **How big a widget is by itself**, with `room` to break its lines in, and
    /// `open` where that is what is asked.
    fn naturalSize(self: *Pass, entity: Entity, room: [2]f32, open: [2]bool) Error![2]f32 {
        const held = try self.fits.getOrPut(self.working, .{ .entity = entity, .room = .{ @bitCast(room[0]), @bitCast(room[1]) }, .open = open });
        if (held.found_existing) return held.value_ptr.*;
        held.value_ptr.* = .{ 0, 0 };
        const size = try self.measureNatural(entity, room, open);
        // Fetched again: what is in it was measured meanwhile.
        self.fits.getPtr(.{ .entity = entity, .room = .{ @bitCast(room[0]), @bitCast(room[1]) }, .open = open }).?.* = size;
        return size;
    }

    fn measureNatural(self: *Pass, entity: Entity, room: [2]f32, open: [2]bool) Error![2]f32 {
        const kind = kindOf(self.world, entity) orelse return .{ 0, 0 };
        switch (kind) {
            .text, .button => {
                const box = Rect{ .w = room[0], .h = room[1] };
                var node = try self.describeAs(entity, kind, box, box, .measuring);
                if (node.words_apart) return rich_layout.naturalSize(self, &node, self.world.getComponent(entity, components.Text).?, room[0]);
                var wide: f32 = 0;
                for (node.runs) |run| wide = @max(wide, run.w);
                const metrics = self.metricsOf(&node);
                const lines: f32 = @floatFromInt(@max(node.runs.len, 1));
                var words_size = [2]f32{ @ceil(wide), @ceil(metrics.lineHeight(node.text_size) * lines) };
                if (kind == .text) return words_size;
                const button = self.world.getComponent(entity, components.Button).?;
                words_size = icon_layout.withPicture(self, button, &node, words_size);
                const look = try self.lookOf(firstLine(button.getStyle(), "button"), .empty);
                const authored: f32 = if (look) |found| (if (found.padding >= 0) found.padding else self.options.theme.padding) else self.options.theme.padding;
                const padding = @round(authored * self.scale);
                return .{ words_size[0] + padding * 2, @max(words_size[1] + padding, @round(self.options.theme.button_height * self.scale)) };
            },
            .panel => {
                const panel = self.world.getComponent(entity, components.Panel).?;
                const padding = @max(try self.paddingOf(panel), 0) * self.scale;
                const bar = if (self.world.getComponent(entity, components.Window)) |own| try window_layout.barSize(self, own) else .{ 0, 0 };
                // In whole pixels, as the drawn one has it (`roomIn`).
                const whole = Rect{ .w = room[0], .h = room[1] };
                const inner = Rect{ .w = insetWithin(whole, whole, padding).w, .h = @max(room[1] - padding * 2 - bar[1], 0) };
                const children = try self.childrenOf(entity);
                if (children.len == 0) return .{ @max(padding * 2, bar[0]), padding * 2 + bar[1] };
                const flow = flowOf(panel);
                const sizes = try self.sizesOf(children, entity, inner, flow, open);
                const rects = try self.working.alloc(Rect, children.len);
                const extent = self.extentOf(entity, children, sizes, inner, flow, rects);
                return .{ @max(@ceil(extent[0] + padding * 2), bar[0]), @ceil(extent[1] + padding * 2 + bar[1]) };
            },
            .list => return list_layout.naturalSize(self, entity, room),
            .field => {
                const box = Rect{ .w = room[0], .h = room[1] };
                const node = try self.describeAs(entity, kind, box, box, .measuring);
                return field_layout.naturalSize(self, &node, entity, if (open[0]) 0 else room[0]);
            },
            .slider, .toggle, .tabs, .dropdown => return value_layout.naturalSize(self, entity, kind, room),
            else => return .{ 0, 0 },
        }
    }

    /// The inset a panel gives its children, in pixels at 1080p.
    fn paddingOf(self: *Pass, panel: *const components.Panel) Error!f32 {
        if (panel.padding >= 0) return panel.padding;
        const look = try self.lookOf(panel.getStyle(), .empty);
        return self.options.theme.paddingOf(if (look) |found| found.padding else -1);
    }

    /// The style called `name` in these states, for as long as the nodes live.
    pub fn lookOf(self: *Pass, name: []const u8, states: theme_mod.States) Error!?*const theme_mod.Style {
        const theme = self.options.theme;
        // Rectangles only: nothing the nodes borrow may be made here.
        if (states.eql(.empty) or self.options.arena == null) return theme.style(name);
        var mixed: theme_mod.Style = undefined;
        const found = theme.look(name, states, &mixed) orelse return null;
        if (found != &mixed) return found;
        const kept = try self.arena.create(theme_mod.Style);
        kept.* = mixed;
        return kept;
    }

    /// The face a node's words are measured with.
    pub fn metricsOf(self: *Pass, node: *const Node) font_metrics.Metrics {
        if (self.options.fonts) |fonts| return fonts.find(node.font, node.bold);
        return font_metrics.builtin(std.mem.eql(u8, node.font, "mono"), node.bold);
    }

    /// **A widget's line as it reads here**: its key looked up and its values in
    /// it, in the nodes' own memory. In a list's row the values are the row's.
    pub fn line(self: *Pass, text: []const u8) Error![]const u8 {
        if (text.len == 0 or !self.fillsLines()) return text;
        return self.withValues(strings_mod.spoken(self.scope.strings, text));
    }

    /// The same for what nobody reads: a style's name, a colour, a picture's file, a value.
    /// A made-up longer language (`languages.Long`) leaves it as it is.
    pub fn plainLine(self: *Pass, text: []const u8) Error![]const u8 {
        if (text.len == 0 or !self.fillsLines()) return text;
        return self.withValues(if (self.scope.strings) |table| table.written(text) else text);
    }

    fn withValues(self: *Pass, source: []const u8) Error![]const u8 {
        // A row outlives a change to the world its widgets' words are in; the
        // screen's own nodes do not.
        if (self.scope.row == null and std.mem.indexOfScalar(u8, source, '{') == null) return source;
        var buffer: [data.max_text_len + 1024]u8 = undefined;
        return self.arena.dupe(u8, words.into(&buffer, source, &self.scope));
    }

    /// The same for the words a widget says, whose numbers may be on their way
    /// (`motions.zig`).
    fn saidLine(self: *Pass, entity: Entity, text: []const u8) Error![]const u8 {
        const counter = motion_layout.counterOf(self, entity);
        if (counter) |*found| self.scope.counts = found;
        defer self.scope.counts = null;
        return self.line(text);
    }

    /// The same for a line with marks in it (`rich.zig`), where a value brings none of
    /// its own: `[b]` in a player's name is written as it is. `shown` is what stands
    /// there when no lines are made here.
    pub fn richLine(self: *Pass, text: []const u8, shown: []const u8) Error![]const u8 {
        if (!self.fillsLines()) return shown;
        const outer = self.scope.rich;
        self.scope.rich = true;
        defer self.scope.rich = outer;
        return self.line(text);
    }

    /// The same for a picture's file, which is none when a value in it is nothing.
    pub fn pictureLine(self: *Pass, text: []const u8) Error![]const u8 {
        return if (words.lacks(text, &self.scope)) "" else self.plainLine(text);
    }

    /// Whether lines are made here: in a list's row, in a tooltip, and on a screen whose
    /// host answers for its names. Elsewhere a widget shows what was found for it
    /// (`bindings.zig`), or what is written.
    pub fn fillsLines(self: *const Pass) bool {
        return self.scope.row != null or self.scope.compares or (self.options.outside != null and self.options.arena != null);
    }

    /// Whether `text` is Hebrew or Arabic that is read from the right here
    /// (`Theme.draws_as_written`).
    fn turnsWords(self: *const Pass, text: []const u8) bool {
        return self.options.theme.draws_as_written and bidi.isNeeded(text);
    }

    /// **The words of `node`, in lines and in their places** in `box`, which is all of
    /// the node or the part of it that its words have: broken to fit when it wraps, cut
    /// with an ellipsis when it says so. Lines that do not fit start at the top, so the
    /// first ones are the ones read.
    pub fn setRuns(self: *Pass, node: *Node, box: Rect, overflow: ui_common.Overflow) Error!void {
        if (node.text.len == 0) return;
        const metrics = self.metricsOf(node);
        node.text_size = drawnSize(node.text_size);
        const size = node.text_size;
        var lines: std.ArrayList(text_lines.Line) = .empty;
        const room = if (node.wrap) box.w else std.math.inf(f32);
        const turns = self.turnsWords(node.text);
        try text_lines.wrapAs(self.working, metrics, node.text, size, room, turns, &lines);
        const tall = metrics.lineHeight(size);
        const runs = try self.arena.alloc(Run, lines.items.len);
        const top = box.y - node.rect.y + @max(0, (box.h - tall * @as(f32, @floatFromInt(lines.items.len))) / 2);
        const left = box.x - node.rect.x;
        const levels: bidi.Levels = if (turns) try bidi.levelsOf(self.working, node.text, .by_first_letter) else .{};
        for (lines.items, runs, 0..) |found, *run, index| {
            var text = found.of(node.text);
            var wide = found.width;
            const is_cut = overflow == .dots and wide > box.w;
            if (is_cut) {
                node.cut = @max(node.cut, wide - box.w);
                text = try self.dotted(metrics, text, size, box.w);
                wide = metrics.width(text, size);
            }
            if (turns) {
                // In the order it stands on the glass, which is all a painter knows.
                const look = bidi.Look{ .metrics = metrics, .size = size };
                const line_of = if (is_cut)
                    try bidi.lineOf(self.arena, text, 0, text.len, try bidi.levelsOf(self.working, text, .by_first_letter), look)
                else
                    try bidi.lineOf(self.arena, node.text, found.start, found.end, levels, look);
                text = line_of.drawn;
                wide = line_of.width;
            }
            run.* = .{
                .text = text,
                .x = @round(left + @max(box.w - wide, 0) * node.align_x),
                .y = @round(top + tall * @as(f32, @floatFromInt(index))),
                .w = wide,
            };
        }
        node.runs = runs;
    }

    /// As much of `text` as fits `room`, and `…`.
    fn dotted(self: *Pass, metrics: font_metrics.Metrics, text: []const u8, size: f32, room: f32) Error![]const u8 {
        const dots = "\u{2026}";
        const left = room - metrics.width(dots, size);
        var pen = font_metrics.Pen{ .metrics = metrics, .size = size };
        var end: usize = 0;
        while (end < text.len) {
            const length = pen.step(text[end..]);
            if (pen.x > left) break;
            end += length;
        }
        return std.mem.concat(self.arena, u8, &.{ std.mem.trimEnd(u8, text[0..end], " \t"), dots });
    }

    /// What a widget is doing now: its row's states and its own.
    pub fn statesOf(self: *Pass, entity: Entity) theme_mod.States {
        var states = self.row.states;
        const spot = view_mod.Spot{ .entity = entity, .row = self.row.identity };
        if (self.options.view) |view| {
            if (view.hover.is(spot)) states.insert(.hover);
            if (view.pressed.is(spot)) states.insert(.pressed);
        }
        if (entity != sparse_set.null_entity and self.isFocusOn(spot)) states.insert(.focus);
        if (entity != sparse_set.null_entity and entity == self.chosen) states.insert(.selected);
        if (entity != sparse_set.null_entity) if (carry_layout.stateOf(carry_layout.answerOf(self, entity, null, 0))) |state| states.insert(state);
        const shown = self.world.getComponent(entity, components.ShowWhen) orelse return states;
        switch (shown.effect) {
            .show => {},
            .enable => if (!self.holds(shown)) states.insert(.disabled),
            .select => if (!self.options.is_design and self.holds(shown)) states.insert(.selected),
        }
        return states;
    }

    fn describe(self: *Pass, entity: Entity, kind: Kind, raw_rect: Rect, rect: Rect) Error!Node {
        return self.describeAs(entity, kind, raw_rect, rect, .drawing);
    }

    /// Fill in everything about one node that is not its rectangle.
    fn describeAs(self: *Pass, entity: Entity, kind: Kind, raw_rect: Rect, rect: Rect, purpose: enum { drawing, measuring }) Error!Node {
        const world = self.world;
        const theme = self.options.theme;
        const scale = self.scale;
        const in_row = self.scope.row != null;
        var node = Node{
            .entity = entity,
            .kind = kind,
            .name = world.getName(entity) orelse "",
            .rect = rect,
            .content = rect,
        };
        if (in_row) node.name = try self.arena.dupe(u8, node.name);
        const states = self.statesOf(entity);
        switch (kind) {
            .screen, .part => {},
            .panel => {
                const panel = world.getComponent(entity, components.Panel).?;
                // A panel takes a style only when it names one: a layout box is a
                // panel too, and must not turn into a picture frame.
                const look = try self.lookOf(try self.plainLine(panel.getStyle()), states);
                const styled = if (look) |found| look_mod.firstOf(found.getFill(), found.getColor()) else "";
                look_mod.applyBox(&node, theme, scale, .{
                    .fill = look_mod.firstOf(try self.plainLine(panel.getColor()), styled),
                    .border = panel.border,
                    .border_color = try self.plainLine(panel.getBorderColor()),
                    .radius = panel.radius,
                    .image = try self.pictureLine(panel.getImage()),
                    .image_slice = panel.image_slice,
                    .glow = panel.glow,
                    .glow_color = panel.getGlowColor(),
                }, look, "surface");
                node.as_written = theme.draws_as_written;
                // Inset from the unrounded box and snap once: rounding the outer
                // box and the padding separately can pinch the inner box 2 px
                // smaller than a child authored to `width - 2 * padding`.
                const padding = @max(if (panel.padding >= 0) panel.padding else theme.paddingOf(if (look) |found| found.padding else -1), 0) * scale;
                node.content = insetWithin(raw_rect, rect, padding);
                node.scroll = panel.scroll;
            },
            .bar => {
                const bar = world.getComponent(entity, components.Bar).?;
                node.fill = self.barShare(entity, bar);
                if (bar_layout.isOne(bar)) {
                    try bar_layout.describe(self, &node, bar);
                } else {
                    node.color = theme.color(try self.plainLine(bar.getColor()), "surface");
                    node.border_color = theme.color(try self.plainLine(bar.getFillColor()), "accent");
                    node.radius = @round(theme.radiusOf(bar.radius) * scale);
                    node.fill_rect = fillRect(rect, node.fill, bar.direction);
                }
            },
            .image => {
                const image = world.getComponent(entity, components.Image).?;
                node.texture = try self.pictureLine(image.getTexture());
                node.fit = image.fit;
                // A picture smaller than its box keeps its own size, and beside everything
                // else it is as big in a window of 4K as in one of 1080p.
                node.most = @max(scale, 1);
                node.as_written = theme.draws_as_written;
                node.color = theme.color(try self.plainLine(image.getTint()), "#ffffffff");
                node.radius = @round(theme.radiusOf(image.radius) * scale);
            },
            .button => try self.describeButton(&node, entity, states, purpose == .measuring),
            .text => {
                const text = world.getComponent(entity, components.Text).?;
                node.words_apart = text.rich;
                node.text = if (text.rich) "" else if (self.fillsLines()) try self.saidLine(entity, text.getTemplate()) else text.getText();
                look_mod.applyWords(&node, theme, scale, .{
                    .size = text.text_size,
                    .color = try self.plainLine(text.getColor()),
                    .bold = text.weight == .bold,
                    .outline = text.outline,
                    .outline_color = text.getOutlineColor(),
                    .shadow = text.shadow,
                    .font = text.getFont(),
                    .glow = text.glow,
                    .glow_color = text.getGlowColor(),
                    .glow_strength = text.glow_strength,
                }, try self.lookOf(firstLine(try self.plainLine(text.getStyle()), "text"), states), "text");
                node.align_x = switch (text.text_align) {
                    .left => 0,
                    .center => 0.5,
                    .right => 1,
                };
                node.wrap = text.wrap;
                if (states.contains(.disabled) and text.getColor().len == 0) node.text_color = theme.muted;
                // Words are put in lines here only where their size matters to
                // something else, or a row keeps them: every other text is broken
                // by the painter, as it always was.
                const fits_words = text.width_mode == .fit or text.height_mode == .fit or text.overflow != .show;
                if (text.height_mode == .fit or text.height_mode == .fill) {
                    // Its lines were counted in this much room, and break there.
                    node.content.w = @min(raw_rect.w, rect.w);
                    node.content.x += @round((rect.w - node.content.w) * node.align_x);
                }
                if (purpose == .measuring or ((in_row or fits_words) and self.options.arena != null)) {
                    try self.setRuns(&node, node.content, if (purpose == .measuring) .show else text.overflow);
                }
            },
            // Its rows are buttons of their own; the widget draws only the
            // editor's placeholder, below.
            .save_slots, .level_select, .setting, .credits, .settings_page => {},
            .list => {
                const list = world.getComponent(entity, components.List).?;
                const look = try self.lookOf(firstLine(list.getStyle(), "list"), states);
                const styled = if (look) |found| look_mod.firstOf(found.getFill(), found.getColor()) else "";
                look_mod.applyBox(&node, theme, scale, .{ .fill = styled }, look, "none");
                const padding = if (list.padding >= 0) list.padding else if (look) |found| @max(found.padding, 0) else 0;
                node.content = insetWithin(raw_rect, rect, padding * scale);
                node.scroll = .vertical;
            },
            .field => try field_layout.describe(self, &node, entity, states),
            .slider, .toggle, .tabs, .dropdown => try value_layout.describe(self, &node, entity, kind, states),
            .model => try model_layout.describe(self, &node, entity, states),
        }
        self.addPlaceholder(&node, entity, kind);
        if (node.text.len != 0) {
            if (self.options.measure) |measure| {
                node.text_width = measure.call(measure.ctx, node.text, node.text_size, node.font);
            }
        }
        return node;
    }

    fn describeButton(self: *Pass, node: *Node, entity: Entity, given: theme_mod.States, is_measuring: bool) Error!void {
        const theme = self.options.theme;
        const scale = self.scale;
        const in_row = self.scope.row != null;
        const button = self.world.getComponent(entity, components.Button).?;
        var states = given;
        // Outside a list the pointer's mark is on the button itself.
        if (button.hovered and !in_row) states.insert(.hover);
        if (!button.enabled) states.insert(.disabled);
        const enabled = !states.contains(.disabled);
        const own_style = try self.plainLine(button.getStyle());
        const style = firstLine(own_style, "button");
        const look = try self.lookOf(style, states);
        const own_color = try self.plainLine(button.getColor());
        look_mod.applyBox(node, theme, scale, .{ .fill = own_color, .radius = button.radius }, look, "surface");
        if (!theme.draws_as_written) {
            node.texture = "";
            node.image_slice = 0;
            node.image_inset = 0;
        }
        // The light of a button is its words', not its box's.
        const says = if (look) |found| found.border > 0 else false;
        node.hovered = states.contains(.hover) and enabled;
        // Brighten slightly on pointer hover for immediate tactile feedback.
        if (node.hovered and theme.styleIn(style, .hover) == null) node.color = look_mod.brighter(node.color);
        node.text = if (self.fillsLines()) try self.saidLine(entity, button.getLabel()) else button.getText();
        const own_words = try self.plainLine(button.getTextColor());
        look_mod.applyWords(node, theme, scale, .{
            .size = button.text_size,
            .color = own_words,
            .glow = button.glow,
            .glow_color = button.getGlowColor(),
            .glow_strength = button.glow_strength,
        }, look, if (enabled) "text" else "muted");
        // A disabled button reads as disabled whatever its style says.
        if (!enabled and own_words.len == 0 and theme.styleIn(style, .disabled) == null) node.text_color = theme.muted;
        node.align_x = 0.5;
        node.wrap = false;
        node.focusable = button.focusable and enabled and button.visible;
        node.enabled = enabled;
        node.focused = self.isFocusHere(entity);
        if (node.focused and theme.styleIn(style, .focus) == null) {
            node.border_color = theme.focus;
            node.border = @round(theme.focus_ring * scale);
        } else if (!says) {
            node.border_color = theme.focus;
            node.border = 0;
        }
        const fits_words = button.width_mode == .fit or button.height_mode == .fit;
        if (is_measuring or ((in_row or fits_words) and self.options.arena != null)) try self.setRuns(node, node.rect, .show);
    }

    /// Whether the focus is on this very widget: in this row, when it is in one.
    pub fn isFocusHere(self: *Pass, entity: Entity) bool {
        return self.isFocusOn(.{ .entity = entity, .row = self.row.identity });
    }

    pub fn isFocusOn(self: *Pass, spot: view_mod.Spot) bool {
        if (self.options.focus != spot.entity) return false;
        const view = self.options.view orelse return spot.row == 0 and spot.piece == 0;
        return view.focus_row == spot.row and view.focus_piece == spot.piece;
    }

    /// How full a bar is: in a row its source is the row's own value.
    fn barShare(self: *Pass, entity: Entity, bar: *const components.Bar) f32 {
        const counter = motion_layout.counterOf(self, entity);
        if (self.scope.row == null and counter == null) return bar.fraction();
        var filled = bar.*;
        if (self.valueInRow(bar)) |value| {
            var buffer: [words.value_room]u8 = undefined;
            filled.value = @floatCast(value);
            filled.resolved = true;
            if (words.single(bar.getMaxSource(), &self.scope, &buffer)) |top| if (top.asNumber()) |number| {
                filled.top = @floatCast(number);
                filled.has_top = true;
            };
        }
        if (filled.resolved) if (counter) |*found| if (found.running("value", filled.value)) |number| {
            filled.value = @floatCast(number);
        };
        return filled.fraction();
    }

    /// The number a bar in a list's row shows; null for one that is in none.
    pub fn valueInRow(self: *Pass, bar: *const components.Bar) ?f64 {
        if (self.scope.row == null) return null;
        var buffer: [words.value_room]u8 = undefined;
        const value = words.single(bar.getSource(), &self.scope, &buffer) orelse return null;
        return value.asNumber() orelse 0;
    }

    /// The level select, a setting, the slots, the credits and the settings page: their
    /// rows are made when a screen is SHOWN; a screen FILE (the editor, a file measured
    /// with no session) shows where they will be.
    fn addPlaceholder(self: *Pass, node: *Node, entity: Entity, kind: Kind) void {
        const world = self.world;
        const theme = self.options.theme;
        const said: []const u8 = switch (kind) {
            .save_slots => blk: {
                const slots = world.getComponent(entity, components.SaveSlots).?;
                if (slots.expanded) return;
                if (slots.mode == .latest) break :blk slots.getRowText();
                break :blk if (slots.getEmptyText().len != 0) slots.getEmptyText() else placeholder_line;
            },
            .level_select => if (world.getComponent(entity, components.LevelSelect).?.expanded) return else "Levels",
            .setting => blk: {
                const setting = world.getComponent(entity, components.Setting).?;
                if (setting.expanded) return;
                break :blk setting.getLabel();
            },
            .credits => if (world.getComponent(entity, components.Credits).?.expanded) return else "Credits",
            .settings_page => if (world.getComponent(entity, components.SettingsPage).?.expanded) return else "Settings",
            // The game's entity is not there while the screen's own file is open.
            .model => blk: {
                const name = world.getComponent(entity, components.ModelView).?.getEntity();
                if (!self.options.is_design or name.len == 0) return;
                break :blk name;
            },
            else => return,
        };
        node.text = said;
        node.text_size = @round(theme.textSizeOf(0) * self.scale);
        node.text_color = theme.color("muted", "muted");
        node.border_color = theme.color("muted", "muted");
        node.border = look_mod.strokePixels(1, self.scale);
        node.radius = @round(theme.radiusOf(-1) * self.scale);
        node.wrap = false;
        node.align_x = 0.5;
        node.font = theme.getFont();
    }
};

/// A scroll bar's width and the air beside it, pixels at 1080p, when no style
/// says (`scroll_bar`'s `size`).
const bar_width: f32 = 10;
const bar_air: f32 = 6;

/// The most cells a grid puts side by side.
pub const max_across: i32 = 64;

/// How many things `wide` go side by side in `room`: at least one, and never more
/// than there are.
pub fn fitting(room: f32, wide: f32, gap: f32, count: usize) usize {
    const limit = std.math.clamp(count, 1, @as(usize, max_across));
    if (!(wide + gap > 0)) return limit;
    const many = @floor((room + gap) / (wide + gap) + 0.001);
    if (!(many >= 1)) return 1;
    return @min(@as(usize, @intFromFloat(@min(many, 1000))), limit);
}

/// The style a widget takes: the one it names, else the one its kind takes when
/// the theme has it (`text` for a `Text`, `button` for a `Button`). A name the
/// theme lacks is no style (`zigame check` says so).
fn firstLine(own: []const u8, kind_default: []const u8) []const u8 {
    return look_mod.firstOf(own, kind_default);
}

/// What is seen through `inner` when `outer` already limits it.
pub fn seenThrough(outer: ?Rect, inner: Rect) Rect {
    return if (outer) |limit| limit.meet(inner) else inner;
}

/// **What something that grows with its content has for it**: the whole pixels `raw` is
/// wide, which is what its lines were counted in (`sizeOf`). Where it stands it can be
/// drawn one wider (`rect`); with that one more a line would break later than it was
/// counted, and the box have a line of nothing.
fn roomIn(raw: Rect, rect: Rect) Rect {
    return .{ .x = rect.x, .y = raw.y, .w = @min(@floor(raw.w), rect.w), .h = raw.h };
}

/// The padded box of `raw`, on whole pixels and inside `rect`.
fn insetWithin(raw: Rect, rect: Rect, padding: f32) Rect {
    const snapped = raw.inset(padding, padding).snapped();
    // `@max` then `@min`, not `std.math.clamp`, which asserts its bounds are
    // ordered: no box can stop a screen from laying out.
    const left = @min(@max(snapped.x, rect.x), rect.right());
    const right = @min(@max(snapped.right(), left), rect.right());
    const top = @min(@max(snapped.y, rect.y), rect.bottom());
    const bottom = @min(@max(snapped.bottom(), top), rect.bottom());
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

fn flowOf(panel: *const components.Panel) Flow {
    return switch (panel.layout) {
        .absolute => .absolute,
        .column => .column,
        .row => .row,
        .grid => .grid,
    };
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
    if (world.getComponent(entity, components.List)) |list| return ui_common.boxOf(list.*);
    if (world.getComponent(entity, components.TextField)) |field| return ui_common.boxOf(field.*);
    if (world.getComponent(entity, components.Slider)) |slider| return ui_common.boxOf(slider.*);
    if (world.getComponent(entity, components.Toggle)) |toggle| return ui_common.boxOf(toggle.*);
    if (world.getComponent(entity, components.Tabs)) |tabs| return ui_common.boxOf(tabs.*);
    if (world.getComponent(entity, components.Dropdown)) |dropdown| return ui_common.boxOf(dropdown.*);
    if (world.getComponent(entity, components.ModelView)) |view| return ui_common.boxOf(view.*);
    return null;
}

/// A list widget's height in physical pixels: its rows and the gaps between
/// them, each rounded exactly as the walk places them.
fn listHeight(rows: ListRows, scale: f32) f32 {
    const span: f32 = @floatFromInt(rows.span);
    const row = @round(rows.height * scale);
    const gap = @round(@max(rows.gap, 0) * scale);
    return span * row + (span - 1) * gap;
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
