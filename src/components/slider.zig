//! **Slider** — a number a player sets by moving a knob: a volume, a brightness, how
//! many to buy (docs/UI.md -> "Values").
//!
//! ```json
//! "Slider": { "bind": "setting.volume.music", "min": 0, "max": 1, "step": 0.05 }
//! ```
//!
//! `bind` says what it changes; without one only `{Name.value}` knows it. The pointer
//! drags the knob, a press beside it brings it there, and with the focus on it left
//! and right move it by `step`. It emits `change`.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

pub const Slider = struct {
    /// What it changes (`ui_common.bind_field`).
    bind: ui_common.SourceText = @splat(0),
    bind_len: u8 = 0,
    /// What it says until somebody moves it, when what it is bound to says nothing.
    value: f32 = 0,
    min: f32 = 0,
    max: f32 = 1,
    /// The number goes in steps this big; 0 is any number.
    step: f32 = 0,
    /// Which way more is.
    direction: ui_common.Direction = .left_to_right,
    /// Off greys it out: it can be read, not moved.
    enabled: bool = true,
    /// The theme's style for the track. Empty takes the one named `slider`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// The part up to the knob: a theme role or `#rrggbb`.
    color: ui_common.ColorText = @splat(0),
    color_len: u8 = 0,
    /// What happens on `change` and `focus`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 320, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getBind(self: *const Slider) []const u8 {
        return self.bind[0..self.bind_len];
    }

    pub fn setBind(self: *Slider, name: []const u8) void {
        ui_common.setString(&self.bind, &self.bind_len, name);
    }

    pub fn getStyle(self: *const Slider) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getColor(self: *const Slider) []const u8 {
        return self.color[0..self.color_len];
    }

    /// Where `number` is between the two ends, 0 to 1.
    pub fn shareOf(self: *const Slider, number: f64) f32 {
        const range = @as(f64, self.max) - self.min;
        if (range == 0 or !std.math.isFinite(range) or !std.math.isFinite(number)) return 0;
        return @floatCast(std.math.clamp((number - self.min) / range, 0, 1));
    }

    /// The number at `share` of the way, on a step and between the two ends. The ends
    /// themselves are always there, whatever the step.
    pub fn numberAt(self: *const Slider, share: f64) f64 {
        const from: f64 = self.min;
        const to: f64 = self.max;
        if (!(share > 0)) return tidy(from);
        if (share >= 1) return tidy(to);
        const number = from + (to - from) * share;
        const step = @abs(@as(f64, self.step));
        if (step == 0) return tidy(number);
        const towards = std.math.copysign(step, to - from);
        return tidy(std.math.clamp(from + @round((number - from) / towards) * towards, @min(from, to), @max(from, to)));
    }

    /// One press of a key on from `number`: a step, or a twentieth of the way.
    pub fn stepped(self: *const Slider, number: f64, way: i8) f64 {
        const range = @abs(@as(f64, self.max) - self.min);
        if (range == 0) return number;
        const step = @abs(@as(f64, self.step));
        const by = (if (step > 0) step else range / 20) / range;
        return self.numberAt(@as(f64, self.shareOf(number)) + by * @as(f64, @floatFromInt(way)));
    }
};

/// A number as a person reads it: 0.1 of the way ten times is 1, not 0.9999999.
fn tidy(number: f64) f64 {
    if (!std.math.isFinite(number)) return 0;
    if (@abs(number) >= 1e9) return number;
    return @round(number * 1e5) / 1e5;
}

const own_fields = [_]FieldDescriptor{
    ui_common.bind_field,
    .{ .name = "value", .display_name = "Value", .field_type = .float, .speed = 0.01, .tooltip = "What it says until somebody moves it, when what it is bound to says nothing yet." },
    .{ .name = "min", .display_name = "Min", .field_type = .float, .speed = 0.01, .tooltip = "The number at its beginning." },
    .{ .name = "max", .display_name = "Max", .field_type = .float, .speed = 0.01, .tooltip = "The number at its end." },
    .{ .name = "step", .display_name = "Step", .field_type = .float, .min = 0, .speed = 0.01, .tooltip = "The number goes in steps this big, and so does one press of left or right; 0 is any number, and a press is a twentieth of the way." },
    .{ .name = "direction", .display_name = "Direction", .field_type = .enum_field, .tooltip = "Which way more is: left_to_right, right_to_left, bottom_to_top or top_to_bottom. One that stands up is moved with up and down." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off greys it out: it can be read, not moved." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for its track: size (how thick), fill, color (the part up to the knob), radius. Empty takes the one named slider. The knob takes <style>_knob, else knob." },
    .{ .name = "color", .display_name = "Colour", .field_type = .string, .len_field = "color_len", .tooltip = "The part up to the knob: a theme role or #rrggbb. Empty takes the style's, else the theme's accent." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Slider, .{
    .name = "Slider",
    .category = "UI",
    .description = "A number set by moving a knob: a volume, a brightness, how many to buy. bind says what it sets; {Name.value} is what it says. Dragged, or moved with left and right when it has the focus; it emits change.",
    .also = "range drag percent options",
}, &fields, &rows);

test {
    _ = @import("ui_values_tests.zig");
}
