//! **The theme** — one sheet a whole game's UI is styled from (docs/UI.md).
//!
//! `project.json`'s `theme` key holds colours, corner radius, text sizes and
//! the safe area; every widget's colour field is either a **role** from this
//! table (`surface`, `accent`, `danger`, …) or a `#rrggbb` literal, and every
//! `-1` radius or `0` size takes the theme's. So restyling a game is editing
//! one object, and `set_theme {preset}` swaps the whole look in one call.
//!
//! Three presets ship, as plain JSON under `src/ui/themes/` so a person can
//! read one and copy it into their project:
//!
//! | preset | what it is |
//! | --- | --- |
//! | `clean` | the default: dark surfaces, a blue accent, 8 px corners |
//! | `pixel` | square corners, mono face, high-contrast primaries |
//! | `rounded` | soft, light, 20 px corners, warm accent |
//!
//! Everything here is pure: parsing is `std.json` over bytes and resolving a
//! colour is arithmetic, so the theme is testable with no window.
const std = @import("std");

/// A colour as the engine keeps them: linear-ish RGBA, 0…1, the same shape
/// `Label.color` and `math.Vec` use.
pub const Color = [4]f32;

/// The roles a widget's colour field may name. Spelled here once; the
/// components' tooltips list the same words.
pub const roles = [_][]const u8{ "background", "surface", "text", "accent", "danger", "muted", "focus" };

/// Longest font name a theme carries (`Label.max_font_len` is the matching cap).
pub const max_font_len: usize = 48;

/// How many named styles one theme holds, the built-in ones included: one per
/// kind of thing on the screens of a large game, and a bound on what a
/// stranger's file can ask for. A style's look in a state (`State`) is one more.
pub const max_styles: usize = 192;
/// How many a theme of a game made with 1.0 holds (`Theme.draws_as_written`).
pub const old_max_styles: usize = 12;
/// Longest style name (`Text.style` is the matching cap).
pub const max_style_name_len: usize = 23;
/// Longest colour a style names: a role or `#rrggbbaa` (`ui_common.max_color_len`).
pub const max_style_color_len: usize = 23;
/// Longest picture path a style names (`ui_common.max_source_len`).
pub const max_style_image_len: usize = 63;

/// **What a widget is doing**, for a style that looks different then
/// (docs/UI.md -> "A style's states"). In order of strength: a list's chosen
/// row that is also under the pointer takes what `hover` says over what
/// `selected` says, and a disabled one what `disabled` says over everything.
pub const State = enum(u8) {
    normal = 0,
    /// Chosen in its list, ticked, or the open tab.
    selected = 1,
    /// The pointer is over it.
    hover = 2,
    /// It has the keyboard's or the pad's focus.
    focus = 3,
    /// What is typed in it is not what it asks for.
    invalid = 4,
    /// Held down.
    pressed = 5,
    /// It cannot be used now.
    disabled = 6,
    /// What is dragged can be put here, or cannot.
    takes = 7,
    refuses = 8,
};

/// The states a widget is in at once.
pub const States = std.EnumSet(State);

