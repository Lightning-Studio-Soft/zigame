//! **ModelView** — a 3D model on a screen, live: the hero on a character sheet, a sword
//! in a row of loot, the cars to choose from (docs/UI.md -> "A 3D model on a screen").
//!
//! ```json
//! "Doll":  { "ModelView": { "entity": "Hero", "turnable": true } }
//! "Prize": { "ModelView": { "model": "{item.model}", "spin": 30 } }
//! ```
//!
//! It is a picture made on the graphics card for this one widget, with nothing behind the
//! model, so the panel it stands in shows round it. The game's world is only read: a
//! screen with one plays, records and replays as it does without.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// How many degrees one press of an arrow turns a model that is `turnable`.
pub const turn_step: f64 = 15;
/// The nearest a view comes, and the furthest it goes.
pub const max_zoom = 20.0;
pub const min_zoom = 0.05;
/// How far over a model the view goes, and how far under it, in degrees: straight above
/// there is no up any more.
pub const max_pitch = 85.0;

pub const ModelView = struct {
    /// The model's file, as a `MeshRenderer` names it: `assets/models/sword.glb`, or one
    /// node of it (`assets/models/armory.glb#Sword`). A line with a `{name}` finds it.
    model: ui_common.SourceText = @splat(0),
    model_len: u8 = 0,
    /// Instead of a file: an entity of the game, with everything under it.
    entity: ui_common.SourceText = @splat(0),
    entity_len: u8 = 0,
    /// The clip it plays, over and over. Empty: a model's own idle; an entity goes on as
    /// it does in the game.
    clip: ui_common.SourceText = @splat(0),
    clip_len: u8 = 0,
    /// How far it is turned, in degrees: 0 shows its front. Where a `bind` begins.
    yaw: f32 = 25,
    /// From how far above it is seen, in degrees.
    pitch: f32 = 10,
    /// 1 shows all of it, 3 a third.
    zoom: f32 = 1,
    /// Which height of it is in the middle: 0 its feet, 1 its top.
    aim: f32 = 0.5,
    /// Degrees a second it turns by itself.
    spin: f32 = 0,
    /// A person turns it: dragged, or with left and right when it has the focus.
    turnable: bool = false,
    /// What its turn is kept in, in degrees; empty keeps it with the widget.
    bind: ui_common.SourceText = @splat(0),
    bind_len: u8 = 0,
    /// How bright the light on it is.
    light: f32 = 1,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 320, 320, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getModel(self: *const ModelView) []const u8 {
        return self.model[0..self.model_len];
    }

    pub fn setModel(self: *ModelView, reference: []const u8) void {
        ui_common.setString(&self.model, &self.model_len, reference);
    }

    pub fn getEntity(self: *const ModelView) []const u8 {
        return self.entity[0..self.entity_len];
    }

    pub fn setEntity(self: *ModelView, name: []const u8) void {
        ui_common.setString(&self.entity, &self.entity_len, name);
    }

    pub fn getClip(self: *const ModelView) []const u8 {
        return self.clip[0..self.clip_len];
    }

    pub fn setClip(self: *ModelView, name: []const u8) void {
        ui_common.setString(&self.clip, &self.clip_len, name);
    }

    pub fn getBind(self: *const ModelView) []const u8 {
        return self.bind[0..self.bind_len];
    }

    pub fn setBind(self: *ModelView, name: []const u8) void {
        ui_common.setString(&self.bind, &self.bind_len, name);
    }
};

/// The same turn between −180 and 180: what a `bind` is given, so that a `Slider` over
/// that range stands where the model does.
pub fn wrapped(degrees: f64) f64 {
    if (!std.math.isFinite(degrees)) return 0;
    const turned = @round((@mod(degrees + 180, 360) - 180) * 100) / 100;
    // Half way round is said one way, or a turn that rests there would change with every frame.
    return if (turned == 180) -180 else turned;
}

const own_fields = [_]FieldDescriptor{
    .{ .name = "model", .display_name = "Model", .field_type = .string, .len_field = "model_len", .tooltip = "The 3D model's file under assets/ (assets/models/sword.glb), or one node of it (assets/models/armory.glb#Sword). In a list's row {item.model} takes it from the row; a {variable} works too." },
    .{ .name = "entity", .display_name = "Entity", .field_type = .string, .len_field = "entity_len", .tooltip = "Instead of a file: the game's entity of this name, with everything under it and on its bones, posed as it is there now." },
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "The clip it plays, over and over, also while the game is paused. Empty plays a model's own idle, if it has one; an entity is posed as it is in the game." },
    .{ .name = "yaw", .display_name = "Yaw", .field_type = .float, .min = -360, .max = 360, .speed = 1, .tooltip = "Degrees it is turned to begin with; 0 shows its front, 180 its back." },
    .{ .name = "pitch", .display_name = "Pitch", .field_type = .float, .min = -max_pitch, .max = max_pitch, .speed = 1, .tooltip = "Degrees above it that it is seen from; less than 0 is from below." },
    .{ .name = "zoom", .display_name = "Zoom", .field_type = .float, .min = min_zoom, .max = max_zoom, .speed = 0.05, .tooltip = "1 shows all of it, whichever way it is turned; 3 makes it three times as big (with aim 0.9: a portrait)." },
    .{ .name = "aim", .display_name = "Aim", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .tooltip = "Which height of it is in the middle: 0 its feet, 0.5 its waist, 1 its top." },
    .{ .name = "spin", .display_name = "Spin", .field_type = .float, .min = -720, .max = 720, .speed = 1, .tooltip = "Degrees a second it turns by itself; 0 keeps still, and so does the option to have less movement (setting.still)." },
    .{ .name = "turnable", .display_name = "Turnable", .field_type = .bool, .tooltip = "On, it is turned by hand: dragged with the mouse or a finger, or with left and right (keys or pad) once it has the focus." },
    .{ .name = "bind", .display_name = "Bind", .field_type = .string, .len_field = "bind_len", .tooltip = "What its turn is kept in, in degrees from -180 to 180: a variable, or screen.turn, which a Slider bound to the same name moves too. Empty keeps it with the widget." },
    .{ .name = "light", .display_name = "Light", .field_type = .float, .min = 0, .max = 10, .speed = 0.05, .tooltip = "How bright the light on it is; it does not depend on the scene's." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const meta = component_meta.describe(ModelView, .{
    .name = "ModelView",
    .category = "UI",
    .description = "A character or a thing, live on a screen: the hero and their gear in an inventory, a turning preview of an item in a shop, a car to choose. From a model's file, or from an entity of the game; nothing is behind it, so put it in a Panel.",
    .also = "3d preview portrait character screen",
}, &fields);

test {
    _ = @import("model_view_tests.zig");
}
