//! **A 3D model on a screen, as the layout has it** (docs/UI.md -> "A 3D model on a
//! screen"): which one, from where it is seen and how far it is turned. Its picture is the
//! host's (`gpu/model_views.zig`), so all of this is known without a graphics card.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const values = @import("values.zig");
const words = @import("words.zig");

const Entity = sparse_set.Entity;
const ModelView = components.ModelView;
const Node = layout.Node;
const Pass = layout.Pass;

/// Frames in a second of a screen's own time.
const frames_a_second = 60;

/// What there is to see. It lives as long as the nodes of its layout do.
pub const Look = struct {
    /// A model's file, or an entity of the game by its name: one of the two, or neither
    /// while a row or a variable names none.
    model: []const u8 = "",
    entity: []const u8 = "",
    clip: []const u8 = "",
    /// Degrees: turned this far where it stands at rest, and seen from this far above.
    yaw: f32 = 0,
    pitch: f32 = 0,
    zoom: f32 = 1,
    aim: f32 = 0.5,
    /// Degrees a second.
    spin: f32 = 0,
    light: f32 = 1,

    /// What is to be seen, by its name: an entity's goes before a file's.
    pub fn name(self: *const Look) []const u8 {
        return if (self.entity.len != 0) self.entity else self.model;
    }
};

/// The widget as a node: where its turn is, and what a painter needs to know.
pub fn describe(pass: *Pass, node: *Node, entity: Entity, given: theme_mod.States) Pass.Error!void {
    const view = pass.world.getComponent(entity, ModelView).?;
    const works = !given.contains(.disabled);
    node.enabled = works;
    node.focusable = view.turnable and works and view.visible;
    node.focused = node.focusable and pass.isFocusHere(entity);
    node.hovered = node.focusable and given.contains(.hover);
    node.value = turnOf(pass, entity, view);
    if (node.focused) {
        node.border = @round(pass.options.theme.focus_ring * pass.scale);
        node.border_color = pass.options.theme.focus;
    }
    // Rectangles only: nothing the nodes borrow may be made here.
    if (pass.options.arena == null) return;
    const look = try pass.arena.create(Look);
    look.* = .{
        // Of a part of a line that is nothing there is no file.
        .model = try pass.pictureLine(view.getModel()),
        .entity = try pass.pictureLine(view.getEntity()),
        .clip = try pass.plainLine(view.getClip()),
        .yaw = @floatCast(node.value),
        .pitch = within(view.pitch, -components.model_view_mod.max_pitch, components.model_view_mod.max_pitch, 0),
        .zoom = within(view.zoom, components.model_view_mod.min_zoom, components.model_view_mod.max_zoom, 1),
        .aim = within(view.aim, 0, 1, 0.5),
        .spin = within(view.spin, -720, 720, 0),
        .light = within(view.light, 0, 10, 1),
    };
    node.model = look;
}

/// How far it is turned: what its `bind` says, else what somebody turned it to, else what
/// its file says.
fn turnOf(pass: *Pass, entity: Entity, view: *const ModelView) f64 {
    const holder = values.Holder.of(pass.world, entity) orelse return components.model_view_mod.wrapped(view.yaw);
    var buffer: [words.value_room]u8 = undefined;
    const held = if (pass.options.is_design) null else pass.options.view;
    const number = holder.read(pass.row.identity, held, &pass.scope, &buffer).asNumber() orelse view.yaw;
    return components.model_view_mod.wrapped(number);
}

/// How far a model has turned by itself after `frames` in which it could, in degrees.
pub fn spunBy(spin: f32, frames: u32) f32 {
    return @floatCast(@mod(@as(f64, spin) * @as(f64, @floatFromInt(frames)) / frames_a_second, 360));
}

/// How long a screen has been there after `frames`, for the clips on it.
pub fn secondsOf(frames: u32) f64 {
    return @as(f64, @floatFromInt(frames)) / frames_a_second;
}

/// A number a file gave, between what it may be; `otherwise` for one that is none.
fn within(value: f32, least: f32, most: f32, otherwise: f32) f32 {
    if (!std.math.isFinite(value)) return otherwise;
    return std.math.clamp(value, least, most);
}

test {
    _ = @import("model_layout_tests.zig");
}