/// **A named look** (docs/UI.md -> "Styles and glow"): what a `Text`, a
/// `Button` or a `Panel` that names it takes for every field it left unset.
/// Colours are words like a widget's own (a role, `#rrggbbaa`, `none`), so a
/// style follows the theme's roles. Sizes are pixels at 1080p; 0 is unset.
pub const Style = struct {
    name: [max_style_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// `normal`, or the state these fields are laid over it in.
    state: State = .normal,
    /// `sans`, `mono` or a project font; empty keeps the widget's or the theme's.
    font: [max_font_len + 1]u8 = @splat(0),
    font_len: u8 = 0,
    /// Text height when the widget's own is 0.
    size: f32 = 0,
    /// Words (a panel: its fill) when the widget's own colour is empty.
    color: [max_style_color_len + 1]u8 = @splat(0),
    color_len: u8 = 0,
    bold: bool = false,
    outline: f32 = 0,
    outline_color: [max_style_color_len + 1]u8 = @splat(0),
    outline_color_len: u8 = 0,
    shadow: f32 = 0,
    /// A soft light around the words (a panel: its border), this many pixels
    /// wide at 1080p. 0 is none.
    glow: f32 = 0,
    /// The glow's colour; empty is the words' own (a panel: its border's).
    glow_color: [max_style_color_len + 1]u8 = @splat(0),
    glow_color_len: u8 = 0,
    /// How bright the glow is: 1 is the default, 2 about twice as strong; 0 unset.
    glow_strength: f32 = 0,
    /// A panel's picture, a project-relative path (`assets/ui/card.png`).
    image: [max_style_image_len + 1]u8 = @splat(0),
    image_len: u8 = 0,
    /// The picture's border kept unstretched (nine-slice), in its own pixels;
    /// 0 covers the panel with the whole picture, cropped to keep its shape.
    image_slice: f32 = 0,
    /// The box behind the words, of a button as of a panel (where it comes
    /// before `color`).
    fill: [max_style_color_len + 1]u8 = @splat(0),
    fill_len: u8 = 0,
    /// The box's border, pixels at 1080p; 0 is unset.
    border: f32 = 0,
    border_color: [max_style_color_len + 1]u8 = @splat(0),
    border_color_len: u8 = 0,
    /// The box's corners and the room inside it, pixels at 1080p; -1 is unset.
    radius: f32 = -1,
    padding: f32 = -1,

    pub fn getName(self: *const Style) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn getFont(self: *const Style) []const u8 {
        return self.font[0..self.font_len];
    }
    pub fn getColor(self: *const Style) []const u8 {
        return self.color[0..self.color_len];
    }
    pub fn getOutlineColor(self: *const Style) []const u8 {
        return self.outline_color[0..self.outline_color_len];
    }
    pub fn getGlowColor(self: *const Style) []const u8 {
        return self.glow_color[0..self.glow_color_len];
    }
    pub fn getImage(self: *const Style) []const u8 {
        return self.image[0..self.image_len];
    }
    pub fn getFill(self: *const Style) []const u8 {
        return self.fill[0..self.fill_len];
    }
    pub fn getBorderColor(self: *const Style) []const u8 {
        return self.border_color[0..self.border_color_len];
    }

    /// Take every field `over` sets, and keep the rest.
    fn lay(self: *Style, over: *const Style) void {
        if (over.font_len != 0) setField(&self.font, &self.font_len, over.getFont());
        if (over.color_len != 0) setField(&self.color, &self.color_len, over.getColor());
        if (over.outline_color_len != 0) setField(&self.outline_color, &self.outline_color_len, over.getOutlineColor());
        if (over.glow_color_len != 0) setField(&self.glow_color, &self.glow_color_len, over.getGlowColor());
        if (over.image_len != 0) setField(&self.image, &self.image_len, over.getImage());
        if (over.fill_len != 0) setField(&self.fill, &self.fill_len, over.getFill());
        if (over.border_color_len != 0) setField(&self.border_color, &self.border_color_len, over.getBorderColor());
        if (over.bold) self.bold = true;
        if (over.radius >= 0) self.radius = over.radius;
        if (over.padding >= 0) self.padding = over.padding;
        inline for (.{ "size", "outline", "shadow", "glow", "glow_strength", "image_slice", "border" }) |field| {
            if (@field(over, field) > 0) @field(self, field) = @field(over, field);
        }
    }

    fn named(name: []const u8) Style {
        var out: Style = .{};
        setField(&out.name, &out.name_len, name);
        return out;
    }
};

/// Copy `text` into a fixed field, cut at its room.
fn setField(buffer: []u8, length: *u8, text: []const u8) void {
    const room = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..room], text[0..room]);
    buffer[room] = 0;
    length.* = @intCast(room);
}

/// The styles every theme starts with: the ones the engine's own screens name
/// (the join screen), each set to look exactly as those screens did before
/// styles existed. A theme's `styles` object adds to them and changes them.
pub const builtin_styles = blk: {
    var title = Style.named("title");
    title.bold = true;
    var heading = Style.named("heading");
    setField(&heading.color, &heading.color_len, "accent");
    var hint = Style.named("hint");
    setField(&hint.color, &hint.color_len, "muted");
    break :blk [_]Style{ title, heading, hint };
};

/// The table a theme starts with: the built-ins, then room.
const default_styles: [max_styles]Style = blk: {
    var table: [max_styles]Style = @splat(.{});
    for (builtin_styles, 0..) |entry, index| table[index] = entry;
    break :blk table;
};

fn builtinStyle(name: []const u8) ?*const Style {
    for (&builtin_styles) |*candidate| {
        if (std.mem.eql(u8, candidate.getName(), name)) return candidate;
    }
    return null;
}

