//! **Bar** — a health bar, a stamina bar, a loading bar (docs/UI.md).
//!
//! One field does the work: `source` says what the bar is showing.
//!
//! ```
//! "source": "{coins}"                 a game variable
//! "source": "Health.current"          a component field of the entity the bar names
//! "source": "Player/Health.current"   …of another entity, by name
//! ```
//!
//! `shape` makes a ring, a pie or a cooldown's sweep of it (docs/UI.md -> "Round
//! bars").
//!
//! A bar bound to a `Component.field` reads the **game's** world, not the
//! screen's — a screen is its own scene, and the bar reaches across into the
//! game the same way a `{variable}` does (docs/UI.md → "Bindings"). A source
//! nothing answers to reads 0 and says so once in `zigame check`, rather than
//! drawing a full bar that means nothing.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const Direction = ui_common.Direction;

/// What it looks like.
pub const Shape = enum(u8) {
    bar = 0,
    /// A ring that closes round the biggest circle its box has room for.
    ring = 1,
    /// The same, filled to the middle.
    pie = 2,
    /// A shade over the whole box that sweeps off it, as a clock's hand goes: over the
    /// picture of what is not ready yet.
    sweep = 3,
};

pub const Bar = struct {
    /// What the bar shows: `{variable}`, `Component.field`, or
    /// `Name/Component.field`.
    source: [ui_common.max_source_len + 1]u8 = @splat(0),
    source_len: u8 = 0,
    /// The value that reads as empty.
    min: f32 = 0,
    /// The value that reads as full.
    max: f32 = 100,
    /// The filled part: a theme role or `#rrggbb`. Empty is `accent`.
    fill_color: ui_common.ColorText = @splat(0),
    fill_color_len: u8 = 0,
    /// What is behind it. Empty is `surface`; `none` draws nothing behind.
    color: ui_common.ColorText = @splat(0),
    color_len: u8 = 0,
    /// Which way it fills.
    direction: Direction = .left_to_right,
    /// Corner radius in pixels at 1080p; −1 takes the theme's.
    radius: f32 = -1,
    /// What full is, when that is not one number: named as `source` is.
    max_source: [ui_common.max_source_len + 1]u8 = @splat(0),
    max_source_len: u8 = 0,
    shape: Shape = .bar,
    /// Round ones: where they begin, in degrees from the top the way a clock goes, and
    /// how far round they are when full.
    start: f32 = 0,
    arc: f32 = 360,
    /// How wide a ring is, pixels at 1080p; 0 is a seventh of its size.
    thickness: f32 = 0,
    /// One of the theme's styles for what is behind it (its picture and border too), with
    /// `<style>_filled` for the filled part.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .top_left,
    pivot: Anchor = .top_left,
    offset: math.Vec = .{ 24, 24, 0, 0 },
    size: math.Vec = .{ 320, 24, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = true,
    visible: bool = true,

    /// Runtime only (never serialised): the last value read, so a bar with a
    /// source nothing answers keeps its shape instead of flickering.
    value: f32 = 0,
    /// Runtime only: whether the source resolved at all this frame.
    resolved: bool = false,
    /// Runtime only: what `max_source` says, when it says something.
    top: f32 = 0,
    has_top: bool = false,

    pub fn getSource(self: *const Bar) []const u8 {
        return self.source[0..self.source_len];
    }

    pub fn setSource(self: *Bar, text: []const u8) void {
        ui_common.setString(&self.source, &self.source_len, text);
    }

    pub fn getMaxSource(self: *const Bar) []const u8 {
        return self.max_source[0..self.max_source_len];
    }

    pub fn setMaxSource(self: *Bar, text: []const u8) void {
        ui_common.setString(&self.max_source, &self.max_source_len, text);
    }

    pub fn getStyle(self: *const Bar) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getFillColor(self: *const Bar) []const u8 {
        return self.fill_color[0..self.fill_color_len];
    }

    pub fn getColor(self: *const Bar) []const u8 {
        return self.color[0..self.color_len];
    }

    /// How full the bar is, 0…1, from the last resolved value. An empty range
    /// reads as empty rather than dividing by zero.
    pub fn fraction(self: *const Bar) f32 {
        if (!self.resolved) return 0;
        const span = (if (self.has_top) self.top else self.max) - self.min;
        if (!(span > 0) and !(span < 0)) return 0;
        const raw = (self.value - self.min) / span;
        return @min(@max(raw, 0), 1);
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "source", .display_name = "Source", .field_type = .string, .len_field = "source_len", .names = .one, .tooltip = "What the bar shows: {variable}, Component.field, or Name/Component.field of an entity in the GAME." },
    .{ .name = "min", .display_name = "Min", .field_type = .float, .speed = 1.0, .tooltip = "The value that reads as empty." },
    .{ .name = "max", .display_name = "Max", .field_type = .float, .speed = 1.0, .tooltip = "The value that reads as full." },
    .{ .name = "fill_color", .display_name = "Fill colour", .field_type = .string, .len_field = "fill_color_len", .tooltip = "The filled part: a theme role or #rrggbb. Empty is accent." },
    .{ .name = "color", .display_name = "Background", .field_type = .string, .len_field = "color_len", .tooltip = "What is behind it: a theme role or #rrggbb. Empty is surface; none draws nothing." },
    .{ .name = "direction", .display_name = "Direction", .field_type = .enum_field, .tooltip = "Which way it fills: left_to_right, right_to_left, bottom_to_top or top_to_bottom." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = -1, .max = 256, .speed = 0.5, .tooltip = "Corner radius in pixels at 1080p; -1 takes the theme's." },
    .{ .name = "max_source", .display_name = "Max source", .field_type = .string, .len_field = "max_source_len", .omit_default = true, .since = "1.1.0", .tooltip = "What reads as full when that is not one number, named as source is: Player/Health.max, {item.cooldown}. Empty takes max." },
    .{ .name = "shape", .display_name = "Shape", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "bar, ring, pie, or sweep: a shade over its whole box that goes away the way a clock's hand does (a cooldown, over the picture of the skill)." },
    .{ .name = "start", .display_name = "Start", .field_type = .float, .min = -360, .max = 360, .speed = 1, .omit_default = true, .since = "1.1.0", .tooltip = "A round one: where it begins, in degrees from the top, the way a clock goes." },
    .{ .name = "arc", .display_name = "Arc", .field_type = .float, .min = 1, .max = 360, .speed = 1, .omit_default = true, .since = "1.1.0", .tooltip = "A round one: how many degrees it goes round when full; 240 with start -120 is a gauge open at the bottom." },
    .{ .name = "thickness", .display_name = "Thickness", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .omit_default = true, .since = "1.1.0", .tooltip = "How wide a ring is, in pixels at 1080p; 0 is a seventh of its size." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "One of the theme's styles for what is behind it: its fill, border and picture. The filled part takes <style>_filled, whose picture is uncovered as it fills. Empty takes none." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const meta = component_meta.describe(Bar, .{
    .name = "Bar",
    .category = "UI",
    .description = "A bar that fills to show a number: a game variable, or a component field of an entity in the game (health, stamina, progress). Also as a ring, a pie, or the shade of a cooldown over an action's button.",
    .also = "health bar progress life",
}, &fields);
