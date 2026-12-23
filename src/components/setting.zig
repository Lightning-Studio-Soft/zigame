//! **Setting** — one of the player's options on a screen: a volume slider,
//! the full-screen switch, how sharp or how smooth the picture is
//! (docs/UI.md -> "Options", docs/PROJECT_FORMAT.md -> "Levels and
//! progression").
//!
//! ```json
//! "Setting": { "setting": "volume.music", "label": "Music", "step": 0.1 }
//! ```
//!
//! `setting` says what it changes:
//!
//! | `setting` | what | shown as |
//! | --- | --- | --- |
//! | `volume.<bus>` | a mix bus's volume as a share of the project's mix (`volume.master`, `volume.music`, `volume.sfx`, …) | a bar and `70%` |
//! | `fullscreen` | full screen or a window | `On` / `Off` |
//! | `render_scale` | how large the scene is drawn against the screen, between the project's limits | a bar and `70%` |
//! | `frame_rate` | the frame rate the scene is drawn small enough to hold | `60` / `Off` |
//!
//! The choice is the PLAYER's: it is written to their progress beside the
//! saves (`save/progress.zig`), the mixer follows at once, and the game starts
//! with it next time. The row is ordinary widgets the Session makes under this
//! entity when the screen is shown (`src/ui/setting_rows.zig`): the label (a
//! `Text`), for an amount a `Bar`, and the value — a `Button` the focus walk,
//! the pointer and the pad reach like any other. Left and right change a
//! focused setting by `step` (a switch flips); a click on a bar sets it
//! where the pointer is; accept on a switch flips it, and on a frame rate
//! goes to the next. The value shows through
//! a binding (`{setting.volume.music}`), so any `Text` can show it too.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;

/// Longest `setting` (`volume.` and a bus name).
pub const max_setting_len: usize = 31;
/// Longest label.
pub const max_label_len: usize = 47;
/// The prefix of a volume setting.
pub const volume_prefix = "volume.";
/// The full-screen switch.
pub const fullscreen_name = "fullscreen";
/// How large the scene is drawn (docs/RENDERING.md -> "Render scale").
pub const render_scale_name = "render_scale";
/// The frame rate its scale is held for (the same page, "Holding a frame rate").
pub const frame_rate_name = "frame_rate";

/// The frame rates a player steps through; 0 holds none.
pub const frame_rates = [_]f32{ 0, 30, 60, 90, 120, 144 };

/// What a `setting` names.
pub const Kind = union(enum) {
    /// A mix bus, by name.
    volume: []const u8,
    fullscreen,
    render_scale,
    frame_rate,

    /// Whether it is an amount, which a bar shows and a click sets; a switch
    /// and a choice of a few have none.
    pub fn isAmount(self: Kind) bool {
        return switch (self) {
            .volume, .render_scale => true,
            .fullscreen, .frame_rate => false,
        };
    }
};

/// What `setting` means, or null when it is not one of the kinds.
pub fn kindOf(setting: []const u8) ?Kind {
    if (std.mem.eql(u8, setting, fullscreen_name)) return .fullscreen;
    if (std.mem.eql(u8, setting, render_scale_name)) return .render_scale;
    if (std.mem.eql(u8, setting, frame_rate_name)) return .frame_rate;
    if (std.mem.startsWith(u8, setting, volume_prefix) and setting.len > volume_prefix.len) {
        return .{ .volume = setting[volume_prefix.len..] };
    }
    return null;
}

pub const Setting = struct {
    /// What it changes: `volume.<bus>`, `fullscreen`, `render_scale` or
    /// `frame_rate`.
    setting: [max_setting_len + 1]u8 = component_meta.fixedString(max_setting_len + 1, "volume.master"),
    setting_len: u8 = "volume.master".len,
    /// The words beside it; `@key` looks the line up in strings.json.
    label: [max_label_len + 1]u8 = component_meta.fixedString(max_label_len + 1, "Volume"),
    label_len: u8 = "Volume".len,
    /// How much one press of left or right moves an amount (0.1 is ten steps
    /// of a volume, and a tenth of the screen's side of the render scale).
    step: f32 = 0.1,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 720, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    // ─── Runtime only (never serialised, never in the digest) ────────────
    /// The row has been made (a shown screen); off in a screen file open in
    /// the editor, which draws a placeholder instead.
    expanded: bool = false,
    /// The value button the Session made, which the focus lands on.
    value: Entity = null_entity,

    pub fn getSetting(self: *const Setting) []const u8 {
        return self.setting[0..self.setting_len];
    }

    pub fn getLabel(self: *const Setting) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn setSetting(self: *Setting, text: []const u8) void {
        ui_common.setString(&self.setting, &self.setting_len, text);
    }

    pub fn setLabel(self: *Setting, text: []const u8) void {
        ui_common.setString(&self.label, &self.label_len, text);
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "setting", .display_name = "Setting", .field_type = .string, .len_field = "setting_len", .tooltip = "What it changes: volume.<bus> (volume.master, volume.music, volume.sfx or a bus the project adds), fullscreen, render_scale (how large the scene is drawn against the screen), or frame_rate (the rate it is drawn small enough to hold: Off, 30, 60, 90, 120, 144)." },
    .{ .name = "label", .display_name = "Label", .field_type = .string, .len_field = "label_len", .tooltip = "The words beside it: Music, Sound effects, Full screen. @key looks the line up in strings.json." },
    .{ .name = "step", .display_name = "Step", .field_type = .float, .min = 0.01, .max = 1, .speed = 0.01, .tooltip = "How much one press of left or right moves a volume or the render scale: 0.1 is ten steps from silent to full." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const meta = component_meta.describe(Setting, .{
    .name = "Setting",
    .category = "UI",
    .description = "One of the player's options: a volume (volume.music) or the render scale as a bar left and right move, the full-screen switch, or the frame rate to hold. The choice is the player's, kept beside the saves and applied whenever the game starts.",
}, &fields);