/// What every widget reads. Sizes are pixels at 1080p, scaled by the window's
/// height exactly like `Label` (docs/HUD.md → "Units").
pub const Theme = struct {
    /// Another number for every other look: what a screen laid out with this one
    /// is remembered by. Reads only the styles there are.
    pub fn stamp(self: *const Theme) u64 {
        const bytes = std.mem.asBytes(self);
        const first = @offsetOf(Theme, "styles");
        const styles: usize = @min(self.style_count, max_styles);
        const used = first + styles * @sizeOf(Style);
        var hasher = std.hash.Wyhash.init(12);
        hasher.update(bytes[0..first]);
        hasher.update(bytes[first..used]);
        hasher.update(bytes[first + max_styles * @sizeOf(Style) ..]);
        return hasher.final();
    }

    /// The face buttons and text use: `sans`, `mono`, or a project font.
    font: [max_font_len + 1]u8 = @splat(0),
    font_len: u8 = 0,

    /// Behind everything (a full-screen menu's backdrop).
    background: Color = .{ 0.055, 0.063, 0.094, 1 },
    /// Panels, buttons, the empty part of a bar.
    surface: Color = .{ 0.129, 0.145, 0.204, 1 },
    /// Words.
    text: Color = .{ 0.925, 0.937, 0.965, 1 },
    /// The one colour that says "this one": a bar's fill, a primary button.
    accent: Color = .{ 0.322, 0.553, 0.945, 1 },
    /// Danger: quit, delete, low health.
    danger: Color = .{ 0.906, 0.298, 0.325, 1 },
    /// Secondary words, disabled controls.
    muted: Color = .{ 0.529, 0.573, 0.667, 1 },
    /// The ring drawn around the focused widget.
    focus: Color = .{ 0.980, 0.800, 0.294, 1 },

    /// Corner radius in pixels at 1080p, for any widget that leaves its own at −1.
    radius: f32 = 8,
    /// Small, medium and large text, pixels at 1080p.
    text_sm: f32 = 20,
    text_md: f32 = 28,
    text_lg: f32 = 48,
    /// A button's height when its own is 0.
    button_height: f32 = 56,
    /// A bar's height when its own is 0.
    bar_height: f32 = 24,
    /// The inset a `Panel` gives its children when its own is −1.
    padding: f32 = 16,
    /// How thick the focus ring is, pixels at 1080p.
    focus_ring: f32 = 3,
    /// How far a `safe_area` widget is kept from the window's edges, pixels at
    /// 1080p: x then y. A TV overscan or a phone notch never cuts it off.
    safe_area_x: f32 = 48,
    safe_area_y: f32 = 32,
    /// The widest shape of a window those widgets make use of, its width over its height:
    /// 1.78 is 16:9. In a wider one they stand in the middle, as in one of that shape. 0 is
    /// any width.
    max_aspect: f32 = 0,
    /// Everything is drawn smaller in a window where this many pixels, at 1080p, would not
    /// fit across: a phone held upright, a narrow window. 0 goes by the height alone.
    min_width: f32 = 0,
    /// Pictures and right-to-left words are drawn as they are written: a picture fills its
    /// box as its `fit` says and is cut at its round corners, a style's `image` is on a
    /// button too, the theme has room for `max_styles`, Hebrew and Arabic begin at the right.
    /// No key of the file: a game made with 1.0 has it off (`project/behaviour.zig`).
    draws_as_written: bool = true,

    /// The named looks widgets take (`Style`); the first `style_count` are live.
    styles: [max_styles]Style = default_styles,
    style_count: u8 = builtin_styles.len,
    /// Styles the file named that are not in the table: past its room, or with a
    /// name no widget can hold. `zigame check` says so.
    styles_dropped: u16 = 0,

    pub fn getFont(self: *const Theme) []const u8 {
        return self.font[0..self.font_len];
    }

    /// How many styles it holds at most, the built-in ones included.
    pub fn styleRoom(self: *const Theme) usize {
        return if (self.draws_as_written) max_styles else old_max_styles;
    }

    /// The style called `name`, or null when the theme has none by that name.
    pub fn style(self: *const Theme, name: []const u8) ?*const Style {
        return self.styleIn(name, .normal);
    }

    /// What a style says for one state alone; null when it says nothing.
    pub fn styleIn(self: *const Theme, name: []const u8, state: State) ?*const Style {
        if (name.len == 0) return null;
        for (self.styles[0..self.style_count]) |*candidate| {
            if (candidate.state == state and std.mem.eql(u8, candidate.getName(), name)) return candidate;
        }
        return null;
    }

    /// **The style called `name` as a widget in `states` wears it.** `buffer`
    /// holds the mix when there is one to make.
    pub fn look(self: *const Theme, name: []const u8, states: States, buffer: *Style) ?*const Style {
        const normal = self.style(name) orelse return null;
        var mixed = false;
        var iterator = states.iterator();
        while (iterator.next()) |state| {
            if (state == .normal) continue;
            const over = self.styleIn(name, state) orelse continue;
            if (!mixed) buffer.* = normal.*;
            mixed = true;
            buffer.lay(over);
        }
        return if (mixed) buffer else normal;
    }

    /// The place for a style's fields in one state, made when there is none;
    /// null when the table is full.
    fn styleFor(self: *Theme, name: []const u8, state: State) ?*Style {
        for (self.styles[0..self.style_count]) |*candidate| {
            if (candidate.state == state and std.mem.eql(u8, candidate.getName(), name)) return candidate;
        }
        if (self.style_count >= self.styleRoom()) return null;
        const made = &self.styles[self.style_count];
        made.* = Style.named(name);
        made.state = state;
        self.style_count += 1;
        return made;
    }

    /// Forget a style, and how it looked in every state.
    fn removeStyle(self: *Theme, name: []const u8) void {
        var kept: u8 = 0;
        for (0..self.style_count) |index| {
            if (std.mem.eql(u8, self.styles[index].getName(), name)) continue;
            if (kept != index) self.styles[kept] = self.styles[index];
            kept += 1;
        }
        for (self.styles[kept..self.style_count]) |*gone| gone.* = .{};
        self.style_count = kept;
    }

    pub fn setFont(self: *Theme, name: []const u8) void {
        const room = @min(name.len, max_font_len);
        @memcpy(self.font[0..room], name[0..room]);
        self.font[room] = 0;
        self.font_len = @intCast(room);
    }

    /// The colour a role name means. An unknown name is `text`, which is
    /// visible rather than invisible — a typo shows up on screen.
    pub fn role(self: *const Theme, name: []const u8) Color {
        if (std.mem.eql(u8, name, "background")) return self.background;
        if (std.mem.eql(u8, name, "surface")) return self.surface;
        if (std.mem.eql(u8, name, "accent")) return self.accent;
        if (std.mem.eql(u8, name, "danger")) return self.danger;
        if (std.mem.eql(u8, name, "muted")) return self.muted;
        if (std.mem.eql(u8, name, "focus")) return self.focus;
        return self.text;
    }

    /// **What a widget's colour field means.** A `#rrggbb`/`#rrggbbaa` literal,
    /// a role name, `none` (nothing is drawn — the alpha is 0), or empty, which
    /// takes `fallback`.
    pub fn color(self: *const Theme, text: []const u8, fallback: []const u8) Color {
        const chosen = if (text.len == 0) fallback else text;
        if (chosen.len == 0) return .{ 0, 0, 0, 0 };
        if (std.mem.eql(u8, chosen, "none")) return .{ 0, 0, 0, 0 };
        if (chosen[0] == '#') return parseHex(chosen) orelse self.text;
        return self.role(chosen);
    }

    /// Whether a colour field asks for nothing to be drawn at all.
    pub fn isNone(text: []const u8) bool {
        return std.mem.eql(u8, text, "none");
    }

    /// A radius field: its own value, or the theme's when it is −1.
    pub fn radiusOf(self: *const Theme, own: f32) f32 {
        return if (own < 0) self.radius else own;
    }

    /// A padding field: its own value, or the theme's when it is −1.
    pub fn paddingOf(self: *const Theme, own: f32) f32 {
        return if (own < 0) self.padding else own;
    }

    /// A text size field: its own value, or the theme's medium when it is 0.
    pub fn textSizeOf(self: *const Theme, own: f32) f32 {
        return if (own <= 0) self.text_md else own;
    }
};

/// Whether a colour field says a colour: a role of the theme, `none` or a `#rrggbb`.
pub fn isColor(text: []const u8) bool {
    if (text.len != 0 and text[0] == '#') return parseHex(text) != null;
    inline for (.{ "text", "background", "surface", "accent", "danger", "muted", "focus", "none" }) |name| {
        if (std.mem.eql(u8, text, name)) return true;
    }
    return false;
}

/// `#rrggbb` or `#rrggbbaa` → 0…1 RGBA. Null when it is not one.
pub fn parseHex(text: []const u8) ?Color {
    if (text.len == 0 or text[0] != '#') return null;
    const digits = text[1..];
    if (digits.len != 6 and digits.len != 8) return null;
    var out: Color = .{ 0, 0, 0, 1 };
    var lane: usize = 0;
    while (lane * 2 < digits.len) : (lane += 1) {
        const high = hexDigit(digits[lane * 2]) orelse return null;
        const low = hexDigit(digits[lane * 2 + 1]) orelse return null;
        out[lane] = @as(f32, @floatFromInt(high * 16 + low)) / 255.0;
    }
    return out;
}

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

/// A colour as `#rrggbbaa` (always eight digits, so a round trip is exact).
pub fn formatHex(value: Color, buffer: *[10]u8) []const u8 {
    const channel = struct {
        fn to(component: f32) u8 {
            return @intFromFloat(std.math.clamp(component, 0, 1) * 255.0 + 0.5);
        }
    };
    return std.fmt.bufPrint(buffer, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        channel.to(value[0]),
        channel.to(value[1]),
        channel.to(value[2]),
        channel.to(value[3]),
    }) catch buffer[0..0];
}

// ─── The presets ───────────────────────────────────────────────────────────

/// The three that ship. Their JSON is what `set_theme {preset}` writes into
/// `project.json`, so a preset is a starting point a person then edits.
pub const presets = [_]Preset{
    .{ .name = "clean", .json = @embedFile("themes/clean.json") },
    .{ .name = "pixel", .json = @embedFile("themes/pixel.json") },
    .{ .name = "rounded", .json = @embedFile("themes/rounded.json") },
};

pub const Preset = struct {
    name: []const u8,
    json: []const u8,
};

/// The preset a name spells, or null.
pub fn preset(name: []const u8) ?Preset {
    for (presets) |candidate| {
        if (std.mem.eql(u8, candidate.name, name)) return candidate;
    }
    return null;
}

/// The default every project starts from (`clean`), parsed.
pub fn default() Theme {
    return fromJson(presets[0].json) catch .{};
}

// ─── Reading and writing it ────────────────────────────────────────────────

/// The `theme` object as `std.json` sees it: every key optional, so a project
/// that sets one colour keeps the rest of the preset.
pub const ThemeJson = struct {
    font: ?[]const u8 = null,
    background: ?[]const u8 = null,
    surface: ?[]const u8 = null,
    text: ?[]const u8 = null,
    accent: ?[]const u8 = null,
    danger: ?[]const u8 = null,
    muted: ?[]const u8 = null,
    focus: ?[]const u8 = null,
    radius: ?f32 = null,
    text_sm: ?f32 = null,
    text_md: ?f32 = null,
    text_lg: ?f32 = null,
    button_height: ?f32 = null,
    bar_height: ?f32 = null,
    padding: ?f32 = null,
    focus_ring: ?f32 = null,
    safe_area_x: ?f32 = null,
    safe_area_y: ?f32 = null,
    max_aspect: ?f32 = null,
    min_width: ?f32 = null,
    /// Name -> the keys of one style that change; `null` removes the style.
    styles: ?std.json.ArrayHashMap(?StyleJson) = null,
};

/// One style as `project.json` spells it: every key optional, like the theme.
pub const StyleJson = struct {
    font: ?[]const u8 = null,
    size: ?f32 = null,
    color: ?[]const u8 = null,
    /// `regular` or `bold`.
    weight: ?[]const u8 = null,
    outline: ?f32 = null,
    outline_color: ?[]const u8 = null,
    shadow: ?f32 = null,
    glow: ?f32 = null,
    glow_color: ?[]const u8 = null,
    glow_strength: ?f32 = null,
    image: ?[]const u8 = null,
    image_slice: ?f32 = null,
    fill: ?[]const u8 = null,
    border: ?f32 = null,
    border_color: ?[]const u8 = null,
    radius: ?f32 = null,
    padding: ?f32 = null,
    // What changes in each state (`State`).
    selected: ?StateJson = null,
    hover: ?StateJson = null,
    focus: ?StateJson = null,
    invalid: ?StateJson = null,
    pressed: ?StateJson = null,
    disabled: ?StateJson = null,
    takes: ?StateJson = null,
    refuses: ?StateJson = null,
};

/// What of a style changes in one state: the same keys, all but the states.
pub const StateJson = struct {
    font: ?[]const u8 = null,
    size: ?f32 = null,
    color: ?[]const u8 = null,
    /// `regular` or `bold`.
    weight: ?[]const u8 = null,
    outline: ?f32 = null,
    outline_color: ?[]const u8 = null,
    shadow: ?f32 = null,
    glow: ?f32 = null,
    glow_color: ?[]const u8 = null,
    glow_strength: ?f32 = null,
    image: ?[]const u8 = null,
    image_slice: ?f32 = null,
    fill: ?[]const u8 = null,
    border: ?f32 = null,
    border_color: ?[]const u8 = null,
    radius: ?f32 = null,
    padding: ?f32 = null,
};

/// The largest each style number may be. A theme is a file a stranger may have
/// written: a glow of 1e30 must not ask the GPU for a texture that size.
pub const max_style_size: f32 = 512;
pub const max_style_stroke: f32 = 16;
pub const max_style_glow: f32 = 64;
pub const max_style_glow_strength: f32 = 4;

/// The whole of `project.json` this reader cares about. Everything else is
/// ignored — the same arrangement the input map, the collision layers and the
/// audio buses use, so the readers coexist without `Manifest` knowing them.
const ManifestTheme = struct {
    theme: ?ThemeJson = null,
};

pub const ParseError = error{ NotJson, OutOfMemory };

/// One `theme` object (not a whole manifest) into a `Theme`, starting from the
/// defaults.
pub fn fromJson(bytes: []const u8) ParseError!Theme {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(ThemeJson, arena.allocator(), bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    var out: Theme = .{};
    apply(&out, parsed);
    return out;
}

/// `base` with one `theme` object laid over it: only the keys the object names
/// change, which is what makes `set_theme {theme: {...}}` an edit rather than a
/// replacement.
pub fn overlay(base: Theme, bytes: []const u8) ParseError!Theme {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(ThemeJson, arena.allocator(), bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    var out = base;
    apply(&out, parsed);
    return out;
}

/// The project's theme, out of `project.json`'s bytes. A file with no `theme`
/// key gets the `clean` preset, which is what a project written before Phase 11
/// gets too.
pub fn fromManifestJson(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Theme {
    return fromManifestJsonAs(allocator, bytes, true);
}

/// `fromManifestJson` for a game that does or does not draw as written (`Theme.draws_as_written`).
pub fn fromManifestJsonAs(allocator: std.mem.Allocator, bytes: []const u8, draws_as_written: bool) ParseError!Theme {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(ManifestTheme, arena.allocator(), bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    var out = default();
    out.draws_as_written = draws_as_written;
    if (parsed.theme) |row| apply(&out, row);
    return out;
}

fn apply(out: *Theme, row: ThemeJson) void {
    if (row.font) |name| out.setFont(name);
    if (row.background) |value| out.background = parseHex(value) orelse out.background;
    if (row.surface) |value| out.surface = parseHex(value) orelse out.surface;
    if (row.text) |value| out.text = parseHex(value) orelse out.text;
    if (row.accent) |value| out.accent = parseHex(value) orelse out.accent;
    if (row.danger) |value| out.danger = parseHex(value) orelse out.danger;
    if (row.muted) |value| out.muted = parseHex(value) orelse out.muted;
    if (row.focus) |value| out.focus = parseHex(value) orelse out.focus;
    if (row.radius) |value| out.radius = value;
    if (row.text_sm) |value| out.text_sm = value;
    if (row.text_md) |value| out.text_md = value;
    if (row.text_lg) |value| out.text_lg = value;
    if (row.button_height) |value| out.button_height = value;
    if (row.bar_height) |value| out.bar_height = value;
    if (row.padding) |value| out.padding = value;
    if (row.focus_ring) |value| out.focus_ring = value;
    if (row.safe_area_x) |value| out.safe_area_x = value;
    if (row.safe_area_y) |value| out.safe_area_y = value;
    if (row.max_aspect) |value| out.max_aspect = std.math.clamp(value, 0, 100);
    if (row.min_width) |value| out.min_width = std.math.clamp(value, 0, 16384);
    if (row.styles) |table| {
        var entries = table.map.iterator();
        while (entries.next()) |entry| {
            const name = entry.key_ptr.*;
            // An unkeepable name is dropped rather than cut: two long names
            // cut to the same 23 bytes would be one style.
            if (name.len == 0 or name.len > max_style_name_len) {
                out.styles_dropped +|= 1;
                continue;
            }
            const keys = entry.value_ptr.* orelse {
                out.removeStyle(name);
                continue;
            };
            const target = out.styleFor(name, .normal) orelse {
                out.styles_dropped +|= 1;
                continue;
            };
            applyStyle(target, keys);
            inline for (@typeInfo(State).@"enum".field_names) |state_name| {
                if (comptime !std.mem.eql(u8, state_name, "normal")) {
                    if (@field(keys, state_name)) |changes| {
                        if (out.styleFor(name, @field(State, state_name))) |worn| {
                            applyStyle(worn, changes);
                        } else out.styles_dropped +|= 1;
                    }
                }
            }
        }
    }
}

/// `keys` is a `StyleJson` or a `StateJson`: the same keys, either way.
fn applyStyle(out: *Style, keys: anytype) void {
    if (keys.font) |text| setField(&out.font, &out.font_len, text);
    if (keys.size) |value| out.size = bounded(value, max_style_size);
    if (keys.color) |text| setField(&out.color, &out.color_len, text);
    if (keys.weight) |text| out.bold = std.mem.eql(u8, text, "bold");
    if (keys.outline) |value| out.outline = bounded(value, max_style_stroke);
    if (keys.outline_color) |text| setField(&out.outline_color, &out.outline_color_len, text);
    if (keys.shadow) |value| out.shadow = bounded(value, max_style_stroke);
    if (keys.glow) |value| out.glow = bounded(value, max_style_glow);
    if (keys.glow_color) |text| setField(&out.glow_color, &out.glow_color_len, text);
    if (keys.glow_strength) |value| out.glow_strength = bounded(value, max_style_glow_strength);
    if (keys.image) |text| setField(&out.image, &out.image_len, text);
    if (keys.image_slice) |value| out.image_slice = bounded(value, max_style_size);
    if (keys.fill) |text| setField(&out.fill, &out.fill_len, text);
    if (keys.border) |value| out.border = bounded(value, max_style_stroke);
    if (keys.border_color) |text| setField(&out.border_color, &out.border_color_len, text);
    if (keys.radius) |value| out.radius = if (value < 0) -1 else bounded(value, max_style_size);
    if (keys.padding) |value| out.padding = if (value < 0) -1 else bounded(value, max_style_size);
}

/// A style number kept within 0…`limit`, and finite.
fn bounded(value: f32, limit: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return std.math.clamp(value, 0, limit);
}

/// The theme as the object `project.json` holds — every key, in one order, so
/// `get_theme` and a written file agree byte for byte.
pub fn writeJson(theme: *const Theme, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var buffer: [10]u8 = undefined;
    // The font is any string `set_theme` took: JSON-quoted, or a quote or a
    // backslash in it would break `project.json`.
    try writer.writeAll("{\n  \"font\": ");
    try writeString(writer, theme.getFont());
    try writer.writeAll(",\n");
    try writer.print("  \"background\": \"{s}\",\n", .{formatHex(theme.background, &buffer)});
    try writer.print("  \"surface\": \"{s}\",\n", .{formatHex(theme.surface, &buffer)});
    try writer.print("  \"text\": \"{s}\",\n", .{formatHex(theme.text, &buffer)});
    try writer.print("  \"accent\": \"{s}\",\n", .{formatHex(theme.accent, &buffer)});
    try writer.print("  \"danger\": \"{s}\",\n", .{formatHex(theme.danger, &buffer)});
    try writer.print("  \"muted\": \"{s}\",\n", .{formatHex(theme.muted, &buffer)});
    try writer.print("  \"focus\": \"{s}\",\n", .{formatHex(theme.focus, &buffer)});
    try writer.print("  \"radius\": {d},\n", .{theme.radius});
    try writer.print("  \"text_sm\": {d},\n", .{theme.text_sm});
    try writer.print("  \"text_md\": {d},\n", .{theme.text_md});
    try writer.print("  \"text_lg\": {d},\n", .{theme.text_lg});
    try writer.print("  \"button_height\": {d},\n", .{theme.button_height});
    try writer.print("  \"bar_height\": {d},\n", .{theme.bar_height});
    try writer.print("  \"padding\": {d},\n", .{theme.padding});
    try writer.print("  \"focus_ring\": {d},\n", .{theme.focus_ring});
    try writer.print("  \"safe_area_x\": {d},\n", .{theme.safe_area_x});
    try writer.print("  \"safe_area_y\": {d},\n", .{theme.safe_area_y});
    if (theme.max_aspect != 0) try writer.print("  \"max_aspect\": {d},\n", .{theme.max_aspect});
    if (theme.min_width != 0) try writer.print("  \"min_width\": {d},\n", .{theme.min_width});
    try writer.writeAll("  \"styles\": {");
    var written: usize = 0;
    for (theme.styles[0..theme.style_count]) |*entry| {
        if (entry.state != .normal) continue;
        try writer.writeAll(if (written == 0) "\n    " else ",\n    ");
        written += 1;
        try writeString(writer, entry.getName());
        try writer.writeAll(": ");
        try writeStyle(theme, entry, writer);
    }
    try writer.writeAll(if (theme.style_count == 0) "}\n}" else "\n  }\n}");
}

/// One style as an object of the keys that differ from where it starts (the
/// built-in of that name, or nothing): short, and a cleared built-in key is
/// written as cleared, so a written theme reads back the same.
fn writeStyle(theme: *const Theme, entry: *const Style, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const builtin_look = if (entry.state == .normal) builtinStyle(entry.getName()) else null;
    const base: Style = if (builtin_look) |found| found.* else .{};
    var first = true;
    const Key = struct {
        fn open(out: *std.Io.Writer, is_first: *bool, name: []const u8) std.Io.Writer.Error!void {
            try out.writeAll(if (is_first.*) "" else ", ");
            is_first.* = false;
            try out.print("\"{s}\": ", .{name});
        }
    };
    try writer.writeAll("{");
    if (!std.mem.eql(u8, entry.getFont(), base.getFont())) {
        try Key.open(writer, &first, "font");
        try writeString(writer, entry.getFont());
    }
    if (entry.size != base.size) {
        try Key.open(writer, &first, "size");
        try writer.print("{d}", .{entry.size});
    }
    if (!std.mem.eql(u8, entry.getColor(), base.getColor())) {
        try Key.open(writer, &first, "color");
        try writeString(writer, entry.getColor());
    }
    if (entry.bold != base.bold) {
        try Key.open(writer, &first, "weight");
        try writer.writeAll(if (entry.bold) "\"bold\"" else "\"regular\"");
    }
    if (entry.outline != base.outline) {
        try Key.open(writer, &first, "outline");
        try writer.print("{d}", .{entry.outline});
    }
    if (!std.mem.eql(u8, entry.getOutlineColor(), base.getOutlineColor())) {
        try Key.open(writer, &first, "outline_color");
        try writeString(writer, entry.getOutlineColor());
    }
    if (entry.shadow != base.shadow) {
        try Key.open(writer, &first, "shadow");
        try writer.print("{d}", .{entry.shadow});
    }
    if (entry.glow != base.glow) {
        try Key.open(writer, &first, "glow");
        try writer.print("{d}", .{entry.glow});
    }
    if (!std.mem.eql(u8, entry.getGlowColor(), base.getGlowColor())) {
        try Key.open(writer, &first, "glow_color");
        try writeString(writer, entry.getGlowColor());
    }
    if (entry.glow_strength != base.glow_strength) {
        try Key.open(writer, &first, "glow_strength");
        try writer.print("{d}", .{entry.glow_strength});
    }
    if (!std.mem.eql(u8, entry.getImage(), base.getImage())) {
        try Key.open(writer, &first, "image");
        try writeString(writer, entry.getImage());
    }
    if (entry.image_slice != base.image_slice) {
        try Key.open(writer, &first, "image_slice");
        try writer.print("{d}", .{entry.image_slice});
    }
    if (!std.mem.eql(u8, entry.getFill(), base.getFill())) {
        try Key.open(writer, &first, "fill");
        try writeString(writer, entry.getFill());
    }
    if (entry.border != base.border) {
        try Key.open(writer, &first, "border");
        try writer.print("{d}", .{entry.border});
    }
    if (!std.mem.eql(u8, entry.getBorderColor(), base.getBorderColor())) {
        try Key.open(writer, &first, "border_color");
        try writeString(writer, entry.getBorderColor());
    }
    if (entry.radius != base.radius) {
        try Key.open(writer, &first, "radius");
        try writer.print("{d}", .{entry.radius});
    }
    if (entry.padding != base.padding) {
        try Key.open(writer, &first, "padding");
        try writer.print("{d}", .{entry.padding});
    }
    if (entry.state == .normal) {
        for (std.enums.values(State)) |state| {
            if (state == .normal) continue;
            const worn = theme.styleIn(entry.getName(), state) orelse continue;
            try Key.open(writer, &first, @tagName(state));
            try writeStyle(theme, worn, writer);
        }
    }
    try writer.writeAll("}");
}

/// A string as JSON: quoted, escaped. A theme's names come from a file a
/// stranger may have written, and a quote in one must not end the string.
fn writeString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    std.json.Stringify.encodeJsonString(text, .{}, writer) catch return error.WriteFailed;
}

test {
    _ = @import("theme_tests.zig");
}
